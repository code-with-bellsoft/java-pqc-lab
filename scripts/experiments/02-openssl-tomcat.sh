#!/usr/bin/env bash
# Experiment 02 (docs/experiments/02-openssl-tomcat.md): OpenSSL and embedded
# Tomcat on the standard Liberica JRE 21 runtime, two stages run serially in
# one isolated Compose project with the same OpenSSL test image, PKI and
# upstream group policies.
#
#   scripts/experiments/02-openssl-tomcat.sh
#
#   Stage A  image stage-a: OpenSSL toolkit installed, Tomcat on SunJSSE
#            (EXPECTATIONS=baseline). Stage B runs only if Stage A passes.
#   Stage B  image stage-b: + Tomcat Native, connector on OpenSSL
#            (LAB_TOMCAT_TLS_IMPLEMENTATION=openssl, EXPECTATIONS=openssl-tomcat)
#
# Per stage: stage evidence checks (below), then the existing
# scripts/verify-tls.sh and scripts/verify-upstream.sh with a fresh summary.
# Every required check must be recorded exactly once as PASS. Finally the
# stages are compared: same app JAR (validated, SHA-256), Java runtime, CLI
# packages, PKI and OpenSSL test image.
# Output: results/openssl-tomcat/<compare id>/ (new for every invocation).
# The baseline runner (scripts/run-all-tests.sh) is unchanged and not used
# here: it asserts that OpenSSL is absent and the connector is JSSE.
set -euo pipefail
cd "$(dirname "$0")/../.."
export COMPOSE_PROJECT_NAME=java-pqc-openssl-tomcat APP_HOST_PORT=18443
export OPENSSL_IMAGE=java-pqc-lab/openssl:openssl-tomcat
export CERTS_DIR=results/openssl-tomcat/certs BUILDX_NO_DEFAULT_ATTESTATIONS=1
export APP_JAVA_TOOL_OPTIONS=-Djavax.net.debug=ssl:handshake   # rejection evidence + outbound correlation
COMPARE_ID="$(date -u +%Y%m%dt%H%M%Sz)-$$"
COMPARE_DIR="results/openssl-tomcat/${COMPARE_ID}"
export RESULTS_DIR="${COMPARE_DIR}" SUMMARY_FILE="${COMPARE_DIR}/build.tsv"
mkdir -p "${COMPARE_DIR}"
# shellcheck source=../lib.sh
source scripts/lib.sh
command -v unzip >/dev/null || die "unzip is required"

compose_exp() { docker compose --project-directory "${ROOT_DIR_DOCKER}" -f "${ROOT_DIR_DOCKER}/compose.yaml" \
  -f "${ROOT_DIR_DOCKER}/compose.openssl-tomcat.yaml" "$@"; }
cleanup() { compose down --remove-orphans > "${COMPARE_DIR}/down.log" 2>&1 || log "WARNING: compose down failed"; }
trap cleanup EXIT

ARTIFACT="java-pqc-lab/app-artifact:openssl-tomcat-${COMPARE_ID}"
IMG_A="java-pqc-lab/app:openssl-stage-a" IMG_B="java-pqc-lab/app:openssl-stage-b"

# --- Build: OpenSSL test image, PKI, one app artifact, two stage images -----------
log "building OpenSSL test image, app artifact and stage images (${COMPARE_DIR}/build.log)"
compose --progress plain build upstream-compatible > "${COMPARE_DIR}/build.log" 2>&1 || die "OpenSSL image build failed"
OPENSSL_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "${OPENSSL_IMAGE}"); export OPENSSL_IMAGE_ID
if [[ "$(sed -n 's/^openssl_image_id=//p' "${CERTS_DIR}/.generated" 2>/dev/null)" != "${OPENSSL_IMAGE_ID}" ]]; then
  OPENSSL_IMAGE="${OPENSSL_IMAGE_ID}" scripts/generate-certs.sh --force >> "${COMPARE_DIR}/build.log" 2>&1 || die "PKI generation failed"
fi
cp "${CERTS_DIR}/.generated" "${COMPARE_DIR}/pki-marker.txt"
docker build --progress plain --target build -t "${ARTIFACT}" -f "${ROOT_DIR_DOCKER}/docker/app.Dockerfile" "${ROOT_DIR_DOCKER}" \
  >> "${COMPARE_DIR}/build.log" 2>&1 || die "app artifact build failed"
# The stage layers are rebuilt without cache: a cached COPY layer can hold a
# different JAR of the same size (found in experiment 01). Tomcat Native's
# build stage stays cached.
for t in a b; do
  img=IMG_${t^^}
  docker build --progress plain --target "stage-${t}" --no-cache-filter stage-a,stage-b \
    --build-arg APP_JAR_IMAGE="${ARTIFACT}" -t "${!img}" \
    -f "${ROOT_DIR_DOCKER}/docker/app-openssl.Dockerfile" "${ROOT_DIR_DOCKER}/docker" \
    >> "${COMPARE_DIR}/build.log" 2>&1 || die "stage-${t} image build failed"
done

# jar_sha <image> <path> - SHA-256 of a validated JAR; fails on any error.
jar_sha() {
  local cid tmp rc=0
  tmp=$(mktemp -d); mkdir "${tmp}/x"
  cid=$(docker create "$1") || { rm -rf "${tmp}"; return 1; }
  docker cp "${cid}:$2" - > "${tmp}/j.tar" && tar -xf "${tmp}/j.tar" -C "${tmp}/x" \
    && [[ -s "${tmp}/x/app.jar" ]] && unzip -tqq "${tmp}/x/app.jar" >/dev/null || rc=1
  [[ "${rc}" == 0 ]] && sha256sum "${tmp}/x/app.jar" | cut -d' ' -f1
  docker rm -f "${cid}" >/dev/null 2>&1 || true
  rm -rf "${tmp}"; return "${rc}"
}

# exec_rec <id> <description> <command> <ERE that the output must match> [<ERE that must NOT match>]
exec_rec() {
  local out="${RESULTS_DIR}/$1.txt" rc=0
  compose exec -T app sh -c "$3" > "${out}" 2>&1 || rc=$?
  if [[ "${rc}" == 0 ]] && grep -qE "$4" "${out}" && { [[ -z "${5:-}" ]] || ! grep -qE "$5" "${out}"; }; then
    record PASS "$1" "$2" "$(grep -m1 -E "$4" "${out}" | tr -d '\r' | tr '\t' ' ' | head -c 160)"
  else
    record FAIL "$1" "$2" "exit=${rc} $(head -c 200 "${out}" | tr '\n\r' '  ')"
  fi
}

# run_stage <a|b> - one stage; returns non-zero unless every required check passed.
run_stage() {
  local s=$1 dir="${COMPARE_DIR}/stage-$1"
  export RESULTS_DIR="${dir}" SUMMARY_FILE="${dir}/summary.tsv" APP_IMAGE_TAG="openssl-stage-${s}"
  mkdir -p "${dir}"; : > "${SUMMARY_FILE}"
  local stage_ids=(ready app-nonroot java-nonroot openssl-cli openssl-cli-groups connector tomcat-native tls12-refused outbound-sunjsse java-runtime)
  if [[ "${s}" == a ]]; then
    export EXPECTATIONS=baseline LAB_TOMCAT_TLS_IMPLEMENTATION=jsse; stage_ids+=(cli-hybrid-probe)
  else
    export EXPECTATIONS=openssl-tomcat LAB_TOMCAT_TLS_IMPLEMENTATION=openssl
  fi
  load_expectations
  printf '\n\033[1m== Stage %s (image %s, connector %s, expectations %s)\033[0m\n' "${s^^}" "${APP_IMAGE_TAG}" "${LAB_TOMCAT_TLS_IMPLEMENTATION}" "${EXPECTATIONS}"
  compose_exp up -d --no-build --force-recreate --wait --wait-timeout 120 > "${dir}/up.log" 2>&1 || { tail -n 20 "${dir}/up.log" >&2; return 1; }

  if wait_for_app 90; then record PASS ready "app answers /api/hello over verified TLS" "after ${READY_ELAPSED}s"
  else record FAIL ready "app answers /api/hello over verified TLS" "outcome=${OUTCOME} http=${HTTP_STATUS}"; fi
  exec_rec app-nonroot "container user is 10001" 'id' '^uid=10001\(appuser\) gid=10001\(appuser\)'
  exec_rec java-nonroot "Java process (PID 1) runs as 10001" 'grep -E "^(Name|Uid|Gid):" /proc/1/status | tr "\t" " "' '^Uid: 10001 10001 10001 10001'
  exec_rec openssl-cli "OpenSSL CLI installed" 'openssl version -a; apk list --installed openssl libssl3 libcrypto3 apr' '^OpenSSL 3\.5\.10 '
  exec_rec openssl-cli-groups "CLI offers X25519MLKEM768 for TLS 1.3" 'openssl list -tls-groups -tls1_3' 'X25519MLKEM768'

  # A read error leaves a placeholder, so the log-based checks below fail.
  read_service_log app "${dir}/app.log" || echo "APP LOG READ ERROR" > "${dir}/app.log"
  local apr_loaded='Loaded Apache Tomcat Native library \[2\.0\.17\] using APR version \[1\.7\.6\]'
  local ossl_init='OpenSSL successfully initialized \[OpenSSL 3\.5\.10 '
  if [[ "${s}" == a ]]; then
    grep -q 'Connector \[https-jsse-nio-8443\]' "${dir}/app.log" \
      && record PASS connector "Tomcat connector is JSSE" "https-jsse-nio-8443" || record FAIL connector "Tomcat connector is JSSE" "not found"
    ! grep -qE 'AprLifecycleListener|Tomcat Native' "${dir}/app.log" \
      && record PASS tomcat-native "Tomcat Native not loaded (no TLS integration)" "no APR/Tomcat Native log line" \
      || record FAIL tomcat-native "Tomcat Native not loaded (no TLS integration)" "$(grep -m1 -E 'AprLifecycleListener|Tomcat Native' "${dir}/app.log" | head -c 160)"
  else
    grep -q 'Connector \[https-openssl-nio-8443\]' "${dir}/app.log" \
      && record PASS connector "Tomcat connector is OpenSSL" "https-openssl-nio-8443" || record FAIL connector "Tomcat connector is OpenSSL" "not found"
    exec_rec tomcat-native-ldd "libtcnative resolves the image's OpenSSL and APR" 'ldd /opt/tomcat-native/lib/libtcnative-2.so' 'libssl\.so\.3 => /usr/lib/libssl\.so\.3' 'not found'
    stage_ids+=(tomcat-native-ldd)
    grep -qE "${apr_loaded}" "${dir}/app.log" && grep -qE "${ossl_init}" "${dir}/app.log" \
      && record PASS tomcat-native "Tomcat Native loaded, OpenSSL 3.5.10 initialized" "$(grep -m1 -oE 'OpenSSL successfully initialized \[[^]]*\]' "${dir}/app.log")" \
      || record FAIL tomcat-native "Tomcat Native loaded, OpenSSL 3.5.10 initialized" "init lines missing"
  fi

  # TLS 1.3 only: a TLS 1.2-only client must not complete a handshake.
  raw_s_client tls12 "timeout ${TEST_TIMEOUT} openssl s_client -connect app:8443 -servername app -CAfile /certs/ca.crt -verify_hostname app -verify_return_error -tls1_2 -trace -msgfile /dev/stderr </dev/null"
  classify_s_client tls12
  if [[ "${OUTCOME}" == HANDSHAKE_REJECTED ]] && ! grep -qE '^New, TLSv1\.2' "${dir}/tls12.stdout.txt"; then
    record PASS tls12-refused "TLS 1.2-only client refused" "outcome=${OUTCOME} alert=${ALERT}"
  else record FAIL tls12-refused "TLS 1.2-only client refused" "outcome=${OUTCOME} alert=${ALERT}"; fi

  run_s_client api-crypto app default /api/crypto; classify_s_client api-crypto
  local crypto="${dir}/api-crypto.stdout.txt" rt
  rt=$(grep -oE '"javaRuntimeVersion":"[^"]*"' "${crypto}" | cut -d'"' -f4 || true)
  grep -qE '"httpClientSslContextProvider":\{[^}]*"name":"SunJSSE"' "${crypto}" \
    && record PASS outbound-sunjsse "outbound HttpClient SSLContext is SunJSSE" "SunJSSE" \
    || record FAIL outbound-sunjsse "outbound HttpClient SSLContext is SunJSSE" "$(grep -oE '"httpClientSslContextProvider":\{[^}]*\}' "${crypto}" || echo '?')"
  [[ "${rt}" == "${EXPECT_JAVA_RUNTIME_VERSION}" ]] \
    && record PASS java-runtime "Java runtime ${EXPECT_JAVA_RUNTIME_VERSION}" "${rt}" || record FAIL java-runtime "Java runtime ${EXPECT_JAVA_RUNTIME_VERSION}" "${rt:-?}"
  echo "${rt}" > "${dir}/java-runtime.txt"

  if [[ "${s}" == a ]]; then
    # The specification's probe, run by the app container's own OpenSSL CLI
    # against a fresh hybrid-only peer; judged by the existing evaluation
    # (final ServerHello, both Finished, verified chain/hostname, HTTP 200,
    # and the peer's own log of the same connection).
    local id=cli-hybrid-probe r policy rc=0
    if r=$(fresh_peer upstream-hybrid-only); then
      policy=$(peer_policy upstream-hybrid-only || true)
      compose exec -T app sh -c '
        printf "GET / HTTP/1.0\r\nHost: upstream-hybrid-only\r\nConnection: close\r\n\r\n" |
          timeout 15 openssl s_client -connect upstream-hybrid-only:8443 \
          -servername upstream-hybrid-only -CAfile /certs/ca.crt \
          -verify_hostname upstream-hybrid-only -verify_return_error \
          -tls1_3 -groups X25519MLKEM768 -trace -msgfile /dev/stderr -ign_eof' \
        > "${dir}/${id}.stdout.txt" 2> "${dir}/${id}.trace.txt" || rc=$?
      echo "${rc}" > "${dir}/${id}.exit"
      wait_peer_connections upstream-hybrid-only "${dir}/${id}.server-trace.txt" "${dir}/${id}.server-parsed.txt" \
        || echo "log-read-error(upstream-hybrid-only)" > "${dir}/${id}.collect-error"
      evaluate_s_client "${id}" "app-container OpenSSL CLI -> hybrid-only peer" upstream-hybrid-only X25519MLKEM768 \
        success:X25519MLKEM768 '<pre>' "${policy}"
    else
      record FAIL "${id}" "app-container OpenSSL CLI -> hybrid-only peer" "fresh-peer: ${r}"
    fi
  fi

  local rc_in=0 rc_out=0
  LAB_PHASE=inbound scripts/verify-tls.sh 2> >(tee "${dir}/inbound.stderr.log" >&2) || rc_in=$?
  LAB_PHASE=outbound scripts/verify-upstream.sh 2> >(tee "${dir}/outbound.stderr.log" >&2) || rc_out=$?
  printf 'inbound\t%s\noutbound\t%s\n' "${rc_in}" "${rc_out}" > "${dir}/phases.tsv"

  local problems failed
  problems=$(check_completeness "${SUMMARY_FILE}" "${stage_ids[@]}" "${REQUIRED_CHECKS_INBOUND[@]}" "${REQUIRED_CHECKS_OUTBOUND[@]}" || true)
  failed=$(grep -c '^FAIL' "${SUMMARY_FILE}" || true)
  {
    [[ -z "${problems}" && "${failed}" == 0 && "${rc_in}" == 0 && "${rc_out}" == 0 ]] && echo verdict=PASS || echo verdict=FAIL
    echo "passed=$(grep -c '^PASS' "${SUMMARY_FILE}" || true) failed=${failed} required=$(( ${#stage_ids[@]} + ${#REQUIRED_CHECKS_INBOUND[@]} + ${#REQUIRED_CHECKS_OUTBOUND[@]} )) inbound_exit=${rc_in} outbound_exit=${rc_out}"
    [[ -z "${problems}" ]] || printf '%s\n' "${problems}"
  } > "${dir}/verdict.txt"
  printf '\n  Stage %s: %s\n' "${s^^}" "$(tr '\n' ' ' < "${dir}/verdict.txt")"
  compose down --remove-orphans >> "${COMPARE_DIR}/down.log" 2>&1 || true
  grep -qx verdict=PASS "${dir}/verdict.txt"
}

run_stage a || die "Stage A failed - see ${COMPARE_DIR}/stage-a (Stage B not run)"
run_stage b || die "Stage B failed - see ${COMPARE_DIR}/stage-b"

# --- Cross-stage comparison --------------------------------------------------------
sha_art=$(jar_sha "${ARTIFACT}" /build/out/app.jar) || die "cannot read the artifact JAR"
sha_a=$(jar_sha "${IMG_A}" /app/app.jar) || die "cannot read the Stage A JAR"
sha_b=$(jar_sha "${IMG_B}" /app/app.jar) || die "cannot read the Stage B JAR"
# Installed versions (apk info -v would print repository metadata, not what is installed).
pkgs() { docker run --rm --entrypoint apk "$1" list --installed openssl libssl3 libcrypto3 | awk '{print $1}' | sort | tr '\n' ' '; }
PINNED_PKGS="libcrypto3-3.5.10-r0 libssl3-3.5.10-r0 openssl-3.5.10-r0 "
pk_a=$(pkgs "${IMG_A}"); pk_b=$(pkgs "${IMG_B}")
same() { if [[ -n "$2" && "$2" == "$3" ]]; then echo "$1=yes"; else echo "$1=NO"; fi; }
{
  echo "compare_id=${COMPARE_ID}"
  echo "openssl_test_image=${OPENSSL_IMAGE} ${OPENSSL_IMAGE_ID}"
  echo "pki_marker=$(tr '\n' ' ' < "${COMPARE_DIR}/pki-marker.txt")"
  echo "app_images: a=$(docker image inspect -f '{{.Id}}' "${IMG_A}") b=$(docker image inspect -f '{{.Id}}' "${IMG_B}")"
  echo "app_artifact=${ARTIFACT} $(docker image inspect -f '{{.Id}}' "${ARTIFACT}")"
  echo "app_jar_sha256: artifact=${sha_art} a=${sha_a} b=${sha_b}"
  echo "java_runtime: a=$(cat "${COMPARE_DIR}/stage-a/java-runtime.txt") b=$(cat "${COMPARE_DIR}/stage-b/java-runtime.txt")"
  echo "cli_packages: a=${pk_a} b=${pk_b}"
  same same_app_jar "${sha_a}" "${sha_b}"
  same app_jar_is_artifact "${sha_art}" "${sha_a}"
  same same_java_runtime "$(cat "${COMPARE_DIR}/stage-a/java-runtime.txt")" "$(cat "${COMPARE_DIR}/stage-b/java-runtime.txt")"
  same same_cli_packages "${pk_a}" "${pk_b}"
  same cli_packages_pinned "${pk_a}" "${PINNED_PKGS}"
} > "${COMPARE_DIR}/comparison.txt"
cat "${COMPARE_DIR}/comparison.txt"
! grep -q '=NO$' "${COMPARE_DIR}/comparison.txt" || die "cross-stage comparison failed"
echo "experiment 02 PASS: ${COMPARE_DIR}"
