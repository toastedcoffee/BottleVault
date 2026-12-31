// SPDX-License-Identifier: AGPL-3.0-only
// SPDX-FileCopyrightText: 2025-2026 toastedcoffee
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { fireEvent, screen, within, waitFor } from '@testing-library/react';
import { MemoryRouter, useLocation } from 'react-router-dom';
import BottleCard from './BottleCard';
import { bottlesApi } from '../../api/bottles.api';
import { brand, product, renderWithQueries } from '../../test/catalogFixtures';
import type { BottleResponse } from '../../types/bottle';

vi.mock('../../api/bottles.api', () => ({
  bottlesApi: { updateStatus: vi.fn(), fetchImageBlob: vi.fn() },
}));

const bottle: BottleResponse = {
  id: 'b1',
  status: 'UNOPENED',
  percentageLeft: 100,
  purchaseDate: null,
  purchaseLocation: null,
  purchaseCost: 29.5,
  notes: null,
  rating: 4,
  storageLocation: 'Top shelf',
  imagePath: null,
  createdAt: '2026-01-01T00:00:00Z',
  updatedAt: '2026-01-01T00:00:00Z',
  product: product('p1', 'Made Up Malt', brand('br1', 'Example Distillery'), '700ml'),
};

const onDelete = vi.fn();

function Where() {
  return <p data-testid="where">{useLocation().pathname}</p>;
}

function renderCard() {
  return renderWithQueries(
    <MemoryRouter initialEntries={['/inventory']}>
      <BottleCard bottle={bottle} onDelete={onDelete} />
      <Where />
    </MemoryRouter>,
  );
}

const where = () => screen.getByTestId('where').textContent;
const nameLink = () => screen.getByRole('link', { name: 'Made Up Malt' });
const button = (name: string) => screen.getByRole('button', { name });

beforeEach(() => {
  vi.clearAllMocks();
});

describe('BottleCard', () => {
  // A real link: the browser opens it on Enter and in a new tab on a middle click.
  it("makes the bottle's name a link that opens the bottle", () => {
    renderCard();

    expect(nameLink()).toHaveAttribute('href', '/inventory/b1');
    fireEvent.click(nameLink());

    expect(where()).toBe('/inventory/b1');
  });

  // jsdom does no layout, so where a click lands can only be read off the classes.
  it('stretches the link over the card and keeps the other controls above it', () => {
    const { container } = renderCard();
    const card = container.firstElementChild as HTMLElement;

    expect(card).toHaveClass('relative');
    expect(nameLink()).toHaveClass('after:absolute', 'after:inset-0');
    expect(button('Edit')).toHaveClass('relative');
    expect(button('Delete')).toHaveClass('relative');
    expect(button('Unopened').parentElement).toHaveClass('relative');
    // A z-index here would put the next card's controls over an open status menu.
    for (const control of [button('Edit'), button('Delete'), button('Unopened').parentElement!]) {
      expect(control.className).not.toMatch(/\bz-/);
    }
  });

  it('shows the focus outline around the card when the link has keyboard focus', () => {
    renderCard();

    expect(nameLink()).toHaveClass(
      'focus-visible:outline-none!',
      'focus-visible:after:outline-2',
      'focus-visible:after:outline-primary-bright',
    );
  });

  it('is reached by keyboard in the order name, status, Edit, Delete', () => {
    const { container } = renderCard();
    const card = container.firstElementChild as HTMLElement;

    const stops = card.querySelectorAll('a[href], button, [tabindex]');

    expect([...stops]).toEqual([nameLink(), button('Unopened'), button('Edit'), button('Delete')]);
    expect(card.querySelector('[tabindex]')).toBeNull();
  });

  it('opens the edit page from Edit, not the bottle', () => {
    renderCard();

    fireEvent.click(button('Edit'));

    expect(where()).toBe('/inventory/b1/edit');
  });

  it('asks to delete from Delete without opening the bottle', () => {
    renderCard();

    fireEvent.click(button('Delete'));

    expect(onDelete).toHaveBeenCalledWith('b1');
    expect(where()).toBe('/inventory');
  });

  it('changes the status from its menu without opening the bottle', async () => {
    vi.mocked(bottlesApi.updateStatus).mockResolvedValue(bottle);
    renderCard();

    fireEvent.click(button('Unopened'));
    const menu = button('Opened').parentElement!;
    fireEvent.click(within(menu).getByRole('button', { name: 'Opened' }));

    await waitFor(() => expect(bottlesApi.updateStatus).toHaveBeenCalledWith('b1', 'OPENED'));
    expect(where()).toBe('/inventory');
  });
});
