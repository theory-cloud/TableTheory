package integration

import (
	"context"
	"errors"
	"fmt"
	"os"
	"reflect"
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	modelPkg "github.com/theory-cloud/tabletheory/v7/pkg/model"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

// TestContext holds test database and cleanup functions
type TestContext struct {
	DB             core.ExtendedDB
	DynamoDBClient *dynamodb.Client
	TablesCreated  []string
	// ownedTables records the tables this context created itself. Cleanup is
	// bounded to them: a table this context adopted from an earlier test is
	// cleared of data, never deleted, and a table it never touched is left
	// entirely alone.
	ownedTables map[string]bool
	cleanup     []func() error
}

// TestEndpoint resolves the DynamoDB endpoint for integration tests. It keeps
// the historical localhost default while letting a caller run the suite against
// DynamoDB Local on another port through DYNAMODB_ENDPOINT.
func TestEndpoint() string {
	endpoint := os.Getenv("DYNAMODB_ENDPOINT")
	if endpoint == "" {
		endpoint = "http://localhost:8000"
	}
	return endpoint
}

// InitTestDB creates a test database instance with proper cleanup setup
func InitTestDB(t *testing.T) *TestContext {
	t.Helper()

	if testing.Short() {
		t.Skip("Skipping integration test in -short mode")
	}

	// Always check for DynamoDB Local availability first
	// This will skip the test with a clear message if DynamoDB Local is not running
	endpoint := TestEndpoint()

	// Check if DynamoDB Local is running
	if !isDynamoDBLocalRunning(endpoint) {
		t.Skip(`DynamoDB Local is not running.

To run integration tests:
1. Install Docker: https://www.docker.com/
2. Start DynamoDB Local: ./tests/setup_test_env.sh
3. Run tests: go test ./tests/integration -v

Or skip integration tests: SKIP_INTEGRATION=true go test ./...`)
	}

	if os.Getenv("SKIP_INTEGRATION") == "true" {
		t.Skip("Integration tests disabled")
	}

	sessionConfig := session.Config{
		Region:   "us-east-1",
		Endpoint: endpoint,
		AWSConfigOptions: []func(*config.LoadOptions) error{
			config.WithCredentialsProvider(
				credentials.NewStaticCredentialsProvider("dummy", "dummy", ""),
			),
			config.WithRegion("us-east-1"),
		},
	}

	db, err := tabletheory.New(sessionConfig)
	require.NoError(t, err)
	require.NotNil(t, db)

	// Create DynamoDB client for direct operations
	cfg, err := config.LoadDefaultConfig(context.TODO(),
		config.WithRegion("us-east-1"),
		config.WithCredentialsProvider(
			credentials.NewStaticCredentialsProvider("dummy", "dummy", ""),
		),
	)
	require.NoError(t, err)

	client := dynamodb.NewFromConfig(cfg, func(o *dynamodb.Options) {
		o.BaseEndpoint = &endpoint
	})

	testCtx := &TestContext{
		DB:             db,
		DynamoDBClient: client,
		TablesCreated:  make([]string, 0),
		ownedTables:    make(map[string]bool),
		cleanup:        make([]func() error, 0),
	}

	// Register cleanup on test completion
	t.Cleanup(func() {
		if err := testCtx.Cleanup(); err != nil {
			t.Logf("Cleanup error: %v", err)
		}
	})

	return testCtx
}

// CreateTable creates a table and registers it for cleanup.
//
// Ownership comes from the framework's create identity, never from the absence
// of an error: CreateTable returns nil for a table that already existed, so a
// nil error says "the table is ready", not "this context made it". Only a
// create the framework reports as its own puts the table in the owned set, and
// only the owned set may be deleted.
func (tc *TestContext) CreateTable(t *testing.T, model any) {
	t.Helper()

	tableName := getTableName(model)
	owned := tc.createTableWithKnownOwnership(t, model, tableName)

	tc.TablesCreated = append(tc.TablesCreated, tableName)
	if owned {
		tc.ownedTables[tableName] = true
	}

	// Wait for table to be ready with timeout
	tc.WaitForTable(t, tableName)
}

// createTableWithKnownOwnership makes the model's table exist and reports
// whether this context created it.
//
// The identity is asked for explicitly. A handle that cannot answer - one that
// does not implement core.TableOwnershipReporter - still gets its table created,
// but claims nothing: ambiguous ownership fails closed, because the cost of
// guessing wrong is deleting a table another holder is using.
func (tc *TestContext) createTableWithKnownOwnership(t *testing.T, model any, tableName string) bool {
	t.Helper()

	reporter, ok := tc.DB.(core.TableOwnershipReporter)
	if !ok {
		t.Logf("Table %s: this handle reports no create ownership, so the table is used and never deleted", tableName)
		if err := tc.DB.CreateTable(model); err != nil && !isTableExistsError(err) {
			t.Fatalf("Failed to create table: %v", err)
		}
		return false
	}

	creation, err := reporter.CreateTableWithOwnership(model)
	if err != nil {
		t.Fatalf("Failed to create table: %v", err)
	}
	if creation.TableName != "" && creation.TableName != tableName {
		t.Fatalf("Create reported table %q, but model %T resolves to %q", creation.TableName, model, tableName)
	}
	if !creation.Created {
		t.Logf("Table %s already existed: adopting it for this test and never deleting it", tableName)
	}
	return creation.Created
}

// CreateTableIfNotExists makes the model's table ready for this test.
//
// A table this context has to create is created, waited for, and recorded as
// owned. An existing table whose live shape already matches the model is adopted
// and cleared of rows instead of being destroyed: deleting a live table to get a
// fresh one leaves a window in which another holder of the table sees it vanish
// or, worse, a create that silently loses the race leaves the old table - with
// the previous test's rows - in place, so the next test starts against stale
// state it did not produce.
//
// Only a shape that no longer matches the model is recreated, and that recreation
// verifies the deletion completed before creating: a table that is still
// describable when the wheel comes round again is a hard failure, not something to
// paper over with an ignored ResourceInUseException.
func (tc *TestContext) CreateTableIfNotExists(t *testing.T, model any) {
	t.Helper()

	tableName := getTableName(model)

	// Set timeout for the entire operation
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	// Check if table exists
	desc, err := tc.DynamoDBClient.DescribeTable(ctx, &dynamodb.DescribeTableInput{
		TableName: &tableName,
	})
	if err != nil {
		// Table doesn't exist, create it
		t.Logf("Creating table %s", tableName)
		tc.CreateTable(t, model)
		return
	}

	matches, matchErr := tableMatchesModel(t, model, desc.Table)
	if matchErr != nil {
		t.Fatalf("Failed to compare table %s with its model: %v", tableName, matchErr)
	}
	if matches {
		t.Logf("Table %s already matches its model, adopting and clearing it", tableName)
		tc.TablesCreated = append(tc.TablesCreated, tableName)
		tc.ClearTableData(t, tableName)
		return
	}

	// The live table has an older shape: recreate it, and prove the recreated
	// table is the one this context created.
	t.Logf("Table %s does not match its model, recreating it", tableName)
	require.NoError(t, tc.deleteTableAndWait(ctx, tableName),
		"the table must be gone before it is recreated")
	tc.CreateTable(t, model)
}

// tableMatchesModel reports whether the live table's key schema, attribute
// definitions and indexes are the ones the model declares. It reads the model's
// metadata through the framework's own registry rather than re-deriving tags, so
// the comparison cannot drift from what CreateTable would build.
func tableMatchesModel(t *testing.T, model any, live *types.TableDescription) (bool, error) {
	t.Helper()
	if live == nil {
		return false, nil
	}

	registry := modelPkg.NewRegistry()
	if err := registry.Register(model); err != nil {
		return false, err
	}
	metadata, err := registry.GetMetadata(model)
	if err != nil {
		return false, err
	}

	if metadata.PrimaryKey == nil || metadata.PrimaryKey.PartitionKey == nil {
		return false, nil
	}
	expectedPartition := metadata.PrimaryKey.PartitionKey.DBName
	expectedSort := ""
	if metadata.PrimaryKey.SortKey != nil {
		expectedSort = metadata.PrimaryKey.SortKey.DBName
	}

	if !keySchemaMatches(live.KeySchema, expectedPartition, expectedSort) {
		return false, nil
	}

	return indexesMatch(metadata.Indexes, live.GlobalSecondaryIndexes), nil
}

// indexesMatch compares the model's global secondary indexes with the live ones,
// by name and by key attribute names.
func indexesMatch(expected []modelPkg.IndexSchema, live []types.GlobalSecondaryIndexDescription) bool {
	expectedIndexes := make(map[string][2]string, len(expected))
	for _, index := range expected {
		if index.Type != modelPkg.GlobalSecondaryIndex || index.PartitionKey == nil {
			continue
		}
		sortName := ""
		if index.SortKey != nil {
			sortName = index.SortKey.DBName
		}
		expectedIndexes[index.Name] = [2]string{index.PartitionKey.DBName, sortName}
	}

	if len(expectedIndexes) != len(live) {
		return false
	}
	for _, index := range live {
		name := aws.ToString(index.IndexName)
		keys, ok := keyNames(index.KeySchema)
		if !ok {
			return false
		}
		expectedKeys, ok := expectedIndexes[name]
		if !ok || expectedKeys != keys {
			return false
		}
	}
	return true
}

// keySchemaMatches compares a live key schema with the model's expected key
// attribute names.
func keySchemaMatches(schema []types.KeySchemaElement, partition, sort string) bool {
	keys, ok := keyNames(schema)
	if !ok {
		return false
	}
	return keys[0] == partition && keys[1] == sort
}

// keyNames returns the (partition, sort) attribute names of one key schema.
func keyNames(schema []types.KeySchemaElement) ([2]string, bool) {
	keys := [2]string{}
	for _, element := range schema {
		switch element.KeyType {
		case types.KeyTypeHash:
			keys[0] = aws.ToString(element.AttributeName)
		case types.KeyTypeRange:
			keys[1] = aws.ToString(element.AttributeName)
		}
	}
	return keys, keys[0] != ""
}

// deleteTableAndWait deletes one table and returns an error unless deletion
// completed inside the bound. A delete that never completes must fail here rather
// than let the caller recreate a table over live state.
//
// Absence is classification, not a message: a delete of an absent table is the
// state the caller asked for, but only the service's typed ResourceNotFoundException
// says so. A string match on the error text would also treat a transport failure
// whose text mentions the code as proof of deletion, and the caller would then
// create a table it believes is gone.
func (tc *TestContext) deleteTableAndWait(ctx context.Context, tableName string) error {
	_, err := tc.DynamoDBClient.DeleteTable(ctx, &dynamodb.DeleteTableInput{
		TableName: &tableName,
	})
	if err != nil && !isTableNotFoundError(err) {
		return fmt.Errorf("failed to delete table %s: %w", tableName, err)
	}

	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		_, describeErr := tc.DynamoDBClient.DescribeTable(ctx, &dynamodb.DescribeTableInput{
			TableName: &tableName,
		})
		if isTableNotFoundError(describeErr) {
			return nil
		}
		time.Sleep(100 * time.Millisecond)
	}
	return fmt.Errorf("table %s was still present 30s after it was deleted", tableName)
}

// ClearTableData removes all items from a table
func (tc *TestContext) ClearTableData(t *testing.T, tableName string) {
	t.Helper()

	ctx := context.TODO()

	// Get table description to understand key schema
	descResp, err := tc.DynamoDBClient.DescribeTable(ctx, &dynamodb.DescribeTableInput{
		TableName: &tableName,
	})
	if err != nil {
		t.Logf("Failed to describe table %s for cleanup: %v", tableName, err)
		return
	}

	table := descResp.Table
	if table == nil {
		return
	}

	// Extract key attributes
	var partitionKey, sortKey string
	for _, keyElement := range table.KeySchema {
		switch keyElement.KeyType {
		case types.KeyTypeHash:
			partitionKey = *keyElement.AttributeName
		case types.KeyTypeRange:
			sortKey = *keyElement.AttributeName
		}
	}

	// Scan and delete all items
	scanInput := &dynamodb.ScanInput{
		TableName: &tableName,
	}

	for {
		scanResp, err := tc.DynamoDBClient.Scan(ctx, scanInput)
		if err != nil {
			t.Logf("Failed to scan table %s for cleanup: %v", tableName, err)
			break
		}

		// Delete items in batches
		if len(scanResp.Items) > 0 {
			tc.batchDeleteItems(t, tableName, scanResp.Items, partitionKey, sortKey)
		}

		// Check for more items
		if scanResp.LastEvaluatedKey == nil {
			break
		}
		scanInput.ExclusiveStartKey = scanResp.LastEvaluatedKey
	}
}

// batchDeleteItems deletes items in batches
func (tc *TestContext) batchDeleteItems(t *testing.T, tableName string, items []map[string]types.AttributeValue, partitionKey, sortKey string) {
	t.Helper()

	const batchSize = 25 // DynamoDB limit
	ctx := context.TODO()

	for i := 0; i < len(items); i += batchSize {
		end := i + batchSize
		if end > len(items) {
			end = len(items)
		}

		writeRequests := make([]types.WriteRequest, 0, end-i)

		for j := i; j < end; j++ {
			item := items[j]
			key := make(map[string]types.AttributeValue)

			// Add partition key
			if pk, exists := item[partitionKey]; exists {
				key[partitionKey] = pk
			}

			// Add sort key if it exists
			if sortKey != "" {
				if sk, exists := item[sortKey]; exists {
					key[sortKey] = sk
				}
			}

			writeRequests = append(writeRequests, types.WriteRequest{
				DeleteRequest: &types.DeleteRequest{
					Key: key,
				},
			})
		}

		if len(writeRequests) > 0 {
			input := &dynamodb.BatchWriteItemInput{
				RequestItems: map[string][]types.WriteRequest{
					tableName: writeRequests,
				},
			}

			_, err := tc.DynamoDBClient.BatchWriteItem(ctx, input)
			if err != nil {
				t.Logf("Failed to batch delete items from %s: %v", tableName, err)
			}
		}
	}
}

// WaitForTable waits for a table to become active
func (tc *TestContext) WaitForTable(t *testing.T, tableName string) {
	t.Helper()

	ctx, cancel := context.WithTimeout(context.TODO(), 30*time.Second)
	defer cancel()

	// Reduce attempts for faster feedback
	maxAttempts := 30 // 30 seconds

	for i := 0; i < maxAttempts; i++ {
		select {
		case <-ctx.Done():
			t.Fatalf("Table %s creation timed out after 30 seconds", tableName)
			return
		default:
		}

		resp, err := tc.DynamoDBClient.DescribeTable(ctx, &dynamodb.DescribeTableInput{
			TableName: &tableName,
		})

		if err == nil && resp.Table != nil && resp.Table.TableStatus == types.TableStatusActive {
			t.Logf("Table %s is now active", tableName)
			return
		}

		// Log status every 5 seconds for debugging
		if i > 0 && i%5 == 0 {
			if resp != nil && resp.Table != nil {
				t.Logf("Table %s status: %s (attempt %d/%d)", tableName, resp.Table.TableStatus, i+1, maxAttempts)
			} else if err != nil {
				t.Logf("Table %s describe error: %v (attempt %d/%d)", tableName, err, i+1, maxAttempts)
			}
		}

		time.Sleep(1 * time.Second)
	}

	t.Fatalf("Table %s did not become active after %d seconds", tableName, maxAttempts)
}

// DeleteTable deletes a table (alternative cleanup strategy)
func (tc *TestContext) DeleteTable(t *testing.T, tableName string) {
	t.Helper()

	ctx := context.TODO()
	_, err := tc.DynamoDBClient.DeleteTable(ctx, &dynamodb.DeleteTableInput{
		TableName: &tableName,
	})

	if err != nil {
		// An absent table is the requested end state; anything else is worth a line.
		if !isTableNotFoundError(err) {
			t.Logf("Failed to delete table %s: %v", tableName, err)
		}
	}

	// Wait for table to be deleted
	for i := 0; i < 30; i++ {
		_, err := tc.DynamoDBClient.DescribeTable(ctx, &dynamodb.DescribeTableInput{
			TableName: &tableName,
		})

		if isTableNotFoundError(err) {
			return // Table successfully deleted
		}

		time.Sleep(1 * time.Second)
	}
}

// DropOwnedTable deletes a table this context created and stops tracking it, so
// the bounded cleanup that follows never touches a table that is already gone. It
// refuses to delete a table this context does not own: a foreign table is not
// this context's to drop, however convenient it would be for the next test.
//
// Ownership is the framework's create identity as recorded by CreateTable, so a
// table this context merely found already there - a leftover from an interrupted
// run, a table another package holds, or one a concurrent creator won - never
// reaches this call as owned. That is the whole guard: the refusal is a fact
// about the create, not a policy this function applies after the fact.
func (tc *TestContext) DropOwnedTable(t *testing.T, model any) {
	t.Helper()

	if err := tc.TryDropOwnedTable(model); err != nil {
		t.Fatalf("%v", err)
	}
}

// TryDropOwnedTable is the assertable form of DropOwnedTable: it deletes a table
// this context created and returns nil, or returns the refusal as an error when
// the table is not owned. Controls assert the refusal on the error; test bodies
// use DropOwnedTable, which turns the same refusal into a failure.
func (tc *TestContext) TryDropOwnedTable(model any) error {
	tableName := getTableName(model)
	if !tc.ownedTables[tableName] {
		return fmt.Errorf("refusing to drop table %s: this context does not own it", tableName)
	}

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	if err := tc.deleteTableAndWait(ctx, tableName); err != nil {
		return err
	}

	tracked := make([]string, 0, len(tc.TablesCreated))
	for _, name := range tc.TablesCreated {
		if name != tableName {
			tracked = append(tracked, name)
		}
	}
	tc.TablesCreated = tracked
	delete(tc.ownedTables, tableName)
	return nil
}

// OwnedTables reports the tables this context created itself, in creation order.
func (tc *TestContext) OwnedTables() []string {
	names := make([]string, 0, len(tc.ownedTables))
	for _, name := range tc.TablesCreated {
		if tc.ownedTables[name] {
			names = append(names, name)
		}
	}
	return names
}

// AddCleanupFunc adds a custom cleanup function
func (tc *TestContext) AddCleanupFunc(cleanup func() error) {
	tc.cleanup = append(tc.cleanup, cleanup)
}

// Cleanup performs all registered cleanup operations
func (tc *TestContext) Cleanup() error {
	var errors []string

	// Run custom cleanup functions first
	for _, cleanup := range tc.cleanup {
		if err := cleanup(); err != nil {
			errors = append(errors, err.Error())
		}
	}

	// Cleanup strategy: clear the data of the tables this context recorded instead
	// of deleting them. The bound is the recorded list, so a table this context
	// never touched - a foreign table, or one another package owns - is never
	// cleared or deleted.
	seen := make(map[string]bool, len(tc.TablesCreated))
	for _, tableName := range tc.TablesCreated {
		if seen[tableName] {
			continue
		}
		seen[tableName] = true
		tc.ClearTableData(&testing.T{}, tableName)
	}

	// Close database connection
	if err := tc.DB.Close(); err != nil {
		errors = append(errors, fmt.Sprintf("failed to close DB: %v", err))
	}

	if len(errors) > 0 {
		return fmt.Errorf("cleanup errors: %s", strings.Join(errors, "; "))
	}

	return nil
}

// Test utility functions

// isTableExistsError reports whether a create lost the race to another creator.
//
// The classification is the typed service error the API models, never a substring
// of the message. A message is not a contract: "ResourceInUseException" in the
// text of an unrelated failure - a transport reset, a throttled call, a local
// proxy rejection - must not turn a failed create into an adopted table, because
// the tests that follow would then read state this context never produced.
func isTableExistsError(err error) bool {
	var inUse *types.ResourceInUseException
	return errors.As(err, &inUse)
}

// isTableNotFoundError reports whether the service said the table is absent.
// Like isTableExistsError it asks the typed error, and it unwraps: the call sites
// compare errors the SDK and the framework have wrapped.
func isTableNotFoundError(err error) bool {
	var notFound *types.ResourceNotFoundException
	return errors.As(err, &notFound)
}

var testModelTableNames = map[string]string{
	"TestUser":     "TestUsers",
	"TestOrder":    "TestOrders",
	"TestProduct":  "TestProducts",
	"TestAccount":  "TestAccounts",
	"TestBlogPost": "TestBlogPosts",
	"TestComment":  "TestComments",
	"TestNote":     "TestNotes",
	"TestContact":  "TestContacts",
}

func getTableName(model any) string {
	// First try to call TableName() method if it exists
	if tableNamer, ok := model.(interface{ TableName() string }); ok {
		return tableNamer.TableName()
	}

	baseName := extractBaseTypeName(model)
	if baseName == "" {
		return ""
	}

	if tableName, ok := testModelTableNames[baseName]; ok {
		return tableName
	}

	return pluralizeTableName(sanitizeTableName(baseName))
}

func extractBaseTypeName(model any) string {
	typ := reflect.TypeOf(model)
	if typ == nil {
		return ""
	}
	if typ.Kind() == reflect.Pointer {
		typ = typ.Elem()
	}

	baseName := typ.Name()
	if baseName != "" {
		return baseName
	}

	// Last resort: use full type name and clean it up
	fullName := typ.String()
	if lastDot := strings.LastIndex(fullName, "."); lastDot != -1 {
		return fullName[lastDot+1:]
	}
	return fullName
}

func sanitizeTableName(name string) string {
	name = strings.ReplaceAll(name, "*", "")
	name = strings.ReplaceAll(name, ".", "_")
	name = strings.ReplaceAll(name, "/", "_")
	return name
}

func pluralizeTableName(name string) string {
	if strings.HasSuffix(name, "s") {
		return name
	}
	return name + "s"
}

// Common test model definitions for reuse across tests

type TestUser struct {
	CreatedAt time.Time `theorydb:"created_at"`
	UpdatedAt time.Time `theorydb:"updated_at"`
	ID        string    `theorydb:"pk"`
	Email     string    `theorydb:"index:gsi-email"`
	Name      string
	Active    bool
}

type TestOrder struct {
	CreatedAt  time.Time `theorydb:"created_at"`
	OrderID    string    `theorydb:"pk"`
	CustomerID string    `theorydb:"sk"`
	Status     string
	Amount     float64
}

type TestProduct struct {
	UpdatedAt time.Time `theorydb:"updated_at"`
	ProductID string    `theorydb:"pk"`
	Name      string
	Category  string `theorydb:"index:gsi-category"`
	Price     float64
	InStock   bool
}

type TestAccount struct {
	AccountID string `theorydb:"pk"`
	UserID    string `theorydb:"sk"`
	Type      string
	Balance   float64
	Version   int64 `theorydb:"version"`
}

type TestBlogPost struct {
	PublishedAt time.Time
	CreatedAt   time.Time `theorydb:"created_at"`
	UpdatedAt   time.Time `theorydb:"updated_at"`
	PostID      string    `theorydb:"pk"`
	Title       string
	Content     string
	AuthorID    string   `theorydb:"index:gsi-author"`
	Tags        []string `theorydb:"set"`
}

type TestComment struct {
	CreatedAt time.Time `theorydb:"created_at"`
	CommentID string    `theorydb:"pk"`
	PostID    string    `theorydb:"sk"`
	AuthorID  string
	Content   string
}

type TestNote struct {
	CreatedAt time.Time `theorydb:"created_at"`
	UpdatedAt time.Time `theorydb:"updated_at"`
	ID        string    `theorydb:"pk"`
	Title     string
	Content   string
	Tags      []string
	Priority  int
	Archived  bool
}

type TestContact struct {
	ID      string `theorydb:"pk"`
	Name    string
	Email   string
	Phone   string
	Company string
	Active  bool
}

// isDynamoDBLocalRunning checks if DynamoDB Local is accessible
func isDynamoDBLocalRunning(endpoint string) bool {
	cfg, err := config.LoadDefaultConfig(context.TODO(),
		config.WithRegion("us-east-1"),
		config.WithCredentialsProvider(aws.CredentialsProviderFunc(
			func(_ context.Context) (aws.Credentials, error) {
				return aws.Credentials{
					AccessKeyID:     "dummy",
					SecretAccessKey: "dummy",
				}, nil
			})),
	)
	if err != nil {
		return false
	}

	client := dynamodb.NewFromConfig(cfg, func(o *dynamodb.Options) {
		o.BaseEndpoint = aws.String(endpoint)
	})

	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	_, err = client.ListTables(ctx, &dynamodb.ListTablesInput{
		Limit: aws.Int32(1),
	})

	return err == nil
}
