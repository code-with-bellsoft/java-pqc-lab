# Experiment 00 baseline: corrections after the independent review

**Review answered:** `docs/reviews/00-baseline-review.md` (verdict FAIL, reviewed
commit `41ca015`). **Status:** all findings addressed. The corrected baseline
awaits independent re-review. The Java 27 experiment has not been started.

Every finding was accepted. No finding is disputed. One acceptance item is
met by a different mechanism than the review's example, and is explained under
MAJOR 2.

## 1. BLOCKER: a generic fatal alert could satisfy the group-mismatch check

**Reproduced first.** `scripts/tests/fixtures/client-reject-protocol-version.trace`
is the real Test B trace (`-groups X25519MLKEM768` → Java) with the alert
changed to `protocol version(70)`. The classifier still calls it
`HANDSHAKE_REJECTED`, which is kept for diagnosis. That alone satisfied the
old `reject` expectation. `server-reject-other-alert.log` does the same on
the outbound side: a sent `protocol_version` alert with an unrelated OpenSSL
reason, which the old checker accepted as "any sent fatal alert".

**Correction.** The expectation is now `reject:group-mismatch`
(`scripts/expectations/baseline.env`). It passes only if all of these hold
(`scripts/lib.sh`: `assert_disjoint_policy`, `openssl_rejection_evidence`,
`jsse_segment`, `jsse_rejection_evidence`, `evaluate_s_client`,
`evaluate_java_upstream`):

1. **Disjoint offer and effective policy.** The offer is read from the trace.
   The policy is the `-groups` argument of the running OpenSSL container, or,
   for the Java server, the named groups of an `SSLEngine` built from the
   `SSLContext` that Tomcat initialised for the connector. That uses the new
   `InboundTlsPolicy`, exposed as `/api/crypto` →
   `tlsConfiguration.inboundServer`. The engine gets the host config's
   protocols and ciphers, as Tomcat's endpoint applies them. Bytecode
   inspection of Tomcat 11.0.27 `AbstractEndpoint.createSSLEngine` shows that
   it overrides named groups only when `SSLHostConfig.groups` is set. The
   value is therefore marked authoritative only while that attribute is unset,
   and the check fails otherwise. An unknown policy also fails.
2. **No final ServerHello and no HelloRetryRequest.**
3. **Server-side evidence for the same connection**, matched by ClientHello
   random:
   * OpenSSL peers: reason `no suitable key share`, a sent
     `handshake_failure`/`insufficient_security` alert, and the client
     received that same alert.
   * Java 21 JSSE (the suite now runs the app with
     `-Djavax.net.debug=ssl:handshake`): `"named groups":
     [UNDEFINED-NAMED-GROUP(4588)]`, `Ignore unsupported named group` for each
     key share, and `Fatal (UNEXPECTED_MESSAGE): Unexpected key_share extension
     in HelloRetryRequest` thrown from `KeyShareExtension$HRRKeyShareProducer`
     (JSSE decided on an HRR and found no group to request). No ServerHello
     was produced, and the alert the client received matches that JSSE fatal.
     Only that connection's thread is used, from the matching ClientHello
     onward. This is the version-specific signature observed on 21.0.13.1+5.
     Any other signature fails closed.

The successful same-peer positive controls are retained. They are the
OpenSSL hybrid client → hybrid-only upstream, and the X25519 client → the
Java server. DNS, refusal, hostname and timeout controls still classify
separately, both live (`ctl-*`) and on saved traces.

## 2. BLOCKER: the runner could report success with missing phases

**Correction** (`scripts/run-all-tests.sh`, `scripts/lib.sh`):

* `lib.sh` lists the required check IDs: 12 runner, 7 inbound, 4 outbound,
  23 in total. `check_completeness` reports `missing`, `duplicate`,
  `unexpected` and `malformed` rows.
* Both phases always run. Each phase's exit status is recorded in
  `phases.tsv` as `completed`, `failed-checks` or `aborted(exit n)`. Its
  stderr is kept in `<phase>.stderr.log`. Each phase also checks its own
  completeness and exits 2 if incomplete.
* An `EXIT` trap computes the verdict on every exit, including `die` and
  `set -e` aborts in the runner section. It writes `verdict.txt` with the
  missing checks and phase states, and runs `--down` cleanup for this Compose
  project only. The run passes only with exactly one PASS per required ID, no
  FAIL, a completed runner section and both phases `completed`.
* The complete build output goes to `build.log`. It used to be cut to 3 lines.
* A test-only hook (`LAB_FAULT_ABORT_PHASE`, `LAB_FAULT_ABORT_AFTER_ROWS` in
  `record`) aborts a real phase at a chosen row. It is inert unless set, and
  the runner can never pass while it is set.

## 3. MAJOR: retries were confused with final selections

**Reproduced first.** A real HRR capture
(`client-hrr-success.trace`: `-groups X25519:X25519MLKEM768`, key share for
X25519 only, against the hybrid-only peer) shows that OpenSSL prints the
HelloRetryRequest as a `ServerHello` with the fixed RFC 8446 random. The
old parser emitted two records and took the HRR group as "selected".

**Correction.** `parse_trace` now emits one record per connection. It
identifies the HRR by its random (`hrr=`). It attaches the second ClientHello
with the same random to the same connection. A different random starts a new
connection, which covers an abandoned HRR. `selected` comes from the final
ServerHello only, and `finished` counts Finished messages, so a truncated
handshake is incomplete. Group matching uses exact names (the baseline
expectations now name `x25519`/`X25519MLKEM768`). Categories accept only
recognised group lists, so standalone `MLKEM768` and unknown code points match
neither `hybrid` nor `classical` nor `any`. Raw traces are retained.

## 4. MAJOR: outbound attribution depended on a quiet shared service

**Correction.**

* **Disposable peers.** Every check against an upstream first recreates that
  upstream (`fresh_peer`). It verifies that the new container runs the
  verified OpenSSL image ID and kept its IP address, because the JVM caches
  DNS. A changed IP fails the check rather than weakening DNS caching.
* **Correlation, fail closed.** The peer log must contain exactly one
  connection with the client's ClientHello random. For Java calls, that random
  must appear as a `Produced ClientHello` in the app's JSSE log. Zero
  connections means missing evidence, and more than one fails as
  `AMBIGUOUS_EVIDENCE`. The log is polled for up to `EVIDENCE_TIMEOUT` and
  read again once more to catch late extra connections.
* **Log reads.** `read_service_log` no longer suppresses errors. A failed
  `compose logs` fails the check (`log-read-error`).
* **One OpenSSL build everywhere.** The runner builds first and records the
  OpenSSL image ID. It generates the PKI with that ID (stored in the PKI
  marker) and regenerates it if the marker names another image. It checks the
  ID of both peers and confirms the tag has not moved. It records
  `openssl version -a` and asserts `3.5.10` (check `openssl-image`).
* **Isolation.** `COMPOSE_PROJECT_NAME`, `APP_HOST_PORT`, `APP_IMAGE_TAG`,
  `OPENSSL_IMAGE` (compose.yaml now reads it), `CERTS_DIR` (compose.yaml
  mounts `${LAB_CERTS_DIR}`) and `RESULTS_ROOT` separate runs.

The review's acceptance allows the concurrent connection to be "excluded or"
cause "an explicit ambiguous-evidence failure". Outbound peers take the second
option. For the inbound JSSE evidence the first option applies: other
connections are excluded by random and thread.

## 5. MINOR: convenience checks overstated their evidence

* **Readiness** reuses the verified probe: certificate verification OK, TLS
  1.3, HTTP 200 and the exact JSON body. It has an overall deadline
  (`READY_TIMEOUT`, 90 s) and starts no attempt after it.
* **Time limits** are reported separately. `TEST_TIMEOUT` (15 s) applies
  inside the container. `PROBE_WALL_TIMEOUT` (60 s, host `timeout`) covers
  each whole probe including Docker start-up. Peer-log waits are bounded by
  `EVIDENCE_TIMEOUT` (15 s).
* **App image inventory** now runs `docker export` + `tar -t` on the whole
  image filesystem, so no runtime permissions apply. It searches for
  `openssl`, `libssl*.so`, `libcrypto*.so` and `tcnative`. It fails if the
  inventory errors or if the listing lacks the JRE (`bin/java`) or the JAR.
* **Versions.** `versions.txt` records Docker, Compose, platform, project, image
  refs and IDs, the OpenSSL version, the Java runtime/vendor, the security
  providers and the ML-KEM/ML-DSA lookups. `crypto-runtime` asserts the exact
  `21.0.13.1+5-LTS`. The new `crypto-mlkem` check asserts that the ML-KEM
  `KeyPairGenerator` resolves via `SunJCE`. The new `crypto-inbound-policy`
  check asserts the inbound listener's groups are known and contain no hybrid
  group.
* **README**: providers corrected (ML-KEM via `SunJCE`, ML-DSA via `SUN`). It
  also documents the evidence rules, isolation, time limits and tests.

Found and fixed along the way: `generate-certs.sh` passed a POSIX build
context to `docker build` under Git Bash when the OpenSSL image was missing.
On Git Bash, `grep -i` aborted (SIGABRT) on the multi-megabyte JSSE log, so
the log search now uses `LC_ALL=C grep -F`.

## OBSERVATION: Tomcat advisory scope

No dependency change was made. Tomcat stays 11.0.27, as measured, so the
JDK comparison keeps the same dependency set. The review's scope note
stands.

## Tests and results

All runs: Docker Engine 29.10.1, Compose 5.8.1, linux/amd64, Docker Desktop on
Windows 11, Git Bash. All runs used isolated Compose projects, ports, tags and
PKI directories, so the owner's running `java-pqc-lab` stack was not touched.

### Harness regression tests: `scripts/tests/test-harness.sh`, 75 passed, 0 failed

These run with no Docker, on real and minimally edited traces
(`scripts/tests/fixtures/README.md` lists which are which). They cover:

* **Blocker 1.** Unrelated alert (`protocol_version`) to a hybrid-only offer,
  inbound and outbound: FAIL. Unrelated JSSE fatal: FAIL. Missing app log or
  JSSE fatal: FAIL. Missing OpenSSL reason: FAIL. Nonempty intersection or
  unknown policy: FAIL. Peer log of another connection: FAIL. The real Java 21
  and OpenSSL rejections: PASS.
* **Trace parsing.** Ordinary success, HRR then success (client and server
  side), HRR then failure, HRR alone, abandoned HRR followed by another
  connection, two independent handshakes, a truncated trace, an unknown group
  and standalone `MLKEM768`. None of the negative ones satisfies a hybrid
  success.
* **Attribution.** Extra connection → `AMBIGUOUS_EVIDENCE`. Missing peer log,
  simulated `compose logs` failure, and a peer connection not made by the app
  all fail.
* **Classification.** The real DNS, refused, hostname and timeout traces
  classify separately.
* **Completeness.** Missing, duplicate, unexpected and malformed rows, and the
  fault hook.

Each negative case was confirmed to fail for its intended reason (the reasons
are printed in the summary row).

### Runner integration tests: `scripts/tests/test-runner-integration.sh`, 38 passed, 0 failed

Run `pqc-itest-124200`. A sentinel Compose project was running throughout and
was still running after every case.

| Case | Result |
|---|---|
| Inbound phase aborted before its first row, `--down` | runner rc 1, `verdict=FAIL`, `phase-inbound:aborted(exit 97)`. All 7 inbound IDs reported `missing:`. The outbound phase still ran to completion, and the stderr was preserved. Only that project's containers and network were removed. |
| Outbound phase aborted after 2 PASS rows, `--down` | runner rc 1, exactly the 2 PASS rows present and no FAIL row. `missing:up-openssl-hybrid-to-hybrid-only` and `missing:up-openssl-x25519-to-hybrid-only` reported, `phase-outbound:aborted(exit 97)`. Only that project was removed. |
| Runner section aborted after 2 rows, `--down` | runner rc 1, `runner-section-aborted`, both phases `not-run`, cleanup ran, and only that project was removed |
| Concurrent unrelated client looping on `upstream-compatible` during a Java → compatible check | `FAIL ... AMBIGUOUS_EVIDENCE(15 connections at upstream-compatible)`. The same check without the extra client: PASS. |

Earlier attempts at this test failed because of two defects in the *test
setup*, both fixed. The OpenSSL image was pre-built with `docker build`, whose
image ID differs from the `compose build` one. The sentinel also shared the
cases' PKI directory. In those attempts the runner did what it should: it
refused the foreign-image PKI, aborted, reported every missing check, exited
non-zero and removed only its own project. The peer-image check likewise
caught a tag moved by a rebuild.

### Complete verification suite: `scripts/run-all-tests.sh --down`, 23 passed, 0 failed, exit 0

The final run, on the committed code, was `results/verify/run-20261210T124250Z`
(Git-ignored): project `pqc-verify`, port 18443, tags `java21-verify` and
`openssl:verify`, its own PKI. Its `verdict.txt` reads `verdict=PASS` with
runner, inbound and outbound all `completed`. An earlier full run on
intermediate code failed (exit 1) on `crypto-inbound-policy` and
`tls-b-hybrid-only`. Tomcat's `AbstractProtocol.getName()` returns the
connector name with embedded quotes, so the inbound policy was rejected as
unknown. That was fixed in `InboundTlsPolicy`, and the run is reported here
because it shows the policy check failing closed.

| Check | Status | Observed |
|---|---|---|
| `ready` | PASS | verified TLS1.3 + HTTP 200 + body after 2s, 1 attempt(s) |
| `app-nonroot` | PASS | uid=10001 |
| `app-no-openssl` | PASS | none among 759 image entries |
| `tomcat-jsse` | PASS | https-jsse-nio-8443 |
| `openssl-image` | PASS | OpenSSL 3.5.10 image=3d2f4a4fd84c |
| `api-hello` | PASS | outcome=HANDSHAKE_OK group=x25519 alert=- http=200 offered=X25519MLKEM768,x25519,secp256r1,x448,secp384r1,secp521r1,ffdhe2048,ffdhe3072 |
| `crypto-endpoint` | PASS | http=200 verified TLS |
| `crypto-runtime` | PASS | java.runtime.version=21.0.13.1+5-LTS |
| `crypto-mlkem` | PASS | available=true provider=SunJCE |
| `crypto-hybrid-groups` | PASS | [] |
| `crypto-inbound-policy` | PASS | https-jsse-nio-8443 [x25519,secp256r1,secp384r1,secp521r1,x448,ffdhe2048,ffdhe3072,ffdhe4096,ffdhe6144,ffdhe8192] |
| `crypto-negotiation-note` | PASS | negotiated.observableHere=false |
| `tls-a-default` | PASS | outcome=HANDSHAKE_OK group=x25519 alert=- http=200 offered=X25519MLKEM768,x25519,secp256r1,x448,secp384r1,secp521r1,ffdhe2048,ffdhe3072 |
| `tls-b-hybrid-only` | PASS | outcome=HANDSHAKE_REJECTED group=- alert=Received:unexpected message(10) http=- offered=X25519MLKEM768 peer_policy=x25519,secp256r1,secp384r1,secp521r1,x448,ffdhe2048,ffdhe3072,ffdhe4096,ffdhe6144,ffdhe8192 server=jsse fatal=unexpected message |
| `tls-c-x25519-only` | PASS | outcome=HANDSHAKE_OK group=x25519 alert=- http=200 offered=x25519 |
| `ctl-dns` | PASS | outcome=DNS_ERROR |
| `ctl-refused` | PASS | outcome=CONNECTION_REFUSED |
| `ctl-cert` | PASS | outcome=CERT_ERROR |
| `ctl-timeout` | PASS | outcome=TIMEOUT |
| `up-java-compatible` | PASS | http=200 server_selected=x25519 alert=- java_offered=x25519,secp256r1,secp384r1,secp521r1,x448,ffdhe2048,ffdhe3072,ffdhe4096,ffdhe6144,ffdhe8192 |
| `up-java-hybrid-only` | PASS | http=502 server_selected=- alert=Sent:handshake failure(40) java_offered=x25519,secp256r1,secp384r1,secp521r1,x448,ffdhe2048,ffdhe3072,ffdhe4096,ffdhe6144,ffdhe8192 peer_policy=x25519mlkem768 server_reason=no suitable key share |
| `up-openssl-hybrid-to-hybrid-only` | PASS | outcome=HANDSHAKE_OK group=X25519MLKEM768 alert=- http=200 offered=X25519MLKEM768 server_selected=X25519MLKEM768 |
| `up-openssl-x25519-to-hybrid-only` | PASS | outcome=HANDSHAKE_REJECTED group=- alert=Received:handshake failure(40) http=- offered=x25519 peer_policy=x25519mlkem768 server_alert=Sent:handshake failure(40) server_reason=no suitable key share |

### Maven tests

* Uncached build stage, Liberica JDK 21.0.13.1+5
  (`docker build --no-cache --target build -f docker/app.Dockerfile .`):
  **21 tests, 0 failures, 0 errors, 0 skipped, BUILD SUCCESS**. The 18
  existing tests plus 3 new ones in `InboundTlsPolicyTest`.
  `PqcLabApplicationTest` also asserts that no inbound policy is claimed
  without a real Tomcat listener.
* The full suite's image build (`build.log`) reported the same 21/0/0/0. Its
  Maven layer was a BuildKit cache hit of the same sources.
* Host `mvn test` on JDK 25.0.3: exit 0. This is not the baseline runtime, and
  it is reported for completeness only.

## Not covered and still open

* Linux host file-mode enforcement and arm64 remain untested. The review's
  "checks left open" are unchanged.
* The JSSE rejection signature is specific to the pinned Java 21 runtime. A
  later runtime that rejects differently fails closed until its evidence is
  described.
* The concurrent-connection test exercised an outbound peer. Inbound exclusion
  of other connections is covered by fixture tests: the JSSE segment is
  selected by ClientHello random and thread.
