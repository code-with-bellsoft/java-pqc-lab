package com.example.pqclab;

import java.util.Map;

import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.RestController;

/** Target for verifying incoming HTTPS connections. */
@RestController
class HelloController {

    @GetMapping("/api/hello")
    Map<String, String> hello() {
        return Map.of("message", "Hello from Java PQC Lab");
    }
}
