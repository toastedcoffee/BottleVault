// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import dev.detekt.gradle.plugin.getSupportedKotlinVersion
import kotlinx.kover.gradle.plugin.dsl.CoverageUnit

// Floors for two libraries that only the build itself uses (neither ships): the
// versions the plugins ask for have published vulnerabilities. Drop a line once
// `./gradlew buildEnvironment` shows that version or a later one without it.
buildscript {
    dependencies {
        constraints {
            // Through the Kover plugin's HTML report
            classpath("org.freemarker:freemarker:2.3.35")
            // Through the Spring Boot plugin
            classpath("org.apache.commons:commons-lang3:3.18.0")
        }
    }
}

plugins {
    id("org.springframework.boot") version "4.2.1"
    id("io.spring.dependency-management") version "1.1.7"
    kotlin("jvm") version "2.4.21"
    kotlin("plugin.spring") version "2.4.21"
    kotlin("plugin.jpa") version "2.4.21"
    // Static analysis. An alpha is acceptable because it never ships: the 1.23
    // line is built for a much older Kotlin. Keep it matched to the Kotlin above.
    id("dev.detekt") version "2.0.0-alpha.7"
    // Coverage of the test suite (also never ships)
    id("org.jetbrains.kotlinx.kover") version "0.9.11"
}

group = "com.bottlevault"
version = "0.1.0"

java {
    toolchain {
        languageVersion = JavaLanguageVersion.of(21)
    }
}

repositories {
    mavenCentral()
}

// The jar has two entry points: the API, and the one-off operator commands
// (com.bottlevault.cli.BottleVaultCliKt, started through PropertiesLauncher, see
// DEPLOY.md §7e). With two `main`s Boot cannot pick one by itself and bootJar fails,
// so name the API's: it is what `java -jar app.jar` and the image's ENTRYPOINT run.
springBoot {
    mainClass = "com.bottlevault.BottleVaultApplicationKt"
}

dependencies {
    // Spring Boot
    implementation("org.springframework.boot:spring-boot-starter-webmvc")
    implementation("org.springframework.boot:spring-boot-starter-data-jpa")
    implementation("org.springframework.boot:spring-boot-starter-security")
    implementation("org.springframework.boot:spring-boot-starter-validation")
    implementation("org.springframework.boot:spring-boot-starter-actuator")
    // Image decoding beyond the JDK's own readers: WebP, and CMYK/YCCK JPEGs (BSD-3-Clause)
    implementation("com.twelvemonkeys.imageio:imageio-jpeg:3.15.3")
    implementation("com.twelvemonkeys.imageio:imageio-webp:3.15.3")
    // EXIF orientation (Apache-2.0; pulls in Adobe xmpcore, BSD-3-Clause)
    implementation("com.drewnoakes:metadata-extractor:2.22.0")
    // Bounded in-memory maps for rate limiting (Apache-2.0; version from the Boot BOM)
    implementation("com.github.ben-manes.caffeine:caffeine")

    // Kotlin
    implementation("tools.jackson.module:jackson-module-kotlin")
    implementation("org.jetbrains.kotlin:kotlin-reflect")

    // Database
    runtimeOnly("org.postgresql:postgresql")
    // Boot 4 extracted DB-migration auto-config into a dedicated module: a bare
    // flyway-core dependency no longer triggers it, so use the starter (brings
    // flyway-core + spring-boot-flyway autoconfigure). Postgres support still needs
    // the flyway-database-postgresql module explicitly on Flyway 12.
    implementation("org.springframework.boot:spring-boot-starter-flyway")
    implementation("org.flywaydb:flyway-database-postgresql")

    // JWT
    implementation("io.jsonwebtoken:jjwt-api:0.13.0")
    runtimeOnly("io.jsonwebtoken:jjwt-impl:0.13.0")
    runtimeOnly("io.jsonwebtoken:jjwt-jackson:0.13.0")

    // OpenAPI documentation
    implementation("org.springdoc:springdoc-openapi-starter-webmvc-ui:3.3.1")

    // Testing
    testImplementation("org.springframework.boot:spring-boot-starter-test")
    // Boot 4 modularized the test starters: spring-boot-starter-test no longer
    // bundles the MockMvc slice (@AutoConfigureMockMvc / @WebMvcTest). Add it explicitly.
    testImplementation("org.springframework.boot:spring-boot-starter-webmvc-test")
    testImplementation("org.springframework.security:spring-security-test")
    testImplementation("org.jetbrains.kotlin:kotlin-test-junit5")
    testRuntimeOnly("org.junit.platform:junit-platform-launcher")

    // Integration tests run Flyway against a real PostgreSQL via Testcontainers,
    // matching the prod engine/version (postgres:16-alpine). Version is managed
    // by the Spring Boot dependency BOM.
    testImplementation("org.testcontainers:testcontainers-postgresql")

    // H2 for local dev without PostgreSQL (application-dev profile only)
    runtimeOnly("com.h2database:h2")
}

detekt {
    // The default rules, adjusted by detekt.yml. The baselines hold the findings
    // that existed when detekt was added, so only new ones fail the build.
    buildUponDefaultConfig = true
    config.setFrom("config/detekt/detekt.yml")
    // detektMain reads baseline-main.xml and detektTest baseline-test.xml.
    baseline = file("config/detekt/baseline.xml")
}

// `detekt`, which `check` also runs, means the two analyses with type information:
// without it many of the default rules are silently skipped.
tasks.named("detekt") {
    dependsOn("detektMain", "detektTest")
    enabled = false
}

// Spring's dependency management would force this project's Kotlin version onto
// detekt's own classpath, and detekt refuses to run on a Kotlin it was not built with.
configurations.matching { it.name == "detekt" }.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "org.jetbrains.kotlin") {
            useVersion(getSupportedKotlinVersion())
        }
    }
}

// Floors, two points under what the full suite measured when they were set. Raise
// them as coverage grows; don't lower them to get a change through.
kover {
    reports {
        verify {
            rule {
                minBound(90, CoverageUnit.LINE)
                minBound(74, CoverageUnit.BRANCH)
            }
        }
    }
}

kotlin {
    compilerOptions {
        freeCompilerArgs.addAll("-Xjsr305=strict")
    }
}

tasks.withType<Test> {
    useJUnitPlatform()

    // Testcontainers locates the Docker daemon via a forked test worker, which
    // does NOT inherit an interactive shell's DOCKER_HOST. On Windows, Docker
    // Desktop's legacy //./pipe/docker_engine is a stub proxy that answers the
    // daemon ping with HTTP 400, so Testcontainers' default npipe probe fails;
    // the real Linux engine lives on //./pipe/dockerDesktopLinuxEngine (the
    // active `desktop-linux` context). Point the worker at it explicitly. On
    // Linux/macOS (incl. CI) the default unix-socket probe works, so leave the
    // environment untouched and let Testcontainers auto-detect.
    if (org.gradle.internal.os.OperatingSystem.current().isWindows
        && System.getenv("DOCKER_HOST") == null
    ) {
        environment("DOCKER_HOST", "npipe:////./pipe/dockerDesktopLinuxEngine")
    }

    // Docker Engine 29 enforces a minimum API version of 1.40, but the
    // docker-java client bundled with Testcontainers defaults to an older
    // version, so the daemon rejects the connection ping with HTTP 400.
    // docker-java reads the target version from the `api.version` system
    // property; pin it to 1.40 — the floor Engine 29 requires and still within
    // range for every daemon back to 19.03, so it doesn't break older Docker.
    // Harmless on engines that already negotiate a compatible version.
    systemProperty("api.version", "1.40")
}
