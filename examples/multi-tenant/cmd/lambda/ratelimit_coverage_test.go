package main

// Exact-budget coverage for the limiter's composed caps through the API Gateway
// entrypoint, against real DynamoDB.
//
// An invocation meets both caps at their real boundaries: the key's plan budget
// is enforced by the authorizer, and the shared per-principal request budget by
// the served route. Each cap counts in its own bucket, so one invocation spends
// one unit of each instead of two units of one.

import (
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-lambda-go/events"
	"github.com/stretchr/testify/require"
	"golang.org/x/crypto/bcrypt"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
)

// TestReproADV_M3TT_R3_02ComposedBudgetsCountOncePerRequestThroughAPIGateway
// reproduces ADV-M3TT-R3-02 across the authorizer boundary an invocation really
// has: the key's plan budget is enforced by the authorizer, and the shared
// request budget by the served route. Both caps must count in their own bucket,
// so one invocation spends one unit of each.
func TestReproADV_M3TT_R3_02ComposedBudgetsCountOncePerRequestThroughAPIGateway(t *testing.T) {
	f := newRouteMatrix(t)
	_ = meteringSecret(t)

	const planBudget = 3
	keyID := "key#budget-" + strconv.FormatInt(time.Now().UnixNano(), 36)
	secret := "s3cret-" + strings.TrimPrefix(keyID, "key#")
	hash, err := bcrypt.GenerateFromPassword([]byte(secret), bcrypt.MinCost)
	require.NoError(t, err)
	require.NoError(t, f.db.Model(&models.APIKey{
		ID:        f.orgID + "#" + keyID,
		OrgID:     f.orgID,
		KeyID:     keyID,
		KeyHash:   string(hash),
		ProjectID: f.assignedProject,
		RateLimit: planBudget,
		Active:    true,
	}).Create())
	wire := "sk_test_" + strings.TrimPrefix(keyID, "key#") + "." + secret

	// Ordinary use: the plan budget admits its exact number of invocations.
	for served := 1; served <= planBudget; served++ {
		budgetContext := authorizeKey(t, wire)
		status, body := f.proxyDispatch(t, "project", http.MethodGet,
			f.orgPath("projects", url.PathEscape(f.assignedProject)), budgetContext, "")
		require.Equal(t, http.StatusOK, status,
			"invocation %d of a %d-invocation budget must be served: %s", served, planBudget, body)
	}

	// Over budget: the authorizer refuses rather than admitting the work.
	_, err = authorizeAPIKey(events.APIGatewayCustomAuthorizerRequestTypeRequest{
		Type:      "REQUEST",
		MethodArn: "arn:aws:execute-api:us-east-1:123456789012:api/dev/GET/projects",
		Headers:   map[string]string{"X-API-Key": wire},
	})
	require.Error(t, err, "an exhausted plan budget must be refused at the authorizer")

	// One invocation spends one unit of each budget, in separate buckets.
	var buckets []models.RateLimitWindow
	require.NoError(t, f.db.Model(&models.RateLimitWindow{}).All(&buckets))
	mine := make([]models.RateLimitWindow, 0, len(buckets))
	for _, bucket := range buckets {
		if strings.Contains(bucket.ID, strings.TrimPrefix(keyID, "key#")) {
			mine = append(mine, bucket)
		}
	}
	require.Len(t, mine, 2,
		"the plan cap and the request cap must count in distinct buckets, got %d", len(mine))
	for _, bucket := range mine {
		require.EqualValues(t, planBudget, bucket.Count,
			"bucket %q must have counted exactly one unit per served invocation", bucket.ID)
	}

	// The refused invocation is not billed as usage it never received.
	rows := f.meteredOrgRows(t)
	require.Len(t, rowsWithKey(rows, keyID), planBudget,
		"only served invocations are metered; the refused invocation must not be billed")
}
