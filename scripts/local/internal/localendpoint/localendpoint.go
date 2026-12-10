// Package localendpoint decides whether an endpoint host names the local
// topology a run was given, rather than a hosted service.
//
// The harness sets every SDK endpoint it owns and the example commands refuse to
// run against anything else, so this predicate is the boundary between "this run
// told me where the backend is" and "something redirected me". Three shapes are
// local, and nothing else is:
//
//   - loopback, which is the same machine the process runs on;
//   - the gateway of the container the process runs in, which resolves to the
//     machine that runs the container and to nothing else;
//   - a declared service name, which is a single label. A hosted endpoint is a
//     qualified name, so a single label cannot name one; and inside an isolated
//     run the resolver answers only for the names the run declared, so a single
//     label that was not declared does not resolve at all.
//
// Anything with a dot in it that is not one of the three above is refused by
// name, and so is any IP literal that is not loopback.
package localendpoint

import (
	"net"
	"strings"
)

// Host reports whether host names the local topology.
func Host(host string) bool {
	name := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(host), "."))
	switch name {
	case "127.0.0.1", "::1", "localhost", "host.docker.internal", "gateway.docker.internal":
		return true
	}
	if name == "" {
		return false
	}
	if ip := net.ParseIP(name); ip != nil {
		return ip.IsLoopback()
	}
	// A single label cannot be a hosted endpoint name, and it can only resolve
	// because this run declared it.
	return !strings.Contains(name, ".")
}
