// Command token performs the multi-tenant example's session exchange against a
// running server and prints the bearer token the server handed back.
//
// It cannot mint a token. The signing secret lives only in the server process,
// and a token is only meaningful when it names a session the server created
// after verifying a credential — so this client sends an organization slug, an
// email, and a password to POST /sessions and prints what comes back. That is
// the whole point: nothing in this repository can produce an identity by
// itself.
package main

import (
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"
)

const defaultBaseURL = "http://127.0.0.1:8080"

func main() {
	baseURL := flag.String("base-url", defaultBaseURL, "base URL of a running multi-tenant server")
	org := flag.String("org", "", "organization slug to sign in to")
	email := flag.String("email", "", "the user's email address in that organization")
	password := flag.String("password", "", "the user's password")
	flag.Parse()

	*org = strings.TrimSpace(*org)
	*email = strings.TrimSpace(*email)
	if strings.TrimSpace(*baseURL) == "" || *org == "" || *email == "" || *password == "" {
		fmt.Fprintln(os.Stderr, "usage: token -base-url <url> -org <slug> -email <email> -password <password>")
		os.Exit(2)
	}

	token, err := signIn(strings.TrimSuffix(*baseURL, "/"), *org, *email, *password)
	if err != nil {
		fmt.Fprintln(os.Stderr, "failed to sign in:", err)
		os.Exit(1)
	}
	fmt.Println(token)
}

// signIn posts the credentials to the server's session exchange and returns the
// bearer token. The response body is read and closed on this goroutine; nothing
// survives the call.
func signIn(baseURL, orgSlug, email, password string) (string, error) {
	payload, err := json.Marshal(map[string]string{
		"org_slug": orgSlug,
		"email":    email,
		"password": password,
	})
	if err != nil {
		return "", fmt.Errorf("encode credentials: %w", err)
	}

	client := &http.Client{Timeout: 10 * time.Second}
	response, err := client.Post(baseURL+"/sessions", "application/json", bytes.NewReader(payload))
	if err != nil {
		return "", fmt.Errorf("post session exchange: %w", err)
	}
	defer response.Body.Close()

	body, err := io.ReadAll(io.LimitReader(response.Body, 1<<20))
	if err != nil {
		return "", fmt.Errorf("read session response: %w", err)
	}
	if response.StatusCode != http.StatusOK {
		return "", fmt.Errorf("session exchange returned %d: %s", response.StatusCode, strings.TrimSpace(string(body)))
	}

	var issued struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(body, &issued); err != nil {
		return "", fmt.Errorf("decode session response: %w", err)
	}
	if strings.TrimSpace(issued.Token) == "" {
		return "", fmt.Errorf("session exchange returned no token")
	}
	return issued.Token, nil
}
