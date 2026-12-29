// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth.migration

import org.flywaydb.core.Flyway
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.sql.Connection
import java.sql.DriverManager
import java.sql.SQLException
import java.time.OffsetDateTime
import java.time.ZoneOffset
import java.util.UUID

/**
 * V15 (terms acceptance), written once and run on both engines the app supports. Each
 * test migrates a fresh database to V14, adds accounts, then applies the rest on top.
 */
interface TermsMigrationContract {

    data class Db(val url: String, val user: String, val password: String)

    fun freshDatabase(): Db

    private fun connect(db: Db): Connection = DriverManager.getConnection(db.url, db.user, db.password)

    private fun migrate(db: Db, target: String? = null) {
        Flyway.configure()
            .dataSource(db.url, db.user, db.password)
            .locations("classpath:db/migration")
            .apply { if (target != null) target(target) }
            .load()
            .migrate()
    }

    private fun exec(c: Connection, sql: String, vararg args: Any?): Int =
        c.prepareStatement(sql).use { ps ->
            args.forEachIndexed { i, v -> ps.setObject(i + 1, v) }
            ps.executeUpdate()
        }

    private fun accounts(db: Db): List<List<Any?>> = connect(db).use { c ->
        c.createStatement().use { st ->
            st.executeQuery("SELECT email, password_hash, terms_version, terms_accepted_at FROM users ORDER BY email").use { rs ->
                buildList { while (rs.next()) add((1..4).map { rs.getObject(it) }) }
            }
        }
    }

    private fun migratedWithAccounts(): Db {
        val db = freshDatabase()
        migrate(db, "14")
        connect(db).use { c ->
            for (email in listOf("a@example.com", "b@example.com")) {
                exec(c, "INSERT INTO users (id, email, password_hash) VALUES (?, ?, 'hash')", UUID.randomUUID(), email)
            }
        }
        migrate(db)
        return db
    }

    @Test
    fun `existing accounts survive and have accepted nothing`() {
        assertEquals(
            listOf(listOf("a@example.com", "hash", null, null), listOf("b@example.com", "hash", null, null)),
            accounts(migratedWithAccounts()),
        )
    }

    @Test
    fun `a version is never stored without its time, nor a time without its version`() {
        val db = migratedWithAccounts()
        val now = OffsetDateTime.now(ZoneOffset.UTC)
        connect(db).use { c ->
            assertThrows<SQLException> { exec(c, "UPDATE users SET terms_version = 'v1'") }
            assertThrows<SQLException> { exec(c, "UPDATE users SET terms_accepted_at = ?", now) }
            assertEquals(2, exec(c, "UPDATE users SET terms_version = 'v1', terms_accepted_at = ?", now))
            assertEquals(2, exec(c, "UPDATE users SET terms_version = NULL, terms_accepted_at = NULL"))
        }
    }
}
