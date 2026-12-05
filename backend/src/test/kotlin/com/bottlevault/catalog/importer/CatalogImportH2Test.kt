// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.catalog.importer

import java.util.UUID

/** [CatalogImportContract] against H2 in PostgreSQL mode, as the dev profile runs it. */
class CatalogImportH2Test : CatalogImportContract {

    override fun freshDatabase(): CatalogImportContract.Db {
        val url = "jdbc:h2:mem:import_${UUID.randomUUID().toString().replace("-", "")};" +
            "MODE=PostgreSQL;DB_CLOSE_DELAY=-1"
        return CatalogImportContract.Db(
            url = url,
            user = "sa",
            password = "",
            overrides = mapOf(
                "spring.datasource.url" to url,
                "spring.datasource.username" to "sa",
                "spring.datasource.password" to "",
                "spring.datasource.driver-class-name" to "org.h2.Driver",
                // As application-dev.yml: H2 types do not pass Hibernate's schema validation.
                "spring.jpa.hibernate.ddl-auto" to "none",
                "spring.jpa.properties.hibernate.dialect" to "org.hibernate.dialect.H2Dialect",
            ),
        )
    }
}
