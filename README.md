# java-pqc-lab — baseline: Java 21 without hybrid post-quantum TLS

A minimal, reproducible lab for an article about adopting **hybrid post-quantum
key establishment** (`X25519MLKEM768`) in Java applications.

This is the **baseline**. A Spring Boot application runs on a Hardened Liberica
JRE 21 whose built-in TLS implementation (SunJSSE) has **no hybrid TLS group**.
An independent OpenSSL 3.5 toolkit measures what actually happens on the wire,
in both directions:

* inbound: TLS clients → embedded Tomcat
* outbound: `java.net.http.HttpClient` → upstream servers

Later experiments (newer Liberica releases, OpenSSL integration, an NGINX
sidecar, Bouncy Castle, Tomcat with native OpenSSL) reuse the same checks with
different expectations. None of them is implemented here.

> **Local testing only.** All certificates, keys and passwords are generated
> on your machine for this lab. The lab uses classical ECDSA certificates on
> purpose. It does not demonstrate a complete post-quantum migration
> (no post-quantum signatures) and says nothing about FIPS compliance.

---

## Architecture

```
            host :8443 (127.0.0.1 only)
                   │
 ┌─────────────────▼──────────────────┐         ┌───────────────────────────────┐
 │ app  (Hardened Liberica JRE 21)    │  HTTPS  │ upstream-compatible           │
 │ Spring Boot 4.1 / Tomcat 11 / JSSE ├────────►│ openssl s_server -tls1_3      │
 │  GET /api/hello                    │         │ -groups X25519MLKEM768:X25519 │
 │  GET /api/upstream?target=…        │  HTTPS  ├───────────────────────────────┤
 │  GET /api/crypto   (lab-only)      ├────────►│ upstream-hybrid-only          │
 └─────────────────▲──────────────────┘         │ -groups X25519MLKEM768        │
                   │ HTTPS                      └───────────────▲───────────────┘
 ┌─────────────────┴──────────────────┐   HTTPS (controls)      │
 │ openssl-client (on demand)         ├─────────────────────────┘
 │ openssl s_client -trace            │
 └────────────────────────────────────┘
```

All three OpenSSL services use **one** image (`docker/openssl.Dockerfile`),
separate from the Java image. The upstream ports are not published on the host.

| Path | TLS client | TLS server | What it shows |
|---|---|---|---|
| inbound | OpenSSL 3.5 | Tomcat + SunJSSE (Java 21) | groups the Java **server** accepts |
| outbound | `HttpClient` + SunJSSE (Java 21) | OpenSSL 3.5 | groups the Java **client** offers |
| control | OpenSSL 3.5 | OpenSSL 3.5 (hybrid-only) | that the hybrid-only server works |

## Algorithm availability is not hybrid TLS support

This baseline was chosen to show the difference clearly. The selected JRE
(`21.0.13.1+5`) **does** provide ML-KEM and ML-DSA through JCA (SunJCE), but
its TLS stack has **no** `X25519MLKEM768` named group:

| Layer | Question | Baseline answer | Where to look |
|---|---|---|---|
| available | Can JCA create an ML-KEM key pair? | **yes** (SunJCE) | `/api/crypto` → `algorithmAvailability` |
| configured | Which groups does JSSE enable for TLS? | x25519, secp256r1/384r1/521r1, x448, ffdhe2048–8192 — **no hybrid** | `/api/crypto` → `tlsConfiguration.*NamedGroups` |
| negotiated | Which group did a connection use? | x25519 | handshake trace only (see below) |

* Having `KeyPairGenerator.getInstance("ML-KEM")` succeed does not mean the TLS
  stack can use ML-KEM. JEP 496 (ML-KEM) and JEP 497 (ML-DSA) are JCA features.
  Hybrid key exchange in TLS 1.3 is a separate JSSE feature (JEP 527).
* `SSLSession.getProtocol()` / `getCipherSuite()` (`TLSv1.3`,
  `TLS_AES_256_GCM_SHA384`) do not identify the key exchange group. A TLS 1.3
  cipher suite looks the same whether the key exchange was X25519 or
  X25519MLKEM768.
* Setting `-Djdk.tls.namedGroups=X25519MLKEM768,x25519` on this runtime makes
  JSSE drop the unknown name silently: the enabled groups become `[x25519]`.

Before choosing this runtime, every published Java 21 `nonroot-musl` build
(21.0.10 → 21.0.13.1) was probed with `SSLParameters.getNamedGroups()`. None
of them offers a hybrid group. 21.0.13.x is the first one that ships ML-KEM.
As a positive control for the probe, `jre-25-nonroot-musl` (25.0.5.1) reports
`X25519MLKEM768` as its first default group.

## Why an independent OpenSSL container

* It is a **second, independent TLS implementation**, so the Java side is not
  judging itself.
* `openssl s_client`/`s_server -trace` decode the handshake, including
  `supported_groups`, the key shares and the **ServerHello `key_share`**. That
  last field is the group that was actually negotiated.
* OpenSSL 3.5 supports `X25519MLKEM768` natively. It can play a hybrid-capable
  client, a server that accepts both kinds of groups, and a server that only
  accepts the hybrid group.

**Why OpenSSL is not installed in the Java image:** the experiment is about
what the JVM's own TLS stack can do. Adding OpenSSL (or curl) would grow the
attack surface of the hardened image. It would also blur which component
handled TLS. The app image contains only the JRE and the JAR, and
`run-all-tests.sh` checks that no `openssl` binary or `libssl` exists in it.

## Versions (all verified to exist, pinned)

| Component | Version / pin |
|---|---|
| Java build image | `bellsoft/hardened-liberica-runtime-container:jdk-21.0.13.1_5-musl@sha256:b9864f018c540b51ba3235a153ae2b57e3bc488a093c5dc4b4934434ad45bfa9` (Liberica JDK 21.0.13.1+5) |
| Java runtime image | `bellsoft/hardened-liberica-runtime-container:jre-21.0.13.1_5-nonroot-musl@sha256:9ebed0e07c366debd3085d92e15ab45911e306857b6da815c477597a8fde8a7f` (Liberica JRE 21.0.13.1+5, uid 10001 `appuser`) |
| OpenSSL image base | `bellsoft/alpaquita-linux-base:stream-musl@sha256:40bbef4bb02519a1f8065886c2edac21d862cca45edfb9fa90fbb53944e436b0` (Alpaquita Linux, stream) |
| OpenSSL | `openssl=3.5.10-r0` (+ `libssl3`/`libcrypto3` 3.5.10-r0) — "OpenSSL 3.5.10 1 Dec 2026" |
| coreutils (GNU `timeout`, `stdbuf`) | `coreutils=9.11-r1` |
| Spring Boot | 4.1.3 (Spring Framework 7.0.11, Tomcat 11.0.27, Jackson 3.1.8) |
| Test stack | JUnit Jupiter 6.0.3, AssertJ 3.27.7, Mockito 5.23.0, Surefire 3.5.6 (managed by Boot 4.1.3) |
| Maven / Wrapper | Maven 3.9.16 (SHA-256 pinned in `.mvn/wrapper/maven-wrapper.properties`), Maven Wrapper 3.3.4 (`only-script`) |
| Bytecode level | `--release 21` (runs unchanged on Java 21, 25, 27) |
| Verified with | Docker Engine 29.10.1, Docker Compose 5.8.1 (Docker Desktop on Windows 11, Git Bash) |

Alpaquita is used because its supported core repository ships OpenSSL 3.5.x,
so no source build is needed. It keeps earlier package builds, which makes
version pinning reproducible.

## Repository layout

```
compose.yaml                 app, upstream-compatible, upstream-hybrid-only, openssl-client
docker/app.Dockerfile        JDK 21 build stage -> hardened JRE 21 runtime (APP_RUNTIME_IMAGE arg)
docker/openssl.Dockerfile    OpenSSL 3.5 test image (client and servers)
scripts/generate-certs.sh    local CA, server certs, PKCS12 keystore/truststore
scripts/verify-tls.sh        inbound tests A/B/C + classifier controls
scripts/verify-upstream.sh   outbound tests + OpenSSL controls
scripts/run-all-tests.sh     everything, with summary and exit status
scripts/lib.sh               shared helpers (trace parser, checks)
scripts/expectations/baseline.env   expected outcomes for this baseline
src/main/java/...            HelloController, upstream/*, crypto/*
certs/, results/             generated, Git-ignored
```

## Quick start

Requirements: Docker with the Compose plugin, and bash (Linux, macOS, or Git
Bash/WSL on Windows). No local Java, Maven or OpenSSL is needed.

```bash
./scripts/run-all-tests.sh          # certs + build + start + verify (lab keeps running)
./scripts/run-all-tests.sh --down   # same, then stop and remove the containers
```

Step by step:

```bash
./scripts/generate-certs.sh          # once; --force to regenerate
docker compose build                 # runs the Maven unit tests on Liberica JDK 21
docker compose up -d --wait          # app + both upstreams
./scripts/verify-tls.sh
./scripts/verify-upstream.sh
```

To rebuild or restart only the application, leaving the test infrastructure
running:

```bash
docker compose build app && docker compose up -d --no-deps --force-recreate app
```

To run the unit tests without Docker (requires JDK 21+):

```bash
./mvnw verify
```

### Stop and clean up

```bash
docker compose down                  # stop and remove containers and network
docker compose down --rmi local      # ... and remove the locally built images
rm -rf certs/* results/run-*         # remove generated PKI and raw results (keeps .gitkeep)
```

## Certificates

`scripts/generate-certs.sh` runs OpenSSL in the lab's OpenSSL image and
`keytool` in the Liberica JDK 21 image, so neither has to be installed on the
host. It creates:

| File | Purpose | Mounted into |
|---|---|---|
| `certs/ca/ca.crt` | lab CA (ECDSA P-256, 365 days) | `openssl-client` (`/certs/ca.crt`) |
| `certs/ca/ca.key` | CA private key | nothing (mode 0600) |
| `certs/app/app.p12` | Spring Boot keystore (key, leaf, CA chain), SAN `app, localhost, 127.0.0.1` | `app` (`/certs/app.p12`) |
| `certs/app/truststore.p12` | Java client truststore, lab CA only | `app` (`/certs/truststore.p12`) |
| `certs/app/{keystore,truststore}-password` | random passwords | `app` as Compose secrets (`/run/secrets/…`) |
| `certs/upstream-*/server.{crt,key}` | OpenSSL server cert/key, SAN = service name | the matching upstream only |
| `certs/app/app.{crt,key}` | PEM copies for inspection | nothing |

* Every mount is **read-only**, and each container gets only its own files.
  No key is baked into an image, and `certs/` is excluded by `.dockerignore`.
* Permissions: files belong to the invoking host user. The files a container
  reads are group-owned by that container's group (app `10001`, OpenSSL
  `10002`) with mode `0640`, so the nonroot processes can read them and
  "other" cannot. On Docker Desktop for Windows/macOS, bind-mount ownership is
  emulated and these modes are not enforced. They are enforced on Linux hosts.
* Passwords reach Spring Boot through a
  [config tree](https://docs.spring.io/spring-boot/reference/features/external-config.html#features.external-config.files.configtree)
  (`spring.config.import=optional:configtree:/run/secrets/`), not through
  environment variables. `KEYSTORE_PASSWORD`/`TRUSTSTORE_PASSWORD` still
  override them.

## Application

| Endpoint | Behaviour |
|---|---|
| `GET /api/hello` | `{"message":"Hello from Java PQC Lab"}` |
| `GET /api/upstream?target=compatible\|hybrid-only` | `HttpClient` GET to a **predefined** URL (`UPSTREAM_COMPATIBLE_URL`, `UPSTREAM_HYBRID_ONLY_URL`). Unknown targets → 400. TLS handshake/certificate/connection errors → **502**, timeouts → 504. The response has a short `detail`, never a stack trace. The cause is logged. |
| `GET /api/crypto` | **Lab-only** diagnostics (disable with `LAB_CRYPTO_DIAGNOSTICS_ENABLED=false`; never expose publicly) |

Configuration lives in `src/main/resources/application.properties`, and every
value can be overridden through environment variables. Inbound TLS is
`server.ssl.*` (PKCS12, `TLSv1.3` only, port 8443). Outbound TLS uses the
Spring SSL bundle `lab-upstream`: standard PKIX validation against the lab CA,
plus HttpClient's built-in HTTPS hostname verification. Timeouts are 3 s
connect and 5 s per request. **No key exchange groups are configured
anywhere**, so the baseline shows the runtime's defaults.

Failures are classified as `TLS_HANDSHAKE_FAILED`, `TLS_CERTIFICATE_REJECTED`,
`CONNECTION_REFUSED`, `UNKNOWN_HOST`, `TIMEOUT` or `IO_ERROR`, so a PKI mistake
is never mistaken for missing hybrid support.

### Inspecting runtime versions and security providers

```bash
# Through the lab-only endpoint (from the host; the CA is the lab CA)
curl --cacert certs/ca/ca.crt https://localhost:8443/api/crypto
# or without host tools:
docker compose run --rm -T openssl-client sh -c \
  "printf 'GET /api/crypto HTTP/1.0\r\nHost: app\r\n\r\n' | openssl s_client -quiet -connect app:8443 -CAfile /certs/ca.crt -verify_hostname app -verify_return_error 2>/dev/null"

# Directly from the JRE in the running container
docker compose exec app java -XshowSettings:properties -version 2>&1 | grep -E 'java\.(runtime\.)?version|java\.vendor'
docker compose exec app java -XshowSettings:security:providers -version
docker compose exec app java -XshowSettings:security:tls -version
```

`/api/crypto` reports the Java version and vendor, the security providers,
the default `SSLContext` provider and the one used by `HttpClient`, the
supported and enabled protocols, the enabled named groups, the
`jdk.tls.namedGroups` override (if any), and whether ML-KEM, ML-DSA and X25519
are available.

**Which TLS implementation does Tomcat use?** The default `SSLContext`
provider does not answer that. Check the startup log instead:

```bash
docker compose logs app | grep -E 'Connector \[|Tomcat started'
# Connector [https-jsse-nio-8443], TLS virtual host [_default_], ... configured from keystore ...
# Tomcat started on port 8443 (https) with context path '/'
```

`https-jsse-nio-8443` means the NIO connector with Tomcat's
`JSSEImplementation`. An OpenSSL-based connector would be named `https-openssl-…`.
The `server.ssl.*` properties in `application.properties` are the other half
of that configuration.

## Manual verification

All commands are run from the repository root. Git Bash users should first
run `export MSYS_NO_PATHCONV=1`.

Host `curl` notes: if an HTTP(S) proxy is configured, add `--noproxy localhost`.
The Windows build of curl (Schannel) also insists on a revocation check, which
the lab CA cannot answer (it has no CRL/OCSP), so add `--ssl-revoke-best-effort`
there. Chain and hostname validation stay on. The OpenSSL-container commands
below need no host tools.

### Inbound (OpenSSL → Java)

```bash
# Test A: OpenSSL default groups (offers X25519MLKEM768 and X25519 key shares)
docker compose run --rm -T openssl-client sh -c \
 "printf 'GET /api/hello HTTP/1.0\r\nHost: app\r\nConnection: close\r\n\r\n' | timeout 15 \
  openssl s_client -connect app:8443 -servername app -CAfile /certs/ca.crt \
  -verify_hostname app -verify_return_error -tls1_3 -ign_eof"
#   -> Verify return code: 0 (ok), Protocol: TLSv1.3, Peer Temp Key: X25519, HTTP/1.1 200

# Test B: require hybrid  -> add:  -groups X25519MLKEM768
#   -> "ssl/tls alert unexpected message ... SSL alert number 10", Negotiated TLS1.3 group: <NULL>

# Test C: require classical -> add: -groups X25519
#   -> Peer Temp Key: X25519, 253 bits, HTTP/1.1 200
```

### Outbound (Java → OpenSSL)

```bash
curl --cacert certs/ca/ca.crt "https://localhost:8443/api/upstream?target=compatible"
# {"target":"compatible",...,"success":true,"httpStatus":200,"tlsProtocol":"TLSv1.3","tlsCipherSuite":"TLS_AES_256_GCM_SHA384",...}
curl --cacert certs/ca/ca.crt "https://localhost:8443/api/upstream?target=hybrid-only"
# HTTP 502 {"target":"hybrid-only","success":false,"failure":"TLS_HANDSHAKE_FAILED",
#           "detail":"SSLHandshakeException: (handshake_failure) Received fatal alert: handshake_failure",...}
docker compose logs app | grep "Upstream 'hybrid-only'"

# Controls against the hybrid-only server
docker compose run --rm -T openssl-client sh -c \
 "printf 'GET / HTTP/1.0\r\n\r\n' | timeout 15 openssl s_client -connect upstream-hybrid-only:8443 \
  -servername upstream-hybrid-only -CAfile /certs/ca.crt -verify_hostname upstream-hybrid-only \
  -verify_return_error -tls1_3 -groups X25519MLKEM768 -ign_eof"
#   -> Negotiated TLS1.3 group: X25519MLKEM768, HTTP/1.0 200 ok
#   with -groups X25519 instead -> "ssl/tls alert handshake failure ... SSL alert number 40"
```

## Identifying the negotiated key exchange group

What to ignore: the client's **advertised** groups, its initial **key
shares**, the TLS version, the cipher suite, and whether the JVM has ML-KEM.
None of them is the negotiated group. The negotiated group is the one in the
**ServerHello `key_share`** (or, after a HelloRetryRequest, in the final
ServerHello).

1. **OpenSSL client summary.** OpenSSL 3.5 prints it in two different ways:
   * `Negotiated TLS1.3 group: X25519MLKEM768` for KEM-based (hybrid) groups
   * `Peer Temp Key: X25519, 253 bits` for classical (EC)DH groups
   * `Negotiated TLS1.3 group: <NULL>` when no handshake completed
2. **Decoded protocol messages** (`-trace`, client or server):
   ```
   ServerHello, Length=118
     ...
     extension_type=key_share(51), length=36
         NamedGroup: ecdh_x25519 (29)
   ```
   Both upstream servers run with `-trace` (line-buffered through `stdbuf`), so
   `docker compose logs upstream-compatible` shows each ClientHello the
   **Java client** sent and the group the server selected:
   ```
   extension_type=supported_groups(10), length=22
     ecdh_x25519 (29)  secp256r1 (P-256) (23)  ...  ffdhe8192 (260)     <- no X25519MLKEM768 (4588)
   ```
3. **Java TLS debugging** (off by default; never leave it on):
   ```bash
   APP_JAVA_TOOL_OPTIONS=-Djavax.net.debug=ssl:handshake docker compose up -d --no-deps --force-recreate app
   docker compose logs -f app | grep -E '"named groups"|"named group"|Fatal'
   docker compose up -d --no-deps --force-recreate app   # back to normal
   ```
   For Test B the Java 21 **server** prints
   `"named groups": [UNDEFINED-NAMED-GROUP(4588)]` (it does not know code
   point 0x11EC), followed by
   `Fatal (UNEXPECTED_MESSAGE): Unexpected key_share extension in HelloRetryRequest`.

The scripts automate (1) and (2). `scripts/lib.sh:parse_trace` turns every
trace into one line per handshake:
`offered=…|key_shares=…|selected=…|alert=…`. The checks require that the
ServerHello group and the summary line agree.

## Automated verification

`./scripts/run-all-tests.sh` checks prerequisites, generates the certificates
if needed (and regenerates them if they expire within 24 h), builds the images
(which runs the unit tests), starts the stack, waits for readiness, and then
runs:

* **Environment:** nonroot uid, no OpenSSL in the app image, JSSE connector in
  the Tomcat log
* **`/api/hello`, `/api/crypto`:** lab-only warning, Java feature version, no
  hybrid group enabled for HttpClient, no claim about the negotiated group
* `verify-tls.sh` and `verify-upstream.sh`

It prints a summary and exits non-zero if any check fails. Raw output for each
check is kept in `results/run-<timestamp>/`: `*.stdout.txt` (s_client summary
and HTTP), `*.trace.txt` (decoded handshake), `*.parsed.txt`,
`*.upstream-trace.txt` (server-side view of the Java client) and
`*.app-log.txt`.

Expected and verified baseline results:

| Test | Expected | Verified group / alert |
|---|---|---|
| OpenSSL default client → Java | success, classical | `x25519` (client offered X25519MLKEM768 + x25519 shares) |
| OpenSSL hybrid-only client → Java | handshake failure | Java sends fatal `unexpected_message(10)`, no ServerHello |
| OpenSSL X25519-only client → Java | success, X25519 | `x25519` |
| Java → compatible upstream | success, classical | `x25519`; Java offered only classical groups |
| Java → hybrid-only upstream | handshake failure, HTTP 502 | server sends `handshake_failure(40)`; app returns 502 `TLS_HANDSHAKE_FAILED` |
| OpenSSL hybrid client → hybrid-only upstream | success, X25519MLKEM768 | `X25519MLKEM768`, HTTP 200 |
| OpenSSL classical client → hybrid-only upstream | handshake failure | server sends `handshake_failure(40)` |

**How "expected failure" is decided.** A rejection counts as a pass only when
the server answered the ClientHello with a **fatal alert and no ServerHello**.
That outcome is kept apart from `DNS_ERROR`, `CONNECTION_REFUSED`,
`CERT_ERROR`, `TIMEOUT` (exit 124 from `timeout`) and `UNKNOWN`. The suite
proves this by provoking each of those failures in four classifier controls
(`ctl-*`). A non-zero exit code on its own is never taken as evidence.

The Java 21 server signals "no common group" with `unexpected_message`, not
`handshake_failure`, which is why the check is based on protocol state rather
than one specific alert. The alert actually received is recorded for every
test.

**Reusing the checks.** The expected outcomes are in
`scripts/expectations/baseline.env`
(`success:<classical|hybrid|any|group>` or `reject`). A later experiment adds
a sibling file and runs `EXPECTATIONS=<name> ./scripts/run-all-tests.sh`. The
runtime image is a build argument:
`APP_RUNTIME_IMAGE=<image@digest> docker compose build app` rebuilds the
runtime layer around the **same JAR** (it was checked to be byte-identical
against a Java 25 runtime). The application logic contains no Java version.

## Known limitations

* Only `X25519MLKEM768` is examined. `SecP256r1MLKEM768`,
  `SecP384r1MLKEM1024` and pure ML-KEM groups are not tested.
* Certificates are classical ECDSA P-256. There are no post-quantum
  signatures, so this is not a complete PQC migration and not FIPS-validated.
* The Java side cannot report the negotiated group through standard APIs. The
  lab relies on OpenSSL traces or `javax.net.debug`.
* Outbound attribution reads the upstream log lines produced during the call.
  That is reliable because nothing else connects to the upstreams (the
  readiness checks open no connections), but it assumes no concurrent manual
  tests.
* `s_server -www` is a single-threaded test responder, not a real HTTP server.
* `/api/crypto` is diagnostic and must not be exposed publicly.
* The empty default `JAVA_TOOL_OPTIONS` makes the JVM log
  `Picked up JAVA_TOOL_OPTIONS:` at startup. This is harmless.
* File-mode protection of the private keys is enforced only on Linux hosts.
  Docker Desktop on Windows/macOS emulates bind-mount ownership.
* The images were verified on linux/amd64. The pinned image indexes also
  contain arm64, which was not tested.

## References

* JEP 452 — Key Encapsulation Mechanism API: https://openjdk.org/jeps/452
* JEP 496 — ML-KEM: https://openjdk.org/jeps/496
* JEP 497 — ML-DSA: https://openjdk.org/jeps/497
* JEP 527 — Post-Quantum Hybrid Key Exchange for TLS 1.3: https://openjdk.org/jeps/527
* `openssl s_client`: https://docs.openssl.org/3.5/man1/openssl-s_client/
* `openssl s_server`: https://docs.openssl.org/3.5/man1/openssl-s_server/
* `SSL_CTX_set1_groups` / curves: https://docs.openssl.org/3.5/man3/SSL_CTX_set1_curves/
* Hardened Liberica Runtime Container: https://hub.docker.com/r/bellsoft/hardened-liberica-runtime-container
* Spring Boot reference: https://docs.spring.io/spring-boot/reference/
