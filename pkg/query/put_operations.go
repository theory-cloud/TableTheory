package query

import (
	"errors"
	"fmt"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// Create creates a new item and fails if its partition key already exists.
// Use CreateOrUpdate when intentional overwrite/upsert semantics are required.
func (q *Query) Create() error {
	if err := q.checkBuilderError(); err != nil {
		return err
	}
	// Marshal the model to AttributeValues
	item, err := q.marshalItem(q.model)
	if err != nil {
		return fmt.Errorf("failed to marshal item: %w", err)
	}

	// A write that carries no creation time asks the item for the one it
	// stores, so the creation time is set once even when the value being
	// written did not come from this runtime.
	if resolveErr := q.resolveStoredCreatedAt(q.model, item); resolveErr != nil {
		return resolveErr
	}

	// Build PutItem request
	compiled := &core.CompiledQuery{
		Operation: "PutItem",
		TableName: q.metadata.TableName(),
	}

	conditionBuilder := q.newBuilder()
	if defaultErr := q.addDefaultCondition(conditionBuilder); defaultErr != nil {
		return defaultErr
	}

	conditionExpr, names, values, err := q.buildConditionExpression(conditionBuilder, false, false, false)
	if err != nil {
		return err
	}
	if conditionExpr != "" {
		compiled.ConditionExpression = conditionExpr
	}
	if len(names) > 0 {
		compiled.ExpressionAttributeNames = names
	}
	if len(values) > 0 {
		compiled.ExpressionAttributeValues = values
	}

	// Execute through a specialized PutItem executor
	if putExecutor, ok := q.executor.(PutItemExecutor); ok {
		if err := putExecutor.ExecutePutItem(compiled, item); err != nil {
			if errors.Is(err, theorydbErrors.ErrConditionFailed) {
				return fmt.Errorf("%w: item with the same key already exists", theorydbErrors.ErrConditionFailed)
			}
			return err
		}
		q.applyTimestampsFromItem(item)
		return nil
	}

	// Fallback: return error if executor doesn't support PutItem
	return fmt.Errorf("executor does not support PutItem operation")
}

// CreateOrUpdate creates a new item or updates an existing one (upsert)
func (q *Query) CreateOrUpdate() error {
	if err := q.checkBuilderError(); err != nil {
		return err
	}
	if err := q.rejectWriteOnceMutation("upsert"); err != nil {
		return err
	}
	if err := q.rejectProtectedOverwrite("upsert"); err != nil {
		return err
	}
	item, err := q.marshalItem(q.model)
	if err != nil {
		return fmt.Errorf("failed to marshal item: %w", err)
	}

	// The same resolution as Create: the write, not the value, decides whether
	// this put is the item's creation.
	if resolveErr := q.resolveStoredCreatedAt(q.model, item); resolveErr != nil {
		return resolveErr
	}

	// Compile the query for PutItem (without condition expression)
	compiled := &core.CompiledQuery{
		Operation: "PutItem",
		TableName: q.metadata.TableName(),
	}

	// Execute through a specialized PutItem executor
	if putExecutor, ok := q.executor.(PutItemExecutor); ok {
		if err := putExecutor.ExecutePutItem(compiled, item); err != nil {
			return err
		}
		q.applyTimestampsFromItem(item)
		return nil
	}

	// Fallback: return error if executor doesn't support PutItem
	return fmt.Errorf("executor does not support PutItem operation")
}
