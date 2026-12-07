// Package auth implements the multi-tenant example's bearer-token format: an
// HS256 JWT whose payload carries the caller's user and organization IDs plus
// the identifier of the server-side session that authorized it.
//
// A signature alone is not identity. The token is the second half of a
// server-authoritative exchange: it names a session row the server created
// after it verified a credential, and every entrypoint resolves that row before
// it trusts a single claim. Knowing the signing secret therefore buys nothing —
// a token that names no session the server issued is refused.
//
// The package uses only the standard library, so the example needs no JWT
// dependency and both the Lambda authorizer and the local server verify tokens
// the same way.
package auth

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"time"
)

// ErrInvalidToken is the sentinel every rejection wraps, so a caller can decide
// with errors.Is without depending on (or leaking) the specific reason.
var ErrInvalidToken = errors.New("invalid token")

// Issuer and Audience are the token's self-description. They are public
// constants on purpose: a claim that only says which service issued a token is
// not authority, so publishing it grants nothing. Verify requires both to match
// exactly, so a token minted for another audience is refused even when it is
// signed with the same key.
const (
	Issuer   = "tabletheory-multi-tenant"
	Audience = "tabletheory-multi-tenant-api"
)

// EnvSecret names the environment variable carrying the deployment's signing
// secret. It is deliberately the only source: the example ships no value for
// it, so a token cannot be minted from the repository alone.
const EnvSecret = "JWT_SECRET"

// SessionTTL is how long an issued token and its session row stay valid.
const SessionTTL = time.Hour

// Claims is the payload the example's tokens carry. Subject is the user ID and
// OrgID is the organization ID; JTI names the server-side session that
// authorized this token. Verify requires every field to be present and the
// token to be unexpired.
type Claims struct {
	Subject   string `json:"sub"`
	OrgID     string `json:"org"`
	Issuer    string `json:"iss"`
	Audience  string `json:"aud"`
	JTI       string `json:"jti"`
	IssuedAt  int64  `json:"iat,omitempty"`
	ExpiresAt int64  `json:"exp"`
}

// algorithm is the only signing algorithm Verify accepts. Matching the header
// exactly rejects "none", "RS256", and any other confusion attempt.
const algorithm = "HS256"

// base64URL is the unpadded URL-safe encoding JWT segments use.
var base64URL = base64.RawURLEncoding

// Secret reads the deployment's signing secret. An unconfigured secret is an
// error, never a default: a default is a value an attacker also knows.
func Secret() (string, error) {
	secret := strings.TrimSpace(os.Getenv(EnvSecret))
	if secret == "" {
		return "", fmt.Errorf("%w: %s is not configured", ErrInvalidToken, EnvSecret)
	}
	return secret, nil
}

// NewSessionID returns a fresh, unguessable session identifier. It is the token's
// jti and the session row's key, so a caller cannot invent one.
func NewSessionID() (string, error) {
	buffer := make([]byte, 32)
	if _, err := rand.Read(buffer); err != nil {
		return "", fmt.Errorf("generate session id: %w", err)
	}
	return hex.EncodeToString(buffer), nil
}

// Sign returns a signed HS256 JWT for the given claims: the URL-safe base64 of
// the header, a dot, the URL-safe base64 of the payload, a dot, and the URL-safe
// base64 of the HMAC-SHA256 signature over the first two segments. Segments are
// unpadded ("base64url" without "=").
//
// Sign refuses incomplete claims: a token without a subject, organization,
// session identifier, issuer, audience, or expiry could never be verified, and
// minting one would only produce a credential that fails later.
func Sign(secret string, claims Claims) (string, error) {
	if secret == "" {
		return "", fmt.Errorf("%w: signing secret is empty", ErrInvalidToken)
	}
	if strings.TrimSpace(claims.Subject) == "" || strings.TrimSpace(claims.OrgID) == "" {
		return "", fmt.Errorf("%w: claims must carry a subject and an organization", ErrInvalidToken)
	}
	if strings.TrimSpace(claims.JTI) == "" {
		return "", fmt.Errorf("%w: claims must carry a session identifier", ErrInvalidToken)
	}
	if claims.Issuer != Issuer || claims.Audience != Audience {
		return "", fmt.Errorf("%w: claims must carry this service's issuer and audience", ErrInvalidToken)
	}
	if claims.ExpiresAt == 0 {
		return "", fmt.Errorf("%w: claims must carry an expiry", ErrInvalidToken)
	}

	header, err := json.Marshal(struct {
		Alg string `json:"alg"`
		Typ string `json:"typ"`
	}{Alg: algorithm, Typ: "JWT"})
	if err != nil {
		return "", fmt.Errorf("encode header: %w", err)
	}

	payload, err := json.Marshal(claims)
	if err != nil {
		return "", fmt.Errorf("encode claims: %w", err)
	}

	signingInput := base64URL.EncodeToString(header) + "." + base64URL.EncodeToString(payload)
	return signingInput + "." + base64URL.EncodeToString(sign(secret, signingInput)), nil
}

// Verify checks an HS256 token's signature and payload and returns its claims.
// It fails closed: every rejected token wraps ErrInvalidToken, and a caller must
// treat any error as "deny". The checks are, in order:
//
//   - an empty secret is rejected (the authorizer is unconfigured);
//   - the token must have exactly three dot-separated segments;
//   - the header must decode as JSON and its "alg" must be exactly "HS256"
//     (so "none", "RS256", and friends are rejected);
//   - the signature must equal the HMAC-SHA256 of the first two segments,
//     compared with hmac.Equal;
//   - the payload must decode as JSON claims;
//   - "sub" and "org" must be non-empty;
//   - "jti" must be present (a token that names no session is not identity);
//   - "iss" and "aud" must equal this service's issuer and audience;
//   - "exp" must be present and in the future.
//
// Verify proves only that this service signed the claims. A caller must still
// resolve the named session before trusting them.
func Verify(secret, token string) (Claims, error) {
	if secret == "" {
		return Claims{}, fmt.Errorf("%w: signing secret is not configured", ErrInvalidToken)
	}

	segments := strings.Split(token, ".")
	if len(segments) != 3 {
		return Claims{}, fmt.Errorf("%w: token must have three segments", ErrInvalidToken)
	}

	headerJSON, err := base64URL.DecodeString(segments[0])
	if err != nil {
		return Claims{}, fmt.Errorf("%w: header is not valid base64url", ErrInvalidToken)
	}
	var header struct {
		Alg string `json:"alg"`
	}
	if err := json.Unmarshal(headerJSON, &header); err != nil {
		return Claims{}, fmt.Errorf("%w: header is not valid JSON", ErrInvalidToken)
	}
	if header.Alg != algorithm {
		return Claims{}, fmt.Errorf("%w: unsupported algorithm %q", ErrInvalidToken, header.Alg)
	}

	providedSignature, err := base64URL.DecodeString(segments[2])
	if err != nil {
		return Claims{}, fmt.Errorf("%w: signature is not valid base64url", ErrInvalidToken)
	}
	if !hmac.Equal(sign(secret, segments[0]+"."+segments[1]), providedSignature) {
		return Claims{}, fmt.Errorf("%w: signature does not match", ErrInvalidToken)
	}

	// Only after the signature is proven valid is the payload trusted.
	payloadJSON, err := base64URL.DecodeString(segments[1])
	if err != nil {
		return Claims{}, fmt.Errorf("%w: payload is not valid base64url", ErrInvalidToken)
	}
	var claims Claims
	if err := json.Unmarshal(payloadJSON, &claims); err != nil {
		return Claims{}, fmt.Errorf("%w: payload is not valid JSON", ErrInvalidToken)
	}
	if strings.TrimSpace(claims.Subject) == "" {
		return Claims{}, fmt.Errorf("%w: subject is empty", ErrInvalidToken)
	}
	if strings.TrimSpace(claims.OrgID) == "" {
		return Claims{}, fmt.Errorf("%w: organization is empty", ErrInvalidToken)
	}
	if strings.TrimSpace(claims.JTI) == "" {
		return Claims{}, fmt.Errorf("%w: session identifier is missing", ErrInvalidToken)
	}
	if claims.Issuer != Issuer {
		return Claims{}, fmt.Errorf("%w: issuer is not this service", ErrInvalidToken)
	}
	if claims.Audience != Audience {
		return Claims{}, fmt.Errorf("%w: audience is not this API", ErrInvalidToken)
	}
	if claims.ExpiresAt == 0 {
		return Claims{}, fmt.Errorf("%w: expiry is missing", ErrInvalidToken)
	}
	if claims.ExpiresAt <= time.Now().Unix() {
		return Claims{}, fmt.Errorf("%w: token is expired", ErrInvalidToken)
	}

	return claims, nil
}

// sign returns the raw HMAC-SHA256 of the signing input under the secret.
func sign(secret, signingInput string) []byte {
	mac := hmac.New(sha256.New, []byte(secret))
	mac.Write([]byte(signingInput))
	return mac.Sum(nil)
}
