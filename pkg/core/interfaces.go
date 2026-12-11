// Package core defines the core interfaces and types for TableTheory
package core

import (
	"context"
	"reflect"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/theory-cloud/tabletheory/v7/pkg/model"
	"github.com/theory-cloud/tabletheory/v7/pkg/schema"
	pkgTypes "github.com/theory-cloud/tabletheory/v7/pkg/types"
)

// DB represents the main database connection interface
type DB interface {
	// Model returns a new query builder for the given model
	Model(model any) Query

	// Migrate runs all pending migrations
	Migrate() error

	// AutoMigrate creates or updates tables based on the given models
	AutoMigrate(models ...any) error

	// Close closes the database connection
	Close() error

	// WithContext returns a new DB instance with the given context
	WithContext(ctx context.Context) DB
}

// ExtendedDB represents the full database interface with all available methods
// This interface includes schema management and Lambda-specific features
type ExtendedDB interface {
	DB

	// AutoMigrateWithOptions performs enhanced auto-migration with data copy support
	// using concrete schema.AutoMigrateOption values.
	AutoMigrateWithOptions(model any, opts ...schema.AutoMigrateOption) error

	// RegisterTypeConverter registers a custom converter for a specific Go type, allowing
	// callers to override how values are marshaled to and unmarshaled from DynamoDB.
	RegisterTypeConverter(typ reflect.Type, converter pkgTypes.CustomConverter) error

	// CreateTable creates a DynamoDB table for the given model using concrete
	// schema.TableOption values.
	CreateTable(model any, opts ...schema.TableOption) error

	// EnsureTable checks if a table exists for the model and creates it if not
	EnsureTable(model any) error

	// DeleteTable deletes the DynamoDB table for the given model
	DeleteTable(model any) error

	// DescribeTable returns the table description for the given model
	// Returns *types.TableDescription
	DescribeTable(model any) (any, error)

	// WithLambdaTimeout sets a deadline based on Lambda context
	WithLambdaTimeout(ctx context.Context) DB

	// WithLambdaTimeoutBuffer sets a custom timeout buffer for Lambda execution
	WithLambdaTimeoutBuffer(buffer time.Duration) DB

	// Transact returns a fluent transaction builder for composing TransactWriteItems
	Transact() TransactionBuilder

	// TransactWrite executes the provided function within a transaction builder context
	// and automatically commits the accumulated operations.
	TransactWrite(ctx context.Context, fn func(TransactionBuilder) error) error
}

// TypedExtendedDB is a compatibility extension interface for callers that adopted
// the v1.x typed option method names. ExtendedDB now also requires concrete
// option types directly.
type TypedExtendedDB interface {
	ExtendedDB

	// AutoMigrateWithTypedOptions performs enhanced auto-migration with
	// schema.AutoMigrateOption values.
	AutoMigrateWithTypedOptions(model any, opts ...schema.AutoMigrateOption) error

	// CreateTableWithOptions creates a DynamoDB table with schema.TableOption values.
	CreateTableWithOptions(model any, opts ...schema.TableOption) error
}

// TableOwnershipReporter is an additive extension interface for explicit
// created-versus-existing table identity. It is intentionally separate from
// DB/ExtendedDB so existing mocks and implementations of those exported
// interfaces remain source-compatible.
//
// CreateTable deliberately returns a nil error for a table that already exists,
// because a repeated create is a no-op rather than a failure. That makes the
// error useless as an ownership signal: a caller that reads ownership off it
// claims every table it touches, including one an earlier run, another lane, or
// a foreign holder created. A caller that deletes what it created asks this
// interface instead, and a value that does not implement it confers no
// ownership at all - the fail-closed answer, because the cost of being wrong is
// deleting somebody else's table.
type TableOwnershipReporter interface {
	// CreateTableWithOwnership creates the model's table and reports whether
	// this call created it or found it already there. schema.TableCreation's
	// Created field is true only for a create this call performed and
	// confirmed.
	CreateTableWithOwnership(model any, opts ...schema.TableOption) (schema.TableCreation, error)
}

// TransactGetter is an additive extension interface for DynamoDB TransactGetItems
// support. It is intentionally separate from DB/ExtendedDB so existing mocks and
// implementations of those exported interfaces remain source-compatible.
type TransactGetter interface {
	// TransactGet retrieves up to 100 items atomically using DynamoDB TransactGetItems.
	// Missing items are represented by a TransactGetResult with Found=false; they
	// are not collapsed into ErrItemNotFound because DynamoDB TransactGetItems
	// returns sparse responses for absent keys.
	TransactGet(ctx context.Context, requests []TransactGetRequest) ([]TransactGetResult, error)
}

// TransactGetRequest describes one item in a TransactGetItems request.
type TransactGetRequest struct {
	// Model identifies the TableTheory model shape used to derive the table and
	// primary-key schema. A zero value is invalid.
	Model any
	// Key is either a core.KeyPair, a model-shaped key struct, or a primitive
	// partition-key value for single-key models.
	Key any
	// Dest is an optional pointer populated when the item exists.
	Dest any
	// Projection limits the returned attributes for this item when non-empty.
	Projection []string
}

// TransactGetResult reports whether the item for a TransactGetRequest existed.
// When Found is true and the request supplied Dest, Dest has been populated.
type TransactGetResult struct {
	Found bool
}

// AdvanceResult reports the outcome of one Advance call.
type AdvanceResult struct {
	// Advanced reports whether this call moved the attribute forward. A
	// concurrent writer that already moved it further makes this false.
	Advanced bool
	// Value is the value the attribute holds after the call: the value this
	// call wrote when Advanced is true, and the value the attribute already
	// held when it is false.
	Value int64
}

// AtomicCounter is an additive extension interface for the two single-item,
// single-attribute atomic primitives: a per-partition sequence and a monotonic
// retention floor.
//
// It is intentionally separate from DB and ExtendedDB so existing mocks and
// implementations of those exported interfaces remain source-compatible, in the
// same way TransactGetter is. Both operations are one UpdateItem each and never
// read-modify-write, so they stay correct under concurrency.
type AtomicCounter interface {
	// Increment atomically adds by to attribute on the item identified by
	// model's primary key and returns the value the write produced. An absent
	// attribute is a counter that has not been incremented yet, so the first
	// increment of a fresh item yields by.
	Increment(ctx context.Context, model any, attribute string, by int64) (int64, error)

	// Advance moves attribute to value only when that moves it forward.
	// Advancing to a value that is not greater than the stored one is a no-op
	// that reports Advanced=false, never an error, so a retention floor can be
	// advanced from any number of writers and never moves backwards.
	Advance(ctx context.Context, model any, attribute string, value int64) (AdvanceResult, error)
}

// TransactionBuilder defines the fluent DSL for composing DynamoDB transactions
type TransactionBuilder interface {
	// Put adds a put (upsert) operation
	Put(model any, conditions ...TransactCondition) TransactionBuilder
	// Create adds a put operation guarded by attribute_not_exists on the primary key
	Create(model any, conditions ...TransactCondition) TransactionBuilder
	// Update updates selected fields on the provided model
	Update(model any, fields []string, conditions ...TransactCondition) TransactionBuilder
	// UpdateWithBuilder allows complex expression-based updates
	UpdateWithBuilder(model any, updateFn func(UpdateBuilder) error, conditions ...TransactCondition) TransactionBuilder
	// Delete removes the provided model by primary key
	Delete(model any, conditions ...TransactCondition) TransactionBuilder
	// ConditionCheck adds a pure condition check without mutating data
	ConditionCheck(model any, conditions ...TransactCondition) TransactionBuilder
	// WithContext sets the context used for DynamoDB calls
	WithContext(ctx context.Context) TransactionBuilder
	// Execute commits the transaction using the currently configured context
	Execute() error
	// ExecuteWithContext commits the transaction with an explicit context override
	ExecuteWithContext(ctx context.Context) error
}

// TransactConditionKind identifies the type of transactional condition
type TransactConditionKind string

const (
	// TransactConditionKindField represents a simple field comparison (Field Operator Value)
	TransactConditionKindField TransactConditionKind = "field"
	// TransactConditionKindExpression represents a raw condition expression supplied by the caller
	TransactConditionKindExpression TransactConditionKind = "expression"
	// TransactConditionKindPrimaryKeyExists enforces that the primary key exists (attribute_exists)
	TransactConditionKindPrimaryKeyExists TransactConditionKind = "pk_exists"
	// TransactConditionKindPrimaryKeyNotExists enforces that the primary key does not exist (attribute_not_exists)
	TransactConditionKindPrimaryKeyNotExists TransactConditionKind = "pk_not_exists"
	// TransactConditionKindVersionEquals enforces that the optimistic lock/version field matches Value
	TransactConditionKindVersionEquals TransactConditionKind = "version"
)

// TransactCondition represents a condition attached to a transactional operation
type TransactCondition struct {
	Value      any
	Values     map[string]any
	Kind       TransactConditionKind
	Field      string
	Operator   string
	Expression string
}

// Query represents a chainable query builder interface
type Query interface {
	// Query construction
	Where(field string, op string, value any) Query
	Index(indexName string) Query
	Filter(field string, op string, value any) Query
	OrFilter(field string, op string, value any) Query
	FilterGroup(func(Query)) Query
	OrFilterGroup(func(Query)) Query
	// IfNotExists ensures the target item does not already exist before a write
	IfNotExists() Query
	// IfExists ensures the target item exists before executing a write
	IfExists() Query
	// WithCondition appends a simple condition expression for write operations
	WithCondition(field, operator string, value any) Query
	// WithConditionExpression adds a raw condition expression with placeholder values
	WithConditionExpression(expr string, values map[string]any) Query
	OrderBy(field string, order string) Query
	Limit(limit int) Query

	// Offset sets the starting position for the query
	Offset(offset int) Query

	// Select specifies which fields to retrieve
	Select(fields ...string) Query

	// ConsistentRead enables strongly consistent reads for Query operations
	// Note: This only works on main table queries, not GSI queries
	ConsistentRead() Query

	// WithRetry configures retry behavior for eventually consistent reads
	// Useful for GSI queries where you need read-after-write consistency
	WithRetry(maxRetries int, initialDelay time.Duration) Query

	// First retrieves the first matching item
	First(dest any) error

	// All retrieves all matching items
	All(dest any) error

	// AllPaginated retrieves all matching items with pagination metadata
	AllPaginated(dest any) (*PaginatedResult, error)

	// Count returns the number of matching items
	Count() (int64, error)

	// Create creates a new item
	Create() error

	// CreateOrUpdate creates a new item or updates an existing one (upsert)
	CreateOrUpdate() error

	// Update updates the matching items
	Update(fields ...string) error

	// UpdateBuilder returns a builder for complex update operations
	UpdateBuilder() UpdateBuilder

	// Delete deletes the matching items
	Delete() error

	// Scan performs a table scan
	Scan(dest any) error

	// ParallelScan configures parallel scanning with segment and total segments
	ParallelScan(segment int32, totalSegments int32) Query

	// ScanAllSegments performs parallel scan across all segments automatically
	ScanAllSegments(dest any, totalSegments int32) error

	// BatchGet retrieves multiple items by their primary keys.
	// Keys may be primitives, structs matching the model schema, or core.KeyPair values.
	BatchGet(keys []any, dest any) error

	// BatchGetWithOptions retrieves items with fine-grained control over chunking, retries, and callbacks.
	BatchGetWithOptions(keys []any, dest any, opts *BatchGetOptions) error

	// BatchGetBuilder returns a fluent builder for complex batch get workflows.
	BatchGetBuilder() BatchGetBuilder

	// BatchCreate creates multiple items
	BatchCreate(items any) error

	// BatchDelete deletes multiple items by their primary keys
	BatchDelete(keys []any) error

	// BatchWrite performs mixed batch write operations (puts and deletes)
	BatchWrite(putItems []any, deleteKeys []any) error

	// BatchUpdateWithOptions performs batch update operations with custom options
	BatchUpdateWithOptions(items []any, fields []string, options ...any) error

	// Cursor sets the pagination cursor for the query
	Cursor(cursor string) Query

	// SetCursor sets the cursor from a string (alternative to Cursor)
	SetCursor(cursor string) error

	// WithContext sets the context for the query
	WithContext(ctx context.Context) Query
}

// UpdateBuilder represents a fluent interface for building update operations
type UpdateBuilder interface {
	// Set updates a field to a new value
	Set(field string, value any) UpdateBuilder

	// SetIfNotExists sets a field value only if it doesn't already exist
	SetIfNotExists(field string, value any, defaultValue any) UpdateBuilder

	// Add performs atomic addition (for numbers) or adds to a set
	Add(field string, value any) UpdateBuilder

	// Increment increments a numeric field by 1
	Increment(field string) UpdateBuilder

	// Decrement decrements a numeric field by 1
	Decrement(field string) UpdateBuilder

	// Remove removes an attribute from the item
	Remove(field string) UpdateBuilder

	// Delete removes values from a set
	Delete(field string, value any) UpdateBuilder

	// AppendToList appends values to the end of a list
	AppendToList(field string, values any) UpdateBuilder

	// PrependToList prepends values to the beginning of a list
	PrependToList(field string, values any) UpdateBuilder

	// RemoveFromListAt removes an element at a specific index from a list
	RemoveFromListAt(field string, index int) UpdateBuilder

	// SetListElement sets a specific element in a list
	SetListElement(field string, index int, value any) UpdateBuilder

	// Condition adds a condition that must be met for the update to succeed
	Condition(field string, operator string, value any) UpdateBuilder

	// OrCondition adds a condition with OR logic
	OrCondition(field string, operator string, value any) UpdateBuilder

	// ConditionExists adds a condition that the field must exist
	ConditionExists(field string) UpdateBuilder

	// ConditionNotExists adds a condition that the field must not exist
	ConditionNotExists(field string) UpdateBuilder

	// ConditionVersion adds optimistic locking based on version
	ConditionVersion(currentVersion int64) UpdateBuilder

	// ReturnValues specifies what values to return after the update
	ReturnValues(option string) UpdateBuilder

	// Execute performs the update operation
	Execute() error

	// ExecuteWithResult performs the update and returns the result
	ExecuteWithResult(result any) error
}

// PaginatedResult contains the results and pagination metadata
type PaginatedResult struct {
	Items            any
	LastEvaluatedKey map[string]types.AttributeValue
	NextCursor       string
	Count            int
	ScannedCount     int
	HasMore          bool
}

// Param represents a parameter for expressions
type Param struct {
	Value any
	Name  string
}

// CompiledQuery represents a compiled query ready for execution
type CompiledQuery struct {
	ScanIndexForward          *bool
	Limit                     *int32
	TotalSegments             *int32
	ExpressionAttributeValues map[string]types.AttributeValue
	Segment                   *int32
	ExpressionAttributeNames  map[string]string
	ConsistentRead            *bool
	Offset                    *int
	ExclusiveStartKey         map[string]types.AttributeValue
	ProjectionExpression      string
	KeyConditionExpression    string
	TableName                 string
	Operation                 string
	Select                    string
	ConditionExpression       string
	ReturnValues              string
	UpdateExpression          string
	FilterExpression          string
	IndexName                 string
}

// ModelMetadata provides metadata about a model
type ModelMetadata interface {
	TableName() string
	PrimaryKey() KeySchema
	Indexes() []IndexSchema
	AttributeMetadata(field string) *AttributeMetadata
	VersionFieldName() string
}

// WritePolicyProvider is an optional metadata extension for runtimes that
// expose model-level write policy guardrails. It is intentionally separate
// from ModelMetadata so existing custom ModelMetadata implementations remain
// source-compatible.
type WritePolicyProvider interface {
	WritePolicy() model.WritePolicy
}

// KeySchema represents a primary key or index key schema
type KeySchema struct {
	PartitionKey string
	SortKey      string // optional
}

// IndexSchema represents a GSI or LSI schema
type IndexSchema struct {
	Name            string
	Type            string // "GSI" or "LSI"
	PartitionKey    string
	SortKey         string
	ProjectionType  string
	ProjectedFields []string
}

// AttributeMetadata provides metadata about a model attribute
type AttributeMetadata struct {
	Tags         map[string]string
	Name         string
	Type         string
	DynamoDBName string
}
