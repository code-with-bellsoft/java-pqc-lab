package com.example.pqclab.upstream;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.io.InputStream;
import java.net.http.HttpClient;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.KeyStore;
import java.security.Security;
import java.time.Duration;
import java.util.Map;

import javax.net.ssl.SSLContext;

import org.junit.jupiter.api.Test;
import org.springframework.boot.ssl.SslBundle;
import org.springframework.boot.ssl.SslBundles;
import org.springframework.boot.ssl.SslStoreBundle;

class UpstreamClientConfigurationTest {

    private final UpstreamProperties properties =
            new UpstreamProperties(Map.of(), "lab-upstream", Duration.ofSeconds(3), Duration.ofSeconds(5));

    private static KeyStore jdkTrustStore() throws Exception {
        KeyStore store = KeyStore.getInstance("PKCS12");
        try (InputStream in = Files.newInputStream(Path.of(System.getProperty("java.home"), "lib", "security", "cacerts"))) {
            store.load(in, "changeit".toCharArray());
        }
        return store;
    }

    private static SslBundles bundles(KeyStore trustStore) {
        SslBundle bundle = SslBundle.of(SslStoreBundle.of(null, null, trustStore));
        return new SslBundles() {
            @Override
            public SslBundle getBundle(String name) {
                return bundle;
            }

            @Override
            public void addBundleUpdateHandler(String name, java.util.function.Consumer<SslBundle> handler) {
            }

            @Override
            public void addBundleRegisterHandler(java.util.function.BiConsumer<String, SslBundle> handler) {
            }

            @Override
            public java.util.List<String> getBundleNames() {
                return java.util.List.of(name());
            }

            private String name() {
                return "lab-upstream";
            }
        };
    }

    @Test
    void sunjsseIsTheDefaultPath() throws Exception {
        HttpClient client = new UpstreamClientConfiguration().upstreamHttpClient(properties, bundles(jdkTrustStore()), "sunjsse");

        assertThat(client.sslContext().getProvider().getName()).isEqualTo("SunJSSE");
    }

    @Test
    void bcjsseIsScopedToTheUpstreamClient() throws Exception {
        HttpClient client = new UpstreamClientConfiguration().upstreamHttpClient(properties, bundles(jdkTrustStore()), "bcjsse");

        assertThat(client.sslContext().getProvider().getName()).isEqualTo("BCJSSE");
        assertThat(client.version()).isEqualTo(HttpClient.Version.HTTP_1_1);
        assertThat(client.followRedirects()).isEqualTo(HttpClient.Redirect.NEVER);
        // Not registered JVM-wide; the default context (used by nothing else here) stays SunJSSE.
        assertThat(Security.getProvider("BCJSSE")).isNull();
        assertThat(Security.getProvider("BC")).isNull();
        assertThat(SSLContext.getDefault().getProvider().getName()).isEqualTo("SunJSSE");
    }

    @Test
    void unknownProviderOrMissingTrustStoreFailsStartup() throws Exception {
        UpstreamClientConfiguration configuration = new UpstreamClientConfiguration();
        assertThatThrownBy(() -> configuration.upstreamHttpClient(properties, bundles(jdkTrustStore()), "other"))
                .isInstanceOf(IllegalArgumentException.class);
        assertThatThrownBy(() -> UpstreamClientConfiguration.bcjsseContext(null))
                .isInstanceOf(IllegalStateException.class);
    }
}
