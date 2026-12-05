// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.migration

import java.util.UUID

/** [CatalogVisibilityMigrationContract] on H2 in PostgreSQL mode, as the dev profile runs it. */
class CatalogVisibilityMigrationH2Test : CatalogVisibilityMigrationContract {
    override fun freshDatabase() = CatalogVisibilityMigrationContract.Db(
        url = "jdbc:h2:mem:visibility_${UUID.randomUUID().toString().replace("-", "")};MODE=PostgreSQL;DB_CLOSE_DELAY=-1",
        user = "sa",
        password = "",
    )
}
