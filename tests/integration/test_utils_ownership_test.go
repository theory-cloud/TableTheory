package integration

import (
	"context"
	"errors"
	"sync"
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
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

// The models below are probe tables for the ownership controls. Each one has its
// own table so a control never depends on, and never touches, a table another
// suite is using.

type harnessOwnershipFreshProbe struct {
	PK   string `theorydb:"pk" json:"pk"`
	SK   string `theorydb:"sk" json:"sk"`
	Note string `theorydb:"attr:note" json:"note"`
}

func (harnessOwnershipFreshProbe) TableName() string { return "TestHarnessOwnershipFresh" }

type harnessOwnershipForeignProbe struct {
	PK   string `theorydb:"pk" json:"pk"`
	SK   string `theorydb:"sk" json:"sk"`
	Note string `theorydb:"attr:note" json:"note"`
}

func (harnessOwnershipForeignProbe) TableName() string { return "TestHarnessOwnershipForeign" }

type harnessOwnershipConcurrentProbe struct {
	PK   string `theorydb:"pk" json:"pk"`
	SK   string `theorydb:"sk" json:"sk"`
	Note string `theorydb:"attr:note" json:"note"`
}

func (harnessOwnershipConcurrentProbe) TableName() string { return "TestHarnessOwnershipConcurrent" }

type harnessOwnershipInterruptedProbe struct {
	PK   string `theorydb:"pk" json:"pk"`
	SK   string `theorydb:"sk" json:"sk"`
	Note string `theorydb:"attr:note" json:"note"`
}

func (harnessOwnershipInterruptedProbe) TableName() string { return "TestHarnessOwnershipInterrupted" }

type harnessOwnershipAdoptionProbe struct {
	PK   string `theorydb:"pk" json:"pk"`
	SK   string `theorydb:"sk" json:"sk"`
	Note string `theorydb:"attr:note" json:"note"`
}

func (harnessOwnershipAdoptionProbe) TableName() string { return "TestHarnessOwnershipAdoption" }

type harnessOwnershipUnknownProbe struct {
	PK   string `theorydb:"pk" json:"pk"`
	SK   string `theorydb:"sk" json:"sk"`
	Note string `theorydb:"attr:note" json:"note"`
}

func (harnessOwnershipUnknownProbe) TableName() string { return "TestHarnessOwnershipUnknown" }

// newSiblingContext builds a second TestContext on the same DynamoDB Local
// endpoint. It is the "another lane" in every control below: a context with its
// own handle, its own owned set and its own cleanup, sharing only the service.
func newSiblingContext(t *testing.T) *TestContext {
	t.Helper()

	endpoint := TestEndpoint()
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
	t.Cleanup(func() {
		require.NoError(t, db.Close())
	})

	cfg, err := config.LoadDefaultConfig(context.Background(),
		config.WithRegion("us-east-1"),
		config.WithCredentialsProvider(
			credentials.NewStaticCredentialsProvider("dummy", "dummy", ""),
		),
	)
	require.NoError(t, err)
	client := dynamodb.NewFromConfig(cfg, func(o *dynamodb.Options) {
		o.BaseEndpoint = &endpoint
	})

	return &TestContext{
		DB:             db,
		DynamoDBClient: client,
		TablesCreated:  make([]string, 0),
		ownedTables:    make(map[string]bool),
		cleanup:        make([]func() error, 0),
	}
}

// dropTableForControl deletes a control's table through the raw client and waits
// for the deletion to land, so a rerun starts from a known-absent table.
func dropTableForControl(t *testing.T, tc *TestContext, tableName string) {
	t.Helper()

	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()

	_, err := tc.DynamoDBClient.DeleteTable(ctx, &dynamodb.DeleteTableInput{
		TableName: aws.String(tableName),
	})
	if err != nil && !isTableNotFoundError(err) {
		t.Fatalf("failed to delete control table %s: %v", tableName, err)
	}
	for i := 0; i < 300; i++ {
		_, describeErr := tc.DynamoDBClient.DescribeTable(ctx, &dynamodb.DescribeTableInput{
			TableName: aws.String(tableName),
		})
		if isTableNotFoundError(describeErr) {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	t.Fatalf("control table %s was still present after it was deleted", tableName)
}

// tableExists reports whether the service still has the table.
func tableExists(t *testing.T, tc *TestContext, tableName string) bool {
	t.Helper()

	_, err := tc.DynamoDBClient.DescribeTable(context.Background(), &dynamodb.DescribeTableInput{
		TableName: aws.String(tableName),
	})
	if err == nil {
		return true
	}
	if isTableNotFoundError(err) {
		return false
	}
	t.Fatalf("failed to describe table %s: %v", tableName, err)
	return false
}

// probeItem builds one row from the live key schema, so a control never hard-codes
// attribute names the model could legitimately change.
func probeItem(t *testing.T, tc *TestContext, tableName, note string) map[string]types.AttributeValue {
	t.Helper()

	out, err := tc.DynamoDBClient.DescribeTable(context.Background(), &dynamodb.DescribeTableInput{
		TableName: aws.String(tableName),
	})
	require.NoError(t, err)

	item := make(map[string]types.AttributeValue, len(out.Table.KeySchema)+1)
	for _, element := range out.Table.KeySchema {
		item[aws.ToString(element.AttributeName)] = &types.AttributeValueMemberS{Value: "probe"}
	}
	item["note"] = &types.AttributeValueMemberS{Value: note}
	return item
}

// putProbeItem writes one row so a control can tell "cleared by adoption" from
// "untouched".
func putProbeItem(t *testing.T, tc *TestContext, tableName, note string) {
	t.Helper()

	_, err := tc.DynamoDBClient.PutItem(context.Background(), &dynamodb.PutItemInput{
		TableName: aws.String(tableName),
		Item:      probeItem(t, tc, tableName, note),
	})
	require.NoError(t, err)
}

// countProbeItems counts the control's rows.
func countProbeItems(t *testing.T, tc *TestContext, tableName string) int {
	t.Helper()

	out, err := tc.DynamoDBClient.Scan(context.Background(), &dynamodb.ScanInput{
		TableName: aws.String(tableName),
	})
	require.NoError(t, err)
	return int(out.Count)
}

// The ordinary case has to keep working: a table this context created is owned,
// its rows are its own, and it may be dropped.
func TestHarnessOwnership_FreshCreateIsOwned(t *testing.T) {
	tc := InitTestDB(t)
	tableName := harnessOwnershipFreshProbe{}.TableName()
	dropTableForControl(t, tc, tableName)

	tc.CreateTable(t, &harnessOwnershipFreshProbe{})

	require.Equal(t, []string{tableName}, tc.OwnedTables(),
		"a table this context created must be owned")
	require.True(t, tableExists(t, tc, tableName))

	tc.DropOwnedTable(t, &harnessOwnershipFreshProbe{})

	require.Empty(t, tc.OwnedTables())
	require.False(t, tableExists(t, tc, tableName),
		"the owner may drop the table it created")
}

// THE-3821. Manager.CreateTable swallowed ResourceInUseException and returned
// nil, so a lane that met a pre-existing table marked it cleanup-owned and
// DropOwnedTable deleted a table it never created. The reproduction is this
// exact sequence against a real table another handle made: the create succeeds,
// the table must not become owned, and the delete must be refused.
func TestHarnessOwnership_ForeignPreexistingTableIsNeverOwned(t *testing.T) {
	tc := InitTestDB(t)
	foreign := newSiblingContext(t)
	tableName := harnessOwnershipForeignProbe{}.TableName()
	dropTableForControl(t, tc, tableName)

	// The foreign holder makes the table and its row first, exactly as another
	// lane, an earlier interrupted run, or an operator's own tooling would.
	require.NoError(t, foreign.DB.CreateTable(&harnessOwnershipForeignProbe{}))
	putProbeItem(t, tc, tableName, "foreign")

	// The context meets the table through the ordinary create path.
	tc.CreateTable(t, &harnessOwnershipForeignProbe{})

	require.Empty(t, tc.OwnedTables(),
		"a table this context found already there must never enter delete-on-cleanup")
	require.Equal(t, []string{tableName}, tc.TablesCreated)

	// The refusal is proven on the shared guard, not assumed from a empty owned
	// set: the drop returns the refusal and the table survives it.
	require.ErrorContains(t, tc.TryDropOwnedTable(&harnessOwnershipForeignProbe{}),
		"this context does not own it",
		"dropping a foreign table must be refused")
	require.True(t, tableExists(t, tc, tableName), "the foreign table must still exist")
	require.Equal(t, 1, countProbeItems(t, tc, tableName),
		"an ordinary create adopts the table for reading but does not clear it")

	// Cleanup must leave the foreign table in place: it clears the rows it was
	// authorized to adopt, and never deletes the table.
	require.NoError(t, tc.Cleanup())
	require.True(t, tableExists(t, tc, tableName), "cleanup must never delete a foreign table")
	require.Equal(t, 0, countProbeItems(t, tc, tableName),
		"adoption clears inherited rows; it does not keep somebody else's data either")

	dropTableForControl(t, foreign, tableName)
}

// A concurrent create has exactly one winner. The loser's create returns nil
// too, and before THE-3821 the loser owned the winner's table.
func TestHarnessOwnership_ConcurrentCreatorsOnlyTheWinnerOwns(t *testing.T) {
	tc := InitTestDB(t)
	tableName := harnessOwnershipConcurrentProbe{}.TableName()
	dropTableForControl(t, tc, tableName)

	handles := []*TestContext{newSiblingContext(t), newSiblingContext(t)}

	type outcome struct {
		err     error
		index   int
		created bool
	}

	start := make(chan struct{})
	results := make(chan outcome, len(handles))
	var wg sync.WaitGroup
	for i, handle := range handles {
		wg.Add(1)
		go func(i int, handle *TestContext) {
			defer wg.Done()
			reporter, ok := handle.DB.(core.TableOwnershipReporter)
			if !ok {
				results <- outcome{index: i, err: errors.New("handle reports no create ownership")}
				return
			}
			<-start
			creation, err := reporter.CreateTableWithOwnership(&harnessOwnershipConcurrentProbe{})
			results <- outcome{index: i, created: creation.Created, err: err}
		}(i, handle)
	}
	close(start)
	wg.Wait()
	close(results)

	winner := -1
	for result := range results {
		require.NoError(t, result.err)
		if result.created {
			require.Equal(t, -1, winner, "exactly one concurrent creator created the table")
			winner = result.index
		}
	}
	require.NotEqual(t, -1, winner, "one concurrent create must report that it created the table")

	// Both contexts now meet the live table through the harness. The winner's
	// ownership was spent on the racing call, not on this one, so neither context
	// may claim it: a create that found the table existing confers nothing, which
	// is the rule the loser used to break.
	for _, handle := range handles {
		handle.CreateTable(t, &harnessOwnershipConcurrentProbe{})
		require.Empty(t, handle.OwnedTables())
		require.ErrorContains(t, handle.TryDropOwnedTable(&harnessOwnershipConcurrentProbe{}),
			"this context does not own it")
		require.NoError(t, handle.Cleanup())
	}
	require.True(t, tableExists(t, tc, tableName), "no test may delete a table it did not create")

	dropTableForControl(t, tc, tableName)
}

// An interrupted run leaves a table behind with no live owner. The next run must
// use it and clear it, and must never delete it on the strength of its own
// create returning nil.
func TestHarnessOwnership_InterruptedRecoveryNeverClaimsTheLeftover(t *testing.T) {
	tc := InitTestDB(t)
	tableName := harnessOwnershipInterruptedProbe{}.TableName()
	dropTableForControl(t, tc, tableName)

	// The interrupted run: the table exists, its rows are half-written, and the
	// process that made it is gone.
	interrupted := newSiblingContext(t)
	require.NoError(t, interrupted.DB.CreateTable(&harnessOwnershipInterruptedProbe{}))
	putProbeItem(t, tc, tableName, "leftover")

	tc.CreateTable(t, &harnessOwnershipInterruptedProbe{})
	require.Empty(t, tc.OwnedTables(),
		"a leftover table carries no ownership this run can verify")

	require.ErrorContains(t, tc.TryDropOwnedTable(&harnessOwnershipInterruptedProbe{}),
		"this context does not own it",
		"recovery must not delete the table it recovered")

	require.NoError(t, tc.Cleanup())
	require.True(t, tableExists(t, tc, tableName))
	require.Equal(t, 0, countProbeItems(t, tc, tableName),
		"recovery clears the leftover rows so the next run starts clean")

	dropTableForControl(t, tc, tableName)
}

// The explicit adoption path (#921) keeps its promise: a shape-matching table is
// adopted and cleared in place, never deleted and recreated, and the adopter
// never gains delete rights over it.
func TestHarnessOwnership_ExplicitAdoptionClearsRowsAndKeepsTheTable(t *testing.T) {
	tc := InitTestDB(t)
	owner := newSiblingContext(t)
	tableName := harnessOwnershipAdoptionProbe{}.TableName()
	dropTableForControl(t, tc, tableName)

	owner.CreateTable(t, &harnessOwnershipAdoptionProbe{})
	require.Equal(t, []string{tableName}, owner.OwnedTables())
	putProbeItem(t, tc, tableName, "inherited")

	tc.CreateTableIfNotExists(t, &harnessOwnershipAdoptionProbe{})

	require.Empty(t, tc.OwnedTables(), "adoption never confers ownership")
	require.Equal(t, []string{tableName}, tc.TablesCreated)
	require.True(t, tableExists(t, tc, tableName))
	require.Equal(t, 0, countProbeItems(t, tc, tableName), "adoption clears inherited rows")

	// Delete rights stay with the creator: the adopter is refused, the creator
	// succeeds.
	require.ErrorContains(t, tc.TryDropOwnedTable(&harnessOwnershipAdoptionProbe{}),
		"this context does not own it",
		"the adopter must not be able to drop the adopted table")
	owner.DropOwnedTable(t, &harnessOwnershipAdoptionProbe{})
	require.False(t, tableExists(t, owner, tableName))
}

// Ownership that cannot be established fails closed. A handle that does not
// report create identity never yields a delete right, even though its create
// succeeded.
func TestHarnessOwnership_UnreportedOwnershipFailsClosed(t *testing.T) {
	tc := InitTestDB(t)
	tableName := harnessOwnershipUnknownProbe{}.TableName()
	dropTableForControl(t, tc, tableName)

	// The handle is a real one, wrapped so it cannot report create identity; it
	// keeps its own connection so closing it cannot disturb the primary context.
	quiet := newSiblingContext(t)
	silent := &TestContext{
		DB:             ownershipSilentDB{ExtendedDB: quiet.DB},
		DynamoDBClient: quiet.DynamoDBClient,
		TablesCreated:  make([]string, 0),
		ownedTables:    make(map[string]bool),
		cleanup:        make([]func() error, 0),
	}

	silent.CreateTable(t, &harnessOwnershipUnknownProbe{})
	require.True(t, tableExists(t, tc, tableName), "the table must still be created")
	require.Empty(t, silent.OwnedTables(),
		"a handle with no create identity confers no ownership")

	require.ErrorContains(t, silent.TryDropOwnedTable(&harnessOwnershipUnknownProbe{}),
		"this context does not own it",
		"ambiguity fails closed: nothing may be deleted")

	require.NoError(t, silent.Cleanup())
	require.True(t, tableExists(t, tc, tableName))

	dropTableForControl(t, tc, tableName)
}

// ownershipSilentDB is the fail-closed fixture: every method the harness uses,
// minus the create identity. Embedding the real handle keeps the rest of the
// interface honest, and method promotion stops at the method this type does not
// declare.
type ownershipSilentDB struct {
	core.ExtendedDB
}

// The fixture must not accidentally grow the identity method when the framework
// interface changes: if it did, the fail-closed control would stop testing
// anything.
var _ = func() bool {
	var db core.ExtendedDB = ownershipSilentDB{}
	if _, reports := any(db).(core.TableOwnershipReporter); reports {
		panic("ownershipSilentDB must not implement core.TableOwnershipReporter")
	}
	return true
}()
