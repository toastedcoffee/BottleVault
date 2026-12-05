// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.cli

import com.bottlevault.catalog.importer.CatalogImporter
import jakarta.persistence.EntityManagerFactory
import org.flywaydb.core.Flyway
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.springframework.beans.factory.annotation.Autowired
import org.springframework.boot.flyway.autoconfigure.FlywayMigrationStrategy
import org.springframework.boot.test.context.SpringBootTest
import org.springframework.context.ApplicationContext
import org.springframework.test.context.ActiveProfiles

/**
 * The CLI's validate-only Flyway strategy and its narrow entity scan live under
 * `com.bottlevault`, which the API's own component scan covers. None of it may reach the
 * API's context: there the strategy would stop every deploy from migrating.
 *
 * Runs on the dev profile's in-memory H2, so it needs no Docker.
 */
@SpringBootTest(properties = ["spring.datasource.url=jdbc:h2:mem:cli_isolation;MODE=PostgreSQL;DB_CLOSE_DELAY=-1"])
@ActiveProfiles("dev")
class CliIsolationTest {

    @Autowired
    lateinit var context: ApplicationContext

    @Autowired
    lateinit var flyway: Flyway

    @Autowired
    lateinit var entityManagerFactory: EntityManagerFactory

    @Test
    fun `the API context migrates and holds none of the CLI's beans`() {
        assertEquals(0, flyway.info().pending().size)
        assertTrue(context.getBeansOfType(FlywayMigrationStrategy::class.java).isEmpty())
        assertTrue(context.getBeansOfType(CliCommand::class.java).isEmpty())
        assertTrue(context.getBeanNamesForType(CliConfiguration::class.java).isEmpty())
        assertTrue(context.getBeanNamesForType(CatalogImporter::class.java).isEmpty())
        // The CLI's customizer empties these, so Flyway refuses a database ahead of the image.
        // The API keeps Flyway's default (`*:future`).
        assertTrue(flyway.configuration.ignoreMigrationPatterns.isNotEmpty())
        assertTrue(entityManagerFactory.metamodel.entities.size > 2, "the API must keep every entity")
    }
}
