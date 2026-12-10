package com.example.pqclab.upstream;

import static org.mockito.BDDMockito.given;
import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.get;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import java.util.Set;

import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.webmvc.test.autoconfigure.WebMvcTest;
import org.springframework.test.context.bean.override.mockito.MockitoBean;
import org.springframework.test.web.servlet.MockMvc;

import com.example.pqclab.upstream.UpstreamResult.FailureCategory;

/** HTTP mapping of upstream outcomes. The service is mocked; no TLS happens here. */
@WebMvcTest(controllers = UpstreamController.class)
class UpstreamControllerTest {

    @Autowired
    MockMvc mvc;

    @MockitoBean
    UpstreamService service;

    @Test
    void successIs200WithTlsSessionFacts() throws Exception {
        given(service.call("compatible")).willReturn(
                UpstreamResult.success("compatible", "https://upstream-compatible:8443/", 200, "TLSv1.3", "TLS_AES_256_GCM_SHA384"));

        mvc.perform(get("/api/upstream").param("target", "compatible"))
                .andExpect(status().isOk())
                .andExpect(jsonPath("$.success").value(true))
                .andExpect(jsonPath("$.httpStatus").value(200))
                .andExpect(jsonPath("$.tlsProtocol").value("TLSv1.3"))
                .andExpect(jsonPath("$.tlsCipherSuite").value("TLS_AES_256_GCM_SHA384"));
    }

    @Test
    void handshakeFailureIs502WithoutStackTrace() throws Exception {
        given(service.call("hybrid-only")).willReturn(UpstreamResult.failure("hybrid-only",
                "https://upstream-hybrid-only:8443/", FailureCategory.TLS_HANDSHAKE_FAILED,
                "SSLHandshakeException: Received fatal alert: handshake_failure"));

        mvc.perform(get("/api/upstream").param("target", "hybrid-only"))
                .andExpect(status().isBadGateway())
                .andExpect(jsonPath("$.success").value(false))
                .andExpect(jsonPath("$.failure").value("TLS_HANDSHAKE_FAILED"))
                .andExpect(jsonPath("$.trace").doesNotExist())
                .andExpect(jsonPath("$.stackTrace").doesNotExist());
    }

    @Test
    void timeoutIs504() throws Exception {
        given(service.call("compatible")).willReturn(UpstreamResult.failure("compatible",
                "https://upstream-compatible:8443/", FailureCategory.TIMEOUT, "HttpTimeoutException: request timed out"));

        mvc.perform(get("/api/upstream").param("target", "compatible"))
                .andExpect(status().isGatewayTimeout());
    }

    @Test
    void unknownTargetIs400AndListsAllowedTargets() throws Exception {
        given(service.call("https://example.org/"))
                .willThrow(new UnknownUpstreamTargetException(Set.of("compatible", "hybrid-only")));

        mvc.perform(get("/api/upstream").param("target", "https://example.org/"))
                .andExpect(status().isBadRequest())
                .andExpect(jsonPath("$.error").value("UNKNOWN_TARGET"))
                .andExpect(jsonPath("$.allowedTargets.length()").value(2));
    }

    @Test
    void missingTargetIs400() throws Exception {
        mvc.perform(get("/api/upstream")).andExpect(status().isBadRequest());
    }
}
