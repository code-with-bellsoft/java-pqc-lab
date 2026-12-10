#!/usr/bin/env bash
# Experiment 01 (docs/experiments/01-modern-java.md): the baseline app JAR on
# Hardened Liberica JRE 27 versus the Java 21 control, run serially in one
# isolated Compose project with the same OpenSSL image and PKI.
#
#   scripts/experiments/01-modern-java.sh
#
# 1. Build the app artifact ONCE with the existing Java 21 build stage
#    (docker build --target build, which runs the Maven tests). Both runtime
#    images copy /build/out/app.jar from that one image (APP_JAR_SOURCE).
# 2. Java 21 control (EXPECTATIONS=baseline). Java 27 runs only if it passes.
# 3. Java 27 (APP_RUNTIME_IMAGE below, EXPECTATIONS=modern-java).
# 4. Comparison: same OpenSSL image ID and PKI marker in both runs, and the
#    SHA-256 of a validated /app/app.jar in both app images, equal to the
#    artifact's JAR.
#
# Every invocation writes to its own new directory
# results/modern-compare/<compare id>/ and reads only the runs it created
# there, so older results can never stand in for a failed run.
# Exit status is non-zero if a condition fails, a run directory or verdict is
# missing, a JAR cannot be extracted and validated, or anything differs.
#
# Test hooks (scripts/tests/test-experiment-01.sh): EXP01_RUNNER replaces
# run-all-tests.sh, EXP01_COMPARE_ID fixes the comparison id.
set -euo pipefail
cd "$(dirname "$0")/../.."
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'

JAVA27_RUNTIME_IMAGE='bellsoft/hardened-liberica-runtime-container:jre-27.0.1.1_5-nonroot-musl@sha256:a5120478fbcc637ca66e7a326810889db34c887bcb133ea88ea2678b7e7cbc08'
RUNNER="${EXP01_RUNNER:-./scripts/run-all-tests.sh}"
COMPARE_ID="${EXP01_COMPARE_ID:-$(date -u +%Y%m%dt%H%M%Sz)-$$}"
COMPARE_DIR="results/modern-compare/${COMPARE_ID}"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
command -v unzip >/dev/null || die "unzip is required to validate the JARs"
[[ ! -e "${COMPARE_DIR}" ]] || die "comparison directory already exists: ${COMPARE_DIR}"
mkdir -p "${COMPARE_DIR}"

export COMPOSE_PROJECT_NAME=java-pqc-modern-compare APP_HOST_PORT=18443
export OPENSSL_IMAGE=java-pqc-lab/openssl:modern-compare
export CERTS_DIR=results/modern-compare/certs BUILDX_NO_DEFAULT_ATTESTATIONS=1
export APP_JAR_SOURCE="java-pqc-lab/app-artifact:${COMPARE_ID}"
# Assemble both runtime images without BuildKit cache (see compose.yaml): a
# cached COPY layer can hold a different JAR of the same size.
export APP_NO_CACHE=true

# jar_sha <image> <path> - SHA-256 of a JAR copied out of an image. Fails if
# the container cannot be created, the copy or the archive extraction fails,
# the JAR is empty, or unzip's integrity test fails. Always removes the container.
jar_sha() {
  local image=$1 path=$2 cid="" tmp rc=0 sha=""
  tmp=$(mktemp -d)
  if ! cid=$(docker create "${image}" 2>"${tmp}/err"); then
    rc=1; echo "jar_sha: cannot create a container from ${image}: $(cat "${tmp}/err")" >&2
  elif ! docker cp "${cid}:${path}" - > "${tmp}/jar.tar" 2>"${tmp}/err"; then
    rc=1; echo "jar_sha: docker cp ${image}:${path} failed: $(cat "${tmp}/err")" >&2
  elif ! mkdir "${tmp}/x" || ! tar -xf "${tmp}/jar.tar" -C "${tmp}/x" 2>"${tmp}/err"; then
    rc=1; echo "jar_sha: invalid archive from ${image}:${path}: $(cat "${tmp}/err")" >&2
  elif [[ ! -s "${tmp}/x/$(basename "${path}")" ]]; then
    rc=1; echo "jar_sha: ${image}:${path} is missing or empty" >&2
  elif ! unzip -tqq "${tmp}/x/$(basename "${path}")" >"${tmp}/err" 2>&1; then
    rc=1; echo "jar_sha: ${image}:${path} is not a valid JAR: $(head -c 300 "${tmp}/err")" >&2
  else
    sha=$(sha256sum "${tmp}/x/$(basename "${path}")" | cut -d' ' -f1) || rc=1
    [[ "${sha}" =~ ^[0-9a-f]{64}$ ]] || { rc=1; echo "jar_sha: no hash for ${image}:${path}" >&2; }
  fi
  [[ -z "${cid}" ]] || docker rm -f "${cid}" >/dev/null 2>&1 || true
  rm -rf "${tmp}"
  [[ "${rc}" == 0 ]] || return 1
  printf '%s' "${sha}"
}

# run_condition <name> - runs one condition into ${COMPARE_DIR}/<name> and
# prints its run directory. Fails unless the runner exited 0 and exactly one
# new run directory with verdict=PASS exists.
run_condition() {
  local name=$1 rc=0 dirs
  mkdir -p "${COMPARE_DIR}/${name}"
  # The runner's console output goes to stderr; stdout carries only the run path.
  RESULTS_ROOT="${COMPARE_DIR}/${name}" "${RUNNER}" --down >&2 || rc=$?
  [[ "${rc}" == 0 ]] || die "${name} condition failed (exit ${rc}) - see ${COMPARE_DIR}/${name}"
  shopt -s nullglob; dirs=("${COMPARE_DIR}/${name}"/run-*); shopt -u nullglob
  [[ "${#dirs[@]}" == 1 && -d "${dirs[0]}" ]] || die "${name}: expected exactly one run directory, found ${#dirs[@]}"
  grep -qx 'verdict=PASS' "${dirs[0]}/verdict.txt" 2>/dev/null || die "${name}: ${dirs[0]}/verdict.txt does not record verdict=PASS"
  printf '%s' "${dirs[0]}"
}

# --- 1. One app artifact -------------------------------------------------------
W=$( { pwd -W 2>/dev/null || pwd; } )
docker build --progress plain --target build -t "${APP_JAR_SOURCE}" -f "${W}/docker/app.Dockerfile" "${W}" \
  > "${COMPARE_DIR}/artifact-build.log" 2>&1 || die "artifact build failed - see ${COMPARE_DIR}/artifact-build.log"
artifact_id=$(docker image inspect -f '{{.Id}}' "${APP_JAR_SOURCE}") || die "artifact image missing"
artifact_sha=$(jar_sha "${APP_JAR_SOURCE}" /build/out/app.jar) || die "cannot read the artifact JAR"
echo "app artifact ${APP_JAR_SOURCE} (${artifact_id}) app.jar sha256=${artifact_sha}"

# --- 2/3. Conditions -----------------------------------------------------------
R21=$(unset APP_RUNTIME_IMAGE; EXPECTATIONS=baseline APP_IMAGE_TAG=java21-modern-control run_condition java21) || exit 1
R27=$(export APP_RUNTIME_IMAGE="${JAVA27_RUNTIME_IMAGE}"; EXPECTATIONS=modern-java APP_IMAGE_TAG=java27-modern run_condition java27) || exit 1

# --- 4. Comparison ---------------------------------------------------------------
v() { sed -n "s/^$2=//p" "$1/versions.txt" | head -n 1; }
img21=$(v "${R21}" app_image_id); img27=$(v "${R27}" app_image_id)
sha21=$(jar_sha "${img21}" /app/app.jar) || die "cannot read the Java 21 app JAR"
sha27=$(jar_sha "${img27}" /app/app.jar) || die "cannot read the Java 27 app JAR"
same() { if [[ -n "$2" && "$2" == "$3" ]]; then echo "$1=yes"; else echo "$1=NO"; fi; }
{
  echo "compare_id=${COMPARE_ID}"
  echo "java21_run=${R21}"
  echo "java27_run=${R27}"
  echo "java27_runtime_image=${JAVA27_RUNTIME_IMAGE}"
  echo "app_artifact=${APP_JAR_SOURCE} ${artifact_id}"
  for k in openssl_image_id openssl_version java_runtime_version app_image_id; do
    echo "${k}: java21=$(v "${R21}" "${k}") java27=$(v "${R27}" "${k}")"
  done
  echo "app_jar_sha256: artifact=${artifact_sha} java21=${sha21} java27=${sha27}"
  same same_openssl_image "$(v "${R21}" openssl_image_id)" "$(v "${R27}" openssl_image_id)"
  if cmp -s "${R21}/pki-marker.txt" "${R27}/pki-marker.txt"; then echo "same_pki_marker=yes"; else echo "same_pki_marker=NO"; fi
  same same_app_jar "${sha21}" "${sha27}"
  same app_jar_is_artifact "${artifact_sha}" "${sha21}"
} > "${COMPARE_DIR}/comparison.txt"
cat "${COMPARE_DIR}/comparison.txt"
! grep -q '=NO$' "${COMPARE_DIR}/comparison.txt" || die "comparison failed - see ${COMPARE_DIR}/comparison.txt"
echo "comparison PASS: ${COMPARE_DIR}/comparison.txt"
