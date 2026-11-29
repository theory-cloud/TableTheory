package transaction

import (
	"context"
	"fmt"
	"testing"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// The batched creation-time read has two properties a whole-transaction test
// cannot see: DynamoDB's 100-key limit per BatchGetItem, and unprocessed keys.
// A transaction may hold at most 100 operations, so its own keys always fit one
// request — the chunk boundary and the retry are asserted here, on the reader
// itself, so neither can rot unnoticed.

// chunkCountingClient records the size of every BatchGetItem it is given and can
// report a chunk's keys as unprocessed for a number of attempts.
type chunkCountingClient struct {
	// Field order keeps the pointer-scanned prefix of this struct minimal: the
	// embedded client, then the slices, then the counter.
	*fakedb.Fake
	keySizes          []int
	attemptsByRequest []int
	unprocessedFirst  int
}

func (c *chunkCountingClient) BatchGetItem(
	ctx context.Context,
	params *dynamodb.BatchGetItemInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.BatchGetItemOutput, error) {
	request := params.RequestItems["held_claims"]
	c.keySizes = append(c.keySizes, len(request.Keys))
	c.attemptsByRequest = append(c.attemptsByRequest, len(c.keySizes))

	if c.unprocessedFirst >= len(c.keySizes) {
		// Hand the caller its keys back untouched, with nothing read: the retry
		// is what makes progress.
		return &dynamodb.BatchGetItemOutput{
			UnprocessedKeys: map[string]types.KeysAndAttributes{
				"held_claims": {Keys: request.Keys},
			},
		}, nil
	}
	return c.Fake.BatchGetItem(ctx, params, optFns...)
}

func chunkPending(t *testing.T, count int) []pendingCreationTime {
	t.Helper()
	pending := make([]pendingCreationTime, 0, count)
	for index := range count {
		pk := fmt.Sprintf("CLAIM#%03d", index)
		pending = append(pending, pendingCreationTime{
			tableName: "held_claims",
			attribute: "createdAt",
			keyNames:  []string{"PK", "SK"},
			key: map[string]types.AttributeValue{
				"PK": &types.AttributeValueMemberS{Value: pk},
				"SK": &types.AttributeValueMemberS{Value: "STATE"},
			},
			item: map[string]types.AttributeValue{
				"PK": &types.AttributeValueMemberS{Value: pk},
				"SK": &types.AttributeValueMemberS{Value: "STATE"},
			},
		})
	}
	return pending
}

func TestReadCreationTimesChunksAtTheBatchLimit(t *testing.T) {
	client := &chunkCountingClient{Fake: fakedb.New()}

	_, err := readCreationTimes(context.Background(), client, chunkPending(t, 150))
	require.NoError(t, err)

	assert.Equal(t, []int{100, 50}, client.keySizes,
		"DynamoDB accepts 100 keys per BatchGetItem, so 150 keys are two requests")
}

func TestReadCreationTimesRetriesUnprocessedKeys(t *testing.T) {
	client := &chunkCountingClient{Fake: fakedb.New(), unprocessedFirst: 2}

	_, err := readCreationTimes(context.Background(), client, chunkPending(t, 10))
	require.NoError(t, err)

	assert.Len(t, client.keySizes, 3, "two unprocessed answers, then the read that lands")
	assert.Equal(t, []int{10, 10, 10}, client.keySizes, "a retry asks for the keys it was handed back")
}

// A read the deadline interrupts must stop there, and must say so.
func TestReadCreationTimesStopsWhenTheContextEnds(t *testing.T) {
	client := &chunkCountingClient{Fake: fakedb.New(), unprocessedFirst: 100}

	ctx, cancel := context.WithCancel(context.Background())
	cancel()

	_, err := readCreationTimes(ctx, client, chunkPending(t, 1))
	require.ErrorIs(t, err, context.Canceled)
	assert.Empty(t, client.keySizes, "a spent context must not issue a request")
}

// The key identity is what matches a response item back to its put: two keys are
// equal exactly when their rendered identities are.
func TestCreationTimeLookupKeysDistinguishItems(t *testing.T) {
	first := map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "A"},
		"SK": &types.AttributeValueMemberS{Value: "S"},
	}
	second := map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "A"},
		"SK": &types.AttributeValueMemberS{Value: "T"},
	}

	firstKey, ok := creationTimeLookupKey("t", "createdAt", first, []string{"PK", "SK"})
	require.True(t, ok)
	secondKey, ok := creationTimeLookupKey("t", "createdAt", second, []string{"PK", "SK"})
	require.True(t, ok)
	assert.NotEqual(t, firstKey, secondKey, "two items must not share an identity")

	// The same key in a different order is the same item.
	reordered, ok := creationTimeLookupKey("t", "createdAt", map[string]types.AttributeValue{
		"SK": &types.AttributeValueMemberS{Value: "S"},
		"PK": &types.AttributeValueMemberS{Value: "A"},
	}, []string{"PK", "SK"})
	require.True(t, ok)
	assert.Equal(t, firstKey, reordered)

	// A number and a string with the same digits are different keys.
	numeric, ok := creationTimeLookupKey("t", "createdAt", map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberN{Value: "1"},
		"SK": &types.AttributeValueMemberS{Value: "S"},
	}, []string{"PK", "SK"})
	require.True(t, ok)
	textual, ok := creationTimeLookupKey("t", "createdAt", map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "1"},
		"SK": &types.AttributeValueMemberS{Value: "S"},
	}, []string{"PK", "SK"})
	require.True(t, ok)
	assert.NotEqual(t, numeric, textual)

	// A key that cannot be rendered has no identity, and the write keeps the
	// clock value it prepared.
	_, ok = creationTimeLookupKey("t", "createdAt", map[string]types.AttributeValue{"PK": nil}, []string{"PK"})
	assert.False(t, ok)
}
