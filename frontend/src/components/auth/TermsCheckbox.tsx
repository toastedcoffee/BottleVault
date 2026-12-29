// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import type { Ref } from 'react';

interface TermsCheckboxProps {
  termsHref: string;
  checked: boolean;
  /** True after an attempt to submit without the tick. */
  invalid: boolean;
  onChange: (checked: boolean) => void;
  ref?: Ref<HTMLInputElement>;
}

/**
 * The one confirmation asked for: minimum age and terms together. It never asks
 * for a birth date, an age or a country, and none is sent or stored.
 */
export default function TermsCheckbox({ termsHref, checked, invalid, onChange, ref }: TermsCheckboxProps) {
  return (
    <div className="space-y-2">
      <p id="age-rule" className="text-xs text-text-mid">
        You must be at least 21 if you live in the United States. Elsewhere, you must be at least 18, or the legal
        drinking age where you live if that is higher.
      </p>
      <div className="flex items-start gap-2">
        {/* aria-required, not required: the form then says what is missing in its own
            announced error, instead of a browser bubble that differs everywhere. */}
        <input
          ref={ref}
          id="accept-terms"
          type="checkbox"
          aria-required="true"
          aria-invalid={invalid}
          aria-describedby="age-rule"
          checked={checked}
          onChange={(e) => onChange(e.target.checked)}
          className="mt-0.5 h-4 w-4 flex-none accent-primary focus:outline-none focus:ring-2 focus:ring-primary-bright"
        />
        <label htmlFor="accept-terms" className="text-sm text-text-hi">
          I meet the minimum age for where I live, and I accept the{' '}
          <a href={termsHref} target="_blank" rel="noopener noreferrer" className="text-primary-bright underline hover:text-primary">
            terms of use
          </a>
        </label>
      </div>
    </div>
  );
}
