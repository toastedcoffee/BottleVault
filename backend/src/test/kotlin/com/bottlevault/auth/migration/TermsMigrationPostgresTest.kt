// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth.migration

import com.bottlevault.support.AbstractPostgresIntegrationTest
import java.sql.DriverManager
import java.util.concurrent.atomic.AtomicInteger

/** [TermsMigrationContract] on PostgreSQL 16, each test in a database of its own. */
class TermsMigrationPostgresTest : AbstractPostgresIntegrationTest(), TermsMigrationContract {

    override fun freshDatabase(): TermsMigrationContract.Db {
        val container = postgres
        val name = "terms_migration_${counter.incrementAndGet()}"
        DriverManager.getConnection(container.jdbcUrl, container.username, container.password).use { c ->
            c.createStatement().use { it.executeUpdate("CREATE DATABASE $name") }
        }
        return TermsMigrationContract.Db(
            url = "jdbc:postgresql://${container.host}:${container.getMappedPort(5432)}/$name",
            user = container.username,
            password = container.password,
        )
    }

    private companion object {
        val counter = AtomicInteger()
    }
}
