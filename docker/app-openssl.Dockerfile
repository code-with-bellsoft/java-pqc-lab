# syntax=docker/dockerfile:1
#
# Experiment 02 (docs/experiments/02-openssl-tomcat.md) app images on the
# standard Liberica JRE 21 stream-musl runtime.
#
#   stage-a  OpenSSL toolkit installed; Tomcat keeps SunJSSE (no TLS integration)
#   stage-b  stage-a + APR + Tomcat Native 2.0.17; the connector mode
#            (LAB_TOMCAT_TLS_IMPLEMENTATION=openssl) selects OpenSSL for inbound TLS
#
# APP_JAR_IMAGE (required) is ONE image built once from the existing build
# stage (docker/app.Dockerfile --target build), so both stages run the
# byte-identical JAR. Built by scripts/experiments/02-openssl-tomcat.sh.
ARG APP_JAR_IMAGE
ARG RUNTIME_IMAGE=bellsoft/liberica-runtime-container:jre-21.0.13.1_5-stream-musl@sha256:63024f56344807250d619f4ef1b27889e4c05d6ce968b7d34e2b7507234c55ce
ARG TCNATIVE_BUILD_IMAGE=bellsoft/liberica-runtime-container:jdk-21.0.13.1_5-stream-musl@sha256:52602a89d7e0270cc8407c47a142c123d7b86667cf94a489f11895213c98abb0

FROM ${APP_JAR_IMAGE} AS jar

# --- Tomcat Native 2.0.17 from the Apache source release ------------------------
FROM ${TCNATIVE_BUILD_IMAGE} AS tcnative-build
ARG TCNATIVE_VERSION=2.0.17
ARG TCNATIVE_SHA512=7a9afa05a0d203d6db0f931666d951b79fc1f1706cec078571ee9c75e30ceb68f595c0db389a19ca8e09cc1318916198834df94792465698b5aa8bef8277dc91
# Fetched by BuildKit (busybox wget in this image failed against apache.org);
# the pinned SHA-512 is verified before anything is built.
ADD https://downloads.apache.org/tomcat/tomcat-connectors/native/${TCNATIVE_VERSION}/source/tomcat-native-${TCNATIVE_VERSION}-src.tar.gz /tmp/tcnative.tar.gz
# annobin: APR's packaged build rules compile with -fplugin=annobin (builder only).
RUN apk add --no-cache apr-dev=1.7.6-r1 openssl-dev=3.5.10-r0 build-base=0.5-r5 annobin=10.75-r21 \
 && echo "${TCNATIVE_SHA512}  /tmp/tcnative.tar.gz" | sha512sum -c - \
 && mkdir /tmp/src && tar -xzf /tmp/tcnative.tar.gz -C /tmp/src --strip-components=1 \
 && cd /tmp/src/native \
 && ./configure --with-apr=/usr/bin/apr-1-config --with-java-home="$JAVA_HOME" --with-ssl=/usr --prefix=/opt/tomcat-native \
 && make && make install \
 && rm -rf /opt/tomcat-native/lib/*.a /opt/tomcat-native/lib/*.la /opt/tomcat-native/lib/pkgconfig \
 && ls -l /opt/tomcat-native/lib

# --- Stage A: OpenSSL toolkit, no TLS integration ---------------------------------
FROM ${RUNTIME_IMAGE} AS stage-a
RUN apk add --no-cache openssl=3.5.10-r0 libssl3=3.5.10-r0 libcrypto3=3.5.10-r0 \
 && addgroup -g 10001 appuser \
 && adduser -D -H -u 10001 -G appuser -s /sbin/nologin appuser \
 && openssl version
COPY --from=jar --chown=0:0 /build/out/ /app/
USER 10001:10001
EXPOSE 8443
ENTRYPOINT ["java", "-jar", "/app/app.jar"]

# --- Stage B: + APR runtime and the Tomcat Native shared library ------------------
FROM stage-a AS stage-b
USER 0:0
RUN apk add --no-cache apr=1.7.6-r1
COPY --from=tcnative-build /opt/tomcat-native/lib/ /opt/tomcat-native/lib/
ENV LD_LIBRARY_PATH=/opt/tomcat-native/lib
# Fail the build if a dependency of the native library does not resolve.
RUN ldd /opt/tomcat-native/lib/libtcnative-2.so \
 && ! ldd /opt/tomcat-native/lib/libtcnative-2.so 2>&1 | grep -q 'not found'
USER 10001:10001
