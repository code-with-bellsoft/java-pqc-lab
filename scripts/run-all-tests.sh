#!/usr/bin/env bash
# End-to-end verification of the java-pqc-lab baseline.
#
#   scripts/run-all-tests.sh            # build, start, verify; leave the lab running
#   scripts/run-all-tests.sh --down     # ... and remove this run's containers and network
#   EXPECTATIONS=baseline scripts/run-all-tests.sh
#
# Isolation (all optional) - separate runs can use separate values:
#   COMPOSE_PROJECT_NAME  Compose project (default java-pqc-lab); --down removes only this project
#   APP_HOST_PORT         loopback port published for the app (default 8443)
#   APP_IMAGE_TAG         app image tag (default java21-baseline)
#   OPENSSL_IMAGE         OpenSSL image reference (default java-pqc-lab/openssl:local)
#   CERTS_DIR             local test PKI directory (default certs/)
#   RESULTS_ROOT          parent of the run directory (default results/)
#
# The app runs with APP_JAVA_TOOL_OPTIONS=-Djavax.net.debug=ssl:handshake
# (unless set otherwise): the Java server's own record of why it rejected a
# handshake is part of the evidence. Raw output of every check, every phase's
# stderr and the complete build output go to <RESULTS_ROOT>/run-<UTC timestamp>/.
#
# Exit status is zero only if every required check recorded exactly one PASS,
# and the runner section and both verification phases ran to completion.
source "$(dirname "$0")/lib.sh"
LAB_PHASE=runner

down_after=false
for arg in "$@"; do
  case "${arg}" in
    --down) down_after=true ;;
    *) die "unknown argument: ${arg}" ;;
  esac
done

export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-java-pqc-lab}"
export APP_JAVA_TOOL_OPTIONS="${APP_JAVA_TOOL_OPTIONS:--Djavax.net.debug=ssl:handshake}"
RESULTS_DIR="${RESULTS_ROOT:-${ROOT_DIR}/results}/run-$(date -u +%Y%m%dT%H%M%SZ)"
SUMMARY_FILE="${RESULTS_DIR}/summary.tsv"
export RESULTS_DIR SUMMARY_FILE
mkdir -p "${RESULTS_DIR}"
: > "${SUMMARY_FILE}"
load_expectations

REQUIRED_ALL=("${REQUIRED_CHECKS_RUNNER[@]}" "${REQUIRED_CHECKS_INBOUND[@]}" "${REQUIRED_CHECKS_OUTBOUND[@]}")
PHASES_FILE="${RESULTS_DIR}/phases.tsv"
printf 'runner\tstarted\n' > "${PHASES_FILE}"
runner_section_done=false
inbound_status=not-run
outbound_status=not-run

step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# --- Final verdict and cleanup: runs on every exit, including early aborts ----
finish() {
  local rc=$? verdict=PASS problems="" passed failed
  trap - EXIT
  set +e
  ${runner_section_done} || printf 'runner\taborted(exit %s)\n' "${rc}" >> "${PHASES_FILE}"
  step "Summary"
  awk -F'\t' '{ printf "  %-4s  %-34s  %s\n", $1, $2, $3 }' "${SUMMARY_FILE}" 2>/dev/null
  passed=$(grep -c '^PASS' "${SUMMARY_FILE}" 2>/dev/null); failed=$(grep -c '^FAIL' "${SUMMARY_FILE}" 2>/dev/null)
  problems=$(check_completeness "${SUMMARY_FILE}" "${REQUIRED_ALL[@]}")
  [[ -z "${problems}" ]] || verdict=FAIL
  [[ "${failed:-0}" == 0 ]] || verdict=FAIL
  ${runner_section_done} || { verdict=FAIL; problems+=$'\n'"runner-section-aborted(exit ${rc})"; }
  [[ "${inbound_status}" == completed ]] || { verdict=FAIL; problems+=$'\n'"phase-inbound:${inbound_status}"; }
  [[ "${outbound_status}" == completed ]] || { verdict=FAIL; problems+=$'\n'"phase-outbound:${outbound_status}"; }
  if [[ -n "${LAB_FAULT_ABORT_PHASE:-}" ]]; then verdict=FAIL; problems+=$'\n'"fault-injection-active(${LAB_FAULT_ABORT_PHASE})"; fi
  problems=$(printf '%s\n' "${problems}" | sed '/^$/d')
  {
    echo "verdict=${verdict}"
    echo "passed=${passed:-0} failed=${failed:-0} required=${#REQUIRED_ALL[@]}"
    echo "runner=$(${runner_section_done} && echo completed || echo "aborted(exit ${rc})") inbound=${inbound_status} outbound=${outbound_status}"
    [[ -z "${problems}" ]] || printf '%s\n' "${problems}"
  } > "${RESULTS_DIR}/verdict.txt"
  echo
  echo "  ${passed:-0} passed, ${failed:-0} failed, ${#REQUIRED_ALL[@]} required   phases: $(sed -n 3p "${RESULTS_DIR}/verdict.txt")"
  if [[ -n "${problems}" ]]; then
    echo "  problems:"; printf '%s\n' "${problems}" | sed 's/^/    /'
  fi
  echo "  verdict: ${verdict}   raw output: ${RESULTS_DIR}"
  if ${down_after}; then
    if compose down --remove-orphans > "${RESULTS_DIR}/down.log" 2>&1; then
      echo "  removed Compose project ${COMPOSE_PROJECT_NAME}"
    else
      echo "  WARNING: 'compose down' failed for project ${COMPOSE_PROJECT_NAME} - see ${RESULTS_DIR}/down.log"
      verdict=FAIL
      sed -i 's/^verdict=PASS$/verdict=FAIL/' "${RESULTS_DIR}/verdict.txt"
      echo "cleanup-failed(compose down)" >> "${RESULTS_DIR}/verdict.txt"
    fi
  else
    echo "  stop the lab with: COMPOSE_PROJECT_NAME=${COMPOSE_PROJECT_NAME} docker compose down"
  fi
  [[ "${verdict}" == PASS ]] && exit 0
  exit $(( rc == 0 ? 1 : rc ))
}
trap finish EXIT

# run_phase <name> <script> - runs a verification phase, keeps its stderr,
# and records how it ended: completed | failed-checks | aborted(exit n).
run_phase() {
  local name=$1 script=$2 rc=0 status
  set +e
  { LAB_PHASE=${name} "${script}" 2>&1 1>&3 3>&- | tee "${RESULTS_DIR}/${name}.stderr.log" >&2 3>&-; rc=${PIPESTATUS[0]}; } 3>&1
  set -e
  case "${rc}" in
    0) status=completed ;;
    1) status=failed-checks ;;
    *) status="aborted(exit ${rc})" ;;
  esac
  printf '%s\t%s\n' "${name}" "${status}" >> "${PHASES_FILE}"
  printf -v "${name}_status" '%s' "${status}"
  [[ "${rc}" == 0 ]] || log "phase ${name}: ${status}"
}

# --- 1. Prerequisites ---------------------------------------------------------
step "1. Prerequisites"
for tool in docker awk grep sed tr wc tar timeout; do
  command -v "${tool}" >/dev/null || die "missing required tool: ${tool}"
done
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon"
docker compose version >/dev/null 2>&1 || die "the docker compose plugin is required"
[[ -z "${LAB_FAULT_ABORT_PHASE:-}" ]] || log "WARNING: fault injection active (${LAB_FAULT_ABORT_PHASE} after ${LAB_FAULT_ABORT_AFTER_ROWS:-0} rows) - this run cannot pass"
APP_IMAGE="java-pqc-lab/app:${APP_IMAGE_TAG:-java21-baseline}"
{
  echo "docker_server=$(docker version --format '{{.Server.Version}}')"
  echo "docker_compose=$(docker compose version --short)"
  echo "docker_platform=$(docker version --format '{{.Server.Os}}/{{.Server.Arch}}')"
  echo "compose_project=${COMPOSE_PROJECT_NAME}"
  echo "app_host_port=${APP_HOST_PORT:-8443}"
  echo "app_image=${APP_IMAGE}"
  echo "openssl_image=${OPENSSL_IMAGE}"
  echo "certs_dir=${CERTS_DIR}"
  echo "expectations=${EXPECTATIONS}"
  echo "app_java_tool_options=${APP_JAVA_TOOL_OPTIONS}"
  echo "time_limits=per-probe ${TEST_TIMEOUT}s inside the container, ${PROBE_WALL_TIMEOUT}s per probe on the host, evidence wait ${EVIDENCE_TIMEOUT}s, readiness ${READY_TIMEOUT:-90}s overall"
} > "${RESULTS_DIR}/versions.txt"
sed 's/^/  /' "${RESULTS_DIR}/versions.txt"

# --- 2. Images ------------------------------------------------------------------
step "2. Build images (Maven unit tests run inside the app image build)"
if ! compose --progress plain build > "${RESULTS_DIR}/build.log" 2>&1; then
  tail -n 30 "${RESULTS_DIR}/build.log" >&2
  die "image build failed - complete output: ${RESULTS_DIR}/build.log"
fi
grep -E 'Tests run:|BUILD SUCCESS|CACHED .*mvnw' "${RESULTS_DIR}/build.log" | sed 's/^/  /' | tail -n 6 || true
OPENSSL_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "${OPENSSL_IMAGE}")
APP_IMAGE_ID=$(docker image inspect -f '{{.Id}}' "${APP_IMAGE}")
export OPENSSL_IMAGE_ID
{ echo "openssl_image_id=${OPENSSL_IMAGE_ID}"; echo "app_image_id=${APP_IMAGE_ID}"; } >> "${RESULTS_DIR}/versions.txt"
echo "  OpenSSL image ${OPENSSL_IMAGE} = ${OPENSSL_IMAGE_ID}"
echo "  app image     ${APP_IMAGE} = ${APP_IMAGE_ID}"

# --- 3. Certificates ----------------------------------------------------------
# Generated with the verified OpenSSL image ID; regenerated if they were made
# with another OpenSSL image or expire within 24h.
step "3. Certificates (${CERTS_DIR})"
marker_id=$(sed -n 's/^openssl_image_id=//p' "${CERTS_DIR}/.generated" 2>/dev/null || true)
if [[ ! -f "${CERTS_DIR}/.generated" ]]; then
  OPENSSL_IMAGE="${OPENSSL_IMAGE_ID}" "${ROOT_DIR}/scripts/generate-certs.sh"
elif [[ "${marker_id}" != "${OPENSSL_IMAGE_ID}" ]]; then
  log "certificates were generated with OpenSSL image '${marker_id:-unknown}' - regenerating with ${OPENSSL_IMAGE_ID}"
  OPENSSL_IMAGE="${OPENSSL_IMAGE_ID}" "${ROOT_DIR}/scripts/generate-certs.sh" --force
elif ! docker run --rm -v "${LAB_CERTS_DIR}:/c:ro" "${OPENSSL_IMAGE_ID}" \
     sh -c 'for c in /c/app/app.crt /c/upstream-*/server.crt /c/ca/ca.crt; do openssl x509 -noout -checkend 86400 -in "$c" >/dev/null || exit 1; done'; then
  log "certificates expire within 24h - regenerating"
  OPENSSL_IMAGE="${OPENSSL_IMAGE_ID}" "${ROOT_DIR}/scripts/generate-certs.sh" --force
else
  echo "  existing PKI was generated with ${marker_id}"
fi
cp "${CERTS_DIR}/.generated" "${RESULTS_DIR}/pki-marker.txt"

# --- 4/5. Start and wait --------------------------------------------------------
step "4. Start Compose project ${COMPOSE_PROJECT_NAME}"
if ! compose up -d --force-recreate --wait --wait-timeout 120 > "${RESULTS_DIR}/up.log" 2>&1; then
  tail -n 20 "${RESULTS_DIR}/up.log" >&2
  die "compose up failed - see ${RESULTS_DIR}/up.log"
fi
tail -n 4 "${RESULTS_DIR}/up.log" | sed 's/^/  /'

step "5. Wait for end-to-end readiness (verified TLS 1.3, HTTP 200, expected body)"
if wait_for_app "${READY_TIMEOUT:-90}"; then
  record PASS ready "app answers /api/hello over verified TLS" "verified TLS1.3 + HTTP 200 + body after ${READY_ELAPSED}s, ${READY_ATTEMPTS} attempt(s)"
else
  record FAIL ready "app answers /api/hello over verified TLS" "not ready after ${READY_ELAPSED}s, ${READY_ATTEMPTS} attempt(s): last outcome=${OUTCOME} http=${HTTP_STATUS}"
fi

# Runtime facts about the hardened application container.
app_uid=$(compose exec -T app sh -c 'id -u' 2> "${RESULTS_DIR}/app-uid.err" | tr -d '\r' || true)
if [[ "${app_uid}" =~ ^[0-9]+$ && "${app_uid}" != 0 ]]; then record PASS app-nonroot "app container runs as non-root" "uid=${app_uid}"
else record FAIL app-nonroot "app container runs as non-root" "uid=${app_uid:-?} $(head -c 200 "${RESULTS_DIR}/app-uid.err" 2>/dev/null)"; fi

# Whole-image inventory: export the image filesystem (no runtime permission
# limits) and list every path. The listing must be complete and must contain
# the JRE and the JAR, otherwise the check fails.
inventory="${RESULTS_DIR}/app-image-inventory.txt" inv_err="${RESULTS_DIR}/app-image-inventory.err" inv_ok=true
inv_cid=$(docker create "${APP_IMAGE_ID}" 2> "${inv_err}") || inv_ok=false
if ${inv_ok}; then
  docker export "${inv_cid}" 2>> "${inv_err}" | tar -tf - > "${inventory}" 2>> "${inv_err}" || inv_ok=false
  docker rm "${inv_cid}" >/dev/null 2>> "${inv_err}" || true
fi
if ! ${inv_ok}; then
  record FAIL app-no-openssl "no OpenSSL/libssl/libcrypto/Tomcat Native in the app image" "inventory error: $(tr '\n' ' ' < "${inv_err}" | head -c 300)"
elif ! grep -qE '^app/app\.jar$' "${inventory}" || ! grep -qE '(^|/)bin/java$' "${inventory}"; then
  record FAIL app-no-openssl "no OpenSSL/libssl/libcrypto/Tomcat Native in the app image" "inventory incomplete ($(wc -l < "${inventory}" | tr -d ' ') entries, JRE or JAR not listed)"
else
  hits=$(grep -iE '(^|/)openssl(\.exe)?$|(^|/)lib(ssl|crypto)[^/]*\.so|(^|/)(lib)?tcnative[^/]*$' "${inventory}" || true)
  if [[ -z "${hits}" ]]; then
    record PASS app-no-openssl "no OpenSSL/libssl/libcrypto/Tomcat Native in the app image" "none among $(wc -l < "${inventory}" | tr -d ' ') image entries"
  else
    record FAIL app-no-openssl "no OpenSSL/libssl/libcrypto/Tomcat Native in the app image" "${hits//$'\n'/ }"
  fi
fi

if read_service_log app "${RESULTS_DIR}/app-startup.log" && grep -q 'Connector \[https-jsse-nio-8443\]' "${RESULTS_DIR}/app-startup.log"; then
  record PASS tomcat-jsse "Tomcat connector uses JSSE (startup log)" "https-jsse-nio-8443"
else record FAIL tomcat-jsse "Tomcat connector uses JSSE (startup log)" "connector line not found or log unreadable"; fi

# One OpenSSL build everywhere: PKI marker, both peers, the client, and the tag
# still pointing at the same image; record the actual version.
ossl_why=""
pki_id=$(sed -n 's/^openssl_image_id=//p' "${CERTS_DIR}/.generated" 2>/dev/null || true)
[[ "${pki_id}" == "${OPENSSL_IMAGE_ID}" ]] || ossl_why+=" pki-image(${pki_id:-?})-differs"
for svc in upstream-compatible upstream-hybrid-only; do
  cid=$(service_container "${svc}")
  [[ -n "${cid}" && "$(docker inspect -f '{{.Image}}' "${cid}")" == "${OPENSSL_IMAGE_ID}" ]] || ossl_why+=" ${svc}-image-differs"
done
[[ "$(docker image inspect -f '{{.Id}}' "${OPENSSL_IMAGE}")" == "${OPENSSL_IMAGE_ID}" ]] || ossl_why+=" tag-moved"
raw_s_client openssl-version 'openssl version -a'
ossl_version=$(sed -n 's/^OpenSSL \([0-9][0-9.]*\) .*/\1/p' "${RESULTS_DIR}/openssl-version.stdout.txt" | head -n 1)
cp "${RESULTS_DIR}/openssl-version.stdout.txt" "${RESULTS_DIR}/openssl-version-a.txt"
echo "openssl_version=${ossl_version:-unknown}" >> "${RESULTS_DIR}/versions.txt"
[[ "${ossl_version}" == "${EXPECT_OPENSSL_VERSION}" ]] || ossl_why+=" version(${ossl_version:-?})!=${EXPECT_OPENSSL_VERSION}"
if [[ -z "${ossl_why}" ]]; then record PASS openssl-image "one OpenSSL image for PKI, peers and client" "OpenSSL ${ossl_version} image=${OPENSSL_IMAGE_ID:7:12}"
else record FAIL openssl-image "one OpenSSL image for PKI, peers and client" "OpenSSL ${ossl_version:-?} |${ossl_why}"; fi

# --- 6. /api/hello ------------------------------------------------------------
step "6. GET /api/hello"
check_s_client api-hello "GET /api/hello" app default /api/hello success:any '{"message":"Hello from Java PQC Lab"}'

# --- 7. /api/crypto -----------------------------------------------------------
step "7. GET /api/crypto (lab-only diagnostics)"
run_s_client api-crypto app default /api/crypto
classify_s_client api-crypto
crypto="${RESULTS_DIR}/api-crypto.stdout.txt"
json_value() { grep -oE "\"$1\":(\"[^\"]*\"|\[[^]]*\]|[a-z]+)" "${crypto}" | head -n 1 | sed -E "s/^\"$1\"://" || true; }
runtime_version=$(json_value javaRuntimeVersion | tr -d '"')
hybrid_groups=$(json_value hybridGroupsEnabledForHttpClient)
client_groups=$(json_value httpClientEnabledNamedGroups)
mlkem=$(grep -oE '"ML-KEM \(KeyPairGenerator\)":\{[^}]*\}[^}]*\}' "${crypto}" | head -n 1 || true)
mlkem_available=$(printf '%s' "${mlkem}" | grep -oE '"available":(true|false)' | cut -d: -f2 || true)
mlkem_provider=$(printf '%s' "${mlkem}" | grep -oE '"name":"[^"]*"' | head -n 1 | cut -d'"' -f4 || true)
mldsa=$(grep -oE '"ML-DSA \(Signature\)":\{[^}]*\}[^}]*\}' "${crypto}" | head -n 1 || true)
inbound=$(grep -oE '"inboundServer":\{.*' "${crypto}" | head -n 1 || true); inbound=${inbound%%\"note\":*}
inbound_groups=$(printf '%s' "${inbound}" | grep -oE '"namedGroups":\[[^]]*\]' | head -n 1 | sed -E 's/.*\[(.*)\]/\1/' | tr -d '"' || true)
{
  echo "java_runtime_version=${runtime_version}"
  echo "java_vendor=$(json_value javaVendor | tr -d '"') $(json_value javaVendorVersion | tr -d '"')"
  echo "security_providers=$(grep -oE '"securityProviders":\[[^]]*\]' "${crypto}" | head -n 1 || true)"
  echo "mlkem_kpg=${mlkem}"
  echo "mldsa_signature=${mldsa}"
  echo "httpclient_named_groups=${client_groups}"
  echo "inbound_server=${inbound}"
} >> "${RESULTS_DIR}/versions.txt"

if probe_ok api-crypto '"warning":"LAB-ONLY'; then record PASS crypto-endpoint "/api/crypto responds and is marked lab-only" "http=200 verified TLS"
else record FAIL crypto-endpoint "/api/crypto responds and is marked lab-only" "outcome=${OUTCOME} http=${HTTP_STATUS}"; fi
if [[ "${runtime_version}" == "${EXPECT_JAVA_RUNTIME_VERSION}" && "${runtime_version}" == "${EXPECT_JAVA_FEATURE_VERSION}."* ]]; then
  record PASS crypto-runtime "runtime is Java ${EXPECT_JAVA_RUNTIME_VERSION}" "java.runtime.version=${runtime_version}"
else record FAIL crypto-runtime "runtime is Java ${EXPECT_JAVA_RUNTIME_VERSION}" "java.runtime.version=${runtime_version:-?}"; fi
if [[ "${mlkem_available}" == true && "${mlkem_provider}" == "${EXPECT_MLKEM_KPG_PROVIDER}" ]]; then
  record PASS crypto-mlkem "ML-KEM KeyPairGenerator resolves via ${EXPECT_MLKEM_KPG_PROVIDER}" "available=true provider=${mlkem_provider}"
else record FAIL crypto-mlkem "ML-KEM KeyPairGenerator resolves via ${EXPECT_MLKEM_KPG_PROVIDER}" "available=${mlkem_available:-?} provider=${mlkem_provider:-?}"; fi
if [[ "${EXPECT_HTTPCLIENT_HYBRID_GROUPS}" == none ]]; then
  [[ "${hybrid_groups}" == "[]" ]] && rc=PASS || rc=FAIL
else
  [[ "${hybrid_groups}" != "[]" && -n "${hybrid_groups}" ]] && rc=PASS || rc=FAIL
fi
record "${rc}" crypto-hybrid-groups "hybrid groups enabled for HttpClient: ${EXPECT_HTTPCLIENT_HYBRID_GROUPS}" "${hybrid_groups:-?}"
inbound_why=""
[[ "$(printf '%s' "${inbound}" | grep -o '"connector":' | wc -l | tr -d ' ')" == 1 ]] || inbound_why+=" listeners!=1"
printf '%s' "${inbound}" | grep -q '"connector":"https-jsse-nio-8443"' || inbound_why+=" connector"
printf '%s' "${inbound}" | grep -q '"namedGroupsAuthoritative":true' || inbound_why+=" tomcat-groups-configured"
[[ -n "${inbound_groups}" ]] || inbound_why+=" no-groups"
inbound_hybrid=""; for g in ${inbound_groups//,/ }; do is_hybrid_group "${g}" && inbound_hybrid+="${g} "; done
if [[ "${EXPECT_INBOUND_HYBRID_GROUPS}" == none ]]; then [[ -z "${inbound_hybrid}" ]] || inbound_why+=" hybrid(${inbound_hybrid% })"
else [[ -n "${inbound_hybrid}" ]] || inbound_why+=" no-hybrid"; fi
if [[ -z "${inbound_why}" ]]; then record PASS crypto-inbound-policy "inbound Tomcat listener groups known, hybrid: ${EXPECT_INBOUND_HYBRID_GROUPS}" "https-jsse-nio-8443 [${inbound_groups}]"
else record FAIL crypto-inbound-policy "inbound Tomcat listener groups known, hybrid: ${EXPECT_INBOUND_HYBRID_GROUPS}" "[${inbound_groups}] |${inbound_why}"; fi
if grep -q '"observableHere":false' "${crypto}"; then record PASS crypto-negotiation-note "report does not claim to know the negotiated group" "negotiated.observableHere=false"
else record FAIL crypto-negotiation-note "report does not claim to know the negotiated group" "missing"; fi
echo "  info: ML-DSA Signature: ${mldsa}"
echo "  info: HttpClient enabled named groups=${client_groups}"
runner_section_done=true
printf 'runner\tcompleted\n' >> "${PHASES_FILE}"

# --- 8/9. TLS checks (both phases always run) ------------------------------------
step "8. Inbound TLS tests"
run_phase inbound "${ROOT_DIR}/scripts/verify-tls.sh"
step "9. Outbound TLS tests"
run_phase outbound "${ROOT_DIR}/scripts/verify-upstream.sh"
