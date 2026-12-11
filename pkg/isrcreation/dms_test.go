package isrcreation_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/dms"
	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
)

// Table-bound carriers for the two accounting rows. They exist so the Go
// runtime's registered metadata can be compared with the language-neutral DMS
// fixture; consumers bind the same embedded rows to their own table name.
type IsrCreationBudget struct{ isrcreation.BudgetRow }

func (IsrCreationBudget) TableName() string { return isrCreationContractTable }

type IsrCreationEntry struct{ isrcreation.EntryRow }

func (IsrCreationEntry) TableName() string { return isrCreationContractTable }

const (
	isrCreationContractTable = "isr_creation_contract"
	isrCreationDMSFixture    = "contract-tests/dms/v0.2/models/isr-creation.yml"
)

// TestDMSFixtureMatchesGoModel pins the Go runtime against the DMS v0.2
// description of the accounting model. If a tag, attribute name, role or
// omit-empty decision changes in Go without the DMS fixture moving (or the
// other way round), this fails: the model is a contract, not a Go detail.
func TestDMSFixtureMatchesGoModel(t *testing.T) {
	data, err := os.ReadFile(filepath.FromSlash("../../" + isrCreationDMSFixture))
	require.NoError(t, err, "read DMS fixture")

	doc, err := dms.ParseDocument(data)
	require.NoError(t, err, "parse DMS fixture")

	cases := []struct {
		value any
		name  string
	}{
		{name: "IsrCreationBudget", value: IsrCreationBudget{}},
		{name: "IsrCreationEntry", value: IsrCreationEntry{}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			want, ok := dms.FindModel(doc, tc.name)
			require.True(t, ok, "DMS fixture must describe %s", tc.name)

			registry := model.NewRegistry()
			require.NoError(t, registry.Register(tc.value))
			meta, err := registry.GetMetadata(tc.value)
			require.NoError(t, err)

			got, err := dms.FromMetadata(meta)
			require.NoError(t, err)
			require.NoError(t, dms.AssertModelsEquivalent(got, *want, dms.CompareOptions{IgnoreTableName: true}))
		})
	}
}
