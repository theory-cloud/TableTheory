package schema

import (
	"testing"

	"github.com/stretchr/testify/require"
)

// A create this call performed is the only case that confers ownership. The
// waiter's DescribeTable confirms the table became active, so the identity is
// reported as created and CreateTable keeps returning nil for the same case.
func TestManager_CreateTableWithOwnership_ReportsCreatedTable(t *testing.T) {
	httpClient := newCapturingHTTPClient(map[string]string{
		"DynamoDB_20120810.DescribeTable": `{"Table":{"TableName":"tbl","TableStatus":"ACTIVE"}}`,
	})

	mgr := newTestManager(t, httpClient)
	require.NoError(t, mgr.registry.Register(&cov6ManagerModel{}))

	creation, err := mgr.CreateTableWithOwnership(&cov6ManagerModel{})
	require.NoError(t, err)
	require.Equal(t, "tbl", creation.TableName)
	require.True(t, creation.Created, "a create this call performed must be reported as created")
}

// The pre-existing case is the whole point of the method: the service's typed
// ResourceInUseException says the table pre-dates this call, and the identity
// must stay uncreated even though the call returns a nil error. Reading
// ownership off that nil error is what let an integration lane claim a foreign
// table and delete it on cleanup.
func TestManager_CreateTableWithOwnership_ReportsExistingTable(t *testing.T) {
	httpClient := newCapturingHTTPClient(nil)
	httpClient.SetResponseSequence("DynamoDB_20120810.CreateTable", []stubbedResponse{
		stubbedAWSError("ResourceInUseException", "Cannot create preexisting table"),
	})

	mgr := newTestManager(t, httpClient)
	require.NoError(t, mgr.registry.Register(&cov6ManagerModel{}))

	creation, err := mgr.CreateTableWithOwnership(&cov6ManagerModel{})
	require.NoError(t, err, "an existing table stays a no-op, not an error")
	require.Equal(t, "tbl", creation.TableName)
	require.False(t, creation.Created, "a table that already existed is not created by this call")
}

// CreateTable is unchanged for every existing caller: the existing-table case
// still returns nil, and the identity its new form computes is simply dropped.
func TestManager_CreateTable_StillReturnsNilForExistingTable(t *testing.T) {
	httpClient := newCapturingHTTPClient(nil)
	httpClient.SetResponseSequence("DynamoDB_20120810.CreateTable", []stubbedResponse{
		stubbedAWSError("ResourceInUseException", "Cannot create preexisting table"),
	})

	mgr := newTestManager(t, httpClient)
	require.NoError(t, mgr.registry.Register(&cov6ManagerModel{}))

	require.NoError(t, mgr.CreateTable(&cov6ManagerModel{}))
}

// A create the service refused for any other reason confers nothing and is
// still an error: the identity is empty so no caller can mistake a failed
// create for ownership.
func TestManager_CreateTableWithOwnership_FailedCreateConfersNothing(t *testing.T) {
	httpClient := newCapturingHTTPClient(nil)
	httpClient.SetResponseSequence("DynamoDB_20120810.CreateTable", []stubbedResponse{
		stubbedAWSError("ValidationException", "boom"),
	})

	mgr := newTestManager(t, httpClient)
	require.NoError(t, mgr.registry.Register(&cov6ManagerModel{}))

	creation, err := mgr.CreateTableWithOwnership(&cov6ManagerModel{})
	require.ErrorContains(t, err, "failed to create table")
	require.Empty(t, creation, "a failed create must not report an ownership claim")
}

// A create the service accepted but the waiter never confirmed is ambiguous,
// and ambiguity fails closed: no identity, and the caller does not own the
// table it may well have created. The next observer resolves it by describing
// the table rather than assuming the create landed.
func TestManager_CreateTableWithOwnership_UnconfirmedCreateIsNotOwned(t *testing.T) {
	httpClient := newCapturingHTTPClient(nil)
	// The waiter asks the service whether the table it just created became
	// active. A refusal that is not "keep waiting" ends the wait without a
	// confirmation, which is the ambiguous outcome.
	httpClient.SetResponseSequence("DynamoDB_20120810.DescribeTable", []stubbedResponse{
		stubbedAWSError("ValidationException", "describe refused"),
	})

	mgr := newTestManager(t, httpClient)
	require.NoError(t, mgr.registry.Register(&cov6ManagerModel{}))

	creation, err := mgr.CreateTableWithOwnership(&cov6ManagerModel{})
	require.Error(t, err)
	require.Empty(t, creation, "an unconfirmed create confers no ownership")
}
