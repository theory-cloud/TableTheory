package handlers

import (
	"fmt"
	"net/http"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
)

// TestRateLimitAllowsOrdinaryTraffic is the ordinary-use control for the API-key
// limiter: a key under its budget keeps working, and the budget is exact.
func TestRateLimitAllowsOrdinaryTraffic(t *testing.T) {
	const keyID = "key#ordinary"

	org := &models.Organization{ID: testOrgID, Slug: "acme", Name: "Acme", Plan: models.PlanFree, Status: "active"}
	key := &models.APIKey{
		ID: testOrgID + "#" + keyID, OrgID: testOrgID, KeyID: keyID, Active: true, RateLimit: 3,
	}
	db := securityReproDB(t, org, key)
	handler := NewAPIKeyHandler(db)

	for i := 0; i < 3; i++ {
		require.NoError(t, handler.CheckRateLimit(keyID),
			"request %d is inside the key's three-request budget", i+1)
	}
	require.Error(t, handler.CheckRateLimit(keyID),
		"the fourth request exceeds the key's three-request budget")

	// A key with no positive limit is unlimited rather than accidentally zero.
	unlimited := &models.APIKey{
		ID: testOrgID + "#key#unlimited", OrgID: testOrgID, KeyID: "key#unlimited", Active: true,
	}
	require.NoError(t, db.Model(unlimited).Create())
	for i := 0; i < 5; i++ {
		require.NoError(t, NewAPIKeyHandler(db).CheckRateLimit("key#unlimited"))
	}
}

// TestBandwidthIsCappedAndOrdinaryTransferPasses is the bandwidth control: small
// transfers are ordinary usage and stay accepted, while a plan's transfer cap is
// enforced instead of every request being written unconditionally.
func TestBandwidthIsCappedAndOrdinaryTransferPasses(t *testing.T) {
	const keyID = "key#bandwidth-ordinary"

	org := &models.Organization{
		ID: testOrgID, Slug: "acme", Name: "Acme", Plan: models.PlanFree, Status: "active",
		Limits: getPlanLimits(models.PlanFree),
	}
	project := testProject("project#one", "One")
	key := &models.APIKey{
		ID: testOrgID + "#" + keyID, OrgID: testOrgID, KeyID: keyID, Active: true, RateLimit: 1000,
	}
	db := securityReproDB(t, org, project, key)
	router := NewRouter(db)

	record := func(quantity int64) int {
		body := fmt.Sprintf(`{"project_id":"project#one","type":"bandwidth","quantity":%d}`, quantity)
		rec := serveRoute(router, securityReproRequest(
			http.MethodPost, "/organizations/org%23acme/resources", "", keyID, body,
		))
		return rec.Code
	}

	const megabyte = int64(1) << 20
	require.Equal(t, http.StatusOK, record(megabyte),
		"a one-megabyte transfer is ordinary usage and must be accepted")
	require.Equal(t, http.StatusOK, record(2*megabyte),
		"a two-megabyte transfer is ordinary usage and must be accepted")

	// Ten tebibytes exceeds the free plan's transfer cap.
	require.Equal(t, http.StatusForbidden, record(10*(int64(1)<<40)),
		"a transfer past the plan cap must be refused")

	// An enterprise organization has no cap, so the same transfer is accepted.
	var stored models.Organization
	require.NoError(t, db.Model(&models.Organization{}).Where("ID", "=", testOrgID).First(&stored))
	stored.Plan = models.PlanEnterprise
	stored.Limits = getPlanLimits(models.PlanEnterprise)
	require.NoError(t, db.Model(&stored).Update())
	require.Equal(t, http.StatusOK, record(10*(int64(1)<<40)),
		"an unlimited plan must accept the same transfer")
}

// TestUsageStatsAttributeOnlyTheKeysOwnTraffic keeps the per-key accounting
// honest: metered requests are attributed to the key that made them, and one key's
// traffic never appears in another key's report.
func TestUsageStatsAttributeOnlyTheKeysOwnTraffic(t *testing.T) {
	org := &models.Organization{ID: testOrgID, Slug: "acme", Name: "Acme", Plan: models.PlanFree, Status: "active"}
	project := testProject("project#one", "One")
	first := &models.APIKey{
		ID: testOrgID + "#key#first", OrgID: testOrgID, KeyID: "key#first", Active: true, RateLimit: 1000,
	}
	second := &models.APIKey{
		ID: testOrgID + "#key#second", OrgID: testOrgID, KeyID: "key#second", Active: true, RateLimit: 1000,
	}

	db := securityReproDB(t, org, project, first, second)
	// Metering is applied the way each entrypoint applies it — around the route
	// table, once the caller's identity is attached — because the route table
	// itself registers no middleware.
	router := MeterMiddleware(db)(NewRouter(db))

	for i := 0; i < 3; i++ {
		rec := serveRoute(router, securityReproRequest(
			http.MethodGet, "/organizations/org%23acme/projects/project%23one", "", "key#first", "",
		))
		require.Equal(t, http.StatusOK, rec.Code)
	}
	serveRoute(router, securityReproRequest(
		http.MethodGet, "/organizations/org%23acme/projects/project%23one", "", "key#second", "",
	))

	stats := NewAPIKeyHandler(db).includeUsageStats(first)
	require.Equal(t, 3, stats.TotalRequests,
		"the first key must be charged exactly its own three reads")

	other := NewAPIKeyHandler(db).includeUsageStats(second)
	require.Equal(t, 1, other.TotalRequests,
		"the second key must be charged exactly its own read")

	var metered []models.Resource
	require.NoError(t, db.Model(&models.Resource{}).Where("APIKeyID", "=", "key#first").All(&metered))
	require.Len(t, metered, 3)
	for _, resource := range metered {
		require.Equal(t, models.ResourceTypeAPI, resource.Type)
		require.Equal(t, float64(1), resource.Quantity)
		require.WithinDuration(t, time.Now(), resource.Timestamp, time.Minute)
	}
}
