#!/usr/bin/env bash
# Regression tests for scripts/experiments/01-modern-java.sh (no Docker, seconds).
#
#   scripts/tests/test-experiment-01.sh
#
# Runs the real wrapper with a stub runner (EXP01_RUNNER) and a stub `docker`
# on PATH, reproducing the defects of docs/reviews/01-modern-java-review.md:
#   - a failed condition must fail the wrapper even when older passing
#     comparison results exist (and Java 27 must not run after a failed control),
#   - a failed copy, an invalid archive, an empty or corrupt JAR, or differing
#     JARs must fail the comparison,
#   - temporary containers are always removed.
# Needs python3 to create the test JARs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WRAPPER="${ROOT}/scripts/experiments/01-modern-java.sh"
WORK="$(mktemp -d)"
IDS=()
cleanup() { rm -rf "${WORK}"; for id in "${IDS[@]}"; do rm -rf "${ROOT}/results/modern-compare/${id}"; done; }
trap cleanup EXIT

# --- test JARs (tar streams as produced by `docker cp <cid>:<path> -`) ----------
mkdir -p "${WORK}/a" "${WORK}/b" "${WORK}/bad" "${WORK}/empty" "${WORK}/bin"
python3 - "${WORK}" <<'EOF'
import sys, zipfile, os
w = sys.argv[1]
for d, body in (("a", b"artifact A"), ("b", b"artifact B")):
    with zipfile.ZipFile(os.path.join(w, d, "app.jar"), "w") as z:
        z.writestr("META-INF/MANIFEST.MF", "Manifest-Version: 1.0\n")
        z.writestr("x.txt", body)
open(os.path.join(w, "bad", "app.jar"), "wb").write(b"PK\x03\x04 this is not a zip archive")
open(os.path.join(w, "empty", "app.jar"), "wb").close()
EOF
for d in a b bad empty; do tar -cf "${WORK}/${d}.tar" -C "${WORK}/${d}" app.jar; done
printf 'not a tar archive at all' > "${WORK}/garbage.tar"

# --- stub docker ---------------------------------------------------------------
# FAKE_CP_<image key>=a|b|bad|empty|garbage|fail  (default a); image key: the
# image name with non-alphanumerics replaced by _. Logs create/rm to ${WORK}/docker.log.
cat > "${WORK}/bin/docker" <<'EOF'
#!/usr/bin/env bash
key() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }
case "$1" in
  build)  echo "stub build $*"; [[ "${FAKE_BUILD:-ok}" == ok ]] ;;
  image)  echo "sha256:stub-$(key "${!#}")" ;;
  create) cid="cid_$(key "$2")_$RANDOM"; echo "create ${cid}" >> "${FAKE_WORK}/docker.log"; echo "${cid}" ;;
  cp)     src=${2%%:*}; img=${src#cid_}; img=${img%_*}; var="FAKE_CP_${img}"; mode=${!var:-a}
          case "${mode}" in
            fail) echo "Error response from daemon: simulated copy failure" >&2; exit 44 ;;
            garbage) cat "${FAKE_WORK}/garbage.tar" ;;
            *) cat "${FAKE_WORK}/${mode}.tar" ;;
          esac ;;
  rm)     echo "rm ${!#}" >> "${FAKE_WORK}/docker.log" ;;
  *)      echo "stub docker: unexpected: $*" >&2; exit 2 ;;
esac
EOF
# --- stub runner -----------------------------------------------------------------
# FAKE_RUN_java21 / FAKE_RUN_java27 = pass | fail | nooutput | failverdict (default pass)
cat > "${WORK}/bin/runner" <<'EOF'
#!/usr/bin/env bash
case "${EXPECTATIONS}" in baseline) c=java21 ;; modern-java) c=java27 ;; esac
echo "runner ${c}" >> "${FAKE_WORK}/runner.log"
mode_var="FAKE_RUN_${c}"; mode=${!mode_var:-pass}
echo "stub runner output for ${c} (stdout)"
[[ "${mode}" == fail ]] && exit 42
[[ "${mode}" == nooutput ]] && exit 0
d="${RESULTS_ROOT}/run-stub"; mkdir -p "${d}"
[[ "${mode}" == failverdict ]] && echo verdict=FAIL > "${d}/verdict.txt" || echo verdict=PASS > "${d}/verdict.txt"
printf 'openssl_image_id=sha256:stub-openssl\nopenssl_version=3.5.10\njava_runtime_version=%s\napp_image_id=img-%s\n' "${c}" "${c}" > "${d}/versions.txt"
echo "openssl_image_id=sha256:stub-openssl" > "${d}/pki-marker.txt"
EOF
chmod +x "${WORK}/bin/docker" "${WORK}/bin/runner"

passed=0; failed=0
# run_case <name> <expected: pass|fail> [VAR=value...]
run_case() {
  local name=$1 want=$2 rc=0 id="test-exp01-${1}-$$"; shift 2
  IDS+=("${id}")
  : > "${WORK}/docker.log"; : > "${WORK}/runner.log"
  # Case variables come last so they can override the defaults (e.g. EXP01_COMPARE_ID).
  env PATH="${WORK}/bin:${PATH}" FAKE_WORK="${WORK}" EXP01_RUNNER="${WORK}/bin/runner" EXP01_COMPARE_ID="${id}" "$@" \
    "${WRAPPER}" > "${WORK}/${name}.out" 2>&1 || rc=$?
  local creates removes
  creates=$(grep -c '^create' "${WORK}/docker.log" || true); removes=$(grep -c '^rm' "${WORK}/docker.log" || true)
  if [[ ( "${want}" == pass && "${rc}" == 0 ) || ( "${want}" == fail && "${rc}" != 0 ) ]] && [[ "${creates}" == "${removes}" ]]; then
    passed=$((passed + 1)); printf '  ok    %-44s rc=%s containers %s/%s removed\n' "${name}" "${rc}" "${removes}" "${creates}"
  else
    failed=$((failed + 1)); printf '  FAIL  %-44s rc=%s (wanted %s) containers %s/%s removed\n' "${name}" "${rc}" "${want}" "${removes}" "${creates}"
    sed 's/^/        /' "${WORK}/${name}.out" | tail -n 8
  fi
  LAST_OUT="${WORK}/${name}.out"; LAST_DIR="${ROOT}/results/modern-compare/${id}"
}
assert() { if eval "$2"; then passed=$((passed + 1)); printf '  ok    %s\n' "$1"; else failed=$((failed + 1)); printf '  FAIL  %s\n' "$1"; fi; }

echo "== Positive control"
run_case all-pass pass
assert "comparison records identical JARs and artifact" 'grep -qx same_app_jar=yes "${LAST_DIR}/comparison.txt" && grep -qx app_jar_is_artifact=yes "${LAST_DIR}/comparison.txt"'
assert "run paths are the ones created by this invocation" 'grep -q "java21_run=results/modern-compare/test-exp01-all-pass-$$/java21/run-stub" "${LAST_DIR}/comparison.txt"'

echo "== Stale results cannot mask a failed run"
# Older, fully passing comparison results on disk.
STALE="${ROOT}/results/modern-compare/test-exp01-stale-$$"; IDS+=("test-exp01-stale-$$")
for c in java21 java27; do mkdir -p "${STALE}/${c}/run-old"; echo verdict=PASS > "${STALE}/${c}/run-old/verdict.txt"; done
mkdir -p "${ROOT}/results/modern-compare/java21/run-29991231T000000Z" "${ROOT}/results/modern-compare/java27/run-29991231T000000Z" 2>/dev/null || true
run_case control-fails-with-stale-pass fail FAKE_RUN_java21=fail
assert "Java 27 not run after a failed control" '! grep -q "runner java27" "${WORK}/runner.log"'
assert "no comparison written after a failed control" '[[ ! -e "${LAST_DIR}/comparison.txt" ]]'
rmdir "${ROOT}/results/modern-compare/java21/run-29991231T000000Z" "${ROOT}/results/modern-compare/java27/run-29991231T000000Z" 2>/dev/null || true
run_case java27-fails fail FAKE_RUN_java27=fail
run_case control-exit0-but-no-run-dir fail FAKE_RUN_java21=nooutput
run_case java27-exit0-but-no-run-dir fail FAKE_RUN_java27=nooutput
run_case control-exit0-but-verdict-fail fail FAKE_RUN_java21=failverdict
run_case reused-comparison-id fail "EXP01_COMPARE_ID=test-exp01-all-pass-$$"   # directory already exists

echo "== JAR extraction fails closed"
run_case both-copies-fail fail FAKE_CP_img_java21=fail FAKE_CP_img_java27=fail
assert "copy failure reported" 'grep -q "docker cp .* failed" "${LAST_OUT}"'
assert "no identity claimed after copy failure" '[[ ! -e "${LAST_DIR}/comparison.txt" ]]'
run_case java27-copy-fails fail FAKE_CP_img_java27=fail
run_case artifact-copy-fails fail "FAKE_CP_java_pqc_lab_app_artifact_test_exp01_artifact_copy_fails_$$=fail"
run_case invalid-archive fail FAKE_CP_img_java21=garbage
run_case corrupt-jar fail FAKE_CP_img_java27=bad
run_case empty-jar fail FAKE_CP_img_java21=empty
run_case jars-differ fail FAKE_CP_img_java27=b
assert "differing JARs recorded as same_app_jar=NO" 'grep -qx same_app_jar=NO "${LAST_DIR}/comparison.txt"'
run_case artifact-differs-from-images fail "FAKE_CP_java_pqc_lab_app_artifact_test_exp01_artifact_differs_from_images_$$=b"
run_case artifact-build-fails fail FAKE_BUILD=fail

echo
echo "${passed} passed, ${failed} failed"
[[ "${failed}" == 0 ]]
