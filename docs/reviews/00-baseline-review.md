# Experiment 00 baseline review

**Verdict: FAIL.** The observed Java 21 behavior supports the baseline hypothesis in both directions. The reusable verification suite can accept an unrelated TLS rejection and can return success when a required phase aborts. Fix both before using the baseline as the comparison for JDK 27.

**Reviewed commit:** `41ca0158a8d8e7d28f2a096c90dc61b0c28c9b7c` (`review/baseline`). Review performed on 2026-12-10 in the dedicated worktree.

## Scope and implementation review

- Reviewed the experiment requirements supplied by the owner, the tracked README, app and test sources, Maven configuration and wrapper, Dockerfiles, Compose, PKI and verification scripts, and the original worktree's `results/run-20261210T092144Z/summary.tsv`. The latter was comparison material. No separate requirements document or referenced `../.tessl/RULES.md` was found. The requested `grill-with-docs` and `ponytail` skills were absent from the installed skill paths checked. The design is small for the experiment. Keep the two upstream peers and independent probe, and make the corrections in the existing harness.
- `HelloController.java:12–14` returns the expected JSON. `UpstreamController.java:25–43` maps success to 200, unknown targets to 400, timeouts to 504, and other call failures to 502. `UpstreamService.java:45–75,83–101` looks up fixed targets and reports upstream HTTP status and TLS session facts. Missing target handling is covered by MVC tests. `UpstreamProperties.java:18–34` validates the HTTPS scheme and `UpstreamClientConfiguration.java:20–29` disables redirects. A received non-2xx upstream response still counts as a completed exchange and carries its own status in the JSON, consistent with the controller and lab's transport-oriented use.
- Inbound Tomcat has TLS 1.3 and a PKCS12 key configured in `src/main/resources/application.properties:7–16`. Startup showed `https-jsse-nio-8443`, corroborated by the server's JSSE debug trace. The outbound JDK HttpClient uses the Spring SSL bundle's SunJSSE context and the lab-only truststore (`application.properties:18–27`, `UpstreamClientConfiguration.java:20–29`). The upstreams require TLS 1.3. Outbound defaults also enable TLS 1.2 in the context, so the baseline demonstrates TLS 1.3 against these peers and does not establish a general outbound TLS 1.3-only policy. [Tomcat TLS guide](https://tomcat.apache.org/tomcat-11.0-doc/ssl-howto.html) · [Spring Boot SSL bundles](https://docs.spring.io/spring-boot/reference/features/ssl.html)
- `CryptoDiagnostics.java:76–119` reports JCA lookup availability, context defaults, and a per-connection evidence caveat. The measured runtime resolved ML-KEM through SunJCE and ML-DSA through SUN. The README's suggestion that both are in SunJCE is inaccurate. A successful lookup establishes service availability. The final ServerHello key share establishes the key-exchange selection, corroborated by OpenSSL's summary and the completed HTTPS exchange. The P-256 ECDSA certificates authenticate the peers. TLS 1.3 cipher suite names describe symmetric encryption and hash selection. [Java SSLParameters](https://docs.oracle.com/en/java/javase/21/docs/api/java.base/javax/net/ssl/SSLParameters.html) · [JDK 27 security release notes](https://www.oracle.com/java/technologies/javase/27-relnote-issues.html) · [TLS 1.3 specification, sections 4.1 and 4.2.8](https://www.ietf.org/ietf-ftp/rfc/rfc9846.html)
- The OpenSSL client uses the lab CA, explicit hostname verification and fatal verification errors (`scripts/lib.sh:152–164`). The JVM client uses the lab trust bundle with the JDK's normal endpoint identification. The generated PKI uses explicit DNS SANs and a CA-only Java truststore (`scripts/generate-certs.sh:65–119`). The CA key is kept out of the service mounts. Mounted keys, stores and passwords are read-only and the observed private files had mode 0640 with the appropriate container group. The tests confirmed app UID 10001, and inspection confirmed the OpenSSL peer ran as UID 10002. Compose drops all capabilities, requests no new privileges and uses read-only root filesystems. It publishes only the app on loopback. Diagnostics remain available to peers on the Compose network by design and expose runtime details for the local lab (`compose.yaml:22–60,62–105`, `CryptoController.java:13–27`). [OpenSSL client verification options](https://docs.openssl.org/3.5/man1/openssl-s_client/) · [Compose service configuration](https://docs.docker.com/reference/compose-file/services/)
- All three default base references carry digests (`docker/app.Dockerfile:15–16`, `docker/openssl.Dockerfile:11–23`). The OpenSSL packages and Maven wrapper distribution are version-pinned, with a distribution checksum for Maven. The Maven parent pins Spring Boot 4.1.3 and the build targets Java 21 (`pom.xml:7–24`, `.mvn/wrapper/maven-wrapper.properties:1–4`). The app stage copies the JAR into the hardened runtime with no native provider installation. [Docker base-image pinning](https://docs.docker.com/build/building/best-practices/#pin-base-image-versions)

## Findings and correction criteria

### BLOCKER — A generic fatal alert can satisfy the group-mismatch test

**Confirmed.** `scripts/lib.sh:185–200,232–234` accepts any received fatal alert before a selected group. A synthetic trace offering exactly `X25519MLKEM768` and receiving `protocol version(70)` was classified as `HANDSHAKE_REJECTED` by the real classifier and satisfies the inbound reject predicates. The outbound checker also accepts any sent fatal alert without a selected group, plus a generic app TLS error. It records the Java offer but does not check the offer against the server policy (`scripts/verify-upstream.sh:33–60`, `UpstreamService.java:91–96`). The actual Java inbound alert was `unexpected_message(10)`, which also requires causal evidence. RFC 9846 specifies `handshake_failure` or `insufficient_security` for disjoint groups. [TLS 1.3 specification, sections 4.2.8 and 6](https://www.ietf.org/ietf-ftp/rfc/rfc9846.html)

**Correction for Claude.** Keep generic alert classification for diagnosis. Require a disjoint observed offer and effective peer group policy, a rejection before final ServerHello and server-side evidence of group rejection. For pinned Java 21, capture the correlated JSSE unsupported-group and fatal events. For OpenSSL, capture the corresponding `no suitable key share` reason. Retain the successful same-peer positive controls.

**Acceptance.** The three expected rejections pass with saved causal evidence. An unrelated TLS alert, missing server evidence, or a nonempty group intersection fails the assertion. DNS, connection refusal, hostname failure and timeout still classify separately.

### BLOCKER — The runner can report success with missing test phases

**Confirmed by inspection.** `scripts/run-all-tests.sh:101–117` ignores both phase exit codes and exits based only on whether the summary contains a FAIL row. An early child error before a FAIL is recorded, including an artifact write or parser failure, can leave missing checks and generate exit zero. The normal independent run recorded all 20 rows.

**Correction for Claude.** Preserve both phase statuses, run both phases when possible, and require exactly one result per expected check ID. Preserve phase stderr and complete build output. Make requested cleanup run on early exit as well.

**Acceptance.** A passing run records every required check once. A phase forced to exit before its first row and a phase forced to exit after partial PASS rows both produce a nonzero runner status with missing checks identified. With `--down`, either failure removes only the isolated review stack.

### MAJOR — Trace parsing can confuse a retry with a final selection

**Confirmed in parser logic.** `scripts/lib.sh:71–103` flushes on each ClientHello and treats every ServerHello-shaped key share as a selection. An HRR can therefore produce an apparent selection or an extra outbound handshake record, and `scripts/verify-upstream.sh:33–47` evaluates each record as an independent handshake. The independent baseline successes used ordinary ServerHello messages. The generic matchers also accepted standalone `MLKEM768` as hybrid and `arbitrary_group` as classical in direct shell checks (`scripts/lib.sh:129–139`). [TLS 1.3 specification, sections 4.1.3, 4.1.4 and 4.2.8](https://www.ietf.org/ietf-ftp/rfc/rfc9846.html) · [OpenSSL named groups API](https://docs.openssl.org/3.5/man3/SSL_CTX_set1_curves/)

**Correction for Claude.** Recognize HRR explicitly, associate its second ClientHello with the same connection and use the final ServerHello alone for group selection. Use exact expected group names for this lab, or match only recognized group names when a category is needed.

**Acceptance.** Fixtures cover ordinary success, HRR followed by success, HRR followed by failure, and multiple independent handshakes. An HRR alone, a truncated trace, an unknown group and standalone ML-KEM cannot satisfy a hybrid success. Retain raw traces.

### MAJOR — Outbound log attribution depends on a quiet shared service

**Potential misattribution.** `scripts/verify-upstream.sh:19–47` slices shared logs by line count, waits one second and allows any number of matching records. The before/after helpers suppress Docker log errors (`scripts/lib.sh:242–244`). Rotation, reconnects, and concurrent calls can pair a request with somebody else's handshake. The independent tests ran serially on separate Compose networks. The README acknowledges concurrency limits. A plain project name still does not isolate the hard-coded shared OpenSSL tag (`compose.yaml:12,67,81,97`), and cert generation can use that tag before Compose builds it (`scripts/generate-certs.sh:42–51`, `scripts/run-all-tests.sh:33–45`).

**Correction for Claude.** Use isolated disposable peers or another reliable request-to-connection correlation. Fail closed on missing, extra or unreadable evidence. Use the same verified OpenSSL image ID for PKI generation, peers and clients, with an explicit project/tag override or a verified dedicated run context.

**Acceptance.** A concurrent unrelated connection is excluded or causes an explicit ambiguous-evidence failure. A log-read error fails the check. Separate runs can use separate Compose names, ports, results directories and image tags. The run records the OpenSSL image ID and actual version.

### MINOR — Some convenience checks overstate their evidence

**Confirmed by inspection.** Readiness searches the body for a phrase (`scripts/lib.sh:246–257`), although the probe itself enforces certificate verification. The no-OpenSSL check suppresses traversal errors and tests only the executable and `libssl` names (`scripts/run-all-tests.sh:55–65`). The 15-second timeout covers the OpenSSL command inside the container. Docker startup and log retrieval remain outside that bound. The configured crypto check matches the Java feature version and prints ML-KEM availability without asserting it (`scripts/run-all-tests.sh:75–99`). The README's provider attribution is wrong at lines 55–57.

**Correction for Claude.** Reuse the verified HTTP 200 readiness checks under a real overall deadline. Inventory the app image with sufficient read access and include `libcrypto` and Tomcat Native. Fail the assertion if the inventory is incomplete. Record the full runtime/provider and toolkit versions, assert the stated ML-KEM lookup on this pinned baseline, and correct the README to name the observed providers.

**Acceptance.** An unreadable or failed inventory is reported as an error. Readiness requires verified TLS and the intended HTTP response. A missing ML-KEM lookup fails the diagnostic check for this image. The report distinguishes per-probe and overall time limits.

### OBSERVATION — Security review scope

The observed Tomcat 11.0.27 falls in affected version ranges in the upstream security advisory. The reviewed lab config has no clustering, OWB WebSocket setup or inbound HTTP/2 upgrade enabled. Those feature-specific advisories do not establish exposure in this lab. Keep the dependency identical across compared runtimes when measuring the JDK effect. If a security update is made, establish a new baseline with the same dependency before comparing. The review did not run a full dependency or OS package vulnerability scan. [Tomcat 11 security advisories](https://tomcat.apache.org/security-11.html)

## Independent execution

The first standard suite invocation used Git Bash, Compose project `java-pqc-baseline-review`, app tag `java21-review` and loopback port 18443. Docker Engine 29.10.1 and Compose 5.8.1 targeted linux/amd64. The scripts generated fresh PKI in the review worktree. The suite exited **0 with 20 PASS, 0 FAIL**. A second isolated suite run with JSSE handshake debugging also exited **0 with 20 PASS, 0 FAIL**. Direct container commands confirmed OpenSSL CLI and library **3.5.10** and Liberica **21.0.13.1+5-LTS**. A separate no-layer-cache Docker build of the Maven stage ran **18 tests with 0 failures, 0 errors and 0 skipped**. BuildKit's Maven dependency cache remained enabled. The original implementation run was not counted as independent evidence.

| Connection | Independent result |
| --- | --- |
| OpenSSL default → Java | Verified HTTP 200 over TLS 1.3, ServerHello selected X25519. Client offered the hybrid group as well. |
| OpenSSL X25519MLKEM768-only → Java | No final ServerHello, fatal `unexpected_message(10)`. Separate JSSE trace records group 4588 as undefined and ignored, followed by `Unexpected key_share extension in HelloRetryRequest`. Classical control succeeds against the same app. |
| OpenSSL X25519-only → Java | Verified HTTP 200 over TLS 1.3 with X25519. |
| Java → compatible upstream | HTTP 200, upstream ServerHello selected X25519. The Java ClientHello offered classical groups. |
| Java → hybrid-only upstream | App returned 502 and `TLS_HANDSHAKE_FAILED`. The upstream emitted `no suitable key share` and fatal `handshake_failure(40)`, with no selected group. |
| OpenSSL hybrid-only → hybrid-only upstream | Verified HTTP 200 and exact `X25519MLKEM768` in the ServerHello and OpenSSL summary. |
| OpenSSL X25519-only → hybrid-only upstream | Fatal `handshake_failure(40)`, no selected group. The same peer passed the hybrid positive control. |

DNS, refusal, wrong-hostname and silent-peer controls produced their expected classifications. Runtime diagnostics reported BellSoft `21.0.13.1+5-LTS`, SunJSSE for the outbound context and an empty hybrid group list. App and OpenSSL service identities and mounted file modes were checked in a separate Compose project. The nonroot image search found no OpenSSL binary, `libssl`, `libcrypto` or Tomcat Native under readable paths, and reported access denied for `/root`. Whole-image absence remains unverified.

Local evidence is under `results/run-20261210T114920Z/` (summary, decoded traces, app logs and HTTP output), `results/review-fresh-build.log`, `results/review-inbound-debug-server.log` `results/review-unrelated.parsed.txt`, and `results/run-20261210T115058Z/` for the debug suite rerun. These files are Git-ignored. No host files from the original worktree were used as inputs to the test run.

## Checks left open

- Linux host filesystem enforcement and arm64 were outside the review environment, which used Docker Desktop on Windows and linux/amd64. The mounted mode checks describe what those containers saw.
- Outbound wrong-hostname and untrusted-chain failures were not independently exercised against a live Java client. Source review confirms the trust bundle and default hostname checks. The independent hostname control exercised the OpenSSL client. The Java test for the certificate category uses a constructed exception.
- No clean Maven repository rebuild, complete installed dependency inventory or image CVE scan was performed. The live runtime and build results document the lab's measured configuration, with the Tomcat advisory review limited to the enabled features.

## Handoff

Resolve the blocking verification defects and address the major trace and attribution findings before requesting a fresh independent review. The Hardened Liberica JDK 27 experiment specification is deferred until the corrected baseline passes.
