package theorydb_test

import (
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"

	tabletheory "github.com/theory-cloud/tabletheory/v6"
	"github.com/theory-cloud/tabletheory/v6/pkg/core"
	"github.com/theory-cloud/tabletheory/v6/pkg/session"
	"github.com/theory-cloud/tabletheory/v6/pkg/testing/fakedb"
)

// atomicPrimitivesPath is the shared atomic-primitives table the Go, TypeScript
// and Python suites all consume.
const atomicPrimitivesPath = "../../contract-tests/serialization/atomic-primitives.yml"

//nolint:govet // Field order mirrors the shared YAML document so the fixture is readable beside the table.
type atomicPrimitivesFixture struct {
	Name       string                       `yaml:"name"`
	Runtimes   []string                     `yaml:"runtimes"`
	Primitives []string                     `yaml:"primitives"`
	Facts      map[string]map[string]string `yaml:"facts"`
}

//nolint:govet // Field order mirrors the production model shape.
type atomicCounterItem struct {
	PK      string `theorydb:"pk,attr:PK" json:"PK"`
	SK      string `theorydb:"sk,attr:SK" json:"SK"`
	Counter int64  `theorydb:"attr:counter,omitempty" json:"counter,omitempty"`
	Floor   int64  `theorydb:"attr:floor,omitempty" json:"floor,omitempty"`
}

func (atomicCounterItem) TableName() string { return "atomic_primitives" }

func loadAtomicPrimitives(t *testing.T) atomicPrimitivesFixture {
	t.Helper()
	raw, err := os.ReadFile(filepath.FromSlash(atomicPrimitivesPath))
	require.NoError(t, err, "the shared atomic-primitives table must exist at %s", atomicPrimitivesPath)

	var fixture atomicPrimitivesFixture
	require.NoError(t, yaml.Unmarshal(raw, &fixture))
	require.NotEmpty(t, fixture.Facts)
	return fixture
}

func newAtomicCounter(t *testing.T) core.AtomicCounter {
	t.Helper()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fakedb.New())
	require.NoError(t, err)

	counter, ok := db.(core.AtomicCounter)
	require.True(t, ok, "the TableTheory database must implement core.AtomicCounter")
	return counter
}

func atomicItem(partition string) *atomicCounterItem {
	return &atomicCounterItem{PK: partition, SK: "STATE"}
}

// observeAtomicPrimitives runs every behavior the shared table names and
// reports, per fact, whether this runtime satisfied it.
func observeAtomicPrimitives(t *testing.T) map[string]bool {
	t.Helper()
	ctx := context.Background()
	observed := map[string]bool{}

	// --- increment ---------------------------------------------------------
	counter := newAtomicCounter(t)
	fresh := atomicItem("INCREMENT#FRESH")
	first, err := counter.Increment(ctx, fresh, "counter", 1)
	require.NoError(t, err)
	observed["increment_fresh_item_reports_operand"] = first == 1
	observed["increment_reports_the_written_value"] = first == 1

	second, err := counter.Increment(ctx, fresh, "counter", 1)
	require.NoError(t, err)
	observed["increment_accumulates"] = second == 2

	// A negative operand decrements, which is the same ADD operator and must not
	// be a separate code path.
	back, err := counter.Increment(ctx, fresh, "counter", -2)
	require.NoError(t, err)
	observed["increment_accepts_a_negative_operand"] = back == 0

	// An increment against an item that does not exist yet creates it with the
	// counter alone; nothing else about the item has to pre-exist.
	absent := newAtomicCounter(t)
	value, err := absent.Increment(ctx, atomicItem("INCREMENT#ABSENT"), "counter", 7)
	require.NoError(t, err)
	observed["increment_fresh_item_reports_operand"] = observed["increment_fresh_item_reports_operand"] && value == 7

	// --- advance -----------------------------------------------------------
	forward := newAtomicCounter(t)
	floorItem := atomicItem("ADVANCE#FLOOR")

	fromAbsent, err := forward.Advance(ctx, floorItem, "floor", 10)
	require.NoError(t, err)
	observed["advance_from_absent_reports_advanced"] = fromAbsent.Advanced && fromAbsent.Value == 10

	moved, err := forward.Advance(ctx, floorItem, "floor", 20)
	require.NoError(t, err)
	observed["advance_forward_reports_advanced"] = moved.Advanced && moved.Value == 20

	backwards, err := forward.Advance(ctx, floorItem, "floor", 5)
	require.NoError(t, err, "advancing backwards must be a no-op, never an error")
	observed["advance_backwards_reports_not_advanced"] = !backwards.Advanced
	observed["advance_backwards_keeps_the_higher_value"] = backwards.Value == 20

	equal, err := forward.Advance(ctx, floorItem, "floor", 20)
	require.NoError(t, err)
	observed["advance_equal_reports_not_advanced"] = !equal.Advanced && equal.Value == 20

	// The no-op must not have written anything: a third forward advance still
	// starts from 20.
	stillForward, err := forward.Advance(ctx, floorItem, "floor", 21)
	require.NoError(t, err)
	observed["advance_backwards_keeps_the_higher_value"] =
		observed["advance_backwards_keeps_the_higher_value"] && stillForward.Advanced && stillForward.Value == 21

	return observed
}

// TestSharedAtomicPrimitivesTableGoColumn asserts the Go column of the shared
// atomic-primitives table.
//
// Coverage is pinned in both directions: every fact the table declares must be
// observed here, and every fact observed here must be declared there. A removed
// row and a removed assertion both fail.
func TestSharedAtomicPrimitivesTableGoColumn(t *testing.T) {
	fixture := loadAtomicPrimitives(t)
	require.Contains(t, fixture.Runtimes, "go")
	require.ElementsMatch(t, []string{"increment", "advance"}, fixture.Primitives)

	observed := observeAtomicPrimitives(t)

	for fact, column := range fixture.Facts {
		want, declared := column["go"]
		require.True(t, declared, "fact %q declares no go expectation", fact)

		got, covered := observed[fact]
		require.True(t, covered, "the go suite does not observe the declared fact %q", fact)
		assert.Equal(t, want == "true", got, "go column of fact %q", fact)
	}

	for fact := range observed {
		_, declared := fixture.Facts[fact]
		assert.True(t, declared, "the go suite observes %q, which the shared table does not declare", fact)
	}
}

// TestAtomicPrimitives_RefuseAttributesTheyMustNotRewrite pins the validation
// that stops a counter from becoming a way to corrupt an item: the primitives
// address one numeric attribute that is not part of the key, the lock, the
// lifecycle fields, the TTL or the encrypted surface.
func TestAtomicPrimitives_RefuseAttributesTheyMustNotRewrite(t *testing.T) {
	ctx := context.Background()
	counter := newAtomicCounter(t)
	item := atomicItem("VALIDATION")

	for _, attribute := range []string{"PK", "SK", "version", "createdAt", "updatedAt", "noSuchAttribute"} {
		_, err := counter.Increment(ctx, item, attribute, 1)
		require.Error(t, err, "increment must refuse attribute %q", attribute)

		_, err = counter.Advance(ctx, item, attribute, 1)
		require.Error(t, err, "advance must refuse attribute %q", attribute)
	}

	var nonNumeric atomicValidationItem
	_, err := counter.Increment(ctx, &nonNumeric, "label", 1)
	require.Error(t, err, "increment must refuse a non-numeric attribute")
}

//nolint:govet // Field order mirrors the production model shape.
type atomicValidationItem struct {
	PK    string `theorydb:"pk,attr:PK" json:"PK"`
	SK    string `theorydb:"sk,attr:SK" json:"SK"`
	Label string `theorydb:"attr:label,omitempty" json:"label,omitempty"`
}

func (atomicValidationItem) TableName() string { return "atomic_validation" }
