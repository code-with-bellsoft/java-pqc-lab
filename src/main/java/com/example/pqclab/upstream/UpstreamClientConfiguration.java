package com.example.pqclab.upstream;

import java.net.http.HttpClient;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.util.Locale;

import javax.net.ssl.SSLContext;
import javax.net.ssl.TrustManagerFactory;

import org.bouncycastle.jce.provider.BouncyCastleProvider;
import org.bouncycastle.jsse.provider.BouncyCastleJsseProvider;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.ssl.SslBundle;
import org.springframework.boot.ssl.SslBundles;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

/**
 * Outgoing {@link HttpClient} backed by an {@link SSLContext} built from the lab
 * truststore. Only the trust material changes: PKIX certificate validation and
 * HttpClient's HTTPS hostname verification stay on, and the key exchange
 * groups stay at the TLS provider's defaults.
 *
 * <p>{@code lab.upstream.tls-provider} selects the TLS implementation of this
 * client only (experiment 04):
 * <ul>
 *   <li>{@code sunjsse} (default): the JDK's SunJSSE context from the SSL bundle,
 *       exactly as in the baseline;</li>
 *   <li>{@code bcjsse}: a Bouncy Castle BCJSSE context, created from a private
 *       provider instance with PKIX trust managers over the same bundle
 *       truststore. Nothing is registered JVM-wide, the default
 *       {@code SSLContext} and embedded Tomcat stay on SunJSSE, and no named
 *       groups are overridden.</li>
 * </ul>
 * Any other value, or a context that cannot be initialised, fails startup.
 */
@Configuration(proxyBeanMethods = false)
class UpstreamClientConfiguration {

    @Bean
    HttpClient upstreamHttpClient(UpstreamProperties properties, SslBundles sslBundles,
            @Value("${lab.upstream.tls-provider:sunjsse}") String tlsProvider) throws GeneralSecurityException {
        SslBundle bundle = sslBundles.getBundle(properties.sslBundle());
        SSLContext sslContext = switch (tlsProvider.toLowerCase(Locale.ROOT)) {
            case "sunjsse" -> bundle.createSslContext();
            case "bcjsse" -> bcjsseContext(bundle.getStores().getTrustStore());
            default -> throw new IllegalArgumentException(
                    "lab.upstream.tls-provider must be 'sunjsse' or 'bcjsse', not '" + tlsProvider + "'");
        };
        return HttpClient.newBuilder()
                .sslContext(sslContext)
                .connectTimeout(properties.connectTimeout())
                .version(HttpClient.Version.HTTP_1_1)
                .followRedirects(HttpClient.Redirect.NEVER)
                .build();
    }

    static SSLContext bcjsseContext(KeyStore trustStore) throws GeneralSecurityException {
        if (trustStore == null) {
            throw new IllegalStateException("BCJSSE upstream client requires the SSL bundle's truststore");
        }
        BouncyCastleJsseProvider provider = new BouncyCastleJsseProvider(new BouncyCastleProvider());
        TrustManagerFactory trustManagers = TrustManagerFactory.getInstance("PKIX", provider);
        trustManagers.init(trustStore);
        SSLContext context = SSLContext.getInstance("TLS", provider);
        context.init(null, trustManagers.getTrustManagers(), null);
        return context;
    }
}
