#!/usr/bin/env bash
# End-to-end verification of the java-pqc-lab baseline.
#
#   scripts/run-all-tests.sh            # build, start, verify; leave the lab running
#   scripts/run-all-tests.sh --down     # ... and stop/remove the containers afterwards
#   EXPECTATIONS=baseline scripts/run-all-tests.sh
#
# Raw output of every check goes to results/run-<UTC timestamp>/ (Git-ignored).
# Exit status is non-zero if any required check fails.
source "$(dirname "$0")/lib.sh"

down_after=false
[[ "${1:-}" == "--down" ]] && down_after=true

RESULTS_DIR="${ROOT_DIR}/results/run-$(date -u +%Y%m%dT%H%M%SZ)"
SUMMARY_FILE="${RESULTS_DIR}/summary.tsv"
export RESULTS_DIR
mkdir -p "${RESULTS_DIR}"
: > "${SUMMARY_FILE}"
load_expectations

step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# --- 1. Prerequisites ---------------------------------------------------------
step "1. Prerequisites"
for tool in docker awk grep sed tr wc; do
  command -v "${tool}" >/dev/null || die "missing required tool: ${tool}"
done
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon"
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is required"
echo "  docker $(docker version --format '{{.Server.Version}}'), $(docker compose version --short | sed 's/^/compose /'), expectations=${EXPECTATIONS}"

# --- 2. Certificates ----------------------------------------------------------
step "2. Certificates"
"${ROOT_DIR}/scripts/generate-certs.sh"
# Regenerate if the short-lived leaf certificates are about to expire.
if ! docker run --rm -v "$(host_path "${CERTS_DIR}"):/c:ro" "${OPENSSL_IMAGE}" \
     sh -c 'for c in /c/app/app.crt /c/upstream-*/server.crt /c/ca/ca.crt; do openssl x509 -noout -checkend 86400 -in "$c" >/dev/null || exit 1; done'; then
  log "certificates expire within 24h - regenerating"
  "${ROOT_DIR}/scripts/generate-certs.sh" --force
fi

# --- 3. Images ------------------------------------------------------------------
step "3. Build images (Maven unit tests run inside the app image build)"
compose build 2>&1 | tail -n 3 | tee "${RESULTS_DIR}/build.log"

# --- 4/5. Start and wait --------------------------------------------------------
step "4. Start the Compose environment"
compose up -d --force-recreate --wait --wait-timeout 120 2>&1 | tail -n 4

step "5. Wait for end-to-end readiness (external TLS check, no tools inside the app image)"
if wait_for_app 90; then record PASS ready "app answers /api/hello over verified TLS" "ready"
else record FAIL ready "app answers /api/hello over verified TLS" "not ready after 90s"; fi

# Runtime facts about the hardened application container.
app_uid=$(compose exec -T app sh -c 'id -u' | tr -d '\r')
if [[ -n "${app_uid}" && "${app_uid}" != 0 ]]; then record PASS app-nonroot "app container runs as non-root" "uid=${app_uid}"
else record FAIL app-nonroot "app container runs as non-root" "uid=${app_uid:-?}"; fi
ossl=$(compose exec -T app sh -c 'command -v openssl; find / -xdev \( -name "libssl.so*" -o -name openssl \) 2>/dev/null; true' | tr -d '\r' | head -n 3)
if [[ -z "${ossl}" ]]; then record PASS app-no-openssl "no OpenSSL binary/library in the app image" "none found"
else record FAIL app-no-openssl "no OpenSSL binary/library in the app image" "${ossl//$'\n'/ }"; fi
compose logs --no-log-prefix --no-color app > "${RESULTS_DIR}/app-startup.log"
if grep -q 'Connector \[https-jsse-nio-8443\]' "${RESULTS_DIR}/app-startup.log"; then
  record PASS tomcat-jsse "Tomcat connector uses JSSE (startup log)" "https-jsse-nio-8443"
else record FAIL tomcat-jsse "Tomcat connector uses JSSE (startup log)" "connector line not found"; fi

# --- 6. /api/hello ------------------------------------------------------------
step "6. GET /api/hello"
check_s_client api-hello "GET /api/hello" app default /api/hello success:any '{"message":"Hello from Java PQC Lab"}'

# --- 7. /api/crypto -----------------------------------------------------------
step "7. GET /api/crypto (lab-only diagnostics)"
run_s_client api-crypto app default /api/crypto
classify_s_client api-crypto
crypto="${RESULTS_DIR}/api-crypto.stdout.txt"
json_value() { grep -oE "\"$1\":(\"[^\"]*\"|\[[^]]*\]|[a-z]+)" "${crypto}" | head -n 1 | sed -E "s/^\"$1\"://"; }
runtime_version=$(json_value javaRuntimeVersion | tr -d '"')
hybrid_groups=$(json_value hybridGroupsEnabledForHttpClient)
client_groups=$(json_value httpClientEnabledNamedGroups)
mlkem=$(grep -oE '"ML-KEM \(KeyPairGenerator\)":\{[^}]*"available":(true|false)' "${crypto}" | grep -oE '(true|false)$' || echo '?')
mldsa=$(grep -oE '"ML-DSA \(Signature\)":\{[^}]*"available":(true|false)' "${crypto}" | grep -oE '(true|false)$' || echo '?')

[[ "${HTTP_STATUS}" == 200 ]] && grep -q '"warning":"LAB-ONLY' "${crypto}" \
  && record PASS crypto-endpoint "/api/crypto responds and is marked lab-only" "http=200" \
  || record FAIL crypto-endpoint "/api/crypto responds and is marked lab-only" "http=${HTTP_STATUS}"
[[ "${runtime_version}" == "${EXPECT_JAVA_FEATURE_VERSION}."* ]] \
  && record PASS crypto-runtime "runtime is Java ${EXPECT_JAVA_FEATURE_VERSION}" "java.runtime.version=${runtime_version}" \
  || record FAIL crypto-runtime "runtime is Java ${EXPECT_JAVA_FEATURE_VERSION}" "java.runtime.version=${runtime_version}"
if [[ "${EXPECT_HTTPCLIENT_HYBRID_GROUPS}" == none ]]; then
  [[ "${hybrid_groups}" == "[]" ]] && rc=PASS || rc=FAIL
else
  [[ "${hybrid_groups}" != "[]" && -n "${hybrid_groups}" ]] && rc=PASS || rc=FAIL
fi
record "${rc}" crypto-hybrid-groups "hybrid groups enabled for HttpClient: ${EXPECT_HTTPCLIENT_HYBRID_GROUPS}" "${hybrid_groups:-?}"
grep -q '"observableHere":false' "${crypto}" \
  && record PASS crypto-negotiation-note "report does not claim to know the negotiated group" "negotiated.observableHere=false" \
  || record FAIL crypto-negotiation-note "report does not claim to know the negotiated group" "missing"
echo "  info: ML-KEM KeyPairGenerator available=${mlkem}, ML-DSA available=${mldsa}"
echo "  info: HttpClient enabled named groups=${client_groups}"

# --- 8/9. TLS checks ------------------------------------------------------------
step "8. Inbound TLS tests"
"${ROOT_DIR}/scripts/verify-tls.sh" || true
step "9. Outbound TLS tests"
"${ROOT_DIR}/scripts/verify-upstream.sh" || true

# --- 10. Summary ------------------------------------------------------------------
step "10. Summary"
passed=$(grep -c '^PASS' "${SUMMARY_FILE}" || true)
failed=$(grep -c '^FAIL' "${SUMMARY_FILE}" || true)
awk -F'\t' '{ printf "  %-4s  %-34s  %s\n", $1, $2, $3 }' "${SUMMARY_FILE}"
echo
echo "  ${passed} passed, ${failed} failed   raw output: ${RESULTS_DIR}"
echo "  stop the lab with: docker compose down"

if ${down_after}; then compose down --remove-orphans >/dev/null 2>&1 || true; fi
[[ "${failed}" == 0 ]]
