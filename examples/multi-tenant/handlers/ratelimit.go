package handlers

import (
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	derrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// Rate limiting is a counting problem, and counting must be atomic: a limiter
// that reads a count, decides, and writes is a limiter two concurrent callers
// walk straight through. This file keeps one bucket per principal per window and
// increments it with a conditional write, so the limit either admits the request
// or refuses it, never both.

const (
	// authenticatedRequestLimit is the hourly request budget for one
	// authenticated principal (a user or an API key).
	authenticatedRequestLimit = 600
	// publicRequestLimit is the per-minute request budget for one client
	// address on the documented public exchanges. Public means "no principal
	// required", never "unbounded": these routes are where an unauthenticated
	// caller can make the server do expensive work.
	publicRequestLimit = 60
	requestLimitWindow = time.Hour
	publicLimitWindow  = time.Minute
)

// Budget names the cap a bucket counts against. One principal can be subject to
// more than one cap — an API key has its own plan budget and also shares the
// per-principal request budget — and each cap must count in its own bucket. Two
// caps that share a bucket spend two units per request: the bucket reaches its
// limit in half the requests, so a budget of three serves one request and then
// refuses two, while neither cap is actually being enforced.
const (
	// BudgetRequest is the shared per-principal request cap the middleware
	// enforces on every route.
	BudgetRequest = "request"
	// BudgetPlan is a key's own configured hourly budget.
	BudgetPlan = "plan"
)

// Limiter enforces fixed-window request budgets per principal.
type Limiter struct {
	db  core.ExtendedDB
	now func() time.Time
}

// NewLimiter creates a limiter over the shared store.
func NewLimiter(db core.ExtendedDB) *Limiter {
	return &Limiter{db: db, now: time.Now}
}

// Allow admits one request for principal within the named budget and window. A
// non-positive limit means unlimited. It fails closed: a store error refuses the
// request rather than admitting an unbounded one, and a call that names no
// budget is refused rather than silently sharing another cap's count.
func (l *Limiter) Allow(principal, budget string, limit int, window time.Duration) (bool, error) {
	if limit <= 0 {
		return true, nil
	}
	principal = strings.TrimSpace(principal)
	budget = strings.TrimSpace(budget)
	if principal == "" {
		return false, fmt.Errorf("rate limit requires a principal")
	}
	if budget == "" {
		return false, fmt.Errorf("rate limit requires a budget name")
	}
	if window <= 0 {
		window = time.Minute
	}
	if l.db == nil {
		return false, fmt.Errorf("rate limit requires a store")
	}

	now := l.now()
	start := now.Truncate(window)
	bucketID := fmt.Sprintf("rl#%s#%s#%d", budget, principal, start.Unix())

	// The bucket has to exist before a conditional increment can evaluate the
	// limit against it; a duplicate create is the normal case for every request
	// after the first in a window.
	bucket := &models.RateLimitWindow{
		ID:        bucketID,
		Principal: principal,
		Budget:    budget,
		ExpiresAt: start.Add(window).Add(time.Minute).Unix(),
	}
	if err := l.db.Model(bucket).Create(); err != nil && !isDuplicateItem(err) {
		return false, fmt.Errorf("rate limit bucket: %w", err)
	}

	update := l.db.Model(&models.RateLimitWindow{}).
		Where("ID", "=", bucketID).
		UpdateBuilder().
		Add("Count", int64(1)).
		Set("ExpiresAt", bucket.ExpiresAt).
		Condition("Count", "<", int64(limit))
	if err := update.Execute(); err != nil {
		if errors.Is(err, derrors.ErrConditionFailed) || errors.Is(err, derrors.ErrVersionConflict) {
			return false, nil
		}
		return false, fmt.Errorf("rate limit increment: %w", err)
	}
	return true, nil
}

// isDuplicateItem reports whether a create failed because the item exists. The
// conditional create TableTheory issues is the guard; its error is the answer.
func isDuplicateItem(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, derrors.ErrConditionFailed) || errors.Is(err, derrors.ErrVersionConflict) {
		return true
	}
	message := strings.ToLower(err.Error())
	return strings.Contains(message, "already exists") || strings.Contains(message, "conditionalcheckfailed")
}

// requestPrincipal names the caller a request is charged to: the authenticated
// user, the authenticated API key, or — for a public exchange — the client
// address. A request with no usable identity is charged to the anonymous bucket
// for its address, so an unauthenticated caller still pays for what it asks for.
//
// It returns the budget name with the principal because the caller's identity and
// the cap being counted are different things: the same key is charged to its plan
// budget and to the shared request budget, and those must not share a bucket.
func requestPrincipal(r *http.Request) (principal, budget string, limit int, window time.Duration) {
	if userID, ok := userIDFromContext(r.Context()); ok {
		return "user#" + strings.TrimPrefix(userID, "user#"), BudgetRequest, authenticatedRequestLimit, requestLimitWindow
	}
	if apiKeyID, ok := apiKeyIDFromContext(r.Context()); ok {
		return "key#" + strings.TrimPrefix(apiKeyID, "key#"), BudgetRequest, authenticatedRequestLimit, requestLimitWindow
	}
	return "addr#" + clientAddress(r), BudgetRequest, publicRequestLimit, publicLimitWindow
}

// clientAddress is the caller's address without its port. The local server binds
// loopback and the Lambda adapter sets no forwarded headers, so the socket
// address is the only address that has not been supplied by the caller.
func clientAddress(r *http.Request) string {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if err != nil {
		return strings.TrimSpace(r.RemoteAddr)
	}
	return host
}

// RateLimitMiddleware bounds every request, authenticated or public. It runs
// after authentication so an authenticated request is charged to its principal,
// and it is applied to the whole route table: a public route is counted and
// bounded exactly like any other.
func RateLimitMiddleware(db core.ExtendedDB) func(http.Handler) http.Handler {
	limiter := NewLimiter(db)
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			principal, budget, limit, window := requestPrincipal(r)
			allowed, err := limiter.Allow(principal, budget, limit, window)
			if err != nil {
				// Fail closed: an unreadable budget is not an unlimited budget.
				http.Error(w, "rate limiter unavailable", http.StatusServiceUnavailable)
				return
			}
			if !allowed {
				w.Header().Set("Retry-After", strconv.Itoa(int(window.Seconds())))
				http.Error(w, "rate limit exceeded", http.StatusTooManyRequests)
				return
			}
			next.ServeHTTP(w, r)
		})
	}
}

// MeterFailure describes a usage row the store did not persist. It carries the
// attribution the row would have had, so an operator can tell which tenant went
// unbilled, and the store's own error rather than a summary of it.
type MeterFailure struct {
	OrgID    string
	UserID   string
	APIKeyID string
	Method   string
	Path     string
	Err      error
}

// Error renders the failure for a log line.
func (f MeterFailure) Error() string {
	return fmt.Sprintf("record usage for %s %s (org %q): %v", f.Method, f.Path, f.OrgID, f.Err)
}

// MeterReporter receives every metered-write failure. Telemetry is a seam an
// operator replaces — a log, a metric, a dead-letter queue — because the request
// path itself must keep serving.
type MeterReporter func(failure MeterFailure)

// logMeterFailure is the default reporter: the failure is recorded with its
// tenant and cause, and never with the credential the caller presented.
func logMeterFailure(failure MeterFailure) {
	log.Printf("metering failed: %s", failure.Error())
}

// MeterMiddleware records every authenticated request as billed API usage, so a
// read is usage and not only the writes a caller chose to report.
//
// It bills a request only once an entrypoint has attached the caller's
// organization, so each entrypoint applies it itself, immediately after
// authentication and before the limiter: authenticate, meter, bound, serve.
// Applying it from NewRouter cannot work for both entrypoints — a mux router
// runs the middleware it registers before any middleware its caller adds, so
// the route table would meter the local server's requests before
// authMiddleware had attached a tenant (cmd/local's exact-wiring test pins
// this). The Lambda path attaches the authorizer's principal before it enters
// the router and applies the same middleware in the same order.
//
// Metering runs before the handler: the request is being served, and a served
// request is what a plan's request limit counts.
//
// A usage write that fails is reported through the default logger; see
// MeterMiddlewareWithReporter to install another reporter.
func MeterMiddleware(db core.ExtendedDB) func(http.Handler) http.Handler {
	return MeterMiddlewareWithReporter(db, nil)
}

// MeterMiddlewareWithReporter is MeterMiddleware with the failure reporter
// chosen by the caller. A nil reporter logs.
//
// Metering is billing telemetry about a request the server has already
// answered, so a store fault is not turned into the caller's error: the request
// is served. What the middleware does not do is stay silent. Before this
// reporter existed the write error was discarded, so a store the framework
// could not write to looked exactly like a tenant that owed nothing.
func MeterMiddlewareWithReporter(db core.ExtendedDB, report MeterReporter) func(http.Handler) http.Handler {
	if report == nil {
		report = logMeterFailure
	}
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if failure, failed := recordMeteredRequest(db, r); failed {
				report(failure)
			}
			next.ServeHTTP(w, r)
		})
	}
}

// recordMeteredRequest writes one usage row for a request that carries an
// organization identity, and reports whether the row was persisted. A public
// exchange has no tenant yet, so it is not billable to anyone.
func recordMeteredRequest(db core.ExtendedDB, r *http.Request) (MeterFailure, bool) {
	if db == nil || r == nil {
		return MeterFailure{}, false
	}
	orgID, ok := orgIDFromContext(r.Context())
	if !ok {
		return MeterFailure{}, false
	}

	now := time.Now().UTC()
	metadata := map[string]string{"method": r.Method, "path": r.URL.Path}
	resource := &models.Resource{
		ID:           fmt.Sprintf("%s#resource#%s", orgID, uuid.New().String()),
		OrgID:        orgID,
		ResourceID:   fmt.Sprintf("resource#%s", uuid.New().String()),
		ProjectID:    meteredProjectID(r),
		Timestamp:    now,
		Type:         models.ResourceTypeAPI,
		Name:         r.Method + " " + r.URL.Path,
		Quantity:     1,
		Unit:         "requests",
		BillingCycle: now.Format("2006-01"),
		Metadata:     metadata,
	}
	if apiKeyID, ok := apiKeyIDFromContext(r.Context()); ok {
		resource.APIKeyID = apiKeyID
		metadata["api_key_id"] = apiKeyID
	}
	if userID, ok := userIDFromContext(r.Context()); ok {
		resource.UserID = userID
	}

	if err := db.Model(resource).Create(); err != nil {
		return MeterFailure{
			OrgID:    orgID,
			UserID:   resource.UserID,
			APIKeyID: resource.APIKeyID,
			Method:   r.Method,
			Path:     r.URL.Path,
			Err:      err,
		}, true
	}
	return MeterFailure{}, false
}

// meteredProjectID returns the project a request names in its path, when it names
// one, so project usage keeps counting project traffic.
func meteredProjectID(r *http.Request) string {
	for _, segment := range strings.Split(r.URL.Path, "/") {
		if strings.HasPrefix(segment, "project#") {
			return segment
		}
	}
	return ""
}
