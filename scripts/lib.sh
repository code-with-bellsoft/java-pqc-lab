# shellcheck shell=bash
# Shared helpers for the java-pqc-lab scripts. Source this file; do not execute it.
#
# Host requirements: bash, docker (with the compose plugin), awk, grep, sed.
# OpenSSL and Java run only inside containers.

set -euo pipefail

# Git Bash on Windows rewrites arguments that look like POSIX paths
# (e.g. /certs/ca.crt) before they reach docker. Disable that behaviour.
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL='*'

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CERTS_DIR="${ROOT_DIR}/certs"
RESULTS_DIR="${RESULTS_DIR:-${ROOT_DIR}/results}"
SUMMARY_FILE="${RESULTS_DIR}/summary.tsv"

# Upper bound (seconds) for every individual network test.
TEST_TIMEOUT="${TEST_TIMEOUT:-15}"

OPENSSL_IMAGE="${OPENSSL_IMAGE:-java-pqc-lab/openssl:local}"
# Liberica JDK 21 (hardened, musl): keytool during cert generation. The same
# image is the Maven build stage in docker/app.Dockerfile.
JDK_BUILD_IMAGE="${JDK_BUILD_IMAGE:-bellsoft/hardened-liberica-runtime-container:jdk-21.0.13.1_5-musl@sha256:b9864f018c540b51ba3235a153ae2b57e3bc488a093c5dc4b4934434ad45bfa9}"

# Expected outcomes. Later experiments add another file next to baseline.env
# and run e.g. EXPECTATIONS=<name> scripts/run-all-tests.sh.
EXPECTATIONS="${EXPECTATIONS:-baseline}"
EXPECTATIONS_FILE="${ROOT_DIR}/scripts/expectations/${EXPECTATIONS}.env"

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

load_expectations() {
  [[ -f "${EXPECTATIONS_FILE}" ]] || die "expectations file not found: ${EXPECTATIONS_FILE}"
  # shellcheck disable=SC1090
  source "${EXPECTATIONS_FILE}"
}

# Docker-compatible absolute path of a host directory (handles Git Bash on Windows).
host_path() { (cd "$1" && { pwd -W 2>/dev/null || pwd; }); }

ROOT_DIR_DOCKER="$(host_path "${ROOT_DIR}")"
compose() { docker compose --project-directory "${ROOT_DIR_DOCKER}" -f "${ROOT_DIR_DOCKER}/compose.yaml" "$@"; }
compose_quiet() { docker compose --progress quiet --project-directory "${ROOT_DIR_DOCKER}" -f "${ROOT_DIR_DOCKER}/compose.yaml" "$@"; }

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# ---------------------------------------------------------------------------
# Check bookkeeping: one line per check in ${SUMMARY_FILE}
#   <PASS|FAIL>\t<check id>\t<description>\t<observed>
# ---------------------------------------------------------------------------
record() { # status id description observed
  mkdir -p "${RESULTS_DIR}"
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "${SUMMARY_FILE}"
  if [[ "$1" == PASS ]]; then
    printf '  \033[32mPASS\033[0m %-34s %s\n' "$2" "$4"
  else
    printf '  \033[31mFAIL\033[0m %-34s %s\n' "$2" "$4"
  fi
}

summary_lines() { if [[ -f "${SUMMARY_FILE}" ]]; then wc -l < "${SUMMARY_FILE}" | tr -d ' '; else echo 0; fi; }

failures_since() { # summary line offset
  [[ -f "${SUMMARY_FILE}" ]] || { echo 0; return; }
  tail -n +"$(( $1 + 1 ))" "${SUMMARY_FILE}" | grep -c '^FAIL' || true
}

# ---------------------------------------------------------------------------
# OpenSSL -trace parsing (validated against OpenSSL 3.5.10 output).
#
# Works for client-side (s_client -trace) and server-side (s_server -trace)
# traces. Prints one line per ClientHello:
#   offered=<supported_groups>|key_shares=<ClientHello key shares>|selected=<ServerHello key_share group>|alert=<Sent|Received>:<fatal alert>
# "selected" is the group in the final ServerHello key_share - the group that
# was actually negotiated - or "-" when no ServerHello was sent.
# Group names are normalised to OpenSSL's TLS group names (ecdh_x25519 -> x25519).
# ---------------------------------------------------------------------------
parse_trace() { # file
  awk '
    function norm(s) { sub(/^ecdh_/, "", s); return s }
    function add(list, item) { return list == "" ? item : list "," item }
    function flush() {
      if (have) printf "offered=%s|key_shares=%s|selected=%s|alert=%s\n", \
        (og == "" ? "-" : og), (ks == "" ? "-" : ks), (sel == "" ? "-" : sel), (al == "" ? "-" : al)
      og = ""; ks = ""; sel = ""; al = ""; have = 0
    }
    /^(Sent|Received) TLS Record/                { dir = $1 }
    /^ *ClientHello, Length=/                    { flush(); have = 1; msg = "ch"; ext = ""; next }
    /^ *ServerHello, Length=/                    { msg = "sh"; ext = ""; next }
    /^ *[A-Za-z]+, Length=/                      { msg = "other"; ext = ""; next }
    /extension_type=supported_groups\(/          { ext = "sg"; next }
    /extension_type=key_share\(/                 { ext = "ks"; next }
    /extension_type=/                            { ext = ""; next }
    msg == "ch" && ext == "sg" && /^ +[A-Za-z][A-Za-z0-9_]* (\([^)]*\) )?\([0-9]+\)$/ { og = add(og, norm($1)); next }
    msg == "ch" && ext == "ks" && /NamedGroup:/  { ks = add(ks, norm($2)); next }
    msg == "sh" && ext == "ks" && /NamedGroup:/  { sel = norm($2); next }
    /Level=fatal/                                { d = $0; sub(/.*description=/, "", d); al = dir ":" d }
    END { flush() }
  ' "$1"
}

field() { # record name -> value
  local rest="${1#*"$2"=}"
  printf '%s' "${rest%%|*}"
}

# Group reported by the s_client connection summary. OpenSSL 3.5 prints
# "Negotiated TLS1.3 group: <name>" for KEM-based groups but
# "Peer Temp Key: <type>, ..." for classical (EC)DH groups.
summary_group() { # s_client stdout file
  local line
  line=$(grep -m1 -E '^(Negotiated TLS1\.3 group|Peer Temp Key): ' "$1" || true)
  case "${line}" in
    "Negotiated TLS1.3 group: <NULL>"*|"") echo "-" ;;
    "Negotiated TLS1.3 group: "*) echo "${line#Negotiated TLS1.3 group: }" ;;
    "Peer Temp Key: X25519,"*)  echo x25519 ;;
    "Peer Temp Key: X448,"*)    echo x448 ;;
    *prime256v1*)               echo secp256r1 ;;
    *secp384r1*)                echo secp384r1 ;;
    *secp521r1*)                echo secp521r1 ;;
    "Peer Temp Key: DH, "*)     echo "ffdhe$(printf '%s' "${line}" | sed -E 's/.*DH, ([0-9]+) bits.*/\1/')" ;;
    *)                          echo "unparsed(${line})" ;;
  esac
}

is_hybrid_group() { [[ "$(lower "$1")" == *mlkem* ]]; }

group_matches() { # observed expected(any|classical|hybrid|<exact name>)
  local observed=$1 expected=$2
  [[ "${observed}" != "-" ]] || return 1
  case "${expected}" in
    any)       true ;;
    classical) ! is_hybrid_group "${observed}" ;;
    hybrid)    is_hybrid_group "${observed}" ;;
    *)         [[ "$(lower "${observed}")" == "$(lower "${expected}")" ]] ;;
  esac
}

# ---------------------------------------------------------------------------
# OpenSSL client runs
# ---------------------------------------------------------------------------

# run_s_client <id> <host> <groups|default> <http path>
# Runs one bounded s_client connection from the openssl-client container with
# full certificate and hostname verification, sends one HTTP request and keeps
#   results/<id>.stdout.txt  connection summary + HTTP response
#   results/<id>.trace.txt   decoded handshake (-trace) and OpenSSL errors
#   results/<id>.exit        exit status (124 = timeout)
run_s_client() {
  local id=$1 host=$2 groups=$3 path=$4 group_opt=""
  [[ "${groups}" == default ]] || group_opt="-groups ${groups}"
  mkdir -p "${RESULTS_DIR}"
  # HTTP/1.0 keeps the response unchunked; Connection: close makes the server end the exchange.
  local cmd="printf 'GET ${path} HTTP/1.0\\r\\nHost: ${host}\\r\\nConnection: close\\r\\n\\r\\n' \
    | timeout ${TEST_TIMEOUT} openssl s_client -connect ${host}:8443 -servername ${host} \
        -CAfile /certs/ca.crt -verify_hostname ${host} -verify_return_error \
        -tls1_3 ${group_opt} -ign_eof -trace -msgfile /dev/stderr"
  local rc=0
  compose_quiet run --rm -T openssl-client sh -c "${cmd}" \
    > "${RESULTS_DIR}/${id}.stdout.txt" 2> "${RESULTS_DIR}/${id}.trace.txt" || rc=$?
  echo "${rc}" > "${RESULTS_DIR}/${id}.exit"
}

# classify_s_client <id> - sets OUTCOME, SELECTED, OFFERED, ALERT, SUMMARY_GROUP, HTTP_STATUS
# OUTCOME is one of HANDSHAKE_OK, HANDSHAKE_REJECTED, TIMEOUT, DNS_ERROR,
# CONNECTION_REFUSED, CERT_ERROR, UNKNOWN. A non-zero exit code alone is never
# taken as evidence of a cryptographic incompatibility.
classify_s_client() {
  local id=$1 out err rc rec
  out="${RESULTS_DIR}/${id}.stdout.txt"; err="${RESULTS_DIR}/${id}.trace.txt"
  rc=$(cat "${RESULTS_DIR}/${id}.exit")
  rec=$(parse_trace "${err}" | tail -n 1)
  [[ -n "${rec}" ]] || rec="offered=-|key_shares=-|selected=-|alert=-"
  printf '%s\n' "${rec}" > "${RESULTS_DIR}/${id}.parsed.txt"
  OFFERED=$(field "${rec}" offered)
  SELECTED=$(field "${rec}" selected)
  ALERT=$(field "${rec}" alert)
  SUMMARY_GROUP=$(summary_group "${out}")
  HTTP_STATUS=$(grep -m1 -oE '^HTTP/1\.[01] [0-9]{3}' "${out}" | awk '{print $2}' || true)
  HTTP_STATUS=${HTTP_STATUS:--}

  if [[ "${rc}" == 124 ]]; then
    OUTCOME=TIMEOUT
  elif grep -qiE 'BIO_lookup|Name does not resolve|Name or service not known|Temporary failure in name resolution' "${err}" "${out}"; then
    OUTCOME=DNS_ERROR
  elif grep -qiE 'Connection refused|connect:errno=111' "${err}" "${out}"; then
    OUTCOME=CONNECTION_REFUSED
  elif grep -qE 'verify error:|Verify return code: [1-9]|certificate verify failed' "${err}" "${out}"; then
    OUTCOME=CERT_ERROR
  elif [[ "${SELECTED}" != "-" ]] && grep -qE '^New, TLSv1\.3, Cipher is ' "${out}"; then
    OUTCOME=HANDSHAKE_OK
  elif [[ "${SELECTED}" == "-" && "${ALERT}" == Received:* ]]; then
    # The server answered our ClientHello with a fatal alert and never sent a
    # ServerHello: no key exchange group could be agreed.
    OUTCOME=HANDSHAKE_REJECTED
  else
    OUTCOME=UNKNOWN
  fi
  {
    echo "outcome=${OUTCOME} exit=${rc} selected=${SELECTED} summary_group=${SUMMARY_GROUP} alert=${ALERT} http=${HTTP_STATUS}"
  } >> "${RESULTS_DIR}/${id}.parsed.txt"
}

# check_s_client <id> <description> <host> <groups|default> <path> <expect> <body substring>
#   expect: success:<classical|hybrid|group name>  or  reject
check_s_client() {
  local id=$1 desc=$2 host=$3 groups=$4 path=$5 expect=$6 body=$7
  local out="${RESULTS_DIR}/${id}.stdout.txt" ok=true why=""
  run_s_client "${id}" "${host}" "${groups}" "${path}"
  classify_s_client "${id}"

  # Sanity: the client must have offered exactly the groups we asked for.
  if [[ "${groups}" != default && "$(lower "${OFFERED}")" != "$(lower "${groups//:/,}")" ]]; then
    ok=false; why+=" offered(${OFFERED})!=requested(${groups})"
  fi

  case "${expect}" in
    success:*)
      local want=${expect#success:}
      [[ "${OUTCOME}" == HANDSHAKE_OK ]] || { ok=false; why+=" outcome!=HANDSHAKE_OK"; }
      group_matches "${SELECTED}" "${want}" || { ok=false; why+=" group(${SELECTED})!~${want}"; }
      [[ "$(lower "${SUMMARY_GROUP}")" == "$(lower "${SELECTED}")" ]] \
        || { ok=false; why+=" summary_group(${SUMMARY_GROUP})!=serverhello(${SELECTED})"; }
      grep -q '^Verify return code: 0 (ok)' "${out}" || { ok=false; why+=" cert-verification"; }
      grep -q '^Protocol: TLSv1.3' "${out}" || { ok=false; why+=" not-TLSv1.3"; }
      [[ "${HTTP_STATUS}" == 200 ]] || { ok=false; why+=" http(${HTTP_STATUS})!=200"; }
      grep -qF "${body}" "${out}" || { ok=false; why+=" body-missing"; }
      ;;
    reject)
      [[ "${OUTCOME}" == HANDSHAKE_REJECTED ]] || { ok=false; why+=" outcome(${OUTCOME})!=HANDSHAKE_REJECTED"; }
      ;;
    *) die "unknown expectation '${expect}' for ${id}" ;;
  esac

  local observed="outcome=${OUTCOME} group=${SELECTED} alert=${ALERT} http=${HTTP_STATUS} offered=${OFFERED}"
  if ${ok}; then record PASS "${id}" "${desc}" "${observed}"; else record FAIL "${id}" "${desc}" "${observed} |${why}"; fi
}

# Line count of a service's log, used to slice out the lines a test produced.
log_lines() { { compose logs --no-log-prefix --no-color "$1" 2>/dev/null || true; } | wc -l | tr -d ' '; }
log_since() { { compose logs --no-log-prefix --no-color "$1" 2>/dev/null || true; } | tail -n +"$(( $2 + 1 ))"; }

# Wait until GET /api/hello succeeds through a verified TLS connection.
wait_for_app() { # timeout seconds
  local deadline=$(( $(date +%s) + ${1:-90} ))
  while (( $(date +%s) < deadline )); do
    run_s_client readiness-app app default /api/hello
    if grep -q 'Hello from Java PQC Lab' "${RESULTS_DIR}/readiness-app.stdout.txt"; then
      return 0
    fi
    sleep 2
  done
  return 1
}
