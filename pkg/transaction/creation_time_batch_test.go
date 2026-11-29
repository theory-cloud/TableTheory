package transaction_test

import (
	"context"
	"errors"
	"fmt"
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
// issues through the client it was given.
type countingTransactionClient struct {
	// Field order keeps the pointer-scanned prefix of this struct minimal: the
	// embedded client, then the slice, then the counters.
	*fakedb.Fake
	batchGetKeySizes []int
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
	for _, request := range params.RequestItems {
		c.batchGetKeySizes = append(c.batchGetKeySizes, len(request.Keys))
	}
	return c.Fake.BatchGetItem(ctx, params, optFns...)
}

func (c *countingTransactionClient) TransactWriteItems(
	ctx context.Context,
	params *dynamodb.TransactWriteItemsInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.TransactWriteItemsOutput, error) {
	c.transactCalls++
	return c.Fake.TransactWriteItems(ctx, params, optFns...)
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
	for _, item := range fake.Items("held_claims") {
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
