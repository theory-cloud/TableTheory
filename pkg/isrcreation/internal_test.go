package isrcreation

import (
	"errors"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// refusal builds the sentinel-backed error for every documented code, and still
// returns a typed error for a code this package does not know.
func TestRefusalCoversEveryDocumentedCode(t *testing.T) {
	for _, code := range RefusalCodes {
		err := refusal(code)
		require.Error(t, err)
		var typed *Error
		require.True(t, errors.As(err, &typed))
		assert.Equal(t, code, typed.Code)
		assert.True(t, errors.Is(err, &Error{Code: code}))
	}

	unknown := refusal("isr_creation_unknown")
	var typed *Error
	require.True(t, errors.As(unknown, &typed))
	assert.Equal(t, "isr_creation_unknown", typed.Code)
	assert.Nil(t, typed.Err)
}

// A nil-receiver Error is never a panic and never matches a code.
func TestNilErrorIsInert(t *testing.T) {
	var typed *Error
	assert.Equal(t, "<nil>", typed.Error())
	assert.Nil(t, typed.Unwrap())
	assert.False(t, typed.Is(ErrLeaseHeld))
	assert.Equal(t, "", ErrorCode(nil))
}
