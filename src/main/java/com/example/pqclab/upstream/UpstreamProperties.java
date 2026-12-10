package com.example.pqclab.upstream;

import java.net.URI;
import java.time.Duration;
import java.util.Map;

import org.springframework.boot.context.properties.ConfigurationProperties;

/**
 * Predefined outbound targets. Only targets listed here can be called; the
 * request parameter selects a name, it never supplies a URL.
 *
 * @param targets        target name to HTTPS URL
 * @param sslBundle      Spring Boot SSL bundle holding the lab truststore
 * @param connectTimeout TCP connect timeout
 * @param requestTimeout upper bound for the whole exchange, including the TLS handshake
 */
@ConfigurationProperties("lab.upstream")
public record UpstreamProperties(
        Map<String, URI> targets,
        String sslBundle,
        Duration connectTimeout,
        Duration requestTimeout) {

    public UpstreamProperties {
        targets = targets == null ? Map.of() : Map.copyOf(targets);
        connectTimeout = connectTimeout == null ? Duration.ofSeconds(3) : connectTimeout;
        requestTimeout = requestTimeout == null ? Duration.ofSeconds(5) : requestTimeout;
        targets.forEach((name, uri) -> {
            if (!"https".equalsIgnoreCase(uri.getScheme())) {
                throw new IllegalArgumentException("Upstream target '" + name + "' must use https: " + uri);
            }
        });
    }
}
