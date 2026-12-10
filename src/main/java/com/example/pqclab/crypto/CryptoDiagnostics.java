package com.example.pqclab.crypto;

import java.net.http.HttpClient;
import java.security.NoSuchAlgorithmException;
import java.security.Provider;
import java.security.Security;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLParameters;

/**
 * Collects what a running JVM can tell about its own cryptographic and TLS
 * capabilities using only standard APIs.
 *
 * <p>The report keeps three things apart:
 * <ul>
 *   <li><b>available</b>: JCA algorithms (ML-KEM, ML-DSA, X25519). Having an
 *       algorithm does not mean the TLS stack can use it.</li>
 *   <li><b>configured</b>: the named groups the JSSE {@link SSLContext} enables
 *       for TLS key exchange, plus any {@code jdk.tls.namedGroups} override,
 *       for the outbound HttpClient and for the inbound Tomcat listener.</li>
 *   <li><b>negotiated</b>: only visible per connection, during the handshake.
 *       This class cannot report it.</li>
 * </ul>
 */
public class CryptoDiagnostics {

    static final String LAB_ONLY_WARNING =
            "LAB-ONLY diagnostic endpoint. It discloses runtime and security configuration "
            + "and must not be publicly exposed in production.";

    /** Algorithms probed via JCA: report key, service type, algorithm name. */
    static final List<String[]> PROBES = List.of(
            new String[] {"ML-KEM (KeyPairGenerator)", "KeyPairGenerator", "ML-KEM"},
            new String[] {"ML-DSA (Signature)", "Signature", "ML-DSA"},
            new String[] {"X25519 (KeyAgreement)", "KeyAgreement", "X25519"});

    private final AlgorithmLookup lookup;
    private final HttpClient upstreamHttpClient;
    private final InboundTlsPolicy inboundTlsPolicy;

    public CryptoDiagnostics(AlgorithmLookup lookup, HttpClient upstreamHttpClient) {
        this(lookup, upstreamHttpClient, null);
    }

    public CryptoDiagnostics(AlgorithmLookup lookup, HttpClient upstreamHttpClient, InboundTlsPolicy inboundTlsPolicy) {
        this.lookup = lookup;
        this.upstreamHttpClient = upstreamHttpClient;
        this.inboundTlsPolicy = inboundTlsPolicy;
    }

    public Map<String, Object> report() throws NoSuchAlgorithmException {
        Map<String, Object> report = new LinkedHashMap<>();
        report.put("warning", LAB_ONLY_WARNING);
        report.put("runtime", runtime());
        report.put("securityProviders", Arrays.stream(Security.getProviders()).map(CryptoDiagnostics::describe).toList());
        report.put("algorithmAvailability", algorithms());
        report.put("tlsConfiguration", tls());
        report.put("negotiated", Map.of(
                "observableHere", false,
                "explanation", "The key exchange group is chosen per connection during the TLS handshake. "
                        + "Standard SSLSession data (protocol, cipher suite) does not reveal it. "
                        + "Use -Djavax.net.debug=ssl:handshake or inspect the peer, e.g. openssl s_client/s_server."));
        return report;
    }

    private static Map<String, Object> runtime() {
        Map<String, Object> runtime = new LinkedHashMap<>();
        runtime.put("javaVersion", System.getProperty("java.version"));
        runtime.put("javaRuntimeVersion", System.getProperty("java.runtime.version"));
        runtime.put("javaVendor", System.getProperty("java.vendor"));
        runtime.put("javaVendorVersion", System.getProperty("java.vendor.version"));
        runtime.put("jvmName", System.getProperty("java.vm.name"));
        runtime.put("jvmVersion", System.getProperty("java.vm.version"));
        return runtime;
    }

    private Map<String, Object> algorithms() {
        Map<String, Object> algorithms = new LinkedHashMap<>();
        for (String[] probe : PROBES) {
            Map<String, Object> entry = new LinkedHashMap<>();
            entry.put("serviceType", probe[1]);
            entry.put("algorithm", probe[2]);
            try {
                Provider provider = lookup.provider(probe[1], probe[2]);
                entry.put("available", true);
                entry.put("provider", describe(provider));
            }
            catch (NoSuchAlgorithmException | RuntimeException ex) {
                entry.put("available", false);
                entry.put("provider", null);
                entry.put("reason", ex.getClass().getSimpleName() + ": " + ex.getMessage());
            }
            algorithms.put(probe[0], entry);
        }
        return algorithms;
    }

    private Map<String, Object> tls() throws NoSuchAlgorithmException {
        SSLContext defaultContext = SSLContext.getDefault();
        SSLContext clientContext = upstreamHttpClient.sslContext();
        SSLParameters defaults = defaultContext.getDefaultSSLParameters();
        String[] clientGroups = clientContext.getDefaultSSLParameters().getNamedGroups();

        Map<String, Object> tls = new LinkedHashMap<>();
        tls.put("defaultSslContextProvider", describe(defaultContext.getProvider()));
        tls.put("httpClientSslContextProvider", describe(clientContext.getProvider()));
        tls.put("supportedProtocols", List.of(defaultContext.getSupportedSSLParameters().getProtocols()));
        tls.put("defaultEnabledProtocols", List.of(defaults.getProtocols()));
        tls.put("defaultEnabledNamedGroups", asList(defaults.getNamedGroups()));
        tls.put("httpClientEnabledNamedGroups", asList(clientGroups));
        tls.put("hybridGroupsEnabledForHttpClient", asList(clientGroups).stream()
                .filter(group -> group.toUpperCase(Locale.ROOT).contains("MLKEM"))
                .toList());
        String namedGroupsProperty = System.getProperty("jdk.tls.namedGroups");
        tls.put("jdkTlsNamedGroupsProperty", namedGroupsProperty == null ? "(not set - runtime defaults)" : namedGroupsProperty);
        tls.put("inboundServer", inboundTlsPolicy == null
                ? Map.of("status", "not available in this context")
                : inboundTlsPolicy.report());
        tls.put("notes", List.of(
                "Named groups listed here are configured/enabled for this JVM; they are not the group negotiated on any connection.",
                "The default SSLContext provider does not prove which TLS implementation embedded Tomcat uses; "
                        + "check the Tomcat connector name in the startup log (e.g. https-jsse-nio-8443) and server.ssl.* settings."));
        return tls;
    }

    private static List<String> asList(String[] values) {
        return values == null ? List.of() : List.of(values);
    }

    private static Map<String, String> describe(Provider provider) {
        return Map.of("name", provider.getName(), "version", provider.getVersionStr());
    }
}
