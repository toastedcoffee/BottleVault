// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth.migration

import java.util.UUID

/** [TermsMigrationContract] on H2 in PostgreSQL mode, as the dev profile runs it. */
class TermsMigrationH2Test : TermsMigrationContract {
    override fun freshDatabase() = TermsMigrationContract.Db(
        url = "jdbc:h2:mem:terms_${UUID.randomUUID().toString().replace("-", "")};MODE=PostgreSQL;DB_CLOSE_DELAY=-1",
        user = "sa",
        password = "",
    )
}
