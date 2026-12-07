package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/auth"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/handlers"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// journeyDB builds an empty store with every model the local entrypoint's routes
// touch, including the session and credential tables identity lives in.
func journeyDB(t *testing.T) core.ExtendedDB {
	t.Helper()

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fakedb.New())
	require.NoError(t, err)
	for _, model := range []any{
		&models.Organization{},
		&models.User{},
		&models.Project{},
		&models.Resource{},
		&models.APIKey{},
		&models.Invitation{},
		&models.AuditLog{},
		&models.UsageReport{},
		&models.Session{},
		&models.Credential{},
	} {
		require.NoError(t, db.CreateTable(model))
	}
	return db
}

// journeyRequest issues a request through the same middleware chain the local
// server serves, so the journey exercises authentication as deployed.
func journeyRequest(t *testing.T, chain http.Handler, method, path, token, body string) *httptest.ResponseRecorder {
	t.Helper()
	request := httptest.NewRequest(method, path, strings.NewReader(body))
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	recorder := httptest.NewRecorder()
	chain.ServeHTTP(recorder, request)
	return recorder
}

// TestSessionJourneySignupLoginReadRevoke is the legitimate journey the identity
// finding needs as its control: a real signup, a real credential exchange, a
// real authorized read, and a revocation that takes effect. It fails if any part
// of the server-authoritative design is missing. The last step proves the point
// of the design — a token signed with the server's own secret, naming no session
// the server created, is refused.
func TestSessionJourneySignupLoginReadRevoke(t *testing.T) {
	const deploymentSecret = "per-deployment-signing-secret"
	t.Setenv("JWT_SECRET", deploymentSecret)

	db := journeyDB(t)
	chain := authMiddleware(db)(handlers.NewRouter(db))

	slug := "journey"
	const email = "owner@journey.test"
	const password = "correct-horse-battery"

	signup := journeyRequest(t, chain, http.MethodPost, "/organizations", "",
		`{"name":"Journey","slug":"`+slug+`","owner_email":"`+email+`","owner_password":"`+password+`"}`)
	require.Equal(t, http.StatusOK, signup.Code, signup.Body.String())

	var org models.Organization
	require.NoError(t, json.Unmarshal(signup.Body.Bytes(), &org))
	require.Equal(t, "org#", org.ID[:4])

	login := journeyRequest(t, chain, http.MethodPost, "/sessions", "",
		`{"org_slug":"`+slug+`","email":"`+email+`","password":"`+password+`"}`)
	require.Equal(t, http.StatusOK, login.Code, login.Body.String())

	var issued struct {
		Token string `json:"token"`
	}
	require.NoError(t, json.Unmarshal(login.Body.Bytes(), &issued))
	require.NotEmpty(t, issued.Token)

	claims, err := auth.Verify(deploymentSecret, issued.Token)
	require.NoError(t, err)
	require.Equal(t, auth.Issuer, claims.Issuer)
	require.Equal(t, auth.Audience, claims.Audience)
	require.NotEmpty(t, claims.JTI)

	orgPath := "/organizations/" + strings.ReplaceAll(org.ID, "#", "%23")
	read := journeyRequest(t, chain, http.MethodGet, orgPath, issued.Token, "")
	require.Equal(t, http.StatusOK, read.Code, read.Body.String())

	// The server signs with its own secret, and even so a token that names no
	// session row it created is not identity.
	forged := forgeToken(t, deploymentSecret, map[string]any{
		"sub": org.OwnerID,
		"org": org.ID,
		"iss": auth.Issuer,
		"aud": auth.Audience,
		"jti": "a-session-the-server-never-issued",
		"iat": time.Now().Unix(),
		"exp": time.Now().Add(time.Hour).Unix(),
	})
	forgedRead := journeyRequest(t, chain, http.MethodGet, orgPath, forged, "")
	require.Equal(t, http.StatusUnauthorized, forgedRead.Code,
		"knowing the deployment secret must not be enough to authenticate")

	// A wrong password is refused and mints nothing.
	wrongPassword := journeyRequest(t, chain, http.MethodPost, "/sessions", "",
		`{"org_slug":"`+slug+`","email":"`+email+`","password":"not-the-password"}`)
	require.Equal(t, http.StatusUnauthorized, wrongPassword.Code)

	// Revocation ends the session: the same token is refused afterwards.
	revoke := journeyRequest(t, chain, http.MethodDelete, "/sessions/current", issued.Token, "")
	require.Equal(t, http.StatusNoContent, revoke.Code, revoke.Body.String())

	afterRevoke := journeyRequest(t, chain, http.MethodGet, orgPath, issued.Token, "")
	require.Equal(t, http.StatusUnauthorized, afterRevoke.Code,
		"a revoked session must stop being identity")

	// The credential is untouched: a fresh exchange issues a new session.
	relogin := journeyRequest(t, chain, http.MethodPost, "/sessions", "",
		`{"org_slug":"`+slug+`","email":"`+email+`","password":"`+password+`"}`)
	require.Equal(t, http.StatusOK, relogin.Code, relogin.Body.String())
}
