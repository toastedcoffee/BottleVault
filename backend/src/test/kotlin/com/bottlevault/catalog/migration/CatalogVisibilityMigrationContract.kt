// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.migration

import org.flywaydb.core.Flyway
import org.junit.jupiter.api.Assertions.assertEquals
import org.junit.jupiter.api.Assertions.assertTrue
import org.junit.jupiter.api.Test
import org.junit.jupiter.api.assertThrows
import java.sql.Connection
import java.sql.DriverManager
import java.sql.SQLException
import java.util.UUID

/**
 * V14 (catalog visibility), written once and run on both engines the app supports: H2 in
 * PostgreSQL mode (the dev profile) and real PostgreSQL 16. Each test migrates a fresh
 * database to V13, fills it the way a live instance looks (seeded and user-created rows,
 * a barcode, two users' bottles), then applies V14 on top.
 */
interface CatalogVisibilityMigrationContract {

    data class Db(val url: String, val user: String, val password: String)

    fun freshDatabase(): Db

    fun connect(db: Db): Connection = DriverManager.getConnection(db.url, db.user, db.password)

    fun migrate(db: Db, target: String? = null) {
        Flyway.configure()
            .dataSource(db.url, db.user, db.password)
            .locations("classpath:db/migration")
            .apply { if (target != null) target(target) }
            .load()
            .migrate()
    }

    /** What a V13 database holds before the upgrade, beyond V2/V3's seed. */
    class Before(val userA: UUID, val userB: UUID, val brandId: UUID, val productId: UUID, val bottleIds: List<UUID>)

    fun prepareV13(db: Db): Before {
        migrate(db, "13")
        val userA = UUID.randomUUID()
        val userB = UUID.randomUUID()
        val brandId = UUID.randomUUID()
        val productId = UUID.randomUUID()
        val bottles = listOf(UUID.randomUUID(), UUID.randomUUID())
        connect(db).use { c ->
            for ((id, email) in listOf(userA to "a@example.com", userB to "b@example.com")) {
                exec(c, "INSERT INTO users (id, email, password_hash) VALUES (?, ?, 'x')", id, email)
            }
            exec(
                c,
                "INSERT INTO brands (id, display_name, normalized_name) VALUES (?, 'Fixture Hollow', 'fixture hollow')",
                brandId,
            )
            exec(
                c,
                """INSERT INTO products (id, brand_id, display_name, normalized_name, barcode, type, is_user_created)
                   VALUES (?, ?, 'Fixture Reserve', 'fixture reserve', '012345678905', 'WHISKEY', TRUE)""",
                productId, brandId,
            )
            exec(c, "INSERT INTO bottles (id, product_id, user_id) VALUES (?, ?, ?)", bottles[0], productId, userA)
            exec(c, "INSERT INTO bottles (id, product_id, user_id) VALUES (?, ?, ?)", bottles[1], productId, userB)
        }
        return Before(userA, userB, brandId, productId, bottles)
    }

    @Test
    fun `existing rows become approved and shared, and bottles survive`() {
        val db = freshDatabase()
        val before = prepareV13(db)
        val brandsBefore = rows(db, "SELECT id, display_name FROM brands ORDER BY id")
        val productsBefore = rows(db, "SELECT id, display_name, barcode FROM products ORDER BY id")

        migrate(db)

        assertEquals(brandsBefore, rows(db, "SELECT id, display_name FROM brands ORDER BY id"))
        assertEquals(productsBefore, rows(db, "SELECT id, display_name, barcode FROM products ORDER BY id"))
        for (table in listOf("brands", "products")) {
            val scoped = rows(db, "SELECT status, owner_scope, created_by FROM $table")
            assertTrue(scoped.size >= 20, "$table should hold the seed and the fixture")
            scoped.forEach {
                assertEquals("APPROVED", it[0], table)
                assertEquals(SHARED, it[1], table)
                assertEquals(null, it[2], table)
            }
        }
        assertEquals(
            before.bottleIds.sorted().map { listOf(it, before.productId) },
            rows(db, "SELECT id, product_id FROM bottles ORDER BY id").map { listOf(it[0], it[1]) }
                .sortedBy { it[0] as UUID },
        )
        // display_name was rebuilt (copy, drop, rename): it must still refuse NULL.
        connect(db).use { c ->
            assertThrows<SQLException> {
                exec(
                    c,
                    "INSERT INTO brands (id, display_name, normalized_name, status, owner_scope) VALUES (?, NULL, 'x', 'APPROVED', ?)",
                    UUID.randomUUID(), SHARED,
                )
            }
        }
    }

    @Test
    fun `the check refuses a pending shared row and an approved private row`() {
        val db = freshDatabase()
        val before = prepareV13(db)
        migrate(db)
        connect(db).use { c ->
            // Control: the same statements with a consistent pair are accepted.
            insertPendingBrand(c, "Good", "good", before.userA)
            insertPendingProduct(c, before.brandId, "good", before.userA, null)
            val cases = listOf(
                "PENDING" to SHARED,
                "REJECTED" to SHARED,
                "APPROVED" to before.userA,
                "UNKNOWN" to before.userA,
            )
            for ((status, scope) in cases) {
                assertThrows<SQLException>("brand $status in $scope") {
                    exec(
                        c,
                        "INSERT INTO brands (id, display_name, normalized_name, status, owner_scope) VALUES (?, 'Bad', 'bad', ?, ?)",
                        UUID.randomUUID(), status, scope,
                    )
                }
                assertThrows<SQLException>("product $status in $scope") {
                    exec(
                        c,
                        """INSERT INTO products (id, brand_id, display_name, normalized_name, type, status, owner_scope)
                           VALUES (?, ?, 'Bad', 'bad', 'GIN', ?, ?)""",
                        UUID.randomUUID(), before.brandId, status, scope,
                    )
                }
            }
        }
    }

    @Test
    fun `two users can hold the same pending name, one user cannot hold it twice`() {
        val db = freshDatabase()
        val before = prepareV13(db)
        migrate(db)
        connect(db).use { c ->
            // Same display name and key as the shared fixture brand, in each user's own scope.
            for (user in listOf(before.userA, before.userB)) {
                insertPendingBrand(c, "Fixture Hollow", "fixture hollow", user)
            }
            assertThrows<SQLException> { insertPendingBrand(c, "FIXTURE HOLLOW", "fixture hollow", before.userA) }
        }
        assertEquals(3, rows(db, "SELECT id FROM brands WHERE display_name = 'Fixture Hollow'").size)
    }

    @Test
    fun `products are unique per brand, key and scope, and the barcode stays global`() {
        val db = freshDatabase()
        val before = prepareV13(db)
        migrate(db)
        connect(db).use { c ->
            for (user in listOf(before.userA, before.userB)) {
                insertPendingProduct(c, before.brandId, "fixture reserve", user, barcode = null)
            }
            assertThrows<SQLException> { insertPendingProduct(c, before.brandId, "fixture reserve", before.userA, null) }
            assertThrows<SQLException> {
                insertPendingProduct(c, before.brandId, "another one", before.userA, barcode = "012345678905")
            }
        }
    }

    @Test
    fun `an insert that names no status or scope is refused`() {
        val db = freshDatabase()
        val before = prepareV13(db)
        migrate(db)
        connect(db).use { c ->
            assertThrows<SQLException> {
                exec(c, "INSERT INTO brands (id, display_name, normalized_name) VALUES (?, 'No Scope', 'no scope')", UUID.randomUUID())
            }
            assertThrows<SQLException> {
                exec(
                    c,
                    "INSERT INTO products (id, brand_id, display_name, normalized_name, type) VALUES (?, ?, 'No Scope', 'no scope', 'GIN')",
                    UUID.randomUUID(), before.brandId,
                )
            }
        }
    }

    @Test
    fun `barcode claims are unique per user and barcode and go with their product`() {
        val db = freshDatabase()
        val before = prepareV13(db)
        migrate(db)
        connect(db).use { c ->
            val privateProduct = insertPendingProduct(c, before.brandId, "claimed one", before.userA, null)
            insertClaim(c, "5000000000001", privateProduct, before.userA)
            insertClaim(c, "5000000000001", privateProduct, before.userB) // another user: allowed
            assertThrows<SQLException> { insertClaim(c, "5000000000001", before.productId, before.userA) }
            assertThrows<SQLException> {
                exec(
                    c,
                    "INSERT INTO barcode_claims (id, barcode, product_id, user_id, status) VALUES (?, '5000000000002', ?, ?, 'APPROVED')",
                    UUID.randomUUID(), privateProduct, before.userA,
                )
            }
            exec(c, "DELETE FROM products WHERE id = ?", privateProduct)
        }
        assertEquals(0, rows(db, "SELECT id FROM barcode_claims").size)
    }

    // ---- helpers ----

    fun insertPendingBrand(c: Connection, display: String, key: String, owner: UUID): UUID =
        UUID.randomUUID().also {
            exec(
                c,
                """INSERT INTO brands (id, display_name, normalized_name, status, owner_scope, created_by)
                   VALUES (?, ?, ?, 'PENDING', ?, ?)""",
                it, display, key, owner, owner,
            )
        }

    fun insertPendingProduct(c: Connection, brandId: UUID, key: String, owner: UUID, barcode: String?): UUID =
        UUID.randomUUID().also {
            exec(
                c,
                """INSERT INTO products (id, brand_id, display_name, normalized_name, barcode, type, status, owner_scope, created_by)
                   VALUES (?, ?, ?, ?, ?, 'GIN', 'PENDING', ?, ?)""",
                it, brandId, key, key, barcode, owner, owner,
            )
        }

    fun insertClaim(c: Connection, barcode: String, productId: UUID, user: UUID) {
        exec(
            c,
            "INSERT INTO barcode_claims (id, barcode, product_id, user_id, status) VALUES (?, ?, ?, ?, 'PENDING')",
            UUID.randomUUID(), barcode, productId, user,
        )
    }

    fun exec(c: Connection, sql: String, vararg args: Any?) {
        c.prepareStatement(sql).use { ps ->
            args.forEachIndexed { i, v -> ps.setObject(i + 1, v) }
            ps.executeUpdate()
        }
    }

    fun rows(db: Db, sql: String): List<List<Any?>> = connect(db).use { c ->
        c.createStatement().use { st ->
            st.executeQuery(sql).use { rs ->
                val n = rs.metaData.columnCount
                buildList { while (rs.next()) add((1..n).map { rs.getObject(it) }) }
            }
        }
    }

    companion object {
        val SHARED: UUID = UUID(0, 0)
    }
}
