package integration

import (
	"context"
	"fmt"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
)

// AtomicPrimitivesItem is the model the atomic-primitive integration suite
// drives. Both attributes are plain numbers: the primitives address one numeric
// attribute that is not a key, a lock, a lifecycle field, a TTL or encrypted.
//
//nolint:govet // Field order mirrors the production model shape.
type AtomicPrimitivesItem struct {
	PK      string `theorydb:"pk,attr:PK" json:"PK"`
	SK      string `theorydb:"sk,attr:SK" json:"SK"`
	Counter int64  `theorydb:"attr:counter,omitempty" json:"counter,omitempty"`
	Floor   int64  `theorydb:"attr:floor,omitempty" json:"floor,omitempty"`
}

func (AtomicPrimitivesItem) TableName() string { return "atomic_primitives_integration" }

// atomicPartition scopes one test run's item so a rerun never starts from a
// warm counter and the assertion on 1..N stays a statement about this run.
func atomicPartition(prefix string) string {
	return fmt.Sprintf("%s#%d", prefix, time.Now().UnixNano())
}

func atomicCounter(t *testing.T, tc *TestContext) core.AtomicCounter {
	t.Helper()
	counter, ok := tc.DB.(core.AtomicCounter)
	require.True(t, ok, "the TableTheory database must implement core.AtomicCounter")
	return counter
}

// TestAtomicPrimitives_ConcurrentIncrementsAreDistinctAndOrdered is the claim the
// whole primitive rests on: N concurrent increments of one attribute, with no
// read-modify-write anywhere, produce N distinct values covering exactly 1..N.
//
// The assertion is on the multiset, not on the arrival order: DynamoDB orders
// the commits, so the set proves nothing was lost or double-counted.
func TestAtomicPrimitives_ConcurrentIncrementsAreDistinctAndOrdered(t *testing.T) {
	testCtx := InitTestDB(t)
	testCtx.CreateTableIfNotExists(t, &AtomicPrimitivesItem{})

	const workers = 25
	ctx := context.Background()
	counter := atomicCounter(t, testCtx)
	item := &AtomicPrimitivesItem{PK: atomicPartition("INCREMENT#CONCURRENT"), SK: "STATE"}

	values := make([]int64, workers)
	start := make(chan struct{})
	var wg sync.WaitGroup
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(index int) {
			defer wg.Done()
			<-start
			value, err := counter.Increment(ctx, item, "counter", 1)
			if err != nil {
				t.Errorf("increment %d: %v", index, err)
				return
			}
			values[index] = value
		}(i)
	}
	close(start)
	wg.Wait()
	require.NoError(t, ctx.Err())

	seen := make(map[int64]bool, workers)
	for _, value := range values {
		require.False(t, seen[value], "two concurrent increments returned the same value %d", value)
		seen[value] = true
	}
	for expected := int64(1); expected <= workers; expected++ {
		assert.True(t, seen[expected], "the concurrent increments must cover %d", expected)
	}

	// The stored counter must agree with the highest value any caller saw.
	var stored AtomicPrimitivesItem
	require.NoError(t, testCtx.DB.Model(&AtomicPrimitivesItem{PK: item.PK, SK: item.SK}).
		Where("PK", "=", item.PK).Where("SK", "=", item.SK).First(&stored))
	assert.Equal(t, int64(workers), stored.Counter)
}

// TestAtomicPrimitives_AdvanceNeverMovesBackwardsUnderConcurrency is the
// retention-floor claim: writers proposing values in arbitrary order converge on
// the highest proposal, and a losing proposal is a report rather than an error.
func TestAtomicPrimitives_AdvanceNeverMovesBackwardsUnderConcurrency(t *testing.T) {
	testCtx := InitTestDB(t)
	testCtx.CreateTableIfNotExists(t, &AtomicPrimitivesItem{})

	ctx := context.Background()
	counter := atomicCounter(t, testCtx)
	item := &AtomicPrimitivesItem{PK: atomicPartition("ADVANCE#CONCURRENT"), SK: "STATE"}

	// Deliberately unsorted, with duplicates, so the highest proposal is reached
	// from several directions.
	proposals := []int64{40, 10, 70, 70, 30, 100, 20, 100, 5, 60, 50, 90, 80, 65}

	results := make([]core.AdvanceResult, len(proposals))
	start := make(chan struct{})
	var wg sync.WaitGroup
	for i, proposal := range proposals {
		wg.Add(1)
		go func(index int, value int64) {
			defer wg.Done()
			<-start
			result, err := counter.Advance(ctx, item, "floor", value)
			if err != nil {
				t.Errorf("advance %d: %v", index, err)
				return
			}
			results[index] = result
		}(i, proposal)
	}
	close(start)
	wg.Wait()

	highest := int64(0)
	for _, proposal := range proposals {
		if proposal > highest {
			highest = proposal
		}
	}

	// Every reported value is a value that really was proposed or a value that
	// held: nothing regressed below the highest proposal, and nothing invented a
	// value outside the proposals.
	proposed := make(map[int64]bool, len(proposals))
	for _, proposal := range proposals {
		proposed[proposal] = true
	}
	for i, result := range results {
		assert.Truef(t, proposed[result.Value],
			"result %d reported %d, which no writer proposed", i, result.Value)
	}

	var stored AtomicPrimitivesItem
	require.NoError(t, testCtx.DB.Model(&AtomicPrimitivesItem{PK: item.PK, SK: item.SK}).
		Where("PK", "=", item.PK).Where("SK", "=", item.SK).First(&stored))
	assert.Equal(t, highest, stored.Floor,
		"the floor must converge on the highest proposal and never move backwards")

	// A later, smaller advance is a no-op that reports the held value.
	noOp, err := counter.Advance(ctx, item, "floor", highest-1)
	require.NoError(t, err, "advancing backwards must be a no-op, never an error")
	assert.False(t, noOp.Advanced)
	assert.Equal(t, highest, noOp.Value)

	// A later, larger advance still moves.
	advanced, err := counter.Advance(ctx, item, "floor", highest+1)
	require.NoError(t, err)
	assert.True(t, advanced.Advanced)
	assert.Equal(t, highest+1, advanced.Value)
}
