package runner

import (
	"errors"
	"fmt"
	"testing"

	ddbtypes "github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/theory-cloud/tabletheory-contract-tests/runners/go/internal/driver"
	"github.com/theory-cloud/tabletheory-contract-tests/runners/go/internal/scenario"
	"github.com/theory-cloud/tabletheory-contract-tests/runners/go/internal/spec"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

type requireCaptureT struct {
	failed bool
}

func (t *requireCaptureT) Errorf(string, ...any) {
	t.failed = true
}

func (t *requireCaptureT) FailNow() {
	panic("require failed")
}

func (t *requireCaptureT) Helper() {}

func requireFails(t *testing.T, fn func(requireT *requireCaptureT)) {
	t.Helper()

	capture := &requireCaptureT{}
	defer func() {
		if recovered := recover(); recovered != nil && fmt.Sprint(recovered) != "require failed" {
			panic(recovered)
		}
		if !capture.failed {
			t.Fatalf("expected assertion failure")
		}
	}()

	fn(capture)
}

func TestAssertStepResult_FailsClosedWhenItemAssertionHasErrorWithoutOk(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := spec.Model{
		Name: "User",
		Attributes: []spec.Attribute{
			{Attribute: "PK", Type: "S"},
		},
	}

	requireFails(t, func(requireT *requireCaptureT) {
		r.assertStepResult(
			requireT,
			scenario.Expectation{ItemEquals: map[string]any{"PK": "USER#1"}},
			nil,
			errors.New("missing item"),
			nil,
			model,
		)
	})
}

func TestAssertStepResult_FailsClosedWhenItemAssertionHasNoItem(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := spec.Model{
		Name: "User",
		Attributes: []spec.Attribute{
			{Attribute: "PK", Type: "S"},
		},
	}

	requireFails(t, func(requireT *requireCaptureT) {
		r.assertStepResult(
			requireT,
			scenario.Expectation{ItemMissingFields: []string{"nickname"}},
			nil,
			nil,
			nil,
			model,
		)
	})
}

func TestAssertStepResult_RejectsRawAssertionsWithErrorExpectations(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := spec.Model{
		Name: "User",
		Attributes: []spec.Attribute{
			{Attribute: "PK", Type: "S"},
		},
	}

	requireFails(t, func(requireT *requireCaptureT) {
		r.assertStepResult(
			requireT,
			scenario.Expectation{
				Error:           string(driver.ErrItemNotFound),
				RawItemContains: map[string]any{"PK": "USER#1"},
			},
			nil,
			theorydbErrors.ErrItemNotFound,
			nil,
			model,
		)
	})
}

func TestAssertStepResult_FailsClosedWhenItemAbsentHasUnexpectedError(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := spec.Model{
		Name: "User",
		Attributes: []spec.Attribute{
			{Attribute: "PK", Type: "S"},
		},
	}

	requireFails(t, func(requireT *requireCaptureT) {
		r.assertStepResult(
			requireT,
			scenario.Expectation{ItemAbsent: boolPtr(true)},
			nil,
			errors.New("unexpected operation error"),
			nil,
			model,
		)
	})
}

func TestAssertStepResult_AcceptsAbsentItemOnSuccess(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := spec.Model{
		Name: "User",
		Attributes: []spec.Attribute{
			{Attribute: "PK", Type: "S"},
		},
	}

	r.assertStepResult(t, scenario.Expectation{ItemAbsent: boolPtr(true)}, nil, nil, nil, model)
}

func TestAssertStepResult_AcceptsPresentItemWhenNotAbsent(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := spec.Model{
		Name: "User",
		Attributes: []spec.Attribute{
			{Attribute: "PK", Type: "S"},
		},
	}

	r.assertStepResult(t, scenario.Expectation{ItemAbsent: boolPtr(false)}, map[string]any{"PK": "USER#1"}, nil, nil, model)
}

func TestAssertStepResult_RejectsItemAbsentWithErrorExpectation(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := spec.Model{
		Name: "User",
		Attributes: []spec.Attribute{
			{Attribute: "PK", Type: "S"},
		},
	}

	requireFails(t, func(requireT *requireCaptureT) {
		r.assertStepResult(
			requireT,
			scenario.Expectation{Error: string(driver.ErrItemNotFound), ItemAbsent: boolPtr(true)},
			nil,
			theorydbErrors.ErrItemNotFound,
			nil,
			model,
		)
	})
}

func TestAssertReadResult_FailsClosedWhenReadAssertionHasErrorWithoutOk(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := spec.Model{
		Name: "User",
		Attributes: []spec.Attribute{
			{Attribute: "PK", Type: "S"},
		},
	}

	requireFails(t, func(requireT *requireCaptureT) {
		r.assertReadResult(
			requireT,
			scenario.Expectation{ItemsContains: []map[string]any{{"PK": "USER#1"}}},
			driver.ReadResult{},
			errors.New("query failed"),
			model,
		)
	})
}

func TestAssertStepResult_UsesCanonicalDecimalStringsForRawNumberAssertions(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := numberPrecisionModel()
	expect := scenario.Expectation{ItemContains: map[string]any{
		"largeInteger":   "9007199254740993",
		"preciseDecimal": "0.12345678901234567",
	}}
	item := map[string]any{
		"largeInteger":   "9007199254740993",
		"preciseDecimal": "0.12345678901234567",
	}
	raw := map[string]ddbtypes.AttributeValue{
		"largeInteger":   &ddbtypes.AttributeValueMemberN{Value: "9007199254740993"},
		"preciseDecimal": &ddbtypes.AttributeValueMemberN{Value: "0.12345678901234567"},
	}

	r.assertStepResult(t, expect, item, nil, raw, model)

	lossyRaw := map[string]ddbtypes.AttributeValue{
		"largeInteger":   &ddbtypes.AttributeValueMemberN{Value: "9007199254740992"},
		"preciseDecimal": &ddbtypes.AttributeValueMemberN{Value: "0.12345678901234566"},
	}
	requireFails(t, func(requireT *requireCaptureT) {
		r.assertStepResult(requireT, expect, item, nil, lossyRaw, model)
	})
}

func TestAssertReadResult_UsesCanonicalDecimalStringsForQueryNumberAssertions(t *testing.T) {
	r := &Runner{vars: map[string]any{}}
	model := numberPrecisionModel()
	expect := scenario.Expectation{
		ItemCount: intPtr(1),
		ItemsContains: []map[string]any{{
			"largeInteger":   "9007199254740993",
			"preciseDecimal": "0.12345678901234567",
		}},
	}
	exactResult := driver.ReadResult{Items: []map[string]any{{
		"largeInteger":   "9007199254740993",
		"preciseDecimal": "0.12345678901234567",
	}}}

	r.assertReadResult(t, expect, exactResult, nil, model)

	lossyResult := driver.ReadResult{Items: []map[string]any{{
		"largeInteger":   "9007199254740992",
		"preciseDecimal": "0.12345678901234566",
	}}}
	requireFails(t, func(requireT *requireCaptureT) {
		r.assertReadResult(requireT, expect, lossyResult, nil, model)
	})
}

func numberPrecisionModel() spec.Model {
	return spec.Model{
		Name: "NumberPrecision",
		Attributes: []spec.Attribute{
			{Attribute: "largeInteger", Type: "N"},
			{Attribute: "preciseDecimal", Type: "N"},
		},
	}
}

func intPtr(value int) *int {
	return &value
}

func boolPtr(value bool) *bool {
	return &value
}

// Scan row 40 (commit:31add73b): the Go runner asserted the always-observed TTL
// status against an expectation the loader explicitly treats as optional, so an
// attribute-only `describe_ttl` step failed in Go while TypeScript and Python
// honoured the same scenario file.
func TestReproROW40AttributeOnlyTTLExpectationIsHonoured(t *testing.T) {
	if err := assertTTLExpectationFor(t,
		scenario.Expectation{TTLAttribute: "ttl"}, "ENABLED", "ttl",
	); err != nil {
		t.Fatalf("an attribute-only expectation must not require the live status to match an absent one: %v", err)
	}

	requireFails(t, func(requireT *requireCaptureT) {
		assertTTLExpectation(requireT,
			scenario.Expectation{TTLAttribute: "ttl"}, "ENABLED", "legacy_ttl")
	})

	requireFails(t, func(requireT *requireCaptureT) {
		assertTTLExpectation(requireT,
			scenario.Expectation{TTLStatus: "ENABLED"}, "DISABLED", "ttl")
	})

	if err := assertTTLExpectationFor(t,
		scenario.Expectation{TTLStatus: "ENABLED", TTLAttribute: "ttl"}, "ENABLED", "ttl",
	); err != nil {
		t.Fatalf("a status-and-attribute expectation must pass on a matching description: %v", err)
	}
}

// assertTTLExpectationFor runs assertTTLExpectation for a real *testing.T and
// reports whether it passed, so the passing cases above assert on the outcome
// rather than on the absence of a panic.
func assertTTLExpectationFor(
	t *testing.T,
	expect scenario.Expectation,
	status, attribute string,
) (err error) {
	t.Helper()
	capture := &requireCaptureT{}
	defer func() {
		if recovered := recover(); recovered != nil {
			if fmt.Sprint(recovered) != "require failed" {
				panic(recovered)
			}
			err = errors.New("assertion failed")
		}
	}()
	assertTTLExpectation(capture, expect, status, attribute)
	if capture.failed {
		err = errors.New("assertion failed")
	}
	return err
}
