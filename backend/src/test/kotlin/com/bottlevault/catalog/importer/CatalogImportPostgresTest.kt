// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import com.bottlevault.support.AbstractPostgresIntegrationTest
import java.sql.DriverManager
import java.util.concurrent.atomic.AtomicInteger

/**
 * [CatalogImportContract] against PostgreSQL 16, in the suite's shared container. Each test
 * creates a database of its own there, so the other test classes' data is never touched.
 */
class CatalogImportPostgresTest : AbstractPostgresIntegrationTest(), CatalogImportContract {

    override fun freshDatabase(): CatalogImportContract.Db {
        val container = postgres
        val name = "catalog_import_${counter.incrementAndGet()}"
        DriverManager.getConnection(container.jdbcUrl, container.username, container.password).use { c ->
            c.createStatement().use { it.executeUpdate("CREATE DATABASE $name") }
        }
        val url = "jdbc:postgresql://${container.host}:${container.getMappedPort(5432)}/$name"
        return CatalogImportContract.Db(
            url = url,
            user = container.username,
            password = container.password,
            overrides = mapOf(
                "spring.datasource.url" to url,
                "spring.datasource.username" to container.username,
                "spring.datasource.password" to container.password,
            ),
        )
    }

    private companion object {
        val counter = AtomicInteger()
    }
}
