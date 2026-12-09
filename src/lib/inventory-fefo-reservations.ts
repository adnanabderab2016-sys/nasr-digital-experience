import { supabase } from '@/lib/supabase';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const IDEMPOTENCY_KEY = /^[A-Za-z0-9_-]{16,128}$/;
const QUANTITY = /^(?:0|[1-9]\d{0,11})(?:\.\d{1,3})?$/;

export type FefoPage<T> = {
  orders: T[];
  total: number;
  limit: number;
  offset: number;
  has_more: boolean;
  as_of: string;
};

export type ExpiredFefoLot = {
  batch_number: string | null;
  expiry_date: string;
  reserved_quantity: string;
  batch_reserved_quantity: string;
  reservation_matches_batch: boolean;
  reservation_matches_balance: boolean;
  product_id: string;
  item_code: string;
  product_name: string;
  warehouse_id: string;
  warehouse_name: string;
  replacement_available_quantity: string;
};

export type ExpiredFefoOrder = {
  order_id: string;
  order_number: string;
  status: 'confirmed' | 'processing';
  created_at: string;
  expired_reserved_quantity: string;
  expired_lot_count: number;
  affected_product_count: number;
  expired_lots: ExpiredFefoLot[];
};

export type IncompleteReservationLine = {
  product_id: string;
  item_code: string;
  product_name: string;
  ordered_quantity: string;
  reserved_quantity: string;
  missing_quantity: string;
  excess_quantity: string;
  reservation_status: 'short' | 'excess' | 'matched';
  reservation_batch_ledger_matches: boolean;
  reservation_balance_ledger_matches: boolean;
  replacement_available_quantity: string;
};

export type IncompleteReservationOrder = {
  order_id: string;
  order_number: string;
  status: 'confirmed' | 'processing';
  created_at: string;
  ordered_quantity: string;
  reserved_quantity: string;
  missing_quantity: string;
  excess_quantity: string;
  has_shortage: boolean;
  has_excess: boolean;
  affected_product_count: number;
  requires_expired_reallocation: boolean;
  lines: IncompleteReservationLine[];
};

export type FefoMutationResult = {
  order_id: string;
  status: string;
  affected_quantity: string;
  affected_lot_count: number;
  idempotent_replay: boolean;
};

export type FefoReservationAction = 'reallocate' | 'reconcile' | 'release_excess';

function asRecord(value: unknown, label: string): Record<string, unknown> {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    throw new Error('أعاد الخادم استجابة غير صالحة لـ' + label + '.');
  }
  return value as Record<string, unknown>;
}

function text(value: unknown, label: string, maxLength = 512): string {
  if (typeof value !== 'string' || value.length === 0 || value.length > maxLength) {
    throw new Error('أعاد الخادم قيمة نصية غير صالحة لـ' + label + '.');
  }
  return value;
}

function nullableText(value: unknown, label: string, maxLength = 512): string | null {
  if (value === null) return null;
  return text(value, label, maxLength);
}

function uuid(value: unknown, label: string): string {
  const candidate = text(value, label, 64);
  if (!UUID.test(candidate)) throw new Error('أعاد الخادم معرفًا غير صالح لـ' + label + '.');
  return candidate;
}

function quantity(value: unknown, label: string): string {
  const candidate = text(value, label, 32);
  if (!QUANTITY.test(candidate)) throw new Error('أعاد الخادم كمية غير صالحة لـ' + label + '.');
  return candidate;
}

function wholeNumber(value: unknown, label: string, maximum = 1_000_000): number {
  if (typeof value !== 'number' || !Number.isSafeInteger(value) || value < 0 || value > maximum) {
    throw new Error('أعاد الخادم عدادًا غير صالح لـ' + label + '.');
  }
  return value;
}

function timestamp(value: unknown, label: string): string {
  const candidate = text(value, label, 64);
  if (!/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:\d{2})$/.test(candidate) ||
      !Number.isFinite(Date.parse(candidate))) {
    throw new Error('أعاد الخادم وقتًا غير صالح لـ' + label + '.');
  }
  return candidate;
}

function boolean(value: unknown, label: string): boolean {
  if (typeof value !== 'boolean') throw new Error('أعاد الخادم حالة غير صالحة لـ' + label + '.');
  return value;
}

function orderStatus(value: unknown): 'confirmed' | 'processing' {
  if (value !== 'confirmed' && value !== 'processing') {
    throw new Error('أعاد الخادم حالة طلب غير مدعومة.');
  }
  return value;
}

function orderNumber(value: unknown): string {
  if (typeof value === 'string' && value.length > 0 && value.length <= 80) return value;
  if (typeof value === 'number' && Number.isSafeInteger(value) && value >= 0) return String(value);
  throw new Error('أعاد الخادم رقم طلب غير صالح.');
}

function parsePage<T>(
  value: unknown,
  label: string,
  parseOrder: (value: unknown) => T,
  requestedLimit: number,
  requestedOffset: number,
): FefoPage<T> {
  const row = asRecord(value, label);
  if (!Array.isArray(row.orders)) throw new Error('لم يُرجع الخادم قائمة طلبات صالحة لـ' + label + '.');
  const limit = wholeNumber(row.limit, 'حد الصفحة', 100);
  const offset = wholeNumber(row.offset, 'إزاحة الصفحة', 1_000_000);
  if (limit !== requestedLimit || offset !== requestedOffset || limit < 1) {
    throw new Error('تعارضت بيانات ترقيم صفحة ' + label + ' مع الطلب المرسل.');
  }
  const total = wholeNumber(row.total, 'إجمالي السجلات');
  const orders = row.orders.map(parseOrder);
  const hasMore = boolean(row.has_more, 'وجود صفحات أخرى');
  if (hasMore !== (total > offset + limit) || (orders.length > limit) || offset + orders.length > total) {
    throw new Error('أعاد الخادم بيانات ترقيم غير متسقة لـ' + label + '.');
  }
  return {
    orders,
    total,
    limit,
    offset,
    has_more: hasMore,
    as_of: timestamp(row.as_of, 'وقت لقطة ' + label),
  };
}

function parseExpiredLot(value: unknown): ExpiredFefoLot {
  const row = asRecord(value, 'تفاصيل الدفعة المنتهية');
  const expiry = text(row.expiry_date, 'تاريخ انتهاء الدفعة', 10);
  const normalizedExpiry = /^\d{4}-\d{2}-\d{2}$/.test(expiry) ? new Date(expiry + 'T00:00:00Z') : null;
  if (!normalizedExpiry || !Number.isFinite(normalizedExpiry.getTime()) || normalizedExpiry.toISOString().slice(0, 10) !== expiry) {
    throw new Error('أعاد الخادم تاريخ انتهاء دفعة غير صالح.');
  }
  return {
    batch_number: nullableText(row.batch_number, 'رقم الدفعة', 128),
    expiry_date: expiry,
    reserved_quantity: quantity(row.reserved_quantity, 'كمية الحجز المنتهي'),
    batch_reserved_quantity: quantity(row.batch_reserved_quantity, 'إجمالي حجز الدفعة'),
    reservation_matches_batch: boolean(row.reservation_matches_batch, 'تطابق حركات الدفعة'),
    reservation_matches_balance: boolean(row.reservation_matches_balance, 'تطابق رصيد المستودع'),
    product_id: uuid(row.product_id, 'الصنف'),
    item_code: text(row.item_code, 'رمز الصنف', 128),
    product_name: text(row.product_name, 'اسم الصنف', 256),
    warehouse_id: uuid(row.warehouse_id, 'المستودع'),
    warehouse_name: text(row.warehouse_name, 'اسم المستودع', 256),
    replacement_available_quantity: quantity(row.replacement_available_quantity, 'كمية البديل المتاحة'),
  };
}

function parseExpiredOrder(value: unknown): ExpiredFefoOrder {
  const row = asRecord(value, 'طلب بحجز منتهي');
  if (!Array.isArray(row.expired_lots) || row.expired_lots.length === 0) {
    throw new Error('أعاد الخادم طلبًا بلا تفاصيل دفعات منتهية.');
  }
  return {
    order_id: uuid(row.order_id, 'الطلب'),
    order_number: orderNumber(row.order_number),
    status: orderStatus(row.status),
    created_at: timestamp(row.created_at, 'وقت إنشاء الطلب'),
    expired_reserved_quantity: quantity(row.expired_reserved_quantity, 'إجمالي الحجز المنتهي'),
    expired_lot_count: wholeNumber(row.expired_lot_count, 'عدد الدفعات المنتهية', 100_000),
    affected_product_count: wholeNumber(row.affected_product_count, 'عدد الأصناف المتأثرة', 100_000),
    expired_lots: row.expired_lots.map(parseExpiredLot),
  };
}

function parseIncompleteLine(value: unknown): IncompleteReservationLine {
  const row = asRecord(value, 'سطر حجز غير مكتمل');
  const status = row.reservation_status;
  if (status !== 'short' && status !== 'excess' && status !== 'matched') {
    throw new Error('أعاد الخادم حالة حجز صنف غير صالحة.');
  }
  return {
    product_id: uuid(row.product_id, 'الصنف'),
    item_code: text(row.item_code, 'رمز الصنف', 128),
    product_name: text(row.product_name, 'اسم الصنف', 256),
    ordered_quantity: quantity(row.ordered_quantity, 'الكمية المطلوبة'),
    reserved_quantity: quantity(row.reserved_quantity, 'الكمية المحجوزة'),
    missing_quantity: quantity(row.missing_quantity, 'الكمية الناقصة'),
    excess_quantity: quantity(row.excess_quantity, 'الكمية الزائدة'),
    reservation_status: status,
    reservation_batch_ledger_matches: boolean(row.reservation_batch_ledger_matches, 'تطابق سجل حركات الحجز'),
    reservation_balance_ledger_matches: boolean(row.reservation_balance_ledger_matches, 'تطابق رصيد المستودع مع سجل الحجز'),
    replacement_available_quantity: quantity(row.replacement_available_quantity, 'كمية البديل المتاحة'),
  };
}

function parseIncompleteOrder(value: unknown): IncompleteReservationOrder {
  const row = asRecord(value, 'طلب بحجز غير مكتمل');
  if (!Array.isArray(row.lines) || row.lines.length === 0) {
    throw new Error('أعاد الخادم طلبًا بلا تفاصيل أصناف الحجز.');
  }
  return {
    order_id: uuid(row.order_id, 'الطلب'),
    order_number: orderNumber(row.order_number),
    status: orderStatus(row.status),
    created_at: timestamp(row.created_at, 'وقت إنشاء الطلب'),
    ordered_quantity: quantity(row.ordered_quantity, 'الكمية المطلوبة'),
    reserved_quantity: quantity(row.reserved_quantity, 'الكمية المحجوزة'),
    missing_quantity: quantity(row.missing_quantity, 'إجمالي النقص'),
    excess_quantity: quantity(row.excess_quantity, 'إجمالي الزيادة'),
    has_shortage: boolean(row.has_shortage, 'وجود نقص'),
    has_excess: boolean(row.has_excess, 'وجود زيادة'),
    affected_product_count: wholeNumber(row.affected_product_count, 'عدد الأصناف المتأثرة', 100_000),
    requires_expired_reallocation: boolean(row.requires_expired_reallocation, 'الحاجة لإعادة توزيع دفعة منتهية'),
    lines: row.lines.map(parseIncompleteLine),
  };
}

function validatePage(limit: number, offset: number) {
  if (!Number.isSafeInteger(limit) || limit < 1 || limit > 100 ||
      !Number.isSafeInteger(offset) || offset < 0 || offset > 1_000_000) {
    throw new Error('حد الصفحة أو إزاحتها خارج النطاق المسموح.');
  }
}

export async function listExpiredFefoReservations(limit = 20, offset = 0): Promise<FefoPage<ExpiredFefoOrder>> {
  validatePage(limit, offset);
  const { data, error } = await supabase.rpc('list_orders_with_expired_fefo_reservations', {
    p_limit: limit,
    p_offset: offset,
  });
  if (error) throw new Error(error.message || 'تعذر تحميل أوامر الحجوزات المنتهية.');
  return parsePage(data, 'الحجوزات المنتهية', parseExpiredOrder, limit, offset);
}

export async function listIncompleteInventoryReservations(limit = 20, offset = 0): Promise<FefoPage<IncompleteReservationOrder>> {
  validatePage(limit, offset);
  const { data, error } = await supabase.rpc('list_orders_with_incomplete_inventory_reservations', {
    p_limit: limit,
    p_offset: offset,
  });
  if (error) throw new Error(error.message || 'تعذر تحميل أوامر الحجز غير المتطابق.');
  return parsePage(data, 'الحجوزات غير المتطابقة', parseIncompleteOrder, limit, offset);
}

function validateCommand(orderId: string, idempotencyKey: string, reason: string) {
  if (!UUID.test(orderId)) throw new Error('معرف الطلب المحدد غير صالح.');
  if (!IDEMPOTENCY_KEY.test(idempotencyKey)) throw new Error('مفتاح تكرار عملية الحجز غير صالح.');
  if (typeof reason !== 'string' || reason.trim().length < 1 || reason.trim().length > 500) {
    throw new Error('سبب المعالجة مطلوب وبحد أقصى 500 حرف.');
  }
}

function mutationQuantity(value: unknown): string {
  if (typeof value === 'number' && Number.isFinite(value) && value >= 0 && value <= 999_999_999_999.999) {
    return quantity(String(value), 'كمية المعالجة');
  }
  return quantity(value, 'كمية المعالجة');
}

function parseMutation(value: unknown, orderId: string, expectedStatus: string, quantityKey: string, lotCountKey: string, allowedStatuses: readonly string[]): FefoMutationResult {
  const row = asRecord(value, 'نتيجة معالجة الحجز');
  const resultOrderId = uuid(row.order_id, 'الطلب المعالج');
  if (resultOrderId !== orderId || row[quantityKey] === undefined) {
    throw new Error('لم تطابق نتيجة المعالجة الطلب المحدد.');
  }
  if (row[expectedStatus] !== undefined && typeof row[expectedStatus] !== 'string') {
    throw new Error('أعاد الخادم حالة معالجة غير صالحة.');
  }
  const status = text(row[expectedStatus], 'حالة المعالجة', 64);
  if (!allowedStatuses.includes(status)) throw new Error('أعاد الخادم حالة معالجة غير متوقعة.');
  return {
    order_id: resultOrderId,
    status,
    affected_quantity: mutationQuantity(row[quantityKey]),
    affected_lot_count: wholeNumber(row[lotCountKey], 'عدد الدفعات المعالجة', 100_000),
    idempotent_replay: boolean(row.idempotent_replay, 'حالة إعادة الطلب'),
  };
}

export async function reallocateExpiredOrderReservations(orderId: string, idempotencyKey: string, reason: string): Promise<FefoMutationResult> {
  validateCommand(orderId, idempotencyKey, reason);
  const { data, error } = await supabase.rpc('reallocate_expired_order_reservations', {
    p_order_id: orderId,
    p_idempotency_key: idempotencyKey,
    p_reason: reason.trim(),
  });
  if (error) throw new Error(error.message || 'رفض الخادم إعادة توزيع الحجز المنتهي.');
  return parseMutation(data, orderId, 'reallocation_status', 'reallocated_quantity', 'replacement_lot_count', ['reallocated', 'no_expired_reservations']);
}

export async function reconcileIncompleteOrderReservations(orderId: string, idempotencyKey: string, reason: string): Promise<FefoMutationResult> {
  validateCommand(orderId, idempotencyKey, reason);
  const { data, error } = await supabase.rpc('reconcile_incomplete_order_reservations', {
    p_order_id: orderId,
    p_idempotency_key: idempotencyKey,
    p_reason: reason.trim(),
  });
  if (error) throw new Error(error.message || 'رفض الخادم استكمال الحجز الناقص.');
  return parseMutation(data, orderId, 'reconciliation_status', 'reconciled_quantity', 'allocation_lot_count', ['reconciled', 'no_shortage_to_fill', 'already_complete']);
}

export async function releaseExcessOrderReservations(orderId: string, idempotencyKey: string, reason: string): Promise<FefoMutationResult> {
  validateCommand(orderId, idempotencyKey, reason);
  const { data, error } = await supabase.rpc('release_excess_order_reservations', {
    p_order_id: orderId,
    p_idempotency_key: idempotencyKey,
    p_reason: reason.trim(),
  });
  if (error) throw new Error(error.message || 'رفض الخادم تحرير الحجز الزائد.');
  return parseMutation(data, orderId, 'release_status', 'released_quantity', 'released_lot_count', ['excess_released', 'no_excess_to_release', 'already_matched']);
}
