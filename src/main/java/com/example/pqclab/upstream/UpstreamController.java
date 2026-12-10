package com.example.pqclab.upstream;

import java.util.LinkedHashMap;
import java.util.Map;

import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.ExceptionHandler;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

import com.example.pqclab.upstream.UpstreamResult.FailureCategory;

@RestController
class UpstreamController {

    private final UpstreamService upstreamService;

    UpstreamController(UpstreamService upstreamService) {
        this.upstreamService = upstreamService;
    }

    /** {@code GET /api/upstream?target=compatible|hybrid-only} */
    @GetMapping("/api/upstream")
    ResponseEntity<UpstreamResult> upstream(@RequestParam String target) {
        UpstreamResult result = upstreamService.call(target);
        if (result.success()) {
            return ResponseEntity.ok(result);
        }
        HttpStatus status = (result.failure() == FailureCategory.TIMEOUT)
                ? HttpStatus.GATEWAY_TIMEOUT
                : HttpStatus.BAD_GATEWAY;
        return ResponseEntity.status(status).body(result);
    }

    @ExceptionHandler(UnknownUpstreamTargetException.class)
    ResponseEntity<Map<String, Object>> unknownTarget(UnknownUpstreamTargetException ex) {
        // The rejected value is deliberately not echoed back.
        Map<String, Object> body = new LinkedHashMap<>();
        body.put("error", "UNKNOWN_TARGET");
        body.put("allowedTargets", ex.allowedTargets());
        return ResponseEntity.badRequest().body(body);
    }
}
