package models

import (
	"testing"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/internal/tablenames"
)

// TestTableNamesAreTheExamplesContract pins every table name the example deploys.
//
// The names in models.go are spelled out because the framework derives a name from
// the type (the type name, pluralised) and a model may also declare its own. Both
// routes have to agree, or adding a method here would silently rename a table a
// deployment already holds. These are the derived names as they stood before the
// methods existed, so this test is the record of what must not change.
func TestTableNamesAreTheExamplesContract(t *testing.T) {
	expected := map[string]string{
		"Organization":    "Organizations",
		"User":            "Users",
		"Project":         "Projects",
		"Resource":        "Resources",
		"APIKey":          "APIKeies",
		"AuditLog":        "AuditLogs",
		"Invitation":      "Invitations",
		"UsageReport":     "UsageReports",
		"Session":         "Sessions",
		"Credential":      "Credentials",
		"RateLimitWindow": "RateLimitWindows",
	}

	named := map[string]string{
		"Organization":    Organization{}.TableName(),
		"User":            User{}.TableName(),
		"Project":         Project{}.TableName(),
		"Resource":        Resource{}.TableName(),
		"APIKey":          APIKey{}.TableName(),
		"AuditLog":        AuditLog{}.TableName(),
		"Invitation":      Invitation{}.TableName(),
		"UsageReport":     UsageReport{}.TableName(),
		"Session":         Session{}.TableName(),
		"Credential":      Credential{}.TableName(),
		"RateLimitWindow": RateLimitWindow{}.TableName(),
	}

	if got := tablenames.Current(); got != "" {
		t.Fatalf("this test process declared namespace %q before the un-namespaced names could be checked", got)
	}
	for model, want := range expected {
		if got := named[model]; got != want {
			t.Errorf("%s.TableName() = %q, want the deployed name %q", model, got, want)
		}
	}
}

// TestTableNamesCarryTheProcessNamespace is the other half: the same names, prefixed
// by the namespace a test package declared. It declares one for this process, so it
// runs after the un-namespaced check above and is the only test in this package that
// depends on the declaration.
func TestTableNamesCarryTheProcessNamespace(t *testing.T) {
	if err := tablenames.Set("models-test"); err != nil {
		t.Fatalf("declare the namespace: %v", err)
	}

	if got := (Organization{}).TableName(); got != "models-test-Organizations" {
		t.Fatalf("Organization.TableName() = %q, want models-test-Organizations", got)
	}
	if got := (APIKey{}).TableName(); got != "models-test-APIKeies" {
		t.Fatalf("APIKey.TableName() = %q, want models-test-APIKeies", got)
	}
}
