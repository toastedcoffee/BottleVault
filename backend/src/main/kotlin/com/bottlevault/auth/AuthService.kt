// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
package com.bottlevault.auth

import com.bottlevault.auth.dto.*
import com.bottlevault.common.exception.AccessDeniedException
import com.bottlevault.common.exception.InvalidInviteException
import com.bottlevault.common.exception.RateLimitedException
import com.bottlevault.common.exception.ResourceAlreadyExistsException
import com.bottlevault.common.exception.ResourceNotFoundException
import com.bottlevault.common.exception.TermsRequiredException
import com.bottlevault.common.security.Emails
import com.bottlevault.common.security.SecurityEvents
import com.bottlevault.user.dto.ChangePasswordRequest
import com.bottlevault.user.dto.UpdateProfileRequest
import org.springframework.beans.factory.annotation.Value
import org.springframework.security.crypto.password.PasswordEncoder
import org.springframework.stereotype.Service
import org.springframework.transaction.annotation.Transactional
import java.time.Instant
import java.util.UUID

@Service
@Transactional(readOnly = true)
class AuthService(
    private val userRepository: UserRepository,
    private val passwordEncoder: PasswordEncoder,
    private val jwtTokenProvider: JwtTokenProvider,
    private val refreshTokenService: RefreshTokenService,
    private val inviteService: InviteService,
    private val loginThrottle: LoginThrottle,
    private val securityEvents: SecurityEvents,
    @Value("\${app.registration.mode:}") registrationModeSetting: String,
    @Value("\${app.registration.enabled:true}") registrationEnabled: Boolean,
    @Value("\${app.turnstile.site-key:}") private val turnstileSiteKey: String,
    @Value("\${app.security.privacy-url:}") private val privacyUrl: String,
    @Value("\${app.terms.url:}") termsUrl: String,
    @Value("\${app.terms.version:}") termsVersion: String,
) {
    private val registrationMode = RegistrationMode.resolve(registrationModeSetting, registrationEnabled)

    /** Null when this instance asks nobody to accept terms. */
    private val terms: Terms? = Terms.resolve(termsUrl, termsVersion)

    // A real bcrypt hash of nothing in particular: comparing against it when the
    // email is unknown makes both failure paths take the same time. Built eagerly,
    // not lazily: the first unknown-email sign-in would otherwise pay for one extra
    // encode, a measurable blip in exactly the timing this hides.
    private val timingDummyHash: String = passwordEncoder.encode("timing-equalizer-not-a-password")!!

    fun publicConfig() = AuthConfigResponse(
        registrationMode = registrationMode.name.lowercase(),
        turnstileSiteKey = turnstileSiteKey.ifBlank { null },
        privacyUrl = privacyUrl.ifBlank { null },
        termsUrl = terms?.url,
        termsVersion = terms?.version,
    )

    @Transactional
    fun register(request: RegisterRequest): AuthResponse {
        if (registrationMode == RegistrationMode.CLOSED) {
            securityEvents.emit("auth.register.failure", email = request.email, attrs = mapOf("reason" to "closed"))
            // AccessDeniedException maps to a clean 403 via GlobalExceptionHandler;
            // IllegalStateException would fall through as an unhandled 500.
            throw AccessDeniedException("Registration is currently disabled")
        }
        val email = Emails.normalize(request.email)
        // Before the invite, so a refusal uses up no invite, and before the email is
        // looked up, so it says nothing about who has an account.
        if (terms != null && request.acceptedTermsVersion != terms.version) {
            securityEvents.emit("auth.register.failure", email = email, attrs = mapOf("reason" to TERMS_REQUIRED))
            throw TermsRequiredException()
        }
        PasswordRules.check(request.password)

        // The invite is checked BEFORE whether the email exists: without a valid
        // code this endpoint must not reveal which emails have accounts.
        val inviteId = if (registrationMode == RegistrationMode.INVITE) {
            inviteService.consume(request.inviteCode, email) ?: run {
                securityEvents.emit("auth.register.failure", email = email, attrs = mapOf("reason" to "invite_invalid"))
                throw InvalidInviteException()
            }
        } else {
            null
        }

        if (userRepository.existsByEmail(email)) {
            securityEvents.emit("auth.register.failure", email = email, attrs = mapOf("reason" to "email_exists"))
            throw ResourceAlreadyExistsException("An account with this email already exists")
        }

        val user = User(
            id = UUID.randomUUID(),
            email = email,
            // Spring Security 7 annotates PasswordEncoder.encode as @Nullable; BCrypt
            // never returns null, so assert non-null rather than propagate nullability.
            passwordHash = passwordEncoder.encode(request.password)!!,
            displayName = request.displayName?.trim()?.ifEmpty { null },
            inviteCodeId = inviteId,
            termsVersion = terms?.version,
            termsAcceptedAt = terms?.let { Instant.now() },
        )
        // A concurrent registration of the same email passes existsByEmail too. It
        // gets the same 409 here, and the rollback gives its invite use back.
        val inserted = userRepository.insertIfEmailFree(
            id = user.id!!,
            email = user.email,
            passwordHash = user.passwordHash,
            displayName = user.displayName,
            defaultCurrency = user.defaultCurrency,
            measurementUnit = user.measurementUnit,
            createdAt = user.createdAt,
            updatedAt = user.updatedAt,
            inviteCodeId = user.inviteCodeId,
            termsVersion = user.termsVersion,
            termsAcceptedAt = user.termsAcceptedAt,
        )
        if (inserted == 0) {
            securityEvents.emit("auth.register.failure", email = email, attrs = mapOf("reason" to "email_exists"))
            throw ResourceAlreadyExistsException("An account with this email already exists")
        }
        securityEvents.emit("auth.register.success", userId = user.id, attrs = mapOf("inviteId" to inviteId?.toString()))
        return createAuthResponse(user)
    }

    @Transactional
    fun login(request: LoginRequest): AuthResponse {
        val email = Emails.normalize(request.email)
        try {
            loginThrottle.ensureAllowed(email)
        } catch (e: RateLimitedException) {
            securityEvents.emit("auth.login.failure", email = email, attrs = mapOf("reason" to "throttled"))
            throw e
        }
        val user = userRepository.findByEmail(email)
        val passwordMatches = if (user == null) {
            passwordEncoder.matches(request.password, timingDummyHash)
            false
        } else {
            passwordEncoder.matches(request.password, user.passwordHash)
        }
        if (user == null || !passwordMatches) {
            loginThrottle.recordFailure(email)
            securityEvents.emit("auth.login.failure", email = email, attrs = mapOf("reason" to "bad_credentials"))
            throw IllegalArgumentException("Invalid email or password")
        }
        if (user.disabledAt != null) {
            // Revealed only to someone who knows the password.
            securityEvents.emit("auth.suspended.blocked", userId = user.id)
            throw AccessDeniedException("This account is suspended")
        }
        if (!hasAcceptedTerms(user)) acceptTermsAtSignIn(user, request.acceptedTermsVersion)
        securityEvents.emit("auth.login.success", userId = user.id)
        return createAuthResponse(user)
    }

    @Transactional
    fun refresh(refreshToken: String): AuthResponse {
        // consume() deletes the presented token, so each refresh token works
        // exactly once — the response carries its replacement.
        val userId = refreshTokenService.consume(refreshToken) ?: run {
            securityEvents.emit("auth.refresh.failure")
            throw IllegalArgumentException("Invalid or expired refresh token")
        }

        val user = userRepository.findById(userId).orElse(null) ?: run {
            securityEvents.emit("auth.refresh.failure")
            throw IllegalArgumentException("Invalid or expired refresh token")
        }
        if (user.disabledAt != null) {
            securityEvents.emit("auth.suspended.blocked", userId = user.id)
            throw IllegalArgumentException("Invalid or expired refresh token")
        }
        // Otherwise someone already signed in when the terms change would never be asked.
        // The app answers this by signing out, and the sign-in then asks.
        if (!hasAcceptedTerms(user)) {
            securityEvents.emit("auth.refresh.failure", userId = user.id, attrs = mapOf("reason" to TERMS_REQUIRED))
            throw IllegalArgumentException("Invalid or expired refresh token")
        }

        return createAuthResponse(user)
    }

    private fun hasAcceptedTerms(user: User): Boolean = terms == null || user.termsVersion == terms.version

    /**
     * Stores the acceptance sent with a sign-in, or refuses the sign-in without one.
     * Called only once the password is known to be right, so it tells nobody else
     * anything, and it is not a failure for the login throttle.
     */
    private fun acceptTermsAtSignIn(user: User, acceptedVersion: String?) {
        if (terms == null || acceptedVersion != terms.version) {
            securityEvents.emit("auth.login.failure", userId = user.id, attrs = mapOf("reason" to TERMS_REQUIRED))
            throw TermsRequiredException()
        }
        if (userRepository.acceptTerms(user.id!!, terms.version, Instant.now()) == 0) {
            // Suspended since the check above.
            securityEvents.emit("auth.suspended.blocked", userId = user.id)
            throw AccessDeniedException("This account is suspended")
        }
    }

    /** Revokes the presented refresh session. Idempotent — unknown tokens are ignored. */
    @Transactional
    fun logout(refreshToken: String) {
        refreshTokenService.revoke(refreshToken)
    }

    @Transactional
    fun updateProfile(userId: UUID, request: UpdateProfileRequest): UserResponse {
        val user = userRepository.findById(userId)
            .orElseThrow { ResourceNotFoundException("User not found") }

        request.displayName?.let { user.displayName = it.trim().ifEmpty { null } }
        request.defaultCurrency?.let { user.defaultCurrency = it }
        request.measurementUnit?.let { user.measurementUnit = it }
        user.updatedAt = Instant.now()

        val saved = userRepository.save(user)
        return UserResponse(
            id = saved.id.toString(),
            email = saved.email,
            displayName = saved.displayName,
            defaultCurrency = saved.defaultCurrency,
            measurementUnit = saved.measurementUnit
        )
    }

    @Transactional
    fun changePassword(userId: UUID, request: ChangePasswordRequest) {
        PasswordRules.check(request.newPassword)
        val user = userRepository.findById(userId)
            .orElseThrow { ResourceNotFoundException("User not found") }

        if (!passwordEncoder.matches(request.currentPassword, user.passwordHash)) {
            throw IllegalArgumentException("Current password is incorrect")
        }

        user.passwordHash = passwordEncoder.encode(request.newPassword)!!
        user.updatedAt = Instant.now()
        userRepository.save(user)

        // A password change should end every existing session — if the user is
        // changing it because the old one leaked, stolen refresh tokens die here.
        refreshTokenService.revokeAllForUser(userId)
    }

    private fun createAuthResponse(user: User): AuthResponse {
        val userId = user.id.toString()
        return AuthResponse(
            accessToken = jwtTokenProvider.generateAccessToken(userId),
            refreshToken = refreshTokenService.issue(user.id!!),
            user = UserResponse(
                id = userId,
                email = user.email,
                displayName = user.displayName,
                defaultCurrency = user.defaultCurrency,
                measurementUnit = user.measurementUnit
            )
        )
    }

    private companion object {
        const val TERMS_REQUIRED = "terms_required"
    }
}
