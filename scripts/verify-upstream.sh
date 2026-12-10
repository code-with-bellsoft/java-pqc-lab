#!/usr/bin/env bash
# Outbound TLS verification.
#
#   scripts/verify-upstream.sh   (expects `docker compose up -d` to be running)
#
# 1. Java HttpClient (inside the app) -> upstream-compatible / upstream-hybrid-only,
#    triggered through GET /api/upstream?target=... over a verified TLS connection.
#    The group the Java client offered and the group actually negotiated are read
#    from the upstream's own s_server -trace output (independent protocol
#    inspection), not from the Java side's SSLSession.
# 2. Controls: an OpenSSL client against the hybrid-only upstream, once with
#    X25519MLKEM768 (must work - proves the server is healthy) and once with
#    X25519 only (must be rejected).
source "$(dirname "$0")/lib.sh"
load_expectations

# check_java_upstream <id> <description> <target> <expect>
check_java_upstream() {
  local id=$1 desc=$2 target=$3 expect=$4 svc="upstream-$3" ok=true why=""
  local server_before app_before
  server_before=$(log_lines "${svc}")
  app_before=$(log_lines app)

  run_s_client "${id}" app default "/api/upstream?target=${target}"
  classify_s_client "${id}"
  local inbound_outcome=${OUTCOME} http=${HTTP_STATUS} out="${RESULTS_DIR}/${id}.stdout.txt"
  sleep 1   # let both containers flush their logs

  log_since "${svc}" "${server_before}" > "${RESULTS_DIR}/${id}.upstream-trace.txt"
  log_since app "${app_before}" > "${RESULTS_DIR}/${id}.app-log.txt"
  parse_trace "${RESULTS_DIR}/${id}.upstream-trace.txt" > "${RESULTS_DIR}/${id}.upstream-parsed.txt"

  local handshakes rec offered selected alert
  handshakes=$(wc -l < "${RESULTS_DIR}/${id}.upstream-parsed.txt" | tr -d ' ')
  rec=$(tail -n 1 "${RESULTS_DIR}/${id}.upstream-parsed.txt")
  offered=$(field "${rec}" offered); selected=$(field "${rec}" selected); alert=$(field "${rec}" alert)

  [[ "${inbound_outcome}" == HANDSHAKE_OK ]] || { ok=false; why+=" call-to-app(${inbound_outcome})"; }
  [[ "${handshakes}" -ge 1 ]] || { ok=false; why+=" no-handshake-seen-by-${svc}"; }
  # Every handshake the upstream saw during this call must satisfy the expectation.
  local r
  while IFS= read -r r; do
    case "${expect}" in
      success:*) group_matches "$(field "${r}" selected)" "${expect#success:}" || { ok=false; why+=" server-selected($(field "${r}" selected))"; } ;;
      reject)    [[ "$(field "${r}" selected)" == "-" && "$(field "${r}" alert)" == Sent:* ]] || { ok=false; why+=" server-did-not-reject"; } ;;
    esac
  done < "${RESULTS_DIR}/${id}.upstream-parsed.txt"

  case "${expect}" in
    success:*)
      [[ "${http}" == 200 ]] || { ok=false; why+=" http(${http})!=200"; }
      grep -q '"success":true' "${out}" || { ok=false; why+=" json-success"; }
      grep -q '"httpStatus":200' "${out}" || { ok=false; why+=" upstream-status"; }
      grep -q '"tlsProtocol":"TLSv1.3"' "${out}" || { ok=false; why+=" not-TLSv1.3"; }
      ;;
    reject)
      [[ "${http}" == 502 ]] || { ok=false; why+=" http(${http})!=502"; }
      grep -q '"failure":"TLS_HANDSHAKE_FAILED"' "${out}" || { ok=false; why+=" json-failure-category"; }
      grep -q 'category=TLS_HANDSHAKE_FAILED' "${RESULTS_DIR}/${id}.app-log.txt" || { ok=false; why+=" app-log"; }
      ! grep -qE '"(trace|stackTrace)"|at java\.base/' "${out}" || { ok=false; why+=" stack-trace-leaked"; }
      ;;
  esac

  local observed="http=${http} server_selected=${selected} alert=${alert} java_offered=${offered}"
  if ${ok}; then record PASS "${id}" "${desc}" "${observed}"; else record FAIL "${id}" "${desc}" "${observed} |${why}"; fi
}

start=$(summary_lines)
echo "Outbound TLS (expectations: ${EXPECTATIONS})"

check_java_upstream up-java-compatible \
  "Java HttpClient -> compatible upstream" compatible "${EXPECT_JAVA_TO_COMPATIBLE}"

check_java_upstream up-java-hybrid-only \
  "Java HttpClient -> hybrid-only upstream" hybrid-only "${EXPECT_JAVA_TO_HYBRID_ONLY}"

check_s_client up-openssl-hybrid-to-hybrid-only \
  "OpenSSL X25519MLKEM768 -> hybrid-only" upstream-hybrid-only X25519MLKEM768 / \
  "${EXPECT_OPENSSL_HYBRID_TO_HYBRID_ONLY}" '<pre>'

check_s_client up-openssl-x25519-to-hybrid-only \
  "OpenSSL X25519 only -> hybrid-only" upstream-hybrid-only X25519 / \
  "${EXPECT_OPENSSL_CLASSICAL_TO_HYBRID_ONLY}" '<pre>'

failed=$(failures_since "${start}")
[[ "${failed}" == 0 ]] || { log "${failed} outbound check(s) failed - see ${RESULTS_DIR}"; exit 1; }
