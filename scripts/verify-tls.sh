#!/usr/bin/env bash
# Inbound TLS verification: independent OpenSSL client -> Spring Boot app.
#
#   scripts/verify-tls.sh        (expects the Compose stack to be running, with
#                                 APP_JAVA_TOOL_OPTIONS=-Djavax.net.debug=ssl:handshake
#                                 so that the Java server's own reason for a
#                                 rejection is in the app log; run-all-tests.sh does this)
#
# The negotiated group is taken from the final ServerHello key_share in
# OpenSSL's decoded handshake trace and cross-checked against the s_client
# summary line. A rejection only counts as a key exchange group mismatch with
# causal evidence: a disjoint offer and server policy, no ServerHello, and the
# JSSE debug events of the same connection (matched by ClientHello random).
# Raw output: results/.
source "$(dirname "$0")/lib.sh"
LAB_PHASE="${LAB_PHASE:-inbound}"
load_expectations

start=$(wc -l < "${SUMMARY_FILE}" 2>/dev/null | tr -d ' ' || echo 0)
mkdir -p "${RESULTS_DIR}"
echo "Inbound TLS: openssl-client -> app:8443 (expectations: ${EXPECTATIONS})"

# Effective group policy of the inbound listener, as reported by the app for
# the SSLContext Tomcat itself uses. Needed to prove a disjoint offer.
run_s_client inbound-policy app default /api/crypto
classify_s_client inbound-policy
INBOUND_POLICY=""
if probe_ok inbound-policy '"inboundServer"'; then
  listeners=$(grep -oE '"inboundServer":\{.*' "${RESULTS_DIR}/inbound-policy.stdout.txt" | head -n 1 || true)
  listeners=${listeners%%\"note\":*}
  n=$( { printf '%s' "${listeners}" | grep -o '"connector":' || true; } | wc -l | tr -d ' ')   # 0 listeners must not abort the phase
  if [[ "${n}" == 1 ]] && printf '%s' "${listeners}" | grep -q '"connector":"https-jsse-nio-8443"' \
     && printf '%s' "${listeners}" | grep -q '"namedGroupsAuthoritative":true'; then
    INBOUND_POLICY=$(printf '%s' "${listeners}" | grep -oE '"namedGroups":\[[^]]*\]' | sed -E 's/.*\[(.*)\]/\1/' | tr -d '"')
    INBOUND_POLICY=$(canon_groups "${INBOUND_POLICY}")
  fi
fi
echo "${INBOUND_POLICY:-unknown}" > "${RESULTS_DIR}/inbound-policy.txt"
echo "  inbound server group policy: ${INBOUND_POLICY:-unknown (rejection checks will fail)}"

check_s_client tls-a-default \
  "OpenSSL default groups -> Java" app default /api/hello \
  "${EXPECT_INBOUND_DEFAULT}" 'Hello from Java PQC Lab'

check_s_client tls-b-hybrid-only \
  "OpenSSL X25519MLKEM768 only -> Java" app X25519MLKEM768 /api/hello \
  "${EXPECT_INBOUND_HYBRID_ONLY}" 'Hello from Java PQC Lab'

check_s_client tls-c-x25519-only \
  "OpenSSL X25519 only -> Java" app X25519 /api/hello \
  "${EXPECT_INBOUND_X25519_ONLY}" 'Hello from Java PQC Lab'

# Classifier self-test: other failure modes must NOT be mistaken for a
# handshake rejection caused by missing key exchange support.
echo "Classifier controls (each must be classified correctly, never as HANDSHAKE_REJECTED)"
control() { # id description expected-outcome
  classify_s_client "$1"
  if [[ "${OUTCOME}" == "$3" ]]; then record PASS "$1" "$2" "outcome=${OUTCOME}"
  else record FAIL "$1" "$2" "outcome=${OUTCOME} expected=$3"; fi
}
TRACE="-trace -msgfile /dev/stderr"
raw_s_client ctl-dns "timeout ${TEST_TIMEOUT} openssl s_client -connect no-such-host:8443 -tls1_3 -groups X25519MLKEM768 ${TRACE} </dev/null"
control ctl-dns "unresolvable host" DNS_ERROR
raw_s_client ctl-refused "timeout ${TEST_TIMEOUT} openssl s_client -connect 127.0.0.1:8443 -tls1_3 -groups X25519MLKEM768 ${TRACE} </dev/null"
control ctl-refused "nothing listening" CONNECTION_REFUSED
raw_s_client ctl-cert "timeout ${TEST_TIMEOUT} openssl s_client -connect $(app_connect) -servername app -CAfile /certs/ca.crt -verify_hostname wrong-name -verify_return_error -tls1_3 ${TRACE} </dev/null"
control ctl-cert "hostname mismatch" CERT_ERROR
raw_s_client ctl-timeout "(sleep 10 | nc -l -p 9443 >/dev/null &); sleep 1; timeout 3 openssl s_client -connect 127.0.0.1:9443 -tls1_3 ${TRACE} </dev/null"
control ctl-timeout "peer never answers" TIMEOUT

# This phase must have recorded exactly one result per inbound check.
tail -n +"$(( start + 1 ))" "${SUMMARY_FILE}" > "${RESULTS_DIR}/inbound.rows.tsv"
if ! problems=$(check_completeness "${RESULTS_DIR}/inbound.rows.tsv" "${REQUIRED_CHECKS_INBOUND[@]}"); then
  log "inbound phase incomplete: ${problems//$'\n'/ }"; exit 2
fi
failed=$(grep -c '^FAIL' "${RESULTS_DIR}/inbound.rows.tsv" || true)
[[ "${failed}" == 0 ]] || { log "${failed} inbound check(s) failed - see ${RESULTS_DIR}"; exit 1; }
