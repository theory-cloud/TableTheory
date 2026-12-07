package main

// Exact-budget coverage for the limiter's composed caps, against real DynamoDB.
//
// An API key is subject to two independent caps: its own plan budget, enforced
// while the key authenticates, and the shared per-principal request budget the
// middleware enforces on every route. Each cap counts in its own bucket, so one
// request spends one unit of each instead of two units of one.

import (
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
)

// limitBuckets returns the limiter's counting rows for this tenant's principals.
func (f *meteringTenant) limitBuckets(t *testing.T, principal string) []models.RateLimitWindow {
	t.Helper()

	var rows []models.RateLimitWindow
	require.NoError(t, f.db.Model(&models.RateLimitWindow{}).All(&rows),
		"reading the limiter's buckets must succeed")

	buckets := make([]models.RateLimitWindow, 0, len(rows))
	for _, row := range rows {
		if strings.Contains(row.ID, strings.TrimPrefix(principal, "key#")) {
			buckets = append(buckets, row)
		}
	}
	return buckets
}

// TestReproADV_M3TT_R3_02ComposedBudgetsCountOncePerRequestThroughTheLocalEntrypoint
// is the failing-first reproduction for ADV-M3TT-R3-02 at this entrypoint.
//
// Before the fix both caps incremented one bucket, so a single request consumed
// two units of one budget and a key with a budget of three served one request,
// not three.
//
// The control is exact: the plan cap admits exactly its budget, one request
// spends exactly one unit of each budget, and the two budgets stay separate.
func TestReproADV_M3TT_R3_02ComposedBudgetsCountOncePerRequestThroughTheLocalEntrypoint(t *testing.T) {
	tenant := newMeteringTenant(t, meteringStore(t))
	handler := newLocalHandler(tenant.db)

	const planBudget = 3
	keyID := "key#budget-" + strconv.FormatInt(time.Now().UnixNano(), 36)
	wire := tenant.createKey(t, keyID, tenant.projectID)
	require.NoError(t, tenant.db.Model(&models.APIKey{}).
		Where("ID", "=", tenant.orgID+"#"+keyID).
		UpdateBuilder().
		Set("RateLimit", planBudget).
		Execute())

	// Ordinary use: the plan budget admits its exact number of requests.
	for served := 1; served <= planBudget; served++ {
		recorder := meteringCall(t, handler, http.MethodGet,
			tenant.orgPath("projects", url.PathEscape(tenant.projectID)), "", wire, "")
		require.Equal(t, http.StatusOK, recorder.Code,
			"request %d of a %d-request budget must be admitted: %s", served, planBudget, recorder.Body.String())
	}

	// Over budget: the key's own cap refuses, and says which budget was spent.
	// The refusal is the plan cap's, not the controller's shared request cap —
	// the request cap is nowhere near its limit at three requests.
	recorder := meteringCall(t, handler, http.MethodGet,
		tenant.orgPath("projects", url.PathEscape(tenant.projectID)), "", wire, "")
	require.Equal(t, http.StatusTooManyRequests, recorder.Code,
		"the request after the budget is exhausted must be refused")
	require.Contains(t, recorder.Body.String(), "requests per hour",
		"the refusal must name the budget that was spent")

	// One request spends one unit of each budget, and the budgets are separate
	// counting rows rather than one shared count.
	buckets := tenant.limitBuckets(t, keyID)
	require.Len(t, buckets, 2,
		"the plan cap and the request cap must count in distinct buckets, got %d", len(buckets))
	for _, bucket := range buckets {
		require.EqualValues(t, planBudget, bucket.Count,
			"bucket %q must have counted exactly one unit per served request", bucket.ID)
	}

	// The refused request is not billed as usage it never received.
	require.Len(t, tenant.usageRows(t), planBudget,
		"only served requests are metered; the refused request must not be billed")
}
