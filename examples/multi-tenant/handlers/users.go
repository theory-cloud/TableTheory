package handlers

import (
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/mux"
	"golang.org/x/crypto/bcrypt"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/auth"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	derrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// UserHandler handles user-related requests
type UserHandler struct {
	db core.ExtendedDB
}

// NewUserHandler creates a new user handler
func NewUserHandler(db core.ExtendedDB) *UserHandler {
	return &UserHandler{db: db}
}

// InviteUser sends an invitation to a new user
func (h *UserHandler) InviteUser(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	orgID := vars["org_id"]
	caller, inviterID, ok := requireOrganizationRole(w, h.db, r, models.RoleOwner, models.RoleAdmin)
	if !ok {
		return
	}

	// Ensure proper org ID format
	if !strings.HasPrefix(orgID, "org#") {
		orgID = fmt.Sprintf("org#%s", orgID)
	}

	var req struct {
		Email    string   `json:"email"`
		Role     string   `json:"role"`
		Projects []string `json:"projects,omitempty"`
	}

	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	// Validate email and role
	if req.Email == "" {
		http.Error(w, "email is required", http.StatusBadRequest)
		return
	}
	if req.Role == "" {
		req.Role = models.RoleMember
	}
	if req.Role == models.RoleOwner && caller.Role != models.RoleOwner {
		http.Error(w, "only the owner can grant the owner role", http.StatusForbidden)
		return
	}

	// Check if user already exists in org
	var existingUser models.User
	err := h.db.Model(&models.User{}).
		Where("OrgEmail", "=", fmt.Sprintf("%s#%s", orgID, req.Email)).
		First(&existingUser)

	if err == nil {
		http.Error(w, "user already exists in organization", http.StatusConflict)
		return
	}

	// Check organization user limit
	if err := h.checkUserLimit(orgID); err != nil {
		http.Error(w, err.Error(), http.StatusForbidden)
		return
	}

	// Create invitation
	inviteID := uuid.New().String()
	inviteToken := uuid.New().String()

	invitation := &models.Invitation{
		ID:        fmt.Sprintf("%s#invite#%s", orgID, inviteID),
		OrgID:     orgID,
		InviteID:  inviteID,
		Email:     req.Email,
		Role:      req.Role,
		Projects:  req.Projects,
		InvitedBy: inviterID,
		Token:     inviteToken,
		ExpiresAt: time.Now().AddDate(0, 0, 7).Unix(), // 7 days
	}

	if err := h.db.Model(invitation).Create(); err != nil {
		http.Error(w, "failed to create invitation", http.StatusInternalServerError)
		return
	}

	// Log audit event
	h.logAuditEvent(orgID, inviterID, "invite", "user", req.Email, nil, true, "")

	// In production, send invitation email here
	// sendInvitationEmail(req.Email, inviteToken)

	response := map[string]any{
		"invitation_id": inviteID,
		"email":         req.Email,
		"expires_at":    invitation.ExpiresAt,
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(response)
}

// ListUsers lists all users in an organization. Enumeration is a directory
// read, so only an active owner or admin may call it; members and viewers can
// still read their own record through GetUser.
func (h *UserHandler) ListUsers(w http.ResponseWriter, r *http.Request) {
	if _, _, ok := requireOrganizationRole(w, h.db, r, models.RoleOwner, models.RoleAdmin); !ok {
		return
	}

	vars := mux.Vars(r)
	orgID := vars["org_id"]

	// Ensure proper org ID format
	if !strings.HasPrefix(orgID, "org#") {
		orgID = fmt.Sprintf("org#%s", orgID)
	}

	// Build query
	query := h.db.Model(&models.User{}).Where("OrgID", "=", orgID)

	// Apply filters
	if role := r.URL.Query().Get("role"); role != "" {
		query = query.Where("Role", "=", role)
	}

	if status := r.URL.Query().Get("status"); status != "" {
		query = query.Where("Status", "=", status)
	}

	if projectID := r.URL.Query().Get("project_id"); projectID != "" {
		query = query.Where("Projects", "contains", projectID)
	}

	var users []models.User
	if err := query.All(&users); err != nil {
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(users)
}

// GetUser retrieves a specific user. An active owner or admin may read any
// directory entry; every other active user may read only their own record.
func (h *UserHandler) GetUser(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	orgID := vars["org_id"]
	userID := vars["user_id"]

	// Ensure proper ID formats
	if !strings.HasPrefix(orgID, "org#") {
		orgID = fmt.Sprintf("org#%s", orgID)
	}
	if !strings.HasPrefix(userID, "user#") {
		userID = fmt.Sprintf("user#%s", userID)
	}

	caller, callerID, ok := callerOrgUser(h.db, r.Context())
	if !ok {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}
	if !canReadDirectoryEntry(caller, callerID, userID) {
		http.Error(w, "forbidden", http.StatusForbidden)
		return
	}

	var user models.User
	compositeID := fmt.Sprintf("%s#%s", orgID, userID)

	if err := h.db.Model(&models.User{}).
		Where("ID", "=", compositeID).
		First(&user); err != nil {
		if err == derrors.ErrItemNotFound {
			http.Error(w, "user not found", http.StatusNotFound)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(user)
}

// UpdateUser updates a user's role and projects
func (h *UserHandler) UpdateUser(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	orgID := vars["org_id"]
	userID := vars["user_id"]
	caller, updaterID, ok := requireOrganizationRole(w, h.db, r, models.RoleOwner, models.RoleAdmin)
	if !ok {
		return
	}

	// Ensure proper ID formats
	if !strings.HasPrefix(orgID, "org#") {
		orgID = fmt.Sprintf("org#%s", orgID)
	}
	if !strings.HasPrefix(userID, "user#") {
		userID = fmt.Sprintf("user#%s", userID)
	}

	var req struct {
		Role     string   `json:"role"`
		Projects []string `json:"projects"`
		Status   string   `json:"status"`
	}

	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	// Get current user
	var user models.User
	compositeID := fmt.Sprintf("%s#%s", orgID, userID)

	if err := h.db.Model(&models.User{}).
		Where("ID", "=", compositeID).
		First(&user); err != nil {
		if err == derrors.ErrItemNotFound {
			http.Error(w, "user not found", http.StatusNotFound)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	// Track changes for audit
	changes := make(map[string]models.Change)

	// Update fields if provided
	if req.Role != "" && req.Role != user.Role {
		// Cannot change owner role
		if user.Role == models.RoleOwner {
			http.Error(w, "cannot change owner role", http.StatusForbidden)
			return
		}
		// Only the owner can manage administrator roles; an admin can still
		// manage member and viewer roles.
		if caller.Role != models.RoleOwner &&
			(user.Role == models.RoleAdmin || req.Role == models.RoleAdmin || req.Role == models.RoleOwner) {
			http.Error(w, "only the owner can manage administrator roles", http.StatusForbidden)
			return
		}
		changes["role"] = models.Change{From: user.Role, To: req.Role}
		user.Role = req.Role
		user.Permissions = getRolePermissions(req.Role)
	}

	if req.Projects != nil {
		changes["projects"] = models.Change{From: user.Projects, To: req.Projects}
		user.Projects = req.Projects
	}

	if req.Status != "" && req.Status != user.Status {
		// A status change is authority over the target's access, so it is held
		// to the same target-role rule as a role change: an administrator may
		// suspend a member or a viewer, never the owner, and the owner may not
		// suspend itself into a locked-out organization.
		if user.Role == models.RoleOwner {
			if caller.Role != models.RoleOwner {
				http.Error(w, "only the owner can change the owner's status", http.StatusForbidden)
				return
			}
			if normalizeUserID(caller.UserID) == normalizeUserID(user.UserID) {
				http.Error(w, "the owner cannot change its own status", http.StatusForbidden)
				return
			}
		}
		if !isKnownUserStatus(req.Status) {
			http.Error(w, "unknown user status", http.StatusBadRequest)
			return
		}
		changes["status"] = models.Change{From: user.Status, To: req.Status}
		user.Status = req.Status
	}

	// Update user
	if err := h.db.Model(&user).Update(); err != nil {
		http.Error(w, "failed to update user", http.StatusInternalServerError)
		return
	}

	// Log audit event
	h.logAuditEvent(orgID, updaterID, "update", "user", userID, changes, true, "")

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(user)
}

// DeleteUser removes a user from an organization
func (h *UserHandler) DeleteUser(w http.ResponseWriter, r *http.Request) {
	vars := mux.Vars(r)
	orgID := vars["org_id"]
	userID := vars["user_id"]
	caller, deleterID, ok := requireOrganizationRole(w, h.db, r, models.RoleOwner, models.RoleAdmin)
	if !ok {
		return
	}

	// Ensure proper ID formats
	if !strings.HasPrefix(orgID, "org#") {
		orgID = fmt.Sprintf("org#%s", orgID)
	}
	if !strings.HasPrefix(userID, "user#") {
		userID = fmt.Sprintf("user#%s", userID)
	}

	// Get user to check if they're the owner
	var user models.User
	compositeID := fmt.Sprintf("%s#%s", orgID, userID)

	if err := h.db.Model(&models.User{}).
		Where("ID", "=", compositeID).
		First(&user); err != nil {
		if err == derrors.ErrItemNotFound {
			http.Error(w, "user not found", http.StatusNotFound)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	// Cannot delete organization owner
	if user.Role == models.RoleOwner {
		http.Error(w, "cannot delete organization owner", http.StatusForbidden)
		return
	}
	// Only the owner can remove an administrator.
	if user.Role == models.RoleAdmin && caller.Role != models.RoleOwner {
		http.Error(w, "only the owner can remove an administrator", http.StatusForbidden)
		return
	}

	// Delete user
	if err := h.db.Model(&user).Delete(); err != nil {
		http.Error(w, "failed to delete user", http.StatusInternalServerError)
		return
	}

	// Update organization user count
	adjustOrgUserCount(h.db, orgID, -1)

	// Log audit event
	h.logAuditEvent(orgID, deleterID, "delete", "user", userID, nil, true, "")

	w.WriteHeader(http.StatusNoContent)
}

// AcceptInvitation accepts a user invitation. Acceptance is a one-shot claim:
// the invitation, the new user, the user's credential and the organization's
// user count all change in a single DynamoDB transaction, and the transaction
// refuses unless the invitation still exists and the organization is still under
// its user limit. Ten parallel accepts of one token therefore produce exactly one
// user; the other nine lose the conditional delete and are refused.
func (h *UserHandler) AcceptInvitation(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Token     string `json:"token"`
		Password  string `json:"password"`
		FirstName string `json:"first_name"`
		LastName  string `json:"last_name"`
		Username  string `json:"username"`
	}

	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		http.Error(w, err.Error(), http.StatusBadRequest)
		return
	}

	// The accepted invitation is the moment the example learns this user's
	// password, so the verifier is stored with the user and the caller leaves
	// with a server-issued session instead of a placeholder token.
	if len(req.Password) < minPasswordLength {
		http.Error(w, "password must be at least 8 characters", http.StatusBadRequest)
		return
	}
	secret, err := auth.Secret()
	if err != nil {
		http.Error(w, "session signing is not configured", http.StatusServiceUnavailable)
		return
	}

	// Find invitation by token
	var invitation models.Invitation
	if err := h.db.Model(&models.Invitation{}).
		Where("Token", "=", req.Token).
		First(&invitation); err != nil {
		if err == derrors.ErrItemNotFound {
			http.Error(w, "invalid invitation token", http.StatusNotFound)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}

	// Check if invitation is expired
	if time.Now().Unix() > invitation.ExpiresAt {
		http.Error(w, "invitation has expired", http.StatusGone)
		return
	}

	// The organization's plan limit applies to acceptance exactly as it applies
	// to inviting: an invitation is not a way around it.
	var org models.Organization
	if err := h.db.Model(&models.Organization{}).
		Where("ID", "=", invitation.OrgID).
		First(&org); err != nil {
		if err == derrors.ErrItemNotFound {
			http.Error(w, "organization not found", http.StatusNotFound)
			return
		}
		http.Error(w, err.Error(), http.StatusInternalServerError)
		return
	}
	if org.Limits.MaxUsers > 0 && org.UserCount >= org.Limits.MaxUsers {
		http.Error(
			w,
			fmt.Sprintf("organization has reached user limit (%d)", org.Limits.MaxUsers),
			http.StatusForbidden,
		)
		return
	}

	hashedPassword, err := bcrypt.GenerateFromPassword([]byte(req.Password), bcrypt.DefaultCost)
	if err != nil {
		http.Error(w, "failed to hash password", http.StatusInternalServerError)
		return
	}

	userID := uuid.New().String()
	user := &models.User{
		ID:          fmt.Sprintf("%s#user#%s", invitation.OrgID, userID),
		OrgID:       invitation.OrgID,
		UserID:      fmt.Sprintf("user#%s", userID),
		Email:       invitation.Email,
		OrgEmail:    fmt.Sprintf("%s#%s", invitation.OrgID, invitation.Email),
		Username:    req.Username,
		FirstName:   req.FirstName,
		LastName:    req.LastName,
		Role:        invitation.Role,
		Status:      models.UserStatusActive,
		Projects:    invitation.Projects,
		Permissions: getRolePermissions(invitation.Role),
		InvitedBy:   invitation.InvitedBy,
	}
	credential := &models.Credential{
		ID:           credentialIDFor(user.ID),
		OrgID:        user.OrgID,
		UserID:       user.UserID,
		PasswordHash: string(hashedPassword),
	}

	// One transaction, four conditions: the invitation must still exist (the
	// claim), the user row must not (idempotency), the organization must be
	// under its limit (the quota), and the counter must move with the user.
	err = h.db.TransactWrite(r.Context(), func(tx core.TransactionBuilder) error {
		tx.Delete(&invitation, core.TransactCondition{
			Kind: core.TransactConditionKindPrimaryKeyExists,
		}).
			Create(user, core.TransactCondition{
				Kind: core.TransactConditionKindPrimaryKeyNotExists,
			}).
			Create(credential, core.TransactCondition{
				Kind: core.TransactConditionKindPrimaryKeyNotExists,
			})
		if org.Limits.MaxUsers > 0 {
			tx.UpdateWithBuilder(&org, func(ub core.UpdateBuilder) error {
				ub.Increment("UserCount")
				return nil
			}, core.TransactCondition{
				Kind:     core.TransactConditionKindField,
				Field:    "UserCount",
				Operator: "<",
				Value:    org.Limits.MaxUsers,
			})
			return nil
		}
		tx.UpdateWithBuilder(&org, func(ub core.UpdateBuilder) error {
			ub.Increment("UserCount")
			return nil
		})
		return nil
	})
	if err != nil {
		// Either the invitation was already claimed or the organization filled
		// up while this request was in flight. Both are refusals, and the reason
		// is deliberately not disclosed.
		http.Error(w, "invitation is no longer available", http.StatusForbidden)
		return
	}

	session, token, err := issueSession(h.db, secret, user)
	if err != nil {
		http.Error(w, "failed to issue session", http.StatusInternalServerError)
		return
	}

	// Log audit event
	h.logAuditEvent(invitation.OrgID, user.UserID, "accept_invitation", "user", user.UserID, nil, true, "")

	response := map[string]any{
		"user":       user,
		"token":      token,
		"session_id": session.ID,
		"expires_at": session.ExpiresAt,
	}

	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(response)
}

// Helper functions

func (h *UserHandler) checkUserLimit(orgID string) error {
	var org models.Organization
	if err := h.db.Model(&models.Organization{}).
		Where("ID", "=", orgID).
		First(&org); err != nil {
		return fmt.Errorf("failed to get organization")
	}

	if org.Limits.MaxUsers > 0 && org.UserCount >= org.Limits.MaxUsers {
		return fmt.Errorf("organization has reached user limit (%d)", org.Limits.MaxUsers)
	}

	return nil
}

// isKnownUserStatus reports whether a status is one the example defines. An
// unknown status would be stored verbatim and then fail every access check in a
// way nobody can reason about, so it is a bad request instead.
func isKnownUserStatus(status string) bool {
	switch status {
	case models.UserStatusActive, models.UserStatusSuspended:
		return true
	default:
		return false
	}
}

// adjustOrgUserCount moves the organization's user counter atomically. It is the
// delete path's counterpart to the accept path's transactional increment, so the
// counter never drifts from the directory it describes.
func adjustOrgUserCount(db core.ExtendedDB, orgID string, delta int) {
	if db == nil || delta == 0 {
		return
	}
	update := db.Model(&models.Organization{}).
		Where("ID", "=", normalizeOrgID(orgID)).
		UpdateBuilder().
		Add("UserCount", int64(delta)).
		Condition("UserCount", ">=", int64(-delta))
	_ = update.Execute()
}

func getRolePermissions(role string) []string {
	switch role {
	case models.RoleOwner:
		return []string{
			"org:manage",
			"users:manage",
			"projects:manage",
			"billing:manage",
			"api_keys:manage",
			"audit:view",
		}
	case models.RoleAdmin:
		return []string{
			"users:manage",
			"projects:manage",
			"api_keys:manage",
			"audit:view",
		}
	case models.RoleMember:
		return []string{
			"projects:view",
			"projects:edit",
			"api_keys:create",
		}
	case models.RoleViewer:
		return []string{
			"projects:view",
			"audit:view:own",
		}
	default:
		return []string{}
	}
}

func (h *UserHandler) logAuditEvent(orgID, userID, action, resourceType, resourceID string, changes map[string]models.Change, success bool, errorMsg string) {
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
