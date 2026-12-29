// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { describe, it, expect, vi } from 'vitest';
import { render, screen } from '@testing-library/react';
import LegalLinks from './LegalLinks';
import { useAuthConfig } from '../../hooks/useAuthConfig';
import type { AuthConfig } from '../../types/auth';

vi.mock('../../hooks/useAuthConfig', () => ({ useAuthConfig: vi.fn() }));

function withConfig(config?: Partial<AuthConfig>) {
  vi.mocked(useAuthConfig).mockReturnValue({
    data: config && { registrationMode: 'open', ...config },
  } as unknown as ReturnType<typeof useAuthConfig>);
}

describe('LegalLinks', () => {
  it('links the terms and the privacy notice, each in a new tab', () => {
    withConfig({ termsUrl: 'https://example.com/terms', privacyUrl: 'https://example.com/privacy' });
    render(<LegalLinks />);
    for (const [name, href] of [['Terms of use', 'https://example.com/terms'], ['Privacy notice', 'https://example.com/privacy']] as const) {
      const link = screen.getByRole('link', { name });
      expect(link).toHaveAttribute('href', href);
      expect(link).toHaveAttribute('target', '_blank');
      expect(link).toHaveAttribute('rel', 'noopener noreferrer');
    }
  });

  it('shows only the link that is configured', () => {
    withConfig({ privacyUrl: 'https://example.com/privacy' });
    render(<LegalLinks />);
    expect(screen.getAllByRole('link')).toHaveLength(1);
  });

  it('renders nothing for addresses that are not http(s), or before the settings have loaded', () => {
    withConfig({ termsUrl: 'javascript:alert(1)', privacyUrl: 'javascript:alert(1)' });
    const { container, rerender } = render(<LegalLinks />);
    expect(container).toBeEmptyDOMElement();
    withConfig(undefined);
    rerender(<LegalLinks />);
    expect(container).toBeEmptyDOMElement();
  });

  it('carries no trademark mark of its own', () => {
    withConfig({ termsUrl: 'https://example.com/terms', privacyUrl: 'https://example.com/privacy' });
    const { container } = render(<LegalLinks />);
    expect(container.textContent).not.toContain('\u2122');
  });
});
