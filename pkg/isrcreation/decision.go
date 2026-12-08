package isrcreation

import "strconv"

// Decision kinds. The pure classification below is the shared decision
// vocabulary: every runtime computes one of these from a strongly consistent
// snapshot, and contract-tests/isr-creation/accounting.yml pins the same cases
// for Go, TypeScript and Python.
const (
	// KindAdmitNew admits a cache key that holds no counted entry yet: the entry
	// row is created and the scope budget is incremented in one transaction.
	KindAdmitNew = "admit_new"
	// KindAdmitTakeover admits a cache key whose counted entry is expired: the
	// row is re-leased in place and the budget is untouched, so expiry never
	// costs a second slot.
	KindAdmitTakeover = "admit_takeover"
	// KindRenew extends a lease the same owner still holds. It is the idempotent
	// answer to a retried acquire and never changes the budget.
	KindRenew = "renew"
	// KindRefuse refuses the acquire without any lease, commit or write.
	KindRefuse = "refuse"
)

// Token sources for an admitted acquire.
const (
	// TokenSourceNew mints a new lease token.
	TokenSourceNew = "new"
	// TokenSourceExisting reuses the token of a lease the caller already holds.
	TokenSourceExisting = "existing"
)

// Snapshot is the strongly consistent view the classification reads. A nil
// Budget or Entry means the row was absent.
type Snapshot struct {
	Budget *BudgetRow
	Entry  *EntryRow
}

// BudgetPresent reports whether the scope's budget row exists.
func (s Snapshot) BudgetPresent() bool { return s.Budget != nil }

// EntryPresent reports whether the key's entry row exists.
func (s Snapshot) EntryPresent() bool { return s.Entry != nil }

// AcquireRequest is the runtime-neutral input of one acquire attempt.
type AcquireRequest struct {
	// OwnerID identifies the worker asking for the lease.
	OwnerID string
	// NowUnix is the reading of the caller's clock, in whole Unix seconds. The
	// caller supplies it so a lock lease, its commit and its expiry are all
	// judged on one clock.
	NowUnix int64
	// LeaseDurationSeconds is how long the lease may be held. Must be > 0.
	LeaseDurationSeconds int64
	// CapacityLimit is the configured fleet-wide capacity of the scope.
	CapacityLimit int64
}

// Decision is the classification of one acquire attempt.
type Decision struct {
	Fresh         *EntryView
	Kind          string
	Code          string
	TokenSource   string
	ExistingToken string
	CreateBudget  bool
}

// Refused reports whether the decision refuses the acquire.
func (d Decision) Refused() bool { return d.Kind == KindRefuse }

// Decide classifies one acquire attempt against a strongly consistent snapshot.
//
// The order of the rules is the contract:
//
//  1. a stored row or budget the runtime cannot interpret fails closed;
//  2. a configured capacity that disagrees with the stored budget fails closed,
//     so two instances can never enforce different caps on one scope;
//  3. a fresh entry is served as a refusal that carries it - no lease, no
//     commit, no write, and no stale entry is ever served merely because it
//     exists;
//  4. a live lease the same owner holds is renewed, and a live lease another
//     owner holds is refused - a retry never double counts and never steals;
//  5. an expired entry is taken over without consuming a second slot;
//  6. only a key with no counted entry consumes capacity, and only while the
//     budget is below its limit.
func Decide(req AcquireRequest, snap Snapshot) (Decision, error) {
	if err := validateAcquireRequest(req); err != nil {
		return Decision{}, err
	}
	if snap.Budget != nil {
		if err := requireSupportedSchema(snap.Budget.SchemaVersion); err != nil {
			return Decision{}, err
		}
		if snap.Budget.CapacityLimit != req.CapacityLimit {
			return Decision{}, &Error{
				Code: CodeCapacityConfigMismatch,
				Message: "stored capacity " + strconv.FormatInt(snap.Budget.CapacityLimit, 10) +
					" differs from configured capacity " + strconv.FormatInt(req.CapacityLimit, 10),
			}
		}
	}
	if snap.Entry != nil {
		if err := requireSupportedSchema(snap.Entry.SchemaVersion); err != nil {
			return Decision{}, err
		}
		entry := snap.Entry
		if entry.CreationState == StateFresh && entry.FreshUntil > req.NowUnix {
			fresh := entry.View()
			return Decision{Kind: KindRefuse, Code: CodeAlreadyFresh, Fresh: &fresh}, nil
		}
		if entry.CreationState == StateLeased && entry.LeaseExpiresAt > req.NowUnix {
			if entry.OwnerID == req.OwnerID {
				return Decision{
					Kind:          KindRenew,
					TokenSource:   TokenSourceExisting,
					ExistingToken: entry.LeaseToken,
				}, nil
			}
			return Decision{Kind: KindRefuse, Code: CodeLeaseHeld}, nil
		}
		return Decision{Kind: KindAdmitTakeover, TokenSource: TokenSourceNew}, nil
	}
	if snap.Budget != nil && snap.Budget.ActiveEntries >= req.CapacityLimit {
		return Decision{Kind: KindRefuse, Code: CodeCapacityExceeded}, nil
	}
	return Decision{
		Kind:         KindAdmitNew,
		TokenSource:  TokenSourceNew,
		CreateBudget: snap.Budget == nil,
	}, nil
}

// Reapable reports whether an entry row may be reclaimed at nowUnix.
//
// A row is reclaimable only when it is past its own boundary: a fresh entry that
// is no longer fresh, or a lease whose window closed. A row that was re-leased or
// re-committed after the caller read it is not reclaimable, which is what keeps
// reaping from deleting fresh content.
func Reapable(row *EntryRow, nowUnix int64) bool {
	if row == nil {
		return false
	}
	switch row.CreationState {
	case StateFresh:
		return row.FreshUntil > 0 && row.FreshUntil <= nowUnix
	case StateLeased:
		return row.LeaseExpiresAt <= nowUnix
	default:
		return false
	}
}

func validateAcquireRequest(req AcquireRequest) error {
	if req.OwnerID == "" {
		return invalidInput("isr creation owner is required")
	}
	if req.NowUnix <= 0 {
		return invalidInput("isr creation now must be > 0")
	}
	if req.LeaseDurationSeconds <= 0 {
		return invalidInput("isr creation lease duration must be > 0")
	}
	if req.CapacityLimit <= 0 {
		return invalidInput("isr creation capacity limit must be > 0")
	}
	return nil
}
