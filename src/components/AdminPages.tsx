import { lazy, Suspense, useState, useMemo, useEffect, useRef, useCallback, type FormEvent } from 'react';
import { useBlocker } from '@tanstack/react-router';
import type { CSSProperties } from 'react';

const card: CSSProperties = { background: 'var(--card, #fff)', border: '1px solid var(--border, #e2e8f0)', borderRadius: 12, padding: 16 };
const quiet: CSSProperties = { margin: 0, color: 'var(--muted-foreground, #64748b)', fontSize: 13 };
const field: CSSProperties = { width: '100%', padding: '8px 10px', borderRadius: 8, border: '1px solid var(--border, #cbd5e1)', background: 'var(--background, #fff)', font: 'inherit' };
import {
  AlertTriangle, Bell, Bot, Check, ChevronLeft, Database,
  Package, Plus, RefreshCw, Search, Settings, Smartphone,
  X, ExternalLink, Save, Download, Printer,
} from 'lucide-react';
import {
  fetchAiAlerts, fetchAiTasks, fetchNotifications, fetchOlderNotifications, NOTIFICATION_PAGE_SIZE, fetchAdminOrderById, fetchOrderItems,
  fetchOnyxSnapshots, type OnyxSnapshotSummary,
  fetchSettings, fetchSuppliers, fetchAdminStorefrontAnnouncements, saveStorefrontAnnouncement,
  markAllNotificationsRead, markNotificationRead, resolveAiAlert, toggleAiTaskStatus,
  updateOrderStatus, reviewOrderLines, updateSetting, createSupplier,
  fetchAiGatewayBudget, configureAiGatewayBudget, testAiGatewayConnection,
  type AiGatewayBudget,
} from '@/lib/api';
import { useFetch } from '@/lib/useFetch';
import { useRefreshWhileActive } from '@/lib/use-refresh-while-active';
import { formatCurrency, formatDateShort, formatNumber, timeAgo } from '@/lib/format';
import { ORDER_STATUS_LABELS } from '@/lib/types';
import type { AiAlert, AiTask, Notification, Supplier, AdminSetting, OrderItem, StorefrontAnnouncement, StorefrontAnnouncementAudience, StorefrontAnnouncementInput } from '@/lib/types';
import { buildOnyxOrderWorkbook, onyxOrderWorkbookFilename } from '@/lib/onyx-export';
import { projectAdminSalesOrderPrintDocument } from '@/lib/admin-sales-order-print';
import { downloadAdminSalesOrderWorkbookXlsx } from '@/lib/admin-sales-order-xlsx';

import type { LucideIcon } from 'lucide-react';
import { getCurrentTenantScope, supabase } from '@/lib/supabase';
import { useAuth } from '@/lib/auth';
import { StorefrontArtworkPicker } from '@/components/StorefrontArtworkPicker';
import { normalizeStorefrontArtworkKey, type StorefrontArtworkKey } from '@/lib/storefront-artwork';
import { MemberAuthorizationAccessControls } from '@/components/CustomerManagerRoleAssignment';
import { AdminAccessMatrix } from '@/components/AdminAccessMatrix';
import { OrganizationStaffInvitations } from '@/components/OrganizationStaffInvitations';
import { WorkspaceSectionGroup, WorkspaceSectionHeader } from '@/components/ui/workspace-sections';
import { CustomerOrderAmendmentHistory } from '@/components/CustomerOrderAmendmentHistory';
import { AiGatewayOperationsPanel } from '@/components/intelligence';
import { OnyxIntegrationSettingsPanel, WhatsAppIntegrationSettingsPanel } from '@/components/IntegrationSettingsPanels';

function IntegrationsSettingsTab() {
  const [integration, setIntegration] = useState<'onyx' | 'whatsapp'>('onyx');
  return (
    <div style={{ display: 'grid', gap: 16 }}>
      <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap' }}>
        <button type="button" className={integration === 'onyx' ? 'active' : ''} aria-pressed={integration === 'onyx'} onClick={() => setIntegration('onyx')}>Onyx Pro ERP</button>
        <button type="button" className={integration === 'whatsapp' ? 'active' : ''} aria-pressed={integration === 'whatsapp'} onClick={() => setIntegration('whatsapp')}>WhatsApp Business</button>
      </div>
      {integration === 'onyx' ? <OnyxIntegrationSettingsPanel /> : <WhatsAppIntegrationSettingsPanel />}
    </div>
  );
}
import {
  ADMIN_THEME_PRESETS,
  ADMIN_THEME_UPDATE_EVENT,
  DEFAULT_ADMIN_THEME_PALETTE,
  getAdminThemeTextColor,
  resolveAdminThemePalette,
  type AdminThemePalette,
} from '@/lib/admin-theme';
const SupplierFinancialWorkspaceHub = lazy(async () => ({
  default: (await import('@/components/SupplierFinancialWorkspaceHub')).SupplierFinancialWorkspaceHub,
}));

type IconType = LucideIcon;

function NotificationRow({
  notification,
  onRead,
  onOpenTask,
}: {
  notification: Notification;
  onRead: (id: string) => void;
  onOpenTask: (taskId: string) => void;
}) {
  const taskId = notification.entity_type === 'ai_task' && typeof notification.entity_id === 'string'
    ? notification.entity_id
    : null;

  return (
    <div className={`notif-row ${notification.is_read ? "read" : ""}`}>
      <span className={`notif-type ${notification.type}`}><Bell size={16} /></span>
      <div>
        <strong>{notification.title}</strong>
        <p>{notification.body ?? "—"}</p>
        <small>{timeAgo(notification.created_at)}</small>
      </div>
      <div style={{ display: 'flex', alignItems: 'center', gap: 6, flexWrap: 'wrap' }}>
        {taskId && (
          <Button
            variant="outline"
            onClick={() => {
              if (!notification.is_read) onRead(notification.id);
              onOpenTask(taskId);
            }}
          >
            فتح المهمة
          </Button>
        )}
        {!notification.is_read && (
          <Button
            variant="ghost"
            ariaLabel={`تعليم التنبيه كمقروء: ${notification.title}`}
            onClick={() => onRead(notification.id)}
          >
            تعليم كمقروء
          </Button>
        )}
        {!notification.is_read && <span className="notif-dot" />}
      </div>
    </div>
  );
}

function NotificationsContent({
  data,
  visibleData,
  loading,
  error,
  onRead,
  onOpenTask,
  hasMoreOlder,
  loadingOlder,
  olderError,
  onLoadOlder,
}: {
  data: Notification[] | null | undefined;
  visibleData: Notification[];
  loading: boolean;
  error: string | null;
  onRead: (id: string) => void;
  onOpenTask: (taskId: string) => void;
  hasMoreOlder: boolean;
  loadingOlder: boolean;
  olderError: string | null;
  onLoadOlder: () => void;
}) {
  if (loading) return <Loading />;
  if (error) return <ErrorBox message={error} />;
  if (!data) return <Empty text="تعذر التحقق من التنبيهات؛ حدّث البيانات." />;

  return (
    <>
      {data.length === 0 ? (
        <Empty text="لا توجد تنبيهات حالياً." />
      ) : visibleData.length === 0 ? (
        <Empty text="لا توجد تنبيهات تطابق البحث أو التصفية الحالية ضمن الصفحات المحمّلة." />
      ) : (
        <div className="notif-list">
          {visibleData.map((notification) => (
          <NotificationRow key={notification.id} notification={notification} onRead={onRead} onOpenTask={onOpenTask} />
          ))}
        </div>
      )}
      {hasMoreOlder && (
        <div className="mt-4 flex flex-col items-center gap-2">
          {olderError && <p className="text-sm text-destructive" role="alert">{olderError}</p>}
          <button
            type="button"
            onClick={onLoadOlder}
            disabled={loadingOlder}
            className="inline-flex min-h-10 items-center justify-center gap-2 rounded-lg border px-4 py-2 text-sm font-medium disabled:cursor-not-allowed disabled:opacity-50"
          >
            {loadingOlder
              ? "جارٍ تحميل التنبيهات الأقدم…"
              : olderError
                ? "إعادة محاولة تحميل الأقدم"
                : "تحميل التنبيهات الأقدم"}
          </button>
        </div>
      )}
      {!hasMoreOlder && data.length >= NOTIFICATION_PAGE_SIZE && (
        <p className="mt-4 text-center text-xs text-muted-foreground" role="status">
          تم الوصول إلى نهاية سجل التنبيهات المتاح لهذا الحساب.
        </p>
      )}
    </>
  );
}

export function Notifications({ onNotice, onOpenTask }: { onNotice: (m: string) => void; onOpenTask: (taskId: string) => void }) {
  const { data, loading, error, refetch } = useFetch(fetchNotifications);
  useRefreshWhileActive({ refresh: refetch, busy: loading });
  const [olderRows, setOlderRows] = useState<Notification[]>([]);
  const [hasMoreOlder, setHasMoreOlder] = useState(false);
  const [loadingOlder, setLoadingOlder] = useState(false);
  const [olderError, setOlderError] = useState<string | null>(null);
  const notificationScopeKey = data?.[0]?.organization_id && data[0].profile_id
    ? `${data[0].organization_id}:${data[0].profile_id}`
    : null;
  const [olderRowsScope, setOlderRowsScope] = useState<string | null>(notificationScopeKey);
  const paginationGeneration = useRef(0);
  const [readFilter, setReadFilter] = useState<'all' | 'unread' | 'read'>('all');
  const [query, setQuery] = useState('');
  const [typeFilter, setTypeFilter] = useState('all');

  useEffect(() => {
    if (olderRowsScope !== notificationScopeKey) {
      // The new scope is already hidden from render; invalidate its prior request before showing any older rows.
      paginationGeneration.current += 1;
      setOlderRowsScope(notificationScopeKey);
      setOlderRows([]);
      setHasMoreOlder(data?.length === NOTIFICATION_PAGE_SIZE);
      setLoadingOlder(false);
      setOlderError(null);
      setReadFilter('all');
      setQuery('');
      setTypeFilter('all');
      return;
    }

    if (data && data.length < NOTIFICATION_PAGE_SIZE) {
      setOlderRows([]);
      setHasMoreOlder(false);
    } else if (data?.length === NOTIFICATION_PAGE_SIZE) {
      setHasMoreOlder(true);
    }
  }, [data, notificationScopeKey, olderRowsScope]);

  const hasCurrentPagination = notificationScopeKey !== null && olderRowsScope === notificationScopeKey;
  const currentOlderRows = hasCurrentPagination ? olderRows : [];
  const currentHasMoreOlder = hasCurrentPagination && hasMoreOlder;
  const currentLoadingOlder = hasCurrentPagination && loadingOlder;
  const currentOlderError = hasCurrentPagination ? olderError : null;

  const visibleNotifications = useMemo(() => {
    const seen = new Set<string>();
    return [...(data ?? []), ...currentOlderRows].filter((notification) => {
      if (seen.has(notification.id)) return false;
      seen.add(notification.id);
      return true;
    });
  }, [data, currentOlderRows]);

  const unread = visibleNotifications.filter((notification) => !notification.is_read).length;
  const read = visibleNotifications.length - unread;
  const notificationTypes = useMemo(
    () => [...new Set(visibleNotifications.map((notification) => notification.type).filter((type) => type.trim().length > 0))]
      .sort((left, right) => left.localeCompare(right, 'ar')),
    [visibleNotifications],
  );
  const typeLabels: Record<string, string> = {
    order: 'الطلبات',
    stock: 'المخزون',
    task: 'المهام',
    ai_task: 'مهام الذكاء الاصطناعي',
    finance: 'المالية',
    customer: 'العملاء',
    system: 'النظام',
  };
  const filteredNotifications = useMemo(() => {
    const normalizedQuery = query.trim().toLocaleLowerCase('ar');
    return visibleNotifications.filter((notification) => {
      if (readFilter === 'unread' && notification.is_read) return false;
      if (readFilter === 'read' && !notification.is_read) return false;
      if (typeFilter !== 'all' && notification.type !== typeFilter) return false;
      if (!normalizedQuery) return true;
      return [
        notification.title,
        notification.body ?? '',
        notification.type,
        notification.entity_type ?? '',
        notification.entity_id ?? '',
      ].join(' ').toLocaleLowerCase('ar').includes(normalizedQuery);
    });
  }, [visibleNotifications, readFilter, query, typeFilter]);
  const notificationFilters = [
    { id: 'all' as const, label: 'الكل', count: visibleNotifications.length },
    { id: 'unread' as const, label: 'غير مقروء', count: unread },
    { id: 'read' as const, label: 'مقروء', count: read },
  ];

  const loadOlder = useCallback(async () => {
    if (currentLoadingOlder || !currentHasMoreOlder) return;
    const lastVisible = visibleNotifications[visibleNotifications.length - 1];
    if (!lastVisible) {
      setHasMoreOlder(false);
      return;
    }

    const generation = paginationGeneration.current;
    setLoadingOlder(true);
    setOlderError(null);
    try {
      const nextPage = await fetchOlderNotifications({
        createdAt: lastVisible.created_at,
        id: lastVisible.id,
      });
      if (generation !== paginationGeneration.current) return;

      const knownIds = new Set(visibleNotifications.map((notification) => notification.id));
      const additions = nextPage.filter((notification) => {
        if (knownIds.has(notification.id)) return false;
        knownIds.add(notification.id);
        return true;
      });
      if (additions.length > 0) {
        setOlderRows((current) => [...current, ...additions]);
      }
      // A full page with no new IDs means the cursor did not advance; stop rather
      // than offering an infinite button that would repeatedly fetch the same rows.
      setHasMoreOlder(nextPage.length === NOTIFICATION_PAGE_SIZE && additions.length > 0);
    } catch {
      if (generation === paginationGeneration.current) {
        setOlderError("تعذر تحميل التنبيهات الأقدم من المصدر. تحقق من الاتصال ثم أعد المحاولة.");
      }
    } finally {
      if (generation === paginationGeneration.current) setLoadingOlder(false);
    }
  }, [currentHasMoreOlder, currentLoadingOlder, data, visibleNotifications]);

  async function readAll() {
    try {
      await markAllNotificationsRead();
      setOlderRows((current) => current.map((notification) => ({ ...notification, is_read: true })));
      await refetch();
      onNotice("تم تعليم الكل كمقروء");
    } catch (e) {
      onNotice(e instanceof Error ? e.message : "تعذر تعليم التنبيهات كمقروءة");
    }
  }

  async function readOne(id: string) {
    try {
      await markNotificationRead(id);
      setOlderRows((current) => current.map((notification) =>
        notification.id === id ? { ...notification, is_read: true } : notification,
      ));
      await refetch();
    } catch (e) {
      onNotice(e instanceof Error ? e.message : "تعذر تعليم التنبيه كمقروء");
    }
  }

  return (
    <AdminPage
      eyebrow="النظام"
      title="التنبيهات"
      description="كل رسائل النظام والتنبيهات في مكان واحد"
      icon={Bell}
      note={data
        ? visibleNotifications.length === 0
          ? "0 تنبيه — 0 غير مقروء"
          : `${visibleNotifications.length} تنبيه معروض — ${unread} غير مقروء ضمن المعروض`
        : "عدد التنبيهات غير متاح"}
      toolbar={
        <>
          <Button variant="secondary" onClick={refetch}><RefreshCw size={16} /> تحديث</Button>
          {unread > 0 && <Button onClick={readAll}>تعليم الكل كمقروء</Button>}
        </>
      }
    >
      {data && visibleNotifications.length > 0 && (
        <div style={{ display: 'flex', flexWrap: 'wrap', alignItems: 'end', gap: 12, marginBottom: 14 }}>
          <label style={{ display: 'grid', gap: 6, flex: '1 1 240px', maxWidth: 420 }}>
            <span style={quiet}>بحث بالعنوان أو النص أو مرجع العملية (ضمن المعروض)</span>
            <input
              type="search"
              aria-label="بحث في التنبيهات"
              placeholder="ابحث في التنبيهات..."
              value={query}
              onChange={(event) => setQuery(event.target.value)}
              style={field}
            />
          </label>
          <div role="group" aria-label="حالة التنبيهات" style={{ display: 'flex', flexWrap: 'wrap', gap: 6 }}>
            {notificationFilters.map((filter) => {
              const active = readFilter === filter.id;
              return (
                <button
                  key={filter.id}
                  type="button"
                  aria-pressed={active}
                  onClick={() => setReadFilter(filter.id)}
                  style={{
                    border: `1px solid ${active ? 'var(--aghbari-brand, #078a98)' : 'var(--aghbari-border, #d8e2e6)'}`,
                    borderRadius: 999,
                    padding: '8px 12px',
                    background: active ? 'var(--aghbari-brand-soft, #e5f7f7)' : 'var(--card, #fff)',
                    color: 'var(--aghbari-text, #24434a)',
                    font: 'inherit',
                    fontSize: 12,
                    fontWeight: active ? 800 : 600,
                    cursor: 'pointer',
                  }}
                >
                  {filter.label} ({filter.count})
                </button>
              );
            })}
          </div>
          <label style={{ display: 'grid', gap: 6, minWidth: 180 }}>
            <span style={quiet}>نوع التنبيه (ضمن المعروض)</span>
            <select
              aria-label="نوع التنبيه ضمن المعروض"
              value={typeFilter}
              onChange={(event) => setTypeFilter(event.target.value)}
              style={field}
            >
              <option value="all">كل الأنواع</option>
              {notificationTypes.map((type) => (
                <option key={type} value={type}>{typeLabels[type] ?? type}</option>
              ))}
            </select>
          </label>
          <span aria-live="polite" style={quiet}>
            يعرض {filteredNotifications.length} من {visibleNotifications.length} تنبيه محمّل
          </span>
        </div>
      )}
      <NotificationsContent
        data={data ? visibleNotifications : data}
        visibleData={filteredNotifications}
        loading={loading}
        error={error}
        onRead={readOne}
        onOpenTask={onOpenTask}
        hasMoreOlder={currentHasMoreOlder}
        loadingOlder={currentLoadingOlder}
        olderError={currentOlderError}
        onLoadOlder={loadOlder}
      />
    </AdminPage>
  );
}

type AiGatewayDraft = {
  ai_enabled: boolean;
  fallback_enabled: boolean;
  primary_provider: 'openai_compatible' | 'gemini';
  primary_model: string;
  primary_base_url: string;
  fallback_provider: 'openai_compatible' | 'gemini';
  fallback_model: string;
  fallback_base_url: string;
  daily_cost_limit: string;
  monthly_cost_limit: string;
  daily_token_limit: string;
  monthly_token_limit: string;
  per_request_cost_limit: string;
};

const defaultAiGatewayDraft: AiGatewayDraft = {
  ai_enabled: false, fallback_enabled: true,
  primary_provider: 'openai_compatible', primary_model: 'gpt-4o-mini', primary_base_url: 'https://api.openai.com/v1',
  fallback_provider: 'gemini', fallback_model: 'gemini-2.0-flash', fallback_base_url: 'https://generativelanguage.googleapis.com/v1beta',
  daily_cost_limit: '1', monthly_cost_limit: '20', daily_token_limit: '50000', monthly_token_limit: '1000000', per_request_cost_limit: '0.05',
};

function AiAlertsPanel({
  alerts,
  loading,
  error,
  onResolve,
}: {
  alerts: AiAlert[] | null | undefined;
  loading: boolean;
  error: string | null | undefined;
  onResolve: (id: string) => void;
}) {
  if (loading) return <Loading />;
  if (error) return <ErrorBox message={error} />;
  if (!alerts) return <Empty text="تعذر التحقق من التنبيهات؛ حدّث البيانات." />;

  const activeAlerts = alerts.filter((alert) => !alert.is_resolved);
  if (activeAlerts.length === 0) return <Empty text="لا توجد تنبيهات نشطة" />;

  return (
    <div className="ai-alert-list">
      {activeAlerts.map((alert) => (
        <div className="ai-alert-row" key={alert.id}>
          <span className={`ai-severity ${alert.severity}`}><AlertTriangle size={18} /></span>
          <div>
            <strong>{alert.title}</strong>
            <p>{alert.body ?? '—'}</p>
            <small>{timeAgo(alert.created_at)}</small>
          </div>
          <Button variant="outline" onClick={() => onResolve(alert.id)}>حل</Button>
        </div>
      ))}
    </div>
  );
}

function AiTasksPanel({
  tasks,
  loading,
  error,
  onAction,
}: {
  tasks: AiTask[] | null | undefined;
  loading: boolean;
  error: string | null | undefined;
  onAction: (id: string, status: string) => void;
}) {
  if (loading) return <Loading />;
  if (error) return <ErrorBox message={error} />;
  if (!tasks) return <Empty text="تعذر التحقق من المهام؛ حدّث البيانات." />;

  const openTasks = tasks.filter((task) => task.status !== 'completed');
  if (openTasks.length === 0) return <Empty text="لا توجد مهام معلقة" />;

  return (
    <div className="ai-task-list">
      {openTasks.map((task) => (
        <div className="ai-task-row" key={task.id}>
          <span className={`ai-priority ${task.priority}`} />
          <div>
            <strong>{task.title}</strong>
            <p>{task.description ?? '—'}</p>
            <small>{timeAgo(task.created_at)}</small>
          </div>
          <div className="ai-task-actions">
            <Button variant="outline" onClick={() => onAction(task.id, 'in_progress')}>بدء</Button>
            <Button onClick={() => onAction(task.id, 'completed')}>إنجاز</Button>
          </div>
        </div>
      ))}
    </div>
  );
}

export function AiCenter({ onNotice }: { onNotice: (m: string) => void }) {
  const { user } = useAuth();
  const canManageGateway = Boolean(user?.roles.some((role) => role === 'admin' || role === 'manager'));
  const { data: alerts, loading: aLoading, error: aError, refetch: rAlerts } = useFetch(fetchAiAlerts);
  const { data: tasks, loading: tLoading, error: tError, refetch: rTasks } = useFetch(fetchAiTasks);
  const refreshAiOperations = useCallback(async () => {
    await Promise.all([rAlerts(), rTasks()]);
  }, [rAlerts, rTasks]);
  useRefreshWhileActive({ refresh: refreshAiOperations, busy: aLoading || tLoading });
  const [tab, setTab] = useState<'alerts' | 'tasks'>('alerts');
  const [gateway, setGateway] = useState<AiGatewayBudget | null>(null);
  const [draft, setDraft] = useState<AiGatewayDraft>(defaultAiGatewayDraft);
  const [gatewayLoading, setGatewayLoading] = useState(false);
  const [gatewaySaving, setGatewaySaving] = useState(false);
  const [connectionBusy, setConnectionBusy] = useState(false);
  const [gatewayMessage, setGatewayMessage] = useState('');
  const [gatewayError, setGatewayError] = useState('');

  useEffect(() => {
    if (!canManageGateway) return;
    let active = true;
    setGatewayLoading(true);
    void fetchAiGatewayBudget().then((value) => {
      if (!active) return;
      setGateway(value);
      setDraft({
        ai_enabled: value.ai_enabled,
        fallback_enabled: value.fallback_enabled,
        primary_provider: value.primary_provider,
        primary_model: value.primary_model,
        primary_base_url: value.primary_base_url,
        fallback_provider: value.fallback_provider,
        fallback_model: value.fallback_model,
        fallback_base_url: value.fallback_base_url,
        daily_cost_limit: String(value.daily_cost_limit || ''),
        monthly_cost_limit: String(value.monthly_cost_limit || ''),
        daily_token_limit: String(value.daily_token_limit || ''),
        monthly_token_limit: String(value.monthly_token_limit || ''),
        per_request_cost_limit: String(value.per_request_cost_limit || ''),
      });
      setGatewayError('');
    }).catch((error: unknown) => {
      if (active) setGatewayError(error instanceof Error ? error.message : 'تعذر تحميل إعدادات الذكاء.');
    }).finally(() => { if (active) setGatewayLoading(false); });
    return () => { active = false; };
  }, [canManageGateway]);

  function patchGateway(patch: Partial<AiGatewayDraft>) {
    setDraft((previous) => ({ ...previous, ...patch }));
    setGatewayMessage('');
  }
  async function saveGateway() {
    const daily = Number(draft.daily_cost_limit), monthly = Number(draft.monthly_cost_limit);
    const dailyTokens = Number(draft.daily_token_limit), monthlyTokens = Number(draft.monthly_token_limit);
    const perRequest = Number(draft.per_request_cost_limit);
    if (![daily,monthly,dailyTokens,monthlyTokens,perRequest].every(Number.isFinite) ||
        daily < 0 || monthly < daily || dailyTokens < 0 || monthlyTokens < dailyTokens ||
        perRequest < 0 || perRequest > daily || perRequest > monthly ||
        (draft.ai_enabled && (daily <= 0 || monthly <= 0 || dailyTokens <= 0 || monthlyTokens <= 0 || perRequest <= 0))) {
      setGatewayError('تحقق من حدود التكلفة والرموز. عند التفعيل يجب أن تكون الحدود موجبة، والحد اليومي لا يتجاوز الشهري.');
      return;
    }
    setGatewaySaving(true); setGatewayError(''); setGatewayMessage('');
    try {
      const saved = await configureAiGatewayBudget({
        ...draft, daily_cost_limit: daily, monthly_cost_limit: monthly,
        daily_token_limit: dailyTokens, monthly_token_limit: monthlyTokens, per_request_cost_limit: perRequest,
      });
      setGateway(saved);
      setGatewayMessage('حُفظت الإعدادات والحدود لهذه المؤسسة. لم يتم حفظ أي مفتاح سري في قاعدة البيانات.');
      onNotice('تم حفظ إعدادات بوابة الذكاء وحدود الاستهلاك.');
    } catch (error) {
      setGatewayError(error instanceof Error ? error.message : 'تعذر حفظ إعدادات الذكاء.');
    } finally { setGatewaySaving(false); }
  }
  async function testGateway() {
    setConnectionBusy(true); setGatewayError(''); setGatewayMessage('');
    try {
      const result = await testAiGatewayConnection();
      setGatewayMessage('نجح اتصال المزود: ' + (result.provider ?? '') + ' / ' + (result.model ?? '') +
        (result.fallback_used ? ' (عبر المزود الاحتياطي)' : '') + '. تم تسجيل الاستهلاك.');
      onNotice('اجتاز مزود الذكاء اختبار الاتصال.');
      const latest = await fetchAiGatewayBudget(); setGateway(latest);
    } catch (error) {
      setGatewayError(error instanceof Error ? error.message : 'فشل اختبار اتصال المزود.');
    } finally { setConnectionBusy(false); }
  }

  async function resolve(id: string) { try { await resolveAiAlert(id); rAlerts(); onNotice('تم حل التنبيه'); } catch (e) { onNotice(e instanceof Error ? e.message : 'خطأ'); } }
  async function taskAction(id: string, status: string) { try { await toggleAiTaskStatus(id, status); rTasks(); onNotice(status === 'completed' ? 'تم إنجاز المهمة' : 'تم تحديث المهمة'); } catch (e) { onNotice(e instanceof Error ? e.message : 'خطأ'); } }

  return <AdminPage eyebrow="الذكاء الاصطناعي" title="مركز الذكاء" description="تنبيهات ومهام ومزودون بحدود استهلاك واضحة" icon={Bot} note={`${alerts?.filter((a) => !a.is_resolved).length ?? 0} تنبيه نشط — ${tasks?.filter((t) => t.status !== 'completed').length ?? 0} مهمة معلقة`} toolbar={<Button variant="secondary" onClick={() => { rAlerts(); rTasks(); }}><RefreshCw size={16} /> تحديث</Button>}>
    {canManageGateway && <section style={{ ...card, display: 'grid', gap: 14 }}>
      <div><h2 style={{ margin: 0, fontSize: 19 }}>بوابة الذكاء والميزانية</h2><p style={quiet}>المفاتيح لا تُحفظ هنا. خزّنها كأسرار Edge Function ثم اختبر الاتصال بعد الحفظ.</p></div>
      {gatewayLoading ? <Loading /> : <>
        <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit,minmax(190px,1fr))', gap: 12 }}>
          <label style={{ display: 'grid', gap: 6 }}>المزود الأساسي
            <select style={field} value={draft.primary_provider} onChange={(e) => patchGateway({ primary_provider: e.target.value as AiGatewayDraft['primary_provider'], primary_base_url: e.target.value === 'gemini' ? 'https://generativelanguage.googleapis.com/v1beta' : 'https://api.openai.com/v1' })}>
              <option value="openai_compatible">OpenAI Compatible: OpenAI / OpenRouter / Groq / Together / DeepSeek / Mistral</option><option value="gemini">Google Gemini</option>
            </select>
          </label>
          <label style={{ display: 'grid', gap: 6 }}>معرف نموذج المزود الأساسي
            <input style={field} value={draft.primary_model} maxLength={160} onChange={(e) => patchGateway({ primary_model: e.target.value })} />
          </label>
          <label style={{ display: 'grid', gap: 6 }}>عنوان API الأساسي (HTTPS)
            <input style={field} type="url" value={draft.primary_base_url} maxLength={500} onChange={(e) => patchGateway({ primary_base_url: e.target.value })} />
          </label>
          <label style={{ display: 'grid', gap: 6 }}>المزود الاحتياطي
            <select style={field} value={draft.fallback_provider} onChange={(e) => patchGateway({ fallback_provider: e.target.value as AiGatewayDraft['fallback_provider'], fallback_base_url: e.target.value === 'gemini' ? 'https://generativelanguage.googleapis.com/v1beta' : 'https://api.openai.com/v1' })}>
              <option value="openai_compatible">OpenAI Compatible / OpenRouter</option><option value="gemini">Google Gemini</option>
            </select>
          </label>
          <label style={{ display: 'grid', gap: 6 }}>معرف النموذج الاحتياطي
            <input style={field} value={draft.fallback_model} maxLength={160} onChange={(e) => patchGateway({ fallback_model: e.target.value })} disabled={!draft.fallback_enabled} />
          </label>
          <label style={{ display: 'grid', gap: 6 }}>عنوان API الاحتياطي (HTTPS)
            <input style={field} type="url" value={draft.fallback_base_url} maxLength={500} onChange={(e) => patchGateway({ fallback_base_url: e.target.value })} disabled={!draft.fallback_enabled} />
          </label>
        </div>
        <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit,minmax(150px,1fr))', gap: 12 }}>
          {([
            ['daily_cost_limit','حد التكلفة اليومي (USD)'],
            ['monthly_cost_limit','حد التكلفة الشهري (USD)'],
            ['per_request_cost_limit','حد التكلفة للطلب (USD)'],
            ['daily_token_limit','حد الرموز اليومي'],
            ['monthly_token_limit','حد الرموز الشهري'],
          ] as const).map(([key,label]) => <label key={key} style={{ display: 'grid', gap: 6 }}>{label}
            <input style={field} type="number" min="0" step={key.includes('token') ? '1' : '0.000001'} value={draft[key]} onChange={(e) => patchGateway({ [key]: e.target.value } as Partial<AiGatewayDraft>)} />
          </label>)}
        </div>
        <div style={{ display: 'flex', gap: 16, flexWrap: 'wrap' }}>
          <label style={{ display: 'flex', alignItems: 'center', gap: 8 }}><input type="checkbox" checked={draft.ai_enabled} onChange={(e) => patchGateway({ ai_enabled: e.target.checked })} /> تفعيل مزود الذكاء</label>
          <label style={{ display: 'flex', alignItems: 'center', gap: 8 }}><input type="checkbox" checked={draft.fallback_enabled} onChange={(e) => patchGateway({ fallback_enabled: e.target.checked })} /> استخدام المزود الاحتياطي عند الفشل</label>
        </div>
        {gateway && <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit,minmax(140px,1fr))', gap: 10 }}>
          <div style={card}><span style={quiet}>التكلفة اليوم</span><strong style={{ display: 'block' }}>{Number(gateway.today_cost).toFixed(4)} USD</strong></div>
          <div style={card}><span style={quiet}>التكلفة هذا الشهر</span><strong style={{ display: 'block' }}>{Number(gateway.month_cost).toFixed(4)} USD</strong></div>
          <div style={card}><span style={quiet}>الرموز اليوم</span><strong style={{ display: 'block' }}>{formatNumber(gateway.today_tokens)}</strong></div>
          <div style={card}><span style={quiet}>الرموز هذا الشهر</span><strong style={{ display: 'block' }}>{formatNumber(gateway.month_tokens)}</strong></div>
        </div>}
        <p style={quiet}>أسرار الخادم المطلوبة عند استخدام المزود: AI_OPENAI_COMPATIBLE_API_KEY وAI_GEMINI_API_KEY، وأسعار الرمز AI_OPENAI_COMPATIBLE_INPUT_COST_PER_1K / OUTPUT_COST_PER_1K وAI_GEMINI_INPUT_COST_PER_1K / OUTPUT_COST_PER_1K. ضع القيمة صفرًا للمزود المجاني؛ لا تدخل المفاتيح في الحقول أو قاعدة البيانات.</p>
        <div style={{ display: 'flex', gap: 10, flexWrap: 'wrap' }}>
          <Button onClick={() => void saveGateway()} disabled={gatewaySaving || connectionBusy}>{gatewaySaving ? 'جارٍ الحفظ...' : 'حفظ الميزانية والمزود'}</Button>
          <Button variant="secondary" onClick={() => void testGateway()} disabled={gatewaySaving || connectionBusy || !draft.ai_enabled}>{connectionBusy ? 'جارٍ اختبار الاتصال...' : 'اختبار الاتصال'}</Button>
        </div>
        {gatewayMessage && <p role="status" style={card}>{gatewayMessage}</p>}
        {gatewayError && <ErrorBox message={gatewayError} />}
      </>}
    </section>}
    {canManageGateway && <AiGatewayOperationsPanel />}
    <div className="ai-tabs"><button className={tab === 'alerts' ? 'active' : ''} onClick={() => setTab('alerts')}><AlertTriangle size={16} /> التنبيهات</button><button className={tab === 'tasks' ? 'active' : ''} onClick={() => setTab('tasks')}><Check size={16} /> المهام</button></div>
    {tab === 'alerts' ? (
      <AiAlertsPanel alerts={alerts} loading={aLoading} error={aError} onResolve={resolve} />
    ) : (
      <AiTasksPanel tasks={tasks} loading={tLoading} error={tError} onAction={taskAction} />
    )}
  </AdminPage>;
}
type OrderReviewDraft = { quantity: string; unitPrice: string; reason: string };
type CustomerOrderAmendmentSummary = {
  status: 'pending_review' | 'approved' | 'rejected';
  note: string | null;
  review_note: string | null;
  created_at: string;
};
type CustomerOrderCancellationSummary = { reason: string; created_at: string };

export function OrderDetail({ orderId, onBack, onNotice, onBlockedChange }: { orderId: string; onBack: () => void; onNotice: (m: string) => void; onBlockedChange: (blocked: boolean) => void }) {
  const { user } = useAuth();
  const { data: order, loading: orderLoading, error: orderError, refetch: refetchOrder } = useFetch(
    () => fetchAdminOrderById(orderId),
    [orderId],
  );
  const { data: items, loading, error, refetch } = useFetch(() => fetchOrderItems(orderId), [orderId]);
  const printDocument = useMemo(
    () => projectAdminSalesOrderPrintDocument(order, items ?? [], Boolean(user?.isStaff)),
    [order, items, user?.isStaff],
  );
  const canExportOnyxOrder = Boolean(
    order && ['confirmed', 'processing', 'shipped', 'delivered'].includes(order.status) &&
    !order.quantity_review_required && !loading && !error && items?.length,
  );
  const [drafts, setDrafts] = useState<Record<string, OrderReviewDraft>>({});
  const [dirty, setDirty] = useState(false);
  const [busy, setBusy] = useState(false);
  const [exportBusy, setExportBusy] = useState(false);
  const [exportSnapshots, setExportSnapshots] = useState<OnyxSnapshotSummary[]>([]);
  const [exportSnapshotsLoading, setExportSnapshotsLoading] = useState(true);
  const [exportSnapshotsError, setExportSnapshotsError] = useState('');
  const [exportSnapshotsRefreshKey, setExportSnapshotsRefreshKey] = useState(0);
  const [selectedExportSnapshotId, setSelectedExportSnapshotId] = useState('');
  const exportRequestKey = useRef<string | null>(null);
  const [customerNote, setCustomerNote] = useState('');
  const [reviewMessage, setReviewMessage] = useState('');
  const [customerAmendment, setCustomerAmendment] = useState<CustomerOrderAmendmentSummary | null>(null);
  const [customerAmendmentError, setCustomerAmendmentError] = useState('');
  const [customerCancellation, setCustomerCancellation] = useState<CustomerOrderCancellationSummary | null>(null);
  const [customerCancellationError, setCustomerCancellationError] = useState('');
  const [returnReason, setReturnReason] = useState('');
  const [returnBusy, setReturnBusy] = useState(false);
  const [returnFeedback, setReturnFeedback] = useState<{ kind: 'error' | 'success'; message: string } | null>(null);
  const quantityInputs = useRef<Record<string, HTMLInputElement | null>>({});

  const loadCustomerAmendment = useCallback(async () => {
    setCustomerAmendmentError('');
    const { data, error: amendmentError } = await supabase
      .from('customer_order_amendments')
      .select('status,note,review_note,created_at')
      .eq('order_id', orderId)
      .order('created_at', { ascending:false })
      .limit(1)
      .maybeSingle();
    if (amendmentError) {
      setCustomerAmendment(null);
      setCustomerAmendmentError('تعذر تحميل سجل تعديل العميل المرتبط بالطلب.');
      return;
    }
    setCustomerAmendment(data as CustomerOrderAmendmentSummary | null);
  }, [orderId]);

  useEffect(() => { void loadCustomerAmendment(); }, [loadCustomerAmendment]);

  const loadCustomerCancellation = useCallback(async () => {
    setCustomerCancellationError('');
    const { data, error: cancellationError } = await supabase
      .from('customer_order_cancellations')
      .select('reason,created_at')
      .eq('order_id', orderId)
      .maybeSingle();
    if (cancellationError) {
      setCustomerCancellation(null);
      setCustomerCancellationError('تعذر تحميل سبب إلغاء العميل.');
      return;
    }
    setCustomerCancellation(data as CustomerOrderCancellationSummary | null);
  }, [orderId]);

  useEffect(() => { void loadCustomerCancellation(); }, [loadCustomerCancellation]);

  useEffect(() => {
    let active = true;
    setExportSnapshotsLoading(true);
    setExportSnapshotsError('');
    void fetchOnyxSnapshots()
      .then((snapshots) => {
        if (!active) return;
        // Only saved inventory snapshots are candidates for item-code/external-ID matching.
        const inventorySnapshots = snapshots.filter((snapshot) =>
          snapshot.report_type === 'inventory_stock' || snapshot.report_type === 'inventory',
        );
        setExportSnapshots(inventorySnapshots);
        setSelectedExportSnapshotId((current) =>
          inventorySnapshots.some((snapshot) => snapshot.id === current) ? current : '',
        );
      })
      .catch((cause: unknown) => {
        if (!active) return;
        setExportSnapshots([]);
        setExportSnapshotsError(cause instanceof Error ? cause.message : 'تعذر تحميل لقطات المصدر من المؤسسة الحالية.');
      })
      .finally(() => { if (active) setExportSnapshotsLoading(false); });
    return () => { active = false; };
  }, [exportSnapshotsRefreshKey]);

  useEffect(() => {
    if (!items) return;
    const next: Record<string, OrderReviewDraft> = {};
    for (const item of items) {
      next[item.id] = {
        quantity: String(item.proposed_quantity ?? item.approved_quantity ?? item.quantity),
        unitPrice: String(item.proposed_unit_price ?? item.approved_unit_price ?? item.unit_price_snapshot),
        reason: item.proposed_price_reason ?? item.price_override_reason ?? '',
      };
    }
    setDrafts(next);
    setDirty(false);
  }, [items]);

  const returnedOrderStatuses = ['returned','needs_customer_amendment','returned_for_adjustment'];
  const isCustomerAmendmentReview = Boolean(
    order && (returnedOrderStatuses.includes(order.status) || order.status==='pending')
      && customerAmendment?.status==='pending_review',
  );
  const editable = order?.status === 'pending' || order?.status === 'draft' || isCustomerAmendmentReview;
  const hasStaged = Boolean(order?.quantity_review_required) || Boolean(items?.some((item) =>
    item.proposed_quantity != null || item.proposed_unit_price != null,
  ));
  const blocked = dirty || hasStaged;
  const blocker = useBlocker({
    shouldBlockFn: () => blocked,
    enableBeforeUnload: () => blocked,
    withResolver: true,
  });

  useEffect(() => {
    onBlockedChange(blocked);
  }, [blocked, onBlockedChange]);

  const transitions: Record<string, string[]> = {
    draft: ['pending', 'cancelled'],
    pending: ['cancelled'],
    confirmed: ['processing', 'shipped', 'delivered', 'cancelled'],
    processing: ['shipped', 'delivered', 'cancelled'],
    shipped: ['delivered'],
    delivered: [],
    cancelled: [],
  };
  const statuses = transitions[order?.status ?? 'pending'] ?? [];
  const projectedTotal = (items ?? []).reduce((sum, item) => {
    const draft = drafts[item.id];
    const quantity = Number(draft?.quantity ?? item.quantity);
    const unitPrice = Number(draft?.unitPrice ?? item.unit_price_snapshot);
    return sum + (Number.isFinite(quantity) && Number.isFinite(unitPrice) ? quantity * unitPrice : 0);
  }, 0);

  function payload() {
    return (items ?? []).map((item) => ({
      item_id: item.id,
      quantity: Number(drafts[item.id]?.quantity ?? item.proposed_quantity ?? item.approved_quantity ?? item.quantity),
      unit_price: Number(drafts[item.id]?.unitPrice ?? item.proposed_unit_price ?? item.approved_unit_price ?? item.unit_price_snapshot),
      price_reason: (drafts[item.id]?.reason ?? item.proposed_price_reason ?? item.price_override_reason ?? '').trim() || null,
    }));
  }

  async function changeStatus(status: string) {
    if (blocked) {
      setReviewMessage('لا يمكن مغادرة مراجعة الطلب أو تغيير حالته قبل اعتماد الكميات والأسعار أو إلغاء المسودة.');
      return;
    }
    setBusy(true);
    try {
      await updateOrderStatus(orderId, status);
      await Promise.all([refetch(), refetchOrder()]);
      onNotice('تم تحديث حالة الطلب إلى: ' + status);
    } catch (cause) {
      onNotice(cause instanceof Error ? cause.message : 'تعذر تحديث حالة الطلب');
    } finally {
      setBusy(false);
    }
  }

  async function returnOrderForCustomerAmendment() {
    if (returnBusy || busy || order?.status !== 'pending' || hasStaged) return;
    const reason = returnReason.trim();
    if (reason.length < 3 || reason.length > 1000) {
      setReturnFeedback({ kind: 'error', message: 'سبب الإعادة مطلوب من 3 إلى 1000 حرف.' });
      return;
    }
    setReturnBusy(true);
    setReturnFeedback(null);
    try {
      const { data, error: rpcError } = await supabase.rpc('return_order_for_customer_amendment', {
        p_order_id: orderId,
        p_reason: reason,
      });
      if (rpcError) throw rpcError;
      if (!data || typeof data !== 'object' || Array.isArray(data)
        || (data as Record<string, unknown>)['order_id'] !== orderId
        || (data as Record<string, unknown>)['status'] !== 'returned_for_adjustment') {
        throw new Error('لم يؤكد الخادم إعادة الطلب للعميل؛ لم تُعرض العملية كناجحة.');
      }
      const customerNotified = (data as Record<string, unknown>)['customer_notified'] === true;
      const successMessage = customerNotified
        ? 'أُعيد الطلب إلى العميل وحُفظ السبب في سجل الحالة وأُرسل إشعار داخل التطبيق. لم تنشئ عملية الإعادة حجزًا مخزنيًا أو فاتورة أو قيدًا ماليًا.'
        : 'أُعيد الطلب وحُفظ السبب في سجل الحالة، لكن لم يوجد ملف عميل مرتبط لإرسال إشعار داخل التطبيق. لم تنشئ عملية الإعادة حجزًا مخزنيًا أو فاتورة أو قيدًا ماليًا.';
      setReturnReason('');
      setReturnFeedback({ kind: 'success', message: successMessage });
      await Promise.all([refetch(), refetchOrder(), loadCustomerAmendment()]);
      onBlockedChange(false);
      onNotice(successMessage);
    } catch (cause) {
      setReturnFeedback({
        kind: 'error',
        message: cause instanceof Error ? cause.message : 'تعذر إعادة الطلب؛ بقيت حالته كما هي.',
      });
    } finally {
      setReturnBusy(false);
    }
  }

  function updateDraft(itemId: string, patch: Partial<OrderReviewDraft>) {
    setDrafts((previous) => ({
      ...previous,
      [itemId]: { quantity: '', unitPrice: '', reason: '', ...previous[itemId], ...patch },
    }));
    setDirty(true);
    onBlockedChange(true);
    setReviewMessage('توجد تعديلات لم تُحفظ بعد. اعتمدها أو ألغها قبل مغادرة القسم.');
  }

  function enterNext(event: React.KeyboardEvent<HTMLInputElement>, index: number) {
    if (event.key !== 'Enter') return;
    event.preventDefault();
    const next = items?.[index + 1];
    if (next) quantityInputs.current[next.id]?.focus();
    else setReviewMessage('وصلت إلى آخر بند. احفظ المسودة ثم نفّذ اعتماد الكميات لتأكيد الطلب.');
  }

  async function stageReview() {
    if (!items?.length || busy) return;
    const lines = payload();
    if (lines.some((line) => !Number.isFinite(line.quantity) || line.quantity <= 0 || line.quantity > 10000 ||
      !Number.isFinite(line.unit_price) || line.unit_price < 0 ||
      Math.abs(line.quantity * 1000 - Math.round(line.quantity * 1000)) > 0.000001)) {
      setReviewMessage('تحقق من أن كل كمية بين 0.001 و10,000 وأن الأسعار أرقام غير سالبة.');
      return;
    }
    if (lines.some((line) => {
      const current = items.find((item) => item.id === line.item_id);
      return current && line.unit_price !== Number(current.unit_price_snapshot) && !line.price_reason;
    })) {
      setReviewMessage('سبب تعديل السعر مطلوب لكل بند تغير سعره. تعديل طلب واحد لا يغيّر سعر الكتالوج.');
      return;
    }
    setBusy(true);
    setReviewMessage('');
    try {
      const result = await reviewOrderLines(orderId, lines, 'stage', customerNote);
      await Promise.all([refetch(), refetchOrder(), loadCustomerAmendment()]);
      setDirty(false);
      onBlockedChange(Boolean(result.quantity_review_required));
      setReviewMessage(result.quantity_review_required
        ? 'حُفظت مسودة التعديلات في الخادم. ما تزال غير معتمدة؛ لا يمكن تأكيد الطلب أو مغادرة هذه المراجعة.'
        : 'حُفظت المسودة؛ راجع جميع البنود ثم أكد الطلب عند الجاهزية.');
      onNotice('تم حفظ مسودة مراجعة الطلب دون تعديل المخزون أو إصدار فاتورة.');
    } catch (cause) {
      setReviewMessage(cause instanceof Error ? cause.message : 'تعذر حفظ مسودة المراجعة');
    } finally {
      setBusy(false);
    }
  }

  async function approveReview() {
    if (!items?.length || busy) return;
    const lines = payload();
    if (lines.some((line) => !Number.isFinite(line.quantity) || line.quantity <= 0 || line.quantity > 10000 ||
      !Number.isFinite(line.unit_price) || line.unit_price < 0)) {
      setReviewMessage('تحقق من صحة جميع الكميات والأسعار قبل الاعتماد.');
      return;
    }
    if (lines.some((line) => {
      const current = items.find((item) => item.id === line.item_id);
      return current && line.unit_price !== Number(current.unit_price_snapshot) && !line.price_reason;
    })) {
      setReviewMessage('أضف سببًا لكل تعديل سعر قبل الاعتماد.');
      return;
    }
    setBusy(true);
    setReviewMessage('');
    try {
      // Submit the complete visible grid to one database transaction. When no prior draft exists,
      // the server stages this exact grid and approves it inside the same transaction; on any stock,
      // credit or invoice failure, the complete approval is rolled back.
      const result = await reviewOrderLines(orderId, lines, 'approve', customerNote);
      await Promise.all([refetch(), refetchOrder(), loadCustomerAmendment()]);
      setDirty(false);
      onBlockedChange(false);
      setReviewMessage(result.adjusted
        ? 'اعتمدت التعديلات، تأكد الطلب، أُنشئت الفاتورة من الخادم، وسُجل طلب السداد للعميل.'
        : 'اعتمدت الكميات وأُكد الطلب. أُنشئت الفاتورة وطلب السداد من الخادم.');
      onNotice('تم اعتماد الطلب ذريًا. حالة طلب السداد: ' + (result.payment_request_status ?? 'requested'));
    } catch (cause) {
      await Promise.all([refetch(), refetchOrder(), loadCustomerAmendment()]);
      setReviewMessage(cause instanceof Error ? cause.message : 'تعذر اعتماد الطلب؛ بقي الطلب دون تأكيد إذا رفض الخادم العملية.');
    } finally {
      setBusy(false);
    }
  }

  async function discardReview() {
    if (busy) return;
    setBusy(true);
    try {
      if (hasStaged && editable) await reviewOrderLines(orderId, [], 'discard', customerNote);
      if (items) {
        const next: Record<string, OrderReviewDraft> = {};
        for (const item of items) next[item.id] = {
          quantity: String(item.approved_quantity ?? item.quantity),
          unitPrice: String(item.approved_unit_price ?? item.unit_price_snapshot),
          reason: item.price_override_reason ?? '',
        };
        setDrafts(next);
      }
      setDirty(false);
      await Promise.all([refetch(), refetchOrder(), loadCustomerAmendment()]);
      onBlockedChange(false);
      setReviewMessage(isCustomerAmendmentReview
        ? 'رُفض تعديل العميل وسُجلت ملاحظة المراجعة. بقي الطلب في حالة الإرجاع، دون تغيير المخزون أو إصدار فاتورة.'
        : 'أُلغيت المسودة غير المعتمدة. لم يتغير المخزون ولم تصدر فاتورة من هذه المسودة.');
    } catch (cause) {
      setReviewMessage(cause instanceof Error ? cause.message : 'تعذر إلغاء المسودة');
    } finally {
      setBusy(false);
    }
  }

  function goBack() {
    if (blocked) {
      setReviewMessage('أكمل الاعتماد أو ألغ المسودة قبل مغادرة مراجعة الطلب.');
      return;
    }
    onBack();
  }

  async function downloadOnyxWorkbook() {
    if (!order || !items?.length || !canExportOnyxOrder || exportBusy) {
      onNotice('لا يمكن تصدير هذا الطلب للمحاسبة قبل اكتمال الاعتماد وتحميل البنود.');
      return;
    }
    if (exportSnapshotsLoading || exportSnapshotsError) {
      onNotice('تحقق من تحميل لقطات المصدر أولًا؛ تعذر التحميل لا يُعامل على أنه عدم وجود لقطة.');
      return;
    }
    setExportBusy(true);
    try {
      const requestKey = exportRequestKey.current ?? crypto.randomUUID();
      exportRequestKey.current = requestKey;
      const orderNumber = order.order_number ?? order.order_code;
      if (!orderNumber.trim()) {
        onNotice('رقم الطلب غير متاح؛ أوقف تصدير أونكس حتى استعادة مرجع الطلب.');
        return;
      }
      const workbookInput = {
        orderId: order.id,
        orderNumber,
        orderStatus: order.status,
        orderCreatedAt: order.created_at,
        customerCode: order.customer?.customer_code ?? '',
        customerName: order.customer?.business_name ?? '',
        items: items.map((item) => ({
          item_code: item.item_code ?? item.product_code,
          product_name_snapshot: item.product_name_snapshot ?? item.product_name,
          unit_snapshot: item.unit_snapshot ?? item.unit ?? null,
          quantity: item.quantity,
          approved_quantity: item.approved_quantity ?? null,
          unit_price_snapshot: item.approved_unit_price ?? item.unit_price_snapshot ?? item.unit_price,
          approved_unit_price: item.approved_unit_price ?? null,
        })),
        sourceSnapshotId: selectedExportSnapshotId || null,
      };
      // Validate the workbook before writing a durable audit event.
      let bytes = buildOnyxOrderWorkbook(workbookInput);

      // The RPC rechecks active staff identity, tenant, order state and persisted item count.
      // An audit-write failure blocks the download instead of leaving an unrecorded export.
      const { data: auditId, error: auditError } = await supabase.rpc('record_onyx_order_export', {
        p_order_id: order.id,
        p_item_count: items.length,
        p_source_snapshot_id: selectedExportSnapshotId || null,
        p_request_key: requestKey,
      });
      if (auditError || typeof auditId !== 'string' || !/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(auditId)) {
        throw new Error('تعذر تسجيل حدث التصدير في سجل التدقيق المركزي؛ لم يبدأ تنزيل الملف.');
      }

      // Bind the downloaded artifact to this durable, tenant-scoped audit record.
      // The audit only proves preparation; browser download completion is not inferred.
      bytes = buildOnyxOrderWorkbook({ ...workbookInput, exportAuditId: auditId });
      const blob = new Blob([new Uint8Array(bytes).buffer as ArrayBuffer], {
        type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      });
      const url = URL.createObjectURL(blob);
      const anchor = document.createElement('a');
      anchor.href = url;
      anchor.download = onyxOrderWorkbookFilename(workbookInput.orderNumber);
      anchor.style.display = 'none';
      document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      // Only discard the idempotency key after the download action was initiated.
      // RPC/network failures keep the same key for a safe retry.
      exportRequestKey.current = null;
      window.setTimeout(() => URL.revokeObjectURL(url), 1000);
      onNotice('تم إعداد ملف XLSX وتسجيل حدث التصدير. لم يُثبت بعد اكتمال تنزيل المتصفح أو توافق الملف مع إصدار أونكس المستهدف.');
    } catch (cause) {
      onNotice(cause instanceof Error ? cause.message : 'تعذر إعداد ملف XLSX للطلب.');
    } finally {
      setExportBusy(false);
    }
  }

  return <AdminPage eyebrow="المبيعات والعملاء" title={'الطلب #' + (order?.order_number ?? '')}
    description="راجع البنود والكميات والأسعار، ثم احفظ المسودة واعتمدها في معاملة واحدة قبل تأكيد الطلب."
    icon={Package} note="" toolbar={<div style={{ display: 'flex', gap: 8, flexWrap: 'wrap' }}>
      <Button variant="secondary" onClick={goBack} disabled={blocked || busy}><ChevronLeft size={16} /> رجوع</Button>
      <Button variant="secondary" onClick={() => window.print()} disabled={!printDocument || loading || busy || blocked}><Printer size={16} /> طباعة أمر البيع</Button>
      <Button variant="secondary" onClick={() => {
        if (!printDocument || loading || error || busy || blocked) {
          onNotice('أكمل تحميل الطلب واحفظ أو ألغِ تعديلات المراجعة قبل تصدير النسخة المحفوظة.');
          return;
        }
        try {
          downloadAdminSalesOrderWorkbookXlsx(printDocument);
          onNotice('تم إعداد كشف أمر البيع الداخلي بصيغة Excel من البيانات المحفوظة.');
        } catch (cause) {
          onNotice(cause instanceof Error ? cause.message : 'تعذر إعداد ملف Excel لأمر البيع.');
        }
      }} disabled={!printDocument || loading || Boolean(error) || busy || blocked}><Download size={16} /> تنزيل Excel داخلي</Button>
      <Button disabled={!canExportOnyxOrder || exportBusy || exportSnapshotsLoading || Boolean(exportSnapshotsError)} onClick={downloadOnyxWorkbook}><Download size={16} /> {exportBusy ? 'جارٍ تسجيل حدث التصدير...' : 'تنزيل XLSX للأونكس'}</Button>
    </div>}>
    <style>{`
      .admin-sales-order-print-document { display:none; }
      @media print {
        @page { size:A4; margin:14mm; }
        body * { visibility:hidden !important; }
        .admin-sales-order-print-document,.admin-sales-order-print-document * { visibility:visible !important; }
        .admin-sales-order-print-document {
          display:block !important; position:absolute; inset:0; width:100%;
          padding:0; color:#000 !important; background:#fff !important;
          direction:rtl; font-family:Tahoma,Arial,sans-serif;
        }
        .admin-sales-order-print-document header { display:flex; justify-content:space-between; gap:16px; border-bottom:2px solid #176b55; padding-bottom:12px; margin-bottom:14px; }
        .admin-sales-order-print-document h1 { margin:0; font-size:20px; }
        .admin-sales-order-print-document .print-meta { display:grid; grid-template-columns:repeat(2,minmax(0,1fr)); gap:7px 16px; margin:12px 0; }
        .admin-sales-order-print-document table { width:100%; border-collapse:collapse; font-size:10px; margin-top:12px; }
        .admin-sales-order-print-document th,.admin-sales-order-print-document td { border:1px solid #999 !important; padding:6px; text-align:right; color:#000 !important; }
        .admin-sales-order-print-document thead { display:table-header-group; }
        .admin-sales-order-print-document tr { break-inside:avoid; page-break-inside:avoid; }
        .admin-sales-order-print-document .print-total { margin-top:12px; text-align:left; font-size:15px; font-weight:800; }
      }
    `}</style>
    {printDocument && <section className="admin-sales-order-print-document" data-testid="admin-sales-order-print-document" dir="rtl">
      <header>
        <div><h1>متجر الأغبري | Aghbari Commerce</h1><small>مستند مبيعات داخلي</small></div>
        <div><strong>أمر البيع {printDocument.orderNumber}</strong><p>{formatDateShort(printDocument.createdAt)}</p></div>
      </header>
      <div className="print-meta">
        <span><strong>العميل:</strong> {printDocument.customerName}</span>
        <span><strong>رمز العميل:</strong> {printDocument.customerCode}</span>
        <span><strong>الحالة:</strong> {printDocument.statusLabel}</span>
        <span><strong>عدد البنود:</strong> {printDocument.totalItems === null ? 'غير متاح' : formatNumber(printDocument.totalItems)}</span>
      </div>
      {printDocument.deliveryAddress && <section>
        <strong>عنوان التوصيل المحفوظ</strong>
        {printDocument.deliveryAddress.recipientName && <p>{printDocument.deliveryAddress.recipientName}</p>}
        {printDocument.deliveryAddress.phone && <p dir="auto">{printDocument.deliveryAddress.phone}</p>}
        <p>{printDocument.deliveryAddress.addressLine1}{printDocument.deliveryAddress.addressLine2 ? '، ' + printDocument.deliveryAddress.addressLine2 : ''}</p>
        <p>{[printDocument.deliveryAddress.city, printDocument.deliveryAddress.region, printDocument.deliveryAddress.postalCode].filter(Boolean).join('، ')}{printDocument.deliveryAddress.country ? ' — ' + printDocument.deliveryAddress.country : ''}</p>
      </section>}
      <table>
        <thead><tr><th>رمز الصنف</th><th>الصنف</th><th>الوحدة</th><th>الكمية المحفوظة</th><th>سعر الوحدة المحفوظ</th><th>قيمة البند المحفوظة</th></tr></thead>
        <tbody>{printDocument.items.map((item, index) => (
          <tr key={item.itemCode + '-' + item.productName + '-' + index}>
            <td>{item.itemCode ?? '—'}</td><td>{item.productName}</td><td>{item.unit ?? '—'}</td>
            <td>{item.quantity === null ? 'غير مسجل' : formatNumber(item.quantity)}</td>
            <td>{item.unitPrice === null ? 'غير مسجل' : formatCurrency(item.unitPrice)}</td>
            <td>{item.lineTotal === null ? 'غير مسجل' : formatCurrency(item.lineTotal)}</td>
          </tr>
        ))}</tbody>
      </table>
      {printDocument.totalAmount === null
        ? <p className="print-total">إجمالي الطلب: غير متاح</p>
        : <p className="print-total">إجمالي الطلب المحفوظ: {formatCurrency(printDocument.totalAmount)}</p>}
      <small>هذا المستند يعكس بيانات الخادم المحفوظة، ولا يتضمن تعديلات شاشة المراجعة غير المعتمدة.</small>
    </section>}
    {orderLoading ? <Loading /> : orderError ? <ErrorBox message={orderError} /> : !order ? <Empty text="لم يتم العثور على الطلب المطلوب ضمن المؤسسة الحالية." /> : null}
    {orderError && <Button variant="secondary" onClick={() => { void refetchOrder(); }}>إعادة تحميل الطلب</Button>}
    {order && <section className="panel" style={{ marginTop: 12, padding: 14 }}>
      <label htmlFor="onyx-export-source-snapshot" style={{ display: 'block', fontWeight: 800, marginBottom: 6 }}>لقطة المخزون المصدرية لربط تصدير الطلب</label>
      <select id="onyx-export-source-snapshot" aria-label="لقطة مصدر أونكس للتصدير" value={selectedExportSnapshotId}
        disabled={exportSnapshotsLoading || Boolean(exportSnapshotsError) || exportBusy}
        onChange={(event) => { setSelectedExportSnapshotId(event.target.value); exportRequestKey.current = null; }}
        style={{ ...field, maxWidth: 760 }}>
        <option value="">لا تربط هذا التصدير بلقطة محفوظة</option>
        {exportSnapshots.map((snapshot) => <option key={snapshot.id} value={snapshot.id}>
          {snapshot.source_file_name || 'ملف بلا اسم'} · {snapshot.report_type} · {snapshot.created_at} · {snapshot.source_file_hash.slice(0, 12)}…
        </option>)}
      </select>
      {exportSnapshotsLoading && <p role="status" style={{ ...quiet, marginTop: 8 }}>جار تحميل لقطات المصدر من المؤسسة الفعالة…</p>}
      {exportSnapshotsError && <div role="alert" style={{ marginTop: 8 }}><p>{exportSnapshotsError}</p><Button variant="secondary" onClick={() => setExportSnapshotsRefreshKey((value) => value + 1)}>إعادة تحميل لقطات المصدر</Button></div>}
      {!exportSnapshotsLoading && !exportSnapshotsError && selectedExportSnapshotId && <p style={{ ...quiet, marginTop: 8 }}>سيُسجل مع التصدير معرّف اللقطة وبصمتها ودفعة الاستيراد، مع نتيجة مطابقة مستقلة لكل بند. البند غير المطابق أو المكرر لن يُنسب تلقائيًا إلى معرّف خارجي.</p>}
      {!exportSnapshotsLoading && !exportSnapshotsError && !selectedExportSnapshotId && <p role="note" style={{ ...quiet, marginTop: 8 }}>لم يتم ربط لقطة. سيُسجل ذلك صراحةً، ولن تُستنتج معرّفات مصدر أو مزامنة حية.</p>}
    </section>}
    {order && !canExportOnyxOrder && <p className="privacy-note" role="status" style={{ marginTop: 12 }}>
      تصدير المحاسبة متاح بعد اعتماد الطلب وإكمال مراجعة الكميات والأسعار. لا تُصدّر المسودة غير المعتمدة كمستند محاسبي.
    </p>}
    {order && canExportOnyxOrder && <p className="privacy-note" role="note" style={{ marginTop: 12 }}>
      يحتوي الملف على ورقة تفاصيل ذات 27 عمودًا بالترتيب المرجعي وورقة مستقلة لرأس المستند والعميل. الحقول غير المتاحة تُترك فارغة. يُسجل حدث إعداد التصدير خادميًا قبل بدء التنزيل، لكن ذلك لا يثبت اكتمال تنزيل المتصفح أو قبول الملف في إصدار أونكس الفعلي؛ يلزم اختبار قبول قبل الاعتماد المحاسبي.
    </p>}
    {order && <div className="order-detail-grid">
      <div className="order-info-panel">
        <div className="order-info-row"><span>العميل</span><strong>{order.customer?.business_name ?? '—'}</strong></div>
        <div className="order-info-row"><span>التاريخ</span><strong>{formatDateShort(order.created_at)}</strong></div>
        <div className="order-info-row"><span>الإجمالي المقترح</span><strong>{formatCurrency(projectedTotal)}</strong></div>
        <div className="order-info-row"><span>عدد البنود</span><strong>{formatNumber(order.total_items)}</strong></div>
        <div className="order-info-row"><span>الحالة الحالية</span><span className={'badge ' + (order.status === 'confirmed' ? 'success' : 'info')}>{ORDER_STATUS_LABELS[order.status] ?? order.status}</span></div>
        <div className="order-info-row"><span>طلب السداد</span><strong>{order.payment_request_status === 'requested' ? 'مطلوب من العميل' : order.payment_request_status ?? 'غير مطلوب'}</strong></div>
      </div>
      <div className="order-status-panel">
        <h3>تغيير الحالة</h3>
        <p>تأكيد الطلب يصدر الفاتورة ويطلب السداد. استخدم الاعتماد أدناه حتى تمر الكميات والأسعار عبر مسار المراجعة المحكوم.</p>
        <div className="order-status-btns">{statuses.map((status) =>
          <button key={status} disabled={busy || blocked} className={order.status === status ? 'active' : ''} onClick={() => void changeStatus(status)}>
            {({ pending: 'بانتظار المراجعة', processing: 'قيد التجهيز', shipped: 'تم الشحن', delivered: 'تم التسليم', cancelled: 'إلغاء الطلب' } as Record<string, string>)[status] ?? status}
          </button>,
        )}</div>
      </div>
    </div>}


    {order?.status === 'pending' && user?.roles.some((role) => ['admin','manager','staff'].includes(role)) &&
      !blocked && !hasStaged && !isCustomerAmendmentReview && (
      <section className="panel" style={{ marginTop: 16, padding: 16, borderColor: '#e6c98f' }} aria-labelledby="order-return-amendment-title">
        <h2 id="order-return-amendment-title" style={{ margin: '0 0 7px' }}>إعادة الطلب إلى العميل للتعديل</h2>
        <p style={{ margin: '0 0 10px', color: 'var(--muted-foreground, #64748b)', lineHeight: 1.8 }}>
          استخدم هذا المسار عند وجود نقص أو تعارض في الأصناف أو الكميات. يلزم توضيح السبب للعميل؛ يبقى الطلب غير معتمد ولا ينتج عنه حجز مخزون أو فاتورة.
        </p>
        <label className="form-field">
          <span>سبب إعادة الطلب (إلزامي)</span>
          <textarea rows={3} maxLength={1000} required value={returnReason}
            disabled={returnBusy || busy}
            onChange={(event) => { setReturnReason(event.target.value); setReturnFeedback(null); }}
            placeholder="مثال: الكمية المطلوبة تتجاوز المتاح؛ يرجى تعديل كمية الصنف المحدد..." />
        </label>
        {returnFeedback && <div className={returnFeedback.kind === 'error' ? 'form-error' : 'privacy-note'}
          role={returnFeedback.kind === 'error' ? 'alert' : 'status'}>{returnFeedback.message}</div>}
        <Button variant="outline" disabled={returnBusy || busy || returnReason.trim().length < 3 || blocked}
          onClick={() => void returnOrderForCustomerAmendment()}>
          {returnBusy ? 'جارٍ إعادة الطلب وإشعار العميل...' : 'إعادة الطلب إلى العميل للتعديل'}
        </Button>
      </section>
    )}
    {customerCancellationError && order?.status==='cancelled' && <div role="alert" className="form-error">{customerCancellationError}</div>}
    {customerCancellation && order?.status==='cancelled' && <section className="panel" style={{ marginTop:12, padding:14, borderColor:'#e6b6a9' }}>
      <h3 style={{ margin:'0 0 7px' }}>إلغاء بطلب العميل</h3>
      <p style={{ margin:'0 0 5px' }}>التاريخ: {formatDateShort(customerCancellation.created_at)}</p>
      <p style={{ margin:0 }}>سبب الإلغاء: {customerCancellation.reason}</p>
      <small>سُجل الإلغاء قبل تأكيد الطلب؛ لا ينشئ هذا المستند ردًا أو حركة مالية.</small>
    </section>}
    {order?.delivery_address_snapshot && <section className="panel" style={{ marginTop: 16, padding: 16 }}>
      <h3 style={{ margin: '0 0 10px' }}>عنوان التوصيل المحفوظ مع الطلب</h3>
      <p style={{ margin: '0 0 4px', fontWeight: 800 }}>{order.delivery_address_snapshot.label}</p>
      <p style={{ margin: '6px 0 4px' }}>{order.delivery_address_snapshot.recipient_name} — <span dir="auto">{order.delivery_address_snapshot.phone}</span></p>
      <p style={{ margin: '0 0 4px' }}>{order.delivery_address_snapshot.address_line1}{order.delivery_address_snapshot.address_line2 ? '، ' + order.delivery_address_snapshot.address_line2 : ''}</p>
      <p style={{ margin: '0 0 4px', color: '#536b70' }}>{[order.delivery_address_snapshot.city, order.delivery_address_snapshot.region, order.delivery_address_snapshot.postal_code].filter(Boolean).join('، ')} — {order.delivery_address_snapshot.country}</p>
      {order.delivery_address_snapshot.delivery_instructions && <p style={{ margin: '7px 0 0', color: '#536b70' }}>تعليمات المندوب: {order.delivery_address_snapshot.delivery_instructions}</p>}
    </section>}

    {order && (customerAmendment || returnedOrderStatuses.includes(order.status)) ? (
      <CustomerOrderAmendmentHistory
        orderId={orderId}
        refreshKey={[customerAmendment?.created_at ?? '', customerAmendment?.status ?? '', customerAmendment?.review_note ?? ''].join(':')}
      />
    ) : null}
    
    {editable && <section className="panel table-panel" style={{ marginTop: 16 }}>
      {customerAmendmentError && <div role="alert" className="form-error">{customerAmendmentError}</div>}
      {isCustomerAmendmentReview && <div style={{ padding:14, marginBottom:14, border:'1px solid #e6c98f', borderRadius:10, background:'#fff9ed' }}>
        <h2 style={{ margin:'0 0 7px' }}>تعديل مقدم من العميل — بانتظار قرار الإدارة</h2>
        <p style={{ margin:'0 0 5px' }}>{customerAmendment?.note || 'لم يرفق العميل ملاحظة.'}</p>
        <small>تاريخ الإرسال: {formatDateShort(customerAmendment?.created_at ?? '')}. الكميات المقترحة محفوظة كمسودة؛ لا يتغير المخزون أو الفاتورة قبل الاعتماد.</small>
      </div>}
      <div className="panel-head"><div><h2>مراجعة بنود الطلب</h2><p>Enter ينتقل إلى كمية السطر التالي. اللون الأزرق الفاتح يميز الحقول القابلة للتعديل. أي تغيير يبقى غير معتمد حتى تنفيذ الاعتماد.</p></div>
        <span className={'badge ' + (blocked ? 'warning' : 'success')}>{blocked ? 'مراجعة غير معتمدة' : 'جاهز للمراجعة'}</span>
      </div>
      {loading ? <Loading /> : error ? <ErrorBox message={error} /> : !items?.length ? <Empty text="لا توجد بنود يمكن مراجعتها." /> :
        <TableWrap><table><thead><tr><th>المنتج / SKU</th><th>الكمية المطلوبة</th><th>الكمية المقترحة/المعتمدة</th><th>السعر للوحدة</th><th>سبب تعديل السعر</th><th>الإجمالي المقترح</th></tr></thead><tbody>
          {items.map((item, index) => {
            const draft = drafts[item.id] ?? { quantity: String(item.quantity), unitPrice: String(item.unit_price_snapshot), reason: '' };
            const quantity = Number(draft.quantity);
            const price = Number(draft.unitPrice);
            const valid = Number.isFinite(quantity) && quantity > 0 && quantity <= 10000 && Number.isFinite(price) && price >= 0;
            return <tr key={item.id}>
              <td><strong>{item.product_name_snapshot}</strong><small style={{ display: 'block' }}><code>{item.item_code}</code> · {item.unit_snapshot ?? ''}</small></td>
              <td>{formatNumber(Number(item.requested_quantity ?? item.quantity))}</td>
              <td><input
                ref={(element) => { quantityInputs.current[item.id] = element; }}
                aria-label={'الكمية المقترحة ' + item.product_name_snapshot}
                type="number" min="0.001" max="10000" step="0.001"
                value={draft.quantity}
                disabled={busy}
                onChange={(event) => updateDraft(item.id, { quantity: event.target.value })}
                onKeyDown={(event) => enterNext(event, index)}
                style={{ width: 130, padding: '8px 10px', border: '1px solid #b8d7f3', borderRadius: 8, background: '#eef7ff', color: '#193b56' }}
              /></td>
              <td><input
                aria-label={'السعر المقترح ' + item.product_name_snapshot}
                type="number" min="0" max="999999999999" step="0.01"
                value={draft.unitPrice}
                disabled={busy}
                onChange={(event) => updateDraft(item.id, { unitPrice: event.target.value })}
                style={{ width: 130, padding: '8px 10px', border: '1px solid #b8d7f3', borderRadius: 8, background: '#eef7ff', color: '#193b56' }}
              /></td>
              <td><input
                aria-label={'سبب تعديل السعر ' + item.product_name_snapshot}
                value={draft.reason}
                disabled={busy}
                maxLength={500}
                onChange={(event) => updateDraft(item.id, { reason: event.target.value })}
                placeholder="مطلوب إذا تغير السعر"
                style={{ width: 180, padding: '8px 10px', border: '1px solid #d9e5eb', borderRadius: 8, background: '#fff' }}
              /></td>
              <td>{valid ? formatCurrency(quantity * price) : '—'}</td>
            </tr>;
          })}
        </tbody></table></TableWrap>}
      <label className="form-field" style={{ marginTop: 12 }}><span>ملاحظة للعميل (اختيارية)</span><textarea value={customerNote} onChange={(event) => { setCustomerNote(event.target.value); setDirty(true); onBlockedChange(true); }} maxLength={1000} rows={2} placeholder="توضيح أي تغيير في الأصناف أو الكميات" /></label>
      {reviewMessage && <div className={blocked ? 'form-error' : 'privacy-note'} role={blocked ? 'alert' : 'status'}>{reviewMessage}</div>}
      <div style={{ display: 'flex', gap: 8, flexWrap: 'wrap', marginTop: 14 }}>
        <Button variant="secondary" disabled={busy || loading || !items?.length} onClick={() => void stageReview()}>{busy ? 'جارٍ الحفظ...' : 'حفظ المسودة دون اعتماد'}</Button>
        <Button disabled={busy || loading || !items?.length} onClick={() => void approveReview()}>{busy ? 'جارٍ الاعتماد...' : 'اعتماد الكميات وتأكيد الطلب'}</Button>
        {(blocked || dirty) && <Button variant="outline" disabled={busy} onClick={() => void discardReview()}>{isCustomerAmendmentReview ? 'رفض تعديل العميل' : 'إلغاء المسودة'}</Button>}
      </div>
      {blocked && <p role="alert" style={{ color: '#9a5b13', fontWeight: 800, marginTop: 12 }}>لا يمكن مغادرة هذا القسم أو تغيير حالة الطلب قبل اعتماد الكميات/الأسعار المقترحة أو إلغاء المسودة.</p>}
    </section>}

    {!editable && items && <section className="panel table-panel" style={{ marginTop: 16 }}>
      <div className="panel-head"><div><h2>البنود المعتمدة</h2><p>الأسعار للعرض الداخلي للموظفين المخولين فقط.</p></div></div>
      {loading ? <Loading /> : error ? <ErrorBox message={error} /> : <TableWrap><table><thead><tr><th>المنتج</th><th>الرمز</th><th>الكمية المعتمدة</th><th>السعر</th><th>الإجمالي</th></tr></thead><tbody>{items.map((item: OrderItem) => <tr key={item.id}>
        <td><strong>{item.product_name_snapshot}</strong></td><td><code>{item.item_code}</code></td><td>{formatNumber(Number(item.approved_quantity ?? item.quantity))} {item.unit_snapshot ?? ''}</td><td>{formatCurrency(Number(item.approved_unit_price ?? item.unit_price_snapshot))}</td><td>{formatCurrency(Number(item.line_total))}</td>
      </tr>)}</tbody></table></TableWrap>}
      {order?.quantity_review_required && <p role="alert" style={{ color: '#9a5b13', fontWeight: 800 }}>توجد مراجعة معلقة. يجب إكمالها قبل متابعة الطلب.</p>}
      {order?.customer_adjustment_note && <p>{order?.customer_adjustment_note}</p>}
      {customerAmendment?.status==='rejected' && customerAmendment.review_note && <p role="status">ملاحظة رفض تعديل العميل: {customerAmendment.review_note}</p>}
    </section>}
    {blocker.status === 'blocked' && <div className="modal-backdrop" role="alertdialog" aria-modal="true" aria-labelledby="order-review-navigation-title">
      <section className="modal" style={{ maxWidth: 460 }} dir="rtl">
        <div className="modal-head"><h2 id="order-review-navigation-title">لا يمكن مغادرة مراجعة الطلب</h2></div>
        <p style={{ lineHeight: 1.8 }}>توجد كميات أو أسعار أو ملاحظات غير معتمدة. اعتمد التعديلات أو ألغِ المسودة قبل الانتقال إلى صفحة أخرى. سيبقى الطلب مفتوحًا حتى إكمال المراجعة.</p>
        <div className="modal-actions"><button type="button" className="btn primary" onClick={() => blocker.reset()}>العودة إلى المراجعة</button></div>
      </section>
    </div>}
  </AdminPage>;
}

export function Suppliers({ onNotice, initialSearch, initialSupplierInvoiceId }: { onNotice: (m: string) => void; initialSearch?: string; initialSupplierInvoiceId?: string }) {
  const { data, loading, error, refetch } = useFetch(fetchSuppliers);
  const [modal, setModal] = useState(false);
  const [query, setQuery] = useState(initialSearch ?? '');
  useEffect(() => { if (initialSearch?.trim()) setQuery(initialSearch); }, [initialSearch]);
  const [statusFilter, setStatusFilter] = useState<'all' | 'active' | 'inactive'>('all');
  const visibleSuppliers = useMemo(() => {
    const normalizedQuery = query.trim().toLocaleLowerCase('ar');
    return (data ?? []).filter((supplier) => {
      const searchable = [
        supplier.name,
        supplier.supplier_code,
        supplier.contact_name,
        supplier.phone,
        supplier.email,
        supplier.address,
      ].filter(Boolean).join(' ').toLocaleLowerCase('ar');
      const matchesQuery = !normalizedQuery || searchable.includes(normalizedQuery);
      const matchesStatus = statusFilter === 'all' || supplier.status === statusFilter;
      return matchesQuery && matchesStatus;
    });
  }, [data, query, statusFilter]);
  return <AdminPage
    eyebrow="إدارة البيانات"
    title="الموردون"
    description="إدارة دليل الموردين وجهات الاتصال"
    icon={Package}
    note={data ? `${data.length} مورد` : 'عدد الموردين غير متاح'}
    toolbar={<><Button variant="secondary" onClick={refetch}><RefreshCw size={16} /> تحديث</Button><Button onClick={() => setModal(true)}><Plus size={17} /> إضافة مورد</Button></>}
  >
    {loading ? <Loading /> : error ? <ErrorBox message={error} /> : !data ?
      <Empty text="تعذر التحقق من دليل الموردين؛ حدّث البيانات." /> :
      <>
        <div className="table-head" style={{ alignItems: 'center', flexWrap: 'wrap', gap: 12 }}>
          <h2>دليل الموردين</h2>
          <label className="search-field" style={{ flex: '1 1 240px', minWidth: 0 }}>
            <Search size={16} />
            <input
              type="search"
              aria-label="البحث في دليل الموردين"
              placeholder="اسم المورد أو الكود أو جهة الاتصال أو الهاتف..."
              value={query}
              onChange={(event) => setQuery(event.target.value)}
            />
          </label>
          <div role="group" aria-label="تصفية الموردين حسب الحالة" style={{ display: 'flex', flexWrap: 'wrap', gap: 6 }}>
            <button type="button" className="btn outline" aria-pressed={statusFilter === 'all'} onClick={() => setStatusFilter('all')}>الكل</button>
            <button type="button" className="btn outline" aria-pressed={statusFilter === 'active'} onClick={() => setStatusFilter('active')}>نشط</button>
            <button type="button" className="btn outline" aria-pressed={statusFilter === 'inactive'} onClick={() => setStatusFilter('inactive')}>غير نشط</button>
          </div>
        </div>
        <p role="status" aria-live="polite" style={{ margin: '8px 0 12px', color: 'var(--muted-foreground, #64748b)', fontSize: 13 }}>
          عرض {visibleSuppliers.length} من {data.length} مورد
        </p>
        {data.length === 0 ? <Empty text="لا يوجد موردون مسجلون حتى الآن." /> :
          visibleSuppliers.length === 0 ? <Empty text="لا توجد نتائج مطابقة لمعايير البحث أو التصفية." /> :
          <TableWrap><table><thead><tr><th>المورد</th><th>جهة الاتصال</th><th>الهاتف</th><th>البريد</th><th>العنوان</th><th>الحالة</th></tr></thead><tbody>{visibleSuppliers.map((s: Supplier) => <tr key={s.id}><td><strong>{s.name}</strong><small>{s.supplier_code ?? '—'}</small></td><td>{s.contact_name ?? '—'}</td><td>{s.phone ?? '—'}</td><td>{s.email ?? '—'}</td><td>{s.address ?? '—'}</td><td><span className={`badge ${s.status === 'active' ? 'success' : 'warning'}`}>{s.status}</span></td></tr>)}</tbody></table></TableWrap>}
      </>
    }
    <Suspense fallback={<div role="status" style={{ marginBlock: 16, color: 'var(--muted-foreground, #64748b)' }}>جار تحميل المساحات المالية للموردين...</div>}>
      <SupplierFinancialWorkspaceHub {...(initialSupplierInvoiceId !== undefined ? { initialSupplierInvoiceId } : {})} />
    </Suspense>
    {modal && <SupplierModal onClose={() => setModal(false)} onSaved={() => { setModal(false); void refetch(); onNotice('تمت إضافة المورد'); }} />}
  </AdminPage>;
}
function SupplierModal({ onClose, onSaved }: { onClose: () => void; onSaved: () => void }) {
  const [name, setName] = useState('');
  const [contact, setContact] = useState('');
  const [phone, setPhone] = useState('');
  const [email, setEmail] = useState('');
  const [address, setAddress] = useState('');
  const [error, setError] = useState('');
  const [saving, setSaving] = useState(false);

  async function save() {
    const cleanName = name.trim();
    const cleanEmail = email.trim();
    const cleanAddress = address.trim();
    if (!cleanName) { setError('اسم المورد مطلوب'); return; }
    if (cleanEmail && !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(cleanEmail)) {
      setError('البريد الإلكتروني غير صالح');
      return;
    }
    if (saving) return;
    setSaving(true);
    setError('');
    try {
      await createSupplier({
        name: cleanName,
        contact_name: contact.trim() || null,
        phone: phone.trim() || null,
        email: cleanEmail || null,
        address: cleanAddress || null,
        supplier_code: `SUP-${Date.now().toString().slice(-5)}`,
        status: 'active',
      });
      onSaved();
    } catch (e) {
      setError(e instanceof Error ? e.message : 'تعذر حفظ المورد');
    } finally {
      setSaving(false);
    }
  }

  return <Modal title="إضافة مورد" onClose={onClose}>
    <Field label="اسم المورد"><input value={name} onChange={(e) => setName(e.target.value)} disabled={saving} required /></Field>
    <div className="form-grid">
      <Field label="جهة الاتصال"><input value={contact} onChange={(e) => setContact(e.target.value)} disabled={saving} maxLength={200} /></Field>
      <Field label="الهاتف"><input value={phone} onChange={(e) => setPhone(e.target.value)} disabled={saving} maxLength={40} /></Field>
      <Field label="البريد الإلكتروني"><input type="email" value={email} onChange={(e) => setEmail(e.target.value)} disabled={saving} maxLength={254} /></Field>
      <Field label="العنوان"><input value={address} onChange={(e) => setAddress(e.target.value)} disabled={saving} maxLength={500} /></Field>
    </div>
    {error && <div className="form-error" role="alert">{error}</div>}
    <div className="modal-actions">
      <Button variant="outline" onClick={onClose} disabled={saving}>إلغاء</Button>
      <Button onClick={save} disabled={saving}>{saving ? 'جارٍ الحفظ...' : 'حفظ'}</Button>
    </div>
  </Modal>;
}

export function Devices({ onNotice }: { onNotice: (m: string) => void }) {
  const { data: customers } = useFetch(async () => { const { organizationId } = await getCurrentTenantScope(); const { data, error } = await supabase.from('customers').select('*').eq('organization_id', organizationId).order('created_at', { ascending: false }); if (error) throw error; return data ?? []; });
  const [query, setQuery] = useState('');
  const rows = (customers ?? []).filter((c: { business_name: string; customer_code: string; phone: string | null }) => `${c.business_name} ${c.customer_code} ${c.phone ?? ''}`.includes(query));
  return <AdminPage eyebrow="المبيعات والعملاء" title="أجهزة العملاء" description="متابعة أجهزة البيع لدى العملاء" icon={Smartphone} note={`${customers?.length ?? 0} جهاز مسجل`} toolbar={<Button variant="secondary" onClick={() => onNotice('تم تحديث الحالة')}><RefreshCw size={16} /> تحديث</Button>}>
    <div className="table-head"><h2>قائمة الأجهزة</h2><label className="search-field"><Search size={16} /><input value={query} onChange={(e) => setQuery(e.target.value)} placeholder="بحث..." /></label></div>
    <TableWrap><table><thead><tr><th>العميل</th><th>الكود</th><th>الهاتف</th><th>الحالة</th><th /></tr></thead><tbody>{rows.map((c: { id: string; business_name: string; customer_code: string; phone: string | null; status: string }) => <tr key={c.id}><td><strong>{c.business_name}</strong></td><td><code>{c.customer_code}</code></td><td>{c.phone ?? '—'}</td><td><span className={`badge ${c.status === 'approved' ? 'success' : 'warning'}`}>{c.status}</span></td><td><button className="row-action"><ExternalLink size={15} /></button></td></tr>)}</tbody></table></TableWrap>
  </AdminPage>;
}

export function SettingsPage({ onNotice }: { onNotice: (m: string) => void }) {
  const { user } = useAuth();
  const canManageRoles = Boolean(user?.roles.includes('admin'));
  const canManageStorefrontContent = Boolean(user?.roles.some((role) => role === 'admin' || role === 'manager'));
  const { data: settings, loading, error, refetch } = useFetch(fetchSettings);
  const [tab, setTab] = useState<'general' | 'storefront' | 'appearance' | 'access' | 'announcements' | 'integrations'>('general');
  const [saving, setSaving] = useState(false);
  const map = useMemo(() => { const m: Record<string, unknown> = {}; settings?.forEach((s: AdminSetting) => m[s.key] = s.value); return m; }, [settings]);
  const savedTheme = useMemo(
    () => resolveAdminThemePalette(map.theme_palette, map.theme_primary, map.theme_accent),
    [map.theme_palette, map.theme_primary, map.theme_accent],
  );
  const [themeDraft, setThemeDraft] = useState<AdminThemePalette>(savedTheme);
  useEffect(() => setThemeDraft(savedTheme), [savedTheme]);

  async function save(key: string, value: unknown, category: string) { setSaving(true); try { await updateSetting(key, value, category); refetch(); onNotice('تم حفظ الإعداد'); } catch (e) { onNotice(e instanceof Error ? e.message : 'خطأ'); } finally { setSaving(false); } }

  async function saveThemePalette(next: AdminThemePalette) {
    if (!canManageStorefrontContent) return;
    setSaving(true);
    try {
      const palette = resolveAdminThemePalette(next);
      await updateSetting('theme_palette', palette, 'appearance');
      await refetch();
      window.dispatchEvent(new Event(ADMIN_THEME_UPDATE_EVENT));
      onNotice('تم حفظ لوحة المظهر وتطبيقها على صفحات المؤسسة.');
    } catch (cause) {
      onNotice(cause instanceof Error ? cause.message : 'تعذر حفظ لوحة المظهر.');
    } finally {
      setSaving(false);
    }
  }

  return <AdminPage eyebrow="النظام" title="الإعدادات العامة" description="تحكم كامل في إعدادات المتجر والمظهر" icon={Settings} note="" toolbar={<Button variant="secondary" onClick={refetch}><RefreshCw size={16} /> تحديث</Button>}>
    {loading ? <Loading /> : error ? <ErrorBox message={error} /> : !settings ? <Empty text="تعذر التحقق من الإعدادات؛ حدّث البيانات." /> : <>
      <div className="settings-tabs">
        <button type="button" className={tab === 'general' ? 'active' : ''} aria-pressed={tab === 'general'} onClick={() => setTab('general')}>عام</button>
        <button type="button" className={tab === 'storefront' ? 'active' : ''} aria-pressed={tab === 'storefront'} onClick={() => setTab('storefront')}>المتجر</button>
        <button type="button" className={tab === 'appearance' ? 'active' : ''} aria-pressed={tab === 'appearance'} onClick={() => setTab('appearance')}>المظهر</button>
        {canManageStorefrontContent && <>
          <button type="button" className={tab === 'announcements' ? 'active' : ''} aria-pressed={tab === 'announcements'} onClick={() => setTab('announcements')}>إعلانات المتجر</button>
        </>}
        {canManageStorefrontContent && <button type="button" className={tab === 'integrations' ? 'active' : ''} aria-pressed={tab === 'integrations'} onClick={() => setTab('integrations')}>التكاملات (Onyx / WhatsApp)</button>}
        {canManageRoles && <button type="button" className={tab === 'access' ? 'active' : ''} aria-pressed={tab === 'access'} onClick={() => setTab('access')}>المستخدمون والصلاحيات</button>}
      </div>
      {tab === 'general' && <SettingsPanel title="معلومات المتجر"><SettingInput label="اسم المتجر" value={(map.store_name as string) ?? ''} onSave={(v) => save('store_name', v, 'general')} saving={saving} /><SettingInput label="الوصف المختصر" value={(map.store_tagline as string) ?? ''} onSave={(v) => save('store_tagline', v, 'general')} saving={saving} /><SettingInput label="الهاتف" value={(map.store_phone as string) ?? ''} onSave={(v) => save('store_phone', v, 'general')} saving={saving} /><SettingInput label="البريد" value={(map.store_email as string) ?? ''} onSave={(v) => save('store_email', v, 'general')} saving={saving} /><SettingInput label="العنوان" value={(map.store_address as string) ?? ''} onSave={(v) => save('store_address', v, 'general')} saving={saving} /></SettingsPanel>}
      {tab === 'storefront' && <>
        <SettingsPanel title="إعدادات المتجر">
          <SettingInput label="عنوان البانر" value={(map.hero_title as string) ?? ''} onSave={(v) => save('hero_title', v, 'storefront')} saving={saving} />
          <SettingInput label="نص البانر الفرعي" value={(map.hero_subtitle as string) ?? ''} onSave={(v) => save('hero_subtitle', v, 'storefront')} saving={saving} />
          {canManageStorefrontContent && <StorefrontArtworkPicker label="الرسم التوضيحي لبانر المتجر"
            value={normalizeStorefrontArtworkKey(map.hero_artwork)} previewName="بانر متجر الأغبري" disabled={saving}
            onChange={(value) => void save('hero_artwork', value, 'storefront')} />}
          <SettingToggle label="شريط العرض المتحرك" value={(map.ticker_enabled as boolean) ?? true} onSave={(v) => save('ticker_enabled', v, 'storefront')} saving={saving} />
          <SettingToggle label="إظهار المنتجات النافدة" value={(map.show_out_of_stock as boolean) ?? true} onSave={(v) => save('show_out_of_stock', v, 'storefront')} saving={saving} />
        </SettingsPanel>
        {canManageStorefrontContent && <SettingsPanel title="خصوصية الأسعار والمبالغ">
          <p className="privacy-note">تُطبّق هذه الخيارات في الخادم؛ تعطيل العرض يعني حذف قيم الأسعار والإجماليات من استجابة العميل، وليس إخفاءها بالشكل فقط.</p>
          <SettingToggle label="إظهار السعر على بطاقات المنتجات" value={(map.show_price_on_cards as boolean) ?? true} onSave={(v) => save('show_price_on_cards', v, 'storefront')} saving={saving} />
          <SettingToggle label="إظهار أسعار السلة ومراجعة الطلب" value={(map.show_price_in_cart as boolean) ?? false} onSave={(v) => save('show_price_in_cart', v, 'storefront')} saving={saving} />
          <SettingToggle label="إظهار الأسعار في الطلبات" value={(map.show_price_in_orders as boolean) ?? false} onSave={(v) => save('show_price_in_orders', v, 'storefront')} saving={saving} />
          <SettingToggle label="إظهار الأسعار والإجماليات في فاتورة العميل" value={(map.show_price_in_invoice as boolean) ?? false} onSave={(v) => save('show_price_in_invoice', v, 'storefront')} saving={saving} />
          <SettingToggle label="إظهار فئة السعر في واجهات العميل" value={(map.show_customer_tier_in_customer_views as boolean) ?? false} onSave={(v) => save('show_customer_tier_in_customer_views', v, 'storefront')} saving={saving} />
        </SettingsPanel>}
      </>}
      {tab === 'appearance' && <SettingsPanel title="ألوان النظام">
        <section aria-label="إعداد مظهر المؤسسة" style={{ display: 'grid', gap: 16 }}>
          <div>
            <h3 style={{ margin: '0 0 5px', fontSize: 14, fontWeight: 800 }}>قوالب الهوية البصرية</h3>
            <p style={{ ...quiet, lineHeight: 1.8 }}>اختر قالباً جاهزاً أو عدّل اللونين يدويًا. تُحفظ اللوحة مع المؤسسة وتُطبّق على متغيرات التصميم المشتركة.</p>
          </div>
          {!canManageStorefrontContent && <p role="status" style={{ ...quiet, padding: 10, border: '1px solid var(--border)', borderRadius: 8 }}>المظهر للقراءة فقط لهذا الدور؛ اطلب من مدير المؤسسة حفظ التغييرات.</p>}
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(190px, 1fr))', gap: 10 }}>
            {ADMIN_THEME_PRESETS.map((preset) => (
              <button
                key={preset.id}
                type="button"
                aria-pressed={themeDraft.id === preset.id && themeDraft.primary.toLowerCase() === preset.primary.toLowerCase() && themeDraft.accent.toLowerCase() === preset.accent.toLowerCase()}
                disabled={!canManageStorefrontContent || saving}
                onClick={() => setThemeDraft({ id: preset.id, primary: preset.primary, accent: preset.accent })}
                style={{ display: 'grid', gap: 8, textAlign: 'right', border: themeDraft.id === preset.id ? '2px solid var(--primary)' : '1px solid var(--border)', borderRadius: 11, padding: 12, background: 'var(--card)', color: 'var(--foreground)', opacity: !canManageStorefrontContent ? 0.75 : 1 }}
              >
                <strong style={{ fontSize: 13 }}>{preset.label}</strong>
                <span style={{ ...quiet, fontSize: 11 }}>{preset.description}</span>
                <span style={{ display: 'flex', gap: 6 }}>
                  <span aria-label={`اللون الأساسي ${preset.primary}`} style={{ width: 26, height: 26, borderRadius: 7, background: preset.primary, border: '1px solid var(--border)' }} />
                  <span aria-label={`لون التمييز ${preset.accent}`} style={{ width: 26, height: 26, borderRadius: 7, background: preset.accent, border: '1px solid var(--border)' }} />
                </span>
              </button>
            ))}
          </div>
          <div style={{ display: 'grid', gridTemplateColumns: 'repeat(auto-fit, minmax(180px, 1fr))', gap: 12 }}>
            <label style={{ display: 'grid', gap: 7, fontSize: 12, fontWeight: 750 }}>
              اللون الأساسي
              <input type="color" value={themeDraft.primary} disabled={!canManageStorefrontContent || saving} onChange={(event) => setThemeDraft((current) => ({ ...current, id: 'custom', primary: event.target.value }))} style={{ width: '100%', height: 42, border: '1px solid var(--border)', borderRadius: 8, padding: 4, background: 'var(--card)' }} />
            </label>
            <label style={{ display: 'grid', gap: 7, fontSize: 12, fontWeight: 750 }}>
              لون التمييز
              <input type="color" value={themeDraft.accent} disabled={!canManageStorefrontContent || saving} onChange={(event) => setThemeDraft((current) => ({ ...current, id: 'custom', accent: event.target.value }))} style={{ width: '100%', height: 42, border: '1px solid var(--border)', borderRadius: 8, padding: 4, background: 'var(--card)' }} />
            </label>
          </div>
          <div aria-label="معاينة المظهر قبل الحفظ" style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 12, flexWrap: 'wrap', padding: 16, border: '1px solid var(--border)', borderRadius: 12, background: 'var(--background)' }}>
            <div style={{ display: 'grid', gap: 5 }}>
              <strong style={{ fontSize: 14 }}>معاينة هوية المؤسسة</strong>
              <span style={{ ...quiet, fontSize: 11 }}>تظهر التغييرات بعد الحفظ على الشاشات المرتبطة بنفس المؤسسة.</span>
              <span style={{ display: 'inline-flex', width: 'fit-content', gap: 6, alignItems: 'center', padding: '5px 9px', borderRadius: 999, background: themeDraft.accent, color: getAdminThemeTextColor(themeDraft.accent), fontSize: 11, fontWeight: 800 }}>عنصر مميز</span>
            </div>
            <div style={{ display: 'flex', alignItems: 'center', gap: 8, padding: 12, borderRadius: 10, background: themeDraft.primary, color: getAdminThemeTextColor(themeDraft.primary) }}>
              <strong style={{ fontSize: 12 }}>متجر الأغبري</strong>
              <span style={{ width: 9, height: 9, borderRadius: '50%', background: themeDraft.accent }} />
            </div>
          </div>
          <div style={{ display: 'flex', justifyContent: 'flex-start', gap: 8, flexWrap: 'wrap' }}>
            <Button variant="outline" disabled={!canManageStorefrontContent || saving} onClick={() => void saveThemePalette(DEFAULT_ADMIN_THEME_PALETTE)}>استعادة الافتراضي</Button>
            <Button disabled={!canManageStorefrontContent || saving} onClick={() => void saveThemePalette(themeDraft)}>{saving ? 'جارٍ الحفظ والتطبيق…' : 'حفظ وتطبيق المظهر'}</Button>
          </div>
        </section>
      </SettingsPanel>}

      {tab === 'integrations' && canManageStorefrontContent && <IntegrationsSettingsTab />}
      {tab === 'announcements' && canManageStorefrontContent && <StorefrontAnnouncementManager onNotice={onNotice} />}
      {tab === 'access' && canManageRoles && user && <>
        <OrganizationStaffInvitations />
        <AdminAccessMatrix />
        <OrganizationRoleManagement currentProfileId={user.profileId} onNotice={onNotice} />
      </>}
    </>}
  </AdminPage>;
}



type AnnouncementDraft = {
  id: string | null; title: string; content: string; href: string; color: string; priority: string;
  visualKey: StorefrontArtworkKey;
  isActive: boolean; startsAt: string; endsAt: string; audience: StorefrontAnnouncementAudience;
};
function newAnnouncementDraft(): AnnouncementDraft {
  return { id: null, title: '', content: '', href: '', color: '#B99347', priority: '100', visualKey: 'general', isActive: true, startsAt: '', endsAt: '', audience: 'all' };
}
function announcementDateInput(value: string | null | undefined): string {
  if (!value) return '';
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return '';
  return new Date(date.getTime() - date.getTimezoneOffset() * 60000).toISOString().slice(0, 16);
}
function announcementDateISO(value: string): string | null {
  if (!value) return null;
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) throw new Error('تاريخ الإعلان غير صالح.');
  return date.toISOString();
}
function StorefrontAnnouncementManager({ onNotice }: { onNotice: (message: string) => void }) {
  const { data: announcements, loading, error, refetch } = useFetch(fetchAdminStorefrontAnnouncements);
  const [draft, setDraft] = useState<AnnouncementDraft>(() => newAnnouncementDraft());
  const [formOpen, setFormOpen] = useState(false);
  const [saving, setSaving] = useState(false);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [formError, setFormError] = useState('');

  function editAnnouncement(row: StorefrontAnnouncement) {
    setDraft({ id: row.id, title: row.title, content: row.content ?? '', href: row.href ?? '', color: row.color,
      priority: String(row.priority), visualKey: normalizeStorefrontArtworkKey(row.visual_key),
      isActive: row.is_active, startsAt: announcementDateInput(row.starts_at),
      endsAt: announcementDateInput(row.ends_at), audience: row.audience });
    setFormError('');
    setFormOpen(true);
  }
  function cancelForm() { setDraft(newAnnouncementDraft()); setFormError(''); setFormOpen(false); }
  async function persist(input: StorefrontAnnouncementInput) {
    await saveStorefrontAnnouncement(input);
    await refetch();
  }
  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setFormError('');
    const priority = Number(draft.priority);
    if (!draft.title.trim() || draft.title.trim().length > 120) { setFormError('اسم الإعلان مطلوب وبحد أقصى 120 حرفًا.'); return; }
    if (!Number.isInteger(priority) || priority < 0 || priority > 10000) { setFormError('الأولوية يجب أن تكون عددًا صحيحًا من 0 إلى 10000.'); return; }
    try {
      const startsAt = announcementDateISO(draft.startsAt), endsAt = announcementDateISO(draft.endsAt);
      if (startsAt && endsAt && Date.parse(endsAt) <= Date.parse(startsAt)) { setFormError('وقت النهاية يجب أن يكون بعد وقت البداية.'); return; }
      setSaving(true);
      await persist({ id: draft.id, title: draft.title.trim(), content: draft.content.trim() || null,
        href: draft.href.trim() || null, color: draft.color, priority, is_active: draft.isActive,
        starts_at: startsAt, ends_at: endsAt, audience: draft.audience, visual_key: draft.visualKey });
      cancelForm(); onNotice('تم حفظ الإعلان وتسجيل التغيير في سجل التدقيق.');
    } catch (cause) {
      setFormError(cause instanceof Error ? cause.message : 'تعذر حفظ الإعلان.');
    } finally { setSaving(false); }
  }
  async function changeActive(row: StorefrontAnnouncement) {
    setBusyId(row.id);
    try {
      await persist({ id: row.id, title: row.title, content: row.content, href: row.href, color: row.color,
        priority: row.priority, is_active: !row.is_active, starts_at: row.starts_at, ends_at: row.ends_at,
        audience: row.audience,
        ...(row.visual_key !== undefined ? { visual_key: row.visual_key } : {}) });
      onNotice(row.is_active ? 'تم تعطيل الإعلان.' : 'تم تفعيل الإعلان وفق فترة النشر المحددة.');
    } catch (cause) { onNotice(cause instanceof Error ? cause.message : 'تعذر تغيير حالة الإعلان.'); }
    finally { setBusyId(null); }
  }
  return (
    <section className="sf-announcement-manager" aria-labelledby="sf-announcement-manager-title">
      <div className="sf-announcement-manager-head">
        <div><h2 id="sf-announcement-manager-title">إعلانات المتجر</h2><p>تحرير الإعلانات وفترة النشر والجمهور. تغييراتك محفوظة في سجل التدقيق.</p></div>
        <div className="sf-announcement-manager-actions">
          <Button variant="secondary" onClick={() => void refetch()} disabled={loading}><RefreshCw size={16} /> تحديث القائمة</Button>
          <Button onClick={() => { setDraft(newAnnouncementDraft()); setFormError(''); setFormOpen(true); }}><Plus size={16} /> إعلان جديد</Button>
        </div>
      </div>
      {formOpen && <form className="sf-announcement-form" onSubmit={(event) => void submit(event)}>
        <div className="sf-announcement-form-heading"><h3>{draft.id ? 'تعديل إعلان' : 'إنشاء إعلان'}</h3>
          <button type="button" className="btn btn-ghost" onClick={cancelForm} disabled={saving}>إلغاء</button></div>
        <label>عنوان الإعلان <input required maxLength={120} value={draft.title} onChange={(event) => setDraft((p) => ({ ...p, title: event.target.value }))} /></label>
        <label>النص المختصر <textarea maxLength={600} rows={3} value={draft.content} onChange={(event) => setDraft((p) => ({ ...p, content: event.target.value }))} /></label>
        <label>الرابط الداخلي أو HTTPS <input maxLength={500} placeholder="/products أو https://example.com" value={draft.href} onChange={(event) => setDraft((p) => ({ ...p, href: event.target.value }))} /></label>
        <StorefrontArtworkPicker label="الرسم التوضيحي للإعلان" value={draft.visualKey}
          onChange={(value) => setDraft((p) => ({ ...p, visualKey: value }))}
          previewName={draft.title || "إعلان متجر الأغبري"} disabled={saving} />
        <div className="sf-announcement-form-grid">
          <label>لون التمييز <input type="color" value={draft.color} onChange={(event) => setDraft((p) => ({ ...p, color: event.target.value }))} /></label>
          <label>الأولوية <input type="number" min={0} max={10000} step={1} required value={draft.priority} onChange={(event) => setDraft((p) => ({ ...p, priority: event.target.value }))} /></label>
          <label>بدء النشر <input type="datetime-local" value={draft.startsAt} onChange={(event) => setDraft((p) => ({ ...p, startsAt: event.target.value }))} /></label>
          <label>انتهاء النشر <input type="datetime-local" value={draft.endsAt} onChange={(event) => setDraft((p) => ({ ...p, endsAt: event.target.value }))} /></label>
          <label>الجمهور <select value={draft.audience} onChange={(event) => setDraft((p) => ({ ...p, audience: event.target.value as StorefrontAnnouncementAudience }))}>
            <option value="all">جميع الزوار</option><option value="customers">العملاء المسجلون</option><option value="staff">الموظفون المخولون</option>
          </select></label>
          <label className="sf-announcement-active-control"><input type="checkbox" checked={draft.isActive} onChange={(event) => setDraft((p) => ({ ...p, isActive: event.target.checked }))} /> منشور</label>
        </div>
        {formError && <p role="alert" className="sf-announcement-form-error">{formError}</p>}
        <div className="sf-announcement-form-actions">
          <Button type="submit" disabled={saving}>{saving ? 'جارٍ الحفظ...' : <><Save size={16} /> حفظ الإعلان</>}</Button>
          <Button type="button" variant="secondary" disabled={saving} onClick={cancelForm}>إلغاء</Button>
        </div>
      </form>}
      {loading ? <Loading /> : error ? <ErrorBox message={error} /> : !announcements?.length ? (
        <div className="sf-announcement-empty" role="status">لا توجد إعلانات محفوظة لهذه المؤسسة. أنشئ إعلانًا عند وجود محتوى حقيقي للنشر.</div>
      ) : <div className="sf-announcement-admin-list">{announcements.map((row) => (
        <article key={row.id} className="sf-announcement-admin-card">
          <div className="sf-announcement-admin-title"><span style={{ borderColor: row.color }} className="sf-announcement-color-mark" />
            <div><h3>{row.title}</h3><p>{row.content || 'بدون نص إضافي'}</p></div>
            <span className={row.is_active ? 'badge success' : 'badge warning'}>{row.is_active ? 'نشط' : 'متوقف'}</span>
          </div>
          <dl className="sf-announcement-metadata">
            <div><dt>الأولوية</dt><dd>{row.priority}</dd></div>
            <div><dt>الجمهور</dt><dd>{row.audience === 'all' ? 'الجميع' : row.audience === 'customers' ? 'العملاء' : 'الموظفون'}</dd></div>
            <div><dt>بداية النشر</dt><dd>{row.starts_at ? new Date(row.starts_at).toLocaleString('ar') : 'دون بداية'}</dd></div>
            <div><dt>نهاية النشر</dt><dd>{row.ends_at ? new Date(row.ends_at).toLocaleString('ar') : 'دون نهاية'}</dd></div>
            <div><dt>الرابط</dt><dd>{row.href || 'بدون رابط'}</dd></div>
          </dl>
          <div className="sf-announcement-card-actions"><Button variant="secondary" onClick={() => editAnnouncement(row)}>تعديل</Button>
            <Button variant="secondary" disabled={busyId === row.id} onClick={() => void changeActive(row)}>{busyId === row.id ? 'جارٍ التحديث...' : row.is_active ? 'تعطيل' : 'تفعيل'}</Button></div>
        </article>
      ))}</div>}
    </section>
  );
}

type ManagedOrganizationProfile = {
  profile_id: string;
  full_name: string;
  email: string | null;
  is_active: boolean;
  roles: string[];
};

const ROLE_OPTIONS = [
  { value: 'admin', label: 'مدير النظام', detail: 'الإدارة الكاملة وإدارة الصلاحيات.' },
  { value: 'manager', label: 'مدير', detail: 'تشغيل الأقسام وصلاحيات المالية المعتمدة.' },
  { value: 'staff', label: 'موظف تشغيل', detail: 'الطلبات والمهام التشغيلية دون صلاحيات المحاسبة.' },
  { value: 'accountant', label: 'محاسب', detail: 'الفواتير والتحصيل فقط، دون أقسام التشغيل.' },
  { value: 'customer_manager', label: 'مسؤول العملاء', detail: 'إدارة ملفات العملاء المعينين دون كشف البيانات المالية الحساسة.' },
  { value: 'customer', label: 'عميل', detail: 'واجهة المتجر والحساب التجاري — حساب مستقل عن الموظفين.' },
] as const;

function OrganizationRoleManagement({ currentProfileId, onNotice }: { currentProfileId: string; onNotice: (m: string) => void }) {
  const [rows, setRows] = useState<ManagedOrganizationProfile[]>([]);
  const [drafts, setDrafts] = useState<Record<string, string[]>>({});
  const [query, setQuery] = useState('');
  const [loading, setLoading] = useState(true);
  const [savingProfileId, setSavingProfileId] = useState<string | null>(null);
  const [error, setError] = useState('');

  const load = useCallback(async (): Promise<boolean> => {
    setLoading(true);
    setError('');
    try {
      const result = await supabase.rpc('list_organization_user_roles');
      if (result.error) throw result.error;
      const loaded = (Array.isArray(result.data) ? result.data : []) as ManagedOrganizationProfile[];
      setRows(loaded);
      setDrafts(Object.fromEntries(loaded.map((profile) => [profile.profile_id, [...(profile.roles ?? [])]])));
      return true;
    } catch {
      setRows([]);
      setDrafts({});
      setError('تعذر تحميل حسابات المؤسسة وصلاحياتها. أعد المحاولة قبل إجراء أي تعديل.');
      return false;
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => { void load(); }, [load]);

  const visible = rows.filter((profile) =>
    !query.trim() || (profile.full_name + ' ' + (profile.email ?? '')).toLocaleLowerCase('ar').includes(query.trim().toLocaleLowerCase('ar')),
  );

  function toggleRole(profileId: string, role: string, checked: boolean) {
    const profile = rows.find((entry) => entry.profile_id === profileId);
    if (profile?.roles.includes('customer')) {
      setError('حساب العميل منفصل عن الموظف؛ لا يمكن تحويله أو دمجه مع دور داخلي من شاشة الصلاحيات.');
      return;
    }
    setDrafts((previous) => {
      const current = previous[profileId] ?? [];
      // Customer is a standalone identity; it cannot be combined with staff/admin roles.
      const next = role === 'customer'
        ? (checked ? ['customer'] : [])
        : checked
          ? [...current.filter((value) => value !== 'customer' && value !== role), role]
          : current.filter((value) => value !== role);
      return { ...previous, [profileId]: next };
    });
    setError('');
  }

  async function save(profile: ManagedOrganizationProfile) {
    const selected = [...(drafts[profile.profile_id] ?? [])].sort();
    const expectedRoles = [...(profile.roles ?? [])].sort();
    if (!selected.length) {
      setError('يجب إبقاء دور واحد على الأقل لكل حساب نشط.');
      return;
    }
    if (profile.profile_id === currentProfileId) {
      setError('لا يمكنك تعديل أدوار حسابك الحالي من هذه الشاشة. استخدم حساب مدير آخر لتغييرها.');
      return;
    }
    setSavingProfileId(profile.profile_id);
    setError('');
    try {
      const result = await supabase.rpc('set_organization_user_roles_v2', {
        p_profile_id: profile.profile_id,
        p_expected_roles: expectedRoles,
        p_roles: selected,
      });
      if (result.error) {
        const message = result.error.message ?? '';
        const isRevisionConflict = result.error.code === '40001' ||
          message.includes('role assignment changed since it was loaded');
        if (isRevisionConflict) {
          const refreshed = await load();
          setError(refreshed
            ? 'تغيرت أدوار هذا الحساب بعد تحميل القائمة. تم تحديث الحالة الحالية؛ راجع الأدوار ثم أعد المحاولة.'
            : 'تغيرت أدوار هذا الحساب وتعذر تحميل النسخة الأحدث. أخفيت القائمة القديمة؛ أعد التحميل قبل أي تعديل.');
          return;
        }
        setError(message.includes('last active administrator')
          ? 'لا يمكن إزالة آخر مدير نظام نشط في المؤسسة.'
          : message.includes('outside the current organization')
            ? 'لا يمكن إدارة حساب خارج مؤسستك.'
            : message.includes('customer role cannot be combined')
              ? 'لا يمكن جمع دور العميل مع أدوار الإدارة أو التشغيل.'
              : 'تعذر حفظ الأدوار. تحقق من صلاحيتك وأن الحساب ما زال نشطًا.');
        return;
      }
      const confirmed = result.data as {
        profile_id?: unknown;
        roles?: unknown;
        previous_roles?: unknown;
        changed?: unknown;
      } | null;
      const confirmedRoles = Array.isArray(confirmed?.roles) &&
        confirmed.roles.every((role): role is string => typeof role === 'string')
        ? [...confirmed.roles].sort()
        : null;
      const confirmedPreviousRoles = Array.isArray(confirmed?.previous_roles) &&
        confirmed.previous_roles.every((role): role is string => typeof role === 'string')
        ? [...confirmed.previous_roles].sort()
        : null;
      if (
        !confirmed ||
        confirmed.profile_id !== profile.profile_id ||
        !confirmedRoles ||
        JSON.stringify(confirmedRoles) !== JSON.stringify(selected) ||
        !confirmedPreviousRoles ||
        JSON.stringify(confirmedPreviousRoles) !== JSON.stringify(expectedRoles) ||
        typeof confirmed.changed !== 'boolean'
      ) {
        await load();
        setError('لم يؤكد الخادم لقطة الأدوار السابقة والنتيجة النهائية؛ لم تُعرض رسالة نجاح. تحقق من الحالة وأعد المحاولة.');
        return;
      }
      onNotice(confirmed.changed
        ? 'تم حفظ أدوار ' + profile.full_name + ' وتأكيدها من الخادم مع تسجيل التغيير في سجل التدقيق.'
        : 'الأدوار مطابقة بالفعل لما هو محفوظ على الخادم.');
      await load();
    } catch {
      const refreshed = await load();
      setError(refreshed
        ? 'تعذر تأكيد نتيجة الحفظ. تم تحديث الأدوار من الخادم؛ راجع الحالة قبل إعادة المحاولة.'
        : 'تعذر تأكيد نتيجة الحفظ وتعذر تحميل الحالة الأحدث. أخفيت القائمة القديمة؛ أعد التحميل قبل أي تعديل.');
    } finally {
      setSavingProfileId(null);
    }
  }

  const roleLabel = (role: string) => ROLE_OPTIONS.find((option) => option.value === role)?.label ?? role;
  const changed = (profile: ManagedOrganizationProfile) =>
    JSON.stringify([...(profile.roles ?? [])].sort()) !== JSON.stringify([...(drafts[profile.profile_id] ?? [])].sort());

  return <SettingsPanel title="المستخدمون والأدوار">
    <div style={{ padding: 18 }}>
      <p style={{ marginTop: 0, color: '#71868a', lineHeight: 1.8 }}>
        إدارة الأدوار متاحة لمدير النظام فقط. تُحفظ عبر أوامر خادمية مقيّدة بالمؤسسة، ويسجل كل تغيير في سجل التدقيق.
        دور المحاسب مخصص للفواتير والتحصيل ولا يمنح صلاحيات تشغيل الطلبات أو المخزون. لا يمكن تعديل دور حسابك الحالي من هذه الشاشة.
      </p>
      <label style={{ display: 'block', marginBottom: 14 }}>
        <span style={{ display: 'block', fontWeight: 800, marginBottom: 6 }}>بحث بالاسم أو البريد</span>
        <input type="search" value={query} onChange={(event) => setQuery(event.target.value)} placeholder="اسم المستخدم أو البريد الإلكتروني" style={{ width: '100%', maxWidth: 440, padding: '10px 12px', border: '1px solid #d5e7e9', borderRadius: 9 }} />
      </label>
      {error && <div className="error-box" role="alert" style={{ display: 'block' }}>{error}<Button variant="outline" onClick={() => void load()}>إعادة التحميل</Button></div>}
      {loading ? <Loading /> : !visible.length ? <Empty text="لا توجد حسابات نشطة في هذه المؤسسة." /> : <div style={{ display: 'grid', gap: 12 }}>
        {visible.map((profile) => {
          const selected = drafts[profile.profile_id] ?? [];
          const isSelf = profile.profile_id === currentProfileId;
          const busy = savingProfileId === profile.profile_id;
          return <article key={profile.profile_id} style={{ border: '1px solid #dcebed', borderRadius: 14, padding: 14, background: '#fff' }}>
            <div style={{ display: 'flex', alignItems: 'flex-start', justifyContent: 'space-between', gap: 12, flexWrap: 'wrap' }}>
              <div><strong style={{ display: 'block', color: '#234b55' }}>{profile.full_name}</strong><span style={{ color: '#789297', fontSize: 12 }}>{profile.email ?? 'بريد غير مسجل'}</span></div>
              <div style={{ display: 'flex', gap: 6, flexWrap: 'wrap' }}>{profile.roles.map((role) => <span key={role} className="badge info">{roleLabel(role)}</span>)}</div>
            </div>
            <fieldset disabled={isSelf || busy || profile.roles.includes('customer')} style={{ display: 'flex', flexWrap: 'wrap', gap: 12, border: 0, padding: '12px 0 4px', margin: 0 }}>
              {ROLE_OPTIONS.map((option) => <label key={option.value} title={option.detail} style={{ display: 'inline-flex', alignItems: 'center', gap: 6, color: '#385d65', fontSize: 12 }}>
                <input type="checkbox" checked={selected.includes(option.value)} onChange={(event) => toggleRole(profile.profile_id, option.value, event.target.checked)} />
                {option.label}
              </label>)}
            </fieldset>
            {isSelf && <small style={{ display: 'block', color: '#9a6a1c', marginBottom: 8 }}>حسابك الحالي محمي من التعديل المباشر.</small>}
            {profile.roles.includes('customer') && <small role="note" style={{ display: 'block', color: '#9a6a1c', marginBottom: 8 }}>حساب العميل مستقل؛ لا تُعرض له أدوار الموظفين أو نطاقاتهم الداخلية.</small>}
            {!isSelf && !profile.roles.includes('customer') && <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 8, flexWrap: 'wrap', marginTop: 10 }}>
              <small style={{ color: '#71868a' }}>{selected.length} دور محدد</small>
              <Button onClick={() => void save(profile)} disabled={busy || savingProfileId !== null || !changed(profile)}>
                <Save size={14} /> {busy ? 'جارٍ الحفظ...' : 'حفظ الأدوار'}
              </Button>
            </div>}
            <MemberAuthorizationAccessControls profile={profile} currentProfileId={currentProfileId} />
          </article>;
        })}
      </div>}
    </div>
  </SettingsPanel>;
}

export function SettingsPanel({ title, children }: { title: string; children: React.ReactNode }) {
  return <WorkspaceSectionGroup icon={Settings} title={title} className="settings-panel" contentClassName="settings-body">{children}</WorkspaceSectionGroup>;
}
export function SettingInput({ label, value, onSave, saving }: { label: string; value: string; onSave: (v: string) => void; saving: boolean }) { const [v, setV] = useState(value); useEffect(() => setV(value), [value]); return <div className="setting-row"><label><span>{label}</span><input value={v} onChange={(e) => setV(e.target.value)} /></label><Button variant="outline" onClick={() => onSave(v)} disabled={saving}>حفظ</Button></div>; }
export function SettingToggle({ label, value, onSave, saving }: { label: string; value: boolean; onSave: (v: boolean) => void; saving: boolean }) { return <div className="setting-row"><div className="setting-label"><span>{label}</span><label className="switch"><input type="checkbox" checked={value} onChange={(e) => onSave(e.target.checked)} disabled={saving} /><span /></label></div></div>; }
function SettingColor({ label, value, onSave, saving }: { label: string; value: string; onSave: (v: string) => void; saving: boolean }) { return <div className="setting-row"><label><span>{label}</span><input type="color" value={value} onChange={(e) => onSave(e.target.value)} disabled={saving} /></label></div>; }

// ─── Shared components ───
export function AdminPage({ eyebrow, title, description, icon: Icon, note, toolbar, children }: { eyebrow: string; title: string; description: string; icon: IconType; note: string; toolbar?: React.ReactNode; children: React.ReactNode }) {
  return <><WorkspaceSectionHeader eyebrow={eyebrow} title={title} description={description} icon={Icon} />{(note || toolbar) && <div className="toolbar workspace-section-toolbar"><span className="toolbar-note">{note}</span><div className="toolbar-actions">{toolbar}</div></div>}{children}</>;
}
export function Loading() { return <div className="loading"><RefreshCw size={20} className="spin" /> جار تحميل البيانات...</div>; }
export function ErrorBox({ message }: { message: string }) { return <div className="error-box" role="alert"><AlertTriangle size={19} /> تعذر تحميل البيانات. {message}</div>; }
export function Empty({ text }: { text: string }) { return <div className="empty"><Database size={26} /><span>{text}</span></div>; }
export function Button({
  children,
  variant = 'primary',
  onClick,
  disabled,
  type = 'button',
  ariaLabel,
}: {
  children: React.ReactNode;
  variant?: 'primary' | 'secondary' | 'outline' | 'danger' | 'ghost';
  onClick?: () => void;
  disabled?: boolean;
  type?: 'button' | 'submit' | 'reset';
  ariaLabel?: string;
}) {
  return <button type={type} aria-label={ariaLabel} className={`btn ${variant}`} onClick={onClick} disabled={disabled}>{children}</button>;
}
export function TableWrap({ children }: { children: React.ReactNode }) { return <div className="table-wrap">{children}</div>; }
export function Field({ label, children }: { label: string; children: React.ReactNode }) { return <label className="field"><span>{label}</span>{children}</label>; }
export function Modal({ title, children, onClose }: { title: string; children: React.ReactNode; onClose: () => void }) {
  return (
    <div className="modal-backdrop" onClick={onClose}>
      <div
        className="modal"
        role="dialog"
        aria-modal="true"
        aria-label={title}
        onClick={(event) => event.stopPropagation()}
        style={{
          maxHeight: 'calc(100dvh - 36px)',
          height: 'fit-content',
          minHeight: 0,
          display: 'flex',
          flexDirection: 'column',
          overflow: 'hidden',
          boxSizing: 'border-box',
        }}
      >
        <div className="modal-head" style={{ flex: '0 0 auto' }}>
          <h2>{title}</h2>
          <button type="button" aria-label="إغلاق النافذة" onClick={onClose}><X size={19} /></button>
        </div>
        <div
          className="modal-body"
          style={{
            minHeight: 0,
            flex: '0 1 auto',
            maxHeight: 'calc(100dvh - 132px)',
            overflowY: 'auto',
            overscrollBehavior: 'contain',
          }}
        >
          {children}
        </div>
      </div>
    </div>
  );
}
