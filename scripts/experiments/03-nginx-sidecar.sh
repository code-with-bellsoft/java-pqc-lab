#!/usr/bin/env bash
# Experiment 03 (docs/experiments/03-nginx-sidecar.md): Hardened NGINX
# terminates inbound TLS in front of the baseline Java 21 app (plain HTTP
# behind the proxy). Outbound Java TLS is unchanged.
#
#   scripts/experiments/03-nginx-sidecar.sh
#
# One isolated Compose project with compose.yaml + compose.nginx-sidecar.yaml.
# The existing verify-tls.sh / verify-upstream.sh run with
#   LAB_COMPOSE_OVERRIDE  the experiment's Compose files for every helper
#   LAB_APP_CONNECT       dial nginx:8443 for logical host "app" (SNI, Host and
#                         verified certificate identity stay "app")
# plus experiment evidence checks. Every required check must be recorded
# exactly once as PASS. Output: results/nginx-sidecar/<id>/ (new per run).
set -euo pipefail
cd "$(dirname "$0")/../.."
export COMPOSE_PROJECT_NAME=java-pqc-nginx-sidecar APP_HOST_PORT=18443
export OPENSSL_IMAGE=java-pqc-lab/openssl:nginx-sidecar APP_IMAGE_TAG=java21-nginx-sidecar
export CERTS_DIR=results/nginx-sidecar/certs BUILDX_NO_DEFAULT_ATTESTATIONS=1
export APP_JAVA_TOOL_OPTIONS=-Djavax.net.debug=ssl:handshake   # outbound trace correlation
export LAB_COMPOSE_OVERRIDE=compose.nginx-sidecar.yaml LAB_APP_CONNECT=nginx:8443 EXPECTATIONS=nginx-sidecar
RUN_ID="$(date -u +%Y%m%dt%H%M%Sz)-$$"
export RESULTS_DIR="results/nginx-sidecar/${RUN_ID}"
export SUMMARY_FILE="${RESULTS_DIR}/summary.tsv"
mkdir -p "${RESULTS_DIR}"; : > "${SUMMARY_FILE}"
# shellcheck source=../lib.sh
source scripts/lib.sh
load_expectations
NGINX_IMAGE='bellsoft/hardened-nginx:1.30-nonroot-musl@sha256:e4f0748b209b462183b56e78bb161c036ac55dd2b0599d63f114cb07cb38a5b5'
trap 'compose down --remove-orphans > "${RESULTS_DIR}/down.log" 2>&1 || log "WARNING: compose down failed"' EXIT

# --- Build, PKI, proxy key copy, start ----------------------------------------------
log "building images (${RESULTS_DIR}/build.log)"
compose --progress plain build app upstream-compatible > "${RESULTS_DIR}/build.log" 2>&1 || die "image build failed"
OPENSSL_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "${OPENSSL_IMAGE}"); export OPENSSL_IMAGE_ID
if [[ "$(sed -n 's/^openssl_image_id=//p' "${CERTS_DIR}/.generated" 2>/dev/null)" != "${OPENSSL_IMAGE_ID}" ]]; then
  OPENSSL_IMAGE="${OPENSSL_IMAGE_ID}" scripts/generate-certs.sh --force >> "${RESULTS_DIR}/build.log" 2>&1 || die "PKI generation failed"
fi
cp "${CERTS_DIR}/.generated" "${RESULTS_DIR}/pki-marker.txt"
# Proxy-only copy of the existing lab app certificate and key: group 10001
# (NGINX's user), mode 0640. The baseline files stay as they are.
docker run --rm -i --user 0:0 -v "${LAB_CERTS_DIR}:/work" -w /work "${OPENSSL_IMAGE_ID}" sh -eu -s <<'EOS' >> "${RESULTS_DIR}/build.log" 2>&1 || die "proxy key copy failed"
mkdir -p nginx-sidecar
cp app/app.crt nginx-sidecar/server.crt
cp app/app.key nginx-sidecar/server.key
chgrp 10001 nginx-sidecar/server.key 2>/dev/null || true
chmod 0755 nginx-sidecar; chmod 0644 nginx-sidecar/server.crt; chmod 0640 nginx-sidecar/server.key
openssl x509 -noout -subject -ext subjectAltName -in nginx-sidecar/server.crt
EOS
compose up -d --force-recreate --wait --wait-timeout 120 > "${RESULTS_DIR}/up.log" 2>&1 || { tail -n 20 "${RESULTS_DIR}/up.log" >&2; die "compose up failed"; }

NGINX_CID=$(service_container nginx); APP_CID=$(service_container app)
# helper <network-or-none> <command>: busybox shell from the OpenSSL test image.
#   pid:<cid>  shares that container's PID namespace (reads its /proc/1 as UID 10001)
#   net:<name> joins that Compose network
helper() {
  case "$1" in
    pid:*) docker run --rm --pid "container:${1#pid:}" --network none -u 10001:10001 "${OPENSSL_IMAGE_ID}" sh -c "$2" ;;
    net:*) docker run --rm --network "${COMPOSE_PROJECT_NAME}_${1#net:}" -u 10002:10002 "${OPENSSL_IMAGE_ID}" sh -c "$2" ;;
  esac
}
# check <id> <description> <output file> <ERE that must match> [<ERE that must not match>]
check() {
  local out="${RESULTS_DIR}/$3"
  if [[ -s "${out}" ]] && grep -qE "$4" "${out}" && { [[ -z "${5:-}" ]] || ! grep -qE "$5" "${out}"; }; then
    record PASS "$1" "$2" "$(grep -m1 -E "$4" "${out}" | tr -d '\r' | tr '\t' ' ' | head -c 160)"
  else
    record FAIL "$1" "$2" "$(head -c 200 "${out}" 2>/dev/null | tr '\n\r\t' '   ')"
  fi
}

# --- Experiment evidence checks ---------------------------------------------------------
if wait_for_app 90; then record PASS ready "app answers /api/hello through NGINX over verified TLS" "after ${READY_ELAPSED}s"
else record FAIL ready "app answers /api/hello through NGINX over verified TLS" "outcome=${OUTCOME} http=${HTTP_STATUS}"; fi

{ docker inspect -f 'image={{.Image}}' "${NGINX_CID}"; docker image inspect -f 'repo_digests={{json .RepoDigests}}' "${NGINX_IMAGE}";
  compose exec -T nginx /usr/sbin/nginx -V 2>&1; } > "${RESULTS_DIR}/nginx-version.txt" 2>&1 || true
check nginx-version "NGINX 1.30.8 built with OpenSSL 3.5.10" nginx-version.txt 'built with OpenSSL 3\.5\.10 '
grep -q 'nginx version: nginx/1\.30\.8' "${RESULTS_DIR}/nginx-version.txt" || record FAIL nginx-version-number "nginx/1.30.8" "$(head -c 120 "${RESULTS_DIR}/nginx-version.txt")"

# Libraries mapped into the running NGINX master process.
helper "pid:${NGINX_CID}" 'awk "{print \$6}" /proc/1/maps | grep -E "lib(ssl|crypto)" | sort -u' > "${RESULTS_DIR}/nginx-libs.txt" 2>&1 || true
# /lib is a symlink to usr/lib in this image; /proc/<pid>/maps shows the canonical path.
check nginx-libs "running NGINX maps libssl.so.3 and libcrypto.so.3 (/lib -> usr/lib)" nginx-libs.txt '^/usr/lib/libssl\.so\.3$'
grep -qx '/usr/lib/libcrypto.so.3' "${RESULTS_DIR}/nginx-libs.txt" || record FAIL nginx-libcrypto "libcrypto.so.3 mapped" "$(tr '\n' ' ' < "${RESULTS_DIR}/nginx-libs.txt")"

helper "pid:${NGINX_CID}" 'for d in /proc/[0-9]*; do n=$(sed -n "s/^Name:\t//p" $d/status 2>/dev/null); [ "$n" = nginx ] && echo "pid=${d#/proc/} $(grep -E "^(Uid|Gid):" $d/status | tr "\t\n" "  ") $(tr "\0" " " < $d/cmdline)"; done' \
  > "${RESULTS_DIR}/nginx-processes.txt" 2>&1 || true
check nginx-nonroot "all NGINX processes run as 10001" nginx-processes.txt '^pid=1 Uid: 10001 10001 10001 10001' 'Uid: 0 |Uid: [0-9]+ 0 '
{ compose exec -T app id; compose exec -T app sh -c 'grep -E "^(Name|Uid|Gid):" /proc/1/status | tr "\t" " "'; } > "${RESULTS_DIR}/app-identity.txt" 2>&1 || true
check app-nonroot "Java process (PID 1) runs as 10001" app-identity.txt '^Uid: 10001 10001 10001 10001'

# Published ports: only NGINX, only on loopback.
{ compose ps -a --format '{{.Service}} {{.Publishers}}'; echo "---"; for c in $(compose ps -aq); do
    printf '%s %s\n' "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$c")" "$(docker port "$c" | tr '\n' ' ')"; done; } \
  > "${RESULTS_DIR}/port-bindings.txt" 2>&1 || true
nginx_ports=$(awk '$1 == "nginx" && NF > 1' "${RESULTS_DIR}/port-bindings.txt" | sed -n '$p')
others=$(sed -n '/^---$/,$p' "${RESULTS_DIR}/port-bindings.txt" | awk '$1 != "nginx" && $1 != "---" && NF > 1')
if [[ "${nginx_ports}" == "nginx 8443/tcp -> 127.0.0.1:${APP_HOST_PORT} " && -z "${others}" ]]; then
  record PASS only-proxy-published "only NGINX publishes a port (loopback)" "${nginx_ports% }"
else record FAIL only-proxy-published "only NGINX publishes a port (loopback)" "nginx=[${nginx_ports}] others=[${others//$'\n'/; }]"; fi

# The plaintext hop: app answers HTTP on the internal network; the probe network cannot reach it.
# -Y off: the Docker client config injects an HTTP proxy into docker run containers.
helper net:backend 'wget -Y off -q -O - http://app:8443/api/hello' > "${RESULTS_DIR}/app-http-internal.txt" 2>&1 || true
check app-http-internal "internal http://app:8443/api/hello returns the app response" app-http-internal.txt '^\{"message":"Hello from Java PQC Lab"\}$'
raw_s_client app-isolated 'if nc -z -w 3 app 8443 2>/dev/null; then echo REACHABLE; else echo UNREACHABLE; fi'
check app-isolated "independent probe cannot reach the app directly" app-isolated.stdout.txt '^UNREACHABLE$'
read_service_log app "${RESULTS_DIR}/app-startup.log" || echo "APP LOG READ ERROR" > "${RESULTS_DIR}/app-startup.log"
check app-http-listener "app's inbound listener is plain HTTP (SERVER_SSL_ENABLED=false)" app-startup.log 'Tomcat started on port 8443 \(http\)'

run_s_client api-crypto app default /api/crypto; classify_s_client api-crypto
check outbound-sunjsse "outbound HttpClient SSLContext is SunJSSE" api-crypto.stdout.txt '"httpClientSslContextProvider":\{[^}]*"name":"SunJSSE"'

# --- Existing inbound and outbound verification ------------------------------------------
rc_in=0; rc_out=0
LAB_PHASE=inbound scripts/verify-tls.sh 2> >(tee "${RESULTS_DIR}/inbound.stderr.log" >&2) || rc_in=$?
LAB_PHASE=outbound scripts/verify-upstream.sh 2> >(tee "${RESULTS_DIR}/outbound.stderr.log" >&2) || rc_out=$?

# NGINX's own view of the negotiated group (corroboration of the traces).
read_service_log nginx "${RESULTS_DIR}/nginx.log" || echo "NGINX LOG READ ERROR" > "${RESULTS_DIR}/nginx.log"
# NGINX prints the classical group as "X25519"; the word boundary keeps
# X25519MLKEM768 from satisfying the classical match.
if grep -qE 'ssl_curve=X25519MLKEM768( |$)' "${RESULTS_DIR}/nginx.log" && grep -qiE 'ssl_curve=x25519( |$)' "${RESULTS_DIR}/nginx.log"; then
  record PASS nginx-ssl-curve "NGINX access log shows X25519MLKEM768 and x25519" \
    "$(grep -o 'ssl_curve=[^ ]*' "${RESULTS_DIR}/nginx.log" | sort | uniq -c | tr -s ' ' | tr '\n' ' ')"
else record FAIL nginx-ssl-curve "NGINX access log shows X25519MLKEM768 and x25519" "$(grep -o 'ssl_curve=[^ ]*' "${RESULTS_DIR}/nginx.log" | sort -u | tr '\n' ' ')"; fi

# --- Verdict -----------------------------------------------------------------------------
EXP_IDS=(ready nginx-version nginx-libs nginx-nonroot app-nonroot only-proxy-published app-http-internal
  app-isolated app-http-listener outbound-sunjsse nginx-ssl-curve)
problems=$(check_completeness "${SUMMARY_FILE}" "${EXP_IDS[@]}" "${REQUIRED_CHECKS_INBOUND[@]}" "${REQUIRED_CHECKS_OUTBOUND[@]}" || true)
failed=$(grep -c '^FAIL' "${SUMMARY_FILE}" || true)
{
  [[ -z "${problems}" && "${failed}" == 0 && "${rc_in}" == 0 && "${rc_out}" == 0 ]] && echo verdict=PASS || echo verdict=FAIL
  echo "passed=$(grep -c '^PASS' "${SUMMARY_FILE}" || true) failed=${failed} required=$(( ${#EXP_IDS[@]} + ${#REQUIRED_CHECKS_INBOUND[@]} + ${#REQUIRED_CHECKS_OUTBOUND[@]} )) inbound_exit=${rc_in} outbound_exit=${rc_out}"
  [[ -z "${problems}" ]] || printf '%s\n' "${problems}"
} > "${RESULTS_DIR}/verdict.txt"
printf '\n  %s\n  raw output: %s\n' "$(tr '\n' ' ' < "${RESULTS_DIR}/verdict.txt")" "${RESULTS_DIR}"
grep -qx verdict=PASS "${RESULTS_DIR}/verdict.txt"
