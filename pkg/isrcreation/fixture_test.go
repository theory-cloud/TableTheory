package isrcreation_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"

	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
)

// The shared fixture is the language-neutral statement of the accounting
// contract. This test is the Go column: it asserts every case in
// contract-tests/isr-creation/accounting.yml, and the TypeScript and Python
// suites assert the same file with their own implementation.
type accountingFixture struct {
	Schema     string `yaml:"schema"`
	Scope      fixtureScope
	KeyVectors []struct {
		Name               string        `yaml:"name"`
		Op                 string        `yaml:"op"`
		Scope              *fixtureScope `yaml:"scope"`
		CacheKey           string        `yaml:"cache_key"`
		Expect             string        `yaml:"expect"`
		ExpectPartition    string        `yaml:"expect_partition"`
		ExpectSort         string        `yaml:"expect_sort"`
		ExpectPartitionNot string        `yaml:"expect_partition_not"`
	} `yaml:"key_vectors"`
	RefusalCodes  []string `yaml:"refusal_codes"`
	DecisionCases []struct {
		Expect struct {
			FreshExposesLease *bool  `yaml:"fresh_exposes_lease"`
			CountsASlot       *bool  `yaml:"counts_a_slot"`
			Kind              string `yaml:"kind"`
			Code              string `yaml:"code"`
			TokenSource       string `yaml:"token_source"`
			ExistingToken     string `yaml:"existing_token"`
			FreshHTMLPointer  string `yaml:"fresh_html_pointer"`
			CreateBudget      bool   `yaml:"create_budget"`
			ServesFresh       bool   `yaml:"serves_fresh"`
		} `yaml:"expect"`
		Name          string     `yaml:"name"`
		OwnerID       string     `yaml:"owner_id"`
		Budget        fixtureRow `yaml:"budget"`
		Entry         fixtureRow `yaml:"entry"`
		Now           int64      `yaml:"now"`
		CapacityLimit int64      `yaml:"capacity_limit"`
		LeaseDuration int64      `yaml:"lease_duration_seconds"`
	} `yaml:"decision_cases"`
	ReapCases []struct {
		Name           string     `yaml:"name"`
		Row            fixtureRow `yaml:"row"`
		Now            int64      `yaml:"now"`
		ExpectReapable bool       `yaml:"expect_reapable"`
	} `yaml:"reap_cases"`
}

type fixtureScope struct {
	Tenant string `yaml:"tenant"`
	Route  string `yaml:"route"`
	Policy string `yaml:"policy"`
}

type fixtureRow struct {
	Present           *bool   `yaml:"present"`
	SchemaVersion     *string `yaml:"schema_version"`
	CreationState     string  `yaml:"creation_state"`
	OwnerID           string  `yaml:"owner_id"`
	LeaseToken        string  `yaml:"lease_token"`
	HTMLPointer       string  `yaml:"html_pointer"`
	CapacityLimit     int64   `yaml:"capacity_limit"`
	ActiveEntries     int64   `yaml:"active_entries"`
	LeaseExpiresAt    int64   `yaml:"lease_expires_at"`
	FreshUntil        int64   `yaml:"fresh_until"`
	GeneratedAt       int64   `yaml:"generated_at"`
	RevalidateSeconds int64   `yaml:"revalidate_seconds"`
}

const accountingFixturePath = "../../contract-tests/isr-creation/accounting.yml"

func loadAccountingFixture(t *testing.T) accountingFixture {
	t.Helper()
	raw, err := os.ReadFile(filepath.FromSlash(accountingFixturePath))
	require.NoError(t, err, "the shared ISR creation accounting fixture must be readable")
	var fixture accountingFixture
	require.NoError(t, yaml.Unmarshal(raw, &fixture))
	require.Equal(t, "isr_creation_accounting.v1", fixture.Schema)
	return fixture
}

func (s fixtureScope) scope() isrcreation.Scope {
	return isrcreation.Scope{Tenant: s.Tenant, Route: s.Route, Policy: s.Policy}
}

func TestSharedIsrCreationAccountingFixtureGoColumn(t *testing.T) {
	fixture := loadAccountingFixture(t)
	scope := fixture.Scope.scope()

	t.Run("key vectors", func(t *testing.T) {
		require.NotEmpty(t, fixture.KeyVectors)
		for _, vector := range fixture.KeyVectors {
			t.Run(vector.Name, func(t *testing.T) {
				active := scope
				if vector.Scope != nil {
					active = vector.Scope.scope()
				}
				switch vector.Op {
				case "scope_canonical":
					canonical, err := active.Canonical()
					require.NoError(t, err)
					assert.Equal(t, vector.Expect, canonical)
				case "scope_digest":
					digest, err := active.Digest()
					require.NoError(t, err)
					assert.Equal(t, vector.Expect, digest)
				case "budget_key":
					pk, sk, err := active.BudgetKey()
					require.NoError(t, err)
					if vector.ExpectPartitionNot != "" {
						assert.NotEqual(t, vector.ExpectPartitionNot, pk)
					}
					if vector.ExpectPartition != "" {
						assert.Equal(t, vector.ExpectPartition, pk)
					}
					if vector.ExpectSort != "" {
						assert.Equal(t, vector.ExpectSort, sk)
					}
				case "entry_key":
					pk, sk, err := isrcreation.EntryKey(active, vector.CacheKey)
					require.NoError(t, err)
					assert.Equal(t, vector.ExpectPartition, pk)
					assert.Equal(t, vector.ExpectSort, sk)
				default:
					t.Fatalf("unknown fixture op %q", vector.Op)
				}
			})
		}
	})

	t.Run("refusal codes", func(t *testing.T) {
		assert.Equal(t, fixture.RefusalCodes, isrcreation.RefusalCodes)
	})

	t.Run("decision cases", func(t *testing.T) {
		require.NotEmpty(t, fixture.DecisionCases)
		for _, testCase := range fixture.DecisionCases {
			t.Run(testCase.Name, func(t *testing.T) {
				owner := testCase.OwnerID
				if owner == "" {
					owner = "worker-a"
				}
				duration := testCase.LeaseDuration
				if duration == 0 {
					duration = 30
				}
				request := isrcreation.AcquireRequest{
					OwnerID:              owner,
					NowUnix:              testCase.Now,
					LeaseDurationSeconds: duration,
					CapacityLimit:        testCase.CapacityLimit,
				}
				snapshot := isrcreation.Snapshot{
					Budget: budgetFromFixture(testCase.Budget),
					Entry:  entryFromFixture(testCase.Entry),
				}

				decision, err := isrcreation.Decide(request, snapshot)
				if testCase.Expect.Kind == "error" {
					require.Error(t, err)
					assert.Equal(t, testCase.Expect.Code, isrcreation.ErrorCode(err))
					return
				}
				require.NoError(t, err)
				if testCase.Expect.Kind == isrcreation.KindRefuse {
					assert.True(t, decision.Refused())
				}
				assert.Equal(t, testCase.Expect.Kind, decision.Kind)
				assert.Equal(t, testCase.Expect.Code, decision.Code)
				if testCase.Expect.TokenSource != "" {
					assert.Equal(t, testCase.Expect.TokenSource, decision.TokenSource)
				}
				if testCase.Expect.ExistingToken != "" {
					assert.Equal(t, testCase.Expect.ExistingToken, decision.ExistingToken)
				}
				assert.Equal(t, testCase.Expect.CreateBudget, decision.CreateBudget)
				if testCase.Expect.ServesFresh {
					require.NotNil(t, decision.Fresh, "a fresh refusal carries the entry it serves")
					assert.Equal(t, testCase.Expect.FreshHTMLPointer, decision.Fresh.HTMLPointer)
				}
				if testCase.Expect.FreshExposesLease != nil {
					require.NotNil(t, decision.Fresh)
					assert.Equal(t, *testCase.Expect.FreshExposesLease, decision.Fresh.LeaseToken != "")
				}
			})
		}
	})

	t.Run("reap cases", func(t *testing.T) {
		require.NotEmpty(t, fixture.ReapCases)
		for _, testCase := range fixture.ReapCases {
			t.Run(testCase.Name, func(t *testing.T) {
				row := entryFromFixture(testCase.Row)
				assert.Equal(t, testCase.ExpectReapable, isrcreation.Reapable(row, testCase.Now))
			})
		}
	})
}

func budgetFromFixture(row fixtureRow) *isrcreation.BudgetRow {
	if row.Present != nil && !*row.Present {
		return nil
	}
	version := isrcreation.SchemaVersion
	if row.SchemaVersion != nil {
		version = *row.SchemaVersion
	}
	return &isrcreation.BudgetRow{
		SchemaVersion: version,
		CapacityLimit: row.CapacityLimit,
		ActiveEntries: row.ActiveEntries,
	}
}

func entryFromFixture(row fixtureRow) *isrcreation.EntryRow {
	if row.Present != nil && !*row.Present {
		return nil
	}
	if row.CreationState == "" {
		return nil
	}
	version := isrcreation.SchemaVersion
	if row.SchemaVersion != nil {
		version = *row.SchemaVersion
	}
	return &isrcreation.EntryRow{
		SchemaVersion:     version,
		CreationState:     row.CreationState,
		OwnerID:           row.OwnerID,
		LeaseToken:        row.LeaseToken,
		LeaseExpiresAt:    row.LeaseExpiresAt,
		FreshUntil:        row.FreshUntil,
		GeneratedAt:       row.GeneratedAt,
		RevalidateSeconds: row.RevalidateSeconds,
		HTMLPointer:       row.HTMLPointer,
	}
}
