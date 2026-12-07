import {
  OFFICE,
  eventPoolCode,
  stockPlaceFor,
  stockPlaceForSale,
  replaceLocationStock,
  adjustPlaceStock,
} from '../../db/location-stock';
import { getActiveProducts, decrementStock } from '../../db/products';
import { mockDb } from '../../__mocks__/expo-sqlite';

const EV = '11111111-1111-4111-8111-111111111111';

beforeEach(() => {
  jest.clearAllMocks();
  mockDb.getFirstAsync.mockResolvedValue(null);
});

describe('which stock the POS sells from', () => {
  it('is the picked event pool, Office on a day with no event, or none while a pick is pending', () => {
    expect(stockPlaceFor({ event: { event_id: EV } })).toBe(`event-${EV}`);
    expect(stockPlaceFor({ event: null, mustPick: false })).toBe(OFFICE);
    expect(stockPlaceFor({ event: null, mustPick: true })).toBeNull();
  });
  it('a past sale uses its own event pool, or Office when it had none', () => {
    expect(stockPlaceForSale(EV)).toBe(eventPoolCode(EV));
    expect(stockPlaceForSale(null)).toBe(OFFICE);
  });
});

describe('replaceLocationStock', () => {
  it('keeps Office and event pools from a per-event pull', async () => {
    await replaceLocationStock([
      { sku: 'A', location: OFFICE, stock: 4 },
      { sku: 'A', location: `event-${EV}`, stock: 7 },
      { sku: 'A', location: 'warehouse', stock: 9 },
    ]);
    const inserts = mockDb.runAsync.mock.calls.filter((c) => String(c[0]).startsWith('INSERT'));
    expect(mockDb.runAsync).toHaveBeenCalledWith('DELETE FROM location_stock');
    expect(inserts.map((c) => c[1])).toEqual([['A', OFFICE, 4], ['A', `event-${EV}`, 7]]);
  });
  it('clears the cache when the database has no event pools yet, so tiles fall back to the total', async () => {
    await replaceLocationStock([{ sku: 'A', location: OFFICE, stock: 4 }, { sku: 'A', location: 'event', stock: 7 }]);
    expect(mockDb.runAsync).toHaveBeenCalledWith('DELETE FROM location_stock');
    expect(mockDb.runAsync.mock.calls.some((c) => String(c[0]).startsWith('INSERT'))).toBe(false);
  });
});

describe('adjustPlaceStock', () => {
  it('does nothing before the first per-event pull', async () => {
    mockDb.getFirstAsync.mockResolvedValueOnce({ n: 0 });
    await adjustPlaceStock(OFFICE, [{ productId: 1, delta: -2 }]);
    expect(mockDb.runAsync).not.toHaveBeenCalled();
  });
  it('moves the place count by SKU, allowing a short (negative) count', async () => {
    mockDb.getFirstAsync.mockResolvedValueOnce({ n: 3 }).mockResolvedValueOnce({ sku: 'A' });
    await adjustPlaceStock(`event-${EV}`, [{ productId: 1, delta: -2 }, { productId: 1, delta: -1 }]);
    expect(mockDb.runAsync).toHaveBeenCalledWith(expect.stringContaining('ON CONFLICT(sku, location) DO UPDATE SET stock = stock + excluded.stock'), ['A', `event-${EV}`, -3]);
  });
});

describe('products by place', () => {
  it('reads the place count once the cache is filled', async () => {
    mockDb.getFirstAsync.mockResolvedValueOnce({ n: 2 });
    await getActiveProducts(`event-${EV}`);
    expect(mockDb.getAllAsync).toHaveBeenCalledWith(expect.stringContaining('LEFT JOIN location_stock ls ON ls.sku = p.sku AND ls.location = ?'), [`event-${EV}`]);
  });
  it('an Office sale leaves the all-events total alone', async () => {
    mockDb.getFirstAsync.mockResolvedValueOnce({ n: 0 });
    await decrementStock([{ productId: 1, quantity: 2 }], OFFICE);
    expect(mockDb.runAsync.mock.calls.some((c) => String(c[0]).startsWith('UPDATE products SET stock'))).toBe(false);
  });
  it('an event sale lowers the all-events total too', async () => {
    mockDb.getFirstAsync.mockResolvedValueOnce({ n: 0 });
    await decrementStock([{ productId: 1, quantity: 2 }], `event-${EV}`);
    expect(mockDb.runAsync).toHaveBeenCalledWith('UPDATE products SET stock = stock - ? WHERE id = ?', [2, 1]);
  });
});
