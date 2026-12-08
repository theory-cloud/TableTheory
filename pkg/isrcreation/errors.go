package isrcreation

import (
	"errors"

	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// Refusal codes. These strings are the cross-runtime contract: Go returns them
// as Error.Code, TypeScript as TheorydbError.code and Python as the exception
// class's code attribute. contract-tests/isr-creation/accounting.yml lists the
// canonical set and every runtime asserts it.
const (
	// CodeCapacityExceeded is the typed capacity refusal. It is returned only
	// when the scope's budget is at its configured limit and no fresh entry
	// exists, and it is returned without any lease, commit or write.
	CodeCapacityExceeded = "isr_creation_capacity_exceeded"
	// CodeAlreadyFresh reports that a fresh shared entry already exists. The
	// refusal carries the fresh entry so the caller serves it and writes nothing.
	CodeAlreadyFresh = "isr_creation_already_fresh"
	// CodeLeaseHeld reports that another owner holds a live creation lease.
	CodeLeaseHeld = "isr_creation_lease_held"
	// CodeLeaseExpired reports that a commit arrived after its lease expired.
	CodeLeaseExpired = "isr_creation_lease_expired"
	// CodeNotOwner reports that the caller does not own the lease it is trying to
	// commit, release or invalidate.
	CodeNotOwner = "isr_creation_not_owner"
	// CodeCapacityConfigMismatch reports that the configured capacity differs
	// from the capacity the scope's budget row already carries while entries are
	// live. It fails closed instead of silently reinterpreting the budget.
	CodeCapacityConfigMismatch = "isr_creation_capacity_config_mismatch"
	// CodeSchemaUnsupported reports an accounting row written by a schema this
	// runtime does not implement.
	CodeSchemaUnsupported = "isr_creation_schema_unsupported"
	// CodeContended reports that a bounded number of conditional attempts were
	// lost to concurrent writers. It is a refusal, never a write.
	CodeContended = "isr_creation_contended"
	// CodeInvalidRequest reports malformed input.
	CodeInvalidRequest = "isr_creation_invalid_request"
)

// RefusalCodes lists every code this package can report, in a stable order.
// The shared fixture asserts this exact set in all three runtimes.
var RefusalCodes = []string{
	CodeCapacityExceeded,
	CodeAlreadyFresh,
	CodeLeaseHeld,
	CodeLeaseExpired,
	CodeNotOwner,
	CodeCapacityConfigMismatch,
	CodeSchemaUnsupported,
	CodeContended,
	CodeInvalidRequest,
}

// Error is the typed refusal/error this package returns. Every error carries one
// of the RefusalCodes, so a consumer branches on an identity rather than on a
// message, and errors.Is against the sentinels below works across wrap layers.
type Error struct {
	Err     error
	Entry   *EntryView
	Code    string
	Message string
}

// Error implements the error interface.
func (e *Error) Error() string {
	if e == nil {
		return "<nil>"
	}
	if e.Message == "" {
		return e.Code
	}
	return e.Code + ": " + e.Message
}

// Unwrap exposes the sentinel a caller may test with errors.Is.
func (e *Error) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Err
}

// Is matches by refusal code so errors.Is(err, isrcreation.ErrCapacityExceeded)
// holds for any wrapped Error carrying that code.
func (e *Error) Is(target error) bool {
	var other *Error
	if !errors.As(target, &other) {
		return false
	}
	return e != nil && other != nil && e.Code == other.Code
}

// Sentinel errors, one per refusal code, for errors.Is checks.
var (
	ErrCapacityExceeded       = &Error{Code: CodeCapacityExceeded, Message: "isr creation capacity exceeded"}
	ErrAlreadyFresh           = &Error{Code: CodeAlreadyFresh, Message: "isr entry is already fresh"}
	ErrLeaseHeld              = &Error{Code: CodeLeaseHeld, Message: "isr creation lease is held by another owner"}
	ErrLeaseExpired           = &Error{Code: CodeLeaseExpired, Message: "isr creation lease expired"}
	ErrNotOwner               = &Error{Code: CodeNotOwner, Message: "isr creation lease is not owned by the caller"}
	ErrCapacityConfigMismatch = &Error{Code: CodeCapacityConfigMismatch, Message: "isr creation capacity configuration does not match the stored budget"}
	ErrSchemaUnsupported      = &Error{Code: CodeSchemaUnsupported, Message: "isr creation schema is unsupported"}
	ErrContended              = &Error{Code: CodeContended, Message: "isr creation accounting was contended"}
	ErrInvalidRequest         = &Error{Code: CodeInvalidRequest, Message: "isr creation request is invalid"}
)

// ErrorCode returns the refusal code carried by err, or "" when err is not an
// isrcreation error.
func ErrorCode(err error) string {
	var target *Error
	if errors.As(err, &target) && target != nil {
		return target.Code
	}
	return ""
}

// LostAttempt reports whether err is a lost conditional attempt: a conditional
// check that did not hold, or a transaction the service canceled for a
// transaction conflict. Both mean the same thing to accounting - another writer
// moved the rows between the read and the write - so both re-read and
// re-classify, and exhausting the attempt budget reports CodeContended.
//
// Every other failure propagates as itself. A throttled or malformed
// transaction is not contention, and reporting it as contention would hide a
// service problem behind a capacity story the consumer would then treat as a
// normal refusal. contract-tests/isr-creation/accounting.yml pins this
// classification and all three runtimes assert it.
func LostAttempt(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, theorydbErrors.ErrConditionFailed) {
		return true
	}
	return errors.Is(err, theorydbErrors.ErrTransactionConflict)
}
