package com.example.pqclab;

import org.springframework.boot.SpringApplication;
import org.springframework.boot.autoconfigure.SpringBootApplication;
import org.springframework.boot.context.properties.ConfigurationPropertiesScan;

@SpringBootApplication
@ConfigurationPropertiesScan
public class PqcLabApplication {

    public static void main(String[] args) {
        SpringApplication.run(PqcLabApplication.class, args);
    }
}
