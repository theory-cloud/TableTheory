// Package isrcreation provides the fleet-wide ISR creation accounting model for
// FaceTheory-style incremental static regeneration.
//
// A per-runtime variant bound keeps one process under a limit; it cannot keep a
// fleet under one, because every instance may admit the same number of fresh
// entries. This package is the shared, cross-runtime model that a fleet agrees
// on: one budget row per accounting scope (tenant + route pattern + policy
// version) and one counted entry row per ISR cache key, admitted only by a
// strongly consistent conditional transaction that reads the budget.
//
// The package deliberately offers no local counter. Admission, refusal,
// commit, release and expiry all resolve against DynamoDB's conditional write,
// so two independent instances observably cannot jointly exceed the configured
// capacity.
//
// Canonical semantics are specified in
// docs/facetheory/isr-creation-accounting.md and pinned for Go, TypeScript and
// Python by contract-tests/isr-creation/accounting.yml.
package isrcreation

import (
	"fmt"
	"time"

	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// SchemaVersion is the accounting schema this package writes.
const SchemaVersion = "1"

// Entry row states.
const (
	// StateLeased marks an entry whose creation is in flight and owned by one
	// lease holder. A leased entry counts against its scope's budget.
	StateLeased = "LEASED"
	// StateFresh marks an entry whose generation committed and which is still
	// fresh. A fresh entry counts against its scope's budget and is served to
	// readers without any write.
	StateFresh = "FRESH"
)

// BudgetRow is the canonical, table-agnostic row definition of one accounting
// scope. Embed it in a table-bound model (see docs) and pass the model through
// Models so the store can bind the table name:
//
//	type IsrCreationBudget struct{ isrcreation.BudgetRow }
//
//	func (IsrCreationBudget) TableName() string { return table }
type BudgetRow struct {
	CreatedAt     time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt     time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
	PK            string    `theorydb:"pk,attr:pk" json:"pk"`
	SK            string    `theorydb:"sk,attr:sk" json:"sk"`
	SchemaVersion string    `theorydb:"attr:schemaVersion" json:"schemaVersion"`
	CapacityLimit int64     `theorydb:"attr:capacityLimit" json:"capacityLimit"`
	ActiveEntries int64     `theorydb:"attr:activeEntries" json:"activeEntries"`
}

// EntryRow is the canonical row definition of one counted ISR cache entry. The
// same row carries the creation lease while a generation is in flight and the
// committed metadata once it lands, so a store never needs a second ISR
// side-channel row to answer "is this fresh?".
type EntryRow struct {
	UpdatedAt         time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
	CreatedAt         time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	ContentType       string    `theorydb:"attr:contentType,omitempty" json:"contentType,omitempty"`
	SK                string    `theorydb:"sk,attr:sk" json:"sk"`
	SchemaVersion     string    `theorydb:"attr:schemaVersion" json:"schemaVersion"`
	CreationState     string    `theorydb:"attr:creationState" json:"creationState"`
	OwnerID           string    `theorydb:"attr:ownerId,omitempty" json:"ownerId,omitempty"`
	LeaseToken        string    `theorydb:"attr:leaseToken,omitempty" json:"leaseToken,omitempty"`
	PK                string    `theorydb:"pk,attr:pk" json:"pk"`
	ETag              string    `theorydb:"attr:etag,omitempty" json:"etag,omitempty"`
	HTMLPointer       string    `theorydb:"attr:htmlPointer,omitempty" json:"htmlPointer,omitempty"`
	GeneratedAt       int64     `theorydb:"attr:generatedAt,omitempty" json:"generatedAt,omitempty"`
	StatusCode        int64     `theorydb:"attr:statusCode,omitempty" json:"statusCode,omitempty"`
	RevalidateSeconds int64     `theorydb:"attr:revalidateSeconds,omitempty" json:"revalidateSeconds,omitempty"`
	TTL               int64     `theorydb:"ttl,attr:ttl,omitempty" json:"ttl,omitempty"`
	FreshUntil        int64     `theorydb:"attr:freshUntil,omitempty" json:"freshUntil,omitempty"`
	LeaseExpiresAt    int64     `theorydb:"attr:leaseExpiresAt,omitempty" json:"leaseExpiresAt,omitempty"`
}

// EntryView is the runtime-neutral projection of one entry row. It is the value
// a FaceTheory IsrMetaStore consumer maps onto its own IsrMetaRecord.
//
// LeaseToken and OwnerID are empty for a committed (FRESH) entry even though the
// row keeps them as provenance: the consumer contract says a committed
// generation holds no lease.
type EntryView struct {
	SchemaVersion     string
	CreationState     string
	OwnerID           string
	LeaseToken        string
	HTMLPointer       string
	ContentType       string
	ETag              string
	LeaseExpiresAt    int64
	GeneratedAt       int64
	RevalidateSeconds int64
	FreshUntil        int64
	StatusCode        int64
}

// View projects the row onto the runtime-neutral entry view.
func (r *EntryRow) View() EntryView {
	if r == nil {
		return EntryView{}
	}
	view := EntryView{
		SchemaVersion:     r.SchemaVersion,
		CreationState:     r.CreationState,
		OwnerID:           r.OwnerID,
		LeaseToken:        r.LeaseToken,
		LeaseExpiresAt:    r.LeaseExpiresAt,
		GeneratedAt:       r.GeneratedAt,
		RevalidateSeconds: r.RevalidateSeconds,
		FreshUntil:        r.FreshUntil,
		HTMLPointer:       r.HTMLPointer,
		ContentType:       r.ContentType,
		StatusCode:        r.StatusCode,
		ETag:              r.ETag,
	}
	if view.CreationState == StateFresh {
		view.OwnerID = ""
		view.LeaseToken = ""
		view.LeaseExpiresAt = 0
	}
	return view
}

// Fresh reports whether the entry is committed and still inside its revalidate
// window at nowUnix. Freshness is decided by generatedAt+revalidateSeconds, never
// by DynamoDB TTL, whose deletion has lag.
func (v EntryView) Fresh(nowUnix int64) bool {
	return v.CreationState == StateFresh && v.FreshUntil > nowUnix
}

// SchemaSupported reports whether a stored schema version is one this package
// understands. A row written before the attribute existed carries no version and
// is read as v1; an unknown version fails closed rather than being reinterpreted.
func SchemaSupported(version string) bool {
	return version == "" || version == SchemaVersion
}

func requireSupportedSchema(version string) error {
	if !SchemaSupported(version) {
		return &Error{
			Code:    CodeSchemaUnsupported,
			Message: fmt.Sprintf("isr creation row carries unsupported schema version %q", version),
		}
	}
	return nil
}

func invalidInput(format string, args ...any) error {
	return &Error{
		Code:    CodeInvalidRequest,
		Message: fmt.Sprintf(format, args...),
		Err:     theorydbErrors.ErrInvalidModel,
	}
}
