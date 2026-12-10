# Experiment 01 results: built-in hybrid TLS on Hardened Liberica 27

**Specification:** `docs/experiments/01-modern-java.md`. **Branch:**
`experiment/01-modern-java`, from the approved baseline `3b2ba91`.
**Outcome:** both conditions pass all 23 required checks. Java 27
negotiates `X25519MLKEM768` inbound and outbound, including against the
hybrid-only peer, and still accepts an X25519-only client. Both runtime
images now contain the byte-identical app JAR. The review findings of
`docs/reviews/01-modern-java-review.md` (FAIL on `2249230`) are corrected
below.

## Implementation changes

| File | Change |
|---|---|
| `scripts/expectations/modern-java.env` | new; a copy of `baseline.env` with the specified changes: Java `27` / `27.0.1.1+5`, HttpClient and inbound hybrid groups `present`, and `success:X25519MLKEM768` for the four Java-facing hybrid rows |
| `scripts/experiments/01-modern-java.sh` | experiment wrapper (corrected, see below) |
| `docker/app.Dockerfile` | new optional build arg `APP_JAR_SOURCE` (default `build`). The final stage copies `/build/out/app.jar` from `FROM ${APP_JAR_SOURCE} AS jar`. With the default, the build stage and the image are as before. |
| `compose.yaml` | passes `APP_JAR_SOURCE`, plus `no_cache: ${APP_NO_CACHE:-false}` for the app service (default unchanged) |
| `scripts/tests/test-experiment-01.sh` | new; offline regression test for the wrapper |
| `docs/experiments/01-modern-java.md`, `docs/reviews/01-modern-java-review.md` | the specification and the review, committed as provided |

The runtime is selected only via `APP_RUNTIME_IMAGE`:
`bellsoft/hardened-liberica-runtime-container:jre-27.0.1.1_5-nonroot-musl@sha256:a5120478fbcc637ca66e7a326810889db34c887bcb133ea88ea2678b7e7cbc08`.
There are no Java source, Maven, certificate, OpenSSL, expectation-baseline
or shared verification-script changes.

## Corrections after review

1. **A failed control could be masked by stale results.** Each condition's
   exit status is now checked explicitly. Each invocation writes to a new,
   unique `results/modern-compare/<compare id>/` (it refuses an existing one),
   and accepts only the single `run-*` directory it created there, with
   `verdict=PASS`. Java 27 does not run after a failed control, and nothing
   older is ever read.
2. **Failed extractions could certify identity.** `jar_sha` checks each step:
   container creation, `docker cp`, tar extraction, a non-empty JAR, and
   `unzip -tqq` integrity. Only then does it hash. It always removes the
   temporary container. Any failure aborts the comparison before anything is
   written.
3. **JAR identity.** The app artifact is built **once** with the existing
   Java 21 build stage (`docker build --target build`, tagged
   `java-pqc-lab/app-artifact:<compare id>`). Both runtime images copy its JAR
   via `APP_JAR_SOURCE`. The comparison requires the artifact, Java 21 and
   Java 27 JAR SHA-256 to be equal.
   * **Found during verification.** The first live run with an artifact
     failed the new comparison, which is correct behavior. Both builds took
     their `FROM` from the artifact (`…@sha256:1f77a38f…`), but BuildKit
     reported `COPY --from=jar` as `CACHED` and gave the Java 21 image a
     previous build's layer holding a different, same-size JAR (`8266f73d…`
     vs the artifact's `48e947fd…`).
   * **Fix.** The wrapper therefore sets `APP_NO_CACHE=true`, so the app
     image is assembled without cache. The build stage is unused in that
     mode, so no Maven step runs. Only the runtime `FROM` and `COPY` are
     redone.

## Test results

| Test | Result |
|---|---|
| `scripts/tests/test-experiment-01.sh` (stub runner and `docker`) | **23 passed, 0 failed**. This includes a failed control with older passing results present (nonzero, Java 27 not run), Java 27 failing, exit 0 without a run directory or with `verdict=FAIL`, a reused comparison id, both copies failing (the reviewer's case), one copy failing, the artifact copy failing, an invalid archive, a corrupt or empty JAR, differing JARs, an artifact different from the images, and a failed artifact build. Every created container was removed. |
| `scripts/tests/test-harness.sh` (baseline regression) | 75 passed, 0 failed |
| Default build path (`APP_JAR_SOURCE` unset) | builds from the Dockerfile's own build stage, as before |
| Live acceptance: `scripts/experiments/01-modern-java.sh`, comparison `20261210t135711z-2701` | **exit 0**. Java 21 control 23/23 and Java 27 23/23, runner, inbound and outbound `completed` |

`results/modern-compare/20261210t135711z-2701/comparison.txt` (Git-ignored):

* OpenSSL image `sha256:49cecb31…a5a8` and 3.5.10 in both runs (`same_openssl_image=yes`), and the same PKI marker (`same_pki_marker=yes`).
* Artifact image `sha256:1f77a38f…`.
* `/app/app.jar` SHA-256 is `48e947fd620d63bd82d0bd7df142fd4e328d6e496fd2b75e24a0f36498f94144` for the artifact, Java 21 and Java 27 (`same_app_jar=yes`, `app_jar_is_artifact=yes`).
* App images: Java 21 `sha256:26f90ef6…`, Java 27 `sha256:41d73092…`.

The artifact's Maven step was a BuildKit cache hit of the same sources
(`#12 CACHED`). Its 21 tests ran when that layer was built. The reviewer's
independent build also ran 21 tests with no failures.

## Negotiated groups and handshake evidence

Groups come from the final ServerHello in the decoded trace, with no
HelloRetryRequest in any row. Every success has both Finished messages and
HTTP 200.

| Check | Java 21 control | Java 27 | Evidence (Java 27) |
|---|---|---|---|
| OpenSSL default → Java | `x25519` | **`X25519MLKEM768`** | client offered X25519MLKEM768 + x25519 key shares; s_client `Negotiated TLS1.3 group: X25519MLKEM768` |
| OpenSSL hybrid-only → Java | rejected (group mismatch) | **`X25519MLKEM768`**, HTTP 200 | offer `X25519MLKEM768` only; ServerHello `X25519MLKEM768` |
| OpenSSL X25519-only → Java | `x25519` | `x25519`, HTTP 200 | `Peer Temp Key: X25519, 253 bits` |
| Java → compatible upstream | `x25519` | **`X25519MLKEM768`**, HTTP 200 | upstream trace: Java offered `X25519MLKEM768,x25519,…` with key shares `X25519MLKEM768,x25519`; exactly 1 connection, attributed to the app by ClientHello random |
| Java → hybrid-only upstream | rejected, HTTP 502 | **`X25519MLKEM768`**, HTTP 200 | upstream ServerHello `NamedGroup: X25519MLKEM768 (4588)`; 1 connection, attributed by random; app JSON `TLSv1.3` / `TLS_AES_256_GCM_SHA384` |
| OpenSSL hybrid-only → hybrid-only | `X25519MLKEM768` | `X25519MLKEM768` | server and client agree |
| OpenSSL X25519-only → hybrid-only | rejected | rejected | upstream `no suitable key share`, `handshake_failure(40)` sent and received; offer `x25519` ∩ policy `x25519mlkem768` = ∅ |

Groups observed in the corrected acceptance run are identical to the earlier
runs and to the review. Diagnostics and environment for Java 27, from the
run's checks and `versions.txt`:

* Runtime `27.0.1.1+5`.
* ML-KEM `KeyPairGenerator` from `SunJCE`.
* HttpClient groups `X25519MLKEM768, x25519, secp256r1, secp384r1, secp521r1, x448, ffdhe2048, ffdhe3072, ffdhe4096`.
* Inbound Tomcat listener `https-jsse-nio-8443`, TLSv1.3, the same groups. These are authoritative because Tomcat's `groups` attribute is unset.
* Tomcat connector log `https-jsse-nio-8443`.
* UID 10001.
* Whole-image inventory: 745 entries, with no OpenSSL binary, libssl, libcrypto or Tomcat Native.

## Deviations and unresolved issues

* The JAR is identical because it is built once and copied. The Maven build
  itself is still not byte-reproducible (timestamps), so builds of the same
  sources at different times yield different JARs. This is outside this
  experiment's scope.
* BuildKit's COPY cache could serve a stale layer for a different same-size
  JAR. This is avoided here by `APP_NO_CACHE=true`, and the root cause was not
  investigated further. The fail-closed hash comparison detects any
  recurrence.
* Java 27's default group list ends at `ffdhe4096`, whereas Java 21 also
  enabled `ffdhe6144`/`ffdhe8192`. This is a runtime default, and no check
  depends on it.
* Only linux/amd64 was tested.
