package main

import (
	"net"
	"testing"

	"github.com/stretchr/testify/require"
)

// TestLocalListenAddrIsLoopback pins finding 3b3b4aea's local-exposure half: the
// local example server must only listen on loopback, never on every interface.
func TestLocalListenAddrIsLoopback(t *testing.T) {
	host, port, err := net.SplitHostPort(localListenAddr)
	require.NoError(t, err)
	require.Equal(t, "127.0.0.1", host, "the local example server must bind to loopback")
	require.NotEmpty(t, port)
}

// TestResolveListenAddrRefusesANonLoopbackHost pins the other half of the
// local-exposure finding: the port may be overridden so parallel runs do not
// collide, but the host may not, because the local server is a development
// surface with no TLS or edge controls.
func TestResolveListenAddrRefusesANonLoopbackHost(t *testing.T) {
	t.Setenv("MULTI_TENANT_LISTEN_ADDR", "")
	addr, err := resolveListenAddr()
	require.NoError(t, err)
	require.Equal(t, localListenAddr, addr)

	t.Setenv("MULTI_TENANT_LISTEN_ADDR", "127.0.0.1:43219")
	addr, err = resolveListenAddr()
	require.NoError(t, err)
	require.Equal(t, "127.0.0.1:43219", addr)

	for _, hostile := range []string{
		"0.0.0.0:8080",
		":8080",
		"192.0.2.10:8080",
		"example.test:8080",
		"127.0.0.1",
	} {
		t.Run(hostile, func(t *testing.T) {
			t.Setenv("MULTI_TENANT_LISTEN_ADDR", hostile)
			_, err := resolveListenAddr()
			require.Error(t, err, "the local server must refuse %q", hostile)
		})
	}
}
