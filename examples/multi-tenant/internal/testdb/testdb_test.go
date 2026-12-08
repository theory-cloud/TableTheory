package testdb

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// TestRequireNamespaceRefusesWithoutADeclaration pins the refusal that keeps a
// package from sharing another package's tables. It runs in a process that declares
// no namespace, which is why this package's tests declare none: the first call is
// the one that has to fail.
func TestRequireNamespaceRefusesWithoutADeclaration(t *testing.T) {
	if got := Namespace(); got != "" {
		t.Fatalf("this test process declared namespace %q, so the refusal cannot be observed", got)
	}

	err := requireNamespace()
	if err == nil {
		t.Fatal("requireNamespace accepted a process with no table namespace")
	}
	if !strings.Contains(err.Error(), "Scope") {
		t.Fatalf("the refusal does not say how to declare a namespace: %v", err)
	}
}

// TestDeletionRefusalCoversEveryUnaccountedTable pins the per-table check DropOwned
// makes. A table recorded under this process's namespace is deletable; anything else
// - no namespace, or another namespace - is refused, so a cleanup can never delete a
// table this process cannot account for.
func TestDeletionRefusalCoversEveryUnaccountedTable(t *testing.T) {
	tests := []struct {
		name      string
		created   string
		namespace string
		refused   bool
	}{
		{name: "this process's table", created: "cmd-local", namespace: "cmd-local"},
		{name: "another package's table", created: "cmd-lambda", namespace: "cmd-local", refused: true},
		{name: "a table with no namespace", created: "", namespace: "cmd-local", refused: true},
		{name: "a table that outlived its declaration", created: "cmd-local", namespace: "", refused: true},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			err := deletionRefusal(entry{handle: "Organizations", namespace: test.created}, test.namespace)
			if test.refused && err == nil {
				t.Fatal("the deletion was allowed")
			}
			if !test.refused && err != nil {
				t.Fatalf("the deletion was refused: %v", err)
			}
		})
	}
}

// TestEveryProvisioningPackageDeclaresItsOwnNamespace is the guard against the next
// package forgetting to declare one.
//
// Provision refuses to run without a namespace, so a package that forgets fails its
// own tests. This scan is the complement: it checks the tree, so the omission is
// visible before the suite runs, and it checks that no two packages declare the same
// namespace - which would restore exactly the shared identity the namespace removes.
func TestEveryProvisioningPackageDeclaresItsOwnNamespace(t *testing.T) {
	moduleRoot, err := filepath.Abs(filepath.Join("..", ".."))
	if err != nil {
		t.Fatalf("resolve the module root: %v", err)
	}

	// Built from two pieces so this file does not match its own scan.
	provisionCall := "testdb." + "Provision("
	scopeCall := regexp.MustCompile(`testdb\.Scope\("([^"]*)"\)`)

	// directory -> file name -> source
	sources := map[string]map[string]string{}
	err = filepath.WalkDir(moduleRoot, func(path string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if entry.IsDir() {
			if name := entry.Name(); name == "bin" || name == "node_modules" {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(path, ".go") {
			return nil
		}
		source, readErr := os.ReadFile(path)
		if readErr != nil {
			return readErr
		}
		directory := filepath.Dir(path)
		if sources[directory] == nil {
			sources[directory] = map[string]string{}
		}
		sources[directory][filepath.Base(path)] = string(source)
		return nil
	})
	if err != nil {
		t.Fatalf("scan the module: %v", err)
	}

	namespaceByPackage := map[string]string{}
	for directory, files := range sources {
		provisions := false
		namespace := ""
		for name, text := range files {
			if strings.Contains(text, provisionCall) {
				provisions = true
			}
			match := scopeCall.FindStringSubmatch(text)
			if match != nil && namespace == "" {
				// The declaration has to be inside TestMain. Declaring it from a test would
				// be too late: the first table may already be named.
				testMain := strings.Index(text, "func TestMain(")
				if testMain < 0 || strings.Index(text, match[0]) < testMain {
					t.Errorf("%s declares namespace %q outside TestMain, so a table may be named before it is declared",
						filepath.Join(relative(t, moduleRoot, directory), name), match[1])
					continue
				}
				namespace = match[1]
			}
		}
		if !provisions {
			continue
		}
		if namespace == "" {
			t.Errorf("%s provisions tables without declaring a namespace: call testdb.Scope(<package name>) from its TestMain",
				relative(t, moduleRoot, directory))
			continue
		}
		namespaceByPackage[relative(t, moduleRoot, directory)] = namespace
	}

	if len(namespaceByPackage) < 3 {
		t.Fatalf("only %d provisioning package(s) found; the scan is not looking where the suites are", len(namespaceByPackage))
	}

	owner := map[string]string{}
	for pkg, namespace := range namespaceByPackage {
		if previous, taken := owner[namespace]; taken {
			t.Errorf("packages %s and %s both declare namespace %q, so they would share tables", previous, pkg, namespace)
			continue
		}
		owner[namespace] = pkg
		if !regexp.MustCompile(`^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$`).MatchString(namespace) {
			t.Errorf("%s declares namespace %q, which is not a lowercase hyphenated name", pkg, namespace)
		}
	}
}

// relative is a readable path for a failure message.
func relative(t *testing.T, root string, path string) string {
	t.Helper()

	rel, err := filepath.Rel(root, path)
	if err != nil {
		return path
	}
	return rel
}
