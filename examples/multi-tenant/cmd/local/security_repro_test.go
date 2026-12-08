package main

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/handlers"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// retiredHarnessSecret is the value the checked-in local harness used to publish
// as its JWT signing secret. Anybody reading the repository could mint an owner
// token for any tenant with it, so it must never be sufficient to authenticate:
// a bearer token additionally has to name a session this server issued.
const retiredHarnessSecret = "tabletheory-local-harness-secret"

// reproLocalDB builds the local entrypoint's store with the tenant the repro
// identity is seeded into.
func reproLocalDB(t *testing.T) core.ExtendedDB {
	t.Helper()

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fakedb.New())
	require.NoError(t, err)
	for _, model := range []any{
		&models.Organization{},
		&models.User{},
		&models.Project{},
		&models.APIKey{},
		&models.Invitation{},
		&models.AuditLog{},
	} {
		require.NoError(t, db.CreateTable(model))
	}

	org := &models.Organization{
		ID:     "org#acme",
		Slug:   "acme",
		Name:   "Acme",
		Plan:   models.PlanFree,
		Status: "active",
	}
	owner := &models.User{
		ID:     "org#acme#user#owner",
		OrgID:  "org#acme",
		UserID: "user#owner",
		Email:  "owner@acme.test",
		Role:   models.RoleOwner,
		Status: models.UserStatusActive,
	}
	require.NoError(t, db.Model(org).Create())
	require.NoError(t, db.Model(owner).Create())
	return db
}

// forgeToken builds an HS256 token by hand. This is an attacker's own
// capability — knowing a signing secret is enough to produce a token — so the
// reproduction never asks the service to mint one for it.
func forgeToken(t *testing.T, secret string, claims map[string]any) string {
	t.Helper()
	header := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"HS256","typ":"JWT"}`))
	payload, err := json.Marshal(claims)
	require.NoError(t, err)
	signingInput := header + "." + base64.RawURLEncoding.EncodeToString(payload)

	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(signingInput))
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

// TestReproTT1ForgedTokenWithTheRetiredHarnessSecretIsRefused is the
// failing-first reproduction for TT-1. A token signed with the retired public
// harness constant, naming a real stored owner but no server-issued session,
// must be refused before any tenant data is read.
func TestReproTT1ForgedTokenWithTheRetiredHarnessSecretIsRefused(t *testing.T) {
	t.Setenv("JWT_SECRET", retiredHarnessSecret)

	db := reproLocalDB(t)
	router := handlers.NewRouter(db)
	chain := authMiddleware(db)(router)

	forged := forgeToken(t, retiredHarnessSecret, map[string]any{
		"sub": "user#owner",
		"org": "org#acme",
		"exp": time.Now().Add(time.Hour).Unix(),
	})

	req := httptest.NewRequest(http.MethodGet, "/organizations/org%23acme/users", nil)
	req.Header.Set("Authorization", "Bearer "+forged)
	rec := httptest.NewRecorder()
	chain.ServeHTTP(rec, req)

	require.Equal(t, http.StatusUnauthorized, rec.Code,
		"a token signed with a repository-published secret and naming no server session must be refused")
}
