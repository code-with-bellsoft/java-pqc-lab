package com.example.pqclab.upstream;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.io.IOException;
import java.net.ConnectException;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpConnectTimeoutException;
import java.nio.channels.UnresolvedAddressException;
import java.security.cert.CertPathValidatorException;
import java.security.cert.CertificateException;
import java.time.Duration;
import java.util.Map;

import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLHandshakeException;

import org.junit.jupiter.api.Test;

import com.example.pqclab.upstream.FakePeer.Behaviour;
import com.example.pqclab.upstream.UpstreamResult.FailureCategory;

/**
 * Target selection and failure handling of {@link UpstreamService}. Uses the
 * real JDK HttpClient against local fake peers; no TLS negotiation is mocked
 * and nothing here demonstrates TLS interoperability.
 */
class UpstreamServiceTest {

    private static UpstreamService service(Map<String, URI> targets, Duration requestTimeout) throws Exception {
        UpstreamProperties properties = new UpstreamProperties(targets, "unused", Duration.ofSeconds(2), requestTimeout);
        HttpClient client = HttpClient.newBuilder()
                .sslContext(SSLContext.getDefault())
                .connectTimeout(properties.connectTimeout())
                .version(HttpClient.Version.HTTP_1_1)
                .build();
        return new UpstreamService(properties, client);
    }

    private static URI local(int port) {
        return URI.create("https://localhost:" + port + "/");
    }

    @Test
    void callsOnlyTheSelectedPredefinedTarget() throws Exception {
        try (FakePeer compatible = new FakePeer(Behaviour.HANDSHAKE_FAILURE_ALERT);
             FakePeer hybridOnly = new FakePeer(Behaviour.HANDSHAKE_FAILURE_ALERT)) {
            UpstreamService service = service(Map.of(
                    "compatible", local(compatible.port()),
                    "hybrid-only", local(hybridOnly.port())), Duration.ofSeconds(5));

            UpstreamResult result = service.call("hybrid-only");

            assertThat(result.target()).isEqualTo("hybrid-only");
            assertThat(result.url()).isEqualTo(local(hybridOnly.port()).toString());
            assertThat(hybridOnly.connections()).isEqualTo(1);
            assertThat(compatible.connections()).isZero();
        }
    }

    @Test
    void rejectsUnknownAndMissingTargets() throws Exception {
        UpstreamService service = service(Map.of("compatible", local(1)), Duration.ofSeconds(1));

        assertThatThrownBy(() -> service.call("https://evil.example/"))
                .isInstanceOf(UnknownUpstreamTargetException.class)
                .satisfies(ex -> assertThat(((UnknownUpstreamTargetException) ex).allowedTargets())
                        .containsExactly("compatible"));
        assertThatThrownBy(() -> service.call(null)).isInstanceOf(UnknownUpstreamTargetException.class);
    }

    @Test
    void rejectsNonHttpsTargetConfiguration() {
        assertThatThrownBy(() -> new UpstreamProperties(
                Map.of("plain", URI.create("http://upstream:80/")), "unused", null, null))
                .isInstanceOf(IllegalArgumentException.class);
    }

    @Test
    void reportsHandshakeFailureWhenPeerSendsHandshakeFailureAlert() throws Exception {
        try (FakePeer peer = new FakePeer(Behaviour.HANDSHAKE_FAILURE_ALERT)) {
            UpstreamResult result = service(Map.of("compatible", local(peer.port())), Duration.ofSeconds(5))
                    .call("compatible");

            assertThat(result.success()).isFalse();
            assertThat(result.failure()).isEqualTo(FailureCategory.TLS_HANDSHAKE_FAILED);
            assertThat(result.detail()).contains("SSLHandshakeException").contains("handshake_failure");
            assertThat(result.httpStatus()).isNull();
            assertThat(result.tlsProtocol()).isNull();
        }
    }

    @Test
    void reportsConnectionRefused() throws Exception {
        int closedPort;
        try (ServerSocket socket = new ServerSocket(0, 1, InetAddress.getLoopbackAddress())) {
            closedPort = socket.getLocalPort();
        }
        UpstreamResult result = service(Map.of("compatible", local(closedPort)), Duration.ofSeconds(5))
                .call("compatible");

        assertThat(result.success()).isFalse();
        assertThat(result.failure()).isEqualTo(FailureCategory.CONNECTION_REFUSED);
    }

    @Test
    void reportsTimeoutWhenPeerNeverAnswers() throws Exception {
        try (FakePeer peer = new FakePeer(Behaviour.SILENT)) {
            UpstreamResult result = service(Map.of("compatible", local(peer.port())), Duration.ofMillis(500))
                    .call("compatible");

            assertThat(result.success()).isFalse();
            assertThat(result.failure()).isEqualTo(FailureCategory.TIMEOUT);
        }
    }

    @Test
    void keepsCertificateFailuresApartFromHandshakeFailures() {
        SSLHandshakeException pkix = new SSLHandshakeException("PKIX path validation failed");
        pkix.initCause(new CertificateException(new CertPathValidatorException("untrusted")));
        SSLHandshakeException alert = new SSLHandshakeException("Received fatal alert: handshake_failure");

        assertThat(UpstreamService.classify(new IOException(pkix))).isEqualTo(FailureCategory.TLS_CERTIFICATE_REJECTED);
        assertThat(UpstreamService.classify(alert)).isEqualTo(FailureCategory.TLS_HANDSHAKE_FAILED);
        assertThat(UpstreamService.classify(new HttpConnectTimeoutException("slow"))).isEqualTo(FailureCategory.TIMEOUT);
        ConnectException unresolved = new ConnectException();
        unresolved.initCause(new UnresolvedAddressException());
        assertThat(UpstreamService.classify(unresolved)).isEqualTo(FailureCategory.UNKNOWN_HOST);
        assertThat(UpstreamService.classify(new IOException("reset"))).isEqualTo(FailureCategory.IO_ERROR);
    }
}
