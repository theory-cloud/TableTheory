package integration

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/aws/smithy-go"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// The harness classifies two service failures: a create that lost the race
// (ResourceInUseException) and a table the service says is absent
// (ResourceNotFoundException). Both have to be asked as typed errors.
//
// A substring match answers a different question - "does this text mention the
// code?" - and a message is not a contract. A wrapped transport error, a
// throttled call, or a proxy rejection whose text happens to carry the code
// would be read as success, and the harness would then adopt a table it never
// created or recreate one over live state. These controls pin the typed answer,
// the wrapped answer, and the unrelated answer that must stay unclassified.

func TestClassifyTableExistsErrorByTypedServiceError(t *testing.T) {
	typed := &types.ResourceInUseException{Message: aws.String("Cannot create preexisting table")}

	testCases := []struct {
		err  error
		name string
		want bool
	}{
		{name: "a typed ResourceInUseException is an existing table", err: typed, want: true},
		{name: "a wrapped typed error still classifies", err: fmt.Errorf("failed to create table: %w", typed), want: true},
		{name: "a joined typed error still classifies", err: errors.Join(errors.New("first attempt"), typed), want: true},
		{
			name: "an unrelated typed error does not classify",
			err:  &types.ResourceNotFoundException{Message: aws.String("Requested resource not found")},
			want: false,
		},
		{
			name: "a message that only mentions the code does not classify",
			err:  errors.New("ResourceInUseException: table TestUsers already exists"),
			want: false,
		},
		{
			name: "a generic API error carrying the code does not classify",
			err: &smithy.GenericAPIError{
				Code:    "ResourceInUseException",
				Message: "Cannot create preexisting table",
			},
			want: false,
		},
		{name: "a plain unrelated error does not classify", err: errors.New("connection reset by peer"), want: false},
		{name: "nil does not classify", err: nil, want: false},
	}

	for _, testCase := range testCases {
		t.Run(testCase.name, func(t *testing.T) {
			assert.Equal(t, testCase.want, isTableExistsError(testCase.err))
		})
	}
}

func TestClassifyTableNotFoundErrorByTypedServiceError(t *testing.T) {
	typed := &types.ResourceNotFoundException{Message: aws.String("Requested resource not found")}

	testCases := []struct {
		err  error
		name string
		want bool
	}{
		{name: "a typed ResourceNotFoundException is an absent table", err: typed, want: true},
		{name: "a wrapped typed error still classifies", err: fmt.Errorf("failed to describe table: %w", typed), want: true},
		{name: "a joined typed error still classifies", err: errors.Join(errors.New("first attempt"), typed), want: true},
		{
			name: "an unrelated typed error does not classify",
			err:  &types.ResourceInUseException{Message: aws.String("Cannot create preexisting table")},
			want: false,
		},
		{
			name: "a message that only mentions the code does not classify",
			err:  errors.New("ResourceNotFoundException: Requested resource not found"),
			want: false,
		},
		{
			name: "a generic API error carrying the code does not classify",
			err: &smithy.GenericAPIError{
				Code:    "ResourceNotFoundException",
				Message: "Requested resource not found",
			},
			want: false,
		},
		{name: "a plain unrelated error does not classify", err: errors.New("connection reset by peer"), want: false},
		{name: "nil does not classify", err: nil, want: false},
	}

	for _, testCase := range testCases {
		t.Run(testCase.name, func(t *testing.T) {
			assert.Equal(t, testCase.want, isTableNotFoundError(testCase.err))
		})
	}
}

// stubDynamoDB answers every DynamoDB request with a canned response, so a
// control can drive the real SDK error decoder instead of asserting on an error
// value the test fabricated itself.
type stubDynamoDB struct {
	responses map[string]stubResponse
	requests  []string
}

type stubResponse struct {
	body   string
	status int
}

func (s *stubDynamoDB) Do(req *http.Request) (*http.Response, error) {
	operation := req.Header.Get("X-Amz-Target")
	if index := strings.LastIndex(operation, "."); index >= 0 {
		operation = operation[index+1:]
	}
	s.requests = append(s.requests, operation)

	response, ok := s.responses[operation]
	if !ok {
		return nil, fmt.Errorf("stubDynamoDB: unexpected operation %q", operation)
	}
	return &http.Response{
		StatusCode: response.status,
		Header:     http.Header{"Content-Type": []string{"application/x-amz-json-1.0"}},
		Body:       io.NopCloser(strings.NewReader(response.body)),
		Request:    req,
	}, nil
}

func newStubClient(t *testing.T, responses map[string]stubResponse) (*dynamodb.Client, *stubDynamoDB) {
	t.Helper()
	stub := &stubDynamoDB{responses: responses}
	cfg := aws.Config{
		Region:      "us-east-1",
		Credentials: credentials.NewStaticCredentialsProvider("dummy", "dummy", ""),
	}
	client := dynamodb.NewFromConfig(cfg, func(options *dynamodb.Options) {
		options.HTTPClient = stub
		options.BaseEndpoint = aws.String("http://dynamodb.stub")
	})
	return client, stub
}

const stubNotFoundBody = `{"__type":"com.amazonaws.dynamodb.v20120810#ResourceNotFoundException","message":"Requested resource not found"}`

// A delete the service answers with the typed not-found is deleted, and the
// following describe confirms it: no sleep loop, no error.
func TestDeleteTableAndWaitAcceptsTypedNotFound(t *testing.T) {
	client, stub := newStubClient(t, map[string]stubResponse{
		"DeleteTable":   {status: http.StatusOK, body: `{"TableDescription":{"TableName":"TestUsers","TableStatus":"DELETING"}}`},
		"DescribeTable": {status: http.StatusBadRequest, body: stubNotFoundBody},
	})
	tc := &TestContext{DynamoDBClient: client}

	require.NoError(t, tc.deleteTableAndWait(context.Background(), "TestUsers"))
	assert.Equal(t, []string{"DeleteTable", "DescribeTable"}, stub.requests,
		"deletion is confirmed by a describe, not assumed")
}

// A delete that fails for another reason must surface, not be read as success.
func TestDeleteTableAndWaitReportsUnrelatedFailures(t *testing.T) {
	client, _ := newStubClient(t, map[string]stubResponse{
		"DeleteTable": {
			status: http.StatusBadRequest,
			body:   `{"__type":"com.amazonaws.dynamodb.v20120810#ResourceInUseException","message":"Cannot delete resource while it is in use"}`,
		},
	})
	tc := &TestContext{DynamoDBClient: client}

	err := tc.deleteTableAndWait(context.Background(), "TestUsers")
	require.Error(t, err)
	assert.Contains(t, err.Error(), "failed to delete table TestUsers")

	var inUse *types.ResourceInUseException
	require.ErrorAs(t, err, &inUse, "the typed cause must survive the wrap")
}

// The exact misclassification the old substring check allowed: a failure whose
// message text names the not-found code, without the typed error. It must be an
// error, not a table the harness believes is gone.
func TestDeleteTableAndWaitRejectsAMessageLookalike(t *testing.T) {
	client, _ := newStubClient(t, map[string]stubResponse{
		"DeleteTable": {
			status: http.StatusBadRequest,
			body:   `{"__type":"com.amazonaws.dynamodb.v20120810#ThrottlingException","message":"ResourceNotFoundException was reported by an upstream proxy"}`,
		},
	})
	tc := &TestContext{DynamoDBClient: client}

	err := tc.deleteTableAndWait(context.Background(), "TestUsers")
	require.Error(t, err,
		"a message that mentions ResourceNotFoundException is not proof the table is gone")
	assert.False(t, isTableNotFoundError(err),
		"the lookalike must not classify as an absent table")
	var throttled *types.ThrottlingException
	require.ErrorAs(t, err, &throttled, "the typed cause must survive the wrap")
}
