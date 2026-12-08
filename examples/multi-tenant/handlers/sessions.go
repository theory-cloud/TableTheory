package handlers

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"golang.org/x/crypto/bcrypt"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/auth"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
)

// A bearer token is the second half of a server-authoritative exchange. The
// first half is here: the server verifies a credential (a password at signup,
// invitation acceptance, or login) and only then creates the session row and
// mints the token that names it. Every entrypoint resolves that row before it
// trusts any claim, so a caller who learns the signing secret still cannot
// authenticate: they can sign a token, but they cannot create a session.

// sessionKeyPrefix and credentialKeyPrefix namespace the two rows this file
// owns inside the example's single table.
const (
	sessionKeyPrefix    = "session#"
	credentialKeyPrefix = "credential#"
	minPasswordLength   = 8
)

// sessionIDFor returns the session row's primary key for a token's jti.
func sessionIDFor(jti string) string { return sessionKeyPrefix + strings.TrimSpace(jti) }

// credentialIDFor returns the credential row's primary key for a user row.
func credentialIDFor(userRowID string) string {
	return credentialKeyPrefix + strings.TrimSpace(userRowID)
}

// SessionHandler issues and revokes the sessions that make a token meaningful.
type SessionHandler struct {
	db core.ExtendedDB
}

// NewSessionHandler creates a session handler over the shared store.
func NewSessionHandler(db core.ExtendedDB) *SessionHandler {
	return &SessionHandler{db: db}
}

// IsPublicRoute reports whether a request is one of the documented public
// exchanges. It is the single allow-list both entrypoints consult, so a route
// cannot be exempted from authentication ad hoc: making a route public is a
// change to this function, reviewed with its reason.
//
// Public routes are still logged, rate limited, and metered. "Public" means "no
// principal is required", never "no middleware runs".
func IsPublicRoute(r *http.Request) bool {
	if r == nil {
		return false
	}
	switch {
	case r.Method == http.MethodGet && r.URL.Path == "/health":
		return true
	case r.Method == http.MethodPost && r.URL.Path == "/organizations":
		// Public signup: creates one free organization and its owner.
		return true
	case r.Method == http.MethodPost && r.URL.Path == "/invitations/accept":
		// The invitation token is the credential for this exchange.
		return true
	case r.Method == http.MethodPost && r.URL.Path == "/sessions":
		// Email plus password exchange for a server-issued session.
		return true
	default:
		return false
	}
}

// sessionIDFromContext reads the resolved session identifier an entrypoint
// attached after it verified the token and loaded the session row.
func sessionIDFromContext(ctx context.Context) (string, bool) {
	value, ok := ctx.Value("session_id").(string)
	if !ok || strings.TrimSpace(value) == "" {
		return "", false
	}
	return value, true
}

// ResolveSession loads the session a verified token names and enforces its
// state. A missing, revoked, or expired session is refused, as is one whose
// stored tenant or user does not match the claims: a session authorizes one
// identity for one tenant, and nothing else.
func ResolveSession(db core.ExtendedDB, claims auth.Claims) (*models.Session, bool) {
	if db == nil || strings.TrimSpace(claims.JTI) == "" {
		return nil, false
	}

	var session models.Session
	if err := db.Model(&models.Session{}).
		Where("ID", "=", sessionIDFor(claims.JTI)).
		First(&session); err != nil {
		return nil, false
	}
	if session.Revoked {
		return nil, false
	}
	if session.ExpiresAt <= time.Now().Unix() {
		return nil, false
	}
	if normalizeOrgID(session.OrgID) != normalizeOrgID(claims.OrgID) {
		return nil, false
	}
	if normalizeUserID(session.UserID) != normalizeUserID(claims.Subject) {
		return nil, false
	}
	if session.JTI != "" && session.JTI != claims.JTI {
		return nil, false
	}
	return &session, true
}

// normalizeUserID trims a user identifier and ensures it carries the example's
// "user#" prefix, so stored rows, claims, and context values compare the same.
func normalizeUserID(userID string) string {
	userID = strings.TrimSpace(userID)
	if userID == "" || strings.HasPrefix(userID, "user#") {
		return userID
	}
	return "user#" + userID
}

// IssueSession exchanges an organization slug, an email, and a password for a
// server-issued session and its bearer token. Every failure reason is reported
// as the same 401 so a caller cannot use this endpoint to discover which
// organizations, users, or passwords exist.
func (h *SessionHandler) IssueSession(w http.ResponseWriter, r *http.Request) {
	var req struct {
		OrgSlug  string `json:"org_slug"`
		Email    string `json:"email"`
		Password string `json:"password"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	req.OrgSlug = strings.TrimSpace(req.OrgSlug)
	req.Email = strings.TrimSpace(req.Email)
	if req.OrgSlug == "" || req.Email == "" || req.Password == "" {
		http.Error(w, "org_slug, email, and password are required", http.StatusBadRequest)
		return
	}

	// An unconfigured signing secret is a deployment fault, not a caller fault:
	// refuse to mint a token rather than fall back to any default.
	secret, err := auth.Secret()
	if err != nil {
		http.Error(w, "session signing is not configured", http.StatusServiceUnavailable)
		return
	}

	user, ok := h.authenticate(req.OrgSlug, req.Email, req.Password)
	if !ok {
		http.Error(w, "invalid credentials", http.StatusUnauthorized)
		return
	}

	session, token, err := issueSession(h.db, secret, user)
	if err != nil {
		http.Error(w, "failed to issue session", http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]any{
		"token":      token,
		"session_id": session.ID,
		"expires_at": session.ExpiresAt,
		"user": map[string]any{
			"user_id": user.UserID,
			"org_id":  user.OrgID,
			"role":    user.Role,
		},
	})
}

// RevokeSession revokes the caller's own session. The token stays unforgeable
// but stops being identity: every later request that names it is refused.
func (h *SessionHandler) RevokeSession(w http.ResponseWriter, r *http.Request) {
	sessionID, ok := sessionIDFromContext(r.Context())
	if !ok {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}

	var session models.Session
	if err := h.db.Model(&models.Session{}).Where("ID", "=", sessionID).First(&session); err != nil {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	session.Revoked = true
	session.RevokedAt = time.Now()
	if err := h.db.Model(&session).Update(); err != nil {
		http.Error(w, "failed to revoke session", http.StatusInternalServerError)
		return
	}

	w.WriteHeader(http.StatusNoContent)
}

// authenticate resolves the organization, the active user, and the stored
// password verifier, then compares the password. A missing row anywhere is the
// same "not authenticated" answer, and the bcrypt comparison still runs against
// a dummy hash when the user is unknown so the response time does not disclose
// whether an account exists.
func (h *SessionHandler) authenticate(orgSlug, email, password string) (*models.User, bool) {
	var org models.Organization
	if err := h.db.Model(&models.Organization{}).
		Where("Slug", "=", orgSlug).
		First(&org); err != nil {
		compareDummyPassword(password)
		return nil, false
	}

	var user models.User
	if err := h.db.Model(&models.User{}).
		Where("OrgEmail", "=", fmt.Sprintf("%s#%s", normalizeOrgID(org.ID), email)).
		First(&user); err != nil || user.Status != models.UserStatusActive {
		compareDummyPassword(password)
		return nil, false
	}

	var credential models.Credential
	if err := h.db.Model(&models.Credential{}).
		Where("ID", "=", credentialIDFor(user.ID)).
		First(&credential); err != nil {
		compareDummyPassword(password)
		return nil, false
	}
	if bcrypt.CompareHashAndPassword([]byte(credential.PasswordHash), []byte(password)) != nil {
		return nil, false
	}
	return &user, true
}

// dummyPasswordHash is the cost of an unknown account. It is generated once from
// a value no caller supplies, so comparing against it cannot be shortcut.
var dummyPasswordHash = mustHashPassword("tabletheory-multi-tenant-dummy-password")

func mustHashPassword(password string) []byte {
	hash, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
	if err != nil {
		// bcrypt only fails on inputs it cannot process; a constant below the
		// length limit cannot, so reaching here means the dependency is broken.
		panic(fmt.Sprintf("hash static password: %v", err))
	}
	return hash
}

// compareDummyPassword keeps the unknown-account path as expensive as the known
// one.
func compareDummyPassword(password string) {
	_ = bcrypt.CompareHashAndPassword(dummyPasswordHash, []byte(password))
}

// storeCredential writes the password verifier for a user row. It is called at
// signup and at invitation acceptance, the two moments the example learns a
// password, and never returns the verifier.
func storeCredential(db core.ExtendedDB, user *models.User, password string) error {
	if db == nil || user == nil {
		return fmt.Errorf("credential requires a store and a user")
	}
	hash, err := bcrypt.GenerateFromPassword([]byte(password), bcrypt.DefaultCost)
	if err != nil {
		return fmt.Errorf("hash password: %w", err)
	}
	credential := &models.Credential{
		ID:           credentialIDFor(user.ID),
		OrgID:        user.OrgID,
		UserID:       user.UserID,
		PasswordHash: string(hash),
	}
	if err := db.Model(credential).Create(); err != nil {
		return fmt.Errorf("store credential: %w", err)
	}
	return nil
}

// issueSession creates the session row for an authenticated user and mints the
// token that names it.
func issueSession(db core.ExtendedDB, secret string, user *models.User) (*models.Session, string, error) {
	if db == nil || user == nil {
		return nil, "", fmt.Errorf("session requires a store and a user")
	}
	jti, err := auth.NewSessionID()
	if err != nil {
		return nil, "", err
	}
	now := time.Now()
	expiresAt := now.Add(auth.SessionTTL)
	session := &models.Session{
		ID:        sessionIDFor(jti),
		OrgID:     normalizeOrgID(user.OrgID),
		UserID:    normalizeUserID(user.UserID),
		JTI:       jti,
		Issuer:    auth.Issuer,
		Audience:  auth.Audience,
		IssuedAt:  now.UTC(),
		ExpiresAt: expiresAt.Unix(),
	}
	if err := db.Model(session).Create(); err != nil {
		return nil, "", fmt.Errorf("create session: %w", err)
	}

	token, err := auth.Sign(secret, auth.Claims{
		Subject:   session.UserID,
		OrgID:     session.OrgID,
		Issuer:    auth.Issuer,
		Audience:  auth.Audience,
		JTI:       jti,
		IssuedAt:  now.Unix(),
		ExpiresAt: expiresAt.Unix(),
	})
	if err != nil {
		return nil, "", err
	}
	return session, token, nil
}
