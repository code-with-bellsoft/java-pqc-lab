package com.example.pqclab.upstream;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Minimal TCP peer for testing failure handling. It does NOT implement TLS and
 * says nothing about cryptographic interoperability, which is verified with
 * the Docker Compose environment and the independent OpenSSL client.
 */
final class FakePeer implements AutoCloseable {

    enum Behaviour {
        /** Read the ClientHello, answer with a TLS fatal alert "handshake_failure" (40), close. */
        HANDSHAKE_FAILURE_ALERT,
        /** Accept the connection and never answer. */
        SILENT
    }

    // TLS record: type=alert(21), version=TLS1.2, length=2, level=fatal(2), description=handshake_failure(40)
    private static final byte[] HANDSHAKE_FAILURE = {0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28};

    private final ServerSocket serverSocket;
    private final AtomicInteger connections = new AtomicInteger();
    private final Thread acceptor;

    FakePeer(Behaviour behaviour) throws IOException {
        this.serverSocket = new ServerSocket(0, 50, InetAddress.getLoopbackAddress());
        this.acceptor = Thread.ofVirtual().start(() -> acceptLoop(behaviour));
    }

    int port() {
        return serverSocket.getLocalPort();
    }

    int connections() {
        return connections.get();
    }

    private void acceptLoop(Behaviour behaviour) {
        while (!serverSocket.isClosed()) {
            try {
                Socket socket = serverSocket.accept();
                connections.incrementAndGet();
                Thread.ofVirtual().start(() -> handle(socket, behaviour));
            }
            catch (IOException ex) {
                return;
            }
        }
    }

    private static void handle(Socket socket, Behaviour behaviour) {
        try (socket) {
            InputStream in = socket.getInputStream();
            byte[] buffer = new byte[16 * 1024];
            if (in.read(buffer) < 0) {
                return;
            }
            if (behaviour == Behaviour.HANDSHAKE_FAILURE_ALERT) {
                OutputStream out = socket.getOutputStream();
                out.write(HANDSHAKE_FAILURE);
                out.flush();
            }
            else {
                // Silent: wait until the client gives up.
                while (in.read(buffer) >= 0) {
                    // discard
                }
            }
        }
        catch (IOException ignored) {
            // client went away
        }
    }

    @Override
    public void close() throws IOException {
        serverSocket.close();
        acceptor.interrupt();
    }
}
