#!/usr/bin/env bash
# Generate the LOCAL TEST PKI for java-pqc-lab.
#
#   scripts/generate-certs.sh           # generate if certs/ is not yet populated
#   scripts/generate-certs.sh --force   # wipe and regenerate everything
#   CERTS_DIR=<dir> scripts/generate-certs.sh   # separate PKI for an isolated run
#
# Everything produced here is for local testing only: a throw-away CA, ECDSA
# P-256 server certificates and randomly generated keystore passwords.
# Certificates are intentionally classical - the lab studies hybrid key
# establishment, not post-quantum signatures.
#
# Tools run inside containers (the OpenSSL test image and the Liberica JDK 21
# build image for keytool), so no particular OpenSSL or Java version is
# required on the host.
#
# Output layout (certs/ is Git-ignored):
#   ca/ca.key                        CA private key   (owner only, never mounted)
#   ca/ca.crt                        CA certificate   (mounted into openssl-client)
#   app/app.p12                      Spring Boot server keystore (PKCS12)
#   app/truststore.p12               Java client truststore with the lab CA (PKCS12)
#   app/keystore-password            password for app.p12
#   app/truststore-password          password for truststore.p12
#   app/app.crt, app/app.key         PEM copies of the app certificate/key
#   upstream-compatible/server.{crt,key}
#   upstream-hybrid-only/server.{crt,key}
#
# Permissions: files are owned by the invoking host user. Files a container
# must read are group-owned by that container's group (app: 10001, OpenSSL
# servers: 10002) with mode 0640, so private keys are never world-readable.
# (Docker Desktop on Windows/macOS emulates bind-mount ownership; the modes
# are only enforced on Linux hosts.)
source "$(dirname "$0")/lib.sh"

APP_GID=10001        # appuser in the Hardened Liberica Runtime Container
OPENSSL_GID=10002    # tlstest in docker/openssl.Dockerfile
CA_DAYS=365
LEAF_DAYS=90

force=false
[[ "${1:-}" == "--force" ]] && force=true

marker="${CERTS_DIR}/.generated"
if [[ -f "${marker}" && "${force}" == false ]]; then
  log "certs/ already populated (use --force to regenerate)"
  exit 0
fi

command -v docker >/dev/null || die "docker is required"
if ! docker image inspect "${OPENSSL_IMAGE}" >/dev/null 2>&1; then
  log "building ${OPENSSL_IMAGE}"
  docker build -q -f "${ROOT_DIR_DOCKER}/docker/openssl.Dockerfile" -t "${OPENSSL_IMAGE}" "${ROOT_DIR_DOCKER}/docker" >/dev/null
fi
# Pin the image by ID for every step below and record it in the marker, so a
# run can verify that PKI, peers and client used the same OpenSSL build.
OPENSSL_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "${OPENSSL_IMAGE}")
log "using OpenSSL image ${OPENSSL_IMAGE} (${OPENSSL_IMAGE_ID})"

mkdir -p "${CERTS_DIR}"
# Remove previous output (everything except the placeholder file kept in Git).
find "${CERTS_DIR}" -mindepth 1 ! -name .gitkeep -exec rm -rf {} + 2>/dev/null || true

CERTS_MOUNT="$(host_path "${CERTS_DIR}"):/work"
HOST_UID="$(id -u)"; HOST_GID="$(id -g)"

# --- 1. CA, server keys and certificates, server keystore (OpenSSL) ----------
log "generating CA and server certificates (OpenSSL container)"
docker run --rm -i --user 0:0 -v "${CERTS_MOUNT}" -w /work \
  -e CA_DAYS="${CA_DAYS}" -e LEAF_DAYS="${LEAF_DAYS}" \
  "${OPENSSL_IMAGE_ID}" sh -eu -s <<'EOS'
umask 077
mkdir -p ca app upstream-compatible upstream-hybrid-only

newkey() { openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1"; }

newkey ca/ca.key
openssl req -x509 -new -key ca/ca.key -sha256 -days "$CA_DAYS" \
  -subj "/O=java-pqc-lab/CN=java-pqc-lab LOCAL TEST CA - DO NOT TRUST" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
  -addext "keyUsage=critical,keyCertSign,cRLSign" \
  -addext "subjectKeyIdentifier=hash" \
  -out ca/ca.crt

issue() { # dir file-stem common-name subjectAltName
  dir=$1 stem=$2 cn=$3 san=$4
  newkey "$dir/$stem.key"
  openssl req -new -key "$dir/$stem.key" -subj "/O=java-pqc-lab/CN=$cn" -out "$dir/$stem.csr"
  cat > "$dir/$stem.ext" <<EOF
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature
extendedKeyUsage=serverAuth
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
subjectAltName=$san
EOF
  openssl x509 -req -in "$dir/$stem.csr" -CA ca/ca.crt -CAkey ca/ca.key \
    -CAcreateserial -sha256 -days "$LEAF_DAYS" -extfile "$dir/$stem.ext" \
    -out "$dir/$stem.crt"
  rm -f "$dir/$stem.csr" "$dir/$stem.ext"
  openssl verify -CAfile ca/ca.crt "$dir/$stem.crt"
}

# SANs match the Docker Compose service names; the app is also reachable
# from the host through the published localhost:8443 port.
issue app                  app    app                  "DNS:app,DNS:localhost,IP:127.0.0.1"
issue upstream-compatible  server upstream-compatible  "DNS:upstream-compatible"
issue upstream-hybrid-only server upstream-hybrid-only "DNS:upstream-hybrid-only"
rm -f ca/ca.srl

# Random local-only passwords (no trailing newline: Spring's configtree reads the file verbatim).
openssl rand -hex 24 | tr -d '\n' > app/keystore-password
openssl rand -hex 24 | tr -d '\n' > app/truststore-password

# Spring Boot server keystore: key + leaf + CA chain.
openssl pkcs12 -export -name app \
  -inkey app/app.key -in app/app.crt -certfile ca/ca.crt \
  -passout file:app/keystore-password -out app/app.p12
EOS

# --- 2. Java truststore (keytool from Liberica JDK 21) -------------------------
log "creating Java truststore (keytool in Liberica JDK 21 container)"
docker run --rm --user 0:0 -v "${CERTS_MOUNT}" -w /work --entrypoint sh \
  "${JDK_BUILD_IMAGE}" -euc '
keytool -importcert -noprompt -alias java-pqc-lab-ca -file ca/ca.crt \
  -keystore app/truststore.p12 -storetype PKCS12 -storepass:file app/truststore-password >/dev/null
echo "truststore entries:"; keytool -list -keystore app/truststore.p12 -storetype PKCS12 -storepass:file app/truststore-password | grep -i entry
echo "keystore entries:";   keytool -list -keystore app/app.p12        -storetype PKCS12 -storepass:file app/keystore-password   | grep -i entry'

# --- 3. Ownership and permissions ---------------------------------------------
log "applying ownership and permissions"
docker run --rm -i --user 0:0 -v "${CERTS_MOUNT}" -w /work \
  -e HOST_UID="${HOST_UID}" -e HOST_GID="${HOST_GID}" \
  -e APP_GID="${APP_GID}" -e OPENSSL_GID="${OPENSSL_GID}" \
  "${OPENSSL_IMAGE_ID}" sh -eu -s <<'EOS'
chown -R "$HOST_UID:$HOST_GID" ca app upstream-compatible upstream-hybrid-only 2>/dev/null \
  || echo "warning: chown not supported on this bind mount" >&2
chmod 0755 ca app upstream-compatible upstream-hybrid-only
chmod 0600 ca/ca.key
chmod 0644 ca/ca.crt app/app.crt upstream-*/server.crt
chmod 0600 app/app.key   # PEM copy for manual inspection only, not mounted
# Readable by the consuming container's group, never by "other".
chgrp "$APP_GID" app/app.p12 app/truststore.p12 app/keystore-password app/truststore-password 2>/dev/null || true
chmod 0640       app/app.p12 app/truststore.p12 app/keystore-password app/truststore-password
chgrp "$OPENSSL_GID" upstream-compatible/server.key upstream-hybrid-only/server.key 2>/dev/null || true
chmod 0640           upstream-compatible/server.key upstream-hybrid-only/server.key
EOS

printf 'generated=%s\nopenssl_image=%s\nopenssl_image_id=%s\n' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${OPENSSL_IMAGE}" "${OPENSSL_IMAGE_ID}" > "${marker}"
log "certificates written to ${CERTS_DIR} (LOCAL TESTING ONLY)"
