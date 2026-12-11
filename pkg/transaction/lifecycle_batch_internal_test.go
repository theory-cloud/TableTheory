package transaction

import (
	"context"
	"fmt"
	"strconv"
	"strings"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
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

// DynamoDB stores Number attribute values in a canonical form and echoes that
// form back, so two spellings of one number are one key. A Number identity is
// therefore the value, not the text: rendering the raw text would let a response
// item match nothing and silently replace a stored creation time with the write
// clock.
func TestCanonicalNumberTextCollapsesSpellingsOfOneNumber(t *testing.T) {
	sameValue := [][]string{
		{"1", "1.0", "01", "1.00", "+1", "1e0", "10E-1"},
		{"0", "0.0", "-0", "0e10", "0.000"},
		{"0.5", "0.50", "5E-1", "05e-1", ".5"},
		{"100000", "1e5", "1E5", "1.0e5", "100000.0"},
		{"1000000000000000000000", "1e+21", "1E21", "10e20"},
		{"-3", "-3.0", "-03.00"},
	}

	for _, spellings := range sameValue {
		var want string
		for index, spelling := range spellings {
			got, ok := canonicalNumberText(spelling)
			require.True(t, ok, "%s must be a number this runtime can read", spelling)
			if index == 0 {
				want = got
				continue
			}
			assert.Equal(t, want, got, "%s must render like %s", spelling, spellings[0])
		}
	}

	different := [][2]string{{"3", "4"}, {"0.5", "-0.5"}, {"1e21", "1e20"}, {"0", "1"}}
	for _, pair := range different {
		left, leftOK := canonicalNumberText(pair[0])
		right, rightOK := canonicalNumberText(pair[1])
		require.True(t, leftOK && rightOK)
		assert.NotEqual(t, left, right, "%s and %s are different numbers", pair[0], pair[1])
	}

	// A value that is not a number this runtime can read has no canonical form,
	// so it can only answer for a response that spells it the same way.
	for _, unreadable := range []string{"", " ", "one", "1.2.3", "1e", "e5", "1_000", "--1"} {
		_, ok := canonicalNumberText(unreadable)
		assert.False(t, ok, "%q must have no canonical form", unreadable)
	}
}

// The identity two spellings of one number share is what lets a response item
// answer the put that asked for it.
func TestCreationTimeLookupKeysMatchNormalizedNumbers(t *testing.T) {
	pair := func(number string) string {
		t.Helper()
		lookup, ok := creationTimeLookupKey("t", "createdAt", map[string]types.AttributeValue{
			"PK": &types.AttributeValueMemberN{Value: number},
			"SK": &types.AttributeValueMemberS{Value: "STATE"},
		}, []string{"PK", "SK"})
		require.True(t, ok)
		return lookup
	}

	// The spellings DynamoDB echoes back are the ones a transaction may write.
	for _, spelling := range []string{"1.0", "01", "0.50", "1E5", "1e+21", "-0"} {
		plain := plainNumberText(spelling)
		assert.Equal(t, pair(plain), pair(spelling),
			"a request key spelled %s must name the item stored as %s", spelling, plain)
	}
	assert.NotEqual(t, pair("3"), pair("4"))

	// Strings and binary values are compared exactly.
	stringKey := func(value string) string {
		lookup, ok := creationTimeLookupKey("t", "createdAt",
			map[string]types.AttributeValue{"PK": &types.AttributeValueMemberS{Value: value}},
			[]string{"PK"})
		require.True(t, ok)
		return lookup
	}
	assert.NotEqual(t, stringKey("3"), stringKey("3.0"))
	assert.NotEqual(t, stringKey("a"), stringKey("A"))

	binaryKey := func(value string) string {
		lookup, ok := creationTimeLookupKey("t", "createdAt",
			map[string]types.AttributeValue{"PK": &types.AttributeValueMemberB{Value: []byte(value)}},
			[]string{"PK"})
		require.True(t, ok)
		return lookup
	}
	assert.Equal(t, binaryKey("\x00\x01"), binaryKey("\x00\x01"))
	assert.NotEqual(t, binaryKey("\x00\x01"), binaryKey("\x00\x02"))
}

// normalizedNumberClient reproduces what DynamoDB does to a Number attribute
// value: it stores the canonical text and answers in that form, whatever
// spelling the request used.
type normalizedNumberClient struct {
	*fakedb.Fake
	requested []string
}

func (c *normalizedNumberClient) BatchGetItem(
	ctx context.Context,
	params *dynamodb.BatchGetItemInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.BatchGetItemOutput, error) {
	normalized := &dynamodb.BatchGetItemInput{RequestItems: make(map[string]types.KeysAndAttributes, len(params.RequestItems))}
	for tableName, request := range params.RequestItems {
		keys := make([]map[string]types.AttributeValue, 0, len(request.Keys))
		for _, key := range request.Keys {
			rewritten := make(map[string]types.AttributeValue, len(key))
			for name, value := range key {
				rewritten[name] = value
				if number, ok := value.(*types.AttributeValueMemberN); ok {
					c.requested = append(c.requested, number.Value)
					rewritten[name] = &types.AttributeValueMemberN{Value: plainNumberText(number.Value)}
				}
			}
			keys = append(keys, rewritten)
		}
		normalized.RequestItems[tableName] = types.KeysAndAttributes{
			Keys:                     keys,
			ConsistentRead:           request.ConsistentRead,
			ProjectionExpression:     request.ProjectionExpression,
			ExpressionAttributeNames: request.ExpressionAttributeNames,
		}
	}
	return c.Fake.BatchGetItem(ctx, normalized, optFns...)
}

// A key the caller spelled 3.0 names the item stored as 3, so the creation time
// the item stores is the one the write keeps. Before the identity compared
// values, the response item matched nothing and the write stamped the clock over
// an existing creation time.
func TestResolveCreationTimesMatchesANormalizedNumberKey(t *testing.T) {
	const stored = "2019-05-06T07:08:09.000000001Z"

	client := &normalizedNumberClient{Fake: fakedb.New()}
	_, err := client.PutItem(context.Background(), &dynamodb.PutItemInput{
		TableName: aws.String("held_claims"),
		Item: map[string]types.AttributeValue{
			"PK":        &types.AttributeValueMemberN{Value: "3"},
			"SK":        &types.AttributeValueMemberS{Value: "STATE"},
			"createdAt": &types.AttributeValueMemberS{Value: stored},
		},
	})
	require.NoError(t, err)

	item := map[string]types.AttributeValue{
		"PK":        &types.AttributeValueMemberN{Value: "3.0"},
		"SK":        &types.AttributeValueMemberS{Value: "STATE"},
		"createdAt": &types.AttributeValueMemberS{Value: "2026-01-02T03:04:05.000000006Z"},
	}
	pending := []pendingCreationTime{{
		tableName: "held_claims",
		attribute: "createdAt",
		keyNames:  []string{"PK", "SK"},
		key: map[string]types.AttributeValue{
			"PK": &types.AttributeValueMemberN{Value: "3.0"},
			"SK": &types.AttributeValueMemberS{Value: "STATE"},
		},
		item: item,
	}}

	require.NoError(t, resolveCreationTimes(context.Background(), client, pending))
	assert.Equal(t, []string{"3.0"}, client.requested, "the write's own spelling is what it asks with")
	kept, ok := item["createdAt"].(*types.AttributeValueMemberS)
	require.True(t, ok)
	assert.Equal(t, stored, kept.Value,
		"the stored creation time must survive a key DynamoDB normalized")
}

// plainNumberText renders a Number value the way DynamoDB stores it: as plain
// decimal text, with no exponent, no leading zeros and no trailing fraction
// zeros. It is the service half of the tests above.
func plainNumberText(text string) string {
	canonical, ok := canonicalNumberText(text)
	if !ok || canonical == "0" {
		return "0"
	}

	negative := strings.HasPrefix(canonical, "-")
	canonical = strings.TrimPrefix(canonical, "-")
	digits, exponentText, found := strings.Cut(canonical, "e")
	exponent, err := strconv.Atoi(exponentText)
	if !found || err != nil {
		return text
	}

	point := len(digits) + exponent
	switch {
	case point <= 0:
		text = "0." + strings.Repeat("0", -point) + digits
	case point >= len(digits):
		text = digits + strings.Repeat("0", point-len(digits))
	default:
		text = digits[:point] + "." + digits[point:]
	}
	if negative {
		return "-" + text
	}
	return text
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

// A key *value* that contains the identity framing must not render another
// item's identity. Before the length prefix, `PK:"x\x00SK=S:y", SK:"z"` and
// `PK:"x", SK:"y\x00SK=S:z"` rendered byte-identical identities, so only the
// first key was read and the second item was written with the first item's
// stored creation time instead of its own.
func TestReproROW09KeyFramingInsideAValueKeepsIdentitiesDistinct(t *testing.T) {
	first := map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "x\x00SK=S:y"},
		"SK": &types.AttributeValueMemberS{Value: "z"},
	}
	second := map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "x"},
		"SK": &types.AttributeValueMemberS{Value: "y\x00SK=S:z"},
	}

	firstKey, ok := creationTimeLookupKey("t", "createdAt", first, []string{"PK", "SK"})
	require.True(t, ok)
	secondKey, ok := creationTimeLookupKey("t", "createdAt", second, []string{"PK", "SK"})
	require.True(t, ok)
	assert.NotEqual(t, firstKey, secondKey,
		"two distinct items must not share a creation-time identity")

	// The binary form needs no NUL in an S value to collide: any byte sequence
	// renders verbatim, so the same framing test applies to B key values.
	binaryFirst := map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberB{Value: []byte("x\x00SK=B:y")},
		"SK": &types.AttributeValueMemberS{Value: "z"},
	}
	binarySecond := map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberB{Value: []byte("x")},
		"SK": &types.AttributeValueMemberS{Value: "y"},
	}
	binaryFirstKey, ok := creationTimeLookupKey("t", "createdAt", binaryFirst, []string{"PK", "SK"})
	require.True(t, ok)
	binarySecondKey, ok := creationTimeLookupKey("t", "createdAt", binarySecond, []string{"PK", "SK"})
	require.True(t, ok)
	assert.NotEqual(t, binaryFirstKey, binarySecondKey,
		"two distinct binary-keyed items must not share a creation-time identity")

	// Distinct identities still collapse for the same key, in any name order.
	repeated, ok := creationTimeLookupKey("t", "createdAt", map[string]types.AttributeValue{
		"SK": &types.AttributeValueMemberS{Value: "z"},
		"PK": &types.AttributeValueMemberS{Value: "x\x00SK=S:y"},
	}, []string{"PK", "SK"})
	require.True(t, ok)
	assert.Equal(t, firstKey, repeated)
}
