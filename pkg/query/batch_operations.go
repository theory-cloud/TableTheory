// Package query provides enhanced batch operations for DynamoDB
package query

import (
	"context"
	stderrs "errors"
	"fmt"
	"reflect"
	"sync"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/aws/smithy-go"

	"github.com/theory-cloud/tabletheory/v7/internal/expr"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// BatchUpdateOptions configures batch update operations
type BatchUpdateOptions struct {
	ProgressCallback func(processed, total int)
	ErrorHandler     func(item any, err error) error
	RetryPolicy      *RetryPolicy
	MaxBatchSize     int
	MaxConcurrency   int
	Parallel         bool
}

// RetryPolicy is an alias to core.RetryPolicy for backwards compatibility.
type RetryPolicy = core.RetryPolicy

// DefaultBatchOptions returns default batch options
func DefaultBatchOptions() *BatchUpdateOptions {
	return &BatchUpdateOptions{
		MaxBatchSize:   25,
		Parallel:       false,
		MaxConcurrency: 5,
		RetryPolicy: &RetryPolicy{
			MaxRetries:    3,
			InitialDelay:  100 * time.Millisecond,
			MaxDelay:      5 * time.Second,
			BackoffFactor: 2.0,
		},
	}
}

// BatchUpdate performs batch update operations
func (q *Query) BatchUpdate(items any, fields ...string) error {
	return q.batchUpdateWithOptionsInternal(items, DefaultBatchOptions(), fields...)
}

// BatchUpdateWithOptions implements core.Query interface with the expected signature
func (q *Query) BatchUpdateWithOptions(items []any, fields []string, options ...any) error {
	// Default options
	opts := DefaultBatchOptions()

	// Override with provided options if any
	if len(options) > 0 {
		if batchOpts, ok := options[0].(*BatchUpdateOptions); ok {
			opts = batchOpts
		}
	}

	// Delegate to the internal implementation
	return q.batchUpdateWithOptionsInternal(items, opts, fields...)
}

// batchUpdateWithOptionsInternal is the actual implementation with the internal signature
func (q *Query) batchUpdateWithOptionsInternal(items any, opts *BatchUpdateOptions, fields ...string) error {
	if err := q.rejectWriteOnceMutation("batch update"); err != nil {
		return err
	}
	if err := q.rejectProtectedFieldMutation(fields, nil); err != nil {
		return err
	}

	// Validate input
	itemsValue := reflect.ValueOf(items)
	if itemsValue.Kind() != reflect.Slice {
		return fmt.Errorf("items must be a slice")
	}

	if itemsValue.Len() == 0 {
		return nil
	}

	// Prepare batches
	batches := q.prepareBatches(itemsValue, opts.MaxBatchSize)
	totalItems := itemsValue.Len()
	processed := 0

	// Execute batches
	if opts.Parallel {
		return q.executeBatchesParallel(batches, opts, fields, &processed, totalItems)
	}

	return q.executeBatchesSequential(batches, opts, fields, &processed, totalItems)
}

// BatchDelete performs batch delete operations
func (q *Query) BatchDelete(keys []any) error {
	return q.BatchDeleteWithOptions(keys, DefaultBatchOptions())
}

// BatchDeleteWithOptions performs batch delete with custom options
func (q *Query) BatchDeleteWithOptions(keys []any, opts *BatchUpdateOptions) error {
	if len(keys) == 0 {
		return nil
	}
	if err := q.rejectWriteOnceMutation("batch delete"); err != nil {
		return err
	}

	// Prepare key batches
	batches := q.prepareKeyBatches(keys, opts.MaxBatchSize)
	totalItems := len(keys)
	processed := 0

	// Execute delete batches
	for _, batch := range batches {
		err := q.executeDeleteBatch(batch, opts)
		if err != nil {
			if opts.ErrorHandler != nil {
				if handlerErr := opts.ErrorHandler(batch, err); handlerErr != nil {
					return handlerErr
				}
			} else {
				return err
			}
		}

		processed += len(batch)
		if opts.ProgressCallback != nil {
			opts.ProgressCallback(processed, totalItems)
		}
	}

	return nil
}

// prepareBatches splits items into batches
func (q *Query) prepareBatches(items reflect.Value, batchSize int) [][]any {
	if batchSize <= 0 || batchSize > 25 {
		batchSize = 25
	}

	totalItems := items.Len()
	numBatches := (totalItems + batchSize - 1) / batchSize
	batches := make([][]any, numBatches)

	for i := 0; i < numBatches; i++ {
		start := i * batchSize
		end := start + batchSize
		if end > totalItems {
			end = totalItems
		}

		batch := make([]any, end-start)
		for j := start; j < end; j++ {
			batch[j-start] = items.Index(j).Interface()
		}
		batches[i] = batch
	}

	return batches
}

// prepareKeyBatches splits keys into batches
func (q *Query) prepareKeyBatches(keys []any, batchSize int) [][]any {
	if batchSize <= 0 || batchSize > 25 {
		batchSize = 25
	}

	totalKeys := len(keys)
	numBatches := (totalKeys + batchSize - 1) / batchSize
	batches := make([][]any, numBatches)

	for i := 0; i < numBatches; i++ {
		start := i * batchSize
		end := start + batchSize
		if end > totalKeys {
			end = totalKeys
		}
		batches[i] = keys[start:end]
	}

	return batches
}

// executeBatchesSequential executes batches one by one
func (q *Query) executeBatchesSequential(batches [][]any, opts *BatchUpdateOptions, fields []string, processed *int, total int) error {
	for _, batch := range batches {
		err := q.executeUpdateBatch(batch, opts, fields)
		if err != nil {
			if opts.ErrorHandler != nil {
				if handlerErr := opts.ErrorHandler(batch, err); handlerErr != nil {
					return handlerErr
				}
			} else {
				return err
			}
		}

		*processed += len(batch)
		if opts.ProgressCallback != nil {
			opts.ProgressCallback(*processed, total)
		}
	}

	return nil
}

// executeBatchesParallel executes batches concurrently
func (q *Query) executeBatchesParallel(batches [][]any, opts *BatchUpdateOptions, fields []string, processed *int, total int) error {
	if opts.MaxConcurrency <= 0 {
		opts.MaxConcurrency = 5
	}

	var wg sync.WaitGroup
	semaphore := make(chan struct{}, opts.MaxConcurrency)
	errChan := make(chan error, len(batches))
	progressMutex := &sync.Mutex{}

	for _, batch := range batches {
		wg.Add(1)
		semaphore <- struct{}{} // Acquire semaphore

		go func(b []any) {
			defer wg.Done()
			defer func() { <-semaphore }() // Release semaphore

			err := q.executeUpdateBatch(b, opts, fields)
			if err != nil {
				if opts.ErrorHandler != nil {
					// Deliver under the lock so parallel batch workers never
					// invoke the handler concurrently; the handler contract
					// does not promise concurrent-safe invocation. defer
					// keeps the lock released even if the handler exits the
					// goroutine (e.g. require.FailNow), and release before
					// fall-through so the progress section's own lock
					// acquisition is unchanged.
					handlerErr := func() error {
						progressMutex.Lock()
						defer progressMutex.Unlock()
						return opts.ErrorHandler(b, err)
					}()
					if handlerErr != nil {
						errChan <- handlerErr
						return
					}
				} else {
					errChan <- err
					return
				}
			}

			// Deliver progress under the lock so parallel batch workers never
			// invoke the callback concurrently; the callback contract does not
			// promise concurrent-safe invocation. defer keeps the lock released
			// even if the callback exits the goroutine (e.g. require.FailNow).
			progressMutex.Lock()
			defer progressMutex.Unlock()
			*processed += len(b)
			currentProgress := *processed

			if opts.ProgressCallback != nil {
				opts.ProgressCallback(currentProgress, total)
			}
		}(batch)
	}

	wg.Wait()
	close(errChan)

	// Check for errors
	for err := range errChan {
		if err != nil {
			return err
		}
	}

	return nil
}

// executeUpdateBatch executes a single update batch
func (q *Query) executeUpdateBatch(batch []any, opts *BatchUpdateOptions, fields []string) error {
	// In DynamoDB, we need to use TransactWrite for batch updates
	// or individual UpdateItem calls

	for _, item := range batch {
		// Extract key from item
		key, err := q.extractKey(item)
		if err != nil {
			return fmt.Errorf("failed to extract key: %w", err)
		}

		// Build update expression
		updateBuilder := &UpdateBuilder{
			query:      q,
			expr:       expr.NewBuilder(),
			keyValues:  key,
			conditions: []updateCondition{},
		}

		// Update specified fields
		itemValue := reflect.ValueOf(item)
		if itemValue.Kind() == reflect.Pointer {
			itemValue = itemValue.Elem()
		}

		for _, field := range fields {
			fieldValue, _, ok := q.findVisibleFieldByNames(itemValue, field)
			if ok && fieldValue.IsValid() {
				updateBuilder.Set(field, fieldValue.Interface())
			}
		}

		// Execute with retry
		err = q.executeWithRetry(func() error {
			return updateBuilder.Execute()
		}, opts.RetryPolicy)

		if err != nil {
			return err
		}
	}

	return nil
}

// executeDeleteBatch executes a single delete batch
func (q *Query) executeDeleteBatch(batch []any, opts *BatchUpdateOptions) error {
	// Use BatchWriteItem for batch deletes
	writeRequests := make([]types.WriteRequest, 0, len(batch))

	for _, key := range batch {
		keyAV, err := q.extractKeyAttributeValues(key)
		if err != nil {
			return fmt.Errorf("failed to extract key: %w", err)
		}

		writeRequests = append(writeRequests, types.WriteRequest{
			DeleteRequest: &types.DeleteRequest{
				Key: keyAV,
			},
		})
	}

	// Use the new executeBatchWriteWithRetries function for better retry handling
	_, _, err := q.executeBatchWriteWithRetries(q.metadata.TableName(), writeRequests, opts)
	return err
}

// extractKey extracts primary key values from an item
func (q *Query) extractKey(item any) (map[string]any, error) {
	if q == nil || q.metadata == nil {
		return nil, fmt.Errorf("model metadata is required for batch key extraction")
	}
	primaryKey := q.metadata.PrimaryKey()
	if primaryKey.PartitionKey == "" {
		return nil, fmt.Errorf("partition key is required for batch key extraction")
	}
	if item == nil {
		return nil, fmt.Errorf("key cannot be nil")
	}

	if pair, ok := item.(core.KeyPair); ok {
		return q.extractKeyFromPair(primaryKey, pair)
	}

	itemValue := reflect.ValueOf(item)
	if itemValue.Kind() == reflect.Pointer {
		if itemValue.IsNil() {
			return extractKeyFromPrimitive(primaryKey, item)
		}
		itemValue = itemValue.Elem()
	}

	if itemValue.Kind() != reflect.Struct {
		return extractKeyFromPrimitive(primaryKey, item)
	}

	return q.extractKeyFromStruct(primaryKey, itemValue)
}

func (q *Query) extractKeyFromPair(primaryKey core.KeySchema, pair core.KeyPair) (map[string]any, error) {
	if pair.PartitionKey == nil {
		return nil, fmt.Errorf("partition key value is required for %s", primaryKey.PartitionKey)
	}
	if primaryKey.SortKey != "" && pair.SortKey == nil {
		return nil, fmt.Errorf("sort key value is required for %s", primaryKey.SortKey)
	}

	key := map[string]any{
		primaryKey.PartitionKey: pair.PartitionKey,
	}
	if primaryKey.SortKey != "" {
		key[primaryKey.SortKey] = pair.SortKey
	}
	return key, nil
}

func extractKeyFromPrimitive(primaryKey core.KeySchema, value any) (map[string]any, error) {
	if primaryKey.SortKey != "" {
		return nil, fmt.Errorf("composite key requires both %s and %s", primaryKey.PartitionKey, primaryKey.SortKey)
	}
	return map[string]any{primaryKey.PartitionKey: value}, nil
}

func (q *Query) extractKeyFromStruct(primaryKey core.KeySchema, itemValue reflect.Value) (map[string]any, error) {
	key := make(map[string]any, 2)

	pkField, ok := q.findKeyField(itemValue, primaryKey.PartitionKey)
	if !ok {
		return nil, fmt.Errorf("partition key field %s not found", primaryKey.PartitionKey)
	}
	key[primaryKey.PartitionKey] = pkField.Interface()

	if primaryKey.SortKey == "" {
		return key, nil
	}

	skField, ok := q.findKeyField(itemValue, primaryKey.SortKey)
	if !ok {
		return nil, fmt.Errorf("sort key field %s not found", primaryKey.SortKey)
	}
	key[primaryKey.SortKey] = skField.Interface()
	return key, nil
}

// extractKeyAttributeValues converts key to AttributeValues
func (q *Query) extractKeyAttributeValues(key any) (map[string]types.AttributeValue, error) {
	keyMap, err := q.extractKey(key)
	if err != nil {
		return nil, err
	}

	keyAV := make(map[string]types.AttributeValue)
	for k, v := range keyMap {
		av, err := expr.ConvertToAttributeValue(v)
		if err != nil {
			return nil, fmt.Errorf("failed to convert key value: %w", err)
		}
		switch av.(type) {
		case *types.AttributeValueMemberS, *types.AttributeValueMemberN, *types.AttributeValueMemberB:
		default:
			return nil, fmt.Errorf("invalid key value for %s: %T", k, av)
		}
		attrName := q.resolveAttributeName(k)
		keyAV[attrName] = av
	}

	return keyAV, nil
}

func (q *Query) findKeyField(itemValue reflect.Value, keyName string) (reflect.Value, bool) {
	if !itemValue.IsValid() || itemValue.Kind() != reflect.Struct {
		return reflect.Value{}, false
	}

	goName := q.resolveGoFieldName(keyName)
	if field, _, ok := q.findVisibleFieldByNames(itemValue, goName, keyName); ok {
		return field, true
	}
	return reflect.Value{}, false
}

// executeWithRetry executes a function with retry logic
func (q *Query) executeWithRetry(fn func() error, policy *RetryPolicy) error {
	if policy == nil {
		return fn()
	}

	var lastErr error
	delay := policy.InitialDelay

	for attempt := 0; attempt <= policy.MaxRetries; attempt++ {
		err := fn()
		if err == nil {
			return nil
		}

		lastErr = err

		// Check if error is retryable
		if !isRetryableError(err) {
			return err
		}

		if attempt < policy.MaxRetries {
			time.Sleep(delay)
			delay = time.Duration(float64(delay) * policy.BackoffFactor)
			if delay > policy.MaxDelay {
				delay = policy.MaxDelay
			}
		}
	}

	return fmt.Errorf("operation failed after %d retries: %w", policy.MaxRetries, lastErr)
}

// isRetryableError determines if an error should trigger a retry
func isRetryableError(err error) bool {
	if err == nil {
		return false
	}
	if stderrs.Is(err, theorydbErrors.ErrThrottled) {
		return true
	}

	var apiErr smithy.APIError
	if !stderrs.As(err, &apiErr) {
		return false
	}

	switch apiErr.ErrorCode() {
	case "ProvisionedThroughputExceededException", "ProvisionedThroughputExceeded",
		"ThrottlingException", "ThrottlingError", "RequestLimitExceeded",
		"InternalServerError", "ServiceUnavailable":
		return true
	default:
		return false
	}
}

// BatchResult represents the result of a batch operation.
//
// Errors holds one entry per failed item, Failed counts those items, and
// Succeeded counts the items that were written. UnprocessedKeys is retained
// for API compatibility and is not populated; per-item failures are reported
// through Errors and Failed instead.
type BatchResult struct {
	UnprocessedKeys []any
	Errors          []error
	Succeeded       int
	Failed          int
}

// BatchCreateWithResult creates multiple items and returns detailed per-item
// results.
//
// The operation continues past item-level failures: items that fail to marshal
// and items still unprocessed after retry exhaustion are counted in Failed with
// their errors collected in Errors, while successfully written items are counted
// in Succeeded. Item-level failures are reported through the result instead of
// returned, and each input is counted at most once so Failed and Succeeded stay
// non-negative. A non-nil error is returned only for environment-level failures
// (invalid input, unsupported executor, or write-once/protected-field guard
// violations).
func (q *Query) BatchCreateWithResult(items any) (*BatchResult, error) {
	opts := DefaultBatchOptions()
	result := &BatchResult{
		Errors: make([]error, 0),
	}

	// Custom error handler to collect results
	opts.ErrorHandler = func(_ any, err error) error {
		result.Failed++
		result.Errors = append(result.Errors, err)
		// Don't stop on error, continue processing
		return nil
	}

	// Custom progress callback to track success
	opts.ProgressCallback = func(processed, _ int) {
		result.Succeeded = processed - result.Failed
	}

	err := q.batchCreateWithOptionsInternal(items, opts)

	// Each input is counted at most once, so neither counter may be negative.
	// Clamp defensively rather than return a dishonest result.
	if result.Failed < 0 {
		result.Failed = 0
	}
	if result.Succeeded < 0 {
		result.Succeeded = 0
	}
	return result, err
}

// applyContext recomposes the query's effective context from the retained layers
// — the cancelable layer installed by WithCancellation (or the root base) plus
// the deadline configured by QueryTimeout — and releases the previously derived
// context.
//
// Only the previously derived context is released; the retained layers are never
// canceled here, so reconfiguring the timeout or installing the cancellation
// wrapper cannot poison the live context. Because the effective context is
// always recomposed from the retained layers, either ordering of QueryTimeout
// and WithCancellation keeps both the deadline and manual cancellation in force.
// The existing q.ctx is the last non-nil fallback, so a query assembled with only
// that field still keeps its caller context instead of falling back to
// context.Background.
func (q *Query) applyContext() {
	if q.cancel != nil {
		q.cancel()
		q.cancel = nil
	}
	base := q.cancelCtx
	if base == nil {
		base = q.baseCtx
	}
	if base == nil {
		base = q.ctx
	}
	if base == nil {
		base = context.Background()
	}
	if !q.deadline.IsZero() {
		ctx, cancel := context.WithDeadline(base, q.deadline)
		q.ctx = ctx
		q.cancel = cancel
		return
	}
	q.ctx = base
}

// QueryTimeout sets a timeout for the query execution.
//
// The deadline is retained as an absolute instant and recomposed on top of the
// root/cancellation layer, so it survives repeated reconfiguration and is
// preserved when WithCancellation is called afterwards. Deriving from the
// retained layers rather than from the previous derived context means replacing a
// timeout never inherits the released timer's cancellation, while a timeout
// configured before WithCancellation is no longer discarded.
func (q *Query) QueryTimeout(timeout time.Duration) core.Query {
	q.deadline = time.Now().Add(timeout)
	q.applyContext()
	return q
}

// QueryCancel provides a way to cancel long-running queries
type QueryCanceler struct {
	cancel context.CancelFunc
}

// WithCancellation returns a query that can be canceled.
//
// The cancelable context is installed as a retained layer derived from the root
// base, and the effective context is recomposed on top of it. Because the
// QueryTimeout deadline is retained as a layer too, either ordering keeps both
// guarantees: a timeout configured before this call still bounds the query, and a
// timeout configured after it still observes Cancel. Releasing a timeout — here
// or in a later QueryTimeout — never cancels this layer, so the live context is
// never poisoned.
func (q *Query) WithCancellation() (core.Query, *QueryCanceler) {
	base := q.baseCtx
	if base == nil {
		base = context.Background()
	}
	ctx, cancel := context.WithCancel(base)
	q.cancelCtx = ctx
	q.applyContext()
	return q, &QueryCanceler{cancel: cancel}
}

// Cancel cancels the query execution
func (qc *QueryCanceler) Cancel() {
	if qc.cancel != nil {
		qc.cancel()
	}
}

// executeBatchWriteWithRetries executes batch write operations with automatic
// retry for unprocessed items.
//
// It returns the requests still unprocessed after the retry loop (nil when
// every request was written) together with their positions in writeRequests.
// Callers use those identities to attribute a terminal failure to the exact
// surviving requests instead of to the whole chunk. DynamoDB may accept part of
// a chunk and return only the remainder in UnprocessedItems, so the accepted
// requests must never be reported as failed and the failure count must never be
// derived from the input size.
//
// positions is nil when the surviving identities cannot be attributed (for
// example a custom executor that changes the request count during preparation);
// callers must then fall back to treating the whole chunk as failed.
func (q *Query) executeBatchWriteWithRetries(tableName string, writeRequests []types.WriteRequest, opts *BatchUpdateOptions) ([]types.WriteRequest, []int, error) {
	if len(writeRequests) == 0 {
		return nil, nil, nil
	}

	batchExecutor, ok := q.executor.(BatchWriteItemExecutor)
	if !ok {
		return writeRequests, allRequestPositions(len(writeRequests)), fmt.Errorf("executor does not support batch write operations")
	}

	preparedRequests, executeBatchWriteItem, err := q.prepareBatchWriteRetry(batchExecutor, writeRequests)
	if err != nil {
		return writeRequests, allRequestPositions(len(writeRequests)), err
	}

	// prepareBatchWriteRetry may clone or encrypt the requests. The concrete
	// executors preserve the caller's order one-to-one, so position i of the
	// prepared slice still identifies writeRequests[i]. When an executor changes
	// the request count the identities cannot be tracked positionally, so report
	// nil positions and let callers fall back to the whole chunk.
	identityTracked := len(preparedRequests) == len(writeRequests)

	remaining := preparedRequests
	var positions []int
	if identityTracked {
		positions = allRequestPositions(len(preparedRequests))
	}

	attempts := 0
	maxAttempts := 5 // Maximum number of attempts for unprocessed items

	for len(remaining) > 0 && attempts < maxAttempts {
		attempts++

		// Execute batch write
		result, err := executeBatchWriteItem(tableName, remaining)
		if err != nil {
			return remaining, positions, fmt.Errorf("batch write failed: %w", err)
		}
		if result == nil {
			return remaining, positions, fmt.Errorf("batch write executor returned nil result")
		}

		unprocessed := collectUnprocessedWriteRequests(result.UnprocessedItems)
		if len(unprocessed) == 0 {
			return nil, nil, nil
		}

		// Narrow the surviving requests and their positions onto the observed
		// UnprocessedItems subset. If any returned request cannot be matched the
		// identities are untrustworthy, so keep the whole current set.
		nextRemaining, nextPositions, attributed := selectUnprocessedRequests(remaining, positions, unprocessed)
		if !attributed {
			nextRemaining, nextPositions = remaining, positions
		}

		// Log or callback for unprocessed items
		notifyUnprocessedProgress(opts, len(writeRequests), len(nextRemaining))

		// Exponential backoff before retry
		if attempts < maxAttempts {
			backoffTime := time.Duration(attempts) * 100 * time.Millisecond
			if backoffTime > 2*time.Second {
				backoffTime = 2 * time.Second
			}
			time.Sleep(backoffTime)
		}

		remaining, positions = nextRemaining, nextPositions
	}

	if len(remaining) > 0 {
		return remaining, positions, fmt.Errorf("failed to process %d items after %d attempts", len(remaining), attempts)
	}

	return nil, nil, nil
}

func notifyUnprocessedProgress(opts *BatchUpdateOptions, total, remainingCount int) {
	if opts == nil || opts.ProgressCallback == nil {
		return
	}
	opts.ProgressCallback(total-remainingCount, total)
}

func collectUnprocessedWriteRequests(unprocessedItems map[string][]types.WriteRequest) []types.WriteRequest {
	var unprocessed []types.WriteRequest
	for _, items := range unprocessedItems {
		unprocessed = append(unprocessed, items...)
	}
	return unprocessed
}

func allRequestPositions(count int) []int {
	if count == 0 {
		return nil
	}
	positions := make([]int, count)
	for i := range positions {
		positions[i] = i
	}
	return positions
}

// selectUnprocessedRequests maps the requests DynamoDB reported as unprocessed
// back to their positions in sent. Each reported request is matched to an
// as-yet-unmatched sent request by exact equality; the boolean is false when any
// reported request cannot be attributed, in which case the caller must treat the
// whole sent set as unprocessed.
func selectUnprocessedRequests(sent []types.WriteRequest, sentPositions []int, unprocessed []types.WriteRequest) ([]types.WriteRequest, []int, bool) {
	used := make([]bool, len(sent))
	remaining := make([]types.WriteRequest, 0, len(unprocessed))
	positions := make([]int, 0, len(unprocessed))

	for _, request := range unprocessed {
		match := -1
		for i := range sent {
			if used[i] {
				continue
			}
			if reflect.DeepEqual(sent[i], request) {
				match = i
				break
			}
		}
		if match < 0 {
			return nil, nil, false
		}
		used[match] = true
		remaining = append(remaining, request)
		positions = append(positions, sentPositions[match])
	}

	return remaining, positions, true
}

type batchWriteItemFunc func(string, []types.WriteRequest) (*core.BatchWriteResult, error)

func (q *Query) prepareBatchWriteRetry(
	batchExecutor BatchWriteItemExecutor,
	writeRequests []types.WriteRequest,
) ([]types.WriteRequest, batchWriteItemFunc, error) {
	if preparedExecutor, ok := q.executor.(preparedBatchWriteItemExecutor); ok {
		preparedRequests, err := preparedExecutor.PrepareBatchWriteItems(writeRequests)
		if err != nil {
			return nil, nil, fmt.Errorf("batch write failed: %w", err)
		}
		return preparedRequests, preparedExecutor.ExecuteBatchWriteItemRaw, nil
	}

	return writeRequests, batchExecutor.ExecuteBatchWriteItem, nil
}

// BatchWrite performs mixed batch write operations (puts and deletes)
func (q *Query) BatchWrite(putItems []any, deleteKeys []any) error {
	return q.BatchWriteWithOptions(putItems, deleteKeys, DefaultBatchOptions())
}

// BatchWriteWithOptions performs mixed batch write operations with custom options
func (q *Query) BatchWriteWithOptions(putItems []any, deleteKeys []any, opts *BatchUpdateOptions) error {
	totalItems := len(putItems) + len(deleteKeys)
	if totalItems == 0 {
		return nil
	}
	if len(putItems) > 0 {
		if err := q.rejectWriteOnceMutation("batch put"); err != nil {
			return err
		}
		if err := q.rejectProtectedOverwrite("batch put"); err != nil {
			return err
		}
	}
	if len(deleteKeys) > 0 {
		if err := q.rejectWriteOnceMutation("batch delete"); err != nil {
			return err
		}
	}

	// Validate batch size
	if opts.MaxBatchSize <= 0 || opts.MaxBatchSize > 25 {
		opts.MaxBatchSize = 25
	}

	allRequests, marshaledPuts, err := q.buildBatchWriteRequests(putItems, deleteKeys, totalItems, opts)
	if err != nil {
		return err
	}

	// Split into batches
	batches := q.splitWriteRequests(allRequests, opts.MaxBatchSize)

	// Execute batches
	processed := 0
	for _, batch := range batches {
		remaining, _, err := q.executeBatchWriteWithRetries(q.metadata.TableName(), batch, opts)
		if err != nil {
			// Report only the requests still unprocessed after retry exhaustion;
			// requests DynamoDB already accepted are not failures.
			report := batch
			if len(remaining) > 0 {
				report = remaining
			}
			if handlerErr := handleBatchUpdateError(opts, report, err, err); handlerErr != nil {
				return handlerErr
			}
		}

		processed += len(batch)
		if opts.ProgressCallback != nil {
			opts.ProgressCallback(processed, totalItems)
		}
	}

	// Every value whose put was durable now holds the lifecycle values that put
	// stored, so writing it again carries them instead of resolving them again.
	q.recordBatchStoredTimestamps(marshaledPuts)

	return nil
}

func (q *Query) buildBatchWriteRequests(putItems []any, deleteKeys []any, capacity int, opts *BatchUpdateOptions) ([]types.WriteRequest, []marshaledPut, error) {
	allRequests := make([]types.WriteRequest, 0, capacity)
	marshaledPuts := make([]marshaledPut, 0, len(putItems))

	requests, puts, err := q.appendPutWriteRequests(allRequests, putItems, opts)
	if err != nil {
		return nil, nil, err
	}
	marshaledPuts = append(marshaledPuts, puts...)

	requests, err = q.appendDeleteWriteRequests(requests, deleteKeys, opts)
	if err != nil {
		return nil, nil, err
	}

	return requests, marshaledPuts, nil
}

// appendPutWriteRequests marshals each put item and resolves the creation time
// the item already stores, so a batch write sets an item's creation time once
// exactly as a single put does. The pairs it returns carry the model value
// beside the item it produced, for the write-back once the batch is durable.
func (q *Query) appendPutWriteRequests(requests []types.WriteRequest, putItems []any, opts *BatchUpdateOptions) ([]types.WriteRequest, []marshaledPut, error) {
	marshaledPuts := make([]marshaledPut, 0, len(putItems))
	for _, item := range putItems {
		itemAV, err := q.marshalItem(item)
		if err == nil {
			err = q.resolveStoredCreatedAt(item, itemAV)
		}
		if err != nil {
			if handlerErr := handleBatchUpdateError(opts, item, err, fmt.Errorf("failed to marshal item: %w", err)); handlerErr != nil {
				return nil, nil, handlerErr
			}
			continue
		}

		marshaledPuts = append(marshaledPuts, marshaledPut{model: item, item: itemAV})
		requests = append(requests, types.WriteRequest{
			PutRequest: &types.PutRequest{
				Item: itemAV,
			},
		})
	}

	return requests, marshaledPuts, nil
}

func (q *Query) appendDeleteWriteRequests(requests []types.WriteRequest, deleteKeys []any, opts *BatchUpdateOptions) ([]types.WriteRequest, error) {
	for _, key := range deleteKeys {
		keyAV, err := q.extractKeyAttributeValues(key)
		if err != nil {
			if handlerErr := handleBatchUpdateError(opts, key, err, fmt.Errorf("failed to extract key: %w", err)); handlerErr != nil {
				return nil, handlerErr
			}
			continue
		}

		requests = append(requests, types.WriteRequest{
			DeleteRequest: &types.DeleteRequest{
				Key: keyAV,
			},
		})
	}

	return requests, nil
}

func handleBatchUpdateError(opts *BatchUpdateOptions, subject any, originalErr error, fallback error) error {
	if opts != nil && opts.ErrorHandler != nil {
		return opts.ErrorHandler(subject, originalErr)
	}
	return fallback
}

// splitWriteRequests splits write requests into batches
func (q *Query) splitWriteRequests(requests []types.WriteRequest, batchSize int) [][]types.WriteRequest {
	if batchSize <= 0 || batchSize > 25 {
		batchSize = 25
	}

	var batches [][]types.WriteRequest
	for i := 0; i < len(requests); i += batchSize {
		end := i + batchSize
		if end > len(requests) {
			end = len(requests)
		}
		batches = append(batches, requests[i:end])
	}

	return batches
}
