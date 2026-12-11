package isrcreation_test

import (
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
)

// The derivation vectors below are the language-neutral key contract: the same
// inputs must produce the same bytes in Go, TypeScript and Python, because a
// scope digest that differs between runtimes is a budget that differs between
// runtimes - which is exactly the fleet-wide bound this model exists to provide.
//
// contract-tests/isr-creation/accounting.yml carries the same vectors and every
// runtime asserts them.
func TestScopeAndVariantDerivation(t *testing.T) {
	scope := isrcreation.Scope{Tenant: "acme", Route: "/products/{slug}", Policy: "isr-policy-v1"}

	canonical, err := scope.Canonical()
	require.NoError(t, err)
	assert.Equal(t,
		"isr-creation-scope:v1\ntenant=acme\nroute=/products/{slug}\npolicy=isr-policy-v1\n",
		canonical, "the canonical scope string is the shared contract")

	digest, err := scope.Digest()
	require.NoError(t, err)
	assert.Equal(t, "39bd2d9b61cf7daf1d85b5599bf97a7decd032bb6fa52de81d7d464ed51a9564", digest)

	pk, sk, err := scope.BudgetKey()
	require.NoError(t, err)
	assert.Equal(t, "ISRCREATE#39bd2d9b61cf7daf1d85b5599bf97a7decd032bb6fa52de81d7d464ed51a9564", pk)
	assert.Equal(t, "BUDGET", sk)

	variant, err := isrcreation.VariantDigest("/products/red-shoes?color=red")
	require.NoError(t, err)
	assert.Equal(t, "4304f95873637eb70fb5d4835fd170f1f28f09d1357432ee8410f14216cf7fbb", variant)

	entryPK, entrySK, err := isrcreation.EntryKey(scope, "/products/red-shoes?color=red")
	require.NoError(t, err)
	assert.Equal(t, pk, entryPK, "an entry lives in its scope's partition")
	assert.Equal(t, "ENTRY#4304f95873637eb70fb5d4835fd170f1f28f09d1357432ee8410f14216cf7fbb", entrySK)
}

func TestQueryVariantChangesTheEntryIdentity(t *testing.T) {
	scope := isrcreation.Scope{Tenant: "acme", Route: "/products/{slug}", Policy: "isr-policy-v1"}

	_, redSK, err := isrcreation.EntryKey(scope, "/products/red-shoes?color=red")
	require.NoError(t, err)
	_, blueSK, err := isrcreation.EntryKey(scope, "/products/red-shoes?color=blue")
	require.NoError(t, err)

	assert.NotEqual(t, redSK, blueSK, "two query variants are two counted entries")
	assert.Equal(t,
		"ENTRY#cf087ddedf8dae453db408f64f7f2b0b3776992079ecf87f4eea38e35ae3bf92",
		blueSK)
}

func TestEveryScopePartChangesTheBudgetIdentity(t *testing.T) {
	base := isrcreation.Scope{Tenant: "acme", Route: "/products/{slug}", Policy: "isr-policy-v1"}
	basePK, _, err := base.BudgetKey()
	require.NoError(t, err)

	for name, scope := range map[string]isrcreation.Scope{
		"tenant": {Tenant: "globex", Route: base.Route, Policy: base.Policy},
		"route":  {Tenant: base.Tenant, Route: "/products/{slug}/reviews", Policy: base.Policy},
		"policy": {Tenant: base.Tenant, Route: base.Route, Policy: "isr-policy-v2"},
	} {
		t.Run(name, func(t *testing.T) {
			pk, _, err := scope.BudgetKey()
			require.NoError(t, err)
			assert.NotEqual(t, basePK, pk, "a different %s is a different fleet-wide budget", name)
		})
	}
}

func TestKeyDerivationRejectsForgedIdentity(t *testing.T) {
	cases := map[string]isrcreation.Scope{
		"missing tenant":  {Route: "/r", Policy: "p"},
		"missing route":   {Tenant: "t", Policy: "p"},
		"missing policy":  {Tenant: "t", Route: "/r"},
		"line break":      {Tenant: "te\nnant", Route: "/r", Policy: "p"},
		"carriage return": {Tenant: "te\rnant", Route: "/r", Policy: "p"},
		"control":         {Tenant: "te\x01nant", Route: "/r", Policy: "p"},
	}
	for name, scope := range cases {
		t.Run(name, func(t *testing.T) {
			_, _, err := scope.BudgetKey()
			require.Error(t, err)
			var refused *isrcreation.Error
			require.ErrorAs(t, err, &refused)
			assert.Equal(t, isrcreation.CodeInvalidRequest, refused.Code,
				"a forged identity is an invalid request, got %v", err)
		})
	}

	_, err := isrcreation.VariantDigest("")
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeInvalidRequest, isrcreation.ErrorCode(err))

	_, err = isrcreation.VariantDigest("cache\nkey")
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeInvalidRequest, isrcreation.ErrorCode(err))
}
