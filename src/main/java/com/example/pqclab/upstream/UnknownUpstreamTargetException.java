package com.example.pqclab.upstream;

import java.util.Set;

public class UnknownUpstreamTargetException extends RuntimeException {

    private final Set<String> allowedTargets;

    UnknownUpstreamTargetException(Set<String> allowedTargets) {
        super("Unknown upstream target");
        this.allowedTargets = allowedTargets;
    }

    public Set<String> allowedTargets() {
        return allowedTargets;
    }
}
