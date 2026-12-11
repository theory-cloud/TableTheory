package tablenames

import "testing"

// TestApplyWithoutANamespace pins the production answer: a process that declares no
// namespace - the example's local server, its Lambda entrypoint - names its tables
// exactly as the models say.
func TestApplyWithoutANamespace(t *testing.T) {
	if got := Current(); got != "" {
		t.Fatalf("this test process declared namespace %q before any test asked for one", got)
	}
	if got := Apply("Organizations"); got != "Organizations" {
		t.Fatalf("Apply(\"Organizations\") = %q, want the unchanged name", got)
	}
}

// TestSetNamesAndIsFinal covers the declaration itself. It runs in one test so the
// process-wide state is declared and then observed in order: the namespace cannot be
// redeclared, which is what stops a package from orphaning the tables it already
// created.
func TestSetNamesAndIsFinal(t *testing.T) {
	for _, hostile := range []string{"", "Tests", "with space", "-leading", "trailing-", "dot.ted", "a--b"} {
		if err := Set(hostile); err == nil {
			t.Fatalf("Set(%q) accepted a namespace that is not a lowercase hyphenated name", hostile)
		}
		if got := Current(); got != "" {
			t.Fatalf("Set(%q) left the namespace as %q after refusing it", hostile, got)
		}
	}

	if err := Set("cmd-local"); err != nil {
		t.Fatalf("Set(\"cmd-local\") = %v, want nil", err)
	}
	if got := Current(); got != "cmd-local" {
		t.Fatalf("Current() = %q, want cmd-local", got)
	}
	if got := Apply("Organizations"); got != "cmd-local-Organizations" {
		t.Fatalf("Apply(\"Organizations\") = %q, want cmd-local-Organizations", got)
	}

	// Repeating the same namespace is idempotent; changing it is refused, because the
	// tables created under the first namespace would be orphaned.
	if err := Set("cmd-local"); err != nil {
		t.Fatalf("Set with the same name = %v, want nil", err)
	}
	if err := Set("cmd-lambda"); err == nil {
		t.Fatal("Set accepted a second, different namespace")
	}
	if got := Current(); got != "cmd-local" {
		t.Fatalf("Current() = %q after a refused redeclaration, want cmd-local", got)
	}
}
