package testdb

import "testing"

// The boundary this test pins is the one that decides whether the example's
// suites may talk to an endpoint at all: a local backend (this machine's loopback
// or the gateway of the container this process runs in) is allowed, and nothing
// else is. A container floor proof reaches the local backend through that gateway,
// so it has to be local; a hosted endpoint must never be, however it is spelled.
func TestIsLocalEndpoint(t *testing.T) {
	tests := []struct {
		name     string
		endpoint string
		local    bool
	}{
		{name: "the shared local convention", endpoint: "http://localhost:8000", local: true},
		{name: "loopback v4", endpoint: "http://127.0.0.1:8000", local: true},
		{name: "another loopback v4 address", endpoint: "http://127.10.20.30:8000", local: true},
		{name: "loopback v6", endpoint: "http://[::1]:8000", local: true},
		{name: "the container gateway", endpoint: "http://host.docker.internal:8000", local: true},
		{name: "the compose gateway name", endpoint: "http://gateway.docker.internal:8000", local: true},
		{name: "https loopback", endpoint: "https://localhost:8000", local: true},
		{name: "the hosted service", endpoint: "http://dynamodb.us-east-1.amazonaws.com", local: false},
		{name: "an arbitrary host", endpoint: "http://example.com:8000", local: false},
		{name: "a lookalike host", endpoint: "http://localhost.example.com:8000", local: false},
		{name: "a non-http scheme", endpoint: "ftp://localhost:8000", local: false},
		{name: "an empty endpoint", endpoint: "", local: false},
		{name: "a bare host and port", endpoint: "localhost:8000", local: false},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			if got := IsLocalEndpoint(test.endpoint); got != test.local {
				t.Fatalf("IsLocalEndpoint(%q) = %v, want %v", test.endpoint, got, test.local)
			}
		})
	}
}
