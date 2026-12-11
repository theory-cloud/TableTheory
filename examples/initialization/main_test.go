package main

import (
	"flag"
	"testing"
)

// defaultModeFromArgs reports the mode the binary resolves for the given
// arguments. It parses into a fresh flag set, so no path executes.
func defaultModeFromArgs(t *testing.T, args ...string) string {
	t.Helper()
	set := flag.NewFlagSet("initialization", flag.ContinueOnError)
	mode := set.String("mode", defaultInitializationMode, "")
	if err := set.Parse(args); err != nil {
		t.Fatalf("parse %v: %v", args, err)
	}
	return *mode
}

// Scan row 42 (commit:a1fb5049): the flag default was `all`, so a bare
// `go run ./examples/initialization` ran the AWS, profile, minimal and debug
// paths too. Those resolve the real AWS defaults and attempt a real write, which
// means the unqualified invocation of a *test* example reached a live account.
// The local path is the only one this example can prove without credentials, so
// it is the default and every cloud path is an explicit choice.
func TestReproROW42DefaultModeStaysLocal(t *testing.T) {
	if defaultInitializationMode != "local" {
		t.Fatalf("the default mode must be the local path, got %q", defaultInitializationMode)
	}
	if mode := defaultModeFromArgs(t); mode != "local" {
		t.Fatalf("an invocation without -mode must run the local path, got %q", mode)
	}
	if mode := defaultModeFromArgs(t, "-mode", "aws"); mode != "aws" {
		t.Fatalf("an explicit cloud mode must be honoured, got %q", mode)
	}
}
