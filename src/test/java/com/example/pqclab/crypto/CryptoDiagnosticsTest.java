package com.example.pqclab.crypto;

import static org.assertj.core.api.Assertions.assertThat;

import java.net.http.HttpClient;
import java.security.NoSuchAlgorithmException;
import java.util.List;
import java.util.Map;

import org.junit.jupiter.api.Test;

class CryptoDiagnosticsTest {

    private final HttpClient client = HttpClient.newHttpClient();

    @Test
    @SuppressWarnings("unchecked")
    void reportsUnavailableAlgorithmWithoutFailing() throws Exception {
        AlgorithmLookup noPqc = (type, algorithm) -> {
            if (algorithm.startsWith("ML-")) {
                throw new NoSuchAlgorithmException(algorithm + " " + type + " not available");
            }
            return AlgorithmLookup.jca().provider(type, algorithm);
        };

        Map<String, Object> report = new CryptoDiagnostics(noPqc, client).report();
        Map<String, Map<String, Object>> algorithms = (Map<String, Map<String, Object>>) report.get("algorithmAvailability");

        assertThat(algorithms.get("ML-KEM (KeyPairGenerator)"))
                .containsEntry("available", false)
                .containsEntry("provider", null);
        assertThat((String) algorithms.get("ML-KEM (KeyPairGenerator)").get("reason")).contains("NoSuchAlgorithmException");
        assertThat(algorithms.get("ML-DSA (Signature)")).containsEntry("available", false);
        assertThat(algorithms.get("X25519 (KeyAgreement)")).containsEntry("available", true);
    }

    @Test
    void treatsUnexpectedLookupErrorsAsUnavailable() throws Exception {
        AlgorithmLookup broken = (type, algorithm) -> {
            throw new IllegalStateException("provider misconfigured");
        };

        Map<String, Object> report = new CryptoDiagnostics(broken, client).report();

        assertThat(report.get("algorithmAvailability").toString()).contains("available=false").doesNotContain("available=true");
    }

    @Test
    @SuppressWarnings("unchecked")
    void separatesConfiguredGroupsFromNegotiation() throws Exception {
        Map<String, Object> report = new CryptoDiagnostics(AlgorithmLookup.jca(), client).report();

        assertThat(report).containsKeys("warning", "runtime", "securityProviders", "algorithmAvailability", "tlsConfiguration");
        Map<String, Object> tls = (Map<String, Object>) report.get("tlsConfiguration");
        assertThat((List<String>) tls.get("httpClientEnabledNamedGroups")).isNotEmpty();
        assertThat(tls).containsKeys("defaultSslContextProvider", "httpClientSslContextProvider",
                "supportedProtocols", "defaultEnabledProtocols", "jdkTlsNamedGroupsProperty");
        assertThat((Map<String, Object>) report.get("negotiated")).containsEntry("observableHere", false);
    }
}
