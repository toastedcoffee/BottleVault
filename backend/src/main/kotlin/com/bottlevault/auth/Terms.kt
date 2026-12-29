// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import java.net.URI

/** The terms of use people accept here. The minimum age is part of them, so one version covers both. */
data class Terms(val url: String, val version: String) {

    companion object {
        private val VERSION = Regex("[A-Za-z0-9._-]{1,32}")

        /**
         * TERMS_URL and TERMS_VERSION; null when both are empty, which means this
         * instance asks for nothing. One alone or a bad value stops startup: treating
         * it as "off" would let people register without the age and terms check.
         */
        fun resolve(url: String, version: String): Terms? {
            val link = url.trim()
            val name = version.trim()
            if (link.isEmpty() && name.isEmpty()) return null
            check(link.isNotEmpty()) { "TERMS_VERSION is set but TERMS_URL is empty: set both, or neither" }
            check(name.isNotEmpty()) { "TERMS_URL is set but TERMS_VERSION is empty: set both, or neither" }
            check(isWebAddress(link)) { "TERMS_URL must be an http or https address (got '$link')" }
            check(VERSION.matches(name)) {
                "TERMS_VERSION must be 1 to 32 letters, digits, dots, underscores or hyphens (got '$name')"
            }
            return Terms(link, name)
        }

        private fun isWebAddress(value: String): Boolean {
            val uri = runCatching { URI(value) }.getOrNull() ?: return false
            return uri.scheme?.lowercase() in setOf("http", "https") && !uri.host.isNullOrEmpty()
        }
    }
}
