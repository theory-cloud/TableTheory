package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-lambda-go/events"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/auth"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
)

// These tests exercise the entrypoint's own adapter and authorizer code — the
// parts that do not need a database. The API path's routing is shared with the
// local server, which the example's DynamoDB-backed tests cover.

const testJWTSecret = "test-secret"

// testSessionID names the session the standard test caller's token points at.
const testSessionID = "test-session-identifier"

// validClaims returns an unexpired token payload for the standard test caller.
func validClaims() auth.Claims {
	return auth.Claims{
		Subject:   "user123",
		OrgID:     "orgabc",
		Issuer:    auth.Issuer,
		Audience:  auth.Audience,
		JTI:       testSessionID,
		IssuedAt:  time.Now().Unix(),
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
	}
}

// stubSessions replaces the entrypoint's session resolver for one test, so the
// authorizer's claim-to-session binding can be exercised without a database.
// live maps a session identifier to whether the store still honours it.
func stubSessions(t *testing.T, live map[string]bool) {
	t.Helper()
	previous := resolveSession
	resolveSession = func(claims auth.Claims) (*models.Session, bool) {
		if !live[claims.JTI] {
			return nil, false
		}
		return &models.Session{
			ID:       "session#" + claims.JTI,
			JTI:      claims.JTI,
			OrgID:    claims.OrgID,
			UserID:   claims.Subject,
			Issuer:   auth.Issuer,
			Audience: auth.Audience,
		}, true
	}
	t.Cleanup(func() { resolveSession = previous })
}

// signedToken signs claims with the test secret, so the authorizer accepts it.
func signedToken(t *testing.T, claims auth.Claims) string {
	t.Helper()
	token, err := auth.Sign(testJWTSecret, claims)
	require.NoError(t, err)
	return token
}

// hostileSignedToken signs an arbitrary claim set with the test secret. It is
// the attacker's own capability — anybody who knows a secret can produce one —
// so it is used for the cases where the claims, not the signature, must be
// refused. auth.Sign deliberately refuses to mint them.
func hostileSignedToken(t *testing.T, claims auth.Claims) string {
	t.Helper()
	header := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"HS256","typ":"JWT"}`))
	payloadJSON, err := json.Marshal(claims)
	require.NoError(t, err)
	signingInput := header + "." + base64.RawURLEncoding.EncodeToString(payloadJSON)

	mac := hmac.New(sha256.New, []byte(testJWTSecret))
	mac.Write([]byte(signingInput))
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

// unsignedToken builds an "alg":"none" token by hand, the classic JWT bypass.
func unsignedToken(t *testing.T) string {
	t.Helper()
	header := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"none","typ":"JWT"}`))
	payload := base64.RawURLEncoding.EncodeToString([]byte(
		`{"sub":"user123","org":"orgabc","exp":` + strconv.FormatInt(time.Now().Add(time.Hour).Unix(), 10) + `}`))
	return header + "." + payload + "."
}

func TestDispatch_JWTAuthorizerAllowsBearerToken(t *testing.T) {
	t.Setenv("FUNCTION_TYPE", "jwt_authorizer")
	t.Setenv("JWT_SECRET", testJWTSecret)
	stubSessions(t, map[string]bool{testSessionID: true})

	const methodARN = "arn:aws:execute-api:us-east-1:123456789012:api/dev/GET/organizations"
	raw, err := json.Marshal(events.APIGatewayCustomAuthorizerRequestTypeRequest{
		Type:      "REQUEST",
		MethodArn: methodARN,
		Headers:   map[string]string{"Authorization": "Bearer " + signedToken(t, validClaims())},
	})
	require.NoError(t, err)

	out, err := dispatch(context.Background(), raw)
	require.NoError(t, err)

	var response events.APIGatewayCustomAuthorizerResponse
	require.NoError(t, json.Unmarshal(out, &response))

	assert.Equal(t, "user#user123", response.PrincipalID)
	assert.Equal(t, "org#orgabc", response.Context["org_id"])
	assert.Equal(t, "user#user123", response.Context["user_id"])

	require.Len(t, response.PolicyDocument.Statement, 1)
	statement := response.PolicyDocument.Statement[0]
	assert.Equal(t, "Allow", statement.Effect)
	assert.Equal(t, []string{methodARN}, statement.Resource)
	assert.Contains(t, statement.Action, "execute-api:Invoke")
}

// TestDispatch_JWTAuthorizerDenies drives hostile and malformed tokens through
// the same dispatch path a real API Gateway authorizer invocation uses. Every
// one must fail with the opaque "Unauthorized" error.
func TestDispatch_JWTAuthorizerDenies(t *testing.T) {
	t.Setenv("FUNCTION_TYPE", "jwt_authorizer")
	t.Setenv("JWT_SECRET", testJWTSecret)

	forged := signedToken(t, validClaims())
	forgedParts := strings.Split(forged, ".")
	require.Len(t, forgedParts, 3)
	// Keep the header and payload but attach a different signature segment.
	forged = forgedParts[0] + "." + forgedParts[1] + "." + base64.RawURLEncoding.EncodeToString([]byte("forged-signature"))

	denied := []struct {
		name    string
		headers map[string]string
	}{
		{"missing authorization header", nil},
		{"empty token after the scheme", map[string]string{"Authorization": "Bearer "}},
		{"not a JWT", map[string]string{"Authorization": "Bearer user123:orgabc"}},
		{"malformed, too few segments", map[string]string{"Authorization": "Bearer a.b"}},
		{"forged signature", map[string]string{"Authorization": "Bearer " + forged}},
		{"unsigned alg none", map[string]string{"Authorization": "Bearer " + unsignedToken(t)}},
		{"wrong secret", map[string]string{"Authorization": "Bearer " + signedTokenWithSecret(t, "other-secret", validClaims())}},
		{"expired", map[string]string{"Authorization": "Bearer " + signedToken(t, claimsWith(func(c *auth.Claims) { c.ExpiresAt = time.Now().Add(-time.Minute).Unix() }))}},
		{"token naming no session", map[string]string{"Authorization": "Bearer " + signedToken(t, claimsWith(func(c *auth.Claims) { c.JTI = "session-the-server-never-issued" }))}},
		{"token with a foreign audience", map[string]string{"Authorization": "Bearer " + hostileSignedToken(t, claimsWith(func(c *auth.Claims) { c.Audience = "another-api" }))}},
	}

	for _, tc := range denied {
		t.Run(tc.name, func(t *testing.T) {
			_, err := dispatch(context.Background(), requestAuthorizerEvent(t,
				"arn:aws:execute-api:us-east-1:123456789012:api/dev/GET/organizations", tc.headers))
			require.Error(t, err, "%s: a request without a valid signed token must be denied", tc.name)
			assert.Contains(t, err.Error(), "Unauthorized", "%s", tc.name)
		})
	}
}

// claimsWith returns the standard caller's complete claims with one field
// changed, so a hostile case differs from a valid token in exactly one way.
func claimsWith(mutate func(*auth.Claims)) auth.Claims {
	claims := validClaims()
	mutate(&claims)
	return claims
}

func signedTokenWithSecret(t *testing.T, secret string, claims auth.Claims) string {
	t.Helper()
	token, err := auth.Sign(secret, claims)
	require.NoError(t, err)
	return token
}

func TestDispatch_JWTAuthorizerDeniesWhenSecretMissing(t *testing.T) {
	t.Setenv("FUNCTION_TYPE", "jwt_authorizer")
	t.Setenv("JWT_SECRET", "")
	stubSessions(t, map[string]bool{testSessionID: true})

	raw, err := json.Marshal(events.APIGatewayCustomAuthorizerRequestTypeRequest{
		MethodArn: "arn:aws:execute-api:us-east-1:123456789012:api/dev/GET/organizations",
		Headers:   map[string]string{"Authorization": "Bearer " + signedToken(t, validClaims())},
	})
	require.NoError(t, err)

	_, err = dispatch(context.Background(), raw)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "Unauthorized")
}

func TestDispatch_RejectsUnimplementedFunctionType(t *testing.T) {
	t.Setenv("FUNCTION_TYPE", "not_a_declared_function")

	_, err := dispatch(context.Background(), json.RawMessage(`{}`))
	require.Error(t, err)
	assert.Contains(t, err.Error(), "not_a_declared_function")
}

func TestHTTPRequest_MapsEventToRequest(t *testing.T) {
	event := events.APIGatewayProxyRequest{
		HTTPMethod:            "GET",
		Path:                  "/organizations/org%23demo/users",
		QueryStringParameters: map[string]string{"limit": "10"},
		Headers:               map[string]string{"X-API-Key": "sk_test_key.secret"},
	}

	request, err := httpRequest(context.Background(), event)
	require.NoError(t, err)

	assert.Equal(t, http.MethodGet, request.Method)
	// The encoded tenant separator is decoded onto the path, not treated as a
	// URL fragment, so the router can match it.
	assert.Equal(t, "/organizations/org#demo/users", request.URL.Path)
	assert.Empty(t, request.URL.Fragment)
	assert.Equal(t, "10", request.URL.Query().Get("limit"))
	assert.Equal(t, "sk_test_key.secret", request.Header.Get("X-API-Key"))
}

// TestHTTPRequest_CopiesAuthorizerContext proves the Lambda adapter carries the
// authorizer's tenant and key identities onto the request context. The handlers
// read these exact string keys; without the copy the deployed path would lose
// the caller's organization or API-key identity and could not enforce or record
// it. Only the explicit allowlist is copied.
func TestHTTPRequest_CopiesAuthorizerContext(t *testing.T) {
	event := events.APIGatewayProxyRequest{
		HTTPMethod: "GET",
		Path:       "/organizations/org%23demo",
		RequestContext: events.APIGatewayProxyRequestContext{
			Authorizer: map[string]interface{}{
				"user_id":    "user#user123",
				"org_id":     "org#orgabc",
				"api_key_id": "key#abc",
				"ignored":    42,
			},
		},
	}

	request, err := httpRequest(context.Background(), event)
	require.NoError(t, err)

	assert.Equal(t, "user#user123", request.Context().Value("user_id"))
	assert.Equal(t, "org#orgabc", request.Context().Value("org_id"))
	assert.Equal(t, "key#abc", request.Context().Value("api_key_id"))
	// Non-string values are not copied.
	assert.Nil(t, request.Context().Value("ignored"))
}

func TestHTTPRequest_NoAuthorizerContext(t *testing.T) {
	request, err := httpRequest(context.Background(), events.APIGatewayProxyRequest{
		HTTPMethod: "GET",
		Path:       "/organizations/org%23demo",
	})
	require.NoError(t, err)

	assert.Nil(t, request.Context().Value("org_id"))
	assert.Nil(t, request.Context().Value("user_id"))
	assert.Nil(t, request.Context().Value("api_key_id"))
}

func TestRecorder_CapturesStatusHeadersAndBody(t *testing.T) {
	rec := &recorder{}
	rec.Header().Set("Content-Type", "application/json")
	rec.WriteHeader(http.StatusCreated)
	_, err := rec.Write([]byte(`{"ok":true}`))
	require.NoError(t, err)

	assert.Equal(t, http.StatusCreated, rec.statusCode())
	assert.Equal(t, `{"ok":true}`, rec.body.String())
	assert.Equal(t, "application/json", rec.firstHeaders()["Content-Type"])
}

func TestRecorder_ImplicitWriteIsOK(t *testing.T) {
	rec := &recorder{}
	_, err := rec.Write([]byte("hello"))
	require.NoError(t, err)
	assert.Equal(t, http.StatusOK, rec.statusCode())
}

// TestAPIKeyHandlerIsCachedPerExecutionEnvironment proves the authorizer reuses
// one handler — and therefore one process-local verifier — across warm
// invocations. The handler constructor performs no I/O, so this stays a
// lifecycle test rather than a DynamoDB test.
func TestAPIKeyHandlerIsCachedPerExecutionEnvironment(t *testing.T) {
	first, err := apiKeyHandler()
	require.NoError(t, err)
	second, err := apiKeyHandler()
	require.NoError(t, err)

	assert.Same(t, first, second, "warm invocations must share the API-key handler and its verifier")
	assert.NotNil(t, first)
}

func TestAuthorizeAPIKey_DeniesWithoutKey(t *testing.T) {
	// No key is present, so the denial happens before any database access.
	_, err := authorizeAPIKey(events.APIGatewayCustomAuthorizerRequestTypeRequest{
		MethodArn: "arn:aws:execute-api:us-east-1:123456789012:api/dev/GET/organizations",
	})
	require.Error(t, err)
}

// TestDispatch_RequestAuthorizerEventsAllowAndDeny drives the authorizers with
// the event the template actually configures. Both authorizers declare
// FunctionPayloadType: REQUEST, so API Gateway sends the REQUEST payload (path,
// method, headers) and never a TOKEN payload; this test uses that shape, with
// the method ARN of a route that inherits DefaultAuthorizer: JWTAuthorizer.
func TestDispatch_RequestAuthorizerEventsAllowAndDeny(t *testing.T) {
	t.Setenv("FUNCTION_TYPE", "jwt_authorizer")
	t.Setenv("JWT_SECRET", testJWTSecret)
	stubSessions(t, map[string]bool{testSessionID: true})

	// A default-authorized route: no Auth override in the template, so it runs
	// through JWTAuthorizer.
	const methodARN = "arn:aws:execute-api:us-east-1:123456789012:api/dev/GET/organizations/org%23demo/users"

	allowed, err := dispatch(context.Background(), requestAuthorizerEvent(t, methodARN, map[string]string{
		"Authorization": "Bearer " + signedToken(t, validClaims()),
	}))
	require.NoError(t, err)

	var response events.APIGatewayCustomAuthorizerResponse
	require.NoError(t, json.Unmarshal(allowed, &response))
	require.Len(t, response.PolicyDocument.Statement, 1)
	assert.Equal(t, "Allow", response.PolicyDocument.Statement[0].Effect)
	assert.Equal(t, []string{methodARN}, response.PolicyDocument.Statement[0].Resource)
	assert.Equal(t, "user#user123", response.PrincipalID)
	assert.Equal(t, "org#orgabc", response.Context["org_id"])

	denied := []struct {
		name    string
		headers map[string]string
	}{
		{"no authorization header at all", nil},
		{"empty token after the scheme", map[string]string{"Authorization": "Bearer "}},
		{"token naming no session", map[string]string{"Authorization": "Bearer " + signedToken(t, claimsWith(func(c *auth.Claims) { c.JTI = "no-such-session" }))}},
	}
	for _, tc := range denied {
		_, err := dispatch(context.Background(), requestAuthorizerEvent(t, methodARN, tc.headers))
		require.Errorf(t, err, "%s: a request without a usable token must be denied", tc.name)
		assert.Contains(t, err.Error(), "Unauthorized", "%s", tc.name)
	}
}

// requestAuthorizerEvent builds the REQUEST-type authorizer event the template
// produces, including the fields a real invocation carries.
func requestAuthorizerEvent(t *testing.T, methodARN string, headers map[string]string) json.RawMessage {
	t.Helper()
	raw, err := json.Marshal(events.APIGatewayCustomAuthorizerRequestTypeRequest{
		Type:                  "REQUEST",
		MethodArn:             methodARN,
		Resource:              "/organizations/org%23demo/users",
		Path:                  "/organizations/org%23demo/users",
		HTTPMethod:            "GET",
		Headers:               headers,
		QueryStringParameters: map[string]string{"limit": "10"},
	})
	require.NoError(t, err)
	return raw
}

// TestTemplate_DeclaresWhatTheEntrypointServes pins the deployment template to
// the entrypoint and to the removals this example makes: the authorizers must
// be REQUEST authorizers (the event shape dispatch decodes), the runtime must
// be the provided one the Makefile builds for, and the functions this example
// does not implement must not be declared at all.
func TestTemplate_DeclaresWhatTheEntrypointServes(t *testing.T) {
	template, err := os.ReadFile(filepath.Join("..", "..", "deployment", "template.yaml"))
	require.NoError(t, err)
	text := string(template)

	assert.Contains(t, text, "Runtime: provided.al2023")
	assert.NotContains(t, text, "go1.x", "go1.x is retired and ignores a bootstrap handler")
	assert.Equal(t, 2, strings.Count(text, "FunctionPayloadType: REQUEST"),
		"both authorizers must declare the REQUEST payload type the entrypoint decodes")
	assert.NotContains(t, text, "StripeSecretKey")
	assert.NotContains(t, text, "BillingFunction")
	assert.NotContains(t, text, "AuditCleanupFunction")
	assert.NotContains(t, text, "audit_cleanup")
	assert.NotContains(t, text, "FUNCTION_TYPE: billing")
}

// Scan row TT-AUTHORIZER-CACHE (the deployed authorizer-cache caveat preserved
// through M3-TT R4): API Gateway caches a successful authorizer result for
// `ReauthorizeEvery` seconds, so a session revoked — or an API key deleted —
// inside that window still authorized. Both authorizers resolve the credential
// against the stored record on every invocation and never cache a success, so the
// cache only ever buys the delay.
func TestReproAuthorizerCacheRevocationDelayIsDisabled(t *testing.T) {
	template, err := os.ReadFile(filepath.Join("..", "..", "deployment", "template.yaml"))
	require.NoError(t, err)
	text := string(template)

	assert.Equal(t, 2, strings.Count(text, "ReauthorizeEvery: 0"),
		"both authorizers must disable the API Gateway result cache so revocation is immediate")
	assert.NotContains(t, text, "ReauthorizeEvery: 300")
	assert.NotContains(t, text, "ReauthorizeEvery: 60")
}
