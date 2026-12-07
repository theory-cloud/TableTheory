package handlers

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
)

// TestPlanAssignmentNeedsBillingAuthority is the legitimate control for the
// plan-escalation finding: the owner of an organization with a billing customer
// on file can move the organization to a paid plan through the server's own
// assignment path, and the same owner is refused while billing is not on file.
func TestPlanAssignmentNeedsBillingAuthority(t *testing.T) {
	org := &models.Organization{
		ID:      testOrgID,
		Slug:    "acme",
		Name:    "Acme",
		Plan:    models.PlanFree,
		Status:  "active",
		Limits:  getPlanLimits(models.PlanFree),
		OwnerID: "user#owner",
	}
	owner := principalUser(testOrgID, "user#owner", models.RoleOwner, models.UserStatusActive)
	admin := principalUser(testOrgID, "user#admin", models.RoleAdmin, models.UserStatusActive)

	db := securityReproDB(t, org, owner, admin)
	router := NewRouter(db)

	assign := func(userID, body string) int {
		rec := serveRoute(router, securityReproRequest(
			http.MethodPut, "/organizations/org%23acme/plan", userID, "", body,
		))
		return rec.Code
	}

	// No billing customer on file: a paid plan is refused even for the owner.
	require.Equal(t, http.StatusForbidden, assign("user#owner", `{"plan":"pro"}`),
		"a paid plan must require billing verification")
	// An admin is not the plan authority at all.
	require.Equal(t, http.StatusForbidden, assign("user#admin", `{"plan":"free"}`),
		"only the owner may assign a plan")

	// Billing writes the customer id; once it is on file the owner may assign.
	var stored models.Organization
	require.NoError(t, db.Model(&models.Organization{}).Where("ID", "=", testOrgID).First(&stored))
	stored.BillingInfo.CustomerID = "cus_test_123"
	require.NoError(t, db.Model(&stored).Update())

	require.Equal(t, http.StatusOK, assign("user#owner", `{"plan":"pro"}`))

	var upgraded models.Organization
	require.NoError(t, db.Model(&models.Organization{}).Where("ID", "=", testOrgID).First(&upgraded))
	require.Equal(t, models.PlanPro, upgraded.Plan)
	require.Equal(t, getPlanLimits(models.PlanPro), upgraded.Limits)
	require.False(t, upgraded.TrialEndsAt.IsZero())

	// An unknown plan is a bad request, not a silent free tier.
	require.Equal(t, http.StatusBadRequest, assign("user#owner", `{"plan":"unlimited"}`))

	// Downgrading back to free is always allowed: it removes authority.
	require.Equal(t, http.StatusOK, assign("user#owner", `{"plan":"free"}`))
}

// TestSignupCreatesAFreeOrganizationWithACredential pins the two halves of the
// signup contract the escalation finding rests on: the created plan is free, and
// the owner leaves with a stored credential rather than an unreachable account.
func TestSignupCreatesAFreeOrganizationWithACredential(t *testing.T) {
	db := securityReproDB(t)
	router := NewRouter(db)

	req := httptest.NewRequest(http.MethodPost, "/organizations", strings.NewReader(
		`{"name":"Acme","slug":"acme","owner_email":"owner@acme.test","owner_password":"owner-password"}`,
	))
	rec := serveRoute(router, req)
	require.Equal(t, http.StatusOK, rec.Code, rec.Body.String())

	var created models.Organization
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &created))
	require.Equal(t, models.PlanFree, created.Plan)
	require.Equal(t, getPlanLimits(models.PlanFree), created.Limits)

	var credentials []models.Credential
	require.NoError(t, db.Model(&models.Credential{}).All(&credentials))
	require.Len(t, credentials, 1)
	require.Equal(t, created.OwnerID, credentials[0].UserID)
	require.NotEmpty(t, credentials[0].PasswordHash)
}
