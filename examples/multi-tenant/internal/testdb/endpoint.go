package testdb

import (
	"net"
	"net/url"
	"strings"
)

// containerGatewayNames are the names a container uses to reach the machine that
// runs it. They resolve to that machine and nowhere else, so they are local
// backends in exactly the sense the loopback interface is.
var containerGatewayNames = map[string]bool{
	"host.docker.internal":    true,
	"gateway.docker.internal": true,
}

// IsLocalEndpoint reports whether endpoint names a DynamoDB the example's tests
// are allowed to use.
//
// Two spellings are local: the loopback interface of this machine (localhost,
// 127.0.0.0/8, ::1) and the gateway of the container this process runs in
// (host.docker.internal, gateway.docker.internal). Everything else is refused, so
// a test can never be pointed at a hosted endpoint by a stray environment
// variable: a container's floor proof reaches the local backend through its
// gateway, and that is the only non-loopback spelling that is local.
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
	return ip != nil && ip.IsLoopback()
}
