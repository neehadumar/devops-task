# syntax=docker/dockerfile:1.10
#
# Multi-stage build:
#   1. build  - full Go toolchain (Alpine), cross-compiles a static binary.
#   2. final  - distroless/static: no shell, no package manager, ~2 MB base.
#
# The build stage runs on the *build* host's platform and cross-compiles for
# the target via GOOS/GOARCH. That makes multi-arch builds (amd64 + arm64) fast
# because nothing runs under QEMU emulation.

# Both bases are pinned by tag *and* multi-arch index digest: the tag says what
# it is, the digest makes the build reproducible. Dependabot (docker
# ecosystem) bumps tag and digest together. Keep the Go version in step with
# GO_VERSION in .github/workflows/ci.yml.
FROM --platform=$BUILDPLATFORM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS build

WORKDIR /src

# Dependency layer first so it is cached independently of source changes.
# (The module currently has zero third-party dependencies; this stays correct
# if any are added later.)
COPY go.mod ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download

COPY cmd ./cmd
COPY internal ./internal

ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
ARG COMMIT=unknown

RUN --mount=type=cache,target=/root/.cache/go-build \
    --mount=type=cache,target=/go/pkg/mod \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath \
      -ldflags="-s -w -X main.version=${VERSION} -X main.commit=${COMMIT}" \
      -o /out/server ./cmd/server

# ---------------------------------------------------------------------------
# :nonroot runs as uid/gid 65532 and contains CA certs, tzdata and /etc/passwd.
# :nonroot is a moving tag, so the digest is what actually pins it.
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5 AS final

ARG VERSION=dev
ARG COMMIT=unknown
ARG CREATED=unknown
ARG SOURCE=https://github.com/neehad/devops-task

LABEL org.opencontainers.image.title="devops-task" \
      org.opencontainers.image.description="Small Go web service for the DevOps Engineer assessment" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${COMMIT}" \
      org.opencontainers.image.created="${CREATED}" \
      org.opencontainers.image.source="${SOURCE}" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.authors="Khondaker Ahmed Neehad Umar"

COPY --from=build --chown=65532:65532 /out/server /server

ENV PORT=8080 \
    LOG_LEVEL=info \
    APP_ENV=production

USER 65532:65532
EXPOSE 8080

# No curl/wget in distroless, so the binary probes itself (-healthcheck flag).
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
  CMD ["/server", "-healthcheck"]

ENTRYPOINT ["/server"]
