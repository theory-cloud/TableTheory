package isrcreation_test

import (
	"context"
	"strconv"
	"sync"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

const testTable = "isr_creation_accounting_test"

// The canonical rows are table-agnostic; these two types are the caller's
// table-bound models, exactly as a consumer binds them.
type testBudget struct{ isrcreation.BudgetRow }

func (testBudget) TableName() string { return testTable }

type testEntry struct{ isrcreation.EntryRow }

func (testEntry) TableName() string { return testTable }

func testModels() isrcreation.Models {
	return isrcreation.Models{
		NewBudget: func(pk, sk string) (any, *isrcreation.BudgetRow) {
			model := &testBudget{BudgetRow: isrcreation.BudgetRow{PK: pk, SK: sk}}
			return model, &model.BudgetRow
		},
		NewEntry: func(pk, sk string) (any, *isrcreation.EntryRow) {
			model := &testEntry{EntryRow: isrcreation.EntryRow{PK: pk, SK: sk}}
			return model, &model.EntryRow
		},
		NewEntryPage: func() (any, func() []isrcreation.EntryRow) {
			return isrcreation.EntryPage([]testEntry{}, func(e *testEntry) *isrcreation.EntryRow {
				return &e.EntryRow
			})
		},
	}
}

func testScope() isrcreation.Scope {
	return isrcreation.Scope{Tenant: "acme", Route: "/products/{slug}", Policy: "isr-policy-v1"}
}

type harness struct {
	fake  *fakedb.Fake
	db    core.ExtendedDB
	store *isrcreation.Store
	now   int64
	mu    sync.Mutex
	seq   int
}

func newHarness(t *testing.T, capacity int64, options ...func(*isrcreation.Config)) *harness {
	t.Helper()
	h := &harness{fake: fakedb.New(), now: 1_000}
	cfg := isrcreation.Config{
		Scope:         testScope(),
		CapacityLimit: capacity,
		Now:           func() int64 { return h.clock() },
		Token:         func() string { return h.nextToken() },
	}
	for _, option := range options {
		option(&cfg)
	}
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, h.fake)
	require.NoError(t, err)
	require.NoError(t, db.CreateTable(&testEntry{}))
	store, err := isrcreation.Open(db, testModels(), cfg)
	require.NoError(t, err)
	h.db = db
	h.store = store
	return h
}

func (h *harness) clock() int64 {
	h.mu.Lock()
	defer h.mu.Unlock()
	return h.now
}

func (h *harness) setClock(now int64) {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.now = now
}

func (h *harness) nextToken() string {
	h.mu.Lock()
	defer h.mu.Unlock()
	h.seq++
	return "token-" + string(rune('a'+h.seq%26)) + time.Duration(h.seq).String()
}

func (h *harness) items() []map[string]types.AttributeValue {
	return h.fake.Items(testTable)
}

func (h *harness) requireBudget(t *testing.T) isrcreation.BudgetRow {
	t.Helper()
	budget, err := h.store.Budget(context.Background())
	require.NoError(t, err)
	require.NotNil(t, budget, "the scope budget must exist")
	return *budget
}

// seedBudget writes the scope budget row directly, standing in for another
// instance that moved the budget between a read and its conditional write.
func (h *harness) seedBudget(t *testing.T, active, capacity int64) {
	t.Helper()
	partition, err := testScope().BudgetPartitionKey()
	require.NoError(t, err)
	items := h.fake.Items(testTable)
	for _, item := range items {
		if attributeString(item, "sk") == isrcreation.BudgetSortKey {
			require.NoError(t, h.fake.Seed(testTable, map[string]types.AttributeValue{
				"pk":            &types.AttributeValueMemberS{Value: partition},
				"sk":            &types.AttributeValueMemberS{Value: isrcreation.BudgetSortKey},
				"schemaVersion": &types.AttributeValueMemberS{Value: isrcreation.SchemaVersion},
				"capacityLimit": &types.AttributeValueMemberN{Value: itoa(capacity)},
				"activeEntries": &types.AttributeValueMemberN{Value: itoa(active)},
			}))
			return
		}
	}
	require.NoError(t, h.fake.Seed(testTable, map[string]types.AttributeValue{
		"pk":            &types.AttributeValueMemberS{Value: partition},
		"sk":            &types.AttributeValueMemberS{Value: isrcreation.BudgetSortKey},
		"schemaVersion": &types.AttributeValueMemberS{Value: isrcreation.SchemaVersion},
		"capacityLimit": &types.AttributeValueMemberN{Value: itoa(capacity)},
		"activeEntries": &types.AttributeValueMemberN{Value: itoa(active)},
	}))
}

func itoa(value int64) string {
	return strconv.FormatInt(value, 10)
}

func attributeString(item map[string]types.AttributeValue, name string) string {
	value, ok := item[name].(*types.AttributeValueMemberS)
	if !ok {
		return ""
	}
	return value.Value
}
