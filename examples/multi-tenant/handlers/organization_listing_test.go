package handlers

import (
	"context"
	"encoding/json"
	"net/http"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
)

// TestOrganizationListingShowsEveryActiveMembership is the legitimate control
// for the membership-scoped listing: a caller who really does belong to two
// organizations sees both, while a row that was never activated (invited) or was
// deactivated (suspended) does not grant a listing entry.
func contextWithValue(ctx context.Context, key, value string) context.Context {
	return context.WithValue(ctx, key, value)
}

func TestOrganizationListingShowsEveryActiveMembership(t *testing.T) {
	const (
		primaryOrgID = "org#primary"
		secondOrgID  = "org#second"
		invitedOrgID = "org#invited-only"
		goneOrgID    = "org#suspended-only"
		email        = "person@example.test"
	)

	member := func(orgID, userID, status string) *models.User {
		return &models.User{
			ID:       orgID + "#" + userID,
			OrgID:    orgID,
			UserID:   userID,
			Email:    email,
			OrgEmail: orgID + "#" + email,
			Role:     models.RoleMember,
			Status:   status,
		}
	}
	org := func(orgID, slug string) *models.Organization {
		return &models.Organization{
			ID:     orgID,
			Slug:   slug,
			Name:   slug,
			Plan:   models.PlanFree,
			Status: "active",
		}
	}

	db := securityReproDB(t,
		org(primaryOrgID, "primary"),
		org(secondOrgID, "second"),
		org(invitedOrgID, "invited"),
		org(goneOrgID, "suspended"),
		member(primaryOrgID, "user#person", models.UserStatusActive),
		member(secondOrgID, "user#person", models.UserStatusActive),
		member(invitedOrgID, "user#person", models.UserStatusInvited),
		member(goneOrgID, "user#person", models.UserStatusSuspended),
	)
	router := NewRouter(db)

	// The caller's session is bound to the primary organization.
	bound := securityReproRequest(http.MethodGet, "/organizations", "user#person", "", "")
	bound = bound.WithContext(contextWithValue(bound.Context(), "org_id", primaryOrgID))
	rec := serveRoute(router, bound)
	require.Equal(t, http.StatusOK, rec.Code)

	var listed []models.Organization
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &listed))

	ids := make([]string, 0, len(listed))
	for _, item := range listed {
		ids = append(ids, item.ID)
	}
	require.Equal(t, []string{primaryOrgID, secondOrgID}, ids,
		"an active membership in two organizations must list exactly those two")

	// A plan filter still applies within the caller's memberships.
	filterOnly := securityReproRequest(http.MethodGet, "/organizations?plan=pro", "user#person", "", "")
	filterOnly = filterOnly.WithContext(contextWithValue(filterOnly.Context(), "org_id", primaryOrgID))
	filtered := serveRoute(router, filterOnly)
	require.Equal(t, http.StatusOK, filtered.Code)
	var proOnly []models.Organization
	require.NoError(t, json.Unmarshal(filtered.Body.Bytes(), &proOnly))
	require.Empty(t, proOnly)
}
