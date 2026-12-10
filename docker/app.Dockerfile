# syntax=docker/dockerfile:1
#
# java-pqc-lab application image.
#
# Stage 1 builds the JAR with Liberica JDK 21 (bytecode level 21).
# Stage 2 copies only that JAR into a Hardened Liberica Runtime Container.
#
# The runtime is a build argument so later experiments can run the very same
# JAR on another runtime (e.g. Java 25 or 27) without touching the build stage:
#   docker build -f docker/app.Dockerfile --build-arg APP_RUNTIME_IMAGE=<image@digest> .
#
# Baseline runtime: Liberica JRE 21.0.13.1+5, nonroot, musl. Verified
# experimentally to ship ML-KEM/ML-DSA in JCA but no hybrid TLS named group
# (no X25519MLKEM768 in SSLParameters.getNamedGroups()).
ARG APP_BUILD_IMAGE=bellsoft/hardened-liberica-runtime-container:jdk-21.0.13.1_5-musl@sha256:b9864f018c540b51ba3235a153ae2b57e3bc488a093c5dc4b4934434ad45bfa9
ARG APP_RUNTIME_IMAGE=bellsoft/hardened-liberica-runtime-container:jre-21.0.13.1_5-nonroot-musl@sha256:9ebed0e07c366debd3085d92e15ab45911e306857b6da815c477597a8fde8a7f
# Source of /build/out/app.jar. Default: the build stage below. A comparison
# sets it to one image built once with --target build, so that several
# runtime images contain the byte-identical JAR (the build stage is then not
# run at all).
ARG APP_JAR_SOURCE=build

FROM ${APP_BUILD_IMAGE} AS build
WORKDIR /build
COPY mvnw pom.xml ./
COPY .mvn/ .mvn/
COPY src/ src/
# Unit tests run here, on Liberica JDK 21.
RUN --mount=type=cache,target=/root/.m2 sh ./mvnw -B --no-transfer-progress verify \
 && mkdir -p /build/out && cp target/java-pqc-lab.jar /build/out/app.jar \
 && chmod 0755 /build/out && chmod 0444 /build/out/app.jar

FROM ${APP_JAR_SOURCE} AS jar

FROM ${APP_RUNTIME_IMAGE}
# The JAR is root-owned and read-only; the base image's nonroot user is kept
# (no USER override).
COPY --from=jar --chown=0:0 /build/out/ /app/
EXPOSE 8443
# JVM flags (e.g. -Djavax.net.debug=ssl:handshake) go through JAVA_TOOL_OPTIONS.
ENTRYPOINT ["java", "-jar", "/app/app.jar"]
