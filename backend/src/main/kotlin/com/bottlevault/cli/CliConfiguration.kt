// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.cli

import com.bottlevault.brand.Brand
import com.bottlevault.catalog.importer.CatalogImportCommand
import com.bottlevault.product.Product
import org.springframework.boot.SpringBootConfiguration
import org.springframework.boot.autoconfigure.EnableAutoConfiguration
import org.springframework.boot.flyway.autoconfigure.FlywayConfigurationCustomizer
import org.springframework.boot.flyway.autoconfigure.FlywayMigrationStrategy
import org.springframework.boot.persistence.autoconfigure.EntityScan
import org.springframework.context.annotation.Bean
import org.springframework.context.annotation.ComponentScan

/**
 * The Spring context of a CLI command: a database connection, JPA for the catalog entities,
 * and nothing else. It is not [com.bottlevault.BottleVaultApplication]'s context: no web
 * server, no security, no scheduled jobs, no outbound clients, and no JWT secret needed.
 *
 * Component scanning covers only this package and the commands' own packages, so a new
 * command adds its package here.
 */
@SpringBootConfiguration
@EnableAutoConfiguration
@EntityScan(basePackageClasses = [Brand::class, Product::class])
@ComponentScan(basePackageClasses = [CliConfiguration::class, CatalogImportCommand::class])
class CliConfiguration {

    /**
     * The schema guard. Boot's Flyway start-up hands Flyway to this strategy instead of
     * migrating, so a command can never change the schema: the database must already be at
     * exactly this image's migrations, which the running API applies on its own start-up.
     */
    @Bean
    fun validateOnlyMigrationStrategy() = FlywayMigrationStrategy { flyway -> flyway.validate() }

    /**
     * Flyway ignores applied migrations it does not know (`*:future`) by default. Here a
     * database migrated by a newer image is refused too: this image's code does not know
     * that schema, and writing to it is not safe.
     */
    @Bean
    fun refuseUnknownMigrations() = FlywayConfigurationCustomizer { config ->
        config.ignoreMigrationPatterns(*emptyArray<String>())
    }
}
