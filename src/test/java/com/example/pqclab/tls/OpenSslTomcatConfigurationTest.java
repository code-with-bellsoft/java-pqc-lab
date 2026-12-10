package com.example.pqclab.tls;

import static org.assertj.core.api.Assertions.assertThat;

import org.apache.catalina.connector.Connector;
import org.apache.coyote.http11.AbstractHttp11Protocol;
import org.apache.tomcat.util.net.SSLHostConfig;
import org.apache.tomcat.util.net.openssl.OpenSSLImplementation;
import org.junit.jupiter.api.Test;
import org.springframework.boot.autoconfigure.AutoConfigurations;
import org.springframework.boot.test.context.runner.ApplicationContextRunner;
import org.springframework.boot.web.server.WebServerFactoryCustomizer;

class OpenSslTomcatConfigurationTest {

    private final ApplicationContextRunner runner = new ApplicationContextRunner()
            .withConfiguration(AutoConfigurations.of(OpenSslTomcatConfiguration.class));

    @Test
    void inactiveByDefault() {
        runner.run(context -> assertThat(context).doesNotHaveBean(WebServerFactoryCustomizer.class));
        runner.withPropertyValues("lab.tomcat.tls-implementation=jsse")
                .run(context -> assertThat(context).doesNotHaveBean(WebServerFactoryCustomizer.class));
    }

    @Test
    void activeOnlyWhenOpenSslIsSelected() {
        runner.withPropertyValues("lab.tomcat.tls-implementation=openssl")
                .run(context -> assertThat(context).hasSingleBean(WebServerFactoryCustomizer.class));
    }

    @Test
    void selectsOpenSslImplementationAndHybridGroupsOnTheHttpsConnector() {
        Connector connector = new Connector("org.apache.coyote.http11.Http11NioProtocol");
        SSLHostConfig host = new SSLHostConfig();
        connector.addSslHostConfig(host);

        OpenSslTomcatConfiguration.useOpenSsl(connector);

        AbstractHttp11Protocol<?> protocol = (AbstractHttp11Protocol<?>) connector.getProtocolHandler();
        assertThat(protocol.getSslImplementationName()).isEqualTo(OpenSSLImplementation.class.getName());
        assertThat(host.getGroups()).isEqualTo("X25519MLKEM768,x25519");
    }

    @Test
    void leavesPlainConnectorsAlone() {
        Connector connector = new Connector("org.apache.coyote.http11.Http11NioProtocol");

        OpenSslTomcatConfiguration.useOpenSsl(connector);

        AbstractHttp11Protocol<?> protocol = (AbstractHttp11Protocol<?>) connector.getProtocolHandler();
        assertThat(protocol.getSslImplementationName()).isNull();
    }
}
