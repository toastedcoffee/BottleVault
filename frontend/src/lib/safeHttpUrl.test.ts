// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { describe, it, expect } from 'vitest';
import { safeHttpUrl } from './safeHttpUrl';

describe('safeHttpUrl', () => {
  it('keeps http and https addresses', () => {
    expect(safeHttpUrl('https://example.com/terms')).toBe('https://example.com/terms');
    expect(safeHttpUrl('http://localhost:8080/terms')).toBe('http://localhost:8080/terms');
  });

  it.each(['javascript:alert(1)', ' JavaScript:alert(1)', 'data:text/html,x', 'ftp://example.com', '/terms', 'not a url', '', null, undefined])(
    'refuses %s',
    (value) => {
      expect(safeHttpUrl(value)).toBeNull();
    },
  );
});
