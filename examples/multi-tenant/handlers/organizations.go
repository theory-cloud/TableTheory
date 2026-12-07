package handlers

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/mux"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	derrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// OrganizationHandler handles organization-related requests
type OrganizationHandler struct {
	db core.ExtendedDB
}

// NewOrganizationHandler creates a new organization handler
func NewOrganizationHandler(db core.ExtendedDB) *OrganizationHandler {
	return &OrganizationHandler{db: db}
}

// normalizeOrgID trims an organization identifier and ensures it carries the
// example's "org#" prefix, so URL parameters, context values, and stored IDs
// compare consistently. An empty input stays empty.
func normalizeOrgID(orgID string) string {
	orgID = strings.TrimSpace(orgID)
	if orgID == "" || strings.HasPrefix(orgID, "org#") {
		return orgID
	}
	return "org#" + orgID
}

// orgIDFromContext reads the organization the caller's token is bound to. It
// type-asserts safely (no panic) and reports false when the value is absent or
// blank, which callers treat as "not authorized for any organization".
func orgIDFromContext(ctx context.Context) (string, bool) {
	value, ok := ctx.Value("org_id").(string)
	if !ok || strings.TrimSpace(value) == "" {
		return "", false
	}
	return value, true
}

// userIDFromContext reads the authenticated user ID from the request context,
// reporting false instead of panicking when it is absent. Handlers use it in
// place of a bare type assertion on Context().Value("user_id").
func userIDFromContext(ctx context.Context) (string, bool) {
	value, ok := ctx.Value("user_id").(string)
	if !ok || strings.TrimSpace(value) == "" {
		return "", false
	}
	return value, true
}

// redactOrganization returns a copy of org with the fields a caller must never
// see cleared: billing details, the subscription ID, and the webhook secret.
// The struct's json tags drive both the HTTP response and the DynamoDB
// attribute names, so redaction happens on a copy rather than by hiding fields.
// The input is left untouched.
func redactOrganization(org *models.Organization) *models.Organization {
	if org == nil {
		return nil
	}
	redacted := *org
	redacted.BillingInfo = models.BillingInfo{}
	redacted.SubscriptionID = ""
	redacted.Settings.WebhookSecret = ""
	return &redacted
}

// redactOrganizations applies redactOrganization to each element in place,
// preserving a nil slice as nil so an empty listing still encodes as null.
func redactOrganizations(orgs []models.Organization) []models.Organization {
	for i := range orgs {
		orgs[i] = *redactOrganization(&orgs[i])
	}
	return orgs
}

// CreateOrganization creates a new organization
func (h *OrganizationHandler) CreateOrganization(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Name          string `json:"name"`
		Slug          string `json:"slug"`
		OwnerEmail    string `json:"owner_email"`
		OwnerPassword string `json:"owner_password"`
		Plan          string `json:"plan"`
		Domain        string `json:"domain,omitempty"`
	}

	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	// Validate required fields. Signup establishes the owner's credential: the
	// example has no other way to learn a password, and an organization whose
	// owner can never sign in is not a usable account.
	if req.Name == "" || req.Slug == "" || req.OwnerEmail == "" {
		http.Error(w, "name, slug, and owner_email are required", http.StatusBadRequest)
		return
	}
	if len(req.OwnerPassword) < minPasswordLength {
		http.Error(w, "owner_password must be at least 8 characters", http.StatusBadRequest)
		return
	}

	// Plan assignment is a server decision. Signup is public, so a
	// caller-supplied plan would be an escalation path straight to the
	// unlimited tier; the only plan a stranger may create is the free one, and
	// a paid plan arrives through AssignPlan after billing is on file.
	if plan := strings.TrimSpace(req.Plan); plan != "" && plan != models.PlanFree {
		http.Error(w, "plan assignment is a server decision; signup creates a free organization", http.StatusForbidden)
		return
	}
	req.Plan = models.PlanFree
	limits := getPlanLimits(models.PlanFree)

	// Check if slug exists
	var existing models.Organization
	if err := h.db.Model(&models.Organization{}).
		Where("Slug", "=", req.Slug).
		First(&existing); err == nil {
		http.Error(w, "organization with this slug already exists", http.StatusConflict)
		return
	} else if err != derrors.ErrItemNotFound {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	// Create organization
	org := &models.Organization{
		ID:     fmt.Sprintf("org#%s", uuid.New().String()),
		Slug:   req.Slug,
		Name:   req.Name,
		Domain: req.Domain,
		Plan:   req.Plan,
		Status: "active",
		Settings: models.OrgSettings{
			AllowSignup:    true,
			RequireMFA:     false,
			DefaultRole:    models.RoleMember,
			SessionTimeout: 60,
		},
		Limits: limits,
		BillingInfo: models.BillingInfo{
			BillingEmail: req.OwnerEmail,
		},
	}

	// Save organization
	if err := h.db.Model(org).Create(); err != nil {
		if strings.Contains(err.Error(), "already exists") {
			http.Error(w, "organization with this slug already exists", http.StatusConflict)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	// Create owner user
	ownerID := uuid.New().String()
	owner := &models.User{
		ID:       fmt.Sprintf("org#%s#user#%s", strings.TrimPrefix(org.ID, "org#"), ownerID),
		OrgID:    org.ID,
		UserID:   fmt.Sprintf("user#%s", ownerID),
		Email:    req.OwnerEmail,
		OrgEmail: fmt.Sprintf("%s#%s", org.ID, req.OwnerEmail),
		Role:     models.RoleOwner,
		Status:   "active",
		Permissions: []string{
			"org:manage",
			"users:manage",
			"projects:manage",
			"billing:manage",
		},
	}

	if err := h.db.Model(owner).Create(); err != nil {
		// Rollback organization creation
		h.db.Model(org).Delete()
		http.Error(w, fmt.Sprintf("failed to create owner user: %v", err), http.StatusInternalServerError)
		return
	}
	if err := storeCredential(h.db, owner, req.OwnerPassword); err != nil {
		h.db.Model(owner).Delete()
		h.db.Model(org).Delete()
		http.Error(w, "failed to store owner credentials", http.StatusInternalServerError)
		return
	}

	// Update organization with owner ID
	org.OwnerID = owner.UserID
	org.UserCount = 1
	if err := h.db.Model(org).Update(); err != nil {
		http.Error(w, "failed to update organization", http.StatusInternalServerError)
		return
	}

	// Log audit event
	h.logAuditEvent(org.ID, owner.UserID, "create", "organization", org.ID, nil, true, "")

	// Return created organization
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(redactOrganization(org))
}

// GetOrganization retrieves an organization by ID. A caller may only read the
// organization its token is bound to: the binding is checked before any database
// access, so an unbound caller is refused outright and a request for another
// tenant is indistinguishable from one for a tenant that does not exist.
func (h *OrganizationHandler) GetOrganization(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	orgID := normalizeOrgID(vars["org_id"])

	boundOrgID, ok := orgIDFromContext(r.Context())
	if !ok {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	if normalizeOrgID(boundOrgID) != orgID {
		// Do not reveal whether the requested organization exists.
		http.Error(w, "organization not found", http.StatusNotFound)
		return
	}
	if _, _, ok := callerOrgUser(h.db, r.Context()); !ok {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}

	var org models.Organization
	if err := h.db.Model(&models.Organization{}).
		Where("ID", "=", orgID).
		First(&org); err != nil {
		if err == derrors.ErrItemNotFound {
			http.Error(w, "organization not found", http.StatusNotFound)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(redactOrganization(&org))
}

// UpdateOrganizationSettings updates organization settings. Like GetOrganization
// it enforces, before any mutation, that the URL organization matches the one
// the caller's token is bound to, and it reads the acting user through a safe
// accessor rather than a bare type assertion.
func (h *OrganizationHandler) UpdateOrganizationSettings(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	orgID := normalizeOrgID(vars["org_id"])

	boundOrgID, ok := orgIDFromContext(r.Context())
	if !ok {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	if normalizeOrgID(boundOrgID) != orgID {
		http.Error(w, "organization not found", http.StatusNotFound)
		return
	}

	_, userID, ok := requireOrganizationRole(w, h.db, r, models.RoleOwner, models.RoleAdmin)
	if !ok {
		return
	}

	var settings models.OrgSettings
	if err := json.NewDecoder(r.Body).Decode(&settings); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	// Get current organization
	var org models.Organization
	if err := h.db.Model(&models.Organization{}).
		Where("ID", "=", orgID).
		First(&org); err != nil {
		if err == derrors.ErrItemNotFound {
			http.Error(w, "organization not found", http.StatusNotFound)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	// Track changes for audit log
	changes := make(map[string]models.Change)
	if settings.RequireMFA != org.Settings.RequireMFA {
		changes["require_mfa"] = models.Change{
			From: org.Settings.RequireMFA,
			To:   settings.RequireMFA,
		}
	}

	// Update settings
	org.Settings = settings
	if err := h.db.Model(&org).Update(); err != nil {
		http.Error(w, "failed to update organization", http.StatusInternalServerError)
		return
	}

	// Log audit event
	h.logAuditEvent(orgID, userID, "update", "organization_settings", orgID, changes, true, "")

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(redactOrganization(&org))
}

// AssignPlan applies a plan to an organization on the server's authority. It is
// the only way an organization leaves the free tier: the caller must be the
// organization's owner, and the organization must already carry a billing
// customer written by the billing path. A caller can request a plan; it cannot
// grant itself one.
func (h *OrganizationHandler) AssignPlan(w http.ResponseWriter, r *http.Request) {
	orgID := normalizeOrgID(mux.Vars(r)["org_id"])

	boundOrgID, ok := orgIDFromContext(r.Context())
	if !ok {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	if normalizeOrgID(boundOrgID) != orgID {
		http.Error(w, "organization not found", http.StatusNotFound)
		return
	}

	_, userID, ok := requireOrganizationRole(w, h.db, r, models.RoleOwner)
	if !ok {
		return
	}

	var req struct {
		Plan string `json:"plan"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}
	plan := strings.TrimSpace(req.Plan)
	if !isKnownPlan(plan) {
		http.Error(w, "unknown plan", http.StatusBadRequest)
		return
	}

	var org models.Organization
	if err := h.db.Model(&models.Organization{}).
		Where("ID", "=", orgID).
		First(&org); err != nil {
		if err == derrors.ErrItemNotFound {
			http.Error(w, "organization not found", http.StatusNotFound)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	if err := assignPlan(h.db, &org, plan); err != nil {
		http.Error(w, err.Error(), http.StatusForbidden)
		return
	}

	h.logAuditEvent(orgID, userID, "update", "organization_plan", orgID,
		map[string]models.Change{"plan": {From: org.Plan, To: plan}}, true, "")

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(redactOrganization(&org))
}

// assignPlan is the server's plan authority: it refuses a paid plan for an
// organization with no billing customer on file and otherwise applies the plan
// and its limits. It is deliberately the only writer of a plan's limits.
func assignPlan(db core.ExtendedDB, org *models.Organization, plan string) error {
	if org == nil {
		return fmt.Errorf("organization is required")
	}
	if !isKnownPlan(plan) {
		return fmt.Errorf("unknown plan")
	}
	if plan != models.PlanFree && strings.TrimSpace(org.BillingInfo.CustomerID) == "" {
		return fmt.Errorf("billing verification is required before a paid plan is assigned")
	}

	previous := org.Plan
	org.Plan = plan
	org.Limits = getPlanLimits(plan)
	if plan == models.PlanFree {
		org.TrialEndsAt = time.Time{}
	} else {
		org.TrialEndsAt = time.Now().AddDate(0, 0, 14)
	}
	if err := db.Model(org).Update(); err != nil {
		org.Plan = previous
		return fmt.Errorf("failed to assign plan")
	}
	return nil
}

// isKnownPlan reports whether a plan name is one this example defines.
func isKnownPlan(plan string) bool {
	switch plan {
	case models.PlanFree, models.PlanStarter, models.PlanPro, models.PlanEnterprise:
		return true
	default:
		return false
	}
}

// ListOrganizations lists the organizations the caller is a member of. The route
// is not bound to one organization URL, so membership — not authentication
// alone — is what scopes it: the caller's stored user row names the email whose
// memberships are read, and only those organizations are returned. A
// suspended, invited, deleted, or missing user principal is refused before any
// tenant is read.
func (h *OrganizationHandler) ListOrganizations(w http.ResponseWriter, r *http.Request) {
	caller, _, ok := callerOrgUser(h.db, r.Context())
	if !ok {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}

	orgIDs, ok := h.memberOrganizationIDs(caller)
	if !ok {
		http.Error(w, "failed to read memberships", http.StatusInternalServerError)
		return
	}
	if len(orgIDs) == 0 {
		// A principal with no membership sees no tenant, not every tenant.
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode([]models.Organization{})
		return
	}

	status := r.URL.Query().Get("status")
	plan := r.URL.Query().Get("plan")

	orgs := make([]models.Organization, 0, len(orgIDs))
	for _, orgID := range orgIDs {
		var org models.Organization
		if err := h.db.Model(&models.Organization{}).
			Where("ID", "=", orgID).
			First(&org); err != nil {
			if err == derrors.ErrItemNotFound {
				// A stale membership row is not an error and not a listing entry.
				continue
			}
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		if status != "" && org.Status != status {
			continue
		}
		if plan != "" && org.Plan != plan {
			continue
		}
		orgs = append(orgs, org)
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(redactOrganizations(orgs))
}

// memberOrganizationIDs returns the organizations the caller holds an active
// membership in, in a stable order. Membership is the caller's own identity:
// every user row carrying the caller's email address, in any tenant, is one
// membership, plus the organization the caller's session is bound to. Reading
// the whole tenant table would enumerate every other organization in the
// deployment, which is exactly what this scoping prevents.
func (h *OrganizationHandler) memberOrganizationIDs(caller *models.User) ([]string, bool) {
	seen := make(map[string]struct{}, 2)
	orgIDs := make([]string, 0, 2)

	add := func(orgID string) {
		normalized := normalizeOrgID(orgID)
		if normalized == "" {
			return
		}
		if _, duplicate := seen[normalized]; duplicate {
			return
		}
		seen[normalized] = struct{}{}
		orgIDs = append(orgIDs, normalized)
	}

	add(caller.OrgID)

	email := strings.TrimSpace(caller.Email)
	if email == "" {
		return orgIDs, true
	}

	var memberships []models.User
	if err := h.db.Model(&models.User{}).
		Where("Email", "=", email).
		All(&memberships); err != nil {
		return nil, false
	}
	for i := range memberships {
		// Only an active row is a membership: an invited or suspended row has
		// not been granted access to its tenant.
		if memberships[i].Status != models.UserStatusActive {
			continue
		}
		add(memberships[i].OrgID)
	}
	sort.Strings(orgIDs)
	return orgIDs, true
}

// getPlanLimits returns the limits for a given plan
func getPlanLimits(plan string) models.PlanLimits {
	switch plan {
	case models.PlanFree:
		return models.PlanLimits{
			MaxUsers:       3,
			MaxProjects:    1,
			MaxStorage:     1 * 1024 * 1024 * 1024,   // 1GB
			MaxBandwidth:   100 * 1024 * 1024 * 1024, // 100GB of transfer
			MaxAPIRequests: 10000,
			MaxComputeTime: 100,
			CustomDomain:   false,
			SSO:            false,
			AuditLog:       false,
			Support:        "community",
		}
	case models.PlanStarter:
		return models.PlanLimits{
			MaxUsers:       10,
			MaxProjects:    5,
			MaxStorage:     10 * 1024 * 1024 * 1024,       // 10GB
			MaxBandwidth:   1 * 1024 * 1024 * 1024 * 1024, // 1TB of transfer
			MaxAPIRequests: 100000,
			MaxComputeTime: 1000,
			CustomDomain:   false,
			SSO:            false,
			AuditLog:       true,
			Support:        "email",
		}
	case models.PlanPro:
		return models.PlanLimits{
			MaxUsers:       50,
			MaxProjects:    20,
			MaxStorage:     100 * 1024 * 1024 * 1024,       // 100GB
			MaxBandwidth:   10 * 1024 * 1024 * 1024 * 1024, // 10TB of transfer
			MaxAPIRequests: 1000000,
			MaxComputeTime: 10000,
			CustomDomain:   true,
			SSO:            true,
			AuditLog:       true,
			Support:        "priority",
		}
	case models.PlanEnterprise:
		return models.PlanLimits{
			MaxUsers:       -1, // unlimited
			MaxProjects:    -1,
			MaxStorage:     -1,
			MaxBandwidth:   -1,
			MaxAPIRequests: -1,
			MaxComputeTime: -1,
			CustomDomain:   true,
			SSO:            true,
			AuditLog:       true,
			Support:        "dedicated",
		}
	default:
		return getPlanLimits(models.PlanFree)
	}
}

// logAuditEvent creates an audit log entry
func (h *OrganizationHandler) logAuditEvent(orgID, userID, action, resourceType, resourceID string, changes map[string]models.Change, success bool, errorMsg string) {
	audit := &models.AuditLog{
		ID:           fmt.Sprintf("%s#%s#%s", orgID, time.Now().Format(time.RFC3339Nano), uuid.New().String()),
		OrgID:        orgID,
		Timestamp:    time.Now(),
		EventID:      uuid.New().String(),
		UserID:       userID,
		UserTime:     time.Now(),
		Action:       action,
		ResourceType: resourceType,
		ResourceID:   resourceID,
		Changes:      changes,
		Success:      success,
		ErrorMessage: errorMsg,
		TTL:          time.Now().AddDate(0, 3, 0).Unix(), // 90 days retention
	}

	// Best effort - don't fail the main operation if audit fails
	h.db.Model(audit).Create()
}
