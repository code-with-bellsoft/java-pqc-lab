package com.example.pqclab.crypto;

import java.security.KeyPairGenerator;
import java.security.NoSuchAlgorithmException;
import java.security.Provider;
import java.security.Signature;

import javax.crypto.KeyAgreement;

/**
 * Resolves the JCA provider for an algorithm, throwing
 * {@link NoSuchAlgorithmException} when the runtime lacks it. Kept as an
 * interface so tests can simulate an algorithm that is not available.
 */
@FunctionalInterface
public interface AlgorithmLookup {

    Provider provider(String serviceType, String algorithm) throws NoSuchAlgorithmException;

    /** Standard JCA lookups ({@code getInstance}) against the installed providers. */
    static AlgorithmLookup jca() {
        return (serviceType, algorithm) -> switch (serviceType) {
            case "KeyPairGenerator" -> KeyPairGenerator.getInstance(algorithm).getProvider();
            case "Signature" -> Signature.getInstance(algorithm).getProvider();
            case "KeyAgreement" -> KeyAgreement.getInstance(algorithm).getProvider();
            default -> throw new IllegalArgumentException("Unsupported service type: " + serviceType);
        };
    }
}
