package com.example.pqclab;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.content;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.test.context.ActiveProfiles;
import org.springframework.test.web.servlet.MockMvc;

/** Full application context (mock servlet environment, no real TLS listener). */
@SpringBootTest
@AutoConfigureMockMvc
@ActiveProfiles("test")
class PqcLabApplicationTest {

    @Autowired
    MockMvc mvc;

    @Test
    void helloEndpoint() throws Exception {
        mvc.perform(get("/api/hello"))
                .andExpect(status().isOk())
                .andExpect(content().json("{\"message\":\"Hello from Java PQC Lab\"}", true));
    }

    @Test
    void unknownUpstreamTargetIsRejectedWithoutCallingAnything() throws Exception {
        mvc.perform(get("/api/upstream").param("target", "localhost:22"))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("UNKNOWN_TARGET"))
                .andExpect(jsonPath("$.allowedTargets[0]").value("compatible"))
                .andExpect(jsonPath("$.allowedTargets[1]").value("hybrid-only"));
    }

    @Test
    void cryptoDiagnosticsEndpointIsMarkedLabOnly() throws Exception {
        mvc.perform(get("/api/crypto"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.warning").value(org.hamcrest.Matchers.startsWith("LAB-ONLY")))
                .andExpect(jsonPath("$.runtime.javaRuntimeVersion").isNotEmpty())
                .andExpect(jsonPath("$.algorithmAvailability['X25519 (KeyAgreement)'].available").value(true))
                .andExpect(jsonPath("$.tlsConfiguration.httpClientSslContextProvider.name").isNotEmpty())
                // Mock servlet environment: no Tomcat listener, so no inbound policy can be claimed.
                .andExpect(jsonPath("$.tlsConfiguration.inboundServer.status").value(org.hamcrest.Matchers.startsWith("web server not initialised")))
                .andExpect(jsonPath("$.tlsConfiguration.inboundServer.listeners").isEmpty())
                .andExpect(jsonPath("$.negotiated.observableHere").value(false));
    }
}
