# shellcheck shell=bash
# Shared helpers for the java-pqc-lab scripts. Source this file; do not execute it.
#
# Host requirements: bash, docker (with the compose plugin), awk, grep, sed,
# tar, timeout. OpenSSL and Java run only inside containers.

set -euo pipefail

# Git Bash on Windows rewrites arguments that look like POSIX paths
# (e.g. /certs/ca.crt) before they reach docker. Disable that behaviour.
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL='*'

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESULTS_DIR="${RESULTS_DIR:-${ROOT_DIR}/results}"
SUMMARY_FILE="${SUMMARY_FILE:-${RESULTS_DIR}/summary.tsv}"

# Local test PKI. Override CERTS_DIR to give a run its own PKI; compose.yaml
# mounts ${LAB_CERTS_DIR}, which is derived from it below.
CERTS_DIR="${CERTS_DIR:-${ROOT_DIR}/certs}"

# Time limits (seconds):
#   TEST_TIMEOUT        bounds each OpenSSL command INSIDE its container (exit 124)
#   PROBE_WALL_TIMEOUT  bounds each whole probe on the host, including Docker
#                       container start-up and teardown (exit 124 as well)
#   EVIDENCE_TIMEOUT    how long to wait for a peer's log to show a handshake
TEST_TIMEOUT="${TEST_TIMEOUT:-15}"
PROBE_WALL_TIMEOUT="${PROBE_WALL_TIMEOUT:-$(( TEST_TIMEOUT + 45 ))}"
EVIDENCE_TIMEOUT="${EVIDENCE_TIMEOUT:-15}"

# One OpenSSL image is used for PKI generation, both upstream peers and the
# test client. compose.yaml reads the same variable, so separate runs can use
# separate tags.
OPENSSL_IMAGE="${OPENSSL_IMAGE:-java-pqc-lab/openssl:local}"
export OPENSSL_IMAGE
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
mkdir -p "${CERTS_DIR}"
LAB_CERTS_DIR="$(host_path "${CERTS_DIR}")"
export LAB_CERTS_DIR
# Opt-in for experiments: LAB_COMPOSE_OVERRIDE=<file relative to the repo root>
# is added after compose.yaml for every Compose call of the scripts.
COMPOSE_FILES=(-f "${ROOT_DIR_DOCKER}/compose.yaml")
[[ -z "${LAB_COMPOSE_OVERRIDE:-}" ]] || COMPOSE_FILES+=(-f "${ROOT_DIR_DOCKER}/${LAB_COMPOSE_OVERRIDE}")
compose() { docker compose --project-directory "${ROOT_DIR_DOCKER}" "${COMPOSE_FILES[@]}" "$@"; }
compose_quiet() { docker compose --progress quiet --project-directory "${ROOT_DIR_DOCKER}" "${COMPOSE_FILES[@]}" "$@"; }

lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# ---------------------------------------------------------------------------
# Required checks. Every run must record exactly one result for each ID.
# ---------------------------------------------------------------------------
REQUIRED_CHECKS_RUNNER=(ready app-nonroot app-no-openssl tomcat-jsse openssl-image api-hello
  crypto-endpoint crypto-runtime crypto-mlkem crypto-hybrid-groups crypto-inbound-policy crypto-negotiation-note)
REQUIRED_CHECKS_INBOUND=(tls-a-default tls-b-hybrid-only tls-c-x25519-only ctl-dns ctl-refused ctl-cert ctl-timeout)
REQUIRED_CHECKS_OUTBOUND=(up-java-compatible up-java-hybrid-only up-openssl-hybrid-to-hybrid-only up-openssl-x25519-to-hybrid-only)

# check_completeness <summary file> <required id>... - prints one line per
# problem (missing:<id>, duplicate:<id>, unexpected:<id>, malformed:<line no>)
# and returns 1 if there is any.
check_completeness() {
  local summary=$1; shift
  local ids=" $* "
  local problems
  problems=$(
    { [[ -f "${summary}" ]] && cat "${summary}"; } | awk -F'\t' -v ids="${ids}" '
      BEGIN { n = split(ids, want, " "); for (i = 1; i <= n; i++) if (want[i] != "") req[want[i]] = 1 }
      NF < 4 || ($1 != "PASS" && $1 != "FAIL") { print "malformed:line-" NR; next }
      { seen[$2]++ }
      END {
        for (i = 1; i <= n; i++) if (want[i] != "" && !(want[i] in seen)) print "missing:" want[i]
        for (id in seen) {
          if (!(id in req)) print "unexpected:" id
          else if (seen[id] > 1) print "duplicate:" id
        }
      }'
  )
  [[ -z "${problems}" ]] && return 0
  printf '%s\n' "${problems}"
  return 1
}

# ---------------------------------------------------------------------------
# Check bookkeeping: one line per check in ${SUMMARY_FILE}
#   <PASS|FAIL>\t<check id>\t<description>\t<observed>
# ---------------------------------------------------------------------------
# Test-only fault injection (inert unless both variables are set; the runner
# refuses to report success while they are set):
#   LAB_FAULT_ABORT_PHASE=<runner|inbound|outbound>
#   LAB_FAULT_ABORT_AFTER_ROWS=<n>   abort that phase when it is about to record row n+1
LAB_PHASE="${LAB_PHASE:-standalone}"
_rows_this_process=0
record() { # status id description observed
  if [[ -n "${LAB_FAULT_ABORT_PHASE:-}" && "${LAB_FAULT_ABORT_PHASE}" == "${LAB_PHASE}" ]] \
     && (( _rows_this_process >= ${LAB_FAULT_ABORT_AFTER_ROWS:-0} )); then
    log "FAULT INJECTION: aborting phase ${LAB_PHASE} after ${_rows_this_process} row(s), before '$2'"
    exit 97
  fi
  mkdir -p "$(dirname "${SUMMARY_FILE}")"
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "${SUMMARY_FILE}"
  _rows_this_process=$(( _rows_this_process + 1 ))
  if [[ "$1" == PASS ]]; then
    printf '  \033[32mPASS\033[0m %-34s %s\n' "$2" "$4"
  else
    printf '  \033[31mFAIL\033[0m %-34s %s\n' "$2" "$4"
  fi
}

# ---------------------------------------------------------------------------
# OpenSSL -trace parsing (validated against OpenSSL 3.5.10 output).
#
# Works for client-side (s_client -trace) and server-side (s_server -trace)
# traces. Prints one line per TLS CONNECTION:
#   random=<ClientHello random>|offered=<supported_groups>|key_shares=<ClientHello key shares>
#   |hrr=<group requested by a HelloRetryRequest>|retry_key_shares=<key shares of the 2nd ClientHello>
#   |retry_random=<same when a retry was seen>|selected=<final ServerHello key_share group>
#   |alert=<Sent|Received>:<first fatal alert>|finished=<Finished messages>|reasons=<OpenSSL error reasons>
#
# A HelloRetryRequest is a ServerHello carrying the fixed RFC 8446 random
# (HRR_RANDOM below). It is never taken as a group selection; the ClientHello
# that follows it belongs to the same connection. "selected" comes only from
# the final, real ServerHello and is "-" when there was none.
# Group names are normalised to OpenSSL's TLS group names (ecdh_x25519 -> x25519).
# ---------------------------------------------------------------------------
HRR_RANDOM=CF21AD74E59A6111BE1D8C021E65B891C2A211167ABB8C5E079E09E2C8A8339C

parse_trace() { # file
  awk -v HRR="${HRR_RANDOM}" '
    function norm(s) { sub(/^ecdh_/, "", s); return s }
    function add(list, item) { return list == "" ? item : list "," item }
    function addr(list, item) { return list == "" ? item : list ";" item }
    function d(v) { return v == "" ? "-" : v }
    function flush() {
      if (have) printf "random=%s|offered=%s|key_shares=%s|hrr=%s|retry_key_shares=%s|retry_random=%s|selected=%s|alert=%s|finished=%d|reasons=%s\n", \
        d(rnd), d(og), d(ks), d(hrr), d(ks2), d(rr), d(sel), d(al), fin, d(rs)
      have = 0; rnd = og = ks = hrr = ks2 = rr = sel = al = rs = ""; fin = 0; chs = 0
    }
    /^(Sent|Received) TLS Record/ { dir = $1; next }
    /^ *ClientHello, Length=/ {
      if (have && hrr != "" && sel == "" && al == "" && chs == 1) {
        msg = "ch2"                     # second ClientHello, answering the HelloRetryRequest
      } else {
        flush(); have = 1; msg = "ch"
        if (pending != "") { rs = pending; pending = "" }
      }
      chs++; ext = ""; gmt = ""; next
    }
    /^ *ServerHello, Length=/        { msg = "sh?"; ext = ""; gmt = ""; next }
    /^ *[A-Za-z]+, Length=/          { if ($1 == "Finished,") fin++; msg = "other"; ext = ""; next }
    /^ *gmt_unix_time=0x/            { gmt = $1; sub(/.*0x/, "", gmt); next }
    /^ *random_bytes \(len=28\): /   {
      r = toupper(gmt $NF)
      if (msg == "ch") rnd = r
      else if (msg == "ch2") {
        if (r == rnd) rr = "same"
        else {                          # not a retry: a new connection after an abandoned HRR
          flush(); have = 1; msg = "ch"; chs = 1; rnd = r
        }
      }
      else if (msg == "sh?") msg = (r == HRR ? "hrr" : "sh")
      next
    }
    /extension_type=supported_groups\(/ { ext = "sg"; next }
    /extension_type=key_share\(/        { ext = "ks"; next }
    /extension_type=/                   { ext = ""; next }
    msg == "ch" && ext == "sg" && /^ +[A-Za-z][A-Za-z0-9_]* (\([^)]*\) )?\([0-9]+\)$/ { og = add(og, norm($1)); next }
    ext == "ks" && /NamedGroup:/ {
      g = norm($2)
      if (msg == "ch") ks = add(ks, g)
      else if (msg == "ch2") ks2 = add(ks2, g)
      else if (msg == "hrr") hrr = g
      else if (msg == "sh") sel = g
      next
    }
    /Level=fatal/ { x = $0; sub(/.*description=/, "", x); if (have && al == "") al = dir ":" x; next }
    /^[0-9A-Fa-f]+:error:[0-9A-Fa-f]+:/ {
      split($0, p, ":")
      if (have) rs = addr(rs, p[6]); else pending = addr(pending, p[6])
      next
    }
    END { flush() }
  ' "$1"
}

field() { # record name -> value ("-" if absent)
  local s="|$1" rest
  case "${s}" in
    *"|$2="*) rest="${s#*"|$2="}"; printf '%s' "${rest%%|*}" ;;
    *) printf -- '-' ;;
  esac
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

# ---------------------------------------------------------------------------
# TLS group names. Only RECOGNISED names satisfy a category: an unknown name,
# or a pure ML-KEM group, is neither "hybrid" nor "classical".
# ---------------------------------------------------------------------------
HYBRID_GROUPS=" x25519mlkem768 secp256r1mlkem768 secp384r1mlkem1024 curvesm2mlkem768 "
PURE_PQ_GROUPS=" mlkem512 mlkem768 mlkem1024 "
CLASSICAL_GROUPS=" x25519 x448 secp256r1 secp384r1 secp521r1 ffdhe2048 ffdhe3072 ffdhe4096 ffdhe6144 ffdhe8192 brainpoolp256r1tls13 brainpoolp384r1tls13 brainpoolp512r1tls13 "

# Canonical spelling: lower case, OpenSSL aliases resolved, keyshare/optional
# prefixes ("*", "?") of OpenSSL 3.5 group lists removed.
canon_group() {
  local g
  g=$(lower "${1#[*?]}"); g=${g#[*?]}
  case "${g}" in
    p-256|prime256v1) echo secp256r1 ;;
    p-384) echo secp384r1 ;;
    p-521) echo secp521r1 ;;
    *) echo "${g}" ;;
  esac
}
# Comma/colon/slash separated list -> canonical comma-separated list.
canon_groups() {
  local out="" g IFS=$', :/	'
  local -a items
  read -ra items <<< "$1"
  for g in "${items[@]}"; do
    [[ -z "${g}" || "${g}" == "-" ]] && continue
    out+="${out:+,}$(canon_group "${g}")"
  done
  printf '%s' "${out}"
}
is_hybrid_group()    { [[ "${HYBRID_GROUPS}" == *" $(canon_group "$1") "* ]]; }
is_classical_group() { [[ "${CLASSICAL_GROUPS}" == *" $(canon_group "$1") "* ]]; }
is_known_group()     { is_hybrid_group "$1" || is_classical_group "$1" || [[ "${PURE_PQ_GROUPS}" == *" $(canon_group "$1") "* ]]; }

group_matches() { # observed expected(any|classical|hybrid|<exact name>)
  local observed=$1 expected=$2
  [[ "${observed}" != "-" && -n "${observed}" ]] || return 1
  case "${expected}" in
    any)       is_known_group "${observed}" ;;
    classical) is_classical_group "${observed}" ;;
    hybrid)    is_hybrid_group "${observed}" ;;
    *)         [[ "$(canon_group "${observed}")" == "$(canon_group "${expected}")" ]] ;;
  esac
}

# groups_intersection <list> <list> - prints the common canonical names (comma-separated).
groups_intersection() {
  local a b out="" g
  local -a items
  a=",$(canon_groups "$1"),"; b=$(canon_groups "$2")
  IFS=, read -ra items <<< "${b}"
  for g in "${items[@]}"; do [[ -n "${g}" && "${a}" == *",${g},"* ]] && out+="${out:+,}${g}"; done
  printf '%s' "${out}"
}

# ---------------------------------------------------------------------------
# Group-mismatch rejection: causal evidence
#
# A rejection only counts as "no common key exchange group" when ALL hold:
#  1. the observed offer and the peer's effective group policy are both known
#     and disjoint,
#  2. there was no final ServerHello (and no HelloRetryRequest, which would
#     mean the server found a group it could ask for),
#  3. the rejecting server itself recorded why: OpenSSL "no suitable key share"
#     with a handshake_failure/insufficient_security alert, or the JSSE events
#     below for the Java server.
# Any other fatal alert stays a generic HANDSHAKE_REJECTED for diagnosis but
# fails the assertion.
# ---------------------------------------------------------------------------

# assert_disjoint_policy <offered> <policy> - prints failure reasons, returns 1 on failure.
assert_disjoint_policy() {
  local offered policy common why=""
  offered=$(canon_groups "$1"); policy=$(canon_groups "$2")
  [[ -n "${offered}" ]] || why+=" offer-unknown"
  [[ -n "${policy}" ]] || why+=" peer-policy-unknown"
  if [[ -z "${why}" ]]; then
    common=$(groups_intersection "${offered}" "${policy}")
    [[ -z "${common}" ]] || why+=" offer-and-policy-intersect(${common})"
  fi
  [[ -z "${why}" ]] && return 0
  printf '%s' "${why}"; return 1
}

# openssl_rejection_evidence <parsed connection record seen by the OpenSSL server>
OPENSSL_NO_GROUP_REASON="no suitable key share"
openssl_rejection_evidence() {
  local rec=$1 why="" alert reasons
  alert=$(field "${rec}" alert); reasons=$(field "${rec}" reasons)
  [[ "$(field "${rec}" selected)" == "-" ]] || why+=" server-sent-serverhello"
  [[ "$(field "${rec}" hrr)" == "-" ]] || why+=" server-sent-hrr($(field "${rec}" hrr))"
  case "${alert}" in
    "Sent:handshake failure(40)"|"Sent:insufficient security(71)") ;;
    *) why+=" server-alert(${alert})-not-handshake_failure/insufficient_security" ;;
  esac
  [[ ";${reasons};" == *";${OPENSSL_NO_GROUP_REASON};"* ]] || why+=" server-reason-missing(${reasons})"
  [[ -z "${why}" ]] && return 0
  printf '%s' "${why}"; return 1
}

# jsse_segment <JSSE debug log> <random> <server|client>
# Prints the JSSE debug messages of ONE connection: the ClientHello whose
# "random" matches (consumed by the server, or produced by the client), then
# every later message on the same thread up to and including the first Fatal,
# or until that thread starts another handshake. Prints nothing if the random
# does not occur. Other connections on other threads are excluded.
jsse_segment() {
  local file=$1 random=$2 role=$3 marker
  [[ "${role}" == server ]] && marker="Consuming ClientHello handshake message" || marker="Produced ClientHello handshake message"
  awk -v want="$(printf '%s' "${random}" | tr '[:lower:]' '[:upper:]')" -v marker="${marker}" '
    function key(h,   p) { split(h, p, "|"); return p[3] "|" p[4] }
    function done_block() {
      if (block == "") return
      if (state == 0) {
        if (index(hdr, marker) && index(toupper(block), "\"RANDOM\"") && match(toupper(block), "\"RANDOM\" *: *\"" want "\"")) {
          state = 1; tkey = key(hdr); printf "%s", block
          if (index(hdr, "|Fatal (")) state = 2
        }
      } else if (state == 1 && key(hdr) == tkey) {
        if (index(hdr, marker)) { state = 2 }
        else { printf "%s", block; if (index(hdr, "|Fatal (")) state = 2 }
      }
      block = ""
    }
    /^javax\.net\.ssl\|/ { done_block(); hdr = $0; block = $0 "\n"; next }
    { if (block != "") block = block $0 "\n" }
    END { done_block() }
  ' "${file}"
}

# jsse_rejection_evidence <segment file> <server policy> <client key share count>
# Java 21 JSSE as server, no common group, observed with
# -Djavax.net.debug=ssl:handshake:
#   - every group in the client's supported_groups is unknown to JSSE
#     (UNDEFINED-NAMED-GROUP(n)) or outside the server policy,
#   - "Ignore unsupported named group: ..." for each client key share,
#   - JSSE decides on a HelloRetryRequest and finds no group to request:
#     Fatal "Unexpected key_share extension in HelloRetryRequest" thrown by
#     KeyShareExtension$HRRKeyShareProducer (sent on the wire as unexpected_message),
#   - no ServerHello or HelloRetryRequest was produced before that.
JSSE_NO_GROUP_FATAL="Unexpected key_share extension in HelloRetryRequest"
JSSE_NO_GROUP_FRAME='KeyShareExtension$HRRKeyShareProducer.produce'
jsse_rejection_evidence() {
  local seg=$1 policy=$2 nks=$3 why="" groups g named common ignored fatal
  [[ -s "${seg}" ]] || { printf ' server-evidence-missing(no JSSE ClientHello with this random)'; return 1; }
  named=$(grep -m1 -oE '"named groups": \[[^]]*\]' "${seg}" | sed -E 's/.*\[(.*)\]/\1/' || true)
  if [[ -z "${named}" ]]; then
    why+=" jsse-supported_groups-not-logged"
  else
    groups=""
    local -a entries
    IFS=', ' read -ra entries <<< "${named}"
    for g in "${entries[@]}"; do
      [[ "${g}" == UNDEFINED-NAMED-GROUP* ]] && continue
      groups+="${groups:+,}${g}"
    done
    common=$(groups_intersection "${groups}" "${policy}")
    [[ -z "${common}" ]] || why+=" jsse-sees-common-group(${common})"
  fi
  ignored=$(grep -c 'Ignore unsupported named group: ' "${seg}" || true)
  (( ignored >= nks && nks > 0 )) || why+=" jsse-ignored-key-shares(${ignored}/${nks})"
  fatal=$(grep -m1 -E '^javax\.net\.ssl\|ERROR\|[^|]*\|[^|]*\|[^|]*\|[^|]*\|Fatal \(' "${seg}" || true)
  if [[ -z "${fatal}" ]]; then
    why+=" jsse-fatal-missing"
  else
    [[ "${fatal}" == *"${JSSE_NO_GROUP_FATAL}"* ]] || why+=" jsse-fatal-unrelated(${fatal##*|})"
    grep -qF "${JSSE_NO_GROUP_FRAME}" "${seg}" || why+=" jsse-fatal-not-from-hrr-group-selection"
  fi
  ! grep -qE '\|Produced (ServerHello|HelloRetryRequest) handshake message' "${seg}" || why+=" jsse-produced-serverhello"
  [[ -z "${why}" ]] && return 0
  printf '%s' "${why}"; return 1
}

# ---------------------------------------------------------------------------
# Logs and peers. Reading a log never hides errors: a failed read fails the check.
# ---------------------------------------------------------------------------
read_service_log() { # service output-file
  if ! compose logs --no-log-prefix --no-color "$1" > "$2" 2> "$2.err"; then
    return 1
  fi
  rm -f "$2.err"
}

service_container() { compose ps -q "$1" 2>/dev/null | head -n 1; }
container_ip() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$1" | tr -d ' \r'; }

# Effective group policy of a running OpenSSL peer: the -groups argument of
# the actual container command.
peer_policy() { # service
  local cid groups
  cid=$(service_container "$1"); [[ -n "${cid}" ]] || return 1
  groups=$(docker inspect -f '{{range .Config.Cmd}}{{println .}}{{end}}' "${cid}" | tr -d '\r' \
    | awk 'prev == "-groups" { print; exit } { prev = $0 }')
  [[ -n "${groups}" ]] || return 1
  canon_groups "${groups}"
}

# fresh_peer <service> - replace an upstream with a new container so that its
# log contains only connections made by the next check. Fails if the
# container cannot be recreated, does not run the verified OpenSSL image, or
# changes IP address (the app caches DNS answers).
fresh_peer() {
  local svc=$1 before after cid img
  before=$(container_ip "$(service_container "${svc}")" 2>/dev/null || true)
  compose_quiet up -d --no-deps --force-recreate --wait --wait-timeout 60 "${svc}" >/dev/null 2>"${RESULTS_DIR}/${svc}.recreate.err" \
    || { echo "recreate-failed"; return 1; }
  cid=$(service_container "${svc}")
  after=$(container_ip "${cid}")
  img=$(docker inspect -f '{{.Image}}' "${cid}")
  if [[ -n "${OPENSSL_IMAGE_ID:-}" && "${img}" != "${OPENSSL_IMAGE_ID}" ]]; then echo "peer-image(${img})!=verified(${OPENSSL_IMAGE_ID})"; return 1; fi
  if [[ -n "${before}" && "${before}" != "${after}" ]]; then echo "peer-ip-changed(${before}->${after})"; return 1; fi
  printf '%s %s %s\n' "${svc}" "${cid}" "${img}" > "${RESULTS_DIR}/${svc}.peer.txt"
}

# peer_exclusive <service> - prints "exclusive=yes members=..." if the app is
# the only container other than upstream peers attached to any network of the
# peer, otherwise "exclusive=NO members=...". Used for LAB_OUTBOUND_ATTRIBUTION=exclusive-peer.
peer_exclusive() {
  local cid n c s members="" others=""
  cid=$(service_container "$1"); [[ -n "${cid}" ]] || { echo "exclusive=NO members=peer-missing"; return 0; }
  for n in $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${cid}"); do
    for c in $(docker network inspect -f '{{range $k, $v := .Containers}}{{$k}} {{end}}' "${n}"); do
      s=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "${c}" 2>/dev/null || echo "?")
      members+="${n##*_}:${s:-?} "
      [[ "${s}" == upstream-* ]] || others+="${s:-?} "
    done
  done
  if [[ "$(printf '%s\n' ${others} | sort -u | tr '\n' ' ')" == "app " ]]; then echo "exclusive=yes members=${members% }"
  else echo "exclusive=NO members=${members% }"; fi
}

# wait_peer_connections <service> <log file> <parsed file> - polls the peer's
# log until it shows at least one finished handshake (alert or Finished),
# then reads it once more. Returns 1 on a log read error.
wait_peer_connections() {
  local svc=$1 out=$2 parsed=$3 deadline last
  deadline=$(( $(date +%s) + EVIDENCE_TIMEOUT ))
  while :; do
    read_service_log "${svc}" "${out}" || return 1
    parse_trace "${out}" > "${parsed}"
    last=$(tail -n 1 "${parsed}")
    if [[ -n "${last}" && ( "$(field "${last}" alert)" != "-" || "$(field "${last}" finished)" -ge 2 ) ]]; then
      sleep 1   # let a concurrent connection show up, then take the final snapshot
      read_service_log "${svc}" "${out}" || return 1
      parse_trace "${out}" > "${parsed}"
      return 0
    fi
    (( $(date +%s) < deadline )) || return 0
    sleep 1
  done
}

# wait_log_contains <service> <log file> <fixed string> - polls until the log
# contains the string (e.g. a ClientHello random). Returns 2 on read error,
# 1 if it never appears.
wait_log_contains() {
  local deadline=$(( $(date +%s) + EVIDENCE_TIMEOUT ))
  while :; do
    read_service_log "$1" "$2" || return 2
    LC_ALL=C grep -qF "$3" "$2" && return 0
    (( $(date +%s) < deadline )) || return 1
    sleep 1
  done
}

# ---------------------------------------------------------------------------
# OpenSSL client runs
# ---------------------------------------------------------------------------

# run_s_client <id> <host> <groups|default> <http path>
# Runs one bounded s_client connection from the openssl-client container with
# full certificate and hostname verification, sends one HTTP request and keeps
#   results/<id>.stdout.txt  connection summary + HTTP response
#   results/<id>.trace.txt   decoded handshake (-trace) and OpenSSL errors
#   results/<id>.exit        exit status (124 = timeout, inside the container or on the host)
run_s_client() {
  local id=$1 host=$2 groups=$3 path=$4 group_opt=""
  [[ "${groups}" == default ]] || group_opt="-groups ${groups}"
  mkdir -p "${RESULTS_DIR}"
  # HTTP/1.0 keeps the response unchunked; Connection: close makes the server end the exchange.
  local cmd="printf 'GET ${path} HTTP/1.0\\r\\nHost: ${host}\\r\\nConnection: close\\r\\n\\r\\n' \
    | timeout ${TEST_TIMEOUT} openssl s_client -connect ${host}:8443 -servername ${host} \
        -CAfile /certs/ca.crt -verify_hostname ${host} -verify_return_error \
        -tls1_3 ${group_opt} -ign_eof -trace -msgfile /dev/stderr"
  # Opt-in for experiments: LAB_PEER_CLIENT_SERVICE runs probes of the
  # upstream peers from a separate client service (default: openssl-client).
  local client=openssl-client
  [[ "${host}" != upstream-* || -z "${LAB_PEER_CLIENT_SERVICE:-}" ]] || client=${LAB_PEER_CLIENT_SERVICE}
  raw_s_client "${id}" "${cmd}" "${client}"
}

# raw_s_client <id> <shell command> [<client service>] - runs a command in the
# openssl-client container (or the given service), bounded on the host by PROBE_WALL_TIMEOUT.
raw_s_client() {
  local rc=0
  timeout -k 5 "${PROBE_WALL_TIMEOUT}" docker compose --progress quiet --project-directory "${ROOT_DIR_DOCKER}" \
      "${COMPOSE_FILES[@]}" run --rm -T "${3:-openssl-client}" sh -c "$2" \
    > "${RESULTS_DIR}/$1.stdout.txt" 2> "${RESULTS_DIR}/$1.trace.txt" || rc=$?
  echo "${rc}" > "${RESULTS_DIR}/$1.exit"
}

# classify_s_client <id> - sets OUTCOME, CONN, SELECTED, OFFERED, KEY_SHARES,
# RANDOM, HRR, ALERT, FINISHED, SUMMARY_GROUP, HTTP_STATUS, CONNECTIONS.
# OUTCOME is one of HANDSHAKE_OK, HANDSHAKE_REJECTED, TIMEOUT, DNS_ERROR,
# CONNECTION_REFUSED, CERT_ERROR, AMBIGUOUS_TRACE, UNKNOWN. A non-zero exit
# code alone is never taken as evidence of a cryptographic incompatibility,
# and HANDSHAKE_REJECTED alone says nothing about the reason.
classify_s_client() {
  local id=$1 out err rc
  out="${RESULTS_DIR}/${id}.stdout.txt"; err="${RESULTS_DIR}/${id}.trace.txt"
  rc=$(cat "${RESULTS_DIR}/${id}.exit")
  parse_trace "${err}" > "${RESULTS_DIR}/${id}.parsed.txt"
  CONNECTIONS=$(wc -l < "${RESULTS_DIR}/${id}.parsed.txt" | tr -d ' ')
  CONN=$(head -n 1 "${RESULTS_DIR}/${id}.parsed.txt")
  [[ -n "${CONN}" ]] || CONN="random=-|offered=-|key_shares=-|hrr=-|retry_key_shares=-|retry_random=-|selected=-|alert=-|finished=0|reasons=-"
  RANDOM_CH=$(field "${CONN}" random)
  OFFERED=$(field "${CONN}" offered)
  KEY_SHARES=$(field "${CONN}" key_shares)
  HRR=$(field "${CONN}" hrr)
  SELECTED=$(field "${CONN}" selected)
  ALERT=$(field "${CONN}" alert)
  FINISHED=$(field "${CONN}" finished)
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
  elif [[ "${CONNECTIONS}" -gt 1 ]]; then
    OUTCOME=AMBIGUOUS_TRACE
  elif [[ "${SELECTED}" != "-" && "${FINISHED}" -ge 2 ]] && grep -qE '^New, TLSv1\.3, Cipher is ' "${out}"; then
    OUTCOME=HANDSHAKE_OK
  elif [[ "${CONNECTIONS}" == 1 && "${SELECTED}" == "-" && "${ALERT}" == Received:* ]]; then
    # The server answered with a fatal alert before any final ServerHello.
    # Generic: the alert alone does not say why.
    OUTCOME=HANDSHAKE_REJECTED
  else
    OUTCOME=UNKNOWN
  fi
  echo "outcome=${OUTCOME} exit=${rc} connections=${CONNECTIONS} selected=${SELECTED} hrr=${HRR} summary_group=${SUMMARY_GROUP} alert=${ALERT} finished=${FINISHED} http=${HTTP_STATUS}" \
    >> "${RESULTS_DIR}/${id}.parsed.txt"
}

# Inbound server policy (set by verify-tls.sh from /api/crypto).
INBOUND_POLICY="${INBOUND_POLICY:-}"

# check_s_client <id> <description> <host> <groups|default> <path> <expect> <body substring>
#   expect: success:<any|classical|hybrid|group name>  or  reject:group-mismatch
# host "app" is the Java server (JSSE evidence from the app's debug log);
# host "upstream-*" is an OpenSSL server, recreated first so that its log
# holds only this connection. Collection (Docker) and evaluation (files in
# ${RESULTS_DIR}) are separate so the evaluation can be tested on fixtures.
check_s_client() {
  local id=$1 desc=$2 host=$3 groups=$4 path=$5 expect=$6 body=$7 policy="" r
  case "${expect}" in success:*|reject:group-mismatch) ;; *) die "unknown expectation '${expect}' for ${id}" ;; esac
  rm -f "${RESULTS_DIR}/${id}.collect-error"

  if [[ "${host}" == upstream-* ]]; then
    r=$(fresh_peer "${host}") || { record FAIL "${id}" "${desc}" "fresh-peer: ${r}"; return 0; }
    policy=$(peer_policy "${host}") || policy=""
  else
    policy=${INBOUND_POLICY}
  fi

  run_s_client "${id}" "${host}" "${groups}" "${path}"

  if [[ "${host}" == upstream-* ]]; then
    wait_peer_connections "${host}" "${RESULTS_DIR}/${id}.server-trace.txt" "${RESULTS_DIR}/${id}.server-parsed.txt" \
      || echo "log-read-error(${host})" >> "${RESULTS_DIR}/${id}.collect-error"
  elif [[ "${expect}" == reject:* ]]; then
    local rnd rc_log=0
    rnd=$(field "$(parse_trace "${RESULTS_DIR}/${id}.trace.txt" | head -n 1)" random)
    wait_log_contains app "${RESULTS_DIR}/${id}.app-log.txt" "${rnd}" || rc_log=$?
    [[ "${rc_log}" != 2 ]] || echo "log-read-error(app)" >> "${RESULTS_DIR}/${id}.collect-error"
  fi

  evaluate_s_client "${id}" "${desc}" "${host}" "${groups}" "${expect}" "${body}" "${policy}"
}

# evaluate_s_client <id> <description> <host> <groups> <expect> <body> <peer policy>
# Reads ${RESULTS_DIR}/<id>.{stdout.txt,trace.txt,exit} and, when present,
# <id>.server-trace.txt (OpenSSL peer log) or <id>.app-log.txt (JSSE debug log).
evaluate_s_client() {
  local id=$1 desc=$2 host=$3 groups=$4 expect=$5 body=$6 policy=$7
  local out="${RESULTS_DIR}/${id}.stdout.txt" ok=true why="" ev srv="" r peer=""
  [[ "${host}" == upstream-* ]] && peer=${host}
  classify_s_client "${id}"
  if [[ -s "${RESULTS_DIR}/${id}.collect-error" ]]; then ok=false; why+=" $(tr '\n' ' ' < "${RESULTS_DIR}/${id}.collect-error")"; fi

  # Sanity: the client must have offered exactly the groups we asked for.
  if [[ "${groups}" != default && "$(canon_groups "${OFFERED}")" != "$(canon_groups "${groups}")" ]]; then
    ok=false; why+=" offered(${OFFERED})!=requested(${groups})"
  fi

  # Server-side view of the same connection (OpenSSL peers): exactly one
  # connection, and it must be ours (same ClientHello random).
  local srec="" scount=0
  if [[ -n "${peer}" ]]; then
    if [[ -f "${RESULTS_DIR}/${id}.server-trace.txt" ]]; then
      parse_trace "${RESULTS_DIR}/${id}.server-trace.txt" > "${RESULTS_DIR}/${id}.server-parsed.txt"
      scount=$(wc -l < "${RESULTS_DIR}/${id}.server-parsed.txt" | tr -d ' ')
    fi
    if [[ "${scount}" == 0 ]]; then ok=false; why+=" server-evidence-missing(no handshake in ${peer} log)"
    elif [[ "${scount}" -gt 1 ]]; then ok=false; why+=" AMBIGUOUS_EVIDENCE(${scount} connections at ${peer})"
    else
      srec=$(head -n 1 "${RESULTS_DIR}/${id}.server-parsed.txt")
      [[ "$(field "${srec}" random)" == "${RANDOM_CH}" ]] || { ok=false; why+=" server-connection-is-not-this-client(random mismatch)"; srec=""; }
    fi
  fi

  case "${expect}" in
    success:*)
      local want=${expect#success:}
      [[ "${OUTCOME}" == HANDSHAKE_OK ]] || { ok=false; why+=" outcome(${OUTCOME})!=HANDSHAKE_OK"; }
      group_matches "${SELECTED}" "${want}" || { ok=false; why+=" group(${SELECTED})!~${want}"; }
      [[ "$(lower "${SUMMARY_GROUP}")" == "$(lower "${SELECTED}")" ]] \
        || { ok=false; why+=" summary_group(${SUMMARY_GROUP})!=serverhello(${SELECTED})"; }
      grep -q '^Verify return code: 0 (ok)' "${out}" || { ok=false; why+=" cert-verification"; }
      grep -q '^Protocol: TLSv1.3' "${out}" || { ok=false; why+=" not-TLSv1.3"; }
      [[ "${HTTP_STATUS}" == 200 ]] || { ok=false; why+=" http(${HTTP_STATUS})!=200"; }
      grep -qF "${body}" "${out}" || { ok=false; why+=" body-missing"; }
      if [[ -n "${srec}" ]]; then
        [[ "$(field "${srec}" selected)" == "${SELECTED}" ]] || { ok=false; why+=" server-selected($(field "${srec}" selected))!=client-view"; }
        srv="server_selected=$(field "${srec}" selected)"
      fi
      ;;
    reject:group-mismatch)
      [[ "${OUTCOME}" == HANDSHAKE_REJECTED ]] || { ok=false; why+=" outcome(${OUTCOME})!=HANDSHAKE_REJECTED"; }
      [[ "${HRR}" == "-" ]] || { ok=false; why+=" hrr-received(${HRR})"; }
      r=$(assert_disjoint_policy "${OFFERED}" "${policy}") || { ok=false; why+="${r}"; }
      if [[ -n "${peer}" ]]; then
        if [[ -n "${srec}" ]]; then
          r=$(openssl_rejection_evidence "${srec}") || { ok=false; why+="${r}"; }
          # The client must have received the alert the server says it sent.
          [[ "Received:$(field "${srec}" alert | sed 's/^Sent://')" == "${ALERT}" ]] \
            || { ok=false; why+=" client-alert(${ALERT})!=server-alert($(field "${srec}" alert))"; }
          srv="server_alert=$(field "${srec}" alert) server_reason=$(field "${srec}" reasons)"
        fi
      else
        local seg="${RESULTS_DIR}/${id}.server-evidence.txt" nks jfatal
        : > "${seg}"
        if [[ -f "${RESULTS_DIR}/${id}.app-log.txt" ]]; then
          jsse_segment "${RESULTS_DIR}/${id}.app-log.txt" "${RANDOM_CH}" server > "${seg}"
        fi
        nks=$(canon_groups "${KEY_SHARES}" | tr ',' '\n' | grep -c . || true)
        r=$(jsse_rejection_evidence "${seg}" "${policy}" "${nks}") || { ok=false; why+="${r}"; }
        # The alert on the wire must be the one JSSE raised for this connection,
        # e.g. Fatal (UNEXPECTED_MESSAGE) -> "unexpected message(10)".
        jfatal=$(grep -m1 -oE '\|Fatal \([A-Z_]+\)' "${seg}" | sed -E 's/.*\(([A-Z_]+)\)/\1/' | tr 'A-Z_' 'a-z ' || true)
        [[ -n "${jfatal}" && "${ALERT}" == "Received:${jfatal}("* ]] \
          || { ok=false; why+=" client-alert(${ALERT})!=jsse-fatal(${jfatal:--})"; }
        srv="server=jsse fatal=${jfatal:--}"
      fi
      ;;
  esac

  ev="outcome=${OUTCOME} group=${SELECTED} alert=${ALERT} http=${HTTP_STATUS} offered=${OFFERED}"
  [[ "${expect}" == reject:* ]] && ev+=" peer_policy=${policy:-?}"
  [[ -n "${srv}" ]] && ev+=" ${srv}"
  printf '%s\n' "${ev}" > "${RESULTS_DIR}/${id}.evidence.txt"
  if ${ok}; then record PASS "${id}" "${desc}" "${ev}"; else record FAIL "${id}" "${desc}" "${ev} |${why}"; fi
}

# check_java_upstream <id> <description> <target> <expect>
# Java HttpClient (inside the app) -> upstream-<target>, triggered through
# GET /api/upstream?target=<target>. The upstream is recreated first; its log
# must then show exactly one connection, made by the app's JVM (the
# ClientHello random appears as "Produced ClientHello" in the app's JSSE log).
check_java_upstream() {
  local id=$1 desc=$2 target=$3 expect=$4 svc="upstream-$3" policy r rnd rc_log=0
  case "${expect}" in success:*|reject:group-mismatch) ;; *) die "unknown expectation '${expect}' for ${id}" ;; esac
  rm -f "${RESULTS_DIR}/${id}.collect-error"
  r=$(fresh_peer "${svc}") || { record FAIL "${id}" "${desc}" "fresh-peer: ${r}"; return 0; }
  policy=$(peer_policy "${svc}") || policy=""

  if [[ "${LAB_OUTBOUND_ATTRIBUTION:-jsse-random}" == exclusive-peer ]]; then
    echo "before $(peer_exclusive "${svc}")" > "${RESULTS_DIR}/${id}.peer-exclusive.txt"
  fi
  run_s_client "${id}" app default "/api/upstream?target=${target}"
  if [[ "${LAB_OUTBOUND_ATTRIBUTION:-jsse-random}" == exclusive-peer ]]; then
    echo "after $(peer_exclusive "${svc}")" >> "${RESULTS_DIR}/${id}.peer-exclusive.txt"
  fi

  wait_peer_connections "${svc}" "${RESULTS_DIR}/${id}.upstream-trace.txt" "${RESULTS_DIR}/${id}.upstream-parsed.txt" \
    || echo "log-read-error(${svc})" >> "${RESULTS_DIR}/${id}.collect-error"
  rnd=$(field "$(head -n 1 "${RESULTS_DIR}/${id}.upstream-parsed.txt" 2>/dev/null || true)" random)
  if [[ "${LAB_OUTBOUND_ATTRIBUTION:-jsse-random}" == exclusive-peer ]]; then
    read_service_log app "${RESULTS_DIR}/${id}.app-log.txt" || rc_log=2   # no client random to wait for
  else
    wait_log_contains app "${RESULTS_DIR}/${id}.app-log.txt" "${rnd}" || rc_log=$?
  fi
  [[ "${rc_log}" != 2 ]] || echo "log-read-error(app)" >> "${RESULTS_DIR}/${id}.collect-error"

  evaluate_java_upstream "${id}" "${desc}" "${target}" "${expect}" "${policy}"
}

# evaluate_java_upstream <id> <description> <target> <expect> <peer policy>
# Reads <id>.{stdout.txt,trace.txt,exit} (the call to the app),
# <id>.upstream-trace.txt (the peer's log) and <id>.app-log.txt (app log with JSSE debug).
evaluate_java_upstream() {
  local id=$1 desc=$2 target=$3 expect=$4 policy=$5 svc="upstream-$3"
  local out="${RESULTS_DIR}/${id}.stdout.txt" app_log="${RESULTS_DIR}/${id}.app-log.txt" ok=true why="" r
  classify_s_client "${id}"
  local inbound_outcome=${OUTCOME} http=${HTTP_STATUS}
  if [[ -s "${RESULTS_DIR}/${id}.collect-error" ]]; then ok=false; why+=" $(tr '\n' ' ' < "${RESULTS_DIR}/${id}.collect-error")"; fi
  [[ "${inbound_outcome}" == HANDSHAKE_OK ]] || { ok=false; why+=" call-to-app(${inbound_outcome})"; }

  local count=0 rec="" offered="-" selected="-" alert="-"
  if [[ -f "${RESULTS_DIR}/${id}.upstream-trace.txt" ]]; then
    parse_trace "${RESULTS_DIR}/${id}.upstream-trace.txt" > "${RESULTS_DIR}/${id}.upstream-parsed.txt"
    count=$(wc -l < "${RESULTS_DIR}/${id}.upstream-parsed.txt" | tr -d ' ')
  fi
  if [[ "${count}" == 0 ]]; then ok=false; why+=" server-evidence-missing(no handshake in ${svc} log)"
  elif [[ "${count}" -gt 1 ]]; then ok=false; why+=" AMBIGUOUS_EVIDENCE(${count} connections at ${svc})"
  else
    rec=$(head -n 1 "${RESULTS_DIR}/${id}.upstream-parsed.txt")
    offered=$(field "${rec}" offered); selected=$(field "${rec}" selected); alert=$(field "${rec}" alert)
    if [[ "${LAB_OUTBOUND_ATTRIBUTION:-jsse-random}" == exclusive-peer ]]; then
      # No SunJSSE trace exists for a non-JSSE client: the connection is the
      # app's because the app was the only non-peer container on the peer's
      # networks before and after the call, and the peer saw exactly one
      # connection, which is not the trigger client's own connection.
      local ex="${RESULTS_DIR}/${id}.peer-exclusive.txt"
      [[ "$(grep -c '^\(before\|after\) exclusive=yes ' "${ex}" 2>/dev/null)" == 2 ]] \
        || { ok=false; why+=" connection-not-attributed-to-app(peer not exclusive to app: $(if [[ -f "${ex}" ]]; then tr '\n' ' ' < "${ex}"; else echo no-snapshot; fi))"; }
      [[ "$(field "${rec}" random)" != "${RANDOM_CH}" ]] || { ok=false; why+=" peer-connection-is-the-trigger-client"; }
    else
      local seg="${RESULTS_DIR}/${id}.java-client-evidence.txt"
      : > "${seg}"
      if [[ -f "${app_log}" ]]; then jsse_segment "${app_log}" "$(field "${rec}" random)" client > "${seg}"; fi
      [[ -s "${seg}" ]] || { ok=false; why+=" connection-not-attributed-to-app(random not in app JSSE log)"; }
    fi
  fi

  case "${expect}" in
    success:*)
      if [[ -n "${rec}" ]]; then
        group_matches "${selected}" "${expect#success:}" || { ok=false; why+=" server-selected(${selected})!~${expect#success:}"; }
        [[ "$(field "${rec}" finished)" -ge 2 ]] || { ok=false; why+=" handshake-incomplete"; }
        [[ "${alert}" == "-" ]] || { ok=false; why+=" fatal-alert(${alert})"; }
      fi
      [[ "${http}" == 200 ]] || { ok=false; why+=" http(${http})!=200"; }
      grep -q '"success":true' "${out}" || { ok=false; why+=" json-success"; }
      grep -q '"httpStatus":200' "${out}" || { ok=false; why+=" upstream-status"; }
      grep -q '"tlsProtocol":"TLSv1.3"' "${out}" || { ok=false; why+=" not-TLSv1.3"; }
      ;;
    reject:group-mismatch)
      r=$(assert_disjoint_policy "${offered}" "${policy}") || { ok=false; why+="${r}"; }
      if [[ -n "${rec}" ]]; then r=$(openssl_rejection_evidence "${rec}") || { ok=false; why+="${r}"; }; fi
      [[ "${http}" == 502 ]] || { ok=false; why+=" http(${http})!=502"; }
      grep -q '"failure":"TLS_HANDSHAKE_FAILED"' "${out}" || { ok=false; why+=" json-failure-category"; }
      grep -qE "Upstream '${target}' \(.*category=TLS_HANDSHAKE_FAILED" "${app_log}" 2>/dev/null \
        || { ok=false; why+=" app-log"; }
      ! grep -qE '"(trace|stackTrace)"|at java\.base/' "${out}" || { ok=false; why+=" stack-trace-leaked"; }
      ;;
  esac

  local ev="http=${http} server_selected=${selected} alert=${alert} java_offered=${offered}"
  [[ "${expect}" == reject:* ]] && ev+=" peer_policy=${policy:-?} server_reason=$(field "${rec:-x=-}" reasons)"
  printf '%s\n' "${ev}" > "${RESULTS_DIR}/${id}.evidence.txt"
  if ${ok}; then record PASS "${id}" "${desc}" "${ev}"; else record FAIL "${id}" "${desc}" "${ev} |${why}"; fi
}

# probe_ok <id> <body> - verified TLS 1.3, HTTP 200 and the intended response body.
probe_ok() {
  local out="${RESULTS_DIR}/$1.stdout.txt"
  [[ "${OUTCOME}" == HANDSHAKE_OK && "${HTTP_STATUS}" == 200 ]] \
    && grep -q '^Verify return code: 0 (ok)' "${out}" \
    && grep -q '^Protocol: TLSv1.3' "${out}" \
    && grep -qF "$2" "${out}"
}

# wait_for_app <overall seconds> - repeats a verified probe of GET /api/hello
# until it passes probe_ok. Each attempt is bounded by TEST_TIMEOUT (inside
# the container) and PROBE_WALL_TIMEOUT (host); no attempt starts after the
# overall deadline. Sets READY_ELAPSED and READY_ATTEMPTS.
wait_for_app() {
  local start deadline
  start=$(date +%s); deadline=$(( start + ${1:-90} )); READY_ATTEMPTS=0
  while (( $(date +%s) < deadline )); do
    READY_ATTEMPTS=$(( READY_ATTEMPTS + 1 ))
    run_s_client readiness-app app default /api/hello
    classify_s_client readiness-app
    if probe_ok readiness-app '{"message":"Hello from Java PQC Lab"}'; then
      READY_ELAPSED=$(( $(date +%s) - start )); return 0
    fi
    sleep 2
  done
  READY_ELAPSED=$(( $(date +%s) - start ))
  return 1
}
