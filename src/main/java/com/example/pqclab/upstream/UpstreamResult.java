package com.example.pqclab.upstream;

/**
 * Outcome of one outbound call.
 *
 * <p>{@code tlsProtocol} and {@code tlsCipherSuite} come from the standard
 * {@link javax.net.ssl.SSLSession}. In TLS 1.3 neither identifies the key
 * exchange group, so they cannot show whether hybrid PQC was negotiated.
 */
public record UpstreamResult(
        String target,
        String url,
        boolean success,
        Integer httpStatus,
        String tlsProtocol,
        String tlsCipherSuite,
        FailureCategory failure,
        String detail,
        String note) {

    static final String KEY_EXCHANGE_NOTE =
            "TLS protocol and cipher suite do not identify the negotiated key exchange group. "
            + "Use -Djavax.net.debug=ssl:handshake or inspect the peer (see README).";

    public enum FailureCategory {
        TLS_HANDSHAKE_FAILED,
        TLS_CERTIFICATE_REJECTED,
        CONNECTION_REFUSED,
        UNKNOWN_HOST,
        TIMEOUT,
        IO_ERROR
    }

    static UpstreamResult success(String target, String url, int status, String protocol, String cipherSuite) {
        return new UpstreamResult(target, url, true, status, protocol, cipherSuite, null, null, KEY_EXCHANGE_NOTE);
    }

    static UpstreamResult failure(String target, String url, FailureCategory category, String detail) {
        return new UpstreamResult(target, url, false, null, null, null, category, detail, KEY_EXCHANGE_NOTE);
    }
}
