// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import org.springframework.data.jpa.repository.JpaRepository
import org.springframework.data.jpa.repository.Modifying
import org.springframework.data.jpa.repository.Query
import java.time.Instant
import java.util.UUID

interface UserRepository : JpaRepository<User, UUID> {
    fun findByEmail(email: String): User?
    fun existsByEmail(email: String): Boolean

    /**
     * Inserts a new account unless its email is taken: 1 when inserted, 0 when not.
     *
     * A plain insert would answer a taken email with a unique-constraint error, and
     * both PostgreSQL and Hibernate log that error with the address in it. ON CONFLICT
     * raises nothing: a concurrent insert of the same email is waited for, and this
     * one then adds nothing. The constraint is still what decides. No conflict target,
     * because H2 (the dev profile) does not accept one.
     */
    @Modifying
    @Query(
        value = """
        INSERT INTO users (id, email, password_hash, display_name, default_currency,
                           measurement_unit, created_at, updated_at, invite_code_id)
        VALUES (:id, :email, :passwordHash, :displayName, :defaultCurrency,
                :measurementUnit, :createdAt, :updatedAt, :inviteCodeId)
        ON CONFLICT DO NOTHING
        """,
        nativeQuery = true,
    )
    fun insertIfEmailFree(
        id: UUID,
        email: String,
        passwordHash: String,
        displayName: String?,
        defaultCurrency: String,
        measurementUnit: String,
        createdAt: Instant,
        updatedAt: Instant,
        inviteCodeId: UUID?,
    ): Int
}
