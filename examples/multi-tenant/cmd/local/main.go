package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	ddbtypes "github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/rs/cors"
	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/auth"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/handlers"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

func main() {
	// The bearer-token signing secret is a deployment secret with no default.
	// Refusing to start is the fail-closed answer: a server that cannot sign
	// cannot mint a session, and a server that guessed a key would accept
	// tokens whose key an attacker also knows.
	if _, err := auth.Secret(); err != nil {
		log.Fatal("Refusing to start: ", err)
	}

	// Initialize TableTheory
	dbConfig := session.Config{
		Region:   "us-east-1",
		Endpoint: os.Getenv("AWS_ENDPOINT_URL"),
	}

	db, err := tabletheory.New(dbConfig)
	if err != nil {
		log.Fatal("Failed to initialize TableTheory:", err)
	}

	// Create tables if running locally
	if os.Getenv("AWS_ENDPOINT_URL") != "" {
		if err := createTables(db); err != nil {
			log.Fatal("Failed to create tables:", err)
		}
	}

	// Serve the handler this entrypoint composes; main and the tests that pin
	// the entrypoint's behavior drive the same constructor.
	handler := newLocalHandler(db)

	listenAddr, err := resolveListenAddr()
	if err != nil {
		log.Fatal("Refusing to start: ", err)
	}

	// Setup server
	srv := &http.Server{
		Addr:         listenAddr,
		Handler:      handler,
		ReadTimeout:  15 * time.Second,
		WriteTimeout: 15 * time.Second,
		IdleTimeout:  60 * time.Second,
	}

	// Start server
	go func() {
		fmt.Printf("Multi-tenant SaaS API starting on %s\n", listenAddr)
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatal("Server failed to start:", err)
		}
	}()

	// Wait for interrupt signal
	quit := make(chan os.Signal, 1)
	signal.Notify(quit, syscall.SIGINT, syscall.SIGTERM)
	<-quit

	fmt.Println("Shutting down server...")

	// Graceful shutdown
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	if err := srv.Shutdown(ctx); err != nil {
		log.Fatal("Server forced to shutdown:", err)
	}

	fmt.Println("Server exited")
}

// newLocalHandler composes the handler the local server serves: the example's
// single route table, shared with the Lambda entrypoint (cmd/lambda) so local
// and deployed routing cannot drift apart, plus the local entrypoint's
// middleware in the order it must run.
//
// It is the constructor main serves and the constructor this entrypoint's tests
// drive, so the order under test is the order that runs. Authentication
// resolves the principal first; every gate that needs an identity therefore
// runs after it.
func newLocalHandler(db core.ExtendedDB) http.Handler {
	return newLocalHandlerWithMeterReporting(db, nil)
}

// newLocalHandlerWithMeterReporting is newLocalHandler with metering's failure
// reporter chosen by the caller: nil logs, and this entrypoint's tests pass a
// reporter so a failed usage write is observable through the exact chain main
// serves. It exists so the whole composition — including what happens when a
// usage write fails — is the composition under test rather than a mock of it.
func newLocalHandlerWithMeterReporting(db core.ExtendedDB, report handlers.MeterReporter) http.Handler {
	r := handlers.NewRouter(db)

	// Authentication resolves the principal; metering then bills the request to
	// that principal's organization; the limiter charges the request to the same
	// principal — or, on a public exchange, to the caller's address. Each gate
	// that needs an identity is registered after the gate that establishes it,
	// because a mux router runs middleware in registration order. Public routes
	// pass through every gate.
	r.Use(loggingMiddleware)
	r.Use(authMiddleware(db))
	r.Use(handlers.MeterMiddlewareWithReporter(db, report))
	r.Use(handlers.RateLimitMiddleware(db))

	// Setup CORS
	c := cors.New(cors.Options{
		AllowedOrigins:   []string{"http://localhost:3000", "http://localhost:8080"},
		AllowedMethods:   []string{"GET", "POST", "PUT", "DELETE", "OPTIONS"},
		AllowedHeaders:   []string{"*"},
		AllowCredentials: true,
	})
	return c.Handler(r)
}

// localListenAddr binds the example's local server to loopback only. The local
// server relies on JWT_SECRET and API keys but is not a hardened edge, so it must
// never listen on every network interface.
const localListenAddr = "127.0.0.1:8080"

// resolveListenAddr returns the address the local server binds. The checked-in
// local harness assigns a dedicated port so parallel sessions and CI do not
// collide; every other run keeps the documented loopback default.
//
// Only the port is overridable. A host outside the loopback range is refused,
// because the local server is a development surface with no TLS, no edge
// controls and no hardened error handling: binding it to a network interface
// would publish it to every host that can reach this machine.
func resolveListenAddr() (string, error) {
	addr := strings.TrimSpace(os.Getenv("MULTI_TENANT_LISTEN_ADDR"))
	if addr == "" {
		addr = localListenAddr
	}

	host, port, err := net.SplitHostPort(addr)
	if err != nil {
		return "", fmt.Errorf("listen address %q is not host:port", addr)
	}
	if strings.TrimSpace(port) == "" {
		return "", fmt.Errorf("listen address %q has no port", addr)
	}
	if !isLoopbackHost(host) {
		return "", fmt.Errorf("listen host %q is not loopback; the local server must not be published off-host", host)
	}
	return net.JoinHostPort(host, port), nil
}

// isLoopbackHost reports whether a host names the loopback interface. A literal
// IP is checked directly; a hostname is resolved only through the local
// resolver, and must still be loopback.
func isLoopbackHost(host string) bool {
	host = strings.TrimSpace(host)
	if host == "" {
		return false
	}
	if strings.EqualFold(host, "localhost") {
		return true
	}
	if ip := net.ParseIP(host); ip != nil {
		return ip.IsLoopback()
	}
	addresses, err := net.LookupHost(host)
	if err != nil {
		return false
	}
	for _, address := range addresses {
		if ip := net.ParseIP(address); ip == nil || !ip.IsLoopback() {
			return false
		}
	}
	return len(addresses) > 0
}

// createTables creates the necessary DynamoDB tables for local development
func createTables(db core.ExtendedDB) error {
	// Register models
	models := []any{
		&models.Organization{},
		&models.User{},
		&models.Project{},
		&models.Resource{},
		&models.APIKey{},
		&models.AuditLog{},
		&models.Invitation{},
		&models.UsageReport{},
		&models.Session{},
		&models.Credential{},
		&models.RateLimitWindow{},
	}

	for _, model := range models {
		// EnsureTable is the create-if-missing form, so restarting the local
		// server against an existing database is not an error.
		if err := db.EnsureTable(model); err != nil {
			// A concurrent creator can still win the describe/create race.
			var existsErr *ddbtypes.ResourceInUseException
			if errors.As(err, &existsErr) {
				continue
			}
			return fmt.Errorf("failed to create table for %T: %w", model, err)
		}
	}

	fmt.Println("Tables created successfully")
	return nil
}

// loggingMiddleware logs all incoming requests
func loggingMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()

		// Create a custom response writer to capture status code
		lrw := &loggingResponseWriter{ResponseWriter: w, statusCode: http.StatusOK}

		next.ServeHTTP(lrw, r)

		duration := time.Since(start)
		method := strings.ReplaceAll(strings.ReplaceAll(r.Method, "\n", ""), "\r", "")
		path := strings.ReplaceAll(strings.ReplaceAll(r.URL.Path, "\n", ""), "\r", "")
		log.Printf("%s %s %d %v", method, path, lrw.statusCode, duration)
	})
}

// loggingResponseWriter wraps http.ResponseWriter to capture status code
type loggingResponseWriter struct {
	http.ResponseWriter
	statusCode int
}

func (lrw *loggingResponseWriter) WriteHeader(code int) {
	lrw.statusCode = code
	lrw.ResponseWriter.WriteHeader(code)
}

// authMiddleware handles authentication for the API
func authMiddleware(db core.ExtendedDB) func(http.Handler) http.Handler {
	apiKeyHandler := handlers.NewAPIKeyHandler(db)
	// An unconfigured secret leaves every bearer request unauthorized: the
	// middleware never falls back to a default key.
	secret, _ := auth.Secret()

	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			// The documented public exchanges come from one shared allow-list,
			// never from a path comparison here, and they still pass through
			// logging and rate limiting: "public" waives the requirement for a
			// principal, not the middleware.
			if handlers.IsPublicRoute(r) {
				next.ServeHTTP(w, r)
				return
			}

			// Check for API key
			apiKey := r.Header.Get("X-API-Key")
			if apiKey != "" {
				// Validate API key
				key, err := apiKeyHandler.ValidateAPIKey(apiKey)
				if err != nil {
					http.Error(w, "Invalid API key", http.StatusUnauthorized)
					return
				}

				// Check rate limit
				if err := apiKeyHandler.CheckRateLimit(key.KeyID); err != nil {
					http.Error(w, err.Error(), http.StatusTooManyRequests)
					return
				}

				// Add key info to context
				ctx := context.WithValue(r.Context(), "api_key_id", key.KeyID)
				ctx = context.WithValue(ctx, "org_id", key.OrgID)
				next.ServeHTTP(w, r.WithContext(ctx))
				return
			}

			// Check for a signed Bearer token. It must carry the tenant's user
			// and organization and verify against JWT_SECRET; anything else is
			// rejected before the request reaches a handler.
			authorization := r.Header.Get("Authorization")
			if authorization == "" {
				http.Error(w, "Missing authorization", http.StatusUnauthorized)
				return
			}

			if !strings.HasPrefix(authorization, "Bearer ") {
				http.Error(w, "Invalid authorization format", http.StatusUnauthorized)
				return
			}

			token := strings.TrimSpace(strings.TrimPrefix(authorization, "Bearer "))

			claims, err := auth.Verify(secret, token)
			if err != nil {
				http.Error(w, "Unauthorized", http.StatusUnauthorized)
				return
			}

			// A verified signature is not identity. The token must name a
			// session this server issued, and that session must still be live
			// and bound to the same tenant and user.
			session, ok := handlers.ResolveSession(db, claims)
			if !ok {
				http.Error(w, "Unauthorized", http.StatusUnauthorized)
				return
			}

			userID := "user#" + strings.TrimPrefix(strings.TrimSpace(claims.Subject), "user#")
			orgID := "org#" + strings.TrimPrefix(strings.TrimSpace(claims.OrgID), "org#")

			// Add user and session info to context
			ctx := context.WithValue(r.Context(), "user_id", userID)
			ctx = context.WithValue(ctx, "org_id", orgID)
			ctx = context.WithValue(ctx, "session_id", session.ID)

			next.ServeHTTP(w, r.WithContext(ctx))
		})
	}
}
