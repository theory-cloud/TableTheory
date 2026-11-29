package transaction_test

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// A transactional put that carries no creation time keeps the creation time the
// item already stores, which means a read per put. Those reads happen inside the
// execute context and they are batched: a transaction held to a deadline must not
// spend it on one round trip per put, and a deadline that has already passed must
// fail the write before anything is sent.
//
// The counting client below answers both questions — how many read requests a
// transaction makes, and whether the calls it makes carry the caller's context.

// countingTransactionClient counts the read requests the transaction library
// issues through the client it was given, and remembers the tables and key sets
// they named.
type countingTransactionClient struct {
	// Field order keeps the pointer-scanned prefix of this struct minimal: the
	// embedded client, then the slices, then the counters.
	*fakedb.Fake
	batchGetTables   []string
	batchGetKeys     [][]map[string]types.AttributeValue
	batchGetKeySizes []int
	transactItems    []types.TransactWriteItem
	getItemCalls     int
	batchGetCalls    int
	transactCalls    int
}

func (c *countingTransactionClient) GetItem(
	ctx context.Context,
	params *dynamodb.GetItemInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.GetItemOutput, error) {
	c.getItemCalls++
	return c.Fake.GetItem(ctx, params, optFns...)
}

func (c *countingTransactionClient) BatchGetItem(
	ctx context.Context,
	params *dynamodb.BatchGetItemInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.BatchGetItemOutput, error) {
	c.batchGetCalls++
	for _, tableName := range sortedAttributeNamesOf(params.RequestItems) {
		request := params.RequestItems[tableName]
		c.batchGetTables = append(c.batchGetTables, tableName)
		c.batchGetKeySizes = append(c.batchGetKeySizes, len(request.Keys))
		c.batchGetKeys = append(c.batchGetKeys, request.Keys)
	}
	return c.Fake.BatchGetItem(ctx, params, optFns...)
}

func (c *countingTransactionClient) TransactWriteItems(
	ctx context.Context,
	params *dynamodb.TransactWriteItemsInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.TransactWriteItemsOutput, error) {
	c.transactCalls++
	c.transactItems = append(c.transactItems, params.TransactItems...)
	return c.Fake.TransactWriteItems(ctx, params, optFns...)
}

// sortedAttributeNamesOf lists the tables of a BatchGetItem request in a stable
// order, so a test can assert which tables were asked for.
func sortedAttributeNamesOf(requestItems map[string]types.KeysAndAttributes) []string {
	names := make([]string, 0, len(requestItems))
	for name := range requestItems {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}

// readCalls is every read request the transaction issued for creation times.
func (c *countingTransactionClient) readCalls() int {
	return c.getItemCalls + c.batchGetCalls
}

// heldClaim is the shape the naming admission re-holds: a composite key and an
// opted-in creation time.
//
//nolint:govet // Field order mirrors the production model shape.
type heldClaim struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Value     string    `theorydb:"attr:value,omitempty" json:"value,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (heldClaim) TableName() string { return "held_claims" }

func heldClaimKey(index int) (string, string) {
	return fmt.Sprintf("CLAIM#%03d", index), "STATE"
}

// claimsClock is a fixed write clock, so the transaction's own stamps are
// distinguishable from the creation times already stored.
func claimsClock() func() time.Time {
	return func() time.Time {
		return time.Date(2026, 1, 2, 3, 4, 5, 6, time.UTC)
	}
}

func storedClaimCreatedAt(t *testing.T, fake *fakedb.Fake, pk, sk string) string {
	t.Helper()
	return storedCreatedAt(t, fake, "held_claims", pk, sk)
}

func storedCreatedAt(t *testing.T, fake *fakedb.Fake, tableName, pk, sk string) string {
	t.Helper()
	for _, item := range fake.Items(tableName) {
		itemPK, ok := item["PK"].(*types.AttributeValueMemberS)
		require.True(t, ok)
		itemSK, ok := item["SK"].(*types.AttributeValueMemberS)
		require.True(t, ok)
		if itemPK.Value != pk || itemSK.Value != sk {
			continue
		}
		created, ok := item["createdAt"].(*types.AttributeValueMemberS)
		require.True(t, ok, "the stored item must carry a creation time")
		return created.Value
	}
	t.Fatalf("no stored item for %s/%s", pk, sk)
	return ""
}

// seedClaims writes claimCount items whose creation times are already stored, so
// a re-hold of them has something to keep.
func seedClaims(t *testing.T, fake *fakedb.Fake, claimCount int) map[string]string {
	t.Helper()
	stored := make(map[string]string, claimCount)
	for index := range claimCount {
		pk, sk := heldClaimKey(index)
		storedAt := time.Date(2019, 5, 6, 7, 8, index%60, index, time.UTC).
			Format(time.RFC3339Nano)
		_, err := fake.PutItem(context.Background(), &dynamodb.PutItemInput{
			TableName: aws.String("held_claims"),
			Item: map[string]types.AttributeValue{
				"PK":        &types.AttributeValueMemberS{Value: pk},
				"SK":        &types.AttributeValueMemberS{Value: sk},
				"createdAt": &types.AttributeValueMemberS{Value: storedAt},
				"updatedAt": &types.AttributeValueMemberS{Value: storedAt},
			},
		})
		require.NoError(t, err)
		stored[pk] = storedAt
	}
	return stored
}

// A 54-put transaction is the shape the naming admission re-holds. It must reach
// the commit with one read request, not 54, and every item it re-holds must keep
// the creation time it already stored.
func TestTransactionReadsCreationTimesInOneBatch(t *testing.T) {
	const claimCount = 54

	client := &countingTransactionClient{Fake: fakedb.New()}
	stored := seedClaims(t, client.Fake, claimCount)

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: claimsClock()}, client)
	require.NoError(t, err)

	builder := db.Transact().WithContext(context.Background())
	for index := range claimCount {
		pk, sk := heldClaimKey(index)
		builder.Put(&heldClaim{PK: pk, SK: sk, Value: "re-held"})
	}
	require.NoError(t, builder.Execute())

	assert.Equal(t, 1, client.batchGetCalls, "54 puts must cost one read request")
	assert.Equal(t, 0, client.getItemCalls, "no put may cost its own read request")
	assert.Equal(t, []int{claimCount}, client.batchGetKeySizes, "one request carries every key")
	assert.Equal(t, 1, client.transactCalls)

	for index := range claimCount {
		pk, sk := heldClaimKey(index)
		assert.Equal(t, stored[pk], storedClaimCreatedAt(t, client.Fake, pk, sk),
			"re-holding a claim must keep the creation time it already stored")
	}
}

// A put that the item does not answer for is the creation: it takes the clock,
// while the items around it keep theirs, in the same transaction.
func TestTransactionBatchesCreationTimesAndCreatesNewItems(t *testing.T) {
	const claimCount = 3

	client := &countingTransactionClient{Fake: fakedb.New()}
	stored := seedClaims(t, client.Fake, claimCount)

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: claimsClock()}, client)
	require.NoError(t, err)

	builder := db.Transact().WithContext(context.Background())
	for index := range claimCount {
		pk, sk := heldClaimKey(index)
		builder.Put(&heldClaim{PK: pk, SK: sk})
	}
	builder.Put(&heldClaim{PK: "CLAIM#NEW", SK: "STATE"})
	require.NoError(t, builder.Execute())

	assert.Equal(t, 1, client.batchGetCalls)
	for index := range claimCount {
		pk, sk := heldClaimKey(index)
		assert.Equal(t, stored[pk], storedClaimCreatedAt(t, client.Fake, pk, sk),
			"an existing item keeps its creation time")
	}
	assert.Equal(t, "2026-01-02T03:04:05.000000006Z",
		storedClaimCreatedAt(t, client.Fake, "CLAIM#NEW", "STATE"),
		"an item the read does not answer for takes the write clock")
}

// An execute context whose deadline has already passed must fail the write before
// any request: the reads are inside the caller's deadline, so a spent deadline
// cannot be discovered after them.
func TestTransactionCreationTimeReadsHonorAnExpiredDeadline(t *testing.T) {
	const claimCount = 54

	client := &countingTransactionClient{Fake: fakedb.New()}
	seedClaims(t, client.Fake, claimCount)

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: claimsClock()}, client)
	require.NoError(t, err)

	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(-time.Second))
	defer cancel()

	builder := db.Transact().WithContext(ctx)
	for index := range claimCount {
		pk, sk := heldClaimKey(index)
		builder.Put(&heldClaim{PK: pk, SK: sk, Value: "re-held"})
	}

	err = builder.Execute()
	require.Error(t, err)
	assert.True(t, errors.Is(err, context.DeadlineExceeded),
		"the write must report the deadline that stopped it, got %v", err)
	assert.Equal(t, 0, client.readCalls(), "no read may be sent past a spent deadline")
	assert.Equal(t, 0, client.transactCalls, "no write may be sent past a spent deadline")
}

// blockingReadClient answers the creation-time read only when the context ends,
// which is how a read that is in flight when the deadline passes behaves.
type blockingReadClient struct {
	*fakedb.Fake
	batchGetCalls int
}

func (c *blockingReadClient) BatchGetItem(
	ctx context.Context,
	_ *dynamodb.BatchGetItemInput,
	_ ...func(*dynamodb.Options),
) (*dynamodb.BatchGetItemOutput, error) {
	c.batchGetCalls++
	<-ctx.Done()
	return nil, ctx.Err()
}

// A deadline that passes while the creation times are being read stops the
// transaction there, instead of letting the read run on and leave no time for the
// commit.
func TestTransactionCreationTimeReadsStopWhenTheDeadlinePasses(t *testing.T) {
	client := &blockingReadClient{Fake: fakedb.New()}

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: claimsClock()}, client)
	require.NoError(t, err)

	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()

	pk, sk := heldClaimKey(0)
	started := time.Now()
	err = db.Transact().WithContext(ctx).
		Put(&heldClaim{PK: pk, SK: sk}).
		Execute()
	require.Error(t, err)
	assert.True(t, errors.Is(err, context.DeadlineExceeded),
		"a read cut short by the deadline must report the deadline, got %v", err)
	assert.Equal(t, 1, client.batchGetCalls, "the read the deadline interrupted is the batched one")
	assert.Less(t, time.Since(started), 5*time.Second, "the transaction must stop when the deadline does")
}

// errDuplicateTransactionItem is what DynamoDB answers when two operations of one
// transaction target one item.
var errDuplicateTransactionItem = errors.New(
	"ValidationException: Transaction request cannot include multiple operations on one item")

// duplicateItemsClient answers TransactWriteItems the way DynamoDB does when two
// of its operations target one item: it refuses the request, unchanged.
//
// The creation-time read runs before that write, so a transaction that spells one
// key twice must not fail in the read: BatchGetItem rejects duplicate keys too,
// and a lifecycle-branded pre-read error would hide which layer owns the
// rejection.
type duplicateItemsClient struct {
	*fakedb.Fake
	batchGetKeySizes []int
	batchGetPRECalls int
	transactCalls    int
}

func (c *duplicateItemsClient) BatchGetItem(
	ctx context.Context,
	params *dynamodb.BatchGetItemInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.BatchGetItemOutput, error) {
	c.batchGetPRECalls++
	for _, request := range params.RequestItems {
		c.batchGetKeySizes = append(c.batchGetKeySizes, len(request.Keys))
	}
	return c.Fake.BatchGetItem(ctx, params, optFns...)
}

func (c *duplicateItemsClient) TransactWriteItems(
	ctx context.Context,
	params *dynamodb.TransactWriteItemsInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.TransactWriteItemsOutput, error) {
	c.transactCalls++
	seen := make(map[string]struct{}, len(params.TransactItems))
	for _, item := range params.TransactItems {
		if item.Put == nil {
			continue
		}
		identity := fmt.Sprintf("%s\x00%v\x00%v",
			aws.ToString(item.Put.TableName), item.Put.Item["PK"], item.Put.Item["SK"])
		if _, duplicate := seen[identity]; duplicate {
			return nil, errDuplicateTransactionItem
		}
		seen[identity] = struct{}{}
	}
	return c.Fake.TransactWriteItems(ctx, params, optFns...)
}

// Two puts on one key are two writes of one item: the read asks for the key
// once, and the transaction reaches the write that owns the duplicate rejection.
func TestTransactionAsksForADuplicatedKeyOnce(t *testing.T) {
	client := &duplicateItemsClient{Fake: fakedb.New()}
	seedClaims(t, client.Fake, 1)
	pk, sk := heldClaimKey(0)

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: claimsClock()}, client)
	require.NoError(t, err)

	err = db.Transact().WithContext(context.Background()).
		Put(&heldClaim{PK: pk, SK: sk, Value: "first"}).
		Put(&heldClaim{PK: pk, SK: sk, Value: "second"}).
		Execute()

	require.Error(t, err)
	assert.ErrorIs(t, err, errDuplicateTransactionItem,
		"the transaction must reach DynamoDB's own duplicate-item rejection, got %v", err)
	assert.NotContains(t, err.Error(), "creation time",
		"the creation-time read must not brand a duplicate-item transaction")
	assert.Equal(t, 1, client.batchGetPRECalls, "both puts share one read request")
	assert.Equal(t, []int{1}, client.batchGetKeySizes, "one read asks for the key once")
	assert.Equal(t, 1, client.transactCalls, "the transaction's own write is attempted")
}

// otherClaimedToken is a second table's model, so one transaction can hold models
// from more than one table.
//
//nolint:govet // Field order mirrors the production model shape.
type otherClaimedToken struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Value     string    `theorydb:"attr:value,omitempty" json:"value,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (otherClaimedToken) TableName() string { return "claimed_tokens" }

// A transaction can hold models from more than one table, and each table's
// creation times are read in its own request: the reads are grouped by table, so
// one table's keys never travel to another's, and every item keeps its own
// creation time.
func TestTransactionGroupsCreationTimeReadsByTable(t *testing.T) {
	const storedClaim = "2019-05-06T07:08:09.000000001Z"
	const secondTableStoredAt = "2020-06-07T08:09:10.000000002Z"

	client := &countingTransactionClient{Fake: fakedb.New()}
	pk, sk := heldClaimKey(0)
	_, err := client.PutItem(context.Background(), &dynamodb.PutItemInput{
		TableName: aws.String("held_claims"),
		Item: map[string]types.AttributeValue{
			"PK":        &types.AttributeValueMemberS{Value: pk},
			"SK":        &types.AttributeValueMemberS{Value: sk},
			"createdAt": &types.AttributeValueMemberS{Value: storedClaim},
		},
	})
	require.NoError(t, err)
	_, err = client.PutItem(context.Background(), &dynamodb.PutItemInput{
		TableName: aws.String("claimed_tokens"),
		Item: map[string]types.AttributeValue{
			"PK":        &types.AttributeValueMemberS{Value: "TOKEN#001"},
			"SK":        &types.AttributeValueMemberS{Value: "STATE"},
			"createdAt": &types.AttributeValueMemberS{Value: secondTableStoredAt},
		},
	})
	require.NoError(t, err)

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: claimsClock()}, client)
	require.NoError(t, err)

	require.NoError(t, db.Transact().WithContext(context.Background()).
		Put(&heldClaim{PK: pk, SK: sk, Value: "re-held"}).
		Put(&otherClaimedToken{PK: "TOKEN#001", SK: "STATE", Value: "re-held"}).
		Execute())

	assert.Equal(t, 2, client.batchGetCalls, "one read request per table")
	assert.Equal(t, []string{"held_claims", "claimed_tokens"}, client.batchGetTables,
		"each read names one table, in the order the puts were added")
	assert.Equal(t, []int{1, 1}, client.batchGetKeySizes, "each read carries its own table's key")
	assert.Equal(t, 1, client.transactCalls, "both tables commit in one transaction")
	assert.Len(t, client.transactItems, 2, "the transaction carries both tables' writes")

	assert.Equal(t, storedClaim, storedClaimCreatedAt(t, client.Fake, pk, sk),
		"the first table's item keeps its creation time")
	assert.Equal(t, secondTableStoredAt, storedCreatedAt(t, client.Fake, "claimed_tokens", "TOKEN#001", "STATE"),
		"the second table's item keeps its creation time")
}
