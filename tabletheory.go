// Package tabletheory provides a type-safe ORM for Amazon DynamoDB in Go.
//
// Import path:
//
//	import "github.com/theory-cloud/tabletheory/v7"
//
// Implementation lives in `internal/theorydb` so the repo root stays minimal.
package tabletheory

import (
	"context"
	"fmt"

	"github.com/aws/aws-lambda-go/events"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	internaltheorydb "github.com/theory-cloud/tabletheory/v7/internal/theorydb"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/schema"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/typed"
)

type (
	DB                  = internaltheorydb.DB
	LambdaDB            = internaltheorydb.LambdaDB
	LambdaTimeoutConfig = internaltheorydb.LambdaTimeoutConfig
	LambdaMemoryStats   = internaltheorydb.LambdaMemoryStats
	ColdStartMetrics    = internaltheorydb.ColdStartMetrics

	MultiAccountDB = internaltheorydb.MultiAccountDB
	AccountConfig  = internaltheorydb.AccountConfig

	// Re-export types for convenience.
	Config            = session.Config
	DynamoDBAPI       = session.DynamoDBAPI
	AutoMigrateOption = schema.AutoMigrateOption
	BatchGetOptions   = core.BatchGetOptions
	KeyPair           = core.KeyPair
	TypedExtendedDB   = core.TypedExtendedDB
	AtomicCounter     = core.AtomicCounter
	AdvanceResult     = core.AdvanceResult
)

// Re-export AutoMigrate options for convenience.
var (
	WithBackupTable = schema.WithBackupTable
	WithDataCopy    = schema.WithDataCopy
	WithTargetModel = schema.WithTargetModel
	WithTransform   = schema.WithTransform
	WithBatchSize   = schema.WithBatchSize
)

func UnmarshalItem(item map[string]types.AttributeValue, dest interface{}) error {
	return internaltheorydb.UnmarshalItem(item, dest)
}

func UnmarshalItems(items []map[string]types.AttributeValue, dest interface{}) error {
	return internaltheorydb.UnmarshalItems(items, dest)
}

func UnmarshalStreamImage(streamImage map[string]events.DynamoDBAttributeValue, dest interface{}) error {
	return internaltheorydb.UnmarshalStreamImage(streamImage, dest)
}

func New(config session.Config) (core.ExtendedDB, error) {
	return internaltheorydb.New(config)
}

// NewWithClient creates a TableTheory instance backed by an injected DynamoDBAPI.
// It is intended for deterministic consumer tests and local fakes.
func NewWithClient(config session.Config, client session.DynamoDBAPI) (core.ExtendedDB, error) {
	return internaltheorydb.NewWithClient(config, client)
}

func NewBasic(config session.Config) (core.DB, error) {
	return internaltheorydb.NewBasic(config)
}

func NewKeyPair(partitionKey any, sortKey ...any) core.KeyPair {
	return internaltheorydb.NewKeyPair(partitionKey, sortKey...)
}

func ModelOf[T any](db core.DB) typed.Model[T] {
	return typed.ModelOf[T](db)
}

func NewTypedKey[T any](partitionKey any, sortKey ...any) typed.Key[T] {
	return typed.NewKey[T](partitionKey, sortKey...)
}

func DefaultBatchGetOptions() *core.BatchGetOptions {
	return internaltheorydb.DefaultBatchGetOptions()
}

// Increment atomically adds by to attribute on the item identified by model's
// primary key and returns the value the write produced.
//
// This is the ergonomic entry point for core.AtomicCounter, which is a separate
// interface so adding it never widened core.DB. An absent attribute is a
// counter that has not been incremented yet, so the first increment of a fresh
// item yields by. DynamoDB performs the addition in one UpdateItem, so
// concurrent increments cannot lose each other.
//
//	next, err := tabletheory.Increment(ctx, db, &session{PK: "T1", SK: "seq"}, "counter", 1)
func Increment(ctx context.Context, db core.DB, model any, attribute string, by int64) (int64, error) {
	counter, ok := db.(core.AtomicCounter)
	if !ok || counter == nil {
		return 0, fmt.Errorf("increment: database of type %T does not implement core.AtomicCounter", db)
	}
	return counter.Increment(ctx, model, attribute, by)
}

// Advance moves attribute to value only when that moves it forward, and reports
// whether this call moved it.
//
// It is the ergonomic entry point for core.AtomicCounter. A retention floor
// advanced from several writers converges on the highest value any of them
// proposed and never moves backwards: a call that would not move the attribute
// reports Advanced=false instead of failing.
//
//	floor, err := tabletheory.Advance(ctx, db, &tenant{PK: "T1", SK: "retention"}, "floor", 100)
//	if floor.Advanced { /* this call moved the floor to floor.Value */ }
func Advance(ctx context.Context, db core.DB, model any, attribute string, value int64) (core.AdvanceResult, error) {
	counter, ok := db.(core.AtomicCounter)
	if !ok || counter == nil {
		return core.AdvanceResult{}, fmt.Errorf("advance: database of type %T does not implement core.AtomicCounter", db)
	}
	return counter.Advance(ctx, model, attribute, value)
}

func Condition(field, operator string, value any) core.TransactCondition {
	return internaltheorydb.Condition(field, operator, value)
}

func ConditionExpression(expression string, values map[string]any) core.TransactCondition {
	return internaltheorydb.ConditionExpression(expression, values)
}

func IfNotExists() core.TransactCondition {
	return internaltheorydb.IfNotExists()
}

func IfExists() core.TransactCondition {
	return internaltheorydb.IfExists()
}

func AtVersion(version int64) core.TransactCondition {
	return internaltheorydb.AtVersion(version)
}

func ConditionVersion(version int64) core.TransactCondition {
	return internaltheorydb.ConditionVersion(version)
}

// Compile-time assertion: the public LambdaDB handle satisfies core.ExtendedDB.
// LambdaInit and NewLambdaOptimized return *LambdaDB, and consumers may hold
// that handle as core.DB or core.ExtendedDB, including a
// `handle.(core.ExtendedDB)` assertion at Lambda cold start.
var _ core.ExtendedDB = (*LambdaDB)(nil)

func NewLambdaOptimized() (*LambdaDB, error) {
	return internaltheorydb.NewLambdaOptimized()
}

func IsLambdaEnvironment() bool {
	return internaltheorydb.IsLambdaEnvironment()
}

func GetLambdaMemoryMB() int {
	return internaltheorydb.GetLambdaMemoryMB()
}

func EnableXRayTracing() bool {
	return internaltheorydb.EnableXRayTracing()
}

func GetRemainingTimeMillis(ctx context.Context) int64 {
	return internaltheorydb.GetRemainingTimeMillis(ctx)
}

func LambdaInit(models ...any) (*LambdaDB, error) {
	return internaltheorydb.LambdaInit(models...)
}

func BenchmarkColdStart(models ...any) ColdStartMetrics {
	return internaltheorydb.BenchmarkColdStart(models...)
}

func NewMultiAccount(accounts map[string]AccountConfig) (*MultiAccountDB, error) {
	return internaltheorydb.NewMultiAccount(accounts)
}

func PartnerContext(ctx context.Context, partnerID string) context.Context {
	return internaltheorydb.PartnerContext(ctx, partnerID)
}

func GetPartnerFromContext(ctx context.Context) string {
	return internaltheorydb.GetPartnerFromContext(ctx)
}
