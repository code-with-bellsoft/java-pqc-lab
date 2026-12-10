# Experiment 02 — OpenSSL and embedded Tomcat on Java 21

Branch `experiment/02-openssl-tomcat` directly from approved Java 21 baseline `3b2ba9123dd5c69c7f01b5d3875a65a776b60652`. Compare two stages on the same standard Liberica Java 21 runtime and app JAR. Stage A installs the OpenSSL toolkit and keeps Tomcat on SunJSSE. Stage B adds Tomcat Native and selects OpenSSL for Tomcat's inbound connector. Outgoing `java.net.http.HttpClient` uses its original SunJSSE context and lab truststore in both stages.

## Verified inputs

- Runtime image `bellsoft/liberica-runtime-container:jre-21.0.13.1_5-stream-musl@sha256:63024f56344807250d619f4ef1b27889e4c05d6ce968b7d34e2b7507234c55ce`. The pulled linux/amd64 image reports `21.0.13.1+5-LTS` and defaults to root. Install packages at build time, then run as UID/GID 10001, with the baseline read-only mounts, local bind and container hardening. The image already has `libssl3` and `libcrypto3` `3.5.10-r0`. Pin those packages and install `openssl=3.5.10-r0` from its Alpaquita Stream core repository. [BellSoft image guide](https://docs.bell-sw.com/alpaquita-linux/stream/how-to/images-getting-started-guide/) · [Alpaquita APK guide](https://docs.bell-sw.com/alpaquita-linux/25-lts/how-to/apk-guide/)
- The configured amd64 core and universe indexes resolved `apr=1.7.6-r1`, `apr-dev=1.7.6-r1`, `openssl-dev=3.5.10-r0` and `build-base=0.5-r5`, with no Tomcat Native package returned. Build the Apache **Tomcat Native 2.0.17** source release in the matching `bellsoft/liberica-runtime-container:jdk-21.0.13.1_5-stream-musl@sha256:52602a89d7e0270cc8407c47a142c123d7b86667cf94a489f11895213c98abb0` image. Verify the pinned archive checksum from Apache. Use its standard build from the `native` directory with `--with-apr=/usr/bin/apr-1-config --with-java-home="$JAVA_HOME" --with-ssl=/usr --prefix=/opt/tomcat-native` and `make && make install`. Only the versioned shared library and required symlinks, with runtime APR and OpenSSL packages, go into Stage B. Check its resolved dependencies inside the final image. The review verified the builder and dependency resolution. Building and loading the native library are experiment acceptance work. [Tomcat Native build instructions](https://tomcat.apache.org/native-doc/) · [Apache release](https://tomcat.apache.org/download-native.cgi) · [SHA-512](https://downloads.apache.org/tomcat/tomcat-connectors/native/2.0.17/source/tomcat-native-2.0.17-src.tar.gz.sha512)

## Implementation

- Add experiment-scoped image targets and configuration. Use the existing Java 21 Maven build, with one artifact for both stages. Keep the existing app endpoints, PKCS12 server keystore, generated CA and certificates, outgoing SSL bundle, and independent OpenSSL services. The same application configuration must default to the baseline when the experiment switch is absent.
- Add a Stage B-only Spring Boot factory customizer for the existing NIO HTTPS connector. Enable APR initialization with `setUseApr(true)`, which installs the server-level `AprLifecycleListener` in Boot 4.1.3. Explicitly set the protocol handler's SSL implementation to `org.apache.tomcat.util.net.openssl.OpenSSLImplementation`. Make the native library visible to the JVM, for example through `LD_LIBRARY_PATH=/opt/tomcat-native/lib`. Set the connector's TLS host groups to `X25519MLKEM768,x25519` with `SSLHostConfig.setGroups` after Boot has configured the TLS host and before connector initialization. Tomcat 11.0.27 translates this list to the OpenSSL groups command. Its native context also supports loading the key and chain from the existing key manager. Preserve TLS 1.3 and certificate verification. [Spring Boot factory API](https://docs.spring.io/spring-boot/4.1/api/java/org/springframework/boot/tomcat/TomcatWebServerFactory.html) · [Tomcat TLS guide](https://tomcat.apache.org/tomcat-11.0-doc/ssl-howto.html) · [Tomcat 11.0.27 native context source](https://github.com/apache/tomcat/blob/11.0.27/java/org/apache/tomcat/util/net/openssl/OpenSSLContext.java)
- Provide a short experiment runner that selects the image target and connector mode, starts the existing Compose services, and calls the existing [inbound](../../scripts/verify-tls.sh) and [outbound](../../scripts/verify-upstream.sh) verification scripts with stage-specific expectations and a fresh summary per stage. Keep the baseline runner unchanged, since it asserts OpenSSL is absent and the connector is JSSE. Stage A uses the baseline TLS expectations. Stage B changes only the two hybrid-capable inbound expectations to `success:X25519MLKEM768`. The native connector proof comes from its startup log and successful wire tests. Keep the outbound JSSE handshake debug flag for log correlation.

## Verification and acceptance

Run the stages serially with one isolated Compose project and the same OpenSSL test image, PKI and upstream group policies. Use the experiment runner for reproducible startup and cleanup. After starting each stage, the existing service names allow these manual checks from Bash:

```bash
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
docker compose exec -T app id
docker compose exec -T app openssl version -a
docker compose exec -T app openssl list -tls-groups -tls1_3
docker compose logs --no-color app
```

For Stage A, mount only the lab CA certificate into the app container for this extra probe. Run the CLI from inside that container against the existing hybrid-only upstream:

```bash
docker compose exec -T app sh -c '
  printf "GET / HTTP/1.0\r\nHost: upstream-hybrid-only\r\nConnection: close\r\n\r\n" |
    timeout 15 openssl s_client -connect upstream-hybrid-only:8443 \
    -servername upstream-hybrid-only -CAfile /certs/ca.crt \
    -verify_hostname upstream-hybrid-only -verify_return_error \
    -tls1_3 -groups X25519MLKEM768 -trace -ign_eof'
```

| Evidence | Stage A | Stage B |
| --- | --- | --- |
| Inbound TLS implementation | JSSE connector and original inbound policy | OpenSSL connector and Tomcat Native initialization log reporting the loaded OpenSSL **3.5.10** |
| Independent OpenSSL default → app | X25519, HTTP 200 | X25519MLKEM768, HTTP 200 |
| Independent OpenSSL hybrid-only → app | Causal group-mismatch rejection | X25519MLKEM768, HTTP 200 |
| Independent OpenSSL X25519-only → app | X25519, HTTP 200 | X25519, HTTP 200 |
| App-container OpenSSL CLI → hybrid-only peer | X25519MLKEM768, verified TLS 1.3 and HTTP 200 | Covered by the Stage A control |
| Java HttpClient → compatible peer | X25519, HTTP 200 | X25519, HTTP 200 |
| Java HttpClient → hybrid-only peer | Causal group-mismatch rejection, HTTP 502 | Causal group-mismatch rejection, HTTP 502 |

Record the CLI version separately from Tomcat's loaded-library version. For successful rows save the final ServerHello key share, completed handshake and expected HTTP response. Preserve hostname and CA verification and the existing OpenSSL positive and negative controls. Confirm the app JAR, Java runtime, CLI package and certificates match across stages, both Java processes run nonroot, and the outgoing context remains SunJSSE. [OpenSSL client options](https://docs.openssl.org/3.5/man1/openssl-s_client/) · [TLS 1.3 key share](https://www.ietf.org/ietf-ftp/rfc/rfc9846.html)

The remaining experiments are 03, Hardened NGINX sidecar, and 04, Bouncy Castle BCJSSE.
