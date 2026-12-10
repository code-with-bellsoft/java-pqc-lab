# syntax=docker/dockerfile:1
#
# Independent OpenSSL test image for java-pqc-lab.
#
# Used as (1) a TLS test client, (2) a "compatible" TLS server that accepts
# hybrid and classical groups and (3) a "hybrid-only" TLS server.
# It is deliberately separate from the Java application image.
#
# Base: Alpaquita Linux "stream" (musl), which ships OpenSSL 3.5.x in its
# supported core repository, so OpenSSL is not compiled from source.
ARG OPENSSL_BASE_IMAGE=bellsoft/alpaquita-linux-base:stream-musl@sha256:40bbef4bb02519a1f8065886c2edac21d862cca45edfb9fa90fbb53944e436b0
FROM ${OPENSSL_BASE_IMAGE}

# Pinned package versions (Alpaquita keeps previous builds in its repository).
#   openssl   - CLI (libssl3/libcrypto3 are pulled in at the same version)
#   coreutils - GNU timeout (exit code 124 on expiry, used to bound every test)
ARG OPENSSL_VERSION=3.5.10-r0
ARG COREUTILS_VERSION=9.11-r1
RUN apk add --no-cache \
        "openssl=${OPENSSL_VERSION}" \
        "libssl3=${OPENSSL_VERSION}" \
        "libcrypto3=${OPENSSL_VERSION}" \
        "coreutils=${COREUTILS_VERSION}" \
 && addgroup -g 10002 tlstest \
 && adduser -D -H -u 10002 -G tlstest -s /sbin/nologin tlstest \
 && openssl version

USER 10002:10002
WORKDIR /tmp
ENTRYPOINT []
CMD ["openssl", "version", "-a"]
