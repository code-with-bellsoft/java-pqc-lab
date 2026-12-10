# Experiment 03 — Hybrid TLS at the Hardened NGINX sidecar

Branch `experiment/03-nginx-sidecar` directly from approved Java 21 baseline `3b2ba9123dd5c69c7f01b5d3875a65a776b60652`. Terminate inbound TLS at NGINX and forward HTTP to the existing Java app. The Java image, JAR, business endpoints, HttpClient and outgoing truststore stay on the baseline. Change the app's inbound listener to HTTP with the existing `SERVER_SSL_ENABLED=false` setting.

## Runtime and configuration

- Pin `bellsoft/hardened-nginx:1.30-nonroot-musl@sha256:e4f0748b209b462183b56e78bb161c036ac55dd2b0599d63f114cb07cb38a5b5`. The registry index contains linux/amd64 and linux/arm64. The pulled amd64 image runs as UID/GID 10001, reports NGINX 1.30.8 built with OpenSSL 3.5.10, and resolves `libssl.so.3` and `libcrypto.so.3` from `/lib`. An independent disposable listener using this image accepted `ssl_ecdh_curve X25519MLKEM768:X25519`. A separate OpenSSL client verified its certificate and obtained HTTP 200 with each of the hybrid-only and X25519-only offers. This probe established image capability and did not use the Java app. [BellSoft image guide](https://docs.bell-sw.com/alpaquita-linux/latest/how-to/images-getting-started-guide/) · [NGINX SSL directives](https://nginx.org/en/docs/http/ngx_http_ssl_module.html#ssl_ecdh_curve)
- Add an experiment Compose override and a standalone NGINX config. Start the image with `/usr/sbin/nginx -c <experiment-config> -g 'daemon off;'`. Use `listen 8443 ssl`, `ssl_protocols TLSv1.3`, and `ssl_ecdh_curve X25519MLKEM768:X25519`. Put the PID and temporary paths under a writable `/tmp` tmpfs, log to stdout/stderr, and keep the root filesystem read-only. Use `proxy_pass http://app:8443` without a URI suffix so paths, query strings and upstream HTTP status codes pass through. Run both services nonroot. [NGINX proxy module](https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_pass)
- Reuse the lab app PEM certificate and key. Mount them read-only into NGINX only. The existing PEM key is owner-only on Linux. For the experiment, prepare a dedicated copy readable by GID 10001 with mode 0640, or otherwise grant only the proxy the required read access. The existing lab CA remains the independent client's trust anchor. Keep the CA private key off the services and the outbound PKCS12 truststore in Java. Preserve the baseline files and settings for other experiments.
- Publish only the NGINX port on loopback. Remove the app's published port in the experiment override. Put the NGINX-to-app hop on an internal network. Keep the independent probe able to reach NGINX and the OpenSSL control peers, and retain app reachability to the upstream peers. The application HTTP port is lab-internal. The proxy-to-app leg is plaintext and has no TLS peer authentication. Any workload allowed onto that segment can potentially read or alter traffic or bypass the proxy. The experiment demonstrates protection from client to proxy, with the Compose network as the lab trust boundary.

## Verification

Add a small experiment runner, a proxy config, and expectations. Reuse certificate generation, the OpenSSL peer containers, [inbound](../../scripts/verify-tls.sh) and [outbound](../../scripts/verify-upstream.sh) checks, and their completeness and trace evidence. Use the experiment’s Compose files for probe services. If needed, add an opt-in connection-target override to the shared client helper for logical host `app`. Dial `nginx:8443`, while keeping SNI, HTTP Host and certificate verification identity `app`, which is on the existing certificate. Keep the default direct-to-app path intact. Keep outbound trace correlation against the Java `app` service with JSSE debugging on. The inbound JSSE-policy lookup is unnecessary for the three expected proxy successes.

Example manual verification after the experiment stack is up. Use the same Compose project and override that the runner uses.

```bash
export MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*'
dc() { docker compose -f compose.yaml -f compose.nginx-sidecar.yaml "$@"; }
dc exec -T nginx /usr/sbin/nginx -V
for group in X25519MLKEM768 X25519; do
  dc run --rm -T openssl-client sh -ec '
    printf "GET /api/hello HTTP/1.0\r\nHost: app\r\nConnection: close\r\n\r\n" |
      timeout 15 openssl s_client -connect nginx:8443 -servername app \
      -CAfile /certs/ca.crt -verify_hostname app -verify_return_error \
      -tls1_3 -groups "$1" -ign_eof -trace -msgfile /dev/stderr' sh "$group"
done
dc ps
```

| Check | Acceptance |
| --- | --- |
| Independent OpenSSL default and hybrid-only → NGINX | Verified TLS 1.3 and HTTP 200 with the app response. The final ServerHello selects `X25519MLKEM768` in both cases. |
| Independent OpenSSL X25519-only → NGINX | Verified TLS 1.3 and HTTP 200 with the app response. The final ServerHello selects `x25519`. |
| Proxy → Java | Existing endpoints work through the HTTPS proxy. An internal request to `http://app:8443/api/hello` returns the app response. Inspect bindings to confirm only NGINX publishes a port. Record the proxy and Java nonroot identities. |
| Java HttpClient → compatible peer | SunJSSE, HTTP 200, TLS 1.3 and X25519 in the upstream ServerHello. |
| Java HttpClient → hybrid-only peer | HTTP 502 via NGINX. The upstream logs the causal group mismatch with no final ServerHello. Existing OpenSSL peer controls still pass. |

Retain the image digest, NGINX version and library evidence, Compose bindings, raw and parsed traces, and stage summary. The OpenSSL traces and verified HTTP responses establish the negotiated groups. NGINX's optional `$ssl_curve` log can corroborate them. [NGINX TLS variables](https://nginx.org/en/docs/http/ngx_http_ssl_module.html#var_ssl_curve) · [OpenSSL trace and verification options](https://docs.openssl.org/3.5/man1/openssl-s_client/)
