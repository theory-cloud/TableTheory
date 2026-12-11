# syntax=docker/dockerfile:1
# Purpose: one member of the digest-pinned toolchain image family.
#
# The gate set spans Go, Node, Python, three runtime floors and a Linux floor, so
# a contained run needs an image per profile rather than one image the run happens
# to find. Every layer of this file is an input the lock pins:
#
#   * the base images are pulled by index digest (linux/arm64 manifest);
#   * the Go toolchain is the repository's own pin (go.mod toolchain), downloaded
#     and verified by sha256 instead of inheriting the base image's patch level;
#   * Node and Python are copied from their pinned slim images, and uv from the
#     pinned astral image;
#   * the linters are installed at the versions the rubric pins, and their
#     identity is re-asserted at run time through `go version -m`;
#   * ripgrep and jq are the pinned release binaries, verified by sha256.
#
# Nothing is installed with a package manager, so a build does not depend on a
# moving distribution index: the same lock builds the same toolchain on another
# host, which is what lets the encoded CI producer build it rather than trust one.

ARG GO_BASE=golang:1.27-bookworm@sha256:d4287285014a0f2664e06158c254c19ac707abbdc2120e66cf6a5b6b6d29ed8f
ARG NODE_BASE=node:24-bookworm-slim@sha256:f3690d9da7fcdea20facb2f14f08cbd0f6e442164d8b4bae44f11e850597b48f
ARG PYTHON_BASE=python:3.14-slim-bookworm@sha256:b295aff0442bf828c71e01c8e6f4eab2076635fd84acc31099132efda6baffb7
ARG UV_BASE=ghcr.io/astral-sh/uv:0.9.26@sha256:9a23023be68b2ed09750ae636228e903a54a05ea56ed03a934d00fe9fbeded4b

FROM ${PYTHON_BASE} AS python
FROM ${NODE_BASE} AS node
FROM ${UV_BASE} AS uv

FROM ${GO_BASE}

ARG GO_VERSION=1.27.5
ARG GO_SHA256_ARM64=6646f0fca41f88090aef3ebbfc2b93a80b33c329f16f8a140302809eea0ebbdb
ARG GO_SHA256_AMD64=174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91
ARG GOLANGCI_LINT_VERSION=v2.14.0
ARG GOLANGCI_LINT_MODULE=github.com/golangci/golangci-lint/v2/cmd/golangci-lint
ARG GOSEC_VERSION=v2.29.1-0.20261005092323-d2b649ec0182
ARG GOSEC_MODULE=github.com/securego/gosec/v2/cmd/gosec
ARG GOVULNCHECK_VERSION=v1.8.0
ARG GOVULNCHECK_MODULE=golang.org/x/vuln/cmd/govulncheck
ARG RIPGREP_VERSION=16.0.0
ARG RIPGREP_URL=https://github.com/BurntSushi/ripgrep/releases/download/16.0.0/ripgrep-16.0.0-aarch64-unknown-linux-gnu.tar.gz
ARG RIPGREP_SHA256=0b0bddcfaf42be1f3c56bf929d70defd1a2d96f2577aecbd7029a3734ddb4740
ARG JQ_VERSION=1.8.2
ARG JQ_URL=https://github.com/jqlang/jq/releases/download/jq-1.8.2/jq-linux-arm64
ARG JQ_SHA256=8b85c817833814ddca00a144c33705546355afccf0cf39b188f3cdb48b852309
ARG LOCK_DIGEST=unbuilt
ARG PROFILE=default

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    SOURCE_DATE_EPOCH=0

# Node and Python from their pinned images: the trees are self-consistent, and
# copying /usr/local wholesale keeps each interpreter's own stdlib and shared
# objects together with it.
COPY --from=python /usr/local /usr/local
COPY --from=node /usr/local /usr/local
COPY --from=uv /uv /usr/local/bin/uv
COPY --from=uv /uvx /usr/local/bin/uvx

# The repository's Go pin, verified, replacing the base image's patch level.
RUN set -eu; \
    arch="$(uname -m)"; \
    case "${arch}" in \
      aarch64|arm64) go_sha="${GO_SHA256_ARM64}"; go_arch="arm64" ;; \
      x86_64|amd64) go_sha="${GO_SHA256_AMD64}"; go_arch="amd64" ;; \
      *) echo "unsupported build architecture ${arch}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL --retry 5 --retry-delay 2 -o /tmp/go.tgz "https://go.dev/dl/go${GO_VERSION}.linux-${go_arch}.tar.gz"; \
    echo "${go_sha}  /tmp/go.tgz" | sha256sum -c -; \
    rm -rf /usr/local/go; \
    tar -C /usr/local -xzf /tmp/go.tgz; \
    rm -f /tmp/go.tgz; \
    touch -d @0 /usr/local/go/bin/go /usr/local/go/bin/gofmt 2>/dev/null || true; \
    /usr/local/go/bin/go version

RUN set -eu; \
    curl -fsSL --retry 5 --retry-delay 2 -o /tmp/rg.tgz "${RIPGREP_URL}"; \
    echo "${RIPGREP_SHA256}  /tmp/rg.tgz" | sha256sum -c -; \
    mkdir -p /tmp/rg; \
    tar -C /tmp/rg -xzf /tmp/rg.tgz; \
    install -m 0755 "/tmp/rg/ripgrep-${RIPGREP_VERSION}-aarch64-unknown-linux-gnu/rg" /usr/local/bin/rg; \
    rm -rf /tmp/rg /tmp/rg.tgz; \
    curl -fsSL --retry 5 --retry-delay 2 -o /usr/local/bin/jq "${JQ_URL}"; \
    echo "${JQ_SHA256}  /usr/local/bin/jq" | sha256sum -c -; \
    chmod 0755 /usr/local/bin/jq; \
    rg --version | head -n1; \
    jq --version

# The linters at the versions the rubric pins. The module cache they need is
# discarded with the build, and the run-time guard re-reads the module version
# from each binary rather than trusting PATH.
RUN set -eu; \
    export GOBIN=/usr/local/bin GOPATH=/tmp/gopath GOCACHE=/tmp/gocache GOTOOLCHAIN=local; \
    go install "${GOLANGCI_LINT_MODULE}@${GOLANGCI_LINT_VERSION}"; \
    go install "${GOSEC_MODULE}@${GOSEC_VERSION}"; \
    go install "${GOVULNCHECK_MODULE}@${GOVULNCHECK_VERSION}"; \
    rm -rf /tmp/gopath /tmp/gocache; \
    golangci-lint --version; \
    gosec -version 2>/dev/null | head -n2 || true; \
    govulncheck -version 2>/dev/null | head -n3 || true

# The runtime-floor profiles keep the image's own node/python major and only ever
# add the other toolchains, so a floor cannot silently run on the wrong major.
RUN set -eu; \
    python3 -VV; \
    node --version; \
    npm --version; \
    git --version; \
    gcc --version | head -n1; \
    make --version | head -n1

# The AWS Lambda emulator and runtime clients, extracted from their digest-pinned
# images by scripts/evidence/build-toolchains.sh. A contained examples run executes
# handlers under this emulator with no container runtime of its own; the harness
# verifies the tree against its identity document before it runs anything.
COPY lambda /opt/lambda

LABEL tt.toolchain.lock="${LOCK_DIGEST}" \
      tt.toolchain.profile="${PROFILE}" \
      tt.toolchain.go="${GO_VERSION}" \
      tt.toolchain.golangci-lint="${GOLANGCI_LINT_VERSION}" \
      tt.toolchain.gosec="${GOSEC_VERSION}" \
      tt.toolchain.govulncheck="${GOVULNCHECK_VERSION}" \
      tt.toolchain.uv="0.9.26"

ENV GOTOOLCHAIN=local \
    PYTHONDONTWRITEBYTECODE=1

# A place for the run to keep scratch state that must survive the container but
# must never be the host's: the runner mounts the workspace over /work.
WORKDIR /work
CMD ["bash"]
