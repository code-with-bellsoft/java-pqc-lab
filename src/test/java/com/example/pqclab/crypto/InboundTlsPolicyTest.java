package com.example.pqclab.crypto;

import static org.assertj.core.api.Assertions.assertThat;

import java.util.List;
import java.util.Map;

import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLEngine;

import org.junit.jupiter.api.Test;

class InboundTlsPolicyTest {

    @Test
    void reportsEngineGroupsAsAuthoritativeWhenTomcatGroupsAreUnset() throws Exception {
        SSLContext context = SSLContext.getInstance("TLS");
        context.init(null, null, null);
        SSLEngine engine = context.createSSLEngine();
        String[] expected = context.createSSLEngine().getSSLParameters().getNamedGroups();

        InboundTlsPolicy.Listener listener = InboundTlsPolicy.fromEngine("https-jsse-nio-8443", "_default_", null, engine);

        assertThat(listener.namedGroups()).containsExactly(expected);
        assertThat(listener.namedGroupsAuthoritative()).isTrue();
        assertThat(listener.protocols()).isNotEmpty();
    }

    @Test
    void flagsEngineGroupsWhenTomcatOverridesThem() throws Exception {
        SSLContext context = SSLContext.getInstance("TLS");
        context.init(null, null, null);

        InboundTlsPolicy.Listener listener = InboundTlsPolicy.fromEngine("c", "h", "X25519", context.createSSLEngine());

        assertThat(listener.namedGroupsAuthoritative()).isFalse();
        assertThat(listener.tomcatGroupsAttribute()).isEqualTo("X25519");
    }

    @Test
    @SuppressWarnings("unchecked")
    void reportsNoListenerOutsideEmbeddedTomcat() {
        InboundTlsPolicy policy = new InboundTlsPolicy();
        policy.inspect(null);

        Map<String, Object> report = policy.report();

        assertThat((String) report.get("status")).startsWith("not an embedded Tomcat server");
        assertThat((List<Object>) report.get("listeners")).isEmpty();
    }
}
