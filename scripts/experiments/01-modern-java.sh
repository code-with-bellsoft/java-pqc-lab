#!/usr/bin/env bash
# Experiment 01 (docs/experiments/01-modern-java.md): the baseline app JAR on
# Hardened Liberica JRE 27 versus the Java 21 control, run serially in one
# isolated Compose project with the same OpenSSL image and PKI.
#
#   scripts/experiments/01-modern-java.sh
#
# 1. Java 21 control (EXPECTATIONS=baseline). Java 27 runs only if it passes.
# 2. Java 27 (APP_RUNTIME_IMAGE below, EXPECTATIONS=modern-java).
# 3. Comparison: same OpenSSL image ID and PKI marker in both runs, and the
#    SHA-256 of /app/app.jar in both app images, written to
#    results/modern-compare/comparison.txt.
# Exit status is non-zero if either run fails or any comparison differs.
set -euo pipefail
cd "$(dirname "$0")/../.."
export MSYS_NO_PATHCONV=1

JAVA27_RUNTIME_IMAGE='bellsoft/hardened-liberica-runtime-container:jre-27.0.1.1_5-nonroot-musl@sha256:a5120478fbcc637ca66e7a326810889db34c887bcb133ea88ea2678b7e7cbc08'

export COMPOSE_PROJECT_NAME=java-pqc-modern-compare APP_HOST_PORT=18443
export OPENSSL_IMAGE=java-pqc-lab/openssl:modern-compare
export CERTS_DIR=results/modern-compare/certs BUILDX_NO_DEFAULT_ATTESTATIONS=1

(
  unset APP_RUNTIME_IMAGE
  EXPECTATIONS=baseline APP_IMAGE_TAG=java21-modern-control \
    RESULTS_ROOT=results/modern-compare/java21 ./scripts/run-all-tests.sh --down
) && (
  export APP_RUNTIME_IMAGE="${JAVA27_RUNTIME_IMAGE}"
  EXPECTATIONS=modern-java APP_IMAGE_TAG=java27-modern \
    RESULTS_ROOT=results/modern-compare/java27 ./scripts/run-all-tests.sh --down
)

# --- Comparison of the two runs ----------------------------------------------
latest() { ls -d "results/modern-compare/$1"/run-* | tail -n 1; }
R21=$(latest java21); R27=$(latest java27)
jar_sha() { # image
  local cid sha
  cid=$(docker create "$1")
  sha=$(docker cp "${cid}:/app/app.jar" - | tar -xOf - app.jar | sha256sum | cut -d' ' -f1)
  docker rm "${cid}" >/dev/null
  printf '%s' "${sha}"
}
v() { sed -n "s/^$2=//p" "$1/versions.txt" | head -n 1; }
{
  echo "java21_run=${R21}"
  echo "java27_run=${R27}"
  echo "java27_runtime_image=${JAVA27_RUNTIME_IMAGE}"
  for k in openssl_image_id openssl_version java_runtime_version app_image_id; do
    echo "${k}: java21=$(v "${R21}" "${k}") java27=$(v "${R27}" "${k}")"
  done
  sha21=$(jar_sha "$(v "${R21}" app_image_id)"); sha27=$(jar_sha "$(v "${R27}" app_image_id)")
  echo "app_jar_sha256: java21=${sha21} java27=${sha27}"
  [[ "$(v "${R21}" openssl_image_id)" == "$(v "${R27}" openssl_image_id)" ]] && echo "same_openssl_image=yes" || { echo "same_openssl_image=NO"; }
  cmp -s "${R21}/pki-marker.txt" "${R27}/pki-marker.txt" && echo "same_pki_marker=yes" || { echo "same_pki_marker=NO"; }
  [[ -n "${sha21}" && "${sha21}" == "${sha27}" ]] && echo "same_app_jar=yes" || { echo "same_app_jar=NO"; }
} | tee results/modern-compare/comparison.txt
grep -q '=NO$' results/modern-compare/comparison.txt && exit 1
exit 0
