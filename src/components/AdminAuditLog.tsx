import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { Download, Printer, RefreshCw, ScrollText, Search, ShieldCheck } from 'lucide-react';
import { AdminPage, Button, Empty, ErrorBox, Loading, TableWrap } from '@/components/AdminPages';
import { useAuth } from '@/lib/auth';
import { getCurrentTenantScope, supabase } from '@/lib/supabase';
import { buildAdminAuditLogPageCsv, projectAdminAuditLogExportRow } from '@/lib/admin-audit-log-export';
import { buildAdminAuditLogDateBounds, buildAdminAuditLogSearchFilter } from '@/lib/admin-audit-log-filters';

const AUDIT_PAGE_SIZE = 200;

type AuditLogRow = {
  id: string;
  actor_id: string | null;
  action: string;
  entity_type: string | null;
  entity_id: string | null;
  created_at: string;
};

const actionLabels: Record<string, string> = {
  'catalog.category_renamed': 'إعادة تسمية تصنيف',
  'pricing_rule.created': 'إنشاء قاعدة تسعير',
  'pricing_rule.updated': 'تعديل قاعدة تسعير',
  'pricing_rule.deleted': 'حذف قاعدة تسعير',
  'operational_task.created': 'إنشاء مهمة تشغيلية',
  'operational_task.status_changed': 'تغيير حالة مهمة',
  'onyx_export.prepared': 'تجهيز تصدير أونكس',
  'customer_address.created': 'إضافة عنوان عميل',
  'customer_address.updated': 'تعديل عنوان عميل',
  'customer_address.deleted': 'حذف عنوان عميل',
};

function dateLabel(value: string): string {
  const timestamp = Date.parse(value);
  if (!Number.isFinite(timestamp)) return '—';
  return new Date(timestamp).toLocaleString('ar-YE', { dateStyle: 'medium', timeStyle: 'short' });
}

function AuditLogAccessDenied() {
  return (
    <section className="panel" role="alert">
      <ShieldCheck size={24} />
      <h2>الصلاحية غير متاحة</h2>
      <p>تقتصر قراءة سجل التدقيق على مدير المؤسسة ومدير النظام، ويفرض الخادم النطاق نفسه بواسطة RLS.</p>
    </section>
  );
}

function AuditLogFilters({
  search,
  onSearchChange,
  actionFilter,
  onActionFilterChange,
  actions,
  fromDate,
  onFromDateChange,
  toDate,
  onToDateChange,
  invalidDateRange,
  onClearAll,
}: {
  search: string;
  onSearchChange: (value: string) => void;
  actionFilter: string;
  onActionFilterChange: (value: string) => void;
  actions: string[];
  fromDate: string;
  onFromDateChange: (value: string) => void;
  toDate: string;
  onToDateChange: (value: string) => void;
  invalidDateRange: boolean;
  onClearAll: () => void;
}) {
  return (
    <section className="panel no-print" style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(min(100%, 220px), 1fr))', gap: 12, marginBottom: 16 }}>
      <label style={{ display: 'grid', gap: 6 }}>
        <span><Search size={14} style={{ verticalAlign: 'middle' }} /> بحث في الإجراء أو الكيان أو المعرّف</span>
        <input type="search" aria-label="بحث في الإجراء أو الكيان أو المعرّف" maxLength={100} autoComplete="off"
          value={search} onChange={(event) => onSearchChange(event.target.value)} placeholder="بحث في كامل سجل المؤسسة" />
      </label>
      <label style={{ display: 'grid', gap: 6 }}>
        <span>نوع الإجراء</span>
        <select value={actionFilter} onChange={(event) => onActionFilterChange(event.target.value)}>
          <option value="all">كل الإجراءات</option>
          {actions.map((action) => <option value={action} key={action}>{actionLabels[action] ?? action}</option>)}
        </select>
      </label>
      <label style={{ display: 'grid', gap: 6 }}>
        <span>من تاريخ (توقيت الجهاز)</span>
        <input type="date" aria-label="من تاريخ سجل التدقيق" value={fromDate}
          onChange={(event) => onFromDateChange(event.target.value)} />
      </label>
      <label style={{ display: 'grid', gap: 6 }}>
        <span>إلى تاريخ (توقيت الجهاز)</span>
        <input type="date" aria-label="إلى تاريخ سجل التدقيق" value={toDate}
          onChange={(event) => onToDateChange(event.target.value)} />
      </label>
      <div style={{ display: 'flex', alignItems: 'end', gap: 10, flexWrap: 'wrap' }}>
        <p style={{ margin: 0, fontSize: 12, color: 'var(--muted-foreground, #64748b)' }}>
          البحث النصي ونوع الإجراء والتاريخ تُطبّق على كامل سجل المؤسسة قبل العدّ والترقيم.
        </p>
        {(search.trim() || actionFilter !== 'all' || fromDate || toDate) && (
          <button type="button" onClick={onClearAll}
            style={{ border: 0, background: 'transparent', color: 'var(--aghbari-brand, #078a98)', font: 'inherit', cursor: 'pointer', fontWeight: 700 }}>
            مسح جميع المرشحات
          </button>
        )}
      </div>
      {invalidDateRange && (
        <p role="alert" style={{ margin: 0, color: 'var(--danger, #b42318)', fontSize: 12 }}>
          تاريخ البداية أو النهاية غير صالح؛ تحقق من اليوم والشهر وترتيب النطاق.
        </p>
      )}
    </section>
  );
}

function AuditLogRowView({ row }: { row: AuditLogRow }) {
  const isDeletion = row.action.includes('deleted') || row.action.includes('delete');
  return (
    <tr>
      <td>{dateLabel(row.created_at)}</td>
      <td><span className={`badge ${isDeletion ? 'warning' : 'info'}`}>{actionLabels[row.action] ?? row.action}</span></td>
      <td>{row.entity_type ?? '—'}</td>
      <td><code>{row.entity_id ? row.entity_id.slice(0, 8) : '—'}</code></td>
      <td><code>{row.actor_id ? row.actor_id.slice(0, 8) : 'نظام'}</code></td>
    </tr>
  );
}

function AuditLogRows({ rows }: { rows: AuditLogRow[] }) {
  return <tbody>{rows.map((row) => <AuditLogRowView key={row.id} row={row} />)}</tbody>;
}

function AuditLogTable({ rows, totalCount, page }: { rows: AuditLogRow[]; totalCount: number; page: number }) {
  return (
    <section className="panel">
      <div className="panel-head">
        <div><h2>الأحداث المسجلة</h2><p>{totalCount.toLocaleString('ar-YE')} نتيجة مطابقة — {rows.length} في الصفحة {page.toLocaleString('ar-YE')}</p></div>
      </div>
      <TableWrap>
        <table>
          <thead>
            <tr><th>التاريخ</th><th>الإجراء</th><th>نوع الكيان</th><th>معرّف الكيان</th><th>منفّذ الحدث</th></tr>
          </thead>
          <AuditLogRows rows={rows} />
        </table>
      </TableWrap>
    </section>
  );
}

function AuditLogContent({
  loading,
  error,
  rows,
  totalCount,
  page,
}: {
  loading: boolean;
  error: string;
  rows: AuditLogRow[];
  totalCount: number;
  page: number;
}) {
  return (
    <section aria-busy={loading} aria-live="polite">
      {loading ? <Loading /> : error ? <ErrorBox message={error} /> : rows.length === 0
        ? <Empty text="لا توجد سجلات مطابقة للفلاتر الحالية." />
        : <AuditLogTable rows={rows} totalCount={totalCount} page={page} />}
    </section>
  );
}

function AuditLogPagination({
  page,
  pageCount,
  loading,
  onPrevious,
  onNext,
}: {
  page: number;
  pageCount: number;
  loading: boolean;
  onPrevious: () => void;
  onNext: () => void;
}) {
  if (pageCount <= 1) return null;
  return (
    <>
      <Button variant="outline" onClick={onPrevious} disabled={loading || page <= 1}>السابق</Button>
      <span role="status" aria-label="صفحة سجل التدقيق">{'صفحة ' + page + ' من ' + pageCount}</span>
      <Button variant="outline" onClick={onNext} disabled={loading || page >= pageCount}>التالي</Button>
    </>
  );
}

function AuditLogToolbar({
  canReadAudit,
  loading,
  page,
  pageCount,
  filteredCount,
  onReload,
  onPrevious,
  onNext,
  onPrint,
  onExport,
}: {
  canReadAudit: boolean;
  loading: boolean;
  page: number;
  pageCount: number;
  filteredCount: number;
  onReload: () => void;
  onPrevious: () => void;
  onNext: () => void;
  onPrint: () => void;
  onExport: () => void;
}) {
  return (
    <div className="no-print" style={{ display: 'flex', gap: 8, alignItems: 'center', flexWrap: 'wrap' }}>
      <Button variant="secondary" onClick={onReload} disabled={loading}><RefreshCw size={16} /> تحديث</Button>
      {canReadAudit && (
        <AuditLogPagination
          page={page}
          pageCount={pageCount}
          loading={loading}
          onPrevious={onPrevious}
          onNext={onNext}
        />
      )}
      <Button variant="outline" onClick={onExport} disabled={!canReadAudit || loading || filteredCount === 0}>
        <Download size={16} /> تصدير الصفحة الحالية CSV
      </Button>
      <Button variant="outline" onClick={onPrint} disabled={!canReadAudit || loading || filteredCount === 0}>
        <Printer size={16} /> طباعة النتائج الحالية
      </Button>
    </div>
  );
}

type AuditLogBodyProps = {
  canReadAudit: boolean;
  search: string;
  onSearchChange: (value: string) => void;
  actionFilter: string;
  onActionFilterChange: (value: string) => void;
  actions: string[];
  fromDate: string;
  onFromDateChange: (value: string) => void;
  toDate: string;
  onToDateChange: (value: string) => void;
  invalidDateRange: boolean;
  onClearAllFilters: () => void;
  loading: boolean;
  error: string;
  rows: AuditLogRow[];
  totalCount: number;
  page: number;
};

function AuditLogBody(props: AuditLogBodyProps) {
  if (!props.canReadAudit) return <AuditLogAccessDenied />;

  return (
    <>
      <AuditLogFilters
        search={props.search}
        onSearchChange={props.onSearchChange}
        actionFilter={props.actionFilter}
        onActionFilterChange={props.onActionFilterChange}
        actions={props.actions}
        fromDate={props.fromDate}
        onFromDateChange={props.onFromDateChange}
        toDate={props.toDate}
        onToDateChange={props.onToDateChange}
        invalidDateRange={props.invalidDateRange}
        onClearAll={props.onClearAllFilters}
      />
      <AuditLogContent
        loading={props.loading}
        error={props.error}
        rows={props.rows}
        totalCount={props.totalCount}
        page={props.page}
      />
    </>
  );
}

function auditLogStatusNote(input: {
  canReadAudit: boolean;
  loading: boolean;
  totalCount: number | null;
  page: number;
  pageCount: number;
}): string {
  if (!input.canReadAudit) return "يتطلب العرض صلاحية مدير أو مدير النظام";
  if (input.loading) return "جارٍ تحميل سجل التدقيق...";
  if (input.totalCount === null) return "تعذر تأكيد إجمالي سجل التدقيق.";
  return "إجمالي السجلات في المؤسسة: " +
    input.totalCount.toLocaleString("ar-YE") +
    " — الصفحة " + input.page + " من " + input.pageCount;
}

export function AdminAuditLog({ initialSearch }: { initialSearch?: string } = {}) {
  const { user } = useAuth();
  const canReadAudit = Boolean(user?.roles.some((role) => role === 'admin' || role === 'manager'));
  const [rows, setRows] = useState<AuditLogRow[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState('');
  const [search, setSearch] = useState(initialSearch ?? '');
  const [debouncedSearch, setDebouncedSearch] = useState(initialSearch ?? '');
  useEffect(() => {
    setSearch((initialSearch ?? '').slice(0, 100));
    setPage(1);
  }, [initialSearch]);
  useEffect(() => {
    const timeout = window.setTimeout(() => setDebouncedSearch(search), 250);
    return () => window.clearTimeout(timeout);
  }, [search]);
  const [actionFilter, setActionFilter] = useState('all');
  const [fromDate, setFromDate] = useState('');
  const [toDate, setToDate] = useState('');
  const [page, setPage] = useState(1);
  const [totalCount, setTotalCount] = useState<number | null>(null);
  const loadSequence = useRef(0);

  const load = useCallback(async () => {
    const requestId = ++loadSequence.current;
    if (!canReadAudit) {
      setRows([]);
      setTotalCount(0);
      setError('سجل التدقيق متاح للمدير ومدير النظام فقط.');
      setLoading(false);
      return;
    }

    setLoading(true);
    setError('');
    try {
      const dateBounds = buildAdminAuditLogDateBounds(fromDate, toDate);
      const searchFilter = buildAdminAuditLogSearchFilter(debouncedSearch);
      if (debouncedSearch.trim() && !searchFilter) {
        setRows([]);
        setTotalCount(0);
        setLoading(false);
        return;
      }
      const { organizationId } = await getCurrentTenantScope();
      let query = supabase
        .from('audit_logs')
        .select('id,actor_id,action,entity_type,entity_id,created_at', { count: 'exact' })
        .eq('organization_id', organizationId);

      if (actionFilter !== 'all') query = query.eq('action', actionFilter);
      if (dateBounds.fromInclusive) query = query.gte('created_at', dateBounds.fromInclusive);
      if (dateBounds.toExclusive) query = query.lt('created_at', dateBounds.toExclusive);
      if (searchFilter) query = query.or(searchFilter);

      const { data, error: queryError, count } = await query
        .order('created_at', { ascending: false })
        .order('id', { ascending: false })
        .range((page - 1) * AUDIT_PAGE_SIZE, page * AUDIT_PAGE_SIZE - 1);

      if (requestId !== loadSequence.current) return;
      if (queryError) throw queryError;
      if (typeof count !== 'number' || !Number.isSafeInteger(count) || count < 0) {
        throw new Error('لم يؤكد الخادم العدد الإجمالي لسجل التدقيق.');
      }

      const nextPageCount = Math.max(1, Math.ceil(count / AUDIT_PAGE_SIZE));
      setTotalCount(count);
      if (page > nextPageCount) {
        setRows([]);
        setPage(nextPageCount);
        return;
      }
      setRows((data ?? []) as AuditLogRow[]);
    } catch (loadError) {
      if (requestId !== loadSequence.current) return;
      // The date controls already render the validation message; don't duplicate it as a source error.
      setError(loadError instanceof RangeError ? '' : 'تعذر تحميل سجل التدقيق. حاول التحديث.');
      setRows([]);
      setTotalCount(null);
    } finally {
      if (requestId === loadSequence.current) setLoading(false);
    }
  }, [actionFilter, canReadAudit, debouncedSearch, fromDate, page, toDate]);

  useEffect(() => { void load(); }, [load]);

  const actions = useMemo(
    () => [...new Set([...Object.keys(actionLabels), ...rows.map((row) => row.action), ...(actionFilter === 'all' ? [] : [actionFilter])])]
      .sort((a, b) => a.localeCompare(b, 'ar')),
    [actionFilter, rows],
  );
  const pageCount = totalCount === null ? 1 : Math.max(1, Math.ceil(totalCount / AUDIT_PAGE_SIZE));
  const invalidDateRange = useMemo(() => {
    try {
      buildAdminAuditLogDateBounds(fromDate, toDate);
      return false;
    } catch {
      return Boolean(fromDate || toDate);
    }
  }, [fromDate, toDate]);
  const note = auditLogStatusNote({ canReadAudit, loading, totalCount, page, pageCount });

  const exportCurrentPage = () => {
    const csv = buildAdminAuditLogPageCsv(
      page,
      rows.map((row) => projectAdminAuditLogExportRow(
        row,
        actionLabels[row.action] ?? row.action,
        dateLabel(row.created_at),
      )),
      { fromDate, toDate },
    );
    const objectUrl = window.URL.createObjectURL(new Blob([csv], { type: 'text/csv;charset=utf-8;' }));
    const anchor = window.document.createElement('a');
    anchor.href = objectUrl;
    anchor.download = `aghbari-audit-log-page-${page}-${new Date().toISOString().slice(0, 10)}.csv`;
    anchor.hidden = true;
    window.document.body.appendChild(anchor);
    anchor.click();
    anchor.remove();
    window.setTimeout(() => window.URL.revokeObjectURL(objectUrl), 0);
  };

  return (
    <AdminPage
      eyebrow="الحوكمة والأمان"
      title="سجل التدقيق"
      description="عرض أحداث التغيير المسجلة فعليًا للمؤسسة؛ لا تُعرض قيم الحقول القديمة أو الجديدة في هذه الشاشة."
      icon={ScrollText}
      note={note}
      toolbar={
        <AuditLogToolbar
          canReadAudit={canReadAudit}
          loading={loading}
          page={page}
          pageCount={pageCount}
          filteredCount={rows.length}
          onReload={() => void load()}
          onPrevious={() => setPage((value) => Math.max(1, value - 1))}
          onNext={() => setPage((value) => Math.min(pageCount, value + 1))}
          onPrint={() => window.print()}
          onExport={exportCurrentPage}
        />
      }
    >
      <AuditLogBody
        canReadAudit={canReadAudit}
        search={search}
        onSearchChange={(value) => { setSearch(value.slice(0, 100)); setPage(1); }}
        actionFilter={actionFilter}
        onActionFilterChange={(value) => { setActionFilter(value); setPage(1); }}
        actions={actions}
        fromDate={fromDate}
        onFromDateChange={(value) => { setFromDate(value); setPage(1); }}
        toDate={toDate}
        onToDateChange={(value) => { setToDate(value); setPage(1); }}
        invalidDateRange={invalidDateRange}
        onClearAllFilters={() => {
          setSearch('');
          setActionFilter('all');
          setFromDate('');
          setToDate('');
          setPage(1);
        }}
        loading={loading}
        error={error}
        rows={rows}
        totalCount={totalCount ?? 0}
        page={page}
      />
    </AdminPage>
  );
}
