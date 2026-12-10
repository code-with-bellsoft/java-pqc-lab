#!/usr/bin/env bash
# Outbound TLS verification.
#
#   scripts/verify-upstream.sh   (expects the Compose stack to be running, with
#                                 APP_JAVA_TOOL_OPTIONS=-Djavax.net.debug=ssl:handshake;
#                                 run-all-tests.sh does this)
#
# 1. Java HttpClient (inside the app) -> upstream-compatible / upstream-hybrid-only,
#    triggered through GET /api/upstream?target=... over a verified TLS connection.
#    Each upstream is replaced by a fresh container first. Its own s_server
#    -trace log must then show exactly one connection, and that connection
#    must be the app's (its ClientHello random is in the app's JSSE log).
#    The group the Java client offered and the group actually negotiated are
#    read from that server-side trace, not from the Java side's SSLSession.
# 2. Controls: an OpenSSL client against a fresh hybrid-only upstream, once
#    with X25519MLKEM768 (must work - proves the server is healthy) and once
#    with X25519 only (must be rejected for the stated reason).
source "$(dirname "$0")/lib.sh"
LAB_PHASE="${LAB_PHASE:-outbound}"
load_expectations

start=$(wc -l < "${SUMMARY_FILE}" 2>/dev/null | tr -d ' ' || echo 0)
mkdir -p "${RESULTS_DIR}"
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

# This phase must have recorded exactly one result per outbound check.
tail -n +"$(( start + 1 ))" "${SUMMARY_FILE}" > "${RESULTS_DIR}/outbound.rows.tsv"
if ! problems=$(check_completeness "${RESULTS_DIR}/outbound.rows.tsv" "${REQUIRED_CHECKS_OUTBOUND[@]}"); then
  log "outbound phase incomplete: ${problems//$'\n'/ }"; exit 2
fi
failed=$(grep -c '^FAIL' "${RESULTS_DIR}/outbound.rows.tsv" || true)
[[ "${failed}" == 0 ]] || { log "${failed} outbound check(s) failed - see ${RESULTS_DIR}"; exit 1; }
