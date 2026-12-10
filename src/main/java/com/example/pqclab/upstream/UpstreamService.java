package com.example.pqclab.upstream;

import java.io.IOException;
import java.net.ConnectException;
import java.net.URI;
import java.net.UnknownHostException;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.net.http.HttpTimeoutException;
import java.nio.channels.UnresolvedAddressException;
import java.security.cert.CertPathBuilderException;
import java.security.cert.CertPathValidatorException;
import java.security.cert.CertificateException;
import java.util.Set;
import java.util.TreeSet;

import javax.net.ssl.SSLException;
import javax.net.ssl.SSLPeerUnverifiedException;
import javax.net.ssl.SSLSession;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;

import com.example.pqclab.upstream.UpstreamResult.FailureCategory;

/** Calls one of the predefined upstream targets with the standard Java HTTP Client. */
@Service
public class UpstreamService {

    private static final Logger log = LoggerFactory.getLogger(UpstreamService.class);

    private final UpstreamProperties properties;
    private final HttpClient httpClient;

    public UpstreamService(UpstreamProperties properties, HttpClient upstreamHttpClient) {
        this.properties = properties;
        this.httpClient = upstreamHttpClient;
    }

    public Set<String> targetNames() {
        return new TreeSet<>(properties.targets().keySet());
    }

    public UpstreamResult call(String target) {
        URI uri = target == null ? null : properties.targets().get(target);
        if (uri == null) {
            throw new UnknownUpstreamTargetException(targetNames());
        }
        HttpRequest request = HttpRequest.newBuilder(uri)
                .timeout(properties.requestTimeout())
                .GET()
                .build();
        try {
            HttpResponse<Void> response = httpClient.send(request, HttpResponse.BodyHandlers.discarding());
            String protocol = response.sslSession().map(SSLSession::getProtocol).orElse(null);
            String cipherSuite = response.sslSession().map(SSLSession::getCipherSuite).orElse(null);
            log.info("Upstream '{}' ({}) responded with HTTP {} over {} / {}",
                    target, uri, response.statusCode(), protocol, cipherSuite);
            return UpstreamResult.success(target, uri.toString(), response.statusCode(), protocol, cipherSuite);
        }
        catch (IOException ex) {
            FailureCategory category = classify(ex);
            Throwable root = rootCause(ex);
            log.warn("Upstream '{}' ({}) failed: category={}, exception={}, message={}, rootCause={}: {}",
                    target, uri, category, ex.getClass().getName(), ex.getMessage(),
                    root.getClass().getName(), root.getMessage());
            log.debug("Upstream '{}' failure details", target, ex);
            return UpstreamResult.failure(target, uri.toString(), category, concise(ex));
        }
        catch (InterruptedException ex) {
            Thread.currentThread().interrupt();
            log.warn("Upstream '{}' ({}) call interrupted", target, uri);
            return UpstreamResult.failure(target, uri.toString(), FailureCategory.IO_ERROR, "interrupted");
        }
    }

    /**
     * Maps an HttpClient exception to a category. Certificate problems are kept
     * apart from other handshake failures so that a broken PKI setup is never
     * mistaken for missing key exchange support.
     */
    static FailureCategory classify(Throwable ex) {
        if (hasCause(ex, HttpTimeoutException.class)) {
            return FailureCategory.TIMEOUT;
        }
        if (hasCause(ex, UnresolvedAddressException.class) || hasCause(ex, UnknownHostException.class)) {
            return FailureCategory.UNKNOWN_HOST;
        }
        if (hasCause(ex, CertificateException.class) || hasCause(ex, CertPathValidatorException.class)
                || hasCause(ex, CertPathBuilderException.class) || hasCause(ex, SSLPeerUnverifiedException.class)) {
            return FailureCategory.TLS_CERTIFICATE_REJECTED;
        }
        if (hasCause(ex, SSLException.class)) {
            return FailureCategory.TLS_HANDSHAKE_FAILED;
        }
        if (hasCause(ex, ConnectException.class)) {
            return FailureCategory.CONNECTION_REFUSED;
        }
        return FailureCategory.IO_ERROR;
    }

    private static boolean hasCause(Throwable ex, Class<? extends Throwable> type) {
        for (Throwable t = ex; t != null; t = t.getCause() == t ? null : t.getCause()) {
            if (type.isInstance(t)) {
                return true;
            }
        }
        return false;
    }

    private static Throwable rootCause(Throwable ex) {
        Throwable t = ex;
        while (t.getCause() != null && t.getCause() != t) {
            t = t.getCause();
        }
        return t;
    }

    /** Short client-facing description (exception type and message), never a stack trace. */
    private static String concise(Throwable ex) {
        Throwable t = ex;
        // Prefer the TLS exception in the chain, e.g. "Received fatal alert: handshake_failure".
        for (Throwable c = ex; c != null; c = c.getCause() == c ? null : c.getCause()) {
            if (c instanceof SSLException) {
                t = c;
                break;
            }
        }
        String message = t.getMessage() == null ? "" : t.getMessage();
        if (message.length() > 200) {
            message = message.substring(0, 200) + "...";
        }
        return t.getClass().getSimpleName() + (message.isEmpty() ? "" : ": " + message);
    }
}
