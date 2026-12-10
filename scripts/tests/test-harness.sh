#!/usr/bin/env bash
# Regression tests for the verification harness (no Docker needed).
#
#   scripts/tests/test-harness.sh
#
# Drives the real parser, classifier and evaluation functions of
# scripts/lib.sh against saved traces in scripts/tests/fixtures/ (see the
# README there for which fixtures are real captures and which are edited).
# Exit status is non-zero if any test fails.
set -euo pipefail
TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
FX="${TESTS_DIR}/fixtures"
WORK="$(mktemp -d)"
[[ -n "${KEEP_WORK:-}" ]] && echo "work dir: ${WORK}" || trap 'rm -rf "${WORK}"' EXIT
export RESULTS_DIR="${WORK}/results" SUMMARY_FILE="${WORK}/results/summary.tsv" CERTS_DIR="${WORK}/certs"
# shellcheck source=../lib.sh
source "${TESTS_DIR}/../lib.sh"
mkdir -p "${RESULTS_DIR}"

passed=0; failed=0
ok()   { passed=$((passed + 1)); printf '  ok    %s\n' "$1"; }
fail() { failed=$((failed + 1)); printf '  FAIL  %s\n        %s\n' "$1" "${2:-}"; }
expect_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else fail "$1" "expected [$3] got [$2]"; fi; }
expect_true()  { if eval "$2"; then ok "$1"; else fail "$1" "condition false: $2"; fi; }
expect_false() { if eval "$2"; then fail "$1" "condition true: $2"; else ok "$1"; fi; }

# stage <id> <client fixture stem> <exit code> [server log] [app log] - copy fixtures into RESULTS_DIR
stage() {
  local id=$1 stem=$2 rc=$3 server=${4:-} app=${5:-}
  rm -f "${RESULTS_DIR}/${id}".*
  cp "${FX}/${stem}.trace" "${RESULTS_DIR}/${id}.trace.txt"
  if [[ -f "${FX}/${stem}.stdout" ]]; then cp "${FX}/${stem}.stdout" "${RESULTS_DIR}/${id}.stdout.txt"; else : > "${RESULTS_DIR}/${id}.stdout.txt"; fi
  echo "${rc}" > "${RESULTS_DIR}/${id}.exit"
  if [[ -n "${server}" ]]; then cp "${FX}/${server}" "${RESULTS_DIR}/${id}.server-trace.txt"; cp "${FX}/${server}" "${RESULTS_DIR}/${id}.upstream-trace.txt"; fi
  if [[ -n "${app}" ]]; then cp "${FX}/${app}" "${RESULTS_DIR}/${id}.app-log.txt"; fi
  return 0
}
# last_row <id> - "<PASS|FAIL>\t<observed>" of the last summary row for id
last_row() { awk -F'\t' -v id="$1" '$2 == id { r = $1 "\t" $4 } END { print r }' "${SUMMARY_FILE}"; }
status_of() { last_row "$1" | cut -f1; }
quiet() { "$@" > /dev/null; }

JAVA21_POLICY="x25519,secp256r1,secp384r1,secp521r1,x448,ffdhe2048,ffdhe3072,ffdhe4096,ffdhe6144,ffdhe8192"
HELLO='Hello from Java PQC Lab'

echo "== Trace parser: one record per connection, HelloRetryRequest never a selection"
r=$(parse_trace "${FX}/client-ok.trace")
expect_eq "ordinary success: one connection"        "$(printf '%s\n' "$r" | wc -l | tr -d ' ')" 1
expect_eq "ordinary success: selected x25519"       "$(field "$r" selected)" x25519
expect_eq "ordinary success: both Finished seen"    "$(field "$r" finished)" 2
r=$(parse_trace "${FX}/client-hrr-success.trace")
expect_eq "HRR + success: one connection (not two)" "$(printf '%s\n' "$r" | wc -l | tr -d ' ')" 1
expect_eq "HRR + success: HRR group recorded"       "$(field "$r" hrr)" X25519MLKEM768
expect_eq "HRR + success: selection from final ServerHello" "$(field "$r" selected)" X25519MLKEM768
expect_eq "HRR + success: retry has same random"    "$(field "$r" retry_random)" same
r=$(parse_trace "${FX}/server-hrr-success.log")
expect_eq "HRR + success (server side): one connection" "$(printf '%s\n' "$r" | wc -l | tr -d ' ')" 1
r=$(parse_trace "${FX}/client-hrr-failure.trace")
expect_eq "HRR + failure: one connection"           "$(printf '%s\n' "$r" | wc -l | tr -d ' ')" 1
expect_eq "HRR + failure: nothing selected"         "$(field "$r" selected)" -
expect_eq "HRR + failure: fatal alert kept"         "$(field "$r" alert)" "Received:handshake failure(40)"
r=$(parse_trace "${FX}/client-hrr-only.trace")
expect_eq "HRR alone: nothing selected"             "$(field "$r" selected)" -
r=$(parse_trace "${FX}/server-two-connections.log")
expect_eq "two independent handshakes: two records" "$(printf '%s\n' "$r" | wc -l | tr -d ' ')" 2
r=$(parse_trace "${FX}/server-hrr-abandoned-then-other.log")
expect_eq "abandoned HRR then new connection: two records" "$(printf '%s\n' "$r" | wc -l | tr -d ' ')" 2
expect_eq "abandoned HRR: first connection selected nothing" "$(field "$(printf '%s\n' "$r" | head -n1)" selected)" -
r=$(parse_trace "${FX}/client-truncated.trace")
expect_eq "truncated trace: nothing selected"       "$(field "$r" selected)" -

echo "== Group names: only recognised names satisfy a category"
expect_true  "X25519MLKEM768 is hybrid"             'group_matches X25519MLKEM768 hybrid'
expect_false "standalone MLKEM768 is not hybrid"    'group_matches MLKEM768 hybrid'
expect_false "standalone MLKEM768 is not classical" 'group_matches MLKEM768 classical'
expect_false "unknown group is not classical"       'group_matches arbitrary_group classical'
expect_false "unknown group is not hybrid"          'group_matches arbitrary_group hybrid'
expect_false "unknown group is not any"             'group_matches arbitrary_group any'
expect_true  "x25519 is classical"                  'group_matches x25519 classical'
expect_true  "exact names compare canonically"      'group_matches secp256r1 P-256'
expect_eq    "intersection is canonical"            "$(groups_intersection 'X25519MLKEM768:X25519' 'x25519,secp256r1')" x25519
expect_eq    "disjoint lists"                       "$(groups_intersection 'X25519MLKEM768' "${JAVA21_POLICY}")" ""

echo "== Hybrid success cannot be satisfied by HRR alone, truncation, unknown group or standalone ML-KEM"
stage t-hrr-ok client-hrr-success 0 server-hrr-success.log
quiet evaluate_s_client t-hrr-ok d upstream-hybrid-only X25519:X25519MLKEM768 success:X25519MLKEM768 '<pre>' X25519MLKEM768
expect_eq "HRR followed by success passes (positive control)" "$(status_of t-hrr-ok)" PASS
stage t-hrr-only client-hrr-only 1
quiet evaluate_s_client t-hrr-only d app X25519:X25519MLKEM768 success:hybrid "${HELLO}" ""
expect_eq "HRR alone fails hybrid success"          "$(status_of t-hrr-only)" FAIL
stage t-hrr-fail client-hrr-failure 1
quiet evaluate_s_client t-hrr-fail d app X25519:X25519MLKEM768 success:hybrid "${HELLO}" ""
expect_eq "HRR followed by failure fails hybrid success" "$(status_of t-hrr-fail)" FAIL
stage t-trunc client-truncated 1
quiet evaluate_s_client t-trunc d app X25519 success:any "${HELLO}" ""
expect_eq "truncated trace fails success"           "$(status_of t-trunc)" FAIL
stage t-unknown client-unknown-group 0
cp "${FX}/client-ok.stdout" "${RESULTS_DIR}/t-unknown.stdout.txt"
quiet evaluate_s_client t-unknown d app X25519 success:hybrid "${HELLO}" ""
expect_eq "unknown group fails hybrid success"      "$(status_of t-unknown)" FAIL
stage t-mlkem client-mlkem768 0
quiet evaluate_s_client t-mlkem d app MLKEM768 success:hybrid '<pre>' ""
expect_eq "standalone ML-KEM fails hybrid success"  "$(status_of t-mlkem)" FAIL
quiet evaluate_s_client t-mlkem d app MLKEM768 success:MLKEM768 '<pre>' ""
expect_eq "standalone ML-KEM passes only its exact name" "$(status_of t-mlkem)" PASS

echo "== Inbound group mismatch (Java server): causal JSSE evidence required"
stage t-in client-reject-jsse 1 "" app-jsse.log
quiet evaluate_s_client t-in d app X25519MLKEM768 reject:group-mismatch "${HELLO}" "${JAVA21_POLICY}"
expect_eq "real Java 21 rejection with JSSE evidence passes" "$(status_of t-in)" PASS
expect_true "saved server evidence names the JSSE fatal" "grep -q 'Unexpected key_share extension in HelloRetryRequest' '${RESULTS_DIR}/t-in.server-evidence.txt'"
expect_false "saved server evidence excludes other connections" "grep -E '^javax\.net\.ssl\|' '${RESULTS_DIR}/t-in.server-evidence.txt' | grep -qv 'https-jsse-nio-8443-exec-1|'"

# Codex BLOCKER 1 reproduction: the same offer answered with an unrelated alert.
stage t-in-pv client-reject-protocol-version 1 "" app-jsse.log
classify_s_client t-in-pv
expect_eq "unrelated alert is still classified generically" "${OUTCOME}" HANDSHAKE_REJECTED
quiet evaluate_s_client t-in-pv d app X25519MLKEM768 reject:group-mismatch "${HELLO}" "${JAVA21_POLICY}"
expect_eq "unrelated alert (protocol_version) fails the mismatch check" "$(status_of t-in-pv)" FAIL
stage t-in-other client-reject-jsse 1 "" app-jsse-other-fatal.log
quiet evaluate_s_client t-in-other d app X25519MLKEM768 reject:group-mismatch "${HELLO}" "${JAVA21_POLICY}"
expect_eq "unrelated JSSE fatal on the connection fails" "$(status_of t-in-other)" FAIL
stage t-in-nolog client-reject-jsse 1
quiet evaluate_s_client t-in-nolog d app X25519MLKEM768 reject:group-mismatch "${HELLO}" "${JAVA21_POLICY}"
expect_eq "missing server evidence (no app log) fails" "$(status_of t-in-nolog)" FAIL
stage t-in-nofatal client-reject-jsse 1 "" app-jsse-no-fatal.log
quiet evaluate_s_client t-in-nofatal d app X25519MLKEM768 reject:group-mismatch "${HELLO}" "${JAVA21_POLICY}"
expect_eq "missing server evidence (no JSSE fatal) fails" "$(status_of t-in-nofatal)" FAIL
expect_eq "JSSE segment of another connection is not used" "$(jsse_segment "${FX}/app-jsse.log" 0000000000000000000000000000000000000000000000000000000000000000 server | wc -l | tr -d ' ')" 0
stage t-in-inter client-reject-jsse 1 "" app-jsse.log
quiet evaluate_s_client t-in-inter d app X25519MLKEM768 reject:group-mismatch "${HELLO}" "X25519MLKEM768,${JAVA21_POLICY}"
expect_eq "nonempty offer/policy intersection fails" "$(status_of t-in-inter)" FAIL
quiet evaluate_s_client t-in-inter d app X25519MLKEM768 reject:group-mismatch "${HELLO}" ""
expect_eq "unknown server policy fails"             "$(status_of t-in-inter)" FAIL

echo "== OpenSSL peer group mismatch: 'no suitable key share' required"
stage t-os client-x25519-to-hybrid-only 1 server-x25519-to-hybrid-only.log
quiet evaluate_s_client t-os d upstream-hybrid-only X25519 reject:group-mismatch '<pre>' X25519MLKEM768
expect_eq "real OpenSSL rejection with server reason passes" "$(status_of t-os)" PASS
stage t-os-hy client-hybrid-to-hybrid-only 0 server-hybrid-to-hybrid-only.log
quiet evaluate_s_client t-os-hy d upstream-hybrid-only X25519MLKEM768 success:X25519MLKEM768 '<pre>' X25519MLKEM768
expect_eq "same-peer hybrid positive control passes" "$(status_of t-os-hy)" PASS
quiet evaluate_s_client t-os d upstream-hybrid-only X25519 reject:group-mismatch '<pre>' X25519MLKEM768:X25519
expect_eq "OpenSSL peer: nonempty intersection fails" "$(status_of t-os)" FAIL
stage t-os-foreign client-x25519-to-hybrid-only 1 server-java-reject.log
quiet evaluate_s_client t-os-foreign d upstream-hybrid-only X25519 reject:group-mismatch '<pre>' X25519MLKEM768
expect_eq "server log of another connection is not attributed" "$(status_of t-os-foreign)" FAIL

echo "== Outbound Java -> OpenSSL peers: fail closed on unrelated, missing, extra or unreadable evidence"
stage t-up call-java-hybrid-only 0 server-java-reject.log app-jsse.log
quiet evaluate_java_upstream t-up d hybrid-only reject:group-mismatch X25519MLKEM768
expect_eq "real Java -> hybrid-only rejection passes" "$(status_of t-up)" PASS
# Codex BLOCKER 1 reproduction (outbound): any sent fatal alert used to pass.
stage t-up-other call-java-hybrid-only 0 server-reject-other-alert.log app-jsse.log
quiet evaluate_java_upstream t-up-other d hybrid-only reject:group-mismatch X25519MLKEM768
expect_eq "unrelated server alert fails"            "$(status_of t-up-other)" FAIL
stage t-up-noreason call-java-hybrid-only 0 server-reject-no-reason.log app-jsse.log
quiet evaluate_java_upstream t-up-noreason d hybrid-only reject:group-mismatch X25519MLKEM768
expect_eq "server reason missing fails"             "$(status_of t-up-noreason)" FAIL
stage t-up-inter call-java-hybrid-only 0 server-java-reject.log app-jsse.log
quiet evaluate_java_upstream t-up-inter d hybrid-only reject:group-mismatch X25519MLKEM768:x25519
expect_eq "nonempty intersection fails"             "$(status_of t-up-inter)" FAIL
stage t-up-two call-java-hybrid-only 0 server-two-connections.log app-jsse.log
quiet evaluate_java_upstream t-up-two d hybrid-only reject:group-mismatch X25519MLKEM768
expect_eq "concurrent extra connection fails as ambiguous" "$(status_of t-up-two)" FAIL
expect_true "ambiguity is reported explicitly"      "last_row t-up-two | grep -q AMBIGUOUS_EVIDENCE"
stage t-up-none call-java-hybrid-only 0 "" app-jsse.log
quiet evaluate_java_upstream t-up-none d hybrid-only reject:group-mismatch X25519MLKEM768
expect_eq "missing peer log fails"                  "$(status_of t-up-none)" FAIL
stage t-up-readerr call-java-hybrid-only 0 server-java-reject.log app-jsse.log
echo "log-read-error(upstream-hybrid-only)" > "${RESULTS_DIR}/t-up-readerr.collect-error"
quiet evaluate_java_upstream t-up-readerr d hybrid-only reject:group-mismatch X25519MLKEM768
expect_eq "log read error fails"                    "$(status_of t-up-readerr)" FAIL
stage t-up-noattr call-java-hybrid-only 0 server-x25519-to-hybrid-only.log app-jsse.log
quiet evaluate_java_upstream t-up-noattr d hybrid-only reject:group-mismatch X25519MLKEM768
expect_eq "peer connection not made by the app fails" "$(status_of t-up-noattr)" FAIL
stage t-upc call-java-compatible 0 server-java-ok.log app-jsse.log
quiet evaluate_java_upstream t-upc d compatible success:x25519 X25519MLKEM768:x25519
expect_eq "real Java -> compatible success passes"  "$(status_of t-upc)" PASS
quiet evaluate_java_upstream t-upc d compatible success:hybrid X25519MLKEM768:x25519
expect_eq "Java -> compatible is not hybrid"        "$(status_of t-upc)" FAIL

echo "== Exclusive-peer attribution (non-JSSE client, LAB_OUTBOUND_ATTRIBUTION=exclusive-peer)"
LAB_OUTBOUND_ATTRIBUTION=exclusive-peer
stage t-ex call-java-compatible 0 server-java-ok.log
printf 'before exclusive=yes members=egress:app egress:upstream-compatible\nafter exclusive=yes members=egress:app egress:upstream-compatible\n' > "${RESULTS_DIR}/t-ex.peer-exclusive.txt"
quiet evaluate_java_upstream t-ex d compatible success:x25519 X25519MLKEM768:x25519
expect_eq "exclusive peer, one connection: passes without a JSSE trace" "$(status_of t-ex)" PASS
stage t-ex-no call-java-compatible 0 server-java-ok.log
printf 'before exclusive=yes members=egress:app\nafter exclusive=NO members=egress:app egress:openssl-client\n' > "${RESULTS_DIR}/t-ex-no.peer-exclusive.txt"
quiet evaluate_java_upstream t-ex-no d compatible success:x25519 X25519MLKEM768:x25519
expect_eq "another client on the peer's network fails" "$(status_of t-ex-no)" FAIL
stage t-ex-missing call-java-compatible 0 server-java-ok.log
quiet evaluate_java_upstream t-ex-missing d compatible success:x25519 X25519MLKEM768:x25519
expect_eq "missing exclusivity snapshot fails" "$(status_of t-ex-missing)" FAIL
stage t-ex-half call-java-compatible 0 server-java-ok.log
echo 'before exclusive=yes members=egress:app' > "${RESULTS_DIR}/t-ex-half.peer-exclusive.txt"
quiet evaluate_java_upstream t-ex-half d compatible success:x25519 X25519MLKEM768:x25519
expect_eq "only one exclusivity snapshot fails" "$(status_of t-ex-half)" FAIL
stage t-ex-two call-java-compatible 0 server-two-connections.log
cp "${RESULTS_DIR}/t-ex.peer-exclusive.txt" "${RESULTS_DIR}/t-ex-two.peer-exclusive.txt"
quiet evaluate_java_upstream t-ex-two d compatible success:x25519 X25519MLKEM768:x25519
expect_eq "exclusive peer with two connections still fails" "$(status_of t-ex-two)" FAIL
unset LAB_OUTBOUND_ATTRIBUTION

echo "== Log reads never hide errors"
compose() { echo "simulated docker failure" >&2; return 1; }
expect_false "read_service_log reports a failed read" 'read_service_log upstream-x "${WORK}/x.log"'
expect_false "wait_peer_connections reports a failed read" 'wait_peer_connections upstream-x "${WORK}/x.log" "${WORK}/x.parsed"'
rc=0; wait_log_contains app "${WORK}/x.log" ABC || rc=$?
expect_eq "wait_log_contains distinguishes read errors" "${rc}" 2
unset -f compose

echo "== Other failures still classify separately (real control traces)"
for c in dns:DNS_ERROR refused:CONNECTION_REFUSED cert:CERT_ERROR timeout:TIMEOUT; do
  id=ctl-${c%%:*}; rm -f "${RESULTS_DIR}/${id}".*
  cp "${FX}/${id}.trace" "${RESULTS_DIR}/${id}.trace.txt"; cp "${FX}/${id}.stdout" "${RESULTS_DIR}/${id}.stdout.txt"; cp "${FX}/${id}.exit" "${RESULTS_DIR}/${id}.exit"
  classify_s_client "${id}"
  expect_eq "${id} -> ${c#*:}" "${OUTCOME}" "${c#*:}"
done

echo "== Run completeness: exactly one result per required check"
S="${WORK}/s.tsv"
printf 'PASS\ta\td\to\nPASS\tb\td\to\n' > "${S}"
expect_true  "complete summary accepted"            'check_completeness "${S}" a b >/dev/null'
printf 'PASS\ta\td\to\n' > "${S}"
expect_eq    "missing check identified"             "$(check_completeness "${S}" a b || true)" "missing:b"
: > "${S}"
expect_eq    "phase that wrote no row: all missing" "$(check_completeness "${S}" a b | sort | tr '\n' ' ' || true)" "missing:a missing:b "
printf 'PASS\ta\td\to\nFAIL\ta\td\to\nPASS\tb\td\to\n' > "${S}"
expect_eq    "duplicate check identified"           "$(check_completeness "${S}" a b || true)" "duplicate:a"
printf 'PASS\ta\td\to\nPASS\tb\td\to\nPASS\tz\td\to\n' > "${S}"
expect_eq    "unexpected check identified"          "$(check_completeness "${S}" a b || true)" "unexpected:z"
printf 'PASS\ta\td\to\nPASS b\n' > "${S}"
expect_true  "malformed row identified"             '! check_completeness "${S}" a >/dev/null'
rm -f "${S}"
expect_eq    "absent summary: all missing"          "$(check_completeness "${S}" a || true)" "missing:a"

echo "== Fault injection hook aborts before writing the row"
rc=0; ( _rows_this_process=0; LAB_PHASE=inbound LAB_FAULT_ABORT_PHASE=inbound LAB_FAULT_ABORT_AFTER_ROWS=1 SUMMARY_FILE="${WORK}/f.tsv"
        record PASS one d o >/dev/null; record PASS two d o >/dev/null ) 2>/dev/null || rc=$?
expect_eq "aborts with status 97"                   "${rc}" 97
expect_eq "rows before the abort are kept"          "$(cut -f2 "${WORK}/f.tsv" | tr '\n' ' ')" "one "

echo
echo "${passed} passed, ${failed} failed"
[[ "${failed}" == 0 ]]
