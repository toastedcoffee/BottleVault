// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { render, screen, within } from '@testing-library/react';
import App from './App';

vi.mock('./api/client', () => ({
  default: {
    get: vi.fn((url: string) =>
      url === '/auth/config'
        ? Promise.resolve({
            data: {
              registrationMode: 'closed',
              termsUrl: 'https://example.com/terms',
              termsVersion: 'v1',
              privacyUrl: 'https://example.com/privacy',
            },
          })
        : new Promise(() => {}),
    ),
    post: vi.fn(() => new Promise(() => {})),
  },
}));

beforeEach(() => {
  window.history.pushState({}, '', '/');
});

describe('terms and privacy links', () => {
  it('are in the footer of the signed-in app, beside the source offer', async () => {
    sessionStorage.setItem('accessToken', 'access-1');
    sessionStorage.setItem('user', JSON.stringify({
      id: 'u1', email: 'user@example.com', displayName: null, defaultCurrency: 'USD', measurementUnit: 'ML',
    }));
    render(<App />);
    const footer = await screen.findByRole('contentinfo');
    expect(await within(footer).findByRole('link', { name: 'Terms of use' })).toHaveAttribute('href', 'https://example.com/terms');
    expect(within(footer).getByRole('link', { name: 'Privacy notice' })).toHaveAttribute('href', 'https://example.com/privacy');
    expect(within(footer).getByRole('link', { name: 'Source' })).toBeInTheDocument();
  });

  it('are on the sign-in page while signed out, even when registration is closed', async () => {
    render(<App />);
    expect(await screen.findByRole('link', { name: 'Terms of use' })).toHaveAttribute('href', 'https://example.com/terms');
    expect(screen.getByRole('link', { name: 'Privacy notice' })).toHaveAttribute('href', 'https://example.com/privacy');
    expect(screen.getByRole('link', { name: 'Source' })).toBeInTheDocument();
  });
});
