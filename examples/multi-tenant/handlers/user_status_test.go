package handlers

import (
	"net/http"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
)

// TestOwnerAdministrationSurvivesTheStatusGuard is the legitimate control for the
// owner-lockout finding: the guard that stops an administrator from suspending
// the owner must not stop the owner from administering anybody else, and it must
// not let anybody — the owner included — lock the organization out of itself.
func TestOwnerAdministrationSurvivesTheStatusGuard(t *testing.T) {
	owner := principalUser(testOrgID, "user#owner", models.RoleOwner, models.UserStatusActive)
	admin := principalUser(testOrgID, "user#admin", models.RoleAdmin, models.UserStatusActive)
	member := principalUser(testOrgID, "user#member", models.RoleMember, models.UserStatusActive)

	db := securityReproDB(t, testOrganization(), owner, admin, member)
	router := NewRouter(db)

	update := func(caller, target, body string) int {
		rec := serveRoute(router, securityReproRequest(
			http.MethodPut,
			"/organizations/org%23acme/users/"+target,
			caller,
			"",
			body,
		))
		return rec.Code
	}

	// The owner administers an administrator: still allowed.
	require.Equal(t, http.StatusOK, update("user#owner", "user%23admin", `{"status":"suspended"}`),
		"the owner must still be able to suspend an administrator")

	// The owner cannot suspend itself: that is a lockout, not administration.
	require.Equal(t, http.StatusForbidden, update("user#owner", "user%23owner", `{"status":"suspended"}`),
		"the owner must not be able to lock itself out")

	// A member cannot administer anybody, including itself.
	require.Equal(t, http.StatusForbidden, update("user#member", "user%23viewer", `{"status":"suspended"}`),
		"a member must not be able to suspend another user")

	// Status is a closed vocabulary: an unknown value is a bad request rather
	// than a stored state nobody can reason about.
	require.Equal(t, http.StatusBadRequest, update("user#owner", "user%23member", `{"status":"deprecated"}`))

	var stored models.User
	require.NoError(t, db.Model(&models.User{}).Where("ID", "=", testOrgID+"#user#owner").First(&stored))
	require.Equal(t, models.UserStatusActive, stored.Status)
}
