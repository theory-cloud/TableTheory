package main

import (
	"context"
	"fmt"
	"log"
	"os"
	"strings"
	"time"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

// State is the example model. It shows the three shapes this example is about in
// one item:
//
//   - CreatedAt/UpdatedAt carry the explicit opt-in tags, so the runtime manages
//     them: created_at is written once, updated_at advances on every write.
//   - OwnedAt is a *time-valued column the model owns*. It is deliberately not
//     tagged, so the runtime stores whatever the model holds instead of
//     inventing a value for it. Before the opt-in change a field named like this
//     was rewritten on every put, which is why every product renamed its column.
//   - Sequence and RetentionFloor are the two numeric attributes the atomic
//     primitives address.
//
//nolint:govet // Field order mirrors a real single-table item.
type State struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Note      string    `theorydb:"attr:note,omitempty" json:"note,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
	OwnedAt   time.Time `theorydb:"attr:ownedAt" json:"ownedAt"`

	Sequence       int64 `theorydb:"attr:sequence,omitempty" json:"sequence,omitempty"`
	RetentionFloor int64 `theorydb:"attr:retentionFloor,omitempty" json:"retentionFloor,omitempty"`
}

func (State) TableName() string { return "tabletheory_atomic_primitives" }

func envOr(key, fallback string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return fallback
}

func main() {
	ctx := context.Background()

	db, err := tabletheory.New(session.Config{
		Region:   envOr("AWS_REGION", "us-east-1"),
		Endpoint: envOr("DYNAMODB_ENDPOINT", "http://localhost:8000"),
	})
	if err != nil {
		log.Fatalf("connect to DynamoDB: %v", err)
	}

	if err := db.CreateTable(&State{}); err != nil && !strings.Contains(err.Error(), "ResourceInUseException") {
		log.Fatalf("create table: %v", err)
	}

	// The example is idempotent across runs: every run writes its own partition.
	pk := fmt.Sprintf("EXAMPLE#%d", time.Now().UnixNano())
	key := func() *State { return &State{PK: pk, SK: "STATE"} }

	// 1. Managed timestamps are opt-in, and created_at survives a later write.
	owned := time.Date(2020, time.May, 6, 7, 8, 9, 101112131, time.UTC)
	state := key()
	state.Note = "first"
	state.OwnedAt = owned
	if err := db.Model(state).Create(); err != nil {
		log.Fatalf("create: %v", err)
	}
	created := state.CreatedAt

	var loaded State
	if err := db.Model(key()).Where("PK", "=", pk).Where("SK", "=", "STATE").First(&loaded); err != nil {
		log.Fatalf("read: %v", err)
	}
	loaded.Note = "second"
	if err := db.Model(&loaded).CreateOrUpdate(); err != nil {
		log.Fatalf("second write: %v", err)
	}

	var afterWrite State
	if err := db.Model(key()).Where("PK", "=", pk).Where("SK", "=", "STATE").First(&afterWrite); err != nil {
		log.Fatalf("read after second write: %v", err)
	}

	createdKept := afterWrite.CreatedAt.Equal(created)
	updatedAdvanced := afterWrite.UpdatedAt.After(created)
	ownedKept := afterWrite.OwnedAt.Equal(owned)
	fmt.Printf(
		"timestamps: created_at_kept=%t updated_at_advanced=%t owned_at_kept=%t\n",
		createdKept, updatedAdvanced, ownedKept,
	)

	// 2. increment: one UpdateItem with ADD, reporting the value the write made.
	var sequence []int64
	for i := 0; i < 3; i++ {
		next, err := tabletheory.Increment(ctx, db, key(), "sequence", 1)
		if err != nil {
			log.Fatalf("increment: %v", err)
		}
		sequence = append(sequence, next)
	}
	fmt.Printf("increment: sequence=%v\n", sequence)

	// 3. advance: only forward, and a smaller proposal is a reported no-op.
	epoch := int64(1_767_225_600)
	firstFloor, err := tabletheory.Advance(ctx, db, key(), "retentionFloor", epoch)
	if err != nil {
		log.Fatalf("advance: %v", err)
	}
	backwards, err := tabletheory.Advance(ctx, db, key(), "retentionFloor", epoch-3600)
	if err != nil {
		log.Fatalf("advance backwards: %v", err)
	}
	fmt.Printf(
		"advance: first=%t backward_no_advance=%t held=%d\n",
		firstFloor.Advanced, !backwards.Advanced, backwards.Value,
	)

	// Every claim above is asserted, so the example cannot drift from the runtime.
	failures := make([]string, 0, 6)
	if !createdKept {
		failures = append(failures, "created_at moved on the second write")
	}
	if !updatedAdvanced {
		failures = append(failures, "updated_at did not advance")
	}
	if !ownedKept {
		failures = append(failures, "a column that was not opted in was rewritten")
	}
	if len(sequence) != 3 || sequence[0] != 1 || sequence[1] != 2 || sequence[2] != 3 {
		failures = append(failures, fmt.Sprintf("sequence was %v, want [1 2 3]", sequence))
	}
	if !firstFloor.Advanced || firstFloor.Value != epoch {
		failures = append(failures, "the first advance did not take")
	}
	if backwards.Advanced || backwards.Value != epoch {
		failures = append(failures, "advancing backwards was not a no-op")
	}
	if len(failures) > 0 {
		for _, failure := range failures {
			fmt.Printf("FAIL: %s\n", failure)
		}
		os.Exit(1)
	}

	fmt.Println("OK: TableTheory opt-in timestamps, atomic increment and monotonic advance against DynamoDB Local")
}
