// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, waitFor } from '@testing-library/react';

const mocks = vi.hoisted(() => ({
  products: vi.fn(),
  stock: vi.fn(),
  listExpired: vi.fn(),
  listIncomplete: vi.fn(),
  reallocate: vi.fn(),
  reconcile: vi.fn(),
  releaseExcess: vi.fn(),
}));
vi.mock('@/lib/api', () => ({
  fetchInventoryBatchProducts: mocks.products,
  fetchInventoryBatchStock: mocks.stock,
}));
vi.mock('@/lib/inventory-fefo-reservations', () => ({
  listExpiredFefoReservations: mocks.listExpired,
  listIncompleteInventoryReservations: mocks.listIncomplete,
  reallocateExpiredOrderReservations: mocks.reallocate,
  reconcileIncompleteOrderReservations: mocks.reconcile,
  releaseExcessOrderReservations: mocks.releaseExcess,
}));
import { InventoryBatchTracePanel } from './InventoryBatchTracePanel';

const warehouse = 'd0000000-0000-0000-0000-000000000001';
const product = 'a1000000-0000-0000-0000-000000000001';
const order = 'b1000000-0000-0000-0000-000000000001';
const asOf = '2026-12-01T03:00:00.000Z';
const page = <T,>(orders: T[]) => ({
  orders,
  total: orders.length,
  limit: 20,
  offset: 0,
  has_more: false,
  as_of: asOf,
});

const expiredOrder = {
  order_id: order,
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
    product_id: product,
    item_code: 'SKU-01',
    product_name: 'سكر أبيض',
    warehouse_id: warehouse,
    warehouse_name: 'المخزن الرئيسي',
    replacement_available_quantity: '5.000',
  }],
};
const incompleteOrder = {
  order_id: order,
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
    product_id: product,
    item_code: 'SKU-01',
    product_name: 'سكر أبيض',
    ordered_quantity: '5.000',
    reserved_quantity: '3.000',
    missing_quantity: '2.000',
    excess_quantity: '0.000',
    reservation_status: 'short',
    reservation_batch_ledger_matches: true,
    reservation_balance_ledger_matches: true,
    replacement_available_quantity: '5.000',
  }],
};

beforeEach(() => {
  mocks.products.mockReset().mockResolvedValue([{
    product_id: product, item_code: 'SKU-01', product_name: 'سكر أبيض', unit: 'كرتون',
  }]);
  mocks.stock.mockReset().mockResolvedValue({
    product_id: product,
    warehouse_id: warehouse,
    quantity_on_hand: 5,
    quantity_reserved: 1,
    quantity_available: 4,
    as_of: asOf,
    lots: [
      {
        id: 'a1000000-0000-0000-0000-000000000010',
        batch_number: 'LOT-01',
        expiry_date: '2026-12-01',
        received_at: '2026-10-01T00:00:00Z',
        quantity_on_hand: 2,
        quantity_reserved: 1,
        quantity_available: 1,
        source_type: 'purchase_receipt',
        expired: false,
      },
      {
        id: 'a1000000-0000-0000-0000-000000000011',
        batch_number: null,
        expiry_date: null,
        received_at: '2026-09-01T00:00:00Z',
        quantity_on_hand: 3,
        quantity_reserved: 0,
        quantity_available: 3,
        source_type: 'legacy_unattributed',
        expired: false,
      },
    ],
  });
  mocks.listExpired.mockReset().mockResolvedValue(page([]));
  mocks.listIncomplete.mockReset().mockResolvedValue(page([]));
  mocks.reallocate.mockReset().mockResolvedValue({
    order_id: order, status: 'reallocated', affected_quantity: '2.000',
    affected_lot_count: 1, idempotent_replay: false,
  });
  mocks.reconcile.mockReset().mockResolvedValue({
    order_id: order, status: 'reconciled', affected_quantity: '2.000',
    affected_lot_count: 1, idempotent_replay: false,
  });
  mocks.releaseExcess.mockReset().mockResolvedValue({
    order_id: order, status: 'excess_released', affected_quantity: '2.000',
    affected_lot_count: 1, idempotent_replay: false,
  });
  vi.stubGlobal('confirm', vi.fn(() => true));
  vi.stubGlobal('crypto', { randomUUID: () => '12345678-1234-4123-8123-123456789abc' });
});

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  vi.clearAllMocks();
});

describe('InventoryBatchTracePanel FEFO operator workflow', () => {
  it('keeps the operational worklists hidden from non-manager staff', async () => {
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" />);
    expect(await screen.findByText('LOT-01')).toBeTruthy();
    expect(screen.getByText('غير منسوب')).toBeTruthy();
    expect(screen.getByText('رصيد قديم غير منسوب')).toBeTruthy();
    expect(screen.getByText('2026-12-01')).toBeTruthy();
    expect(mocks.stock).toHaveBeenCalledWith(product, warehouse);
    expect(screen.queryByRole('region', { name: 'معالجة حجوزات الطلبات' })).toBeNull();
    expect(mocks.listExpired).not.toHaveBeenCalled();
    expect(mocks.listIncomplete).not.toHaveBeenCalled();
  });


  it('retains the existing authorization failure and retry behavior for batch reads', async () => {
    mocks.products
      .mockRejectedValueOnce(new Error('inventory.read_balance capability required'))
      .mockResolvedValueOnce([]);
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" />);
    expect(await screen.findByText('inventory.read_balance capability required')).toBeTruthy();
    const retry = screen.getByRole('button', { name: 'إعادة محاولة تحميل الدفعات' });
    fireEvent.click(retry);
    await waitFor(() => expect(mocks.products).toHaveBeenCalledTimes(2));
  });

  it('reallocates an expired reservation only after a reason and server confirmation', async () => {
    mocks.listExpired.mockResolvedValue(page([expiredOrder]));
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" canManage />);
    expect(await screen.findByText('LOT-OLD')).toBeTruthy();
    const action = screen.getByRole('button', { name: 'إعادة توزيع الحجز على دفعات صالحة' });
    expect((action as HTMLButtonElement).disabled).toBe(true);
    fireEvent.change(screen.getByLabelText(/سبب المعالجة/), {
      target: { value: 'استبدال دفعة منتهية بعد مراجعة المخزون' },
    });
    expect((action as HTMLButtonElement).disabled).toBe(false);
    fireEvent.click(action);
    await waitFor(() => expect(mocks.reallocate).toHaveBeenCalledTimes(1));
    expect(mocks.reallocate).toHaveBeenCalledWith(
      order,
      'fefo-12345678123441238123123456789abc',
      'استبدال دفعة منتهية بعد مراجعة المخزون',
    );
    expect(await screen.findByText(/تمت إعادة توزيع الحجز المنتهي/)).toBeTruthy();
    expect(mocks.listExpired).toHaveBeenCalledTimes(2);
    expect(mocks.stock).toHaveBeenCalledTimes(2);
  });

  it('aggregates expired reservations by product before enabling reallocation', async () => {
    const baseLot = expiredOrder.expired_lots[0];
    mocks.listExpired.mockResolvedValue(page([{
      ...expiredOrder,
      expired_lot_count: 2,
      expired_reserved_quantity: '4.000',
      expired_lots: [
        { ...baseLot, batch_number: 'LOT-A', reserved_quantity: '2.000', replacement_available_quantity: '3.000' },
        { ...baseLot, batch_number: 'LOT-B', reserved_quantity: '2.000', replacement_available_quantity: '3.000' },
      ],
    }]));
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" canManage />);
    expect(await screen.findByText(/لا يظهر بديل صالح/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'إعادة توزيع الحجز على دفعات صالحة' }) as HTMLButtonElement).disabled).toBe(true);
    expect(mocks.reallocate).not.toHaveBeenCalled();
  });

  it('withholds expired-reservation reallocation when replacement stock cannot cover the entire reservation', async () => {
    mocks.listExpired.mockResolvedValue(page([{
      ...expiredOrder,
      expired_lots: [{
        ...expiredOrder.expired_lots[0],
        reserved_quantity: '2.000',
        replacement_available_quantity: '1.000',
      }],
    }]));
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" canManage />);
    expect(await screen.findByText(/لا يظهر بديل صالح/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'إعادة توزيع الحجز على دفعات صالحة' }) as HTMLButtonElement).disabled).toBe(true);
    expect(mocks.reallocate).not.toHaveBeenCalled();
  });

  it('does not expose a repair action when the movement ledger does not match batch balances', async () => {
    mocks.listExpired.mockResolvedValue(page([{
      ...expiredOrder,
      expired_lots: [{
        ...expiredOrder.expired_lots[0],
        reservation_matches_batch: false,
      }],
    }]));
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" canManage />);
    expect(await screen.findByText(/لم يتطابق سجل الحركات/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'إعادة توزيع الحجز على دفعات صالحة' }) as HTMLButtonElement).disabled).toBe(true);
    expect(mocks.reallocate).not.toHaveBeenCalled();
  });

  it('allows the shortage repair action through the existing worklist and refreshes after confirmation', async () => {
    mocks.listIncomplete.mockResolvedValue(page([incompleteOrder]));
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" canManage />);
    expect(await screen.findByText(/SO-1001/)).toBeTruthy();
    fireEvent.change(screen.getByLabelText(/سبب المعالجة/), {
      target: { value: 'استكمال الكمية بعد مراجعة الحجز' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'استكمال الحجز الناقص' }));
    await waitFor(() => expect(mocks.reconcile).toHaveBeenCalledWith(
      order,
      'fefo-12345678123441238123123456789abc',
      'استكمال الكمية بعد مراجعة الحجز',
    ));
    expect(await screen.findByText(/تم استكمال الحجز الناقص/)).toBeTruthy();
    expect(mocks.listIncomplete).toHaveBeenCalledTimes(2);
  });

  it('blocks shortage and excess actions when aggregate warehouse balance parity is false', async () => {
    mocks.listIncomplete.mockResolvedValue(page([{
      ...incompleteOrder,
      has_excess: true,
      excess_quantity: '1.000',
      lines: [{
        ...incompleteOrder.lines[0],
        excess_quantity: '1.000',
        reservation_balance_ledger_matches: false,
      }],
    }]));
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" canManage />);
    expect(await screen.findByText(/يوجد اختلاف في سجل الدفعات أو الحركات/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'استكمال الحجز الناقص' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'تحرير الحجز الزائد مع حفظ أقدم دفعة' }) as HTMLButtonElement).disabled).toBe(true);
    expect(mocks.reconcile).not.toHaveBeenCalled();
    expect(mocks.releaseExcess).not.toHaveBeenCalled();
  });

  it('withholds shortage and excess actions until expired reservations are reallocated', async () => {
    mocks.listIncomplete.mockResolvedValue(page([{
      ...incompleteOrder,
      has_excess: true,
      requires_expired_reallocation: true,
      lines: [{
        ...incompleteOrder.lines[0],
        missing_quantity: '2.000',
        excess_quantity: '1.000',
        reservation_status: 'short',
      }],
    }]));
    render(<InventoryBatchTracePanel warehouseId={warehouse} warehouseName="الرئيسي" canManage />);
    expect(await screen.findByText(/ابدأ بإعادة توزيع الدفعات المنتهية/)).toBeTruthy();
    expect((screen.getByRole('button', { name: 'استكمال الحجز الناقص' }) as HTMLButtonElement).disabled).toBe(true);
    expect((screen.getByRole('button', { name: 'تحرير الحجز الزائد مع حفظ أقدم دفعة' }) as HTMLButtonElement).disabled).toBe(true);
    expect(mocks.reconcile).not.toHaveBeenCalled();
    expect(mocks.releaseExcess).not.toHaveBeenCalled();
  });
});
