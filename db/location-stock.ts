import { getDatabase } from './database';
import { resolveActiveEvent } from './events';

// Per-event stock (Dec 6). Every event has its own stock pool on Coop, location
// code 'event-<event_id>'; 'office' is the back room, which also sells on days
// with no event. The POS shows (and adjusts locally) the count of the place it is
// selling from: the picked event, or Office when no event is running.
// Coop is the source of truth; every catalog pull replaces this cache.

export const OFFICE = 'office';

/** The stock place code of an event's own pool. */
export const eventPoolCode = (eventId: string): string => `event-${eventId}`;

/**
 * Which stock the POS sells from: the picked event's pool, Office on a day with no
 * event, or null while the cashier still has to pick between two events (the tiles
 * then show all events together until they pick).
 */
export function stockPlaceFor(state: { event: { event_id: string } | null; mustPick?: boolean }): string | null {
  if (state.event) return eventPoolCode(state.event.event_id);
  return state.mustPick ? null : OFFICE;
}

/** The place an existing sale's units came from: its event's pool, or Office. */
export const stockPlaceForSale = (eventId: string | null | undefined): string =>
  eventId ? eventPoolCode(eventId) : OFFICE;

/** True once a pull from a per-event Coop has filled the cache. */
export async function hasLocationStock(): Promise<boolean> {
  const db = await getDatabase();
  const row = await db.getFirstAsync<{ n: number }>('SELECT COUNT(*) AS n FROM location_stock');
  return (row?.n ?? 0) > 0;
}

/**
 * Replace the cache with Coop's per-place counts. Only rows for Office and event
 * pools are kept; a pull from a database that has no event pools yet (before the
 * per_event_stock migration) clears the cache, so the tiles fall back to the
 * all-events total instead of reading 0 everywhere.
 */
export async function replaceLocationStock(rows: { sku: string; location: string; stock: number }[]): Promise<void> {
  const db = await getDatabase();
  const perEvent = rows.some((r) => r.location.startsWith('event-'));
  const keep = perEvent ? rows.filter((r) => r.location === OFFICE || r.location.startsWith('event-')) : [];
  await db.withTransactionAsync(async () => {
    await db.runAsync('DELETE FROM location_stock');
    for (const r of keep) {
      await db.runAsync(
        'INSERT OR REPLACE INTO location_stock (sku, location, stock) VALUES (?, ?, ?)',
        [r.sku, r.location, Math.round(r.stock)]
      );
    }
  });
}

/**
 * Adjust one place's cached count by product (local id) right after a sale, free
 * taste or prize, so the tile is correct on the next tap. Mirrors Coop: allowed to
 * go negative (a short count). No-op while the cache is empty.
 */
export async function adjustPlaceStock(place: string, items: { productId: number; delta: number }[]): Promise<void> {
  if (items.length === 0 || !(await hasLocationStock())) return;
  const db = await getDatabase();
  const totals = new Map<number, number>();
  for (const it of items) totals.set(it.productId, (totals.get(it.productId) ?? 0) + it.delta);
  for (const [productId, delta] of totals) {
    const p = await db.getFirstAsync<{ sku: string | null }>('SELECT sku FROM products WHERE id = ?', [productId]);
    if (!p?.sku) continue;
    await db.runAsync(
      `INSERT INTO location_stock (sku, location, stock) VALUES (?, ?, ?)
       ON CONFLICT(sku, location) DO UPDATE SET stock = stock + excluded.stock`,
      [p.sku, place, delta]
    );
  }
}

/** The place this device sells from right now (null while two events wait for a pick). */
export async function currentStockPlace(): Promise<string | null> {
  try {
    return stockPlaceFor(await resolveActiveEvent());
  } catch {
    return null;
  }
}
