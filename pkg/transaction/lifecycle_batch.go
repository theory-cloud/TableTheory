package transaction

import (
	"context"
	"errors"
	"fmt"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/theory-cloud/tabletheory/v7/pkg/model"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

// Creation-time pre-reads for a transaction.
//
// A transactional put writes the whole item, so it sets an item's creation time
// once exactly as a single put does: a value that carries no creation time keeps
// the one the item already stores (see lifecycle.go). That is a read per item,
// and a transaction may hold up to 100 puts, so the reads are collected and
// issued together — one BatchGetItem per 100 keys, with unprocessed keys retried
// — instead of one GetItem per put. A 54-put transaction used to cost 54 round
// trips before TransactWriteItems; it now costs one.
//
// The reads also honor the execute context. A transaction is committed with a
// deadline, and the creation-time reads happen inside it: a caller whose deadline
// has already passed fails before any request leaves the process, and a deadline
// that passes mid-read stops the reads rather than letting them run on and leave
// no time for the commit.

const (
	// batchGetMaxKeys is DynamoDB's limit on the keys in one BatchGetItem.
	batchGetMaxKeys = 100
	// batchGetMaxAttempts bounds the retries of a chunk whose keys came back
	// unprocessed. The transaction's own retry schedule supplies the delays, so
	// the two waits a transaction can make are the same shape.
	batchGetMaxAttempts = 4
)

// pendingCreationTime is one transactional put whose write carries no creation
// time, so the item it targets decides what the write stores.
type pendingCreationTime struct {
	// Field order keeps the pointer-scanned prefix of this struct minimal: the
	// maps first, then the strings, then the slice.
	key       map[string]types.AttributeValue
	item      map[string]types.AttributeValue
	tableName string
	attribute string
	keyNames  []string
}

// pendingCreationTimeFor returns the read this put needs, and false when the
// write answers for its own creation time.
func pendingCreationTimeFor(
	value any,
	metadata *model.Metadata,
	item map[string]types.AttributeValue,
) (pendingCreationTime, bool) {
	createdAtField, _ := lifecycleFields(metadata)
	if createdAtField == nil || len(item) == 0 {
		return pendingCreationTime{}, false
	}

	carried, ok := carriedCreationTime(value, createdAtField)
	if !ok || !carried.IsZero() {
		// The value supplies its own creation time, and the contract stores it
		// verbatim: there is nothing to read.
		return pendingCreationTime{}, false
	}

	key, ok := primaryKeyAttributeValues(metadata, item)
	if !ok {
		return pendingCreationTime{}, false
	}

	return pendingCreationTime{
		tableName: metadata.TableName,
		attribute: createdAtField.DBName,
		keyNames:  sortedAttributeNames(key),
		key:       key,
		item:      item,
	}, true
}

// resolveCreationTimes reads every pending creation time in batched, consistent
// requests that honor ctx, and stamps the stored value onto the item it belongs
// to. An item the read does not answer for is a write that creates it, so it
// keeps the clock value the write already prepared.
func resolveCreationTimes(ctx context.Context, client session.DynamoDBAPI, pending []pendingCreationTime) error {
	if len(pending) == 0 {
		return nil
	}
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		// Nothing has been sent and the caller's deadline is already spent: fail
		// here rather than after the reads the deadline cannot cover.
		return err
	}

	stored, err := readCreationTimes(ctx, client, pending)
	if err != nil {
		return err
	}

	for _, entry := range pending {
		lookup, ok := creationTimeLookupKey(entry.tableName, entry.attribute, entry.key, entry.keyNames)
		if !ok {
			continue
		}
		value, ok := stored[lookup]
		if !ok || value == "" {
			continue
		}
		entry.item[entry.attribute] = &types.AttributeValueMemberS{Value: value}
	}
	return nil
}

// creationTimeGroup is one table's pending reads for one creation-time
// attribute, in the order the puts were added.
type creationTimeGroup struct {
	tableName string
	attribute string
	keyNames  []string
	entries   []pendingCreationTime
}

// readCreationTimes reads the requested attributes for every pending item.
//
// Reads are grouped by the table and attribute they ask for — one transaction can
// hold models from more than one table — and each group is read in chunks of 100
// keys, so the number of requests depends on the transaction's size and not on
// the number of round trips it used to take.
func readCreationTimes(
	ctx context.Context,
	client session.DynamoDBAPI,
	pending []pendingCreationTime,
) (map[string]string, error) {
	groups := groupPendingCreationTimes(pending)
	stored := make(map[string]string, len(pending))

	for _, group := range groups {
		for start := 0; start < len(group.entries); start += batchGetMaxKeys {
			end := min(start+batchGetMaxKeys, len(group.entries))
			if err := readCreationTimeChunk(ctx, client, group, group.entries[start:end], stored); err != nil {
				return nil, err
			}
		}
	}

	return stored, nil
}

// groupPendingCreationTimes collects the pending reads by table and attribute,
// ordered so a run of requests is reproducible.
func groupPendingCreationTimes(pending []pendingCreationTime) []*creationTimeGroup {
	index := make(map[string]*creationTimeGroup, len(pending))
	groups := make([]*creationTimeGroup, 0, len(pending))

	for _, entry := range pending {
		key := entry.tableName + "\x00" + entry.attribute
		group, ok := index[key]
		if !ok {
			group = &creationTimeGroup{
				tableName: entry.tableName,
				attribute: entry.attribute,
				keyNames:  entry.keyNames,
			}
			index[key] = group
			groups = append(groups, group)
		}
		group.entries = append(group.entries, entry)
	}
	return groups
}

// readCreationTimeChunk reads one chunk of a group's keys and records what it
// found. It issues one BatchGetItem per attempt.
//
// Two puts on one key are two writes of one item, which TransactWriteItems
// rejects on its own. The read must not fail first: BatchGetItem refuses
// duplicate keys, so asking for the key once lets the transaction reach the
// write that owns that rejection, and the one answer serves both puts.
func readCreationTimeChunk(
	ctx context.Context,
	client session.DynamoDBAPI,
	group *creationTimeGroup,
	entries []pendingCreationTime,
	stored map[string]string,
) error {
	pendingKeys := distinctCreationTimeKeys(entries)
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return err
		}

		out, err := client.BatchGetItem(ctx, &dynamodb.BatchGetItemInput{
			RequestItems: map[string]types.KeysAndAttributes{
				group.tableName: {
					Keys: pendingKeys,
					// A transactional put must see the creation time the
					// previous write stored: an eventually consistent read could
					// miss a value written a moment ago and let the write stamp a
					// fresh one.
					ConsistentRead:           aws.Bool(true),
					ProjectionExpression:     aws.String(group.projectionExpression()),
					ExpressionAttributeNames: group.projectionNames(),
				},
			},
		})
		if err != nil {
			var notFound *types.ResourceNotFoundException
			if errors.As(err, &notFound) {
				// A table the read cannot see is reported by the write that needs
				// it, exactly as the single read reports it.
				return nil
			}
			return fmt.Errorf("failed to resolve the stored creation time for %s: %w", group.attribute, err)
		}

		for _, item := range out.Responses[group.tableName] {
			text, ok := item[group.attribute].(*types.AttributeValueMemberS)
			if !ok || text.Value == "" {
				continue
			}
			lookup, ok := creationTimeLookupKey(group.tableName, group.attribute, item, group.keyNames)
			if !ok {
				continue
			}
			stored[lookup] = text.Value
		}

		unprocessed := out.UnprocessedKeys[group.tableName].Keys
		if len(unprocessed) == 0 {
			return nil
		}
		if attempt >= batchGetMaxAttempts {
			return fmt.Errorf(
				"failed to resolve the stored creation time for %s: batch get exhausted retries with %d unprocessed keys",
				group.attribute, len(unprocessed),
			)
		}

		pendingKeys = unprocessed
		timer := time.NewTimer(retrySchedule[min(attempt, len(retrySchedule)-1)])
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
		}
	}
}

// distinctCreationTimeKeys is the key of every distinct item in a chunk, so a key
// spelled twice by the transaction is asked for once.
func distinctCreationTimeKeys(entries []pendingCreationTime) []map[string]types.AttributeValue {
	keys := make([]map[string]types.AttributeValue, 0, len(entries))
	seen := make(map[string]struct{}, len(entries))
	for _, entry := range entries {
		identity, ok := creationTimeLookupKey(entry.tableName, entry.attribute, entry.key, entry.keyNames)
		if ok {
			if _, duplicate := seen[identity]; duplicate {
				continue
			}
			seen[identity] = struct{}{}
		}
		keys = append(keys, entry.key)
	}
	return keys
}

// projectionExpression projects the creation-time attribute and the key
// attributes. The key is projected on purpose: a response item is matched back to
// its put by its key, so the key has to be in the projection rather than assumed.
func (g *creationTimeGroup) projectionExpression() string {
	fields := make([]string, 0, len(g.keyNames)+1)
	fields = append(fields, "#created_at")
	for index := range g.keyNames {
		fields = append(fields, fmt.Sprintf("#key%d", index))
	}
	return strings.Join(fields, ", ")
}

func (g *creationTimeGroup) projectionNames() map[string]string {
	names := map[string]string{"#created_at": g.attribute}
	for index, name := range g.keyNames {
		names[fmt.Sprintf("#key%d", index)] = name
	}
	return names
}

// attributeIdentity identifies an item by the values of the named key
// attributes, so a response item can be matched to the put that asked for it.
//
// The identity is the *value*, not the spelling of it: DynamoDB stores Number
// attribute values in a canonical form and echoes that form back, so a request
// key spelled 3.0 answers for the item stored as 3. Rendering the raw text would
// let a response item match nothing, and a creation time the item does store
// would be silently replaced by the write clock.
//
// The rendering is injective: every component is written as
// `name=<byte length>:<value>` and components are separated by a NUL byte. A
// delimiter that occurs inside a key *value* therefore cannot make two distinct
// items share an identity. Without the length prefix, a string key whose value
// contains the separator and the next component's framing (`\x00SK=S:`) renders
// the same identity as a genuinely different key, and the second item is written
// with the first item's stored creation time instead of its own.
func attributeIdentity(attrs map[string]types.AttributeValue, names []string) (string, bool) {
	if len(names) == 0 {
		return "", false
	}

	var identity strings.Builder
	for _, name := range names {
		value, ok := attrs[name]
		if !ok {
			return "", false
		}
		part, ok := attributeValuePart(value)
		if !ok {
			return "", false
		}
		identity.WriteString(name)
		identity.WriteString("=")
		identity.WriteString(strconv.Itoa(len(part)))
		identity.WriteString(":")
		identity.WriteString(part)
		identity.WriteString("\x00")
	}
	return identity.String(), true
}

// attributeValuePart renders one attribute value in a form two equal keys share
// and two different keys do not.
//
// Strings and binary values are compared exactly; a number is compared as the
// number it spells, through canonicalNumberText.
func attributeValuePart(av types.AttributeValue) (string, bool) {
	switch value := av.(type) {
	case *types.AttributeValueMemberS:
		return "S:" + value.Value, true
	case *types.AttributeValueMemberN:
		if canonical, ok := canonicalNumberText(value.Value); ok {
			return "N:" + canonical, true
		}
		// A number this runtime cannot read is matched by its exact text: it
		// can only answer for a response that spells it the same way.
		return "N:" + value.Value, true
	case *types.AttributeValueMemberB:
		return "B:" + string(value.Value), true
	default:
		return "", false
	}
}

// canonicalNumberText renders the text of a Number attribute value in the one
// form every spelling of that number shares: 3, 3.0 and 03.00 render alike,
// 0.50 and 5E-1 render alike, and 1e+21 renders like 1000000000000000000000.
//
// The form is the digits of the number without leading or trailing zeros,
// followed by the decimal exponent, so it is exact — no floating-point rounding
// and no decimal context — and it admits no two spellings of one value. A value
// that is not a number this runtime can read has no canonical form, and false is
// returned for it.
func canonicalNumberText(text string) (string, bool) {
	trimmed := strings.TrimSpace(text)
	if trimmed == "" {
		return "", false
	}

	negative := false
	switch trimmed[0] {
	case '+':
		trimmed = trimmed[1:]
	case '-':
		negative = true
		trimmed = trimmed[1:]
	}

	mantissa := trimmed
	exponent := 0
	if index := strings.IndexAny(mantissa, "eE"); index >= 0 {
		exponentText := strings.TrimPrefix(mantissa[index+1:], "+")
		parsed, err := strconv.Atoi(exponentText)
		if err != nil {
			return "", false
		}
		exponent = parsed
		mantissa = mantissa[:index]
	}

	integerPart := mantissa
	fractionPart := ""
	if index := strings.IndexByte(mantissa, '.'); index >= 0 {
		integerPart, fractionPart = mantissa[:index], mantissa[index+1:]
	}
	if integerPart == "" && fractionPart == "" {
		return "", false
	}

	digits := integerPart + fractionPart
	for _, digit := range digits {
		if digit < '0' || digit > '9' {
			return "", false
		}
	}
	exponent -= len(fractionPart)

	digits = strings.TrimLeft(digits, "0")
	if digits == "" {
		// Every spelling of zero is the same number, signed or not.
		return "0", true
	}
	withoutTrailingZeros := strings.TrimRight(digits, "0")
	exponent += len(digits) - len(withoutTrailingZeros)

	sign := ""
	if negative {
		sign = "-"
	}
	return sign + withoutTrailingZeros + "e" + strconv.Itoa(exponent), true
}

// creationTimeLookupKey is the identity of one pending read: the table, the
// attribute and the item's key values. A read whose key cannot be rendered has no
// identity, and the write keeps the clock value it prepared.
func creationTimeLookupKey(
	tableName string,
	attribute string,
	attrs map[string]types.AttributeValue,
	keyNames []string,
) (string, bool) {
	identity, ok := attributeIdentity(attrs, keyNames)
	if !ok {
		return "", false
	}
	return tableName + "\x00" + attribute + "\x00" + identity, true
}

func sortedAttributeNames(key map[string]types.AttributeValue) []string {
	names := make([]string, 0, len(key))
	for name := range key {
		names = append(names, name)
	}
	sort.Strings(names)
	return names
}
