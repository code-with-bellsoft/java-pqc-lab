# Experiment 01 — Built-in hybrid TLS on Hardened Liberica 27

## Objective

Use the approved Java 21 baseline as the control. Test whether replacing only the app runtime with Hardened Liberica 27 lets SunJSSE negotiate `X25519MLKEM768` in both directions while continuing to accept a classical-only TLS client. Keep the existing ECDSA certificates and TLS 1.3 settings. [BellSoft Liberica 27 release notes](https://docs.bell-sw.com/liberica-jdk/27b36/general/release-notes/) · [OpenJDK JDK 27 security notes](https://inside.java/2026/09/16/jdk27-security-enhancements/)

## Implementation

- Set `APP_RUNTIME_IMAGE` for this experiment to the immutable BellSoft image in the command below. The registry index contains linux/amd64 and linux/arm64. The linux/amd64 image was pulled and inspected independently. It reports Liberica `27.0.1.1+5`, UID/GID 10001, SunJSSE with `X25519MLKEM768` first and `x25519` second among enabled groups, and the SunJCE ML-KEM key-pair generator. Use the nonroot musl JRE variant to match the Java 21 final-stage image shape. [BellSoft hardened image tags](https://hub.docker.com/r/bellsoft/hardened-liberica-runtime-container/tags?name=jre-27.0.1.1_5-nonroot-musl) · [JDK 27 provider documentation](https://docs.oracle.com/en/java/javase/27/security/oracle-providers.html)
- Add `scripts/expectations/modern-java.env` using [baseline.env](../../scripts/expectations/baseline.env) as the template. Set the Java feature and exact runtime versions to `27` and `27.0.1.1+5`. Set both inbound and HttpClient hybrid-group expectations to `present`. Set the four Java-facing hybrid rows below to `success:X25519MLKEM768` and keep the remaining group outcomes and toolkit/provider expectations as shown in the baseline. Leave the baseline expectations file intact.
- Use the existing Java 21 build stage and identical app JAR. Reuse the generated certificates and pinned OpenSSL inputs from the comparison run. Keep both OpenSSL server policies, the Tomcat connector, and the HttpClient configuration. Leave JSSE named-group overrides unset. The existing runner supplies the handshake debug flag for outbound trace correlation. Limit implementation changes to the experiment-specific runtime selection and its expectations. No Java source changes, Maven dependency changes, native TLS libraries, or additional providers are needed.

## Expected results

The existing runner supplies the HTTP and certificate checks. Success requires TLS 1.3, the exact group in the final ServerHello, a completed handshake and the expected HTTP response. For outbound rows, use the OpenSSL server trace correlated to the Java ClientHello. [OpenSSL group selection](https://docs.openssl.org/3.5/man3/SSL_CTX_set1_curves/) · [TLS 1.3 ServerHello and key share](https://www.ietf.org/ietf-ftp/rfc/rfc9846.html)

| Existing check | Java 27 expectation |
| --- | --- |
| OpenSSL default → Java | HTTP 200, `X25519MLKEM768` |
| OpenSSL hybrid-only → Java | HTTP 200, `X25519MLKEM768` |
| OpenSSL X25519-only → Java | HTTP 200, `x25519` |
| Java → compatible upstream | HTTP 200, `X25519MLKEM768` |
| Java → hybrid-only upstream | HTTP 200, `X25519MLKEM768` |
| OpenSSL hybrid-only → hybrid-only upstream | HTTP 200, `X25519MLKEM768` |
| OpenSSL X25519-only → hybrid-only upstream | Group-mismatch rejection with existing causal evidence |

The accepted Java 21 baseline supplies the control for the runtime change. In particular, both Java-facing hybrid-only paths reject on 21 and are expected to succeed on 27. The OpenSSL-to-OpenSSL controls establish that the hybrid-only peer accepts the hybrid group and rejects X25519.

## Reproduction and acceptance

From the repository root in Bash, run the two conditions serially under one isolated Compose project. Keep the same OpenSSL image tag and PKI directory across conditions. Compose 5.8.1 puts the project name in image labels, and Buildx can attach new provenance on each build. Two OpenSSL-only builds produced the same ID with the settings below.

```bash
export COMPOSE_PROJECT_NAME=java-pqc-modern-compare APP_HOST_PORT=18443
export OPENSSL_IMAGE=java-pqc-lab/openssl:modern-compare
export CERTS_DIR=results/modern-compare/certs BUILDX_NO_DEFAULT_ATTESTATIONS=1

(
  unset APP_RUNTIME_IMAGE
  EXPECTATIONS=baseline APP_IMAGE_TAG=java21-modern-control \
    RESULTS_ROOT=results/modern-compare/java21 ./scripts/run-all-tests.sh --down
) && (
  export APP_RUNTIME_IMAGE='bellsoft/hardened-liberica-runtime-container:jre-27.0.1.1_5-nonroot-musl@sha256:a5120478fbcc637ca66e7a326810889db34c887bcb133ea88ea2678b7e7cbc08'
  EXPECTATIONS=modern-java APP_IMAGE_TAG=java27-modern \
    RESULTS_ROOT=results/modern-compare/java27 ./scripts/run-all-tests.sh --down
)
```

Continue to Java 27 only after the control passes. Verify that both runs record the same OpenSSL image ID and PKI marker. Re-establish the comparison if either input changes.

- The runner exits zero with all 23 required checks recorded once. Retain its summary, versions and image IDs, raw and parsed traces, server evidence, and PKI marker. The successful traces show the exact groups in the table.
- `/api/crypto` and the connector log confirm SunJSSE for HttpClient and embedded Tomcat, with `X25519MLKEM768` enabled in both listener and client diagnostics. Runtime inventory reports nonroot and no OpenSSL binary, libssl, libcrypto, or Tomcat Native in the app image.
- Compare SHA-256 for `/app/app.jar` extracted from the Java 21 and Java 27 app images. Record matching hashes and the runtime digest. The experiment diff contains only the experiment configuration, expectations and documentation.
