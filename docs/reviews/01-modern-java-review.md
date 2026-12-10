# Experiment 01 review — Hardened Liberica 27

**Verdict: FAIL.** The experiment wrapper can incorrectly report success when the Java 21 control fails or when neither application JAR can be read. Experiment 02 is deferred pending a corrected comparison and re-review.

Reviewed `224923090d80890681adf57a261f8cf51fd75e9d` against approved Java 21 baseline `3b2ba9123dd5c69c7f01b5d3875a65a776b60652`, the [experiment specification](../experiments/01-modern-java.md), and the [implementation results](../results/01-modern-java.md). The branch adds the specification, results report, experiment wrapper and Java 27 expectations. The application source, Maven, Dockerfiles, Compose, baseline expectations and shared verification scripts are identical to the approved baseline by Git diff. The new expectations use the requested pinned runtime, exact groups and unchanged OpenSSL controls.

## Blocking findings

- **A failed control can be replaced by stale evidence.** The Java 21 subshell is the left side of an AND list, so its failure skips Java 27 and execution continues to the latest-results lookup. In an independent offline fault test, the control exited 42. The committed wrapper read a seeded older pair and returned 0. Require both invocations to succeed explicitly and consume only result paths created by this invocation, using a unique comparison directory and verified current-run verdicts. Acceptance requires a failing control to return nonzero even with older passing artifacts present. Test Java 27 failure and missing current-run output as well. [Experiment wrapper](../../scripts/experiments/01-modern-java.sh#L24)
- **Two failed extractions can certify JAR identity.** I forced both Docker copy calls to exit 44. Despite the tar errors, the wrapper reported the hash of empty input for both app images, wrote `same_app_jar=yes` and exited 0. Check each Docker copy and archive extraction explicitly, hash a validated nonempty JAR, and fail if either extraction or hash fails. Clean up the temporary containers on failure. Acceptance requires a nonzero result if either copy fails, either archive is invalid, or the two valid JAR hashes differ. [Experiment wrapper](../../scripts/experiments/01-modern-java.sh#L37)
- **JAR identity must be reproducible.** The implementation results record different SHA-256 values across two live comparisons and attribute the difference to timestamps and build-cache selection. Identical source and Maven inputs alone do not satisfy the specification's byte-identity criterion. Feed one Java 21 build artifact to both runtime image builds without changing app sources or dependencies. Acceptance requires successful extraction and matching SHA-256 from both resulting images, with unchanged OpenSSL image and PKI across the comparison. [Experiment acceptance criteria](../experiments/01-modern-java.md#reproduction-and-acceptance)

## Independent execution

Both conditions passed **23/23** checks on linux/amd64 with OpenSSL **3.5.10**. The build ran the existing **21 Maven tests** with zero failures, errors or skips. The Java 27 build resolved the specified digest and reported **27.0.1.1+5**, SunJSSE inbound and outbound, and UID 10001. The image inventory passed.

| Connection | Java 21 control | Java 27 |
| --- | --- | --- |
| OpenSSL default → app | X25519 | X25519MLKEM768 |
| OpenSSL hybrid-only → app | Group mismatch | X25519MLKEM768 |
| OpenSSL X25519-only → app | X25519 | X25519 |
| Java HttpClient → compatible peer | X25519 | X25519MLKEM768 |
| Java HttpClient → hybrid-only peer | Group mismatch, HTTP 502 | X25519MLKEM768, HTTP 200 |

Successful traces show the final ServerHello key share, both Finished messages and HTTP 200. Outbound traces are attributed to Java by the ClientHello random. The OpenSSL-to-OpenSSL hybrid positive and X25519 negative controls behaved as expected in both conditions. [TLS 1.3 key-share specification](https://www.ietf.org/ietf-ftp/rfc/rfc9846.html)

The wrapper exited **1** on the live comparison. OpenSSL image IDs and PKI markers matched, but direct extraction confirmed different app JAR hashes (`d02c93c8…bab29` on 21 and `700cf512…75f9f` on 27). Both archives contained 184 entries with identical names and uncompressed entry bytes. The TLS behavior is confirmed with equal entry contents, while the strict same-artifact control remains unmet.

Live artifacts are in `results/modern-compare/java21/run-20261210T133737Z/`, `results/modern-compare/java27/run-20261210T133936Z/`, and `results/modern-compare/comparison.txt`. Direct extraction results are in `results/review-exp01/jar-inspection.txt`. Arm64 was outside this run.

Offline fault evidence is in `results/review-exp01/fault/stale-run.log` and `results/review-exp01/fault/copy-failure.log`. Previous review documents and raw evidence were preserved. The earlier untracked specification was preserved as `results/01-modern-java-original-spec.md` before checkout. No implementation files were edited.
