package testdb

import (
	"net"
	"net/url"
	"os"
	"strings"
)

// containerGatewayNames are the names a container uses to reach the machine that
// runs it. They resolve to that machine and nowhere else, so they are local
// backends in exactly the sense the loopback interface is.
var containerGatewayNames = map[string]bool{
	"host.docker.internal":    true,
	"gateway.docker.internal": true,
}

// containedRunMarker is the declaration a contained evidence run exports
// (scripts/attestation/isolated_run.py). It says the process is running inside a
// sandbox that has no route off the host. It is not a permission: it is the reason
// a single-label service name is a local backend.
const containedRunMarker = "TABLE_THEORY_EVIDENCE_CONTAINED"

// IsLocalEndpoint reports whether endpoint names a DynamoDB the example's tests
// are allowed to use.
//
// Three spellings are local: the loopback interface of this machine (localhost,
// 127.0.0.0/8, ::1), the gateway of the container this process runs in
// (host.docker.internal, gateway.docker.internal), and - only inside a contained
// evidence run - a single-label service name, which the run's own internal docker
// network resolves and which no public resolver can. Everything else is refused,
// so a test can never be pointed at a hosted endpoint by a stray environment
// variable.
func IsLocalEndpoint(endpoint string) bool {
	parsed, err := url.Parse(strings.TrimSpace(endpoint))
	if err != nil || parsed.Host == "" {
		return false
	}
	if parsed.Scheme != "http" && parsed.Scheme != "https" {
		return false
	}
	host := parsed.Hostname()
	if host == "localhost" || containerGatewayNames[host] {
		return true
	}
	ip := net.ParseIP(host)
	if ip != nil && ip.IsLoopback() {
		return true
	}
	return os.Getenv(containedRunMarker) == "isolated" && isServiceName(host)
}

// isServiceName reports whether host is a single-label name: a docker service name
// has no dot, so it has no public resolution path and can only be answered by the
// network of the run it appears in.
func isServiceName(host string) bool {
	return host != "" && !strings.Contains(host, ".") && host != "localhost"
}
