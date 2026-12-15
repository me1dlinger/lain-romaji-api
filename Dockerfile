# Runtime image only: it copies an already compiled binary.
#
# The binaries are compiled by the workflow on a runner of their own
# architecture (`dart compile exe`, the same SDK the tests use) and handed to
# this build as build/lain_romaji_api-<arch>:
#
#   dart pub get
#   dart compile exe bin/lain_romaji_api.dart -o build/lain_romaji_api-amd64
#   docker build --platform linux/amd64 .
#
# Keeping compilation out of the image build means no Dart SDK is needed here
# and nothing has to be compiled under QEMU for the arm64 image.
#
# The base is Debian rather than Alpine: a compiled executable links against
# glibc, which musl cannot load. The kuromoji dictionary is embedded in the
# binary, so no data files have to be copied.
FROM debian:bookworm-slim

# Buildx sets this to the target architecture (`amd64` / `arm64`), which picks
# the matching binary; a local build defaults to the host's architecture.
ARG TARGETARCH=amd64

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates libsqlite3-0 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY build/lain_romaji_api-${TARGETARCH} /app/lain_romaji_api
COPY docs/ /app/docs/

RUN chmod +x /app/lain_romaji_api

ENV PORT=8386
ENV DATA_DIR=/app/data
ENV WORKERS=1
ENV API_KEY=admin@romaji
ENV CONFIG_FILE=/app/config.conf

EXPOSE 8386

ENTRYPOINT ["/app/lain_romaji_api"]
