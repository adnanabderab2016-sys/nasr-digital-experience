import { useEffect, useRef, useState } from 'react';
import { AlertTriangle, Boxes, RefreshCw, ShieldCheck, Wrench } from 'lucide-react';
import {
  fetchInventoryBatchProducts,
  fetchInventoryBatchStock,
  type InventoryBatchProductOption,
  type InventoryBatchStockSnapshot,
} from '@/lib/api';
import {
  listExpiredFefoReservations,
  listIncompleteInventoryReservations,
  reallocateExpiredOrderReservations,
  reconcileIncompleteOrderReservations,
  releaseExcessOrderReservations,
  type ExpiredFefoLot,
  type ExpiredFefoOrder,
  type FefoPage,
  type IncompleteReservationOrder,
  type FefoReservationAction,
} from '@/lib/inventory-fefo-reservations';

const PAGE_SIZE = 20;
const toMilliUnits = (value: string): bigint => {
  const [whole, fraction = ''] = value.split('.');
  return BigInt(whole) * 1000n + BigInt((fraction + '000').slice(0, 3));
};
const hasCompleteReplacementCoverage = (lots: ExpiredFefoLot[]) => {
  const byProduct = new Map<string, { demand: bigint; available: bigint }>();
  for (const lot of lots) {
    const available = toMilliUnits(lot.replacement_available_quantity);
    const demand = toMilliUnits(lot.reserved_quantity);
    const current = byProduct.get(lot.product_id);
    if (current) {
      if (current.available !== available) return false;
      current.demand += demand;
    } else {
      byProduct.set(lot.product_id, { demand, available });
    }
  }
  return [...byProduct.values()].every((entry) => entry.available >= entry.demand);
};
const qty = (value: string | number) => new Intl.NumberFormat('ar-YE', { maximumFractionDigits: 3 }).format(Number(value));
const source = (kind: InventoryBatchStockSnapshot['lots'][number]['source_type']) => ({
  purchase_receipt: 'استلام شراء',
  inventory_transfer: 'نقل مستودع',
  unattributed_balance_increase: 'زيادة غير منسوبة',
  legacy_unattributed: 'رصيد قديم غير منسوب',
}[kind]);

function makeIdempotencyKey() {
  return 'fefo-' + globalThis.crypto.randomUUID().replace(/-/g, '');
}

function actionLabel(action: FefoReservationAction) {
  if (action === 'reallocate') return 'إعادة توزيع الدفعات المنتهية';
  if (action === 'reconcile') return 'استكمال الحجز الناقص';
  return 'تحرير الحجز الزائد';
}

function mutationStatusLabel(status: string) {
  const labels: Record<string, string> = {
    reallocated: 'تمت إعادة توزيع الحجز المنتهي',
    no_expired_reservations: 'لم يعد هناك حجز على دفعات منتهية',
    reconciled: 'تم استكمال الحجز الناقص',
    no_shortage_to_fill: 'لم يعد هناك نقص في الحجز',
    already_complete: 'الحجز مكتمل بالفعل',
    excess_released: 'تم تحرير الحجز الزائد',
    no_excess_to_release: 'لم تعد هناك كمية حجز زائدة',
    already_matched: 'الحجز متطابق بالفعل',
  };
  return labels[status] ?? 'أكد الخادم استلام نتيجة المعالجة';
}

export function InventoryBatchTracePanel({
  warehouseId,
  warehouseName,
  canManage = false,
}: {
  warehouseId: string;
  warehouseName: string;
  canManage?: boolean;
}) {
  const [products, setProducts] = useState<InventoryBatchProductOption[]>([]);
  const [productId, setProductId] = useState('');
  const [snapshot, setSnapshot] = useState<InventoryBatchStockSnapshot | null>(null);
  const [loadingProducts, setLoadingProducts] = useState(false);
  const [loadingLots, setLoadingLots] = useState(false);
  const [error, setError] = useState('');
  const [retry, setRetry] = useState(0);
  const [lotsRefresh, setLotsRefresh] = useState(0);

  const [expiredPageIndex, setExpiredPageIndex] = useState(0);
  const [incompletePageIndex, setIncompletePageIndex] = useState(0);
  const [expiredPage, setExpiredPage] = useState<FefoPage<ExpiredFefoOrder> | null>(null);
  const [incompletePage, setIncompletePage] = useState<FefoPage<IncompleteReservationOrder> | null>(null);
  const [worklistLoading, setWorklistLoading] = useState(false);
  const [worklistError, setWorklistError] = useState('');
  const [worklistRetry, setWorklistRetry] = useState(0);
  const [reason, setReason] = useState('');
  const [actionBusy, setActionBusy] = useState<string | null>(null);
  const [actionNotice, setActionNotice] = useState('');
  const pendingKeys = useRef(new Map<string, string>());
  const worklistSequence = useRef(0);

  useEffect(() => {
    let active = true;
    setProducts([]);
    setProductId('');
    setSnapshot(null);
    setError('');
    if (!warehouseId) return () => { active = false; };
    setLoadingProducts(true);
    void fetchInventoryBatchProducts(warehouseId)
      .then((items) => {
        if (active) {
          setProducts(items);
          setProductId(items[0]?.product_id ?? '');
        }
      })
      .catch((cause: unknown) => {
        if (active) setError(cause instanceof Error ? cause.message : 'تعذر تحميل أصناف الدفعات.');
      })
      .finally(() => {
        if (active) setLoadingProducts(false);
      });
    return () => { active = false; };
  }, [warehouseId, retry]);

  useEffect(() => {
    let active = true;
    setSnapshot(null);
    if (!warehouseId || !productId) return () => { active = false; };
    setLoadingLots(true);
    setError('');
    void fetchInventoryBatchStock(productId, warehouseId)
      .then((value) => {
        if (active) setSnapshot(value);
      })
      .catch((cause: unknown) => {
        if (active) setError(cause instanceof Error ? cause.message : 'تعذر تحميل دفعات الصنف.');
      })
      .finally(() => {
        if (active) setLoadingLots(false);
      });
    return () => { active = false; };
  }, [warehouseId, productId, retry, lotsRefresh]);

  useEffect(() => {
    const sequence = ++worklistSequence.current;
    let active = true;
    if (!canManage || !warehouseId) {
      setExpiredPage(null);
      setIncompletePage(null);
      setWorklistLoading(false);
      return () => {
        active = false;
        worklistSequence.current += 1;
      };
    }
    setWorklistLoading(true);
    setWorklistError('');
    setExpiredPage(null);
    setIncompletePage(null);
    void Promise.all([
      listExpiredFefoReservations(PAGE_SIZE, expiredPageIndex * PAGE_SIZE),
      listIncompleteInventoryReservations(PAGE_SIZE, incompletePageIndex * PAGE_SIZE),
    ])
      .then(([expired, incomplete]) => {
        if (!active || sequence !== worklistSequence.current) return;
        setExpiredPage(expired);
        setIncompletePage(incomplete);
      })
      .catch((cause: unknown) => {
        if (!active || sequence !== worklistSequence.current) return;
        setWorklistError(cause instanceof Error ? cause.message : 'تعذر تحميل أوامر معالجة الحجوزات.');
      })
      .finally(() => {
        if (active && sequence === worklistSequence.current) setWorklistLoading(false);
      });
    return () => {
      active = false;
      worklistSequence.current += 1;
    };
  }, [canManage, warehouseId, expiredPageIndex, incompletePageIndex, worklistRetry]);

  const expiredCount = snapshot?.lots.filter((lot) => lot.expired).length ?? 0;

  async function performAction(orderId: string, orderNumber: string, action: FefoReservationAction) {
    const trimmedReason = reason.trim();
    if (!trimmedReason) {
      setWorklistError('اكتب سبب المعالجة قبل تنفيذ إجراء الحجز.');
      return;
    }
    if (trimmedReason.length > 500 || actionBusy) return;
    const signature = JSON.stringify([orderId, action, trimmedReason]);
    let key = pendingKeys.current.get(signature);
    if (!key) {
      key = makeIdempotencyKey();
      pendingKeys.current.set(signature, key);
    }
    const confirmed = window.confirm(
      'تأكيد ' + actionLabel(action) + ' للطلب ' + orderNumber +
      '؟\nسيعيد الخادم التحقق من صلاحية المستخدم ونطاق المستودعات وسلامة سجل الحركات قبل أي تعديل.',
    );
    if (!confirmed) return;

    setActionBusy(signature);
    setWorklistError('');
    setActionNotice('');
    try {
      let result;
      if (action === 'reallocate') {
        result = await reallocateExpiredOrderReservations(orderId, key, trimmedReason);
      } else if (action === 'reconcile') {
        result = await reconcileIncompleteOrderReservations(orderId, key, trimmedReason);
      } else {
        result = await releaseExcessOrderReservations(orderId, key, trimmedReason);
      }
      pendingKeys.current.delete(signature);
      setActionNotice(
        mutationStatusLabel(result.status) + ' — ' +
        (result.idempotent_replay ? 'استرجاع نتيجة العملية السابقة دون تكرارها' : 'نتيجة جديدة من الخادم') +
        '. الكمية: ' + qty(result.affected_quantity) + '، عدد الدفعات: ' + result.affected_lot_count + '.',
      );
      setReason('');
      setExpiredPageIndex(0);
      setIncompletePageIndex(0);
      setWorklistRetry((value) => value + 1);
      setLotsRefresh((value) => value + 1);
    } catch (cause) {
      setWorklistError(cause instanceof Error ? cause.message : 'رفض الخادم تنفيذ معالجة الحجز. بقيت البيانات كما أكدها الخادم.');
      // Keep the exact idempotency key for a retry with the same order/action/reason.
    } finally {
      setActionBusy(null);
    }
  }

  function pager(
    label: string,
    page: FefoPage<unknown> | null,
    pageIndex: number,
    setPageIndex: (value: number) => void,
  ) {
    if (!page) return null;
    const start = page.total === 0 ? 0 : page.offset + 1;
    const end = Math.min(page.offset + page.orders.length, page.total);
    return (
      <nav aria-label={'ترقيم ' + label} style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center', gap: 8, flexWrap: 'wrap' }}>
        <span className="text-muted" style={{ fontSize: 12 }}>{start}–{end} من {page.total}</span>
        <div style={{ display: 'flex', gap: 8 }}>
          <button type="button" className="btn outline" onClick={() => setPageIndex(Math.max(0, pageIndex - 1))} disabled={worklistLoading || pageIndex === 0}>السابق</button>
          <button type="button" className="btn outline" onClick={() => setPageIndex(pageIndex + 1)} disabled={worklistLoading || !page.has_more}>التالي</button>
        </div>
      </nav>
    );
  }

  return (
    <section className="panel" aria-label="تتبع دفعات المخزون" style={{ display: 'grid', gap: 12 }}>
      <header style={{ display: 'flex', gap: 10, justifyContent: 'space-between', flexWrap: 'wrap', alignItems: 'center' }}>
        <div>
          <h2 style={{ margin: 0 }}><Boxes size={18} style={{ verticalAlign: 'middle', marginInlineEnd: 7 }} /> تتبع دفعات المخزون</h2>
          <p className="text-muted" style={{ margin: '4px 0 0' }}>المستودع: {warehouseName} · ترتيب حسب الأقدم انتهاءً (FEFO)</p>
        </div>
        <button className="btn outline" type="button" aria-label="إعادة محاولة تحميل الدفعات" onClick={() => setRetry((value) => value + 1)} disabled={loadingProducts || loadingLots}>
          <RefreshCw size={15} /> تحديث
        </button>
      </header>
      {error && <p role="alert" style={{ margin: 0, color: '#b42318' }}><AlertTriangle size={15} style={{ verticalAlign: 'middle', marginInlineEnd: 6 }} />{error}</p>}
      {loadingProducts ? <p role="status">جار تحميل أصناف المستودع…</p> : products.length === 0 ?
        <p className="text-muted">لا توجد أرصدة موجبة للتتبع، أو لا تملك العضوية صلاحية قراءة هذا المستودع.</p> :
        <>
          <label style={{ display: 'grid', gap: 5 }}>الصنف
            <select value={productId} onChange={(event) => setProductId(event.target.value)} disabled={loadingLots}>
              {products.map((product) => <option key={product.product_id} value={product.product_id}>{product.product_name} · {product.item_code}</option>)}
            </select>
          </label>
          {loadingLots ? <p role="status">جار تحميل أرصدة الدفعات…</p> : snapshot && <>
            <div className="report-grid">
              <article className="report-metric"><span>إجمالي الرصيد</span><strong>{qty(snapshot.quantity_on_hand)}</strong></article>
              <article className="report-metric"><span>المحجوز</span><strong>{qty(snapshot.quantity_reserved)}</strong></article>
              <article className="report-metric"><span>المتاح</span><strong>{qty(snapshot.quantity_available)}</strong></article>
              <article className="report-metric"><span>دفعات منتهية</span><strong>{qty(expiredCount)}</strong></article>
            </div>
            <div style={{ overflowX: 'auto' }}>
              <table><thead><tr><th>رقم الدفعة</th><th>الصلاحية</th><th>الاستلام</th><th>الرصيد</th><th>المحجوز</th><th>المتاح</th><th>المصدر</th><th>الحالة</th></tr></thead>
                <tbody>{snapshot.lots.map((lot) => <tr key={lot.id}>
                  <td>{lot.batch_number ?? 'غير منسوب'}</td>
                  <td>{lot.expiry_date ?? 'غير مسجل'}</td>
                  <td>{new Date(lot.received_at).toLocaleDateString('ar-YE')}</td>
                  <td>{qty(lot.quantity_on_hand)}</td><td>{qty(lot.quantity_reserved)}</td><td>{qty(lot.quantity_available)}</td>
                  <td>{source(lot.source_type)}</td>
                  <td>{lot.expired ? 'منتهية — ممنوعة من الحجز' : lot.expiry_date ? 'صالحة' : 'صلاحية غير محددة'}</td>
                </tr>)}</tbody>
              </table>
            </div>
            <p className="text-muted" style={{ fontSize: 12, margin: 0 }}>{snapshot.lots.length} دفعة · لقطة الخادم {new Date(snapshot.as_of).toLocaleString('ar-YE')}. الأرصدة القديمة غير المنسوبة لا تحصل على رقم دفعة أو صلاحية افتراضية.</p>
          </>}
        </>
      }

      {canManage && (
        <section aria-label="معالجة حجوزات الطلبات" style={{ display: 'grid', gap: 12, borderTop: '1px solid var(--border)', paddingTop: 14 }}>
          <header style={{ display: 'flex', justifyContent: 'space-between', gap: 8, flexWrap: 'wrap', alignItems: 'center' }}>
            <div>
              <h3 style={{ margin: 0 }}><Wrench size={16} style={{ verticalAlign: 'middle', marginInlineEnd: 6 }} /> معالجة حجوزات الطلبات</h3>
              <p className="text-muted" style={{ margin: '4px 0 0' }}>قائمة المؤسسة ضمن المستودعات التي يجيزها الخادم لهذه العضوية؛ كل عملية تعيد التحقق من الدور ونطاق المستودع وسجل الحركات.</p>
            </div>
            <button type="button" className="btn outline" onClick={() => setWorklistRetry((value) => value + 1)} disabled={worklistLoading || actionBusy !== null}>
              <RefreshCw size={14} /> تحديث أوامر المعالجة
            </button>
          </header>

          <label style={{ display: 'grid', gap: 5 }}>
            سبب المعالجة <span className="text-muted" style={{ fontSize: 12 }}>مطلوب لحفظ سجل التدقيق؛ لا تستخدم وصفًا يتضمن بيانات عميل حساسة.</span>
            <input value={reason} maxLength={500} onChange={(event) => setReason(event.target.value)} placeholder="مثال: تصحيح حجز دفعة منتهية بعد مراجعة المستودع" disabled={actionBusy !== null} />
          </label>
          {worklistError && <p role="alert" style={{ color: '#b42318', margin: 0 }}>{worklistError}</p>}
          {actionNotice && <p role="status" style={{ color: 'var(--success,#027a48)', margin: 0 }}>{actionNotice}</p>}
          {worklistLoading && <p role="status">جار تحميل قوائم الحجوزات من الخادم…</p>}
          {!worklistLoading && !worklistError && !expiredPage?.total && !incompletePage?.total &&
            <p className="text-muted">لا توجد حجوزات منتهية أو فروقات حجز ضمن نطاق الصلاحيات الحالي.</p>}

          <section aria-label="أوامر ذات حجوزات على دفعات منتهية" style={{ display: 'grid', gap: 8 }}>
            <h4 style={{ margin: 0 }}>حجوزات دفعات منتهية {expiredPage ? '(' + expiredPage.total + ')' : ''}</h4>
            {!worklistLoading && expiredPage?.orders.map((order) => {
              const integrityOk = order.expired_lots.every((lot) => lot.reservation_matches_batch && lot.reservation_matches_balance);
              const replacementAvailable = hasCompleteReplacementCoverage(order.expired_lots);
              const busy = actionBusy === JSON.stringify([order.order_id, 'reallocate', reason.trim()]);
              return (
                <article key={order.order_id} className="panel" style={{ display: 'grid', gap: 8, padding: 12 }}>
                  <div style={{ display: 'flex', justifyContent: 'space-between', gap: 8, flexWrap: 'wrap' }}>
                    <strong>الطلب {order.order_number} · {order.status === 'confirmed' ? 'مؤكد' : 'قيد التجهيز'}</strong>
                    <span className="badge warning">{qty(order.expired_reserved_quantity)} محجوز على دفعات منتهية</span>
                  </div>
                  <p className="text-muted" style={{ margin: 0, fontSize: 12 }}>{order.expired_lot_count} دفعة · {order.affected_product_count} صنف متأثر</p>
                  <div style={{ overflowX: 'auto' }}>
                    <table><thead><tr><th>الصنف</th><th>المستودع</th><th>الدفعة</th><th>الصلاحية</th><th>حجز الطلب</th><th>البديل المتاح</th></tr></thead>
                      <tbody>{order.expired_lots.map((lot, index) => <tr key={lot.batch_number ?? (lot.item_code + '-' + index)}>
                        <td>{lot.product_name} · {lot.item_code}</td><td>{lot.warehouse_name}</td><td>{lot.batch_number ?? 'غير مسجل'}</td>
                        <td>{lot.expiry_date}</td><td>{qty(lot.reserved_quantity)}</td><td>{qty(lot.replacement_available_quantity)}</td>
                      </tr>)}</tbody>
                    </table>
                  </div>
                  {!integrityOk && <p role="alert" style={{ margin: 0 }}>توقف الإجراء: لم يتطابق سجل الحركات مع رصيد الدفعة أو المستودع. يلزم إصلاح سبب الاختلاف أولًا.</p>}
                  {integrityOk && !replacementAvailable && <p className="text-muted" style={{ margin: 0 }}>لا يظهر بديل صالح ضمن نطاق المستودعات المصرح بها؛ سيبقى الطلب محجوب الشحن.</p>}
                  <button type="button" className="btn primary" onClick={() => void performAction(order.order_id, order.order_number, 'reallocate')} disabled={busy || actionBusy !== null || !reason.trim() || !integrityOk || !replacementAvailable}>
                    {busy ? 'جار إعادة التوزيع…' : 'إعادة توزيع الحجز على دفعات صالحة'}
                  </button>
                </article>
              );
            })}
            {!worklistLoading && expiredPage?.orders.length === 0 && <p className="text-muted">لا توجد أوامر بهذه الحالة في هذه الصفحة.</p>}
            {pager('الحجوزات المنتهية', expiredPage, expiredPageIndex, (value) => { setExpiredPageIndex(value); setActionNotice(''); })}
          </section>

          <section aria-label="أوامر ذات حجوزات غير متطابقة" style={{ display: 'grid', gap: 8 }}>
            <h4 style={{ margin: 0 }}>حجوزات ناقصة أو زائدة {incompletePage ? '(' + incompletePage.total + ')' : ''}</h4>
            {!worklistLoading && incompletePage?.orders.map((order) => {
              const integrityOk = order.lines.every((line) => line.reservation_batch_ledger_matches && line.reservation_balance_ledger_matches);
              const blockedByExpired = order.requires_expired_reallocation;
              const hasShortage = order.has_shortage && order.lines.some((line) => line.missing_quantity !== '0' && Number(line.missing_quantity) > 0);
              const hasExcess = order.has_excess && order.lines.some((line) => line.excess_quantity !== '0' && Number(line.excess_quantity) > 0);
              const replacementCoversShortage = order.lines.every((line) =>
                Number(line.missing_quantity) <= 0 ||
                Number(line.replacement_available_quantity) >= Number(line.missing_quantity),
              );
              const canReconcile = hasShortage && !blockedByExpired && integrityOk && replacementCoversShortage;
              const canRelease = hasExcess && !blockedByExpired && integrityOk;
              const reconcileKey = JSON.stringify([order.order_id, 'reconcile', reason.trim()]);
              const releaseKey = JSON.stringify([order.order_id, 'release_excess', reason.trim()]);
              return (
                <article key={order.order_id} className="panel" style={{ display: 'grid', gap: 8, padding: 12 }}>
                  <div style={{ display: 'flex', justifyContent: 'space-between', gap: 8, flexWrap: 'wrap' }}>
                    <strong>الطلب {order.order_number} · {order.status === 'confirmed' ? 'مؤكد' : 'قيد التجهيز'}</strong>
                    <span className={blockedByExpired ? 'badge warning' : 'badge'}>{blockedByExpired ? 'يتطلب معالجة الدفعات المنتهية أولًا' : 'فروقات الحجز'}</span>
                  </div>
                  <p className="text-muted" style={{ margin: 0, fontSize: 12 }}>
                    المطلوب {qty(order.ordered_quantity)} · المحجوز {qty(order.reserved_quantity)} · النقص {qty(order.missing_quantity)} · الزيادة {qty(order.excess_quantity)}
                  </p>
                  <div style={{ overflowX: 'auto' }}>
                    <table><thead><tr><th>الصنف</th><th>المطلوب</th><th>المحجوز</th><th>النقص</th><th>الزيادة</th><th>الحالة</th><th>بديل صالح</th></tr></thead>
                      <tbody>{order.lines.map((line) => <tr key={line.product_id}>
                        <td>{line.product_name} · {line.item_code}</td><td>{qty(line.ordered_quantity)}</td><td>{qty(line.reserved_quantity)}</td>
                        <td>{qty(line.missing_quantity)}</td><td>{qty(line.excess_quantity)}</td>
                        <td>{line.reservation_status === 'short' ? 'نقص' : line.reservation_status === 'excess' ? 'زيادة' : 'متطابق'}</td>
                        <td>{qty(line.replacement_available_quantity)}</td>
                      </tr>)}</tbody>
                    </table>
                  </div>
                  {!integrityOk && <p role="alert" style={{ margin: 0 }}>توقف الإجراء: يوجد اختلاف في سجل الدفعات أو الحركات؛ لا تنفذ التسوية تلقائيًا.</p>}
                  {blockedByExpired && <p className="text-muted" style={{ margin: 0 }}>ابدأ بإعادة توزيع الدفعات المنتهية، ثم حدّث هذه القائمة قبل إصلاح النقص أو تحرير الزيادة.</p>}
                  {!blockedByExpired && hasShortage && integrityOk && !replacementCoversShortage &&
                    <p className="text-muted" style={{ margin: 0 }}>الكمية المتاحة من الدفعات الصالحة أقل من النقص المطلوب؛ لن نرسل أمر إصلاح غير قابل للتغطية.</p>}
                  <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap' }}>
                    {hasShortage && <button type="button" className="btn primary" onClick={() => void performAction(order.order_id, order.order_number, 'reconcile')} disabled={actionBusy !== null || !reason.trim() || !canReconcile}>
                      {actionBusy === reconcileKey ? 'جار استكمال الحجز…' : 'استكمال الحجز الناقص'}
                    </button>}
                    {hasExcess && <button type="button" className="btn outline" onClick={() => void performAction(order.order_id, order.order_number, 'release_excess')} disabled={actionBusy !== null || !reason.trim() || !canRelease}>
                      {actionBusy === releaseKey ? 'جار تحرير الزيادة…' : 'تحرير الحجز الزائد مع حفظ أقدم دفعة'}
                    </button>}
                  </div>
                </article>
              );
            })}
            {!worklistLoading && incompletePage?.orders.length === 0 && <p className="text-muted">لا توجد أوامر بهذه الحالة في هذه الصفحة.</p>}
            {pager('الحجوزات غير المتطابقة', incompletePage, incompletePageIndex, (value) => { setIncompletePageIndex(value); setActionNotice(''); })}
          </section>
          <p className="text-muted" style={{ fontSize: 12, margin: 0 }}>
            كل زر يستدعي معاملة الخادم المحمية، مع مفتاح منع التكرار وسجل تدقيق. إخفاء الزر ليس حدًا أمنيًا؛ الخادم يعيد التحقق من دور المدير ونطاق المستودع وتطابق الحركات.
          </p>
          {!worklistLoading && (expiredPage || incompletePage) && (
            <p className="text-muted" style={{ fontSize: 12, margin: 0 }}>
              لقطة القوائم: {new Date(expiredPage?.as_of ?? incompletePage!.as_of).toLocaleString('ar-YE')}
            </p>
          )}
          <div style={{ display: 'flex', gap: 8, alignItems: 'center' }}><ShieldCheck size={15} /> الإجراء لا يغيّر الطلب التجاري أو الفاتورة؛ يعالج سجلات الحجز والمخزون فقط.</div>
        </section>
      )}
    </section>
  );
}
