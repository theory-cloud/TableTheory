// Package testdb provisions the DynamoDB tables a multi-tenant example test
// needs, and removes exactly the tables that test created.
//
// The example's suites all talk to the same loopback DynamoDB Local, and they
// share table names because the models are the example's own. Two rules follow,
// and this package exists so both are enforced in one place instead of in every
// fixture:
//
//   - A table is deleted only if this run created it. The framework reports that
//     identity (core.TableOwnershipReporter); a table that already existed -
//     created by the local server a developer left running, by another suite, or
//     by an earlier interrupted run - is used and never deleted. Ownership that
//     cannot be established fails closed: the table is left alone.
//   - The deletion runs once at the end of a package's run, from TestMain, not
//     between tests. That keeps the cost to one create/delete cycle per package
//     and means a failing test still cleans up.
//
// Because packages share table names and delete the tables they created, the
// packages of this module must run one at a time (`go test -p 1 ./...`). Two
// packages running in parallel would have one delete a table the other is still
// using. The module's Makefile and the repository's example-integration lane
// both pass -p 1 for that reason.
package testdb

import (
	"errors"
	"fmt"
	"sync"
	"testing"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
)

// owned records, process-wide, the tables this run created and therefore may
// delete at the end of it.
var owned struct {
	mu      sync.Mutex
	entries []entry
}

type entry struct {
	db     core.ExtendedDB
	model  any
	handle string
}

// Provision makes every model's table ready on db, recording the ones this call
// created so DropOwned can remove them when the package finishes.
//
// A table that already exists is adopted for the test and never deleted, and a
// handle that cannot report create ownership owns nothing: both are the
// fail-closed answer, because guessing wrong means deleting a table that belongs
// to somebody else.
func Provision(t testing.TB, db core.ExtendedDB, models ...any) {
	t.Helper()

	reporter, reports := db.(core.TableOwnershipReporter)
	if !reports {
		t.Logf("this handle reports no create ownership: its tables are used and never deleted")
	}

	for _, model := range models {
		if !reports {
			if err := db.EnsureTable(model); err != nil && !isInUseError(err) {
				t.Fatalf("prepare table for %T: %v", model, err)
			}
			continue
		}

		creation, err := reporter.CreateTableWithOwnership(model)
		if err != nil {
			t.Fatalf("create table for %T: %v", model, err)
		}
		if !creation.Created {
			t.Logf("table %s already existed: adopting it for this run and never deleting it", creation.TableName)
			continue
		}
		record(db, model, creation.TableName)
	}
}

// record remembers one table this run created.
func record(db core.ExtendedDB, model any, handle string) {
	owned.mu.Lock()
	defer owned.mu.Unlock()

	owned.entries = append(owned.entries, entry{db: db, model: model, handle: handle})
}

// DropOwned deletes the tables this run created, and returns an error when any
// of those deletions did not complete. It is called from a package's TestMain
// after m.Run(), so a failing test still cleans up after itself.
func DropOwned() error {
	owned.mu.Lock()
	entries := owned.entries
	owned.entries = nil
	owned.mu.Unlock()

	var failures []error
	for _, created := range entries {
		if err := created.db.DeleteTable(created.model); err != nil && !isNotFoundError(err) {
			failures = append(failures, fmt.Errorf("delete table %s: %w", created.handle, err))
		}
	}
	return errors.Join(failures...)
}

// isInUseError reports whether the service said the table already exists. This is
// the typed service error, never a substring: a message is not a contract.
func isInUseError(err error) bool {
	var inUse *types.ResourceInUseException
	return errors.As(err, &inUse)
}

// isNotFoundError reports whether the service said the table is absent, which is
// the state a delete asked for.
func isNotFoundError(err error) bool {
	var notFound *types.ResourceNotFoundException
	return errors.As(err, &notFound)
}
