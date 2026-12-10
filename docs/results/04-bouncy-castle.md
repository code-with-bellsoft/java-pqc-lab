# Experiment 04 results: outbound hybrid TLS with Bouncy Castle BCJSSE

**Specification:** `docs/experiments/04-bouncy-castle.md`. **Branch:**
`experiment/04-bouncy-castle`, from the approved baseline `3b2ba91`.
**Outcome:** both provider modes pass all required checks.

* **BCJSSE (Bouncy Castle 1.87, non-FIPS)**, scoped to the outgoing
  HttpClient, negotiates `X25519MLKEM768` with both upstreams, including the
  hybrid-only peer that SunJSSE cannot reach. It negotiates `x25519` with an
  X25519-restricted peer.
* **Certificate controls.** BCJSSE rejects a hostname-mismatched certificate
  and a certificate from an untrusted CA.
* **Inbound** Tomcat stays on SunJSSE and is unchanged.

This makes no FIPS compliance claim.

## Implementation changes

| File | Change |
|---|---|
| `pom.xml` | `org.bouncycastle:bctls-jdk18on:1.87` and `bcprov-jdk18on:1.87`. `dependency:tree -Dincludes=org.bouncycastle` shows `bctls 1.87 → bcutil-jdk18on 1.87` and `bcprov 1.87`: one version of all three. |
| `src/main/java/.../upstream/UpstreamClientConfiguration.java` | one opt-in setting, `lab.upstream.tls-provider`, default `sunjsse` (unchanged path). `bcjsse` builds `new BouncyCastleJsseProvider(new BouncyCastleProvider())`, PKIX trust managers from that provider over the SSL bundle's lab truststore, and `SSLContext.getInstance("TLS", provider)`. The context is passed explicitly to the unchanged builder: same timeouts, `Redirect.NEVER`, HTTP/1.1, and HttpClient's HTTPS endpoint identification. There is no JVM-wide registration, no default-context replacement and no named-group override. An unknown value or a missing truststore fails startup. |
| `src/test/java/.../upstream/UpstreamClientConfigurationTest.java` | 3 tests: SunJSSE default; BCJSSE context scoped to the client, with BC not registered in `Security` and the default context still SunJSSE; invalid settings fail |
| `src/main/resources/application.properties` | `lab.upstream.tls-provider=${LAB_UPSTREAM_TLS_PROVIDER:sunjsse}` |
| `compose.bouncy-castle.yaml` | app: provider setting, networks `default` + `egress`. Upstreams: `egress` + `controls`, and the `upstream-compatible` certificate directory is selectable for the negative controls. New `openssl-control-client` service on `controls`. `egress` and `controls` are internal. |
| `scripts/expectations/bouncy-castle.env` | `baseline.env` with only Java → compatible and Java → hybrid-only set to `success:X25519MLKEM768` |
| `scripts/lib.sh` | opt-in hooks, inert by default. `LAB_COMPOSE_OVERRIDE` (as in experiment 03). `LAB_PEER_CLIENT_SERVICE`: OpenSSL controls against the upstreams use a separate client service. `LAB_OUTBOUND_ATTRIBUTION=exclusive-peer` (below). |
| `scripts/tests/test-harness.sh` | 5 regression cases for exclusive-peer attribution |
| `scripts/experiments/04-bouncy-castle.sh` | runner, which records the exact settings and the reproduction command |

There are no Dockerfile or `compose.yaml` changes and no native libraries. The image is the baseline hardened JRE 21 build. No `requiresUnpack` was needed: the provider loaded from the nested JARs without authentication errors.

**Attribution of the measured BCJSSE connection.** BCJSSE produces no SunJSSE
debug trace, so the ClientHello-random correlation is not available. The
SunJSSE control mode keeps it. In BCJSSE mode the measured peer is first
recreated. Immediately before and after the call, the app must be the only
non-peer container on all of the peer's networks; the trigger client is on
`default` only, and the control client is not running. The peer's log must
show exactly one connection, which is not the trigger client's own. A
missing or non-exclusive snapshot, or any extra connection, fails the check.
Independent OpenSSL controls run from `openssl-control-client` on
`controls`, separate from measured calls.

## Test results

| Suite | Result |
|---|---|
| Experiment runner, `results/bouncy-castle/20261210t171224z-12088` | **exit 0**. Image checks 2/2. SunJSSE control **15/15**. BCJSSE **19/19**: 4 mode checks, 7 inbound, 4 outbound, X25519-restricted peer, 2 certificate controls and a restore. |
| Baseline regression, `run-all-tests.sh` on this branch (hooks unset, `pqc-exp04-baseline`) | **23/23**, exit 0 |
| `scripts/tests/test-harness.sh` | 80/80 |
| Maven, image build stage (Liberica JDK 21), run `20261210t170617z` with the same sources | 24 tests (21 + 3 new), 0 failures, 0 errors. The final run reused that layer (`CACHED`). |

Both modes ran the same image (`sha256:3c99e701…b210`, user `appuser`), the
same JAR (`sha256:70b3cdbf…e809`), PKI and OpenSSL image.

## Negotiated groups and handshake evidence

Groups come from the upstream's own trace, in the final ServerHello. Every
success has both Finished messages, verified TLS 1.3 and HTTP 200.

| Path | SunJSSE control | BCJSSE |
|---|---|---|
| Java → hybrid-only peer | rejected, HTTP 502: `no suitable key share`, `handshake_failure(40)`, no ServerHello | **`X25519MLKEM768`**, HTTP 200, `TLSv1.3` / `TLS_CHACHA20_POLY1305_SHA256` |
| Java → compatible peer (`X25519MLKEM768:X25519`) | `x25519`, HTTP 200 | **`X25519MLKEM768`**, HTTP 200 |
| Java → compatible peer restricted to `X25519` (separate run) | – | **`x25519`**, HTTP 200, same CA and hostname |
| Certificate: lab-CA peer with SAN `upstream-hybrid-only` | – | refused, HTTP 502 `TLS_CERTIFICATE_REJECTED`. Root cause: `java.security.cert.CertificateException: No subject alternative name found matching domain name upstream-compatible`. |
| Certificate: correctly named peer, untrusted CA | – | refused, HTTP 502 `TLS_CERTIFICATE_REJECTED`. Root cause: `java.security.cert.CertPathBuilderException: No issuer certificate for certificate in certification path found.` |
| Valid credentials restored | – | `X25519MLKEM768`, HTTP 200 |
| OpenSSL → Tomcat: default / X25519-only | `x25519`, HTTP 200 | `x25519`, HTTP 200 |
| OpenSSL → Tomcat: hybrid-only | rejected with the baseline causal JSSE evidence | the same |
| OpenSSL peer controls | hybrid `X25519MLKEM768`; X25519 rejected (causal) | the same |
| `/api/crypto` HttpClient context | `SunJSSE` | `BCJSSE` |
| Tomcat connector | `https-jsse-nio-8443` | `https-jsse-nio-8443` |
| Java process (PID 1) | `Uid: 10001` | `Uid: 10001` |

**Certificate controls.** In both, the peer's trace shows a ServerHello with
`X25519MLKEM768`, i.e. an agreed group, so this is not a group mismatch. It
also shows the server's Certificate and Finished. The client never finished
(`finished=1`). This rules out DNS, timeout and group mismatch. BCJSSE reported
`TlsFatalAlert: certificate_unknown(46)`.

**BCJSSE ClientHello**, as seen by the peer:
* supported groups: `X25519MLKEM768, x25519, x448, secp256r1, secp384r1,
  secp521r1, brainpoolP256r1tls13, brainpoolP384r1tls13, brainpoolP512r1tls13,
  ffdhe2048, ffdhe3072, ffdhe4096, SecP256r1MLKEM768, SecP384r1MLKEM1024`;
* key shares: `X25519MLKEM768, x25519`.

**Image.** The app image's whole filesystem contains 40 shared objects,
identical to the pinned base runtime. There is no libssl, libcrypto or Tomcat
Native. The JAR packs exactly `bcprov`, `bctls` and `bcutil` 1.87.

## Deviations

* **Attribution by exclusive peer instead of ClientHello random** for
  BCJSSE, as the specification allows when no client trace exists. It needs
  the extra internal networks and a separate control client.
* **Certificate-control assertion.** BCJSSE under HttpClient closes the
  connection without an alert the OpenSSL peer can read. The peer logs
  `unexpected eof while reading` and answers `decode_error(50)`. The check
  therefore requires the agreed group, the server-only Finished, the app
  category and the specific root cause, not a received client alert. An
  earlier run with the stricter alert requirement failed only on that
  assertion.
* **Runner detail.** `./mvnw` runs with Git Bash path conversion restored,
  because `lib.sh` disables it for Docker and that breaks the Maven Wrapper.

## Limitations

* `/api/crypto` reports `httpClientEnabledNamedGroups=[]` under BCJSSE. Its
  `SSLParameters` do not expose the groups this way. The wire trace is the
  group evidence.
* The exclusive-peer argument rests on Docker network membership at two
  points in time plus the single logged connection. It is not a
  cryptographic binding to the app's connection.
* The hostname control uses the existing `upstream-hybrid-only` certificate
  in place of `upstream-compatible`. The untrusted CA is generated by the
  runner under `certs/untrusted-*`, separate from the lab CA.
* Only linux/amd64 was tested.
