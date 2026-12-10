# TableTheory Makefile

SHELL := /bin/bash

.PHONY: all build test test-unit unit-cover clean lint fmt fmt-check docker-up docker-down docker-clean integration example-integration contract-tests example-local examples-local examples-lint examples-lint-selftest examples-local-selftest examples-local-down generate-contract-models verify-generated-models generate-api-reference verify-api-reference sync-runtime-docs-site verify-runtime-docs-site verify-generative-artifacts benchmark stress test-all verify-coverage verify-go-modules verify-ci-toolchain verify-planning-docs sec rubric rubric-fast stage-theorycloud-tabletheory-subtree verify-theorycloud-tabletheory-subtree sync-theorycloud-tabletheory-subtree trigger-theorycloud-publish

# Variables
GOMOD := github.com/theory-cloud/tabletheory/v7
TOOLCHAIN := $(shell awk '/^toolchain / {print $$2}' go.mod | head -n 1)
export GOTOOLCHAIN ?= $(TOOLCHAIN)
GO_ENV_GOBIN := $(shell go env GOBIN 2>/dev/null)
GO_ENV_GOPATH := $(shell go env GOPATH 2>/dev/null)
GO_BIN_DIR := $(if $(GO_ENV_GOBIN),$(GO_ENV_GOBIN),$(GO_ENV_GOPATH)/bin)
GOLANGCI_LINT := $(GO_BIN_DIR)/golangci-lint
# The lint toolchain pin lives here, not in a CI step: CI verifies an evidence
# record and installs no linter, so the pin has to be readable by `make lint`
# and by the COM-2 guard (scripts/verify-ci-toolchain.sh) alike.
GOLANGCI_LINT_VERSION ?= v2.14.0
UNIT_PACKAGES := $(shell go list ./... | grep -v /vendor/ | grep -v /node_modules/ | grep -v /examples/ | grep -v /tests/stress | grep -v /tests/integration)
ALL_PACKAGES := $(shell go list ./... | grep -v /vendor/ | grep -v /node_modules/ | grep -v /examples/ | grep -v /tests/stress)
INTEGRATION_PACKAGES := $(shell go list ./tests/integration/...)
DYNAMODB_LOCAL_IMAGE ?= amazon/dynamodb-local:3.1.0@sha256:7ef4a2c45b58c2901e70a4f28e0953a422c2c631baaaf5e2c15e0805740c7752
# The test suites resolve DynamoDB from DYNAMODB_ENDPOINT (defaulting to the
# shared :8000 convention). docker-up resolves the same endpoint so a suite run
# on another port never silently starts a second, unused local backend.
DYNAMODB_ENDPOINT ?= http://localhost:8000
# DYNAMODB_ENDPOINT is interpolated into shell commands below, so a value carrying
# a shell metacharacter was a command-injection surface: `make docker-up
# DYNAMODB_ENDPOINT='http://localhost:8000; rm -rf ...'` ran the second command as
# part of the `if` condition list (scan row 43). The value must be a plain http(s)
# URL; anything else is refused before a recipe runs.
#
# The check uses make's own functions, so no candidate value is ever spliced into
# shell text by the check itself. Make's `$(shell ...)` expansion inside a
# command-line variable assignment happens before this line and cannot be
# prevented from a Makefile; that limit is recorded with the scan disposition.
DYNAMODB_ENDPOINT_FORBIDDEN := ; & | $ ` ' " ( ) < > { } \\ * ? ! ~ # % ^
DYNAMODB_ENDPOINT_BADCHAR := $(firstword $(strip $(foreach c,$(DYNAMODB_ENDPOINT_FORBIDDEN),$(if $(findstring $(c),$(DYNAMODB_ENDPOINT)),<$(c)>))))
DYNAMODB_ENDPOINT_SCHEME_OK := $(if $(filter http://% https://%,$(DYNAMODB_ENDPOINT)),ok)
DYNAMODB_ENDPOINT_WORD_COUNT := $(words $(DYNAMODB_ENDPOINT))
ifneq ($(DYNAMODB_ENDPOINT_BADCHAR),)
$(error DYNAMODB_ENDPOINT must be a plain http(s) URL with no shell metacharacters, got $(DYNAMODB_ENDPOINT_BADCHAR) in '$(DYNAMODB_ENDPOINT)')
endif
ifeq ($(DYNAMODB_ENDPOINT_SCHEME_OK),)
$(error DYNAMODB_ENDPOINT must start with http:// or https://, got '$(DYNAMODB_ENDPOINT)')
endif
ifneq ($(DYNAMODB_ENDPOINT_WORD_COUNT),1)
$(error DYNAMODB_ENDPOINT must be one word with no whitespace, got '$(DYNAMODB_ENDPOINT)')
endif
# Deletes below are repository-relative. Anchoring them to the directory that
# holds this Makefile is what stops `make -f /path/to/Makefile clean` (or any
# other invocation from a foreign working directory) from removing an unrelated
# project's ts/coverage, py/build or build/lambda trees.
REPO_DIR := $(patsubst %/,%,$(dir $(abspath $(firstword $(MAKEFILE_LIST)))))
DDB_LOCAL_PROBE := go run ./internal/dynamodbprobe/cmd/dynamodb-local-check -endpoint '$(DYNAMODB_ENDPOINT)'

# Default target
all: fmt lint test build

# Build the project
build:
	@echo "Building TableTheory..."
	@go build -v ./...

# Run all tests (unit + integration)
test: docker-up
	@echo "Running all tests (unit + integration)..."
	@go test -v -race -coverprofile=coverage.out -count=1 $(ALL_PACKAGES)
	@echo ""
	@echo "✅ Success All tests passed!"

# Run only unit tests (fast, no DynamoDB required)
test-unit:
	@echo "Running unit tests only..."
	@go test -v -race -coverprofile=coverage.out $(UNIT_PACKAGES)

unit-cover:
	@echo "Running offline unit coverage..."
	@go test ./... -short -coverpkg=./... -coverprofile=coverage_unit.out

verify-coverage:
	@bash scripts/verify-coverage.sh

# Run integration tests (requires DynamoDB Local)
integration: docker-up
	@echo "Running integration tests..."
	@go test -v $(INTEGRATION_PACKAGES)
	@echo "Running the example integration lane..."
	@DYNAMODB_ENDPOINT='$(DYNAMODB_ENDPOINT)' bash ./scripts/verify-example-integration.sh

# Run the example modules whose suites need a live DynamoDB. They are separate Go
# modules, so `go list ./tests/integration/...` cannot reach them: this lane is
# how `make integration` covers them. scripts/example_integration_lanes.py fails
# closed when an example module with DynamoDB-backed tests is in no lane, and
# `make rubric` runs it.
example-integration:
	@DYNAMODB_ENDPOINT='$(DYNAMODB_ENDPOINT)' bash ./scripts/verify-example-integration.sh

# Run the shared Go/TypeScript/Python contract suite (requires DynamoDB Local)
contract-tests: docker-up
	@bash scripts/verify-contract-tests.sh

# Run the checked-in Go local quickstart against DynamoDB Local.
example-local: docker-up
	@AWS_ACCESS_KEY_ID=dummy AWS_SECRET_ACCESS_KEY=dummy AWS_REGION=us-east-1 \
		DYNAMODB_ENDPOINT=$${DYNAMODB_ENDPOINT:-http://localhost:8000} \
		go run ./examples/local-quickstart

# Run every classified example against a declared local backend topology.
#
# A contained evidence run is handed that topology by the collector, which starts
# the digest-pinned backends on an internal network; on a developer machine the
# wrapper below provisions the checked-in compose profile and runs the same
# commands inside the same toolchain image. The harness itself never starts a
# container: the Lambda emulator it drives is a Linux binary from the pinned
# runtime images, so there is one execution path and it is the contained one.
examples-local:
	@python3 ./scripts/local/examples_local_backends.py

# Mutation self-tests for the harness: classification, profile validation, the
# declared-topology rules, and - where a container runtime is available - a real
# two-instance concurrency test of the provisioning wrapper.
examples-local-selftest:
	@python3 ./scripts/local/test_examples_local.py

# Enforce the four shared examples invariants (EXL-1 no unauthenticated
# mutation seam, EXL-2 no public test seam, EXL-3 no middleware bypass, EXL-4 no
# hardcoded authorized guard) on this repository's example trees. The checker
# lives in scripts/examples/lint_examples.py; the self-test below proves each
# rule still rejects a hostile fixture.
examples-lint:
	@bash ./scripts/verify-examples-lint.sh

examples-lint-selftest:
	@bash ./scripts/test-examples-lint-policy.sh

# Remove leftover harness containers and networks from any run.
examples-local-down:
	@python3 ./scripts/local/examples_local_backends.py --cleanup

# Generate and verify DMS-derived contract-runner model files.
generate-contract-models:
	@bash scripts/verify-generated-models.sh --write

verify-generated-models:
	@bash scripts/verify-generated-models.sh --check

# Generate and verify API references from Go/TypeScript/Python source.
generate-api-reference:
	@python3 scripts/generate-api-reference.py --write
	@python3 scripts/sync-runtime-docs-site.py --write

verify-api-reference:
	@python3 scripts/generate-api-reference.py --check
	@python3 scripts/sync-runtime-docs-site.py --check

# Generate and verify Jekyll site copies of package-local TS/Py runtime docs.
sync-runtime-docs-site:
	@python3 scripts/sync-runtime-docs-site.py --write

verify-runtime-docs-site:
	@python3 scripts/sync-runtime-docs-site.py --check

verify-generative-artifacts:
	@python3 scripts/verify-generative-artifacts.py

verify-doc-snippets:
	@python3 scripts/verify-doc-snippets.py

# Run benchmarks
benchmark:
	@echo "Running benchmarks..."
	@go test -bench=. -benchmem ./tests/benchmarks/...

# Run stress tests
stress:
	@echo "Running stress tests..."
	@go test -v ./tests/stress/...

# Run all tests including integration, benchmarks, and stress
test-all: docker-up
	@echo "Running all tests (unit, integration, benchmarks, stress)..."
	@go test -v -race -coverprofile=coverage.out $(ALL_PACKAGES)
	@go test -bench=. -benchmem ./tests/benchmarks/...
	@go test -v ./tests/stress/...
	@echo ""
	@echo "✅ All tests completed!"
	@echo "Note: Run 'make docker-down' to stop DynamoDB Local when done"

# Format code
fmt:
	@echo "Formatting code..."
	@go fmt ./...
	@files="$$(git ls-files '*.go' | while read -r f; do if [ -f "$$f" ]; then echo "$$f"; fi; done)"; \
	if [ -n "$$files" ]; then \
		gofmt -s -w $$files; \
	fi

fmt-check:
	@bash scripts/verify-formatting.sh --language go

# Run linters
lint:
	@echo "Running linters..."
	@bash scripts/ensure-go-lint.sh
	@"$(GOLANGCI_LINT)" run --timeout=5m --config .golangci-v2.yml ./...

# Clean build artifacts
clean:
	@echo "Cleaning..."
	@cd "$(REPO_DIR)" && rm -f -- coverage*.out coverage.html gosec.sarif
	@cd "$(REPO_DIR)" && rm -f -- py/coverage.xml py/coverage-*.txt py/coverage-*.json py/.coverage
	@cd "$(REPO_DIR)" && rm -f -- gov-infra/evidence/*-output.log gov-infra/evidence/DOC-5-parity.log
	@cd "$(REPO_DIR)" && rm -rf -- ts/coverage ts/dist py/build py/dist build/lambda
	@cd "$(REPO_DIR)" && go clean -cache

# Start DynamoDB Local
docker-up:
	@echo "Ensuring DynamoDB Local at $(DYNAMODB_ENDPOINT)..."
	@if $(DDB_LOCAL_PROBE) > /dev/null 2>&1; then \
		echo "DynamoDB Local is already running at $(DYNAMODB_ENDPOINT)"; \
	elif [ "$(DYNAMODB_ENDPOINT)" != "http://localhost:8000" ]; then \
		echo "❌ Error: DYNAMODB_ENDPOINT=$(DYNAMODB_ENDPOINT) is not answering."; \
		echo "   Start that DynamoDB Local yourself; the checked-in compose profile only publishes :8000."; \
		exit 1; \
	else \
		if [ -f docker-compose.yml ]; then \
			docker compose up -d dynamodb-local; \
		else \
			if docker ps -a --format '{{.Names}}' | grep -qx 'dynamodb-local'; then \
				docker start dynamodb-local; \
			else \
				docker run -d --name dynamodb-local -p 8000:8000 $(DYNAMODB_LOCAL_IMAGE) -jar DynamoDBLocal.jar -inMemory -sharedDb; \
			fi; \
		fi; \
	fi
	@echo "Waiting for DynamoDB Local to answer the DynamoDB protocol..."
	@for i in 1 2 3 4 5 6 7 8 9 10; do \
		if $(DDB_LOCAL_PROBE) > /dev/null 2>&1; then \
			echo "✅ DynamoDB Local is ready at $(DYNAMODB_ENDPOINT)!"; \
			break; \
		fi; \
		if [ $$i -eq 10 ]; then \
			echo "❌ Error: DynamoDB Local failed to start at $(DYNAMODB_ENDPOINT)"; \
			exit 1; \
		fi; \
		echo "  Waiting... (attempt $$i/10)"; \
		sleep 2; \
	done

# Stop DynamoDB Local
docker-down:
	@echo "Stopping DynamoDB Local..."
	@if [ -f docker-compose.yml ]; then \
		docker compose stop dynamodb-local; \
	elif docker ps --format '{{.Names}}' | grep -qx 'dynamodb-local'; then \
		docker stop dynamodb-local; \
	else \
		echo "DynamoDB Local is not running"; \
	fi

# Remove DynamoDB Local container (useful for cleanup)
docker-clean:
	@echo "Removing DynamoDB Local container..."
	@cd "$(REPO_DIR)" && if [ -n "$${COMPOSE_PROJECT_NAME:-}" ]; then \
		echo "docker-clean: refusing to run with COMPOSE_PROJECT_NAME set ($${COMPOSE_PROJECT_NAME}); the teardown would target that compose project instead of this checkout" >&2; \
		exit 1; \
	fi
	@cd "$(REPO_DIR)" && if [ -f docker-compose.yml ]; then \
		docker compose down; \
		echo "Containers removed"; \
	elif docker ps -a --format '{{.Names}}' | grep -qx 'dynamodb-local'; then \
		docker rm -f dynamodb-local; \
		echo "Container removed"; \
	else \
		echo "No dynamodb-local container found"; \
	fi

# Install development dependencies
install-tools:
	@echo "Installing development tools..."
	@GOBIN="$(GO_BIN_DIR)" go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.14.0

# Generate mocks
generate:
	@echo "Generating mocks..."
	@go generate ./...

# Check for compilation errors
check:
	@echo "Checking for compilation errors..."
	@go build -o /dev/null ./... 2>&1 | grep -E "^#|error" || echo "✅ No compilation errors"

verify-go-modules:
	@./scripts/verify-go-modules.sh

verify-ci-toolchain:
	@./scripts/verify-ci-toolchain.sh

verify-planning-docs:
	@./scripts/verify-planning-docs.sh

# Smoke test the `tabletheory init` Go scaffold against DynamoDB Local (requires Docker).
init-smoke:
	@bash ./scripts/verify-init-scaffold.sh

# Dry-run proof that the tabletheory CLI release-asset matrix builds (no publish).
cli-release-dryrun:
	@bash ./scripts/verify-cli-release-assets.sh

sec:
	@./scripts/sec-gosec.sh
	@./scripts/sec-govulncheck.sh
	@go mod verify

rubric:
	@./scripts/verify-rubric.sh

rubric-fast:
	@SKIP_INTEGRATION=true bash ./scripts/verify-rubric-fast.sh

stage-theorycloud-tabletheory-subtree:
	@bash ./scripts/stage_theorycloud_tabletheory_subtree.sh --output "$${THEORYCLOUD_TABLETHEORY_SUBTREE_OUTPUT_DIR:-/tmp/theorycloud-tabletheory-source}"

verify-theorycloud-tabletheory-subtree:
	@bash ./scripts/verify-theorycloud-tabletheory-subtree.sh "$${THEORYCLOUD_TABLETHEORY_SUBTREE_OUTPUT_DIR:-/tmp/theorycloud-tabletheory-source}"

sync-theorycloud-tabletheory-subtree:
	@bash ./scripts/sync_theorycloud_tabletheory_subtree.sh --output "$${THEORYCLOUD_TABLETHEORY_SUBTREE_OUTPUT_DIR:-/tmp/theorycloud-tabletheory-source}"

trigger-theorycloud-publish:
	@bash ./scripts/trigger_theorycloud_publish.sh

# Show test coverage in browser
coverage: test
	@echo "Generating coverage report..."
	@go tool cover -html=coverage.out

# Show coverage dashboard
coverage-dashboard:
	@bash scripts/verify-coverage.sh --dashboard

# Quick test for development (unit tests only, no race detector)
quick-test:
	@echo "Running quick tests (unit only, no race detector)..."
	@go test -short $(UNIT_PACKAGES)

# Team 1 specific targets
team1-test:
	@echo "Running Team 1 tests..."
	@go test -v ./pkg/core/... ./pkg/model/... ./pkg/types/... ./pkg/session/... ./pkg/errors/...

# Team 2 specific targets
team2-test:
	@echo "Running Team 2 tests..."
	@go test -v ./pkg/query/... ./internal/expr/... ./pkg/index/...

# Test examples separately
examples-test:
	@echo "Running example tests..."
	@go test -v ./examples/...

# Help target
help:
	@echo "TableTheory Makefile Commands:"
	@echo ""
	@echo "Build & Test:"
	@echo "  make build       - Build the project"
	@echo "  make test        - Run ALL tests (unit + integration) [STARTS DynamoDB Local]"
	@echo "  make test-unit   - Run only unit tests (fast, no Docker required)"
	@echo "  make integration - Run integration tests only (requires Docker)"
	@echo "  make contract-tests - Run Go/TypeScript/Python contract suite (requires Docker)"
	@echo "  make example-local - Start DynamoDB Local and run the Go quickstart CRUD proof"
	@echo "  make examples-local - Run every classified example against the local harness profile"
	@echo "  make examples-local-selftest - Prove the harness classification fails closed on mutations"
	@echo "  make examples-local-down - Stop the harness DynamoDB Local profile container"
	@echo "  make verify-runtime-docs-site - Check generated TS/Py site doc copies"
	@echo "  make verify-api-reference - Check generated API reference drift"
	@echo "  make verify-generative-artifacts - Check llms/vocabulary/rules artifacts"
	@echo "  make test-all    - Run all tests including benchmarks and stress tests"
	@echo "  make benchmark   - Run performance benchmarks"
	@echo "  make stress      - Run stress tests"
	@echo ""
	@echo "Code Quality:"
	@echo "  make fmt         - Format code"
	@echo "  make fmt-check   - Verify formatting is clean"
	@echo "  make lint        - Run linters"
	@echo "  make check       - Check for compilation errors"
	@echo "  make coverage    - Show test coverage in browser"
	@echo "  make coverage-dashboard - Show coverage dashboard in terminal"
	@echo "  make verify-coverage - Verify library coverage threshold"
	@echo "  make verify-go-modules - Compile all Go modules"
	@echo "  make verify-ci-toolchain - Verify CI toolchain alignment"
	@echo "  make verify-planning-docs - Verify planning docs exist"
	@echo "  make init-smoke  - Smoke test the 'tabletheory init' Go scaffold (requires Docker)"
	@echo "  make cli-release-dryrun - Cross-compile+verify the tabletheory CLI release assets (no publish)"
	@echo "  make sec         - Run security gates (gosec + govulncheck + go mod verify)"
	@echo "  make rubric      - Run full rubric gate set"
	@echo "  make rubric-fast - Run fast contributor gates (format/lint/unit/docs; no Docker)"
	@echo "  make stage-theorycloud-tabletheory-subtree - Stage the theorycloud/tabletheory subtree locally"
	@echo "  make verify-theorycloud-tabletheory-subtree - Verify the staged theorycloud/tabletheory subtree"
	@echo "  make sync-theorycloud-tabletheory-subtree - Sync the staged theorycloud/tabletheory subtree to the configured stage prefix"
	@echo "  make trigger-theorycloud-publish - Trigger the shared theorycloud publish endpoint for the configured stage"
	@echo ""
	@echo "Docker/DynamoDB:"
	@echo "  make docker-up   - Start DynamoDB Local"
	@echo "  make docker-down - Stop DynamoDB Local"
	@echo "  make docker-clean - Remove DynamoDB Local container"
	@echo ""
	@echo "Team/Specific Tests:"
	@echo "  make team1-test  - Run Team 1 specific tests"
	@echo "  make team2-test  - Run Team 2 specific tests"
	@echo "  make examples-test - Run example tests"
	@echo ""
	@echo "Lambda:"
	@echo "  make lambda-build - Build Lambda function example"
	@echo "  make lambda-test  - Test Lambda functionality"
	@echo "  make lambda-bench - Run Lambda benchmarks"
	@echo ""
	@echo "  make help        - Show this help message"

# Lambda-specific targets
LAMBDA_BUILD_FLAGS = -tags lambda -ldflags="-s -w"
GOOS = linux
GOARCH = amd64

# Build Lambda function example
lambda-build:
	@echo "Building Lambda function..."
	@mkdir -p build/lambda
	@cd examples/lambda && GOOS=$(GOOS) GOARCH=$(GOARCH) go build $(LAMBDA_BUILD_FLAGS) \
		-o ../../build/lambda/bootstrap main.go
	@cd build/lambda && zip function.zip bootstrap
	@echo "Lambda function built: build/lambda/function.zip"

# Lambda helpers live in internal/theorydb. The historical ./lambda_test.go
# path never existed in the tree; keep the public target names but run the
# tests and benchmarks where they actually live.
lambda-test:
	@echo "Running Lambda tests..."
	@go test -v ./internal/theorydb -run '^TestLambda'

# Run Lambda benchmarks
lambda-bench:
	@echo "Running Lambda benchmarks..."
	@go test -bench='^BenchmarkLambda' -benchmem ./internal/theorydb
