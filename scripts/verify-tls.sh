#!/usr/bin/env bash
# Inbound TLS verification: independent OpenSSL client -> Spring Boot app.
#
#   scripts/verify-tls.sh        (expects `docker compose up -d` to be running)
#
# The negotiated group is taken from the ServerHello key_share in OpenSSL's
# decoded handshake trace and cross-checked against the s_client summary line.
# Advertised groups, key shares, TLS version, cipher suite and ML-KEM
# availability in the JVM are NOT used as evidence. Raw output: results/.
source "$(dirname "$0")/lib.sh"
load_expectations

start=$(summary_lines)
echo "Inbound TLS: openssl-client -> app:8443 (expectations: ${EXPECTATIONS})"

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
raw_s_client() { # id shell-command
  local rc=0
  compose_quiet run --rm -T openssl-client sh -c "$2" \
    > "${RESULTS_DIR}/$1.stdout.txt" 2> "${RESULTS_DIR}/$1.trace.txt" || rc=$?
  echo "${rc}" > "${RESULTS_DIR}/$1.exit"
}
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
raw_s_client ctl-cert "timeout ${TEST_TIMEOUT} openssl s_client -connect app:8443 -servername app -CAfile /certs/ca.crt -verify_hostname wrong-name -verify_return_error -tls1_3 ${TRACE} </dev/null"
control ctl-cert "hostname mismatch" CERT_ERROR
raw_s_client ctl-timeout "(sleep 10 | nc -l -p 9443 >/dev/null &); sleep 1; timeout 3 openssl s_client -connect 127.0.0.1:9443 -tls1_3 ${TRACE} </dev/null"
control ctl-timeout "peer never answers" TIMEOUT

failed=$(failures_since "${start}")
[[ "${failed}" == 0 ]] || { log "${failed} inbound check(s) failed - see ${RESULTS_DIR}"; exit 1; }
