#!/usr/bin/env bash
# Experiment 04 (docs/experiments/04-bouncy-castle.md): Bouncy Castle 1.87
# BCJSSE for the outgoing HttpClient only, versus the SunJSSE control, on the
# same pinned Hardened Liberica 21 image, app artifact, PKI and OpenSSL image.
#
#   scripts/experiments/04-bouncy-castle.sh
#
# Reproduction settings (all set below):
#   COMPOSE_PROJECT_NAME=java-pqc-bouncy-castle APP_HOST_PORT=18443
#   OPENSSL_IMAGE=java-pqc-lab/openssl:bouncy-castle APP_IMAGE_TAG=java21-bouncy-castle
#   CERTS_DIR=results/bouncy-castle/certs LAB_COMPOSE_OVERRIDE=compose.bouncy-castle.yaml
#   LAB_PEER_CLIENT_SERVICE=openssl-control-client  APP_JAVA_TOOL_OPTIONS=-Djavax.net.debug=ssl:handshake
#   mode sunjsse: LAB_UPSTREAM_TLS_PROVIDER=sunjsse EXPECTATIONS=baseline      (ClientHello-random attribution)
#   mode bcjsse:  LAB_UPSTREAM_TLS_PROVIDER=bcjsse  EXPECTATIONS=bouncy-castle (exclusive-peer attribution)
#
# Per mode: mode checks, then the existing verify-tls.sh and verify-upstream.sh
# with a fresh summary. BCJSSE mode adds the X25519-restricted compatible peer
# and the certificate negative controls. Every required check must be recorded
# exactly once as PASS. Output: results/bouncy-castle/<id>/ (new per run).
set -euo pipefail
cd "$(dirname "$0")/../.."
export COMPOSE_PROJECT_NAME=java-pqc-bouncy-castle APP_HOST_PORT=18443
export OPENSSL_IMAGE=java-pqc-lab/openssl:bouncy-castle APP_IMAGE_TAG=java21-bouncy-castle
export CERTS_DIR=results/bouncy-castle/certs BUILDX_NO_DEFAULT_ATTESTATIONS=1
export APP_JAVA_TOOL_OPTIONS=-Djavax.net.debug=ssl:handshake
export LAB_COMPOSE_OVERRIDE=compose.bouncy-castle.yaml LAB_PEER_CLIENT_SERVICE=openssl-control-client
export LAB_UPSTREAM_TLS_PROVIDER=sunjsse
RUN_ID="$(date -u +%Y%m%dt%H%M%Sz)-$$"
RUN_DIR="results/bouncy-castle/${RUN_ID}"
export RESULTS_DIR="${RUN_DIR}" SUMMARY_FILE="${RUN_DIR}/build.tsv"
mkdir -p "${RUN_DIR}"
# shellcheck source=../lib.sh
source scripts/lib.sh
command -v unzip >/dev/null || die "unzip is required"
BASE_RUNTIME='bellsoft/hardened-liberica-runtime-container:jre-21.0.13.1_5-nonroot-musl@sha256:9ebed0e07c366debd3085d92e15ab45911e306857b6da815c477597a8fde8a7f'
APP_IMAGE="java-pqc-lab/app:${APP_IMAGE_TAG}"
export UPSTREAM_COMPATIBLE_CERT_DIR="${LAB_CERTS_DIR}/upstream-compatible"
trap 'compose down --remove-orphans >> "${RUN_DIR}/down.log" 2>&1 || log "WARNING: compose down failed"' EXIT

# --- Dependency tree, images, PKI, untrusted-CA peer credentials --------------------------
log "dependency tree and builds (${RUN_DIR}/build.log)"
# Path conversion stays on for the Maven Wrapper (lib.sh disables it for docker under Git Bash).
env -u MSYS_NO_PATHCONV -u MSYS2_ARG_CONV_EXCL ./mvnw -B --no-transfer-progress dependency:tree -Dincludes=org.bouncycastle > "${RUN_DIR}/dependency-tree.txt" 2>&1 \
  || die "dependency:tree failed"
grep -E 'org\.bouncycastle' "${RUN_DIR}/dependency-tree.txt" | sed 's/^/  /'
compose --progress plain build app upstream-compatible > "${RUN_DIR}/build.log" 2>&1 || die "image build failed"
OPENSSL_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "${OPENSSL_IMAGE}"); export OPENSSL_IMAGE_ID
if [[ "$(sed -n 's/^openssl_image_id=//p' "${CERTS_DIR}/.generated" 2>/dev/null)" != "${OPENSSL_IMAGE_ID}" ]]; then
  OPENSSL_IMAGE="${OPENSSL_IMAGE_ID}" scripts/generate-certs.sh --force >> "${RUN_DIR}/build.log" 2>&1 || die "PKI generation failed"
fi
cp "${CERTS_DIR}/.generated" "${RUN_DIR}/pki-marker.txt"
# A correctly named upstream-compatible certificate from a separate CA that the
# app does not trust. The lab CA, its key and the baseline files are untouched.
docker run --rm -i --user 0:0 -v "${LAB_CERTS_DIR}:/work" -w /work "${OPENSSL_IMAGE_ID}" sh -eu -s <<'EOS' >> "${RUN_DIR}/build.log" 2>&1 || die "untrusted CA generation failed"
umask 077; rm -rf untrusted-ca untrusted-upstream-compatible; mkdir -p untrusted-ca untrusted-upstream-compatible
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out untrusted-ca/ca.key
openssl req -x509 -new -key untrusted-ca/ca.key -sha256 -days 30 -subj "/O=java-pqc-lab/CN=UNTRUSTED test CA" \
  -addext "basicConstraints=critical,CA:TRUE,pathlen:0" -addext "keyUsage=critical,keyCertSign,cRLSign" -out untrusted-ca/ca.crt
d=untrusted-upstream-compatible
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out $d/server.key
openssl req -new -key $d/server.key -subj "/O=java-pqc-lab/CN=upstream-compatible" -out $d/server.csr
printf 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:upstream-compatible\n' > $d/ext
openssl x509 -req -in $d/server.csr -CA untrusted-ca/ca.crt -CAkey untrusted-ca/ca.key -CAcreateserial -sha256 -days 30 -extfile $d/ext -out $d/server.crt
rm -f $d/server.csr $d/ext untrusted-ca/ca.srl
chmod 0755 untrusted-ca $d; chmod 0644 $d/server.crt untrusted-ca/ca.crt
chgrp 10002 $d/server.key 2>/dev/null || true; chmod 0640 $d/server.key
openssl x509 -noout -subject -issuer -ext subjectAltName -in $d/server.crt
EOS

# --- Image checks (once: both modes run this image) ----------------------------------------
SUMMARY_FILE="${RUN_DIR}/image.tsv"; export SUMMARY_FILE; : > "${SUMMARY_FILE}"
so_list() { # image -> sorted list of shared objects in the whole image filesystem
  local cid; cid=$(docker create "$1") || return 1
  docker export "${cid}" | tar -tf - | grep -E '\.so(\.[0-9]+)*$' | sort; local rc=${PIPESTATUS[0]}
  docker rm "${cid}" >/dev/null; return "${rc}"
}
so_list "${APP_IMAGE}" > "${RUN_DIR}/app-image-so.txt" && so_list "${BASE_RUNTIME}" > "${RUN_DIR}/base-runtime-so.txt" || true
if [[ -s "${RUN_DIR}/app-image-so.txt" ]] && cmp -s "${RUN_DIR}/app-image-so.txt" "${RUN_DIR}/base-runtime-so.txt" \
   && ! grep -qiE '(^|/)lib(ssl|crypto)|tcnative' "${RUN_DIR}/app-image-so.txt"; then
  record PASS no-native-crypto "app image adds no shared libraries to the pinned runtime" "$(wc -l < "${RUN_DIR}/app-image-so.txt" | tr -d ' ') .so files, identical to the base image"
else record FAIL no-native-crypto "app image adds no shared libraries to the pinned runtime" "$(diff "${RUN_DIR}/base-runtime-so.txt" "${RUN_DIR}/app-image-so.txt" | head -c 200 | tr '\n' ' ')"; fi
cid=$(docker create "${APP_IMAGE}"); docker cp "${cid}:/app/app.jar" - | tar -xOf - app.jar > "${RUN_DIR}/app.jar"; docker rm "${cid}" >/dev/null
unzip -l "${RUN_DIR}/app.jar" | awk '{print $4}' | grep -E '^BOOT-INF/lib/bc' | sort > "${RUN_DIR}/app-jar-bc.txt" || true
if [[ "$(tr '\n' ' ' < "${RUN_DIR}/app-jar-bc.txt")" == "BOOT-INF/lib/bcprov-jdk18on-1.87.jar BOOT-INF/lib/bctls-jdk18on-1.87.jar BOOT-INF/lib/bcutil-jdk18on-1.87.jar " ]]; then
  record PASS app-jar-bc "app JAR packs exactly bcprov, bctls, bcutil 1.87" "$(tr '\n' ' ' < "${RUN_DIR}/app-jar-bc.txt")"
else record FAIL app-jar-bc "app JAR packs exactly bcprov, bctls, bcutil 1.87" "$(tr '\n' ' ' < "${RUN_DIR}/app-jar-bc.txt")"; fi
docker image inspect -f 'app_image={{.Id}} user={{.Config.User}}' "${APP_IMAGE}" > "${RUN_DIR}/app-image.txt"
sha256sum "${RUN_DIR}/app.jar" | cut -d' ' -f1 > "${RUN_DIR}/app-jar.sha256"; rm -f "${RUN_DIR}/app.jar"

# check <id> <description> <file> <ERE that must match>
check() {
  if [[ -s "${RESULTS_DIR}/$3" ]] && grep -qE "$4" "${RESULTS_DIR}/$3"; then
    record PASS "$1" "$2" "$(grep -m1 -oE "$4" "${RESULTS_DIR}/$3" | head -c 160)"
  else record FAIL "$1" "$2" "$(head -c 160 "${RESULTS_DIR}/$3" 2>/dev/null | tr '\n\r\t' '   ')"; fi
}

# check_cert_negative <id> <description> <peer cert dir> <root-cause ERE> - BCJSSE
# must refuse the peer's certificate: app HTTP 502 TLS_CERTIFICATE_REJECTED with
# the expected root cause in the app log, while the peer did send a ServerHello
# (a group was agreed), its certificate and Finished, and the client never
# finished the handshake (one Finished in the peer's trace) - so neither DNS,
# timeout nor a group mismatch. BCJSSE under HttpClient closes the connection
# without an alert the peer can read (peer: "unexpected eof while reading").
check_cert_negative() {
  local id=$1 desc=$2 cause=$4 why="" r rec count
  export UPSTREAM_COMPATIBLE_CERT_DIR="$3"
  r=$(fresh_peer upstream-compatible) || { record FAIL "${id}" "${desc}" "fresh-peer: ${r}"; return 0; }
  echo "before $(peer_exclusive upstream-compatible)" > "${RESULTS_DIR}/${id}.peer-exclusive.txt"
  # Only app log lines written after this point are evaluated.
  local app_before=0
  read_service_log app "${RESULTS_DIR}/${id}.app-log-before.txt" && app_before=$(wc -l < "${RESULTS_DIR}/${id}.app-log-before.txt" | tr -d ' ')
  rm -f "${RESULTS_DIR}/${id}.app-log-before.txt"
  run_s_client "${id}" app default "/api/upstream?target=compatible"
  echo "after $(peer_exclusive upstream-compatible)" >> "${RESULTS_DIR}/${id}.peer-exclusive.txt"
  classify_s_client "${id}"
  wait_peer_connections upstream-compatible "${RESULTS_DIR}/${id}.upstream-trace.txt" "${RESULTS_DIR}/${id}.upstream-parsed.txt" || why+=" log-read-error"
  if read_service_log app "${RESULTS_DIR}/${id}.app-log-all.txt"; then
    tail -n +"$(( app_before + 1 ))" "${RESULTS_DIR}/${id}.app-log-all.txt" > "${RESULTS_DIR}/${id}.app-log.txt"
    rm -f "${RESULTS_DIR}/${id}.app-log-all.txt"
  else why+=" app-log-read-error"; : > "${RESULTS_DIR}/${id}.app-log.txt"; fi
  count=$(wc -l < "${RESULTS_DIR}/${id}.upstream-parsed.txt" 2>/dev/null | tr -d ' ' || echo 0)
  rec=$(head -n 1 "${RESULTS_DIR}/${id}.upstream-parsed.txt" 2>/dev/null || true)
  [[ "${OUTCOME}" == HANDSHAKE_OK ]] || why+=" call-to-app(${OUTCOME})"
  [[ "${HTTP_STATUS}" == 502 ]] || why+=" http(${HTTP_STATUS})!=502"
  grep -q '"failure":"TLS_CERTIFICATE_REJECTED"' "${RESULTS_DIR}/${id}.stdout.txt" || why+=" json-failure-category"
  grep -qE "Upstream 'compatible' \(.*category=TLS_CERTIFICATE_REJECTED" "${RESULTS_DIR}/${id}.app-log.txt" || why+=" app-log"
  [[ "${count}" == 1 ]] || why+=" peer-connections(${count})"
  [[ "$(grep -c '^\(before\|after\) exclusive=yes ' "${RESULTS_DIR}/${id}.peer-exclusive.txt")" == 2 ]] || why+=" peer-not-exclusive"
  [[ "$(field "${rec}" selected)" != "-" ]] || why+=" no-serverhello(group-mismatch?)"
  [[ "$(field "${rec}" finished)" == 1 ]] || why+=" peer-finished($(field "${rec}" finished))!=1(server-only)"
  grep -qE "Upstream 'compatible' \(.*category=TLS_CERTIFICATE_REJECTED.*rootCause=${cause}" "${RESULTS_DIR}/${id}.app-log.txt" \
    || why+=" root-cause-not(${cause})"
  local detail; detail=$(grep -oE '"detail":"[^"]*"' "${RESULTS_DIR}/${id}.stdout.txt" | head -c 140 || true)
  local ev="http=${HTTP_STATUS} server_selected=$(field "${rec}" selected) peer_finished=$(field "${rec}" finished) peer_reason=$(field "${rec}" reasons) root_cause=$(grep -oE "rootCause=[^:]*: [^,]{0,80}" "${RESULTS_DIR}/${id}.app-log.txt" | tail -n 1 || true)"
  if [[ -z "${why}" ]]; then record PASS "${id}" "${desc}" "${ev}"; else record FAIL "${id}" "${desc}" "${ev} |${why}"; fi
  export UPSTREAM_COMPATIBLE_CERT_DIR="${LAB_CERTS_DIR}/upstream-compatible"
}

# run_mode <sunjsse|bcjsse> - returns non-zero unless every required check passed.
run_mode() {
  local m=$1 dir="${RUN_DIR}/$1"
  export RESULTS_DIR="${dir}" SUMMARY_FILE="${dir}/summary.tsv" LAB_UPSTREAM_TLS_PROVIDER="${m}"
  mkdir -p "${dir}"; : > "${SUMMARY_FILE}"
  local ids=(ready app-nonroot tomcat-jsse client-provider) want
  if [[ "${m}" == sunjsse ]]; then export EXPECTATIONS=baseline LAB_OUTBOUND_ATTRIBUTION=jsse-random; want=SunJSSE
  else export EXPECTATIONS=bouncy-castle LAB_OUTBOUND_ATTRIBUTION=exclusive-peer; want=BCJSSE
    ids+=(up-java-compatible-x25519-only cert-san-mismatch cert-untrusted-ca cert-restored); fi
  load_expectations
  printf '\n\033[1m== Mode %s (expectations %s, attribution %s)\033[0m\n' "${m}" "${EXPECTATIONS}" "${LAB_OUTBOUND_ATTRIBUTION}"
  compose up -d --force-recreate --wait --wait-timeout 120 > "${dir}/up.log" 2>&1 || { tail -n 20 "${dir}/up.log" >&2; return 1; }

  if wait_for_app 90; then record PASS ready "app answers /api/hello over verified TLS" "after ${READY_ELAPSED}s"
  else record FAIL ready "app answers /api/hello over verified TLS" "outcome=${OUTCOME} http=${HTTP_STATUS}"; fi
  { compose exec -T app id; compose exec -T app sh -c 'grep -E "^(Name|Uid):" /proc/1/status | tr "\t" " "'; } > "${dir}/app-identity.txt" 2>&1 || true
  check app-nonroot "Java process (PID 1) runs as 10001" app-identity.txt '^Uid: 10001 10001 10001 10001'
  read_service_log app "${dir}/app-startup.log" || echo "APP LOG READ ERROR" > "${dir}/app-startup.log"
  check tomcat-jsse "inbound Tomcat connector is JSSE" app-startup.log 'Connector \[https-jsse-nio-8443\]'
  run_s_client api-crypto app default /api/crypto; classify_s_client api-crypto
  check client-provider "outgoing HttpClient SSLContext is ${want}" api-crypto.stdout.txt "\"httpClientSslContextProvider\":\\{[^}]*\"name\":\"${want}\""

  local rc_in=0 rc_out=0
  LAB_PHASE=inbound scripts/verify-tls.sh 2> >(tee "${dir}/inbound.stderr.log" >&2) || rc_in=$?
  LAB_PHASE=outbound scripts/verify-upstream.sh 2> >(tee "${dir}/outbound.stderr.log" >&2) || rc_out=$?

  if [[ "${m}" == bcjsse ]]; then
    # Separate run of the compatible peer restricted to X25519.
    export UPSTREAM_COMPATIBLE_GROUPS=X25519
    check_java_upstream up-java-compatible-x25519-only "BCJSSE -> compatible peer restricted to X25519" compatible success:x25519
    unset UPSTREAM_COMPATIBLE_GROUPS
    check_cert_negative cert-san-mismatch "BCJSSE refuses lab-CA peer with SAN upstream-hybrid-only" "${LAB_CERTS_DIR}/upstream-hybrid-only" 'java.security.cert.CertificateException: No subject alternative name found matching domain name upstream-compatible'
    check_cert_negative cert-untrusted-ca "BCJSSE refuses correctly named peer from an untrusted CA" "${LAB_CERTS_DIR}/untrusted-upstream-compatible" 'java.security.cert.CertPathBuilderException'
    check_java_upstream cert-restored "BCJSSE -> compatible peer with valid credentials restored" compatible success:X25519MLKEM768
  fi

  local problems failed
  problems=$(check_completeness "${SUMMARY_FILE}" "${ids[@]}" "${REQUIRED_CHECKS_INBOUND[@]}" "${REQUIRED_CHECKS_OUTBOUND[@]}" || true)
  failed=$(grep -c '^FAIL' "${SUMMARY_FILE}" || true)
  {
    [[ -z "${problems}" && "${failed}" == 0 && "${rc_in}" == 0 && "${rc_out}" == 0 ]] && echo verdict=PASS || echo verdict=FAIL
    echo "passed=$(grep -c '^PASS' "${SUMMARY_FILE}" || true) failed=${failed} required=$(( ${#ids[@]} + ${#REQUIRED_CHECKS_INBOUND[@]} + ${#REQUIRED_CHECKS_OUTBOUND[@]} )) inbound_exit=${rc_in} outbound_exit=${rc_out}"
    [[ -z "${problems}" ]] || printf '%s\n' "${problems}"
  } > "${dir}/verdict.txt"
  printf '\n  Mode %s: %s\n' "${m}" "$(tr '\n' ' ' < "${dir}/verdict.txt")"
  compose down --remove-orphans >> "${RUN_DIR}/down.log" 2>&1 || true
  grep -qx verdict=PASS "${dir}/verdict.txt"
}

image_ok=true
{ check_completeness "${RUN_DIR}/image.tsv" no-native-crypto app-jar-bc >/dev/null && ! grep -q '^FAIL' "${RUN_DIR}/image.tsv"; } || image_ok=false
run_mode sunjsse || die "SunJSSE control failed - see ${RUN_DIR}/sunjsse (BCJSSE mode not run)"
run_mode bcjsse || die "BCJSSE mode failed - see ${RUN_DIR}/bcjsse"
${image_ok} || die "image checks failed - see ${RUN_DIR}/image.tsv"
echo "experiment 04 PASS: ${RUN_DIR} (same image $(cut -d' ' -f1 "${RUN_DIR}/app-image.txt") and JAR $(cat "${RUN_DIR}/app-jar.sha256") in both modes)"
