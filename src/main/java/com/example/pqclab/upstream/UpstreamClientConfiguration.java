package com.example.pqclab.upstream;

import java.net.http.HttpClient;

import javax.net.ssl.SSLContext;

import org.springframework.boot.ssl.SslBundles;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

/**
 * Outgoing {@link HttpClient} backed by an {@link SSLContext} built from the lab
 * truststore. Only the trust material changes: the JDK's default PKIX
 * certificate validation and HttpClient's HTTPS hostname verification stay on,
 * and the key exchange groups stay at the runtime's defaults.
 */
@Configuration(proxyBeanMethods = false)
class UpstreamClientConfiguration {

    @Bean
    HttpClient upstreamHttpClient(UpstreamProperties properties, SslBundles sslBundles) {
        SSLContext sslContext = sslBundles.getBundle(properties.sslBundle()).createSslContext();
        return HttpClient.newBuilder()
                .sslContext(sslContext)
                .connectTimeout(properties.connectTimeout())
                .version(HttpClient.Version.HTTP_1_1)
                .followRedirects(HttpClient.Redirect.NEVER)
                .build();
    }
}
