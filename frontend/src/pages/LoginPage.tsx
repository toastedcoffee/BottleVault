// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { useEffect, useRef, useState } from 'react';
import { useAuth } from '../context/useAuth';
import { useAuthConfig } from '../hooks/useAuthConfig';
import { describeApiError, isTermsRequired } from '../api/client';
import { readInviteFromHash } from '../lib/invite';
import { safeHttpUrl } from '../lib/safeHttpUrl';
import type { AuthConfig } from '../types/auth';
import { Wine } from 'lucide-react';
import InlineError from '../components/common/InlineError';
import LegalLinks from '../components/common/LegalLinks';
import SourceOffer from '../components/common/SourceOffer';
import TermsCheckbox from '../components/auth/TermsCheckbox';
import TurnstileWidget from '../components/auth/TurnstileWidget';

const inputClasses =
  'w-full px-3 py-2 bg-surface border border-border rounded-md text-sm text-text-hi placeholder:text-text-low focus:outline-none focus:ring-2 focus:ring-primary-bright focus:border-primary-bright';

/**
 * The terms to accept, or null when there are none. A version without a usable link
 * counts as none: the page never offers to accept a text that cannot be opened, and
 * the server then refuses.
 */
function currentTerms(config?: AuthConfig): { version: string; href: string } | null {
  const href = safeHttpUrl(config?.termsUrl);
  return config?.termsVersion && href ? { version: config.termsVersion, href } : null;
}

interface LoginPageProps {
  initialMode?: 'login' | 'register';
}

export default function LoginPage({ initialMode = 'login' }: LoginPageProps) {
  const { login, register } = useAuth();
  const { data: config, reload: reloadConfig } = useAuthConfig();
  // Read once, on first render: an invite link opens registration with the code filled in.
  const [inviteFromLink] = useState(() => readInviteFromHash(window.location.hash));
  const [isRegistering, setIsRegistering] = useState(initialMode === 'register' || inviteFromLink !== null);
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [displayName, setDisplayName] = useState('');
  const [inviteCode, setInviteCode] = useState(inviteFromLink ?? '');
  const [error, setError] = useState('');
  const [loading, setLoading] = useState(false);
  const [turnstileToken, setTurnstileToken] = useState<string | null>(null);
  const [turnstileReset, setTurnstileReset] = useState(0);
  // The version that was ticked, not just "ticked": when the terms change under an
  // open page, the box comes back unticked, because nobody has accepted the new text.
  const [acceptedVersion, setAcceptedVersion] = useState<string | null>(null);
  const [termsMissing, setTermsMissing] = useState(false);
  // Sign-in shows the box only after the server has asked for it.
  const [termsAskedAtSignIn, setTermsAskedAtSignIn] = useState(false);
  const termsBox = useRef<HTMLInputElement>(null);

  // Then take the code out of the address bar and history.
  useEffect(() => {
    if (inviteFromLink !== null) {
      window.history.replaceState(null, '', window.location.pathname + window.location.search);
    }
  }, [inviteFromLink]);

  const mode = config?.registrationMode;
  const canRegister = mode !== 'closed';
  const needsInvite = mode === 'invite' || inviteFromLink !== null;
  const privacyHref = safeHttpUrl(config?.privacyUrl);
  const siteKey = config?.turnstileSiteKey || null;
  const terms = isRegistering || termsAskedAtSignIn ? currentTerms(config) : null;
  const termsAccepted = terms !== null && acceptedVersion === terms.version;

  const forgetTerms = () => {
    setAcceptedVersion(null);
    setTermsMissing(false);
    setTermsAskedAtSignIn(false);
  };

  /** The server refused for want of the terms: show the current ones, unticked, and say why. */
  const askForTerms = async () => {
    setAcceptedVersion(null);
    if (!isRegistering) setTermsAskedAtSignIn(true);
    const fresh = await reloadConfig().catch(() => undefined);
    if (!currentTerms(fresh)) {
      setError('The current terms of use could not be loaded. Please try again.');
    } else if (isRegistering) {
      setError('Please read the current terms of use, tick the box and try again.');
    } else {
      setError('To sign in, confirm that you meet the minimum age and accept the current terms of use.');
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError('');
    if (terms && !termsAccepted) {
      setTermsMissing(true);
      setError('Please tick the box to confirm your age and accept the terms of use.');
      termsBox.current?.focus();
      return;
    }
    if (siteKey && !turnstileToken) {
      setError('Please complete the verification.');
      return;
    }
    setLoading(true);
    const acceptedTermsVersion = terms?.version;
    try {
      if (isRegistering) {
        await register({
          email,
          password,
          displayName: displayName || undefined,
          inviteCode: needsInvite ? inviteCode.trim() || undefined : undefined,
          turnstileToken: turnstileToken ?? undefined,
          acceptedTermsVersion,
        });
      } else {
        await login({ email, password, turnstileToken: turnstileToken ?? undefined, acceptedTermsVersion });
      }
    } catch (err: unknown) {
      if (isTermsRequired(err)) await askForTerms();
      else setError(describeApiError(err));
    } finally {
      setLoading(false);
      // Tokens are single-use: whatever happened, the next attempt needs a new one.
      if (siteKey) {
        setTurnstileToken(null);
        setTurnstileReset((k) => k + 1);
      }
    }
  };

  return (
    <div className="min-h-screen flex items-center justify-center bg-gradient-to-b from-bg to-bg-2 px-4">
      <div className="max-w-sm w-full">
        <div className="text-center mb-8">
          <Wine className="w-12 h-12 text-primary mx-auto" />
          <h1 className="font-display mt-4 text-2xl font-bold">
            <span className="text-text-hi">Bottle</span><span className="text-primary-bright">Vault™</span>
          </h1>
          <p className="mt-1 text-sm text-text-mid">Manage your bottle collection</p>
        </div>

        <div className="bg-surface rounded-lg border border-border p-6">
          <h2 className="text-lg font-semibold text-text-hi mb-4">
            {isRegistering ? 'Create Account' : 'Sign In'}
          </h2>

          {error && (
            <InlineError className="mb-4">{error}</InlineError>
          )}

          <form onSubmit={handleSubmit} className="space-y-4">
            {isRegistering && needsInvite && (
              <div>
                <label htmlFor="invite-code" className="block text-sm font-medium text-text-mid mb-1">Invite code</label>
                <input
                  id="invite-code"
                  type="text"
                  required
                  autoComplete="off"
                  maxLength={64}
                  value={inviteCode}
                  onChange={(e) => setInviteCode(e.target.value)}
                  className={inputClasses}
                  placeholder="XXXX-XXXX-XXXX-XXXX"
                />
              </div>
            )}

            {isRegistering && (
              <div>
                <label htmlFor="display-name" className="block text-sm font-medium text-text-mid mb-1">Display Name</label>
                <input
                  id="display-name"
                  type="text"
                  maxLength={100}
                  value={displayName}
                  onChange={(e) => setDisplayName(e.target.value)}
                  className={inputClasses}
                  placeholder="Your name"
                />
              </div>
            )}

            <div>
              <label htmlFor="email" className="block text-sm font-medium text-text-mid mb-1">Email</label>
              <input
                id="email"
                type="email"
                required
                maxLength={254}
                value={email}
                onChange={(e) => {
                  setEmail(e.target.value);
                  // Another account may have accepted already: ask again only if the server does.
                  if (termsAskedAtSignIn) forgetTerms();
                }}
                className={inputClasses}
                placeholder="you@example.com"
              />
            </div>

            <div>
              <label htmlFor="password" className="block text-sm font-medium text-text-mid mb-1">Password</label>
              <input
                id="password"
                type="password"
                required
                minLength={8}
                maxLength={72}
                value={password}
                onChange={(e) => setPassword(e.target.value)}
                className={inputClasses}
                placeholder={isRegistering ? '8 to 72 characters' : 'Your password'}
              />
            </div>

            {terms && (
              <TermsCheckbox
                ref={termsBox}
                termsHref={terms.href}
                checked={termsAccepted}
                invalid={termsMissing && !termsAccepted}
                onChange={(checked) => setAcceptedVersion(checked ? terms.version : null)}
              />
            )}

            {siteKey && (
              <TurnstileWidget
                key={isRegistering ? 'register' : 'login'}
                siteKey={siteKey}
                action={isRegistering ? 'register' : 'login'}
                onToken={setTurnstileToken}
                resetKey={turnstileReset}
              />
            )}

            <button
              type="submit"
              disabled={loading}
              className="w-full py-2 px-4 bg-primary text-on-primary text-sm font-medium rounded-md hover:bg-primary-bright disabled:opacity-50 disabled:cursor-not-allowed"
            >
              {loading ? 'Please wait...' : isRegistering ? 'Create Account' : 'Sign In'}
            </button>
          </form>

          {isRegistering && privacyHref && (
            <p className="mt-3 text-xs text-text-mid text-center">
              Our{' '}
              <a href={privacyHref} target="_blank" rel="noopener noreferrer" className="text-primary-bright hover:text-primary">
                privacy notice
              </a>{' '}
              explains what is stored.
            </p>
          )}

          {canRegister && (
            <div className="mt-4 text-center">
              <button
                type="button"
                onClick={() => { setIsRegistering(!isRegistering); setError(''); forgetTerms(); }}
                className="text-sm text-primary-bright hover:text-primary"
              >
                {isRegistering ? 'Already have an account? Sign in' : "Don't have an account? Register"}
              </button>
            </div>
          )}
        </div>

        <div className="mt-6">
          <LegalLinks />
          <SourceOffer />
        </div>
      </div>
    </div>
  );
}
