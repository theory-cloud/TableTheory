package handlers

import (
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
	"time"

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

// Limiter enforces a fixed-window request budget per principal.
type Limiter struct {
	db  core.ExtendedDB
	now func() time.Time
}

// NewLimiter creates a limiter over the shared store.
func NewLimiter(db core.ExtendedDB) *Limiter {
	return &Limiter{db: db, now: time.Now}
}

// Allow admits one request for principal within the given window and limit. A
// non-positive limit means unlimited. It fails closed: a store error refuses the
// request rather than admitting an unbounded one.
func (l *Limiter) Allow(principal string, limit int, window time.Duration) (bool, error) {
	if limit <= 0 {
		return true, nil
	}
	principal = strings.TrimSpace(principal)
	if principal == "" {
		return false, fmt.Errorf("rate limit requires a principal")
	}
	if window <= 0 {
		window = time.Minute
	}
	if l.db == nil {
		return false, fmt.Errorf("rate limit requires a store")
	}

	now := l.now()
	start := now.Truncate(window)
	bucketID := fmt.Sprintf("rl#%s#%d", principal, start.Unix())

	// The bucket has to exist before a conditional increment can evaluate the
	// limit against it; a duplicate create is the normal case for every request
	// after the first in a window.
	bucket := &models.RateLimitWindow{
		ID:        bucketID,
		Principal: principal,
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
func requestPrincipal(r *http.Request) (string, int, time.Duration) {
	if userID, ok := userIDFromContext(r.Context()); ok {
		return "user#" + strings.TrimPrefix(userID, "user#"), authenticatedRequestLimit, requestLimitWindow
	}
	if apiKeyID, ok := apiKeyIDFromContext(r.Context()); ok {
		return "key#" + strings.TrimPrefix(apiKeyID, "key#"), authenticatedRequestLimit, requestLimitWindow
	}
	return "addr#" + clientAddress(r), publicRequestLimit, publicLimitWindow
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
			principal, limit, window := requestPrincipal(r)
			allowed, err := limiter.Allow(principal, limit, window)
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
