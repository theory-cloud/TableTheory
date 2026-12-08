package isrcreation

import (
	"crypto/sha256"
	"encoding/hex"
	"strings"
)

// Canonical key derivation for the fleet-wide ISR creation accounting model.
//
// One accounting *scope* is the unit a capacity limit bounds. A scope is the
// tenant, the route pattern and the ISR policy version: the same triple a
// FaceTheory runtime uses to bound request variants, minus the per-instance
// component that made the previous bound process-local.
//
// One accounting *entry* is the unit a scope counts. Its identity is the ISR
// cache key, which already carries the param and query variant identity of the
// request (see docs/facetheory/isr-creation-accounting.md).
//
// Both derivations are byte-for-byte specified here and asserted identically by
// the Go, TypeScript and Python implementations against
// contract-tests/isr-creation/accounting.yml. Any change to these strings is a
// contract change: rows written under the old derivation stop being counted.
const (
	scopeCanonicalPrefix   = "isr-creation-scope:v1\n"
	variantCanonicalPrefix = "isr-creation-variant:v1\n"

	// BudgetPartitionPrefix prefixes every accounting scope partition key.
	BudgetPartitionPrefix = "ISRCREATE#"
	// BudgetSortKey is the sort key of the per-scope budget row.
	BudgetSortKey = "BUDGET"
	// EntrySortKeyPrefix prefixes every counted entry row within a scope.
	EntrySortKeyPrefix = "ENTRY#"
)

// Scope identifies the accounting scope a capacity limit bounds.
type Scope struct {
	// Tenant scopes the budget to one tenant. Required.
	Tenant string
	// Route is the route pattern the ISR entries belong to. Required.
	Route string
	// Policy is the ISR policy version. Required: bumping it is the supported
	// way to change a scope's capacity without reinterpreting existing rows.
	Policy string
}

// Validate reports whether the scope can be derived into a governed key.
func (s Scope) Validate() error {
	for _, field := range []struct {
		name  string
		value string
	}{
		{name: "tenant", value: s.Tenant},
		{name: "route", value: s.Route},
		{name: "policy", value: s.Policy},
	} {
		if err := validateKeyPart(field.name, field.value); err != nil {
			return err
		}
	}
	return nil
}

// Canonical returns the language-neutral scope string every runtime hashes.
func (s Scope) Canonical() (string, error) {
	if err := s.Validate(); err != nil {
		return "", err
	}
	var b strings.Builder
	b.WriteString(scopeCanonicalPrefix)
	b.WriteString("tenant=")
	b.WriteString(s.Tenant)
	b.WriteString("\n")
	b.WriteString("route=")
	b.WriteString(s.Route)
	b.WriteString("\n")
	b.WriteString("policy=")
	b.WriteString(s.Policy)
	b.WriteString("\n")
	return b.String(), nil
}

// Digest returns the lowercase hex SHA-256 of the canonical scope string.
func (s Scope) Digest() (string, error) {
	canonical, err := s.Canonical()
	if err != nil {
		return "", err
	}
	return digestHex(canonical), nil
}

// BudgetKey returns the partition and sort key of this scope's budget row.
func (s Scope) BudgetKey() (string, string, error) {
	digest, err := s.Digest()
	if err != nil {
		return "", "", err
	}
	return BudgetPartitionPrefix + digest, BudgetSortKey, nil
}

// BudgetPartitionKey returns only the scope partition key.
func (s Scope) BudgetPartitionKey() (string, error) {
	digest, err := s.Digest()
	if err != nil {
		return "", err
	}
	return BudgetPartitionPrefix + digest, nil
}

// VariantDigest returns the lowercase hex SHA-256 of the canonical variant
// string for one ISR cache key.
func VariantDigest(cacheKey string) (string, error) {
	if err := validateKeyPart("cacheKey", cacheKey); err != nil {
		return "", err
	}
	return digestHex(variantCanonical(cacheKey)), nil
}

// variantCanonical is the canonical variant string every runtime hashes.
func variantCanonical(cacheKey string) string {
	var b strings.Builder
	b.WriteString(variantCanonicalPrefix)
	b.WriteString("cache_key=")
	b.WriteString(cacheKey)
	b.WriteString("\n")
	return b.String()
}

// entrySortKey is digestHex(variantCanonical(cacheKey)) with the entry prefix. It
// exists for the store's model builders, which run only after the public entry
// points have validated the cache key, so key derivation there cannot fail.
func entrySortKey(cacheKey string) string {
	return EntrySortKeyPrefix + digestHex(variantCanonical(cacheKey))
}

// EntryKey returns the partition and sort key of one counted entry row.
func EntryKey(scope Scope, cacheKey string) (string, string, error) {
	partition, err := scope.BudgetPartitionKey()
	if err != nil {
		return "", "", err
	}
	variant, err := VariantDigest(cacheKey)
	if err != nil {
		return "", "", err
	}
	return partition, EntrySortKeyPrefix + variant, nil
}

func digestHex(value string) string {
	sum := sha256.Sum256([]byte(value))
	return hex.EncodeToString(sum[:])
}

// validateKeyPart rejects the values that would let one identity collide with
// another: an empty part, a line break (which would forge a canonical line) and
// a control character. '=' is allowed because the label never carries one, so
// the first '=' unambiguously separates label from value.
func validateKeyPart(name, value string) error {
	if value == "" {
		return invalidInput("isr creation %s is required", name)
	}
	for _, r := range value {
		if r == '\n' || r == '\r' {
			return invalidInput("isr creation %s must not contain a line break", name)
		}
		if r < 0x20 || r == 0x7f {
			return invalidInput("isr creation %s must not contain a control character", name)
		}
	}
	return nil
}
