# Harness test fixtures

Used by `scripts/tests/test-harness.sh`. All captures come from this lab on
2026-12-10: OpenSSL 3.5.10 (lab image), Liberica JRE 21.0.13.1+5 with
`-Djavax.net.debug=ssl:handshake`, Compose project `pqc-scratch`. Certificates
were throw-away lab certificates. No private key is included.

## Real captures (unaltered)

| File | What it is |
|---|---|
| `client-ok.{trace,stdout}` | s_client `-groups X25519` → Java app, success (`x25519`) |
| `client-reject-jsse.{trace,stdout}` | s_client `-groups X25519MLKEM768` → Java app, fatal `unexpected_message(10)` |
| `app-jsse.log` | excerpt of the app log for the same run: the JSSE events of the rejected connection above (thread `https-jsse-nio-8443-exec-1`), a successful inbound connection on another thread, and the app's outbound ClientHellos |
| `client-hrr-success.{trace,stdout}` | s_client `-groups X25519:X25519MLKEM768` (key share for X25519 only) → hybrid-only upstream: HelloRetryRequest, then success with `X25519MLKEM768` |
| `server-hrr-success.log` | the hybrid-only upstream's `-trace` log of that same connection |
| `client-mlkem768.{trace,stdout}` | s_client ↔ s_server, both `-groups MLKEM768`: standalone ML-KEM success (not hybrid) |
| `call-java-compatible.{trace,stdout}` | s_client → app `GET /api/upstream?target=compatible` (HTTP 200) |
| `server-java-ok.log` | upstream-compatible's log of the Java client's connection for that call (`x25519`) |
| `call-java-hybrid-only.{trace,stdout}` | s_client → app `GET /api/upstream?target=hybrid-only` (HTTP 502) |
| `server-java-reject.log` | upstream-hybrid-only's log of the Java client's connection for that call (`no suitable key share`, `handshake_failure(40)`) |
| `client-{x25519,hybrid}-to-hybrid-only.{trace,stdout}` | s_client `-groups X25519` / `-groups X25519MLKEM768` → freshly recreated hybrid-only upstream |
| `server-{x25519,hybrid}-to-hybrid-only.log` | that upstream's log for each of those connections |
| `ctl-{dns,refused,cert,timeout}.{trace,stdout,exit}` | classifier controls from the baseline run `results/run-20261210T092144Z` |

## Derived fixtures (minimal edits of the real captures above)

| File | Derived from | Edit | Reproduces |
|---|---|---|---|
| `client-reject-protocol-version.trace` | `client-reject-jsse.trace` | alert `unexpected message(10)` → `protocol version(70)` | Codex blocker 1: unrelated alert to a hybrid-only offer |
| `server-reject-other-alert.log` | `server-java-reject.log` | reason `no suitable key share` → `unsupported protocol`, alert → `protocol version(70)` | Codex blocker 1, outbound |
| `server-reject-no-reason.log` | `server-java-reject.log` | OpenSSL error line removed | missing server evidence |
| `server-two-connections.log` | `server-java-ok.log` + `server-java-reject.log` | concatenated | concurrent/extra connection at a peer |
| `client-hrr-only.trace` | `client-hrr-success.trace` | cut after the HelloRetryRequest | HRR alone |
| `client-hrr-failure.trace` | `client-hrr-success.trace` | cut after the second ClientHello, fatal `handshake_failure` appended | HRR followed by failure |
| `server-hrr-abandoned-then-other.log` | `server-hrr-success.log` + `server-java-ok.log` | HRR connection cut after the HRR, another connection appended | abandoned HRR is not merged with the next connection |
| `client-truncated.trace` | `client-ok.trace` | cut before the ServerHello `key_share` | truncated trace |
| `client-unknown-group.trace` | `client-ok.trace` | ServerHello group → `arbitrary_group (65000)` | unknown group |
| `app-jsse-other-fatal.log` | `app-jsse.log` | the connection's JSSE fatal replaced by a `PROTOCOL_VERSION` fatal | unrelated server-side failure |
| `app-jsse-no-fatal.log` | `app-jsse.log` | the connection's JSSE fatal block removed | missing server evidence |
