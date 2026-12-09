import { beforeEach, describe, expect, it, vi } from 'vitest';

const mocks = vi.hoisted(() => ({ rpc: vi.fn() }));
vi.mock('@/lib/supabase', () => ({ supabase: { rpc: mocks.rpc } }));

import {
  listExpiredFefoReservations,
  listIncompleteInventoryReservations,
  reallocateExpiredOrderReservations,
  reconcileIncompleteOrderReservations,
  releaseExcessOrderReservations,
} from './inventory-fefo-reservations';

const orderId = 'b1000000-0000-0000-0000-000000000001';
const productId = 'a1000000-0000-0000-0000-000000000001';
const warehouseId = 'd0000000-0000-0000-0000-000000000001';
const asOf = '2026-12-01T03:00:00.000Z';

beforeEach(() => mocks.rpc.mockReset());

describe('FEFO reservation RPC client contracts', () => {
  it('loads an expired reservation page with safe, typed batch fields', async () => {
    mocks.rpc.mockResolvedValue({
      data: {
        orders: [{
          order_id: orderId,
          order_number: 'SO-1001',
          status: 'confirmed',
          created_at: '2026-11-30T10:00:00.000Z',
          expired_reserved_quantity: '2.000',
          expired_lot_count: 1,
          affected_product_count: 1,
          expired_lots: [{
            batch_number: 'LOT-OLD',
            expiry_date: '2026-11-30',
            reserved_quantity: '2.000',
            batch_reserved_quantity: '2.000',
            reservation_matches_batch: true,
            reservation_matches_balance: true,
            product_id: productId,
            item_code: 'SKU-01',
            product_name: 'سكر أبيض',
            warehouse_id: warehouseId,
            warehouse_name: 'المخزن الرئيسي',
            replacement_available_quantity: '5.000',
          }],
        }],
        total: 1,
        limit: 20,
        offset: 0,
        has_more: false,
        as_of: asOf,
      },
      error: null,
    });
    const result = await listExpiredFefoReservations(20, 0);
    expect(result.total).toBe(1);
    expect(result.orders[0].expired_lots[0].reservation_matches_balance).toBe(true);
    expect(mocks.rpc).toHaveBeenCalledWith('list_orders_with_expired_fefo_reservations', {
      p_limit: 20,
      p_offset: 0,
    });
  });

  it('rejects inconsistent list pagination rather than displaying stale or partial pages', async () => {
    mocks.rpc.mockResolvedValue({
      data: { orders: [], total: 30, limit: 20, offset: 20, has_more: false, as_of: asOf },
      error: null,
    });
    await expect(listIncompleteInventoryReservations(20, 0)).rejects.toThrow(/تعارضت بيانات ترقيم/);
  });

  it('parses incomplete-order lines and withholds mutation when ledger parity is false', async () => {
    mocks.rpc.mockResolvedValue({
      data: {
        orders: [{
          order_id: orderId,
          order_number: 'SO-1001',
          status: 'processing',
          created_at: '2026-11-30T10:00:00.000Z',
          ordered_quantity: '5.000',
          reserved_quantity: '3.000',
          missing_quantity: '2.000',
          excess_quantity: '0.000',
          has_shortage: true,
          has_excess: false,
          affected_product_count: 1,
          requires_expired_reallocation: false,
          lines: [{
            product_id: productId,
            item_code: 'SKU-01',
            product_name: 'سكر أبيض',
            ordered_quantity: '5.000',
            reserved_quantity: '3.000',
            missing_quantity: '2.000',
            excess_quantity: '0.000',
            reservation_status: 'short',
            reservation_batch_ledger_matches: true,
            reservation_balance_ledger_matches: false,
            replacement_available_quantity: '5.000',
          }],
        }],
        total: 1,
        limit: 20,
        offset: 0,
        has_more: false,
        as_of: asOf,
      },
      error: null,
    });
    const result = await listIncompleteInventoryReservations();
    expect(result.orders[0].has_shortage).toBe(true);
    expect(result.orders[0].lines[0].reservation_batch_ledger_matches).toBe(true);
    expect(result.orders[0].lines[0].reservation_balance_ledger_matches).toBe(false);
  });

  it('sends a UUID, stable idempotency key and mandatory reason to each mutation contract', async () => {
    mocks.rpc
      .mockResolvedValueOnce({
        data: {
          order_id: orderId,
          reallocation_status: 'reallocated',
          reallocated_quantity: 2,
          replacement_lot_count: 1,
          idempotent_replay: false,
        },
        error: null,
      })
      .mockResolvedValueOnce({
        data: {
          order_id: orderId,
          reconciliation_status: 'reconciled',
          reconciled_quantity: 1.5,
          allocation_lot_count: 2,
          idempotent_replay: true,
        },
        error: null,
      })
      .mockResolvedValueOnce({
        data: {
          order_id: orderId,
          release_status: 'excess_released',
          released_quantity: '0.500',
          released_lot_count: 1,
          idempotent_replay: false,
        },
        error: null,
      });
    const key = 'fefo-12345678123441238123123456789abc';
    const reason = 'تصحيح حجز بعد مراجعة المستودع';
    const expired = await reallocateExpiredOrderReservations(orderId, key, reason);
    const shortage = await reconcileIncompleteOrderReservations(orderId, key, reason);
    const excess = await releaseExcessOrderReservations(orderId, key, reason);
    expect(expired.affected_quantity).toBe('2');
    expect(shortage.affected_quantity).toBe('1.5');
    expect(shortage.idempotent_replay).toBe(true);
    expect(excess.affected_quantity).toBe('0.500');
    expect(mocks.rpc.mock.calls).toEqual([
      ['reallocate_expired_order_reservations', { p_order_id: orderId, p_idempotency_key: key, p_reason: reason }],
      ['reconcile_incomplete_order_reservations', { p_order_id: orderId, p_idempotency_key: key, p_reason: reason }],
      ['release_excess_order_reservations', { p_order_id: orderId, p_idempotency_key: key, p_reason: reason }],
    ]);
  });

  it('rejects invalid action identity and missing reason before any RPC call', async () => {
    await expect(reallocateExpiredOrderReservations('not-a-uuid', 'fefo-1234567890123456', 'سبب صالح')).rejects.toThrow(/معرف الطلب/);
    await expect(reconcileIncompleteOrderReservations(orderId, 'fefo-1234567890123456', '   ')).rejects.toThrow(/سبب المعالجة/);
    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it('surfaces the server denial and does not invent a successful result', async () => {
    mocks.rpc.mockResolvedValue({ data: null, error: { message: 'warehouse-scoped reservation reconciliation authority is required' } });
    await expect(reconcileIncompleteOrderReservations(
      orderId,
      'fefo-1234567890123456',
      'مراجعة سبب عدم تطابق الحجز',
    )).rejects.toThrow(/warehouse-scoped reservation reconciliation authority is required/);
  });
});
