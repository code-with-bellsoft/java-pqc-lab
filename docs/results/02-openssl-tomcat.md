# Experiment 02 results: OpenSSL and embedded Tomcat on Java 21

**Specification:** `docs/experiments/02-openssl-tomcat.md`. **Branch:**
`experiment/02-openssl-tomcat`, from the approved baseline `3b2ba91`.
**Outcome:** both stages pass all required checks.

* **Stage A.** Installing the OpenSSL toolkit changes nothing for Tomcat. It
  stays on JSSE and still rejects a hybrid-only client. The same container's
  CLI reaches the hybrid-only peer with `X25519MLKEM768`.
* **Stage B.** Tomcat Native 2.0.17 loads, initializes OpenSSL **3.5.10**, and
  the inbound connector negotiates `X25519MLKEM768`. It still accepts an
  X25519-only client.
* **Outbound** Java TLS is unchanged in both stages: SunJSSE, `x25519`, and a
  rejection by the hybrid-only peer.

## Implementation changes

| File | Change |
|---|---|
| `src/main/java/.../tls/OpenSslTomcatConfiguration.java` | new Stage B-only factory customizer, active only with `lab.tomcat.tls-implementation=openssl`. It calls `setUseApr(true)` and selects `OpenSSLImplementation` on the HTTPS connector. It calls `SSLHostConfig.setGroups("X25519MLKEM768,x25519")` in a connector customizer, which Boot runs after applying `server.ssl.*`. Keystore, TLS 1.3 setting, port and endpoints are unchanged. Required by the specification. |
| `src/test/java/.../tls/OpenSslTomcatConfigurationTest.java` | 4 unit tests: inactive by default and with `jsse`, active with `openssl`, sets implementation and groups, leaves non-TLS connectors alone |
| `src/main/resources/application.properties` | `lab.tomcat.tls-implementation=${LAB_TOMCAT_TLS_IMPLEMENTATION:jsse}`. The default is the baseline. |
| `docker/app-openssl.Dockerfile` | new experiment image with three parts. The `tcnative-build` part downloads Tomcat Native 2.0.17, verifies its SHA-512, and runs the standard `native/` build with the specified configure flags. `stage-a` is the pinned runtime digest plus `openssl`, `libssl3` and `libcrypto3` `3.5.10-r0`, the JAR, and user 10001. `stage-b` is `stage-a` plus `apr=1.7.6-r1`, the versioned `libtcnative-2.so.0.0.17` and its symlinks, and `LD_LIBRARY_PATH`. `ldd` must resolve at build time. |
| `compose.openssl-tomcat.yaml` | override for the app only: stage image, `LAB_TOMCAT_TLS_IMPLEMENTATION`, and the lab CA certificate mounted read-only, with no keys |
| `scripts/expectations/openssl-tomcat.env` | `baseline.env` with only the two hybrid-capable inbound rows set to `success:X25519MLKEM768`. Stage A uses `baseline.env`. |
| `scripts/experiments/02-openssl-tomcat.sh` | experiment runner (see below) |

The app endpoints, certificates and PKI generation, upstreams, OpenSSL
image, `compose.yaml`, `run-all-tests.sh`, `lib.sh` and the verify scripts
are unchanged.

The runner works in one isolated project (`java-pqc-openssl-tomcat`) and
writes to a new `results/openssl-tomcat/<id>/` on every invocation. It:

1. builds the OpenSSL test image and the PKI (marker bound to the image ID),
   **one** app artifact (the existing build stage, which runs the Maven
   tests), and both stage images, with the stage layers uncached;
2. for each stage, starts Compose, records the stage evidence checks below,
   runs `verify-tls.sh` and `verify-upstream.sh` with a fresh summary,
   requires every required ID exactly once as PASS, and runs Stage B only
   after Stage A passes;
3. compares the stages fail-closed: a validated JAR SHA-256 equal to the
   artifact, the Java runtime, the installed CLI packages, the PKI and the
   OpenSSL test image.

## Test results

| Suite | Result |
|---|---|
| Experiment runner, `results/openssl-tomcat/20261210t144551z-18553` | **exit 0**; Stage A **22/22**, Stage B **22/22** (11 stage checks + 7 inbound + 4 outbound each; Stage B swaps the CLI probe for an `ldd` check) |
| Baseline regression, `run-all-tests.sh` on this branch (hardened JRE 21, `pqc-exp02-baseline`) | **23/23**, exit 0. The connector is `https-jsse-nio-8443`, there is no OpenSSL in the image, and the customizer is inactive. |
| `scripts/tests/test-harness.sh` | 75/75 |
| Maven, artifact build stage (Liberica JDK 21) | 25 tests (21 existing + 4 new), 0 failures, 0 errors. This was the uncached build of these sources during development; the experiment run reused that layer (`CACHED`). |

Cross-stage comparison, from `comparison.txt`:

* JAR SHA-256 `b0022d1d55ca25b8653e958eeb6b944f19b221340657944b91afaa5837ec4fb1` for the artifact, Stage A and Stage B.
* Java `21.0.13.1+5-LTS` in both stages.
* Installed `libcrypto3-3.5.10-r0 libssl3-3.5.10-r0 openssl-3.5.10-r0` in both stages, matching the pins.
* The same OpenSSL test image `sha256:71c4d01b…2562` and the same PKI marker.

## Evidence

| Evidence | Stage A | Stage B |
|---|---|---|
| Inbound TLS implementation | `Connector [https-jsse-nio-8443]`, with no APR or Tomcat Native log line | `Connector [https-openssl-nio-8443]`, `Loaded Apache Tomcat Native library [2.0.17] using APR version [1.7.6]`, `OpenSSL successfully initialized [OpenSSL 3.5.10 1 Dec 2026]` |
| Loaded library dependencies, from `ldd` in the final container | – | `libssl.so.3 => /usr/lib/libssl.so.3`, `libcrypto.so.3 => /usr/lib/libcrypto.so.3`, `libapr-1.so.0 => /usr/lib/libapr-1.so.0` |
| OpenSSL default → app | `x25519`, HTTP 200 | **`X25519MLKEM768`**, HTTP 200 (ServerHello `NamedGroup: X25519MLKEM768 (4588)`) |
| OpenSSL hybrid-only → app | rejected: JSSE `unexpected_message`, causal group-mismatch evidence | **`X25519MLKEM768`**, HTTP 200 |
| OpenSSL X25519-only → app | `x25519`, HTTP 200 | `x25519`, HTTP 200 (`NamedGroup: ecdh_x25519 (29)`) |
| App-container OpenSSL CLI → hybrid-only peer | `X25519MLKEM768`, verified chain and hostname, TLS 1.3, HTTP 200. The peer's log shows the same connection (same ClientHello random) selecting `X25519MLKEM768`. | not repeated (as specified) |
| TLS 1.2-only client → app | refused, `protocol version(70)` | refused, `protocol version(70)` |
| Java HttpClient → compatible peer | `x25519`, HTTP 200 | `x25519`, HTTP 200 |
| Java HttpClient → hybrid-only peer | rejected, HTTP 502 (`no suitable key share`, `handshake_failure(40)`) | the same |
| OpenSSL controls → hybrid-only peer | hybrid: `X25519MLKEM768`; X25519: rejected with causal evidence | the same |
| Outbound SSLContext | SunJSSE | SunJSSE |
| Container user and Java process (PID 1) | `uid=10001(appuser) gid=10001(appuser)`; `Uid: 10001` | the same |

The CLI version (`OpenSSL 3.5.10 1 Dec 2026`, from `openssl version -a` in
the app container) and the version Tomcat loaded (from the
`AprLifecycleListener` log) are recorded separately. Both are 3.5.10.

Raw traces, parsed records, server logs and app logs are under the run
directory (Git-ignored).

## Deviations

* **Build-only package `annobin=10.75-r21`.** APR's packaged build rules,
  which Tomcat Native's standard build uses, compile with
  `-fplugin=annobin`. The builder image lacks that plugin, so `make`
  failed. Installing the repository package fixes it without changing the
  build. It is not in the runtime image.
* **Download via BuildKit `ADD`** from `downloads.apache.org` (the location
  the specification cites for the checksum). Busybox `wget` in the builder
  failed against apache.org. The pinned SHA-512 is verified before
  extraction.
* **Stage images are rebuilt without layer cache** (`--no-cache-filter
  stage-a,stage-b`). This avoids a stale cached `COPY` layer, as seen in
  experiment 01. The JAR identity is then verified by hash.
* Stage B is the specified `stage-a` image plus APR and Tomcat Native, so
  the OpenSSL CLI is also present in Stage B.

## Limitations

* **`/api/crypto` inbound policy is not meaningful in Stage B.** It builds
  an engine from Tomcat's OpenSSL context, and its `namedGroups`/`protocols`
  fields come from an uninitialised OpenSSL engine (e.g.
  `SSLv2Hello…TLSv1.2`). It correctly reports
  `namedGroupsAuthoritative=false` because Tomcat's `groups` attribute is
  set. The inbound proof for Stage B is the native startup log plus the wire
  tests, including the TLS 1.2 refusal, as the specification says.
* No Stage B inbound rejection is expected, so no causal rejection evidence
  is collected from OpenSSL inside Tomcat.
* The runtime is the standard (not hardened) Liberica stream-musl image, as
  specified. It contains a package manager and a shell.
* Only linux/amd64 was tested.
