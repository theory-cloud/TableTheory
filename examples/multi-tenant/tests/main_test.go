package tests

import (
	"fmt"
	"os"
	"testing"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/internal/testdb"
)

// TestMain deletes the tables this package created after every test has run.
//
// The deletion is owned: a table this package merely adopted - the local
// server's, another package's, or an earlier interrupted run's - is left where it
// is. A cleanup failure fails the run, because leaving tables behind is part of
// what this package promises not to do.
func TestMain(m *testing.M) {
	// This package's tables are its own: the namespace is declared before anything
	// provisions a table, so a parallel `go test ./...` cannot have another package
	// delete a table this one is using (S923-R0-1 / THE-3859).
	testdb.Scope("tests")

	code := m.Run()
	if err := testdb.DropOwned(); err != nil {
		_, _ = fmt.Fprintf(os.Stderr, "owned table cleanup: %v\n", err)
		if code == 0 {
			code = 1
		}
	}
	os.Exit(code)
}
