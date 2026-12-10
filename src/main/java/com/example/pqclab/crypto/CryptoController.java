package com.example.pqclab.crypto;

import java.net.http.HttpClient;
import java.security.NoSuchAlgorithmException;
import java.util.Map;

import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

/**
 * LAB-ONLY: exposes runtime and security configuration. Disable with
 * {@code lab.crypto-diagnostics.enabled=false} and never expose it publicly.
 */
@RestController
@ConditionalOnBooleanProperty(name = "lab.crypto-diagnostics.enabled")
class CryptoController {

    private final CryptoDiagnostics diagnostics;

    CryptoController(HttpClient upstreamHttpClient, InboundTlsPolicy inboundTlsPolicy) {
        this.diagnostics = new CryptoDiagnostics(AlgorithmLookup.jca(), upstreamHttpClient, inboundTlsPolicy);
    }

    @GetMapping("/api/crypto")
    Map<String, Object> crypto() throws NoSuchAlgorithmException {
        return diagnostics.report();
    }
}
