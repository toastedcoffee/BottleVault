// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.migration

import com.bottlevault.support.AbstractPostgresIntegrationTest
import java.sql.DriverManager
import java.util.concurrent.atomic.AtomicInteger

/**
 * [CatalogVisibilityMigrationContract] on PostgreSQL 16, in the suite's shared container. Each
 * test creates a database of its own there, so no other test class's data is touched.
 */
class CatalogVisibilityMigrationPostgresTest : AbstractPostgresIntegrationTest(), CatalogVisibilityMigrationContract {

    override fun freshDatabase(): CatalogVisibilityMigrationContract.Db {
        val container = postgres
        val name = "visibility_migration_${counter.incrementAndGet()}"
        DriverManager.getConnection(container.jdbcUrl, container.username, container.password).use { c ->
            c.createStatement().use { it.executeUpdate("CREATE DATABASE $name") }
        }
        return CatalogVisibilityMigrationContract.Db(
            url = "jdbc:postgresql://${container.host}:${container.getMappedPort(5432)}/$name",
            user = container.username,
            password = container.password,
        )
    }

    private companion object {
        val counter = AtomicInteger()
    }
}
