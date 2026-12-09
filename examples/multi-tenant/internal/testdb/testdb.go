// Package testdb provisions the DynamoDB tables a multi-tenant example test
// needs, and removes exactly the tables that test created.
//
// The example's suites all talk to the same loopback DynamoDB Local. Three rules
// follow, and this package exists so all three are enforced in one place instead
// of in every fixture:
//
//   - A table is deleted only if this run created it. The framework reports that
//     identity (core.TableOwnershipReporter); a table that already existed -
//     created by the local server a developer left running, by another package, or
//     by an earlier interrupted run - is used and never deleted. Ownership that
//     cannot be established fails closed: the table is left alone.
//   - A package declares its own table namespace before it provisions anything
//     (Scope, from TestMain). Every table it creates is then named for that
//     package, so no other package can be using it and no parallelism setting can
//     make one package delete another's table. A package that provisions without
//     declaring a namespace fails instead of guessing (S923-R0-1 / THE-3859).
//   - The deletion runs once at the end of a package's run, from TestMain, not
//     between tests. That keeps the cost to one create/delete cycle per package
//     and means a failing test still cleans up.
//
// Ownership and namespace are separate guarantees and both are needed: the
// namespace says the table is this package's, and the create identity says this
// *run* made it. The module's Makefile and the repository's example-integration
// lane still run `go test -p 1 ./...`, which is the cheapest scheduling for a
// shared local backend; the namespaces mean a bare `go test ./...` is safe too.
package testdb

import (
	"errors"
	"fmt"
	"sync"
	"testing"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/internal/tablenames"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
)

// owned records, process-wide, the tables this run created and therefore may
// delete at the end of it.
var owned struct {
	mu      sync.Mutex
	entries []entry
}

type entry struct {
	db        core.ExtendedDB
	model     any
	handle    string
	namespace string
}

// Scope declares this package's table namespace.
//
// It is called once, from the package's TestMain, before any test runs: the
// namespace has to be in place before the first table is named, and it cannot
// change afterwards. The name is the package's own (for example "cmd-local"), so
// every table the package creates is distinct from every other package's.
//
// A declaration that cannot be made panics rather than returning an error: it
// happens in TestMain, before any test, and continuing would run the whole suite
// against another package's tables.
func Scope(namespace string) {
	if err := tablenames.Set(namespace); err != nil {
		panic(fmt.Sprintf("testdb: %v", err))
	}
}

// Namespace is the namespace this process declared, or "" when it declared none.
func Namespace() string {
	return tablenames.Current()
}

// errNoNamespace is the refusal Provision and DropOwned share: without a declared
// namespace this package would use the example's single shared table set.
var errNoNamespace = errors.New(
	"no table namespace is declared, so this package would share the example's table names with every other package; declare one in TestMain with testdb.Scope(<package name>)")

// requireNamespace is the check Provision and DropOwned make before they touch a
// table. It is a function of its own so the refusal can be tested without failing a
// test on purpose.
func requireNamespace() error {
	if Namespace() == "" {
		return errNoNamespace
	}
	return nil
}

// Provision makes every model's table ready on db, recording the ones this call
// created so DropOwned can remove them when the package finishes.
//
// A table that already exists is adopted for the test and never deleted, and a
// handle that cannot report create ownership owns nothing: both are the
// fail-closed answer, because guessing wrong means deleting a table that belongs
// to somebody else.
//
// Provision refuses to run without a declared namespace. Without one, the models
// would name the example's one shared table set, and a parallel `go test ./...`
// could have this package delete a table another package was still using - the
// failure this guard exists to make impossible.
func Provision(t testing.TB, db core.ExtendedDB, models ...any) {
	t.Helper()

	if err := requireNamespace(); err != nil {
		t.Fatalf("testdb: %v", err)
	}
	namespace := Namespace()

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
		record(db, model, creation.TableName, namespace)
	}
}

// record remembers one table this run created, under the namespace it was created
// in.
func record(db core.ExtendedDB, model any, handle string, namespace string) {
	owned.mu.Lock()
	defer owned.mu.Unlock()

	owned.entries = append(owned.entries, entry{db: db, model: model, handle: handle, namespace: namespace})
}

// DropOwned deletes the tables this run created, and returns an error when any
// of those deletions did not complete. It is called from a package's TestMain
// after m.Run(), so a failing test still cleans up after itself.
//
// A recorded table whose namespace is not this process's namespace is not deleted:
// it was created under a declaration that no longer holds, so deleting it would be
// deleting a table this process cannot account for.
func DropOwned() error {
	owned.mu.Lock()
	entries := owned.entries
	owned.entries = nil
	owned.mu.Unlock()

	namespace := Namespace()
	if namespace == "" && len(entries) > 0 {
		return errNoNamespace
	}

	var failures []error
	for _, created := range entries {
		if err := deletionRefusal(created, namespace); err != nil {
			failures = append(failures, err)
			continue
		}
		if err := created.db.DeleteTable(created.model); err != nil && !isNotFoundError(err) {
			failures = append(failures, fmt.Errorf("delete table %s: %w", created.handle, err))
		}
	}
	return errors.Join(failures...)
}

// deletionRefusal is the per-table check DropOwned makes before it deletes anything:
// the table must have been created under the namespace this process holds now.
//
// A recorded table with no namespace, or with a namespace this process no longer
// holds, cannot be accounted for, so it is not deleted and the run reports the
// refusal instead.
func deletionRefusal(created entry, namespace string) error {
	if created.namespace == "" || created.namespace != namespace {
		return fmt.Errorf(
			"refuse to delete table %s: it was created under namespace %q but this process is %q",
			created.handle, created.namespace, namespace)
	}
	return nil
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
