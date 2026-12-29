// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.common.exception

import org.springframework.http.HttpStatus
import org.springframework.web.bind.annotation.ResponseStatus

@ResponseStatus(HttpStatus.NOT_FOUND)
class ResourceNotFoundException(message: String) : RuntimeException(message)

@ResponseStatus(HttpStatus.CONFLICT)
class ResourceAlreadyExistsException(message: String) : RuntimeException(message)

@ResponseStatus(HttpStatus.FORBIDDEN)
class AccessDeniedException(message: String) : RuntimeException(message)

/**
 * An error the client can act on, carrying the status and message it should see.
 * [code] is for the few errors a page reacts to rather than just shows.
 */
open class ApiException(val status: HttpStatus, val error: String, message: String, val code: String? = null) :
    RuntimeException(message)

/** 429 with a Retry-After header. */
class RateLimitedException(message: String, val retryAfterSeconds: Long) :
    ApiException(HttpStatus.TOO_MANY_REQUESTS, "Too Many Requests", message)

/** One message for every unusable invite, so the reason (unknown, used, expired, bound) never leaks. */
class InvalidInviteException : ApiException(HttpStatus.BAD_REQUEST, "Bad Request", "Invalid or expired invite code")

/** The account, or the new one, has not accepted the terms version in force. */
class TermsRequiredException : ApiException(
    HttpStatus.FORBIDDEN, "Forbidden",
    "Confirm that you meet the minimum age and accept the current terms of use to continue.",
    code = "terms_required",
)
