# Image for the holebridge host (docs/cli.md#install). Build it from the repository root:
#
#   docker build -f packaging/docker/Dockerfile --build-arg VERSION=0.1.0 -t holebridge .
#
# VERSION is stamped into internal/version.Version with the same flags as scripts/release-build.sh
# (CGO_ENABLED=0, -trimpath, -ldflags "-s -w -X ..."), so the binary matches the release archives.
# The build context is filtered by packaging/docker/Dockerfile.dockerignore.
#
# Base images are pinned by digest. golang:1.25.14 is the newest 1.25 patch: go.mod says go 1.25.0
# and has no toolchain line, so any 1.25 builder satisfies it. The final image is distroless static,
# which has CA certificates and the nonroot account (UID 65532) and no shell. The only program in it
# is holebridge.
#
# Ports. The host dials out to the DHT and needs no published port for that route. The LAN route
# listens on UDP 27420 (lan.discoveryPort) and TCP 27421 (lan.port), the defaults; host.json can change them.
#   --network host (Linux; the recommended run, docs/cli.md#install): the LAN route works as it does
#     on a bare-metal install, with nothing to publish.
#   bridge networking: publish the LAN ports, -p 27420:27420/udp -p 27421:27421/tcp, or the ports
#     that host.json sets.
# The EXPOSE line documents the same ports; it does not publish them.
#
# The config directory is /config (HOLEBRIDGE_CONFIG), a volume. The host needs it owner-only: the
# directory mode 0700, owned by the process UID (HB-CONFIG-DIR-PERMS), and app.key 0600. The image
# creates /config with those, and a new named volume takes the owner and mode of the image directory.
# A bind mount does not, so its directory must be owned by UID 65532 with mode 0700.

FROM --platform=$BUILDPLATFORM golang:1.25.14-bookworm@sha256:3b4a11519ad929d1e1d261a12cff056f0c85b735253d7d861346b9c6f8b36437 AS build

ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev

ENV CGO_ENABLED=0 GOTOOLCHAIN=local
WORKDIR /src

# The module files alone first, so the module download stays cached while the source changes.
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download

COPY . .
# The license texts the release archives carry, from the vendored copies only (no npm, no node_modules). The cache
# mount is the module cache that go mod download filled above: the script runs go list on the modules.
RUN --mount=type=cache,target=/go/pkg/mod scripts/collect-licenses.sh --vendored /out
RUN --mount=type=cache,target=/go/pkg/mod --mount=type=cache,target=/root/.cache/go-build \
    GOOS="$TARGETOS" GOARCH="$TARGETARCH" \
    go build -trimpath -ldflags "-s -w -X github.com/andrewloable/HoleBridge/internal/version.Version=${VERSION}" \
      -o /out/holebridge ./cmd/holebridge

# The config directory, owner-only. Its owner and mode are set in the final stage (COPY --chown, --chmod).
RUN mkdir -m 0700 /out/config

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

ENV HOLEBRIDGE_CONFIG=/config

COPY --from=build /out/holebridge /usr/local/bin/holebridge
# The license texts: LICENSE and THIRD_PARTY_NOTICES.md, and the licenses/ tree that the release archives carry,
# which the build stage collected (scripts/collect-licenses.sh --vendored).
COPY LICENSE THIRD_PARTY_NOTICES.md /usr/share/licenses/holebridge/
COPY --from=build /out/licenses /usr/share/licenses/holebridge/licenses
COPY --from=build --chown=65532:65532 --chmod=0700 /out/config /config

VOLUME /config

# Numeric, so the owner of /config (set by number above) matches the user without a passwd lookup.
USER 65532:65532

EXPOSE 27421/tcp 27420/udp

ENTRYPOINT ["holebridge"]
CMD ["host"]
