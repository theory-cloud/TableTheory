// Package tablenames gives the example's tables a per-process namespace.
//
// The multi-tenant example's packages share one loopback DynamoDB Local and one
// table set: models.Organization is the same table name in every package. Each
// package provisions the tables it needs and deletes exactly the tables it created
// when it finishes, so a package that adopts a table another package is still using
// is safe - it never deletes an adopted table - but the package that *created* the
// table would still delete it out from under its peer. Two packages running at once
// could therefore cross-delete, which is exactly what a bare `go test ./...` does
// because it runs packages in parallel (S923-R0-1 / THE-3859).
//
// A namespace removes the shared identity rather than the cleanup: a package
// declares one, once, from its TestMain before anything provisions a table, and
// every table name that process uses carries it. Two packages then create and
// delete different tables, so no parallelism setting can make one delete another's
// table. The declaration is process-local: the example's local server and its
// Lambda entrypoint never declare one, so the tables the example deploys are named
// exactly as they were.
//
// Nothing here weakens ownership. A table is still deleted only when this run
// created it (internal/testdb tracks that through the framework's create identity);
// the namespace only guarantees that no other package can be using the table this
// run created.
package tablenames

import (
	"fmt"
	"regexp"
	"sync"
)

// pattern is the shape a namespace may take.
//
// Table names are part of the example's contract, so a namespace may not contain a
// character that changes what a name means: no '.', '#', ':' or whitespace, and no
// leading or trailing separator.
var pattern = regexp.MustCompile(`^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$`)

var (
	mu        sync.RWMutex
	namespace string
)

// Set declares this process's table namespace.
//
// It is called once, from a test package's TestMain, before any table is
// provisioned. Declaring a namespace twice with different values is an error rather
// than a silent overwrite: tables already created under the first namespace would be
// orphaned, and their cleanup would no longer describe them.
func Set(name string) error {
	if !pattern.MatchString(name) {
		return fmt.Errorf("table namespace %q is not a lowercase hyphenated name", name)
	}

	mu.Lock()
	defer mu.Unlock()

	switch namespace {
	case "":
		namespace = name
		return nil
	case name:
		return nil
	default:
		return fmt.Errorf("table namespace is already declared as %q, so it cannot become %q", namespace, name)
	}
}

// Current is the namespace this process declared, or "" when it declared none.
func Current() string {
	mu.RLock()
	defer mu.RUnlock()

	return namespace
}

// Apply names a table.
//
// Without a declared namespace the name is unchanged, which is what the example's
// own server and Lambda entrypoint get. With one, the table is named
// "<namespace>-<base>", so a test package's tables are its own.
func Apply(base string) string {
	current := Current()
	if current == "" {
		return base
	}

	return current + "-" + base
}
