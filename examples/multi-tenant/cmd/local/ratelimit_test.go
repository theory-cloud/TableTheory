package main

import (
	"fmt"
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

// limiterTestDB builds the store the middleware chain needs, including the
// bucket table the limiter counts in.
func limiterTestDB(t *testing.T) core.ExtendedDB {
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
		&models.Session{},
		&models.Credential{},
		&models.RateLimitWindow{},
	} {
		require.NoError(t, db.CreateTable(model))
	}
	return db
}

// TestPublicExchangeIsStillRateLimited is the middleware-skip control: the
// invitation exchange is public and it is still counted. Before the fix the
// route was exempted from every middleware by a path comparison, so an
// unauthenticated caller could drive it without any bound at all.
func TestPublicExchangeIsStillRateLimited(t *testing.T) {
	db := limiterTestDB(t)
	chain := authMiddleware(db)(handlers.RateLimitMiddleware(db)(handlers.NewRouter(db)))

	const attempts = 70
	limited := 0
	for i := 0; i < attempts; i++ {
		request := httptest.NewRequest(
			http.MethodPost,
			"/invitations/accept",
			strings.NewReader(`{"token":"nope","password":"long-enough"}`),
		)
		request.RemoteAddr = "203.0.113.7:4321"
		recorder := httptest.NewRecorder()
		chain.ServeHTTP(recorder, request)
		if recorder.Code == http.StatusTooManyRequests {
			limited++
		}
	}
	require.Greater(t, limited, 0,
		"a public exchange must be rate limited after its per-address budget is spent")
}

// TestAuthenticatedRequestsAreChargedToThePrincipal proves the limiter counts
// per identity rather than per route: a signed-in caller's ordinary reads are
// admitted, and its requests are added to its own bucket.
func TestAuthenticatedRequestsAreChargedToThePrincipal(t *testing.T) {
	const deploymentSecret = "limiter-test-secret"
	t.Setenv("JWT_SECRET", deploymentSecret)

	db := limiterTestDB(t)
	org := &models.Organization{
		ID: "org#acme", Slug: "acme", Name: "Acme", Plan: models.PlanFree, Status: "active",
	}
	owner := &models.User{
		ID: "org#acme#user#owner", OrgID: "org#acme", UserID: "user#owner",
		Email: "owner@acme.test", OrgEmail: "org#acme#owner@acme.test",
		Role: models.RoleOwner, Status: models.UserStatusActive,
	}
	const sessionID = "session-under-test"
	storedSession := &models.Session{
		ID: "session#" + sessionID, OrgID: "org#acme", UserID: "user#owner", JTI: sessionID,
		Issuer: auth.Issuer, Audience: auth.Audience,
		IssuedAt: time.Now().UTC(), ExpiresAt: time.Now().Add(time.Hour).Unix(),
	}
	require.NoError(t, db.Model(org).Create())
	require.NoError(t, db.Model(owner).Create())
	require.NoError(t, db.Model(storedSession).Create())

	token, err := auth.Sign(deploymentSecret, auth.Claims{
		Subject: "user#owner", OrgID: "org#acme",
		Issuer: auth.Issuer, Audience: auth.Audience, JTI: sessionID,
		IssuedAt: time.Now().Unix(), ExpiresAt: time.Now().Add(time.Hour).Unix(),
	})
	require.NoError(t, err)

	chain := authMiddleware(db)(handlers.RateLimitMiddleware(db)(handlers.NewRouter(db)))

	const reads = 5
	for i := 0; i < reads; i++ {
		request := httptest.NewRequest(http.MethodGet, "/organizations/org%23acme", nil)
		request.Header.Set("Authorization", "Bearer "+token)
		request.RemoteAddr = "198.51.100.9:1234"
		recorder := httptest.NewRecorder()
		chain.ServeHTTP(recorder, request)
		require.Equal(t, http.StatusOK, recorder.Code,
			"ordinary authenticated reads must not be limited")
	}

	bucketID := fmt.Sprintf("rl#%s#user#owner#%d", handlers.BudgetRequest, time.Now().Truncate(time.Hour).Unix())
	var bucket models.RateLimitWindow
	require.NoError(t, db.Model(&models.RateLimitWindow{}).Where("ID", "=", bucketID).First(&bucket))
	require.GreaterOrEqual(t, bucket.Count, int64(reads),
		"every served read must be counted in the caller's own bucket")
}

// TestLimiterBudgetsArePerPrincipal keeps the buckets independent: two callers
// do not share one budget, and a non-positive limit means unlimited rather than
// accidentally zero.
func TestLimiterBudgetsArePerPrincipal(t *testing.T) {
	db := limiterTestDB(t)
	limiter := handlers.NewLimiter(db)

	for i := 0; i < 2; i++ {
		allowed, err := limiter.Allow("addr#203.0.113.1", handlers.BudgetRequest, 2, time.Minute)
		require.NoError(t, err)
		require.True(t, allowed)
	}
	allowed, err := limiter.Allow("addr#203.0.113.1", handlers.BudgetRequest, 2, time.Minute)
	require.NoError(t, err)
	require.False(t, allowed, "the third request exceeds a two-request budget")

	allowed, err = limiter.Allow("addr#203.0.113.2", handlers.BudgetRequest, 2, time.Minute)
	require.NoError(t, err)
	require.True(t, allowed, "a different principal has its own budget")

	allowed, err = limiter.Allow("addr#203.0.113.3", handlers.BudgetRequest, 0, time.Minute)
	require.NoError(t, err)
	require.True(t, allowed, "a non-positive limit is unlimited, never zero")

	allowed, err = limiter.Allow("", handlers.BudgetRequest, 10, time.Minute)
	require.Error(t, err)
	require.False(t, allowed, "a request with no principal is refused, not admitted")
}

// TestRefusedSessionDoesNotSpendBudget keeps the ordering honest: a request that
// cannot resolve a session is refused before it is charged to a user principal.
func TestRefusedSessionDoesNotSpendBudget(t *testing.T) {
	const deploymentSecret = "limiter-test-secret"
	t.Setenv("JWT_SECRET", deploymentSecret)

	db := limiterTestDB(t)
	chain := authMiddleware(db)(handlers.RateLimitMiddleware(db)(handlers.NewRouter(db)))

	forged := forgeToken(t, deploymentSecret, map[string]any{
		"sub": "user#owner",
		"org": "org#acme",
		"iss": auth.Issuer,
		"aud": auth.Audience,
		"jti": "no-session",
		"iat": time.Now().Unix(),
		"exp": time.Now().Add(time.Hour).Unix(),
	})
	request := httptest.NewRequest(http.MethodGet, "/organizations/org%23acme", nil)
	request.Header.Set("Authorization", "Bearer "+forged)
	recorder := httptest.NewRecorder()
	chain.ServeHTTP(recorder, request)
	require.Equal(t, http.StatusUnauthorized, recorder.Code)

	var buckets []models.RateLimitWindow
	require.NoError(t, db.Model(&models.RateLimitWindow{}).All(&buckets))
	for _, bucket := range buckets {
		require.False(t, strings.HasPrefix(bucket.Principal, "user#"),
			"a request refused for want of a session must not be charged to a user principal")
	}
}
