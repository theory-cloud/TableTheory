package main

// Real-DynamoDB coverage for the usage rows metering writes.
//
// The handler-level reproductions under handlers/ use an in-memory store, and an
// in-memory store accepts an item DynamoDB rejects: a sparse secondary-index key
// written as an empty string is a ValidationException, so a usage row whose
// project or API-key attribution is empty cannot be stored that way at all.
// These tests therefore drive the real chain main serves (newLocalHandler) into
// DynamoDB Local and read back what was actually persisted, which is the only
// place the difference between "absent" and "empty" is visible.

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
	"golang.org/x/crypto/bcrypt"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/auth"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/internal/testdb"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/internal/dynamodbprobe"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

// TestMain points this entrypoint's tests at the local DynamoDB endpoint and
// supplies the placeholder AWS credentials the SDK requires. Every fixture
// refuses a non-loopback endpoint, so these tests never reach hosted AWS.
func TestMain(m *testing.M) {
	// This package's tables are its own: the namespace is declared before anything
	// provisions a table, so a parallel `go test ./...` cannot have another package
	// delete a table this one is using (S923-R0-1 / THE-3859).
	testdb.Scope("cmd-local")

	if strings.TrimSpace(os.Getenv("DYNAMODB_ENDPOINT")) == "" {
		endpoint := strings.TrimSpace(os.Getenv("AWS_ENDPOINT_URL"))
		if endpoint == "" {
			endpoint = dynamodbprobe.DefaultEndpoint
		}
		_ = os.Setenv("DYNAMODB_ENDPOINT", endpoint)
	}
	if strings.TrimSpace(os.Getenv("REGION")) == "" && strings.TrimSpace(os.Getenv("AWS_REGION")) == "" {
		_ = os.Setenv("AWS_REGION", "us-east-1")
	}
	_ = os.Setenv("AWS_ACCESS_KEY_ID", "dummy")
	_ = os.Setenv("AWS_SECRET_ACCESS_KEY", "dummy")

	code := m.Run()
	// Delete exactly the tables this package created, after every test has run:
	// a failing test still cleans up, and a table this package merely adopted is
	// left where it is.
	if err := testdb.DropOwned(); err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "owned table cleanup: %v\n", err)
		if code == 0 {
			code = 1
		}
	}
	os.Exit(code)
}

// meteringStore opens a TableTheory handle on the loopback DynamoDB endpoint and
// ensures every table the entrypoint's routes touch exists.
func meteringStore(t *testing.T) core.ExtendedDB {
	t.Helper()

	endpoint := strings.TrimSpace(os.Getenv("DYNAMODB_ENDPOINT"))
	require.True(t, isLoopbackDynamoDBEndpoint(endpoint),
		"the metering fixtures require a loopback DynamoDB endpoint, got %q", endpoint)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	require.NoError(t, dynamodbprobe.CheckEndpoint(ctx, endpoint),
		"DynamoDB Local must be reachable at %s", endpoint)

	db, err := tabletheory.New(session.Config{Region: "us-east-1", Endpoint: endpoint})
	require.NoError(t, err)

	// The tables this run creates are deleted when the package finishes; a table
	// that already exists is adopted and never deleted.
	testdb.Provision(t, db,
		&models.Organization{},
		&models.User{},
		&models.Project{},
		&models.Resource{},
		&models.APIKey{},
		&models.AuditLog{},
		&models.Invitation{},
		&models.UsageReport{},
		&models.Session{},
		&models.Credential{},
		&models.RateLimitWindow{},
	)

	return db
}

// meteringTenant is one isolated organization with the durable identities both
// credential kinds need: an active owner with a password, a project, a key
// scoped to that project, and an organization-wide key.
type meteringTenant struct {
	db core.ExtendedDB

	orgID       string
	slug        string
	ownerID     string
	ownerEmail  string
	ownerPass   string
	projectID   string
	scopedKeyID string
	scopedKey   string
	orgKeyID    string
	orgKey      string
}

// newMeteringTenant writes one isolated tenant into the real store. The nonce in
// every identifier keeps concurrently running tests and previous runs apart.
func newMeteringTenant(t *testing.T, db core.ExtendedDB) *meteringTenant {
	t.Helper()

	// The credential exchange below mints a token, and minting needs the
	// deployment's signing secret. A test supplies its own per-run value: the
	// example ships none, and inheriting whatever the shell happens to export
	// would make this fixture depend on ambient state instead of on the code.
	t.Setenv(auth.EnvSecret, newTestSigningSecret(t))

	nonce := strconv.FormatInt(time.Now().UnixNano(), 36)
	tenant := &meteringTenant{
		db:          db,
		orgID:       "org#m3r4-" + nonce,
		slug:        "m3r4-" + nonce,
		ownerID:     "user#owner-" + nonce,
		ownerEmail:  "owner-" + nonce + "@m3r4.example.test",
		ownerPass:   "m3r4-owner-password",
		projectID:   "project#m3r4-" + nonce,
		scopedKeyID: "key#scoped-" + nonce,
		orgKeyID:    "key#org-" + nonce,
	}

	require.NoError(t, db.Model(&models.Organization{
		ID:     tenant.orgID,
		Slug:   tenant.slug,
		Name:   "M3 R4 Tenant",
		Plan:   models.PlanFree,
		Status: "active",
	}).Create())

	require.NoError(t, db.Model(&models.User{
		ID:       tenant.orgID + "#" + tenant.ownerID,
		OrgID:    tenant.orgID,
		UserID:   tenant.ownerID,
		Email:    tenant.ownerEmail,
		OrgEmail: tenant.orgID + "#" + tenant.ownerEmail,
		Role:     models.RoleOwner,
		Status:   models.UserStatusActive,
	}).Create())

	verifier, err := bcrypt.GenerateFromPassword([]byte(tenant.ownerPass), bcrypt.MinCost)
	require.NoError(t, err)
	require.NoError(t, db.Model(&models.Credential{
		ID:           "credential#" + tenant.orgID + "#" + tenant.ownerID,
		OrgID:        tenant.orgID,
		UserID:       tenant.ownerID,
		PasswordHash: string(verifier),
		UpdatedAt:    time.Now().UTC(),
	}).Create())

	require.NoError(t, db.Model(&models.Project{
		ID:          tenant.orgID + "#" + tenant.projectID,
		OrgID:       tenant.orgID,
		ProjectID:   tenant.projectID,
		Name:        "M3 R4 Project",
		ProjectName: "M3 R4 Project",
		Status:      "active",
		CreatedBy:   tenant.ownerID,
	}).Create())

	tenant.scopedKey = tenant.createKey(t, tenant.scopedKeyID, tenant.projectID)
	tenant.orgKey = tenant.createKey(t, tenant.orgKeyID, "")
	return tenant
}

// createKey stores one active key and returns the wire form a caller presents.
func (f *meteringTenant) createKey(t *testing.T, keyID, projectID string) string {
	t.Helper()

	secret := "s3cret-" + strings.TrimPrefix(keyID, "key#")
	hash, err := bcrypt.GenerateFromPassword([]byte(secret), bcrypt.MinCost)
	require.NoError(t, err)

	require.NoError(t, f.db.Model(&models.APIKey{
		ID:        f.orgID + "#" + keyID,
		OrgID:     f.orgID,
		KeyID:     keyID,
		KeyHash:   string(hash),
		ProjectID: projectID,
		RateLimit: 1000,
		Active:    true,
	}).Create())

	return "sk_test_" + strings.TrimPrefix(keyID, "key#") + "." + secret
}

// signIn performs the example's real credential exchange, so the token the
// tests present is the one the server issued rather than one a test signed.
func (f *meteringTenant) signIn(t *testing.T, handler http.Handler) string {
	t.Helper()

	body, err := json.Marshal(map[string]string{
		"org_slug": f.slug,
		"email":    f.ownerEmail,
		"password": f.ownerPass,
	})
	require.NoError(t, err)

	recorder := meteringCall(t, handler, http.MethodPost, "/sessions", "", "", string(body))
	require.Equal(t, http.StatusOK, recorder.Code, recorder.Body.String())

	var issued struct {
		Token string `json:"token"`
	}
	require.NoError(t, json.Unmarshal(recorder.Body.Bytes(), &issued))
	require.NotEmpty(t, issued.Token, "the credential exchange must mint a token")
	return issued.Token
}

// usageRows returns every usage row metering has written for this tenant.
func (f *meteringTenant) usageRows(t *testing.T) []models.Resource {
	t.Helper()

	var rows []models.Resource
	require.NoError(t, f.db.Model(&models.Resource{}).Where("OrgID", "=", f.orgID).All(&rows),
		"reading the tenant's usage rows must succeed")
	return rows
}

// projectUsage asks the project index which rows it holds for one project. A
// row whose project attribution was omitted is not a member, which is what
// makes the index sparse; a row stored with an empty-string key would never
// have been written at all.
func (f *meteringTenant) projectUsage(t *testing.T, projectID string) []models.Resource {
	t.Helper()

	var rows []models.Resource
	require.NoError(t, f.db.Model(&models.Resource{}).
		Index("gsi-project-resources").
		Where("ProjectID", "=", projectID).
		All(&rows), "querying the project usage index must succeed")
	return rows
}

// keyUsage asks the API-key index which rows it holds for one key.
func (f *meteringTenant) keyUsage(t *testing.T, keyID string) []models.Resource {
	t.Helper()

	var rows []models.Resource
	require.NoError(t, f.db.Model(&models.Resource{}).
		Index("gsi-apikey-usage").
		Where("APIKeyID", "=", keyID).
		All(&rows), "querying the API-key usage index must succeed")
	return rows
}

// meteringCall serves one request through the handler main serves, presenting the
// credential a real caller would.
func meteringCall(t *testing.T, handler http.Handler, method, path, token, apiKey, body string) *httptest.ResponseRecorder {
	t.Helper()

	request := httptest.NewRequest(method, path, strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	if apiKey != "" {
		request.Header.Set("X-API-Key", apiKey)
	}
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, request)
	return recorder
}

// orgPath builds a request path for this tenant's organization.
func (f *meteringTenant) orgPath(parts ...string) string {
	segments := append([]string{"/organizations", url.PathEscape(f.orgID)}, parts...)
	return strings.Join(segments, "/")
}

// TestReproADV_M3TT_R3_01SparseUsageKeysAreOmittedThroughTheLocalEntrypoint is
// the failing-first reproduction for ADV-M3TT-R3-01 at this entrypoint.
//
// Four served combinations must each persist exactly one usage row: a session on
// a projectless route, a session on a project-bearing route, an API key on a
// projectless route, and an API key on a project-bearing route. The row must
// carry a project attribution only when the request named a project and an API
// key attribution only when the caller presented a key; the attribution that
// does not apply must be absent, not empty.
//
// Before the fix the model declared those two index keys as sparse but did not
// omit them, so every projectless row was written with an empty-string
// secondary-index key. DynamoDB rejects that item, the metered write failed, and
// the failure was discarded: the request was served and nothing was billed.
func TestReproADV_M3TT_R3_01SparseUsageKeysAreOmittedThroughTheLocalEntrypoint(t *testing.T) {
	tenant := newMeteringTenant(t, meteringStore(t))
	handler := newLocalHandler(tenant.db)
	token := tenant.signIn(t, handler)

	require.Empty(t, tenant.usageRows(t), "the tenant must start with no billed usage")

	// 1. Session-authenticated, projectless.
	recorder := meteringCall(t, handler, http.MethodGet, tenant.orgPath(), token, "", "")
	require.Equal(t, http.StatusOK, recorder.Code, recorder.Body.String())
	rows := tenant.usageRows(t)
	require.Len(t, rows, 1, "a served session read must persist exactly one usage row")
	require.Empty(t, rows[0].ProjectID, "a projectless request must not attribute a project")
	require.Empty(t, rows[0].APIKeyID, "a session request must not attribute an API key")
	require.Equal(t, tenant.ownerID, rows[0].UserID, "the row must name the user that made the request")

	// The projectless row is a member of neither sparse index.
	require.Empty(t, tenant.projectUsage(t, tenant.projectID),
		"a projectless row must not appear in the project usage index")
	require.Empty(t, tenant.keyUsage(t, tenant.orgKeyID),
		"a session row must not appear in the API-key usage index")

	// 2. Session-authenticated, project-bearing.
	recorder = meteringCall(t, handler, http.MethodGet,
		tenant.orgPath("projects", url.PathEscape(tenant.projectID)), token, "", "")
	require.Equal(t, http.StatusOK, recorder.Code, recorder.Body.String())
	rows = tenant.usageRows(t)
	require.Len(t, rows, 2, "a served project read must persist exactly one more usage row")
	require.Len(t, tenant.rowsWithProject(rows, tenant.projectID), 1,
		"exactly one row must carry the project the request named")
	require.Equal(t, tenant.projectID, tenant.projectUsage(t, tenant.projectID)[0].ProjectID,
		"a project-bearing row must be indexed under the project the request named")
	require.Empty(t, tenant.keyUsage(t, tenant.orgKeyID),
		"a session row must not appear in the API-key usage index")

	// 3. API key, projectless. The key is bound to the organization, the route is
	// not project-scoped, and the route's own authorization answer is the
	// handler's; metering runs before the handler, so the request is billed with
	// the key and no project.
	recorder = meteringCall(t, handler, http.MethodGet, tenant.orgPath(), "", tenant.orgKey, "")
	require.Equal(t, http.StatusForbidden, recorder.Code,
		"an API-key caller has no user row, so the organization read itself is refused")
	rows = tenant.usageRows(t)
	require.Len(t, rows, 3, "a served API-key request must persist exactly one usage row")
	keyRows := tenant.rowsWithKey(rows, tenant.orgKeyID)
	require.Len(t, keyRows, 1, "exactly one row must name the organization-wide key")
	require.Empty(t, keyRows[0].ProjectID, "an organization-wide key must not attribute a project")
	require.Len(t, tenant.rowsWithProject(rows, tenant.projectID), 1,
		"a projectless key row must not join the project's usage")

	// 4. API key, project-bearing.
	recorder = meteringCall(t, handler, http.MethodGet,
		tenant.orgPath("projects", url.PathEscape(tenant.projectID)), "", tenant.scopedKey, "")
	require.Equal(t, http.StatusOK, recorder.Code, recorder.Body.String())
	rows = tenant.usageRows(t)
	require.Len(t, rows, 4, "a served scoped-key read must persist exactly one usage row")

	scopedRows := tenant.rowsWithKey(rows, tenant.scopedKeyID)
	require.Len(t, scopedRows, 1, "exactly one row must name the scoped key")
	require.Equal(t, tenant.projectID, scopedRows[0].ProjectID,
		"a project-bearing key row must carry its project attribution")
	require.Len(t, tenant.rowsWithProject(rows, tenant.projectID), 2,
		"both project-bearing rows must carry the project")
	require.Len(t, tenant.projectUsage(t, tenant.projectID), 2,
		"both project-bearing rows must be indexed under their project")
	require.Len(t, tenant.keyUsage(t, tenant.scopedKeyID), 1,
		"a scoped-key row must be indexed under its key")
}

// rowsWithProject returns the usage rows attributed to one project.
func (f *meteringTenant) rowsWithProject(rows []models.Resource, projectID string) []models.Resource {
	matched := make([]models.Resource, 0, len(rows))
	for _, row := range rows {
		if row.ProjectID == projectID {
			matched = append(matched, row)
		}
	}
	return matched
}

// rowsWithKey returns the usage rows attributed to one API key.
func (f *meteringTenant) rowsWithKey(rows []models.Resource, keyID string) []models.Resource {
	matched := make([]models.Resource, 0, len(rows))
	for _, row := range rows {
		if row.APIKeyID == keyID {
			matched = append(matched, row)
		}
	}
	return matched
}

// newTestSigningSecret mints one signing secret for this run. It is never a
// checked-in constant: a fixture value that appeared in the repository would be
// a credential an attacker could present, which is the defect this example
// exists to demonstrate the absence of.
func newTestSigningSecret(t *testing.T) string {
	t.Helper()

	raw := make([]byte, 32)
	_, err := rand.Read(raw)
	require.NoError(t, err)
	return hex.EncodeToString(raw)
}

// isLoopbackDynamoDBEndpoint reports whether the endpoint is the local harness.
func isLoopbackDynamoDBEndpoint(endpoint string) bool {
	// The shared definition: loopback, or the gateway of the container this
	// process runs in. A container floor proof reaches the local backend through
	// that gateway, and no other name is local.
	return testdb.IsLocalEndpoint(endpoint)
}
