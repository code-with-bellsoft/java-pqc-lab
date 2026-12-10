package com.example.pqclab.tls;

import org.apache.catalina.connector.Connector;
import org.apache.tomcat.util.net.SSLHostConfig;
import org.apache.tomcat.util.net.openssl.OpenSSLImplementation;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.tomcat.TomcatWebServerFactory;
import org.springframework.boot.web.server.WebServerFactoryCustomizer;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

/**
 * Experiment 02, Stage B only: inbound TLS through Tomcat Native (OpenSSL)
 * instead of JSSE. Active only with {@code lab.tomcat.tls-implementation=openssl};
 * without it the baseline JSSE connector is unchanged.
 *
 * <p>The existing NIO HTTPS connector, keystore, TLS 1.3 setting and
 * {@code server.ssl.*} configuration stay as they are. This only
 * <ul>
 *   <li>enables APR initialisation ({@code AprLifecycleListener}), which loads
 *       libtcnative and initialises OpenSSL,</li>
 *   <li>selects Tomcat's {@link OpenSSLImplementation} for the connector, and</li>
 *   <li>sets the TLS host's key exchange groups. Tomcat passes them to
 *       OpenSSL's groups command.</li>
 * </ul>
 * Outbound {@code java.net.http.HttpClient} is not affected (SunJSSE).
 */
@Configuration(proxyBeanMethods = false)
@ConditionalOnProperty(name = "lab.tomcat.tls-implementation", havingValue = "openssl")
public class OpenSslTomcatConfiguration {

    static final String GROUPS = "X25519MLKEM768,x25519";

    @Bean
    WebServerFactoryCustomizer<TomcatWebServerFactory> openSslTomcatConnector() {
        return factory -> {
            factory.setUseApr(true);
            // Connector customizers run after Boot has applied server.ssl.* to
            // the connector and before the connector is initialised.
            factory.addConnectorCustomizers(OpenSslTomcatConfiguration::useOpenSsl);
        };
    }

    static void useOpenSsl(Connector connector) {
        SSLHostConfig[] hosts = connector.findSslHostConfigs();
        if (hosts.length == 0) {
            return; // not the HTTPS connector
        }
        connector.setProperty("sslImplementationName", OpenSSLImplementation.class.getName());
        for (SSLHostConfig host : hosts) {
            host.setGroups(GROUPS);
        }
    }
}
