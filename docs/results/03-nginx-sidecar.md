# Experiment 03 results: hybrid TLS at the Hardened NGINX sidecar

**Specification:** `docs/experiments/03-nginx-sidecar.md`. **Branch:**
`experiment/03-nginx-sidecar`, from the approved baseline `3b2ba91`.
**Outcome:** all 22 required checks pass. NGINX 1.30.8 (OpenSSL 3.5.10)
negotiates `X25519MLKEM768` with hybrid-capable clients and `x25519` with an
X25519-only client. It forwards plain HTTP to the unchanged Java 21 app.
Outbound Java TLS is unchanged. Only the NGINX port is published.

## Implementation changes

| File | Change |
|---|---|
| `compose.nginx-sidecar.yaml` | new override. **app:** `SERVER_SSL_ENABLED=false` (existing setting), published port removed (`ports: !reset []`), networks `backend` + `egress`. **nginx:** the pinned image, `/usr/sbin/nginx -c /etc/nginx-lab/nginx.conf -g 'daemon off;'`, read-only rootfs, `cap_drop: ALL`, `no-new-privileges`, `/tmp` tmpfs. Config, certificate and key are mounted read-only. Only `127.0.0.1:${APP_HOST_PORT}:8443` is published. Networks `default` + `backend`. **upstreams:** `default` + `egress`. `backend` and `egress` are `internal`. |
| `docker/nginx-sidecar/nginx.conf` | new. `listen 8443 ssl`, `ssl_protocols TLSv1.3`, `ssl_ecdh_curve X25519MLKEM768:X25519`, `proxy_pass http://app:8443`. PID and temp paths are under `/tmp`, logs go to stdout/stderr, and the access log includes `$ssl_curve`. |
| `scripts/expectations/nginx-sidecar.env` | `baseline.env` with only the two hybrid-capable inbound rows set to `success:X25519MLKEM768`. Outbound and controls are unchanged. |
| `scripts/experiments/03-nginx-sidecar.sh` | new runner (below) |
| `scripts/lib.sh` | two opt-in hooks, both inert when unset. `LAB_COMPOSE_OVERRIDE` adds the experiment's Compose file to every helper Compose call. `LAB_APP_CONNECT` sets the address dialled for logical host `app`; SNI, HTTP Host and the verified identity stay `app`. |
| `scripts/verify-tls.sh` | the `ctl-cert` control dials `$(app_connect)` (default `app:8443`). Fix: counting connectors no longer aborts the phase under `pipefail` when `/api/crypto` reports no TLS listener, which is the case for an HTTP-only app. |

There are no Java source, Dockerfile, `compose.yaml`, certificate-generation
or baseline-runner changes. The app image is the baseline hardened JRE 21
image.

The runner works in one isolated project (`java-pqc-nginx-sidecar`) and
writes to a new `results/nginx-sidecar/<id>/` on every invocation. It:

* builds the app and OpenSSL test images;
* generates the PKI with the test image ID;
* prepares a **proxy-only copy** of the existing lab app certificate and key
  (`certs/nginx-sidecar/`, key group 10001, mode 0640). The baseline files
  are untouched;
* runs the evidence checks below, then the existing `verify-tls.sh` and
  `verify-upstream.sh` with `LAB_APP_CONNECT=nginx:8443` and JSSE debug on in
  the app for outbound correlation;
* requires each of the 22 IDs exactly once as PASS.

## Test results

| Suite | Result |
|---|---|
| Experiment runner, `results/nginx-sidecar/20261210t151637z-33883` | **22/22, exit 0** (11 experiment checks + 7 inbound + 4 outbound) |
| Baseline regression, `run-all-tests.sh` on this branch (hooks unset, `pqc-exp03-baseline`) | **23/23, exit 0** |
| `scripts/tests/test-harness.sh` | 75/75 |

## Evidence

| Check | Result |
|---|---|
| OpenSSL default → NGINX | verified TLS 1.3, HTTP 200 with the app body; final ServerHello `NamedGroup: X25519MLKEM768 (4588)` |
| OpenSSL hybrid-only → NGINX | verified TLS 1.3, HTTP 200; ServerHello `X25519MLKEM768 (4588)` |
| OpenSSL X25519-only → NGINX | verified TLS 1.3, HTTP 200; ServerHello `ecdh_x25519 (29)` |
| NGINX's own view | access log `ssl_curve=X25519MLKEM768` (7 connections) and `ssl_curve=X25519` (1), all `ssl_protocol=TLSv1.3` |
| Proxy → Java | endpoints work through HTTPS. A helper on the internal `backend` network gets `{"message":"Hello from Java PQC Lab"}` from `http://app:8443/api/hello`. The app logs `Tomcat started on port 8443 (http)`. The independent probe on `default` cannot reach `app:8443` at all. |
| Status pass-through | `/api/upstream?target=hybrid-only` returns `status=502 upstream_status=502` via NGINX |
| Port bindings (`docker port` per container) | `nginx 8443/tcp -> 127.0.0.1:18443`; app, both upstreams: none. `compose ps` lists the app's image `EXPOSE` as `8443/tcp -> :0`, which is not a binding. |
| NGINX build and libraries | image `sha256:e4f0748b…a5b5` (pinned digest); `nginx version: nginx/1.30.8`, `built with OpenSSL 3.5.10 1 Dec 2026`. The running master maps `/usr/lib/libssl.so.3` and `/usr/lib/libcrypto.so.3`, read from `/proc/1/maps`. |
| Nonroot | NGINX master and worker: `Uid: 10001 10001 10001 10001`. Java (PID 1): `Uid: 10001 …`. |
| Java HttpClient → compatible peer | SunJSSE, HTTP 200, TLS 1.3, upstream ServerHello `x25519`; 1 connection, attributed by ClientHello random |
| Java HttpClient → hybrid-only peer | HTTP 502; the upstream logs `no suitable key share`, sends `handshake_failure(40)`, and there is no ServerHello |
| OpenSSL controls → hybrid-only peer | hybrid: `X25519MLKEM768`, HTTP 200; X25519: rejected with causal evidence |
| Classifier controls | DNS, refused, hostname (via NGINX, wrong verify name) and timeout each classified correctly |

Raw and parsed traces, server and NGINX logs, `nginx -V`, bindings, the
PKI marker and the summary are in the run directory (Git-ignored).

## Security implications of the plaintext hop

The proxy-to-app leg is **unencrypted HTTP without peer authentication**.
TLS protects only client → NGINX. The Compose network `backend` (marked
`internal`, with only NGINX and the app attached) is the lab's trust
boundary. Any workload that gets onto that segment, or onto the Docker host,
can read or alter requests and responses and can bypass NGINX entirely,
including its TLS policy. The app has no TLS of its own here and does not
know whether a request came through the proxy. In this lab the risk is
reduced by the internal network, the absent published app port and the
probe's demonstrated inability to reach the app. Production use would need
TLS or mTLS on this hop, or a guaranteed-local transport. That is outside
this experiment.

## Deviations

* **Library path.** NGINX maps `/usr/lib/libssl.so.3` and
  `/usr/lib/libcrypto.so.3`, where the specification says `/lib`. In this
  image `/lib` is a symlink to `usr/lib`, and the libraries exist only under
  `/usr/lib`. These are the same files, shown by `/proc` under their
  canonical path.
* **No in-container tooling.** The image has no shell, `cat` or `ldd`. Its
  default command `/bin/sh` does not exist, so the command is set
  explicitly. Library and UID evidence comes from a helper container (the
  OpenSSL test image, UID 10001) sharing NGINX's PID namespace.
* **Proxy settings.** The Docker client configuration on the test host
  injects an HTTP proxy into `docker run` containers, so the internal
  `wget` uses `-Y off`.
* **Network layout.** Beyond the specified internal NGINX↔app network, the
  app reaches the upstreams over a second internal network (`egress`).
  Together these keep the app off the probe's network.
* **NGINX `$ssl_curve` spelling.** It prints the classical group as
  `X25519`; the trace parser normalises it to `x25519`. The corroboration
  check matches it case-insensitively, with a word boundary so that
  `X25519MLKEM768` does not match it.

## Limitations

* The inbound JSSE policy lookup (`/api/crypto` → `inboundServer`) reports
  no TLS listener, as expected for an HTTP-only app. No inbound rejection is
  expected, so no causal rejection evidence is collected from NGINX.
* File modes of the proxy key copy are enforced only on Linux hosts. Docker
  Desktop on Windows emulates bind-mount ownership.
* Only linux/amd64 was tested.
