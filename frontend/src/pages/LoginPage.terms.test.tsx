// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { render, screen, fireEvent, waitFor, act } from '@testing-library/react';
import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { AxiosError } from 'axios';
import LoginPage from './LoginPage';
import { useAuth } from '../context/useAuth';
import { authApi } from '../api/auth.api';
import type { AuthConfig } from '../types/auth';

vi.mock('../context/useAuth', () => ({ useAuth: vi.fn() }));
vi.mock('../api/auth.api', () => ({ authApi: { config: vi.fn(), freshConfig: vi.fn() } }));

const AGE_RULE =
  'You must be at least 21 if you live in the United States. Elsewhere, you must be at least 18, or the legal drinking age where you live if that is higher.';
const BOX = 'I meet the minimum age for where I live, and I accept the terms of use';

const login = vi.fn();
const register = vi.fn();
let queryClient: QueryClient;

function config(version: string | null, extra: Partial<AuthConfig> = {}): AuthConfig {
  return {
    registrationMode: 'open',
    ...(version && { termsVersion: version, termsUrl: `https://example.com/terms-${version}` }),
    ...extra,
  };
}

function refusal(status: number, data: object): AxiosError {
  const response = { status, data, headers: {}, statusText: '', config: { headers: {} } };
  return new AxiosError(String(status), 'ERR_BAD_REQUEST', undefined, null, response as never);
}
const termsRequired = () => refusal(403, { status: 403, message: 'server text', code: 'terms_required' });

async function open(mode: 'login' | 'register', loaded: AuthConfig | null) {
  // Null: the settings request never answers.
  vi.mocked(authApi.config).mockReturnValue(new Promise(() => {}));
  if (loaded) queryClient.setQueryData(['auth-config'], loaded);
  await act(async () => {
    render(
      <QueryClientProvider client={queryClient}>
        <LoginPage initialMode={mode} />
      </QueryClientProvider>,
    );
  });
}

function fill() {
  fireEvent.change(screen.getByLabelText('Email'), { target: { value: 'user@example.com' } });
  fireEvent.change(screen.getByLabelText('Password'), { target: { value: 'password123' } });
}
const submit = async (name: 'Create Account' | 'Sign In') => {
  await act(async () => { fireEvent.click(screen.getByRole('button', { name })); });
};
const box = () => screen.getByRole('checkbox', { name: BOX });
const noBox = () => expect(screen.queryByRole('checkbox')).not.toBeInTheDocument();

beforeEach(() => {
  queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } });
  vi.mocked(authApi.config).mockReset();
  vi.mocked(authApi.freshConfig).mockReset();
  login.mockReset().mockResolvedValue(undefined);
  register.mockReset().mockResolvedValue(undefined);
  vi.mocked(useAuth).mockReturnValue({ login, register } as unknown as ReturnType<typeof useAuth>);
});

describe('registering', () => {
  it('shows the rule and an unticked box, and sends the version that was accepted', async () => {
    await open('register', config('v1'));
    expect(box()).not.toBeChecked();
    expect(box()).toHaveAccessibleDescription(AGE_RULE);
    expect(screen.getByRole('link', { name: 'terms of use' })).toHaveAttribute('href', 'https://example.com/terms-v1');
    fill();
    fireEvent.click(box());
    await submit('Create Account');
    expect(register).toHaveBeenCalledWith(expect.objectContaining({ email: 'user@example.com', acceptedTermsVersion: 'v1' }));
  });

  it('sends nothing until the box is ticked, says so out loud and moves to the box', async () => {
    await open('register', config('v1'));
    fill();
    await submit('Create Account');
    expect(register).not.toHaveBeenCalled();
    expect(screen.getByRole('alert')).toHaveTextContent('tick the box');
    expect(box()).toHaveFocus();
    expect(box()).toBeInvalid();
    fireEvent.click(box());
    expect(box()).toBeValid();
  });

  it('asks nothing on an instance without terms', async () => {
    await open('register', config(null));
    noBox();
    expect(screen.queryByText(AGE_RULE)).not.toBeInTheDocument();
    fill();
    await submit('Create Account');
    expect(register.mock.calls[0]![0].acceptedTermsVersion).toBeUndefined();
  });

  it('fetches the current terms when the settings had never loaded, and the second try works', async () => {
    await open('register', null);
    noBox();
    register.mockRejectedValueOnce(termsRequired());
    vi.mocked(authApi.freshConfig).mockResolvedValue(config('v1'));
    fill();
    await submit('Create Account');
    expect(await screen.findByRole('alert')).toHaveTextContent('read the current terms');
    expect(await screen.findByRole('checkbox', { name: BOX })).not.toBeChecked();
    fireEvent.click(box());
    await submit('Create Account');
    expect(register).toHaveBeenLastCalledWith(expect.objectContaining({
      email: 'user@example.com', password: 'password123', acceptedTermsVersion: 'v1',
    }));
  });

  it('replaces outdated terms, unticks the box and links the new text', async () => {
    await open('register', config('v1'));
    fill();
    fireEvent.click(box());
    register.mockRejectedValueOnce(termsRequired());
    vi.mocked(authApi.freshConfig).mockResolvedValue(config('v2'));
    await submit('Create Account');
    await waitFor(() => expect(screen.getByRole('link', { name: 'terms of use' })).toHaveAttribute('href', 'https://example.com/terms-v2'));
    expect(box()).not.toBeChecked();
    fireEvent.click(box());
    await submit('Create Account');
    expect(register).toHaveBeenLastCalledWith(expect.objectContaining({ acceptedTermsVersion: 'v2' }));
  });

  it('unticks the box when the version changes underneath it', async () => {
    await open('register', config('v1'));
    fireEvent.click(box());
    expect(box()).toBeChecked();
    act(() => { queryClient.setQueryData(['auth-config'], config('v2')); });
    await waitFor(() => expect(box()).not.toBeChecked());
  });

  it('says so when the current terms cannot be loaded, and can be tried again', async () => {
    await open('register', null);
    register.mockRejectedValueOnce(termsRequired());
    vi.mocked(authApi.freshConfig).mockRejectedValueOnce(new Error('offline'));
    fill();
    await submit('Create Account');
    expect(await screen.findByRole('alert')).toHaveTextContent('could not be loaded');
    expect(screen.getByRole('button', { name: 'Create Account' })).toBeEnabled();
  });

  it('never offers terms whose address is not http(s)', async () => {
    await open('register', config('v1', { termsUrl: 'javascript:alert(1)' }));
    noBox();
    expect(document.querySelector('a[href^="javascript"]')).toBeNull();
  });

  it('describes the privacy notice as something to read, not to agree to', async () => {
    await open('register', config('v1', { privacyUrl: 'https://example.com/privacy' }));
    expect(screen.getByText(/explains what is stored/)).toBeInTheDocument();
    expect(screen.queryByText(/you agree to/)).not.toBeInTheDocument();
  });
});

describe('signing in', () => {
  it('asks only after the server says the terms are needed, keeping what was typed', async () => {
    await open('login', config('v1'));
    noBox();
    fill();
    login.mockRejectedValueOnce(termsRequired());
    vi.mocked(authApi.freshConfig).mockResolvedValue(config('v2'));
    await submit('Sign In');
    expect(login).toHaveBeenCalledTimes(1);
    expect(login.mock.calls[0]![0].acceptedTermsVersion).toBeUndefined();

    expect(await screen.findByRole('alert')).toHaveTextContent('To sign in, confirm that you meet the minimum age');
    expect(box()).not.toBeChecked();
    await waitFor(() => expect(screen.getByRole('link', { name: 'terms of use' })).toHaveAttribute('href', 'https://example.com/terms-v2'));
    expect(screen.getByLabelText('Email')).toHaveValue('user@example.com');
    expect(screen.getByLabelText('Password')).toHaveValue('password123');

    fireEvent.click(box());
    await submit('Sign In');
    expect(login).toHaveBeenLastCalledWith(expect.objectContaining({
      email: 'user@example.com', password: 'password123', acceptedTermsVersion: 'v2',
    }));
  });

  it('does not ask after any other refusal', async () => {
    await open('login', config('v1'));
    fill();
    login.mockRejectedValueOnce(refusal(403, { status: 403, message: 'This account is suspended' }));
    await submit('Sign In');
    expect(await screen.findByRole('alert')).toHaveTextContent('This account is suspended');
    noBox();
    expect(authApi.freshConfig).not.toHaveBeenCalled();
  });

  it('stops asking when another account is typed in', async () => {
    await open('login', config('v1'));
    fill();
    login.mockRejectedValueOnce(termsRequired());
    vi.mocked(authApi.freshConfig).mockResolvedValue(config('v1'));
    await submit('Sign In');
    fireEvent.click(await screen.findByRole('checkbox'));
    fireEvent.change(screen.getByLabelText('Email'), { target: { value: 'other@example.com' } });
    noBox();
    await submit('Sign In');
    expect(login.mock.calls[1]![0].acceptedTermsVersion).toBeUndefined();
  });

  it('does not carry a tick from the register form into sign-in, or back', async () => {
    await open('register', config('v1'));
    fireEvent.click(box());
    fireEvent.click(screen.getByRole('button', { name: /Already have an account/ }));
    noBox();
    fireEvent.click(screen.getByRole('button', { name: /Register/ }));
    expect(box()).not.toBeChecked();
  });
});

describe('links while signed out', () => {
  const links = { termsUrl: 'https://example.com/terms', privacyUrl: 'https://example.com/privacy' };

  it.each([
    ['login', 'open'], ['register', 'open'], ['login', 'closed'], ['login', 'invite'], ['register', 'invite'],
  ] as const)('shows both links in %s mode with registration %s', async (mode, registrationMode) => {
    await open(mode, config('v1', { ...links, registrationMode }));
    expect(screen.getByRole('link', { name: 'Terms of use' })).toHaveAttribute('href', links.termsUrl);
    expect(screen.getByRole('link', { name: 'Privacy notice' })).toHaveAttribute('href', links.privacyUrl);
    expect(screen.getByRole('link', { name: 'Source' })).toBeInTheDocument();
  });
});

describe('with Turnstile on', () => {
  let give: (token: string) => void;

  beforeEach(() => {
    window.turnstile = {
      render: vi.fn((_el: HTMLElement, o: Record<string, unknown>) => { give = o.callback as (t: string) => void; return 'w'; }),
      reset: vi.fn(),
      remove: vi.fn(),
    };
  });
  afterEach(() => { delete window.turnstile; });

  it('uses a new token for the attempt that accepts the terms', async () => {
    await open('login', config('v1', { turnstileSiteKey: '1x00000000000000000000AA' }));
    fill();
    act(() => give('tok-1'));
    login.mockRejectedValueOnce(termsRequired());
    vi.mocked(authApi.freshConfig).mockResolvedValue(config('v1', { turnstileSiteKey: '1x00000000000000000000AA' }));
    await submit('Sign In');
    await waitFor(() => expect(window.turnstile!.reset).toHaveBeenCalledWith('w'));

    fireEvent.click(box());
    await submit('Sign In');
    expect(screen.getByRole('alert')).toHaveTextContent('Please complete the verification.');
    expect(login).toHaveBeenCalledTimes(1);

    act(() => give('tok-2'));
    await submit('Sign In');
    expect(login).toHaveBeenLastCalledWith(expect.objectContaining({ turnstileToken: 'tok-2', acceptedTermsVersion: 'v1' }));
  });
});
