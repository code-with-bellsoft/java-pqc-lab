package com.example.pqclab.crypto;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

import javax.net.ssl.SSLEngine;
import javax.net.ssl.SSLParameters;

import org.apache.catalina.connector.Connector;
import org.apache.coyote.AbstractProtocol;
import org.apache.tomcat.util.net.SSLContext;
import org.apache.tomcat.util.net.SSLHostConfig;
import org.apache.tomcat.util.net.SSLHostConfigCertificate;
import org.springframework.boot.tomcat.TomcatWebServer;
import org.springframework.boot.web.server.WebServer;
import org.springframework.boot.web.server.context.WebServerInitializedEvent;
import org.springframework.context.ApplicationListener;
import org.springframework.stereotype.Component;

/**
 * Captures the key exchange group policy of the inbound (Tomcat) TLS listener.
 *
 * <p>The named groups are read from an {@link SSLEngine} created in server mode
 * from the {@link SSLContext} that Tomcat itself initialised for the connector,
 * not from {@code SSLContext.getDefault()}. Tomcat 11 overrides the JSSE named
 * groups of its engines only when the {@code groups} attribute of the
 * {@link SSLHostConfig} is set; that attribute is reported as well, and when it
 * is set the engine groups are flagged as not authoritative.
 */
@Component
public class InboundTlsPolicy implements ApplicationListener<WebServerInitializedEvent> {

    /** One TLS host configuration of one connector. */
    public record Listener(String connector, String hostName, String tomcatGroupsAttribute,
            List<String> protocols, List<String> namedGroups, boolean namedGroupsAuthoritative) {
    }

    private volatile List<Listener> listeners = List.of();
    private volatile String status = "web server not initialised";

    @Override
    public void onApplicationEvent(WebServerInitializedEvent event) {
        inspect(event.getWebServer());
    }

    void inspect(WebServer webServer) {
        if (!(webServer instanceof TomcatWebServer tomcat)) {
            listeners = List.of();
            status = "not an embedded Tomcat server: " + (webServer == null ? "null" : webServer.getClass().getName());
            return;
        }
        List<Listener> found = new ArrayList<>();
        List<String> problems = new ArrayList<>();
        for (Connector connector : tomcat.getTomcat().getService().findConnectors()) {
            // AbstractProtocol.getName() is ObjectName-quoted, e.g. "\"https-jsse-nio-8443\"".
            String name = connector.getProtocolHandler() instanceof AbstractProtocol<?> protocol
                    ? protocol.getName().replace("\"", "") : connector.toString();
            for (SSLHostConfig host : connector.findSslHostConfigs()) {
                for (SSLHostConfigCertificate certificate : host.getCertificates()) {
                    SSLContext context = certificate.getSslContext();
                    if (context == null) {
                        problems.add(name + "/" + host.getHostName() + ": no SSLContext");
                        continue;
                    }
                    // Mirror what Tomcat's endpoint applies to every engine it creates.
                    SSLEngine engine = context.createSSLEngine();
                    engine.setEnabledProtocols(host.getEnabledProtocols());
                    engine.setEnabledCipherSuites(host.getEnabledCiphers());
                    found.add(fromEngine(name, host.getHostName(), host.getGroups(), engine));
                }
            }
        }
        listeners = List.copyOf(found);
        status = found.isEmpty() ? "no TLS listener found" + (problems.isEmpty() ? "" : " " + problems) : "ok";
    }

    static Listener fromEngine(String connector, String hostName, String tomcatGroupsAttribute, SSLEngine engine) {
        engine.setUseClientMode(false);
        SSLParameters parameters = engine.getSSLParameters();
        String[] groups = parameters.getNamedGroups();
        return new Listener(connector, hostName, tomcatGroupsAttribute,
                List.of(engine.getEnabledProtocols()),
                groups == null ? List.of() : List.of(groups),
                tomcatGroupsAttribute == null);
    }

    public Map<String, Object> report() {
        Map<String, Object> report = new LinkedHashMap<>();
        report.put("status", status);
        report.put("listeners", listeners);
        report.put("note", "namedGroups come from an SSLEngine created in server mode from the SSLContext Tomcat "
                + "initialised for the connector. They are authoritative only while Tomcat's SSLHostConfig "
                + "'groups' attribute is unset (Tomcat then leaves the JSSE defaults in place).");
        return report;
    }
}
