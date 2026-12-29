// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { useAuthConfig } from '../../hooks/useAuthConfig';
import { safeHttpUrl } from '../../lib/safeHttpUrl';

/**
 * Links to this instance's terms of use and privacy notice (TERMS_URL, PRIVACY_URL),
 * for the login page and the app footer. Both must be readable while signed out.
 */
export default function LegalLinks() {
  const { data: config } = useAuthConfig();
  const links = [
    { label: 'Terms of use', href: safeHttpUrl(config?.termsUrl) },
    { label: 'Privacy notice', href: safeHttpUrl(config?.privacyUrl) },
  ].filter((link) => link.href !== null);
  if (links.length === 0) return null;

  return (
    <p className="mb-2 flex justify-center gap-4 text-xs text-text-low">
      {links.map(({ label, href }) => (
        <a key={label} href={href!} target="_blank" rel="noopener noreferrer" className="underline hover:text-text-mid">
          {label}
        </a>
      ))}
    </p>
  );
}
