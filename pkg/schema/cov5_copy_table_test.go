package schema

import (
	"context"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestManager_copyTable_RefusesExistingTarget_COV5(t *testing.T) {
	httpClient := newCapturingHTTPClient(map[string]string{
		"DynamoDB_20120810.DescribeTable": `{"Table":{"TableName":"backup","TableStatus":"ACTIVE","BillingModeSummary":{"BillingMode":"PAY_PER_REQUEST"}}}`,
	})

	mgr := newTestManager(t, httpClient)
	require.ErrorContains(t, mgr.copyTable(context.Background(), "source", "backup"), "refusing to delete")
	require.Equal(t, 0, countRequestsByTarget(httpClient.Requests(), "DynamoDB_20120810.DeleteTable"))
}

func TestManager_copyTable_RefusesSourceAsTarget_COV5(t *testing.T) {
	httpClient := newCapturingHTTPClient(nil)

	mgr := newTestManager(t, httpClient)
	require.ErrorContains(t, mgr.copyTable(context.Background(), "source", "source"), "must differ")
	require.Equal(t, 0, countRequestsByTarget(httpClient.Requests(), "DynamoDB_20120810.DeleteTable"))
}

func TestManager_createBackup_RefusesSourceAsBackupName_COV5(t *testing.T) {
	httpClient := newCapturingHTTPClient(nil)

	mgr := newTestManager(t, httpClient)
	require.ErrorContains(t, mgr.createBackup(context.Background(), "source", "source"), "must differ")
	require.Empty(t, httpClient.Requests())
}

// Scan row 08 (commit-level `pkg/schema/automigrate.go`): the table-copy fallback
// used to accept the source table as its destination and delete any pre-existing
// target table. The guard was fixed at 6a255567 and is pinned at the helper level;
// this pins it at the public option entrypoint, because the ordering is what makes
// the guard effective — it must run before any create/describe/copy work.
func TestReproROW08AutomigrateRefusesDestructiveBackupNames(t *testing.T) {
	httpClient := newCapturingHTTPClient(map[string]string{
		"DynamoDB_20120810.DescribeTable": `{"Table":{"TableName":"backup","TableStatus":"ACTIVE","BillingModeSummary":{"BillingMode":"PAY_PER_REQUEST"}}}`,
	})
	mgr := newTestManager(t, httpClient)

	err := mgr.AutoMigrateWithOptions(
		&autoMigrateRefusalModel{},
		WithBackupTable("auto_migrate_refusal"),
		WithDataCopy(false),
	)
	require.Error(t, err)
	require.Contains(t, err.Error(), "must differ from source table",
		"a backup named after the source table must be refused before any work")
	require.Equal(t, 0, countRequestsByTarget(httpClient.Requests(), "DynamoDB_20120810.DeleteTable"))

	// The other half — a pre-existing destination that the copy fallback would
	// have replaced — is pinned at the helper by
	// TestManager_copyTable_RefusesExistingTarget_COV5, because reaching it through
	// the option path requires the managed backup to fail first.
}

type autoMigrateRefusalModel struct {
	PK string `theorydb:"pk,attr:PK" json:"PK"`
}

func (autoMigrateRefusalModel) TableName() string { return "auto_migrate_refusal" }
