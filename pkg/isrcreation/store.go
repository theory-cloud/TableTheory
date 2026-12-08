package isrcreation

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"time"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// Defaults for a Store. They are code-level configuration, never environment
// knobs: every instance of a fleet must enforce the same capacity and the same
// migration semantics, so the values are set where the code is deployed and are
// validated against the stored budget row at admission time.
const (
	// DefaultLeaseDurationSeconds is how long a creation lease is held when the
	// caller does not say.
	DefaultLeaseDurationSeconds = 30
	// DefaultTTLGraceSeconds is how long past its own boundary an entry row is
	// kept as a DynamoDB TTL candidate. TTL is garbage collection only: the
	// reaper is what frees a slot, and a slot freed by TTL instead of the reaper
	// can only leave the budget over-counted, never over-admitted.
	DefaultTTLGraceSeconds = 24 * 60 * 60
	// DefaultMaxAttempts bounds how many conditional attempts one acquire makes
	// before it refuses with CodeContended.
	DefaultMaxAttempts = 3
	// DefaultReapLimit bounds how many expired rows one reap pass reclaims.
	DefaultReapLimit = 25
	// MaxReapLimit is the largest reap batch a caller may request.
	MaxReapLimit = 100
)

// DB is the TableTheory surface this package needs. It is deliberately the
// model/transaction surface rather than a raw DynamoDB client: the accounting
// model keeps the framework's tag, registry and accessor semantics, so a model
// change is a contract change here too.
type DB interface {
	Model(model any) core.Query
	TransactWrite(ctx context.Context, fn func(core.TransactionBuilder) error) error
}

// Models binds the caller's table-bound models to the canonical rows. Go binds a
// table name to a model type, so the caller owns the model types and hands the
// store constructors; each constructor returns the model value the framework
// reads and writes and the embedded canonical row the store inspects.
//
// See docs/facetheory/isr-creation-accounting.md for the full snippet.
type Models struct {
	// NewBudget returns a caller budget model with its keys set and its row.
	NewBudget func(pk, sk string) (any, *BudgetRow)
	// NewEntry returns a caller entry model with its keys set and its row.
	NewEntry func(pk, sk string) (any, *EntryRow)
	// NewEntryPage returns a destination for one bounded entry query and a
	// reader that projects the decoded rows. Reaping needs it because a bulk
	// decode must target the caller's own model type.
	NewEntryPage func() (any, func() []EntryRow)
}

// EntryPage is the helper a caller uses to build Models.NewEntryPage for its own
// entry model type:
//
//	NewEntryPage: func() (any, func() []isrcreation.EntryRow) {
//		return isrcreation.EntryPage([]IsrEntry{}, func(e *IsrEntry) *isrcreation.EntryRow {
//			return &e.EntryRow
//		})
//	},
func EntryPage[E any](page []E, row func(*E) *EntryRow) (any, func() []EntryRow) {
	return &page, func() []EntryRow {
		rows := make([]EntryRow, 0, len(page))
		for i := range page {
			if ptr := row(&page[i]); ptr != nil {
				rows = append(rows, *ptr)
			}
		}
		return rows
	}
}

// Config is the accounting configuration of one scope's store.
type Config struct {
	Now                  func() int64
	Token                func() string
	Scope                Scope
	CapacityLimit        int64
	LeaseDurationSeconds int64
	TTLGraceSeconds      int64
	MaxAttempts          int
}

// Store is the fleet-wide ISR creation accounting store of one scope.
type Store struct {
	models    Models
	db        DB
	partition string
	cfg       Config
}

// Open validates the configuration and returns the scope's accounting store.
func Open(db DB, models Models, cfg Config) (*Store, error) {
	if db == nil {
		return nil, invalidInput("isr creation store requires a TableTheory DB")
	}
	if models.NewBudget == nil || models.NewEntry == nil || models.NewEntryPage == nil {
		return nil, invalidInput("isr creation store requires model constructors")
	}
	if err := cfg.Scope.Validate(); err != nil {
		return nil, err
	}
	partition, _, err := cfg.Scope.BudgetKey()
	if err != nil {
		return nil, err
	}
	if cfg.CapacityLimit <= 0 {
		return nil, invalidInput("isr creation capacity limit must be > 0")
	}
	if cfg.LeaseDurationSeconds < 0 || cfg.TTLGraceSeconds < 0 || cfg.MaxAttempts < 0 {
		return nil, invalidInput("isr creation configuration must not be negative")
	}
	return &Store{db: db, models: models, cfg: cfg.withDefaults(), partition: partition}, nil
}

// withDefaults fills the optional configuration knobs. Defaults live in code so
// every instance of a fleet runs the same window and the same attempt budget.
func (c Config) withDefaults() Config {
	if c.LeaseDurationSeconds == 0 {
		c.LeaseDurationSeconds = DefaultLeaseDurationSeconds
	}
	if c.TTLGraceSeconds == 0 {
		c.TTLGraceSeconds = DefaultTTLGraceSeconds
	}
	if c.MaxAttempts == 0 {
		c.MaxAttempts = DefaultMaxAttempts
	}
	if c.Now == nil {
		c.Now = func() int64 { return time.Now().Unix() }
	}
	if c.Token == nil {
		c.Token = newLeaseToken
	}
	return c
}

// Scope returns the accounting scope this store bounds.
func (s *Store) Scope() Scope { return s.cfg.Scope }

// CapacityLimit returns the configured fleet-wide capacity.
func (s *Store) CapacityLimit() int64 { return s.cfg.CapacityLimit }

// AcquireInput is one request for a creation lease.
type AcquireInput struct {
	// CacheKey identifies the ISR entry (param and query variant identity
	// included). Required.
	CacheKey string
	// OwnerID identifies the worker. Required: one owner per active lease.
	OwnerID string
	// NowUnix optionally overrides the store clock, in whole Unix seconds.
	NowUnix int64
	// LeaseDurationSeconds optionally overrides the configured window.
	LeaseDurationSeconds int64
}

// AcquireResult reports the outcome of an acquire.
type AcquireResult struct {
	Fresh          *EntryView
	Kind           string
	LeaseToken     string
	LeaseExpiresAt int64
	ActiveEntries  int64
	Admitted       bool
}

// Acquire admits or refuses one creation against the scope's fleet-wide budget.
//
// Every attempt reads the entry and budget rows strongly consistently, classifies
// the snapshot with Decide, and then makes the admission a single conditional
// transaction. The transaction, not the read, is the authority: a lost condition
// means another instance moved the budget, so the attempt is re-read and
// re-classified. A refusal never writes anything.
func (s *Store) Acquire(ctx context.Context, input AcquireInput) (AcquireResult, error) {
	if err := validateCacheKey(input.CacheKey); err != nil {
		return AcquireResult{}, err
	}
	if input.OwnerID == "" {
		return AcquireResult{}, invalidInput("isr creation owner is required")
	}
	now := input.NowUnix
	if now == 0 {
		now = s.cfg.Now()
	}
	duration := input.LeaseDurationSeconds
	if duration == 0 {
		duration = s.cfg.LeaseDurationSeconds
	}
	req := AcquireRequest{
		OwnerID:              input.OwnerID,
		NowUnix:              now,
		LeaseDurationSeconds: duration,
		CapacityLimit:        s.cfg.CapacityLimit,
	}

	for attempt := 0; attempt < s.cfg.MaxAttempts; attempt++ {
		snap, err := s.read(ctx, input.CacheKey)
		if err != nil {
			return AcquireResult{}, err
		}
		decision, err := Decide(req, snap)
		if err != nil {
			return AcquireResult{}, err
		}
		if decision.Refused() {
			return refusedAcquire(snap, decision), refusal(decision.Code)
		}
		token := decision.ExistingToken
		if decision.TokenSource == TokenSourceNew {
			token = s.cfg.Token()
		}
		if decision.CreateBudget {
			if ensureErr := s.ensureBudget(ctx, now); ensureErr != nil && ErrorCode(ensureErr) != CodeContended {
				return AcquireResult{}, ensureErr
			}
		}
		applied, err := s.applyAcquire(ctx, input.CacheKey, decision, req, token, now)
		if err != nil {
			return AcquireResult{}, err
		}
		if !applied {
			continue
		}
		return admittedAcquire(decision, snap, token, now+duration), nil
	}
	return AcquireResult{}, refusal(CodeContended)
}

// refusedAcquire projects a refusal onto the result a caller inspects. The count
// is reported so a consumer can log the budget state it was refused against; the
// fresh entry is carried only for CodeAlreadyFresh.
func refusedAcquire(snap Snapshot, decision Decision) AcquireResult {
	result := AcquireResult{Fresh: decision.Fresh}
	if snap.Budget != nil {
		result.ActiveEntries = snap.Budget.ActiveEntries
	}
	return result
}

// admittedAcquire projects an admission onto the result. A new count only moves
// for admit_new: a takeover reuses the slot the entry already held and a renewal
// keeps its own.
func admittedAcquire(decision Decision, snap Snapshot, token string, expiresAt int64) AcquireResult {
	count := int64(0)
	if snap.Budget != nil {
		count = snap.Budget.ActiveEntries
	}
	if decision.Kind == KindAdmitNew {
		count++
	}
	return AcquireResult{
		Admitted:       true,
		Kind:           decision.Kind,
		LeaseToken:     token,
		LeaseExpiresAt: expiresAt,
		ActiveEntries:  count,
	}
}

// CommitInput is the payload of a completed ISR generation.
type CommitInput struct {
	CacheKey          string
	OwnerID           string
	LeaseToken        string
	HTMLPointer       string
	ContentType       string
	ETag              string
	GeneratedAtUnix   int64
	RevalidateSeconds int64
	StatusCode        int64
	NowUnix           int64
}

// Commit publishes a generation under the lease that produced it.
//
// Commit never touches the budget: the slot was counted when the lease was
// admitted, so a commit - including a retried one - can never double count. The
// write is conditional on the caller still owning a live lease, so a stale owner
// cannot publish over a lease that expired or was taken over.
func (s *Store) Commit(ctx context.Context, input CommitInput) error {
	if err := validateCacheKey(input.CacheKey); err != nil {
		return err
	}
	if input.OwnerID == "" {
		return invalidInput("isr creation owner is required")
	}
	if input.LeaseToken == "" {
		return invalidInput("isr creation lease token is required")
	}
	if input.HTMLPointer == "" {
		return invalidInput("isr creation html pointer is required")
	}
	if input.GeneratedAtUnix <= 0 {
		return invalidInput("isr creation generated at must be > 0")
	}
	if input.RevalidateSeconds <= 0 {
		return invalidInput("isr creation revalidate seconds must be > 0")
	}
	now := input.NowUnix
	if now == 0 {
		now = s.cfg.Now()
	}
	freshUntil := input.GeneratedAtUnix + input.RevalidateSeconds

	model, _ := s.entryModel(input.CacheKey)
	err := s.db.TransactWrite(ctx, func(tx core.TransactionBuilder) error {
		tx.UpdateWithBuilder(model, func(ub core.UpdateBuilder) error {
			ub.Set("schemaVersion", SchemaVersion)
			ub.Set("creationState", StateFresh)
			ub.Set("freshUntil", freshUntil)
			ub.Set("generatedAt", input.GeneratedAtUnix)
			ub.Set("revalidateSeconds", input.RevalidateSeconds)
			ub.Set("htmlPointer", input.HTMLPointer)
			ub.Set("contentType", input.ContentType)
			ub.Set("statusCode", input.StatusCode)
			ub.Set("etag", input.ETag)
			ub.Set("ttl", freshUntil+s.cfg.TTLGraceSeconds)
			ub.Set("updatedAt", time.Unix(now, 0).UTC())
			return nil
		}, expressionCondition(commitCondition, map[string]any{
			placeholderOwner:   input.OwnerID,
			placeholderToken:   input.LeaseToken,
			placeholderLeased:  StateLeased,
			placeholderFresh:   StateFresh,
			placeholderNow:     now,
			placeholderGen:     input.GeneratedAtUnix,
			placeholderPointer: input.HTMLPointer,
		}))
		return nil
	})
	if err == nil {
		return nil
	}
	if !errors.Is(err, theorydbErrors.ErrConditionFailed) {
		return err
	}
	return s.classifyCommit(ctx, input, now)
}

// ReleaseInput abandons a held creation lease.
type ReleaseInput struct {
	// CacheKey identifies the ISR entry. Required.
	CacheKey string
	// OwnerID identifies the worker that holds the lease. Required.
	OwnerID string
	// LeaseToken is the token the acquire returned. Required.
	LeaseToken string
}

// Release frees a held creation slot after a failed or abandoned regeneration.
//
// The delete and the budget decrement are one transaction, so a slot is never
// freed twice and a retried release cannot double count. Releasing an entry that
// is already gone is a no-op success, and releasing a committed entry is a no-op
// success too: a release never deletes fresh content.
func (s *Store) Release(ctx context.Context, input ReleaseInput) error {
	if err := validateCacheKey(input.CacheKey); err != nil {
		return err
	}
	if input.OwnerID == "" {
		return invalidInput("isr creation owner is required")
	}
	if input.LeaseToken == "" {
		return invalidInput("isr creation lease token is required")
	}
	return s.deleteEntry(ctx, input.CacheKey, input.OwnerID, input.LeaseToken)
}

// InvalidateInput purges one counted entry regardless of who holds it.
type InvalidateInput struct {
	// CacheKey identifies the ISR entry. Required.
	CacheKey string
}

// Invalidate removes a counted entry and frees its slot in one transaction. It is
// the purge a FaceTheory IsrMetaStore.invalidate needs; a missing row is a no-op
// success.
func (s *Store) Invalidate(ctx context.Context, input InvalidateInput) error {
	if err := validateCacheKey(input.CacheKey); err != nil {
		return err
	}
	return s.deleteEntry(ctx, input.CacheKey, "", "")
}

// Get reads one entry strongly consistently and reports whether it is fresh at
// the store clock, or at nowUnix when supplied.
func (s *Store) Get(ctx context.Context, cacheKey string, nowUnix int64) (EntryView, bool, error) {
	if err := validateCacheKey(cacheKey); err != nil {
		return EntryView{}, false, err
	}
	now := nowUnix
	if now == 0 {
		now = s.cfg.Now()
	}
	row, err := s.readEntry(ctx, cacheKey)
	if err != nil {
		return EntryView{}, false, err
	}
	if row == nil {
		return EntryView{}, false, nil
	}
	if err := requireSupportedSchema(row.SchemaVersion); err != nil {
		return EntryView{}, false, err
	}
	view := row.View()
	return view, view.Fresh(now), nil
}

// Budget reads the scope's budget row. A nil budget means the scope has never
// admitted anything.
func (s *Store) Budget(ctx context.Context) (*BudgetRow, error) {
	model, row := s.budgetModel()
	err := s.db.Model(model).WithContext(ctx).Where("pk", "=", row.PK).Where("sk", "=", row.SK).First(model)
	if err != nil {
		if errors.Is(err, theorydbErrors.ErrItemNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return row, nil
}

// EnsureScope creates or converges the scope's budget row.
//
// A scope with no live entries converges to the configured capacity, which is the
// migration step for changing a cap. A scope with live entries refuses a
// different capacity with CodeCapacityConfigMismatch rather than reinterpreting a
// budget other instances are already enforcing; the supported change is a new
// policy version, which is a new scope.
func (s *Store) EnsureScope(ctx context.Context, nowUnix int64) error {
	now := nowUnix
	if now == 0 {
		now = s.cfg.Now()
	}
	err := s.ensureBudget(ctx, now)
	if ErrorCode(err) == CodeContended {
		// A concurrent creator won the row; the scope is ensured either way.
		return nil
	}
	return err
}

// ReapResult reports what one reap pass reclaimed.
type ReapResult struct {
	// Reaped is how many expired entries were reclaimed and freed.
	Reaped int
	// Skipped is how many candidates were no longer expired when reclaimed.
	Skipped int
}

// ReapExpired reclaims at most limit expired entries of this scope.
//
// Reaping is bounded and cannot delete fresh content: the query only selects rows
// past their own boundary, and each delete is conditional on the same boundary, so
// a row that was re-leased or re-committed after the query fails its condition and
// is skipped. Reaping frees accounting slots only; retiring a body stays the
// consumer's object-lifecycle job.
func (s *Store) ReapExpired(ctx context.Context, nowUnix int64, limit int) (ReapResult, error) {
	now := nowUnix
	if now == 0 {
		now = s.cfg.Now()
	}
	if limit == 0 {
		limit = DefaultReapLimit
	}
	if limit < 0 || limit > MaxReapLimit {
		return ReapResult{}, invalidInput("isr creation reap limit must be within 1..%d", MaxReapLimit)
	}
	partition, err := s.cfg.Scope.BudgetPartitionKey()
	if err != nil {
		return ReapResult{}, err
	}

	expiredLeases, err := s.queryEntries(ctx, partition, "creationState", StateLeased, "leaseExpiresAt", now, limit)
	if err != nil {
		return ReapResult{}, err
	}
	expiredFresh, err := s.queryEntries(ctx, partition, "creationState", StateFresh, "freshUntil", now, limit)
	if err != nil {
		return ReapResult{}, err
	}

	result := ReapResult{}
	for _, row := range append(expiredLeases, expiredFresh...) {
		if !Reapable(&row, now) {
			result.Skipped++
			continue
		}
		reaped, err := s.reapOne(ctx, row, now)
		if err != nil {
			return result, err
		}
		if reaped {
			result.Reaped++
			continue
		}
		result.Skipped++
	}
	return result, nil
}

func (s *Store) queryEntries(ctx context.Context, partition, stateAttribute, state string, boundaryAttribute string, now int64, limit int) ([]EntryRow, error) {
	model, _ := s.models.NewEntry(partition, "")
	page, read := s.models.NewEntryPage()
	err := s.db.Model(model).
		WithContext(ctx).
		Where("pk", "=", partition).
		Where("sk", "begins_with", EntrySortKeyPrefix).
		Filter(stateAttribute, "=", state).
		Filter(boundaryAttribute, "<=", now).
		Limit(limit).
		All(page)
	if err != nil {
		if errors.Is(err, theorydbErrors.ErrItemNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return read(), nil
}

func (s *Store) reapOne(ctx context.Context, row EntryRow, now int64) (bool, error) {
	entryModel, entryRow := s.models.NewEntry(row.PK, row.SK)
	*entryRow = row
	budgetModel, _ := s.budgetModel()
	err := s.db.TransactWrite(ctx, func(tx core.TransactionBuilder) error {
		tx.Delete(entryModel, expressionCondition(reapCondition, map[string]any{
			placeholderLeased: StateLeased,
			placeholderFresh:  StateFresh,
			placeholderNow:    now,
		}))
		tx.UpdateWithBuilder(budgetModel, func(ub core.UpdateBuilder) error {
			ub.Add("activeEntries", int64(-1))
			return nil
		}, expressionCondition(budgetDecrementCondition, map[string]any{placeholderZero: int64(0)}))
		return nil
	})
	if err == nil {
		return true, nil
	}
	if errors.Is(err, theorydbErrors.ErrConditionFailed) {
		return false, nil
	}
	return false, err
}

func (s *Store) deleteEntry(ctx context.Context, cacheKey, ownerID, token string) error {
	entryModel, _ := s.entryModel(cacheKey)
	budgetModel, _ := s.budgetModel()
	condition := invalidateCondition
	values := map[string]any{}
	if token != "" {
		condition = releaseCondition
		values[placeholderOwner] = ownerID
		values[placeholderToken] = token
		values[placeholderLeased] = StateLeased
	}
	err := s.db.TransactWrite(ctx, func(tx core.TransactionBuilder) error {
		tx.Delete(entryModel, expressionCondition(condition, values))
		tx.UpdateWithBuilder(budgetModel, func(ub core.UpdateBuilder) error {
			ub.Add("activeEntries", int64(-1))
			return nil
		}, expressionCondition(budgetDecrementCondition, map[string]any{placeholderZero: int64(0)}))
		return nil
	})
	if err == nil {
		return nil
	}
	if !errors.Is(err, theorydbErrors.ErrConditionFailed) {
		return err
	}
	row, readErr := s.readEntry(ctx, cacheKey)
	if readErr != nil {
		return readErr
	}
	if row == nil || row.CreationState == StateFresh {
		// Already gone, or a committed generation: nothing to release, and fresh
		// content is never deleted by a release.
		return nil
	}
	if token != "" && (row.OwnerID != ownerID || row.LeaseToken != token) {
		return refusal(CodeNotOwner)
	}
	return refusal(CodeContended)
}

func (s *Store) classifyCommit(ctx context.Context, input CommitInput, now int64) error {
	row, err := s.readEntry(ctx, input.CacheKey)
	if err != nil {
		return err
	}
	if row == nil {
		return refusal(CodeNotOwner)
	}
	if row.CreationState == StateFresh &&
		row.OwnerID == input.OwnerID &&
		row.LeaseToken == input.LeaseToken &&
		row.HTMLPointer == input.HTMLPointer &&
		row.GeneratedAt == input.GeneratedAtUnix {
		// A replayed commit for the generation this lease already published is a
		// success, not a second write.
		return nil
	}
	if row.OwnerID != input.OwnerID || row.LeaseToken != input.LeaseToken {
		return refusal(CodeNotOwner)
	}
	if row.CreationState == StateLeased && row.LeaseExpiresAt <= now {
		return refusal(CodeLeaseExpired)
	}
	return refusal(CodeNotOwner)
}

func (s *Store) applyAcquire(
	ctx context.Context,
	cacheKey string,
	decision Decision,
	req AcquireRequest,
	token string,
	now int64,
) (bool, error) {
	entryModel, entryRow := s.entryModel(cacheKey)
	leaseExpiresAt := now + req.LeaseDurationSeconds
	budgetModel, _ := s.budgetModel()

	err := s.db.TransactWrite(ctx, func(tx core.TransactionBuilder) error {
		switch decision.Kind {
		case KindAdmitNew:
			applyLeaseRow(entryRow, req.OwnerID, token, leaseExpiresAt, now, s.cfg.TTLGraceSeconds)
			tx.Create(entryModel)
			tx.UpdateWithBuilder(budgetModel, func(ub core.UpdateBuilder) error {
				ub.Add("activeEntries", int64(1))
				return nil
			}, expressionCondition(budgetAdmitCondition, map[string]any{
				":isr_cap": s.cfg.CapacityLimit,
			}))
		case KindAdmitTakeover:
			applyLeaseRow(entryRow, req.OwnerID, token, leaseExpiresAt, now, s.cfg.TTLGraceSeconds)
			tx.UpdateWithBuilder(entryModel, func(ub core.UpdateBuilder) error {
				ub.Set("schemaVersion", SchemaVersion)
				ub.Set("creationState", StateLeased)
				ub.Set("ownerId", req.OwnerID)
				ub.Set("leaseToken", token)
				ub.Set("leaseExpiresAt", leaseExpiresAt)
				ub.Set("ttl", leaseExpiresAt+s.cfg.TTLGraceSeconds)
				ub.Set("updatedAt", time.Unix(now, 0).UTC())
				ub.Remove("freshUntil")
				ub.Remove("generatedAt")
				ub.Remove("revalidateSeconds")
				ub.Remove("htmlPointer")
				ub.Remove("contentType")
				ub.Remove("statusCode")
				ub.Remove("etag")
				return nil
			}, expressionCondition(takeoverCondition, map[string]any{
				placeholderLeased: StateLeased,
				placeholderFresh:  StateFresh,
				placeholderNow:    now,
			}))
		case KindRenew:
			tx.UpdateWithBuilder(entryModel, func(ub core.UpdateBuilder) error {
				ub.Set("leaseExpiresAt", leaseExpiresAt)
				ub.Set("ttl", leaseExpiresAt+s.cfg.TTLGraceSeconds)
				ub.Set("updatedAt", time.Unix(now, 0).UTC())
				return nil
			}, expressionCondition(renewCondition, map[string]any{
				placeholderOwner:  req.OwnerID,
				placeholderToken:  token,
				placeholderLeased: StateLeased,
				placeholderNow:    now,
			}))
		default:
			return fmt.Errorf("isr creation: unsupported admission kind %q", decision.Kind)
		}
		return nil
	})
	if err == nil {
		return true, nil
	}
	if errors.Is(err, theorydbErrors.ErrConditionFailed) {
		return false, nil
	}
	return false, err
}

func (s *Store) ensureBudget(ctx context.Context, now int64) error {
	partition, sortKey, err := s.cfg.Scope.BudgetKey()
	if err != nil {
		return err
	}
	model, row := s.models.NewBudget(partition, sortKey)
	row.SchemaVersion = SchemaVersion
	row.CapacityLimit = s.cfg.CapacityLimit
	row.ActiveEntries = 0
	row.CreatedAt = time.Unix(now, 0).UTC()
	row.UpdatedAt = row.CreatedAt
	err = s.db.TransactWrite(ctx, func(tx core.TransactionBuilder) error {
		tx.Create(model)
		return nil
	})
	if err == nil {
		return nil
	}
	if !errors.Is(err, theorydbErrors.ErrConditionFailed) {
		return err
	}

	stored, err := s.Budget(ctx)
	if err != nil {
		return err
	}
	if stored == nil {
		return refusal(CodeContended)
	}
	if err := requireSupportedSchema(stored.SchemaVersion); err != nil {
		return err
	}
	if stored.CapacityLimit == s.cfg.CapacityLimit {
		return nil
	}
	if stored.ActiveEntries != 0 {
		return refusal(CodeCapacityConfigMismatch)
	}
	convergeModel, _ := s.models.NewBudget(partition, sortKey)
	convergeErr := s.db.TransactWrite(ctx, func(tx core.TransactionBuilder) error {
		tx.UpdateWithBuilder(convergeModel, func(ub core.UpdateBuilder) error {
			ub.Set("capacityLimit", s.cfg.CapacityLimit)
			ub.Set("updatedAt", time.Unix(now, 0).UTC())
			return nil
		}, expressionCondition(budgetConvergeCondition, map[string]any{
			placeholderZero: int64(0),
			placeholderPrev: stored.CapacityLimit,
		}))
		return nil
	})
	if convergeErr == nil {
		return nil
	}
	if errors.Is(convergeErr, theorydbErrors.ErrConditionFailed) {
		return refusal(CodeCapacityConfigMismatch)
	}
	return convergeErr
}

func (s *Store) read(ctx context.Context, cacheKey string) (Snapshot, error) {
	entry, err := s.readEntry(ctx, cacheKey)
	if err != nil {
		return Snapshot{}, err
	}
	budget, err := s.Budget(ctx)
	if err != nil {
		return Snapshot{}, err
	}
	return Snapshot{Budget: budget, Entry: entry}, nil
}

func (s *Store) readEntry(ctx context.Context, cacheKey string) (*EntryRow, error) {
	model, row := s.entryModel(cacheKey)
	err := s.db.Model(model).WithContext(ctx).Where("pk", "=", row.PK).Where("sk", "=", row.SK).First(model)
	if err != nil {
		if errors.Is(err, theorydbErrors.ErrItemNotFound) {
			return nil, nil
		}
		return nil, err
	}
	return row, nil
}

func (s *Store) entryModel(cacheKey string) (any, *EntryRow) {
	sortKey := ""
	if cacheKey != "" {
		sortKey = entrySortKey(cacheKey)
	}
	return s.models.NewEntry(s.partition, sortKey)
}

func (s *Store) budgetModel() (any, *BudgetRow) {
	return s.models.NewBudget(s.partition, BudgetSortKey)
}

func applyLeaseRow(row *EntryRow, ownerID, token string, leaseExpiresAt, now, ttlGrace int64) {
	row.SchemaVersion = SchemaVersion
	row.CreationState = StateLeased
	row.OwnerID = ownerID
	row.LeaseToken = token
	row.LeaseExpiresAt = leaseExpiresAt
	row.FreshUntil = 0
	row.GeneratedAt = 0
	row.RevalidateSeconds = 0
	row.HTMLPointer = ""
	row.ContentType = ""
	row.StatusCode = 0
	row.ETag = ""
	row.TTL = leaseExpiresAt + ttlGrace
	row.CreatedAt = time.Unix(now, 0).UTC()
	row.UpdatedAt = row.CreatedAt
}

func validateCacheKey(cacheKey string) error {
	return validateKeyPart("cacheKey", cacheKey)
}

func expressionCondition(expression string, values map[string]any) core.TransactCondition {
	return core.TransactCondition{
		Kind:       core.TransactConditionKindExpression,
		Expression: expression,
		Values:     values,
	}
}

func newLeaseToken() string {
	buffer := make([]byte, 16)
	if _, err := rand.Read(buffer); err != nil {
		// A token that could collide is worse than no lease: fall back to a value
		// that is still unique enough to keep ownership checks meaningful.
		return fmt.Sprintf("isr-lease-%d", time.Now().UnixNano())
	}
	return hex.EncodeToString(buffer)
}

func refusal(code string) error {
	for _, sentinel := range []*Error{
		ErrCapacityExceeded,
		ErrAlreadyFresh,
		ErrLeaseHeld,
		ErrLeaseExpired,
		ErrNotOwner,
		ErrCapacityConfigMismatch,
		ErrSchemaUnsupported,
		ErrContended,
		ErrInvalidRequest,
	} {
		if sentinel.Code == code {
			return &Error{Code: sentinel.Code, Message: sentinel.Message, Err: sentinel}
		}
	}
	return &Error{Code: code}
}

// Expression placeholder names. They are declared once so every condition and
// every value map in this file uses the same literal: a typo in a placeholder
// name would turn a condition into a runtime validation error instead of a
// rejected write.
const (
	placeholderLeased  = ":isr_leased"
	placeholderFresh   = ":isr_fresh"
	placeholderNow     = ":isr_now"
	placeholderZero    = ":isr_zero"
	placeholderOwner   = ":isr_owner"
	placeholderToken   = ":isr_token"
	placeholderGen     = ":isr_gen"
	placeholderPointer = ":isr_pointer"
	placeholderPrev    = ":isr_prev"
)

// The conditional expressions below are the correctness boundary of the model.
// They use literal attribute names - the model's own camelCase attributes, none of
// which is a DynamoDB reserved word - so all three runtimes express the same
// conditions with the same text.
const (
	// budgetAdmitCondition is the fleet-wide cap: the budget must be below the
	// configured limit, and the stored cap must equal the configured cap so two
	// instances never enforce different limits on one scope.
	budgetAdmitCondition = "(activeEntries < :isr_cap) AND (capacityLimit = :isr_cap)"
	// budgetDecrementCondition keeps a freed slot from driving the count negative.
	budgetDecrementCondition = "activeEntries > :isr_zero"
	// budgetConvergeCondition is the zero-entry migration step for a changed cap.
	budgetConvergeCondition = "(activeEntries = :isr_zero) AND (capacityLimit = :isr_prev)"
	// takeoverCondition admits only an entry whose own boundary has passed.
	takeoverCondition = "((creationState = :isr_leased) AND (leaseExpiresAt <= :isr_now)) OR ((creationState = :isr_fresh) AND (freshUntil <= :isr_now))"
	// renewCondition extends only a lease the same owner still holds and that has
	// not expired.
	renewCondition = "(creationState = :isr_leased) AND (ownerId = :isr_owner) AND (leaseToken = :isr_token) AND (leaseExpiresAt > :isr_now)"
	// commitCondition publishes only under a live, owned lease. Its second
	// alternative makes a replayed commit of the same generation a success.
	commitCondition = "((creationState = :isr_leased) AND (ownerId = :isr_owner) AND (leaseToken = :isr_token) AND (leaseExpiresAt > :isr_now)) OR ((creationState = :isr_fresh) AND (ownerId = :isr_owner) AND (leaseToken = :isr_token) AND (generatedAt = :isr_gen) AND (htmlPointer = :isr_pointer))"
	// releaseCondition frees a lease the caller owns; a committed entry never
	// matches, so a release cannot delete fresh content.
	releaseCondition = "(creationState = :isr_leased) AND (ownerId = :isr_owner) AND (leaseToken = :isr_token)"
	// invalidateCondition requires the row to exist; an absent row is a no-op.
	invalidateCondition = "attribute_exists(pk)"
	// reapCondition deletes only a row still past its own boundary.
	reapCondition = "((creationState = :isr_leased) AND (leaseExpiresAt <= :isr_now)) OR ((creationState = :isr_fresh) AND (freshUntil <= :isr_now))"
)
