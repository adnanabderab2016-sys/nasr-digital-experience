import { useState, type CSSProperties, type ReactNode } from 'react';
import { RefreshCw, Save, Settings } from 'lucide-react';
import { WorkspaceSectionGroup } from '@/components/ui/workspace-sections';
import { useAuth } from '@/lib/auth';
import { fetchIntegrationSettings, updateSetting } from '@/lib/api';
import { useFetch } from '@/lib/useFetch';

const quiet: CSSProperties = { margin: 0, color: 'var(--muted-foreground, #64748b)', fontSize: 13, lineHeight: 1.7 };
const fieldStyle: CSSProperties = {
  width: '100%', minWidth: 0, maxWidth: 360, padding: '9px 11px',
  border: '1px solid var(--border, #cbd5e1)', borderRadius: 8,
  background: 'var(--background, #fff)', color: 'var(--foreground, #0f172a)',
  font: 'inherit', fontSize: 13,
};
const actionStyle: CSSProperties = {
  display: 'inline-flex', alignItems: 'center', justifyContent: 'center', gap: 6,
  minHeight: 36, padding: '7px 12px', border: '1px solid var(--border, #cbd5e1)',
  borderRadius: 8, background: 'var(--card, #fff)', color: 'var(--foreground, #0f172a)',
  font: 'inherit', fontSize: 12, fontWeight: 750, cursor: 'pointer',
};
const disabledActionStyle: CSSProperties = { ...actionStyle, opacity: 0.55, cursor: 'not-allowed' };

type TextSpec = { key: string; label: string; placeholder?: string };
type ToggleSpec = { key: string; label: string; hint?: string };

const ONYX_TEXTS: TextSpec[] = [
  { key: 'onyx_api_url', label: 'عنوان خادم Onyx API', placeholder: 'https://...' },
  { key: 'onyx_client_id', label: 'Client ID' },
  { key: 'onyx_channel_id', label: 'Channel ID' },
  { key: 'onyx_public_key', label: 'Public Key' },
  { key: 'onyx_webhook_url', label: 'Web Service Webhook URL', placeholder: 'https://...' },
];

const ONYX_SECRETS: TextSpec[] = [
  { key: 'onyx_client_key', label: 'Client Key' },
  { key: 'onyx_app_key', label: 'App Key' },
  { key: 'onyx_token', label: 'Token' },
  { key: 'onyx_private_key', label: 'Private Key' },
];

const ONYX_TOGGLES: ToggleSpec[] = [
  { key: 'onyx_register_new_items', label: 'تسجيل الأصناف الجديدة عند المزامنة' },
  { key: 'onyx_refresh_price', label: 'تحديث الأسعار (Refresh Price)' },
  { key: 'onyx_refresh_avl_qty', label: 'تحديث الكميات المتاحة (Refresh Avl Qty)' },
  { key: 'onyx_storefront_orders_ingestion', label: 'استقبال طلبات المتجر في Onyx' },
];

const ONYX_OPERATIONAL_TEXTS: TextSpec[] = [
  { key: 'onyx_order_storage_method', label: 'طريقة تخزين الطلبات' },
  { key: 'onyx_pricing_currency', label: 'عملة التسعير', placeholder: 'YER' },
  { key: 'onyx_price_level', label: 'مستوى السعر' },
  { key: 'onyx_stock_sync_percent', label: 'نسبة مزامنة المخزون %', placeholder: '100' },
  { key: 'onyx_reservation_hours', label: 'مدة الحجز (ساعات)' },
  { key: 'onyx_order_expiry_days', label: 'انتهاء الطلب بعد (أيام)' },
  { key: 'onyx_order_type', label: 'نوع الطلب' },
  { key: 'onyx_priority_fulfillment', label: 'أولوية صرف الكميات', placeholder: 'FEFO / FIFO' },
  { key: 'onyx_warehouse_mapping', label: 'ربط مخازن Onyx بمخازن المتجر (JSON)', placeholder: '{ "onyx-1": "warehouse-uuid" }' },
  { key: 'onyx_default_warehouse', label: 'المخزن الافتراضي' },
  { key: 'onyx_groups', label: 'المجموعات' },
  { key: 'onyx_accounts', label: 'الحسابات' },
  { key: 'onyx_sales_rep', label: 'المندوب' },
  { key: 'onyx_collector', label: 'المحصّل' },
  { key: 'onyx_authorized_user', label: 'المستخدم المعتمد' },
];

const WHATSAPP_TEXTS: TextSpec[] = [
  { key: 'whatsapp_business_phone', label: 'رقم المتجر الرسمي' },
  { key: 'whatsapp_business_phone_number_id', label: 'Business Phone Number ID' },
  { key: 'whatsapp_webhook_url', label: 'Webhook URL', placeholder: 'https://...' },
];

const WHATSAPP_SECRETS: TextSpec[] = [
  { key: 'whatsapp_meta_access_token', label: 'Meta Access Token' },
  { key: 'whatsapp_webhook_verify_token', label: 'Webhook Verify Token' },
];

const WHATSAPP_TOGGLES: ToggleSpec[] = [
  { key: 'whatsapp_notify_order_created', label: 'قالب تأكيد الطلب عند وصول طلب جديد' },
  { key: 'whatsapp_notify_order_status', label: 'قالب تحديث حالة الطلب' },
  { key: 'whatsapp_notify_admin_sales', label: 'إشعار الإدارة والمبيعات عند طلب جديد' },
];

function IntegrationSection({ title, children }: { title: string; children: ReactNode }) {
  return (
    <WorkspaceSectionGroup
      icon={Settings}
      title={title}
      className="settings-panel"
      contentClassName="settings-body"
    >
      {children}
    </WorkspaceSectionGroup>
  );
}

function settingText(value: unknown): string {
  if (value == null) return '';
  if (typeof value === 'string') return value;
  if (typeof value === 'number' || typeof value === 'boolean') return String(value);
  try { return JSON.stringify(value) ?? ''; } catch { return ''; }
}

function useIntegrationEditor() {
  const { user } = useAuth();
  const canEdit = Boolean(user?.roles.some((role) => role === 'admin' || role === 'manager'));
  // Secret metadata and replacement are exposed only to the same admin/manager roles
  // enforced independently by the database RLS policy.
  const canEditSecrets = canEdit;
  const { data, loading, error, refreshError, refetch } = useFetch(
    () => fetchIntegrationSettings(canEditSecrets),
    [canEditSecrets],
  );
  const [savingKey, setSavingKey] = useState<string | null>(null);
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [feedback, setFeedback] = useState<{ kind: 'success' | 'error'; text: string } | null>(null);

  function setDraft(key: string, value: string) {
    setDrafts((current) => ({ ...current, [key]: value }));
  }

  async function save(key: string, value: unknown, category: string) {
    if (!canEdit || savingKey) return;
    setSavingKey(key);
    setFeedback(null);
    try {
      await updateSetting(key, value, category);
      setDrafts((current) => {
        const next = { ...current };
        delete next[key];
        return next;
      });
      setFeedback({ kind: 'success', text: 'تم حفظ الإعداد في حساب المؤسسة.' });
      await refetch();
    } catch {
      setFeedback({
        kind: 'error',
        text: 'تعذر حفظ الإعداد. تحقق من الصلاحية والاتصال ثم حاول مجدداً.',
      });
    } finally {
      setSavingKey(null);
    }
  }

  return {
    canEdit,
    canEditSecrets,
    values: data?.values ?? {},
    configured: data?.configured ?? {},
    loading,
    error,
    refreshError,
    refetch,
    savingKey,
    drafts,
    feedback,
    setDraft,
    save,
  };
}

type Editor = ReturnType<typeof useIntegrationEditor>;

function EditorFeedback({ editor }: { editor: Editor }) {
  return (
    <>
      {editor.feedback && (
        <p role={editor.feedback.kind === 'error' ? 'alert' : 'status'} style={{
          margin: 0, padding: '10px 12px', borderRadius: 8,
          border: '1px solid var(--border, #cbd5e1)',
          color: editor.feedback.kind === 'error' ? 'var(--danger, #b91c1c)' : 'var(--success, #166534)',
          background: 'var(--card, #fff)', fontSize: 13,
        }}>
          {editor.feedback.text}
        </p>
      )}
      {editor.refreshError && (
        <p role="alert" style={{ ...quiet, color: 'var(--danger, #b91c1c)' }}>
          حُفظ التغيير، لكن تعذر تحديث القيم المعروضة. أعد المحاولة.
        </p>
      )}
    </>
  );
}

function EditorToolbar({ editor, label }: { editor: Editor; label: string }) {
  return (
    <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 12, flexWrap: 'wrap' }}>
      <div>
        <strong style={{ fontSize: 14 }}>{label}</strong>
        <p style={quiet}>تُقرأ الإعدادات من نطاق المؤسسة الحالية فقط.</p>
      </div>
      <button type="button" style={actionStyle} onClick={() => void editor.refetch()} disabled={editor.loading || Boolean(editor.savingKey)}>
        <RefreshCw size={15} /> تحديث
      </button>
    </div>
  );
}

function SettingTextRow({
  spec, value, editor, category,
}: { spec: TextSpec; value: unknown; editor: Editor; category: string }) {
  const draft = editor.drafts[spec.key] ?? settingText(value);
  const saving = editor.savingKey === spec.key;
  return (
    <div className="setting-row">
      <label style={{ display: 'grid', gap: 6, flex: 1, minWidth: 0 }}>
        <span>{spec.label}</span>
        <input
          type="text"
          value={draft}
          placeholder={spec.placeholder}
          disabled={!editor.canEdit || !editor.canEditSecrets || Boolean(editor.savingKey)}
          onChange={(event) => editor.setDraft(spec.key, event.target.value)}
          style={fieldStyle}
        />
      </label>
      <button
        type="button"
        style={editor.canEdit && !editor.savingKey ? actionStyle : disabledActionStyle}
        disabled={!editor.canEdit || Boolean(editor.savingKey)}
        onClick={() => void editor.save(spec.key, draft, category)}
      >
        <Save size={14} /> {saving ? 'جارٍ الحفظ…' : 'حفظ'}
      </button>
    </div>
  );
}

function SettingSecretRow({
  spec, configured, editor, category,
}: { spec: TextSpec; configured: boolean; editor: Editor; category: string }) {
  const draft = editor.drafts[spec.key] ?? '';
  const isConfigured = editor.canEdit && configured;
  const saving = editor.savingKey === spec.key;
  return (
    <div className="setting-row">
      <label htmlFor={`integration-setting-${spec.key}`} style={{ display: 'grid', gap: 6, flex: 1, minWidth: 0 }}>
        <span>{spec.label}</span>
        <input
          id={`integration-setting-${spec.key}`}
          aria-label={spec.label}
          type="password"
          autoComplete="new-password"
          value={draft}
          placeholder={isConfigured ? 'يوجد إعداد مسجل' : 'أدخل قيمة جديدة'}
          disabled={!editor.canEdit || !editor.canEditSecrets || Boolean(editor.savingKey)}
          onChange={(event) => editor.setDraft(spec.key, event.target.value)}
          style={fieldStyle}
        />
        <small style={quiet}>{!editor.canEditSecrets ? 'حالة المفتاح السرّي غير متاحة لهذا الدور.' : isConfigured ? 'يوجد سجل إعداد؛ لا تُقرأ القيمة في المتصفح.' : 'لا يوجد سجل إعداد لهذا المفتاح.'}</small>
      </label>
      <button
        type="button"
        style={editor.canEdit && editor.canEditSecrets && !editor.savingKey && draft.trim() ? actionStyle : disabledActionStyle}
        disabled={!editor.canEdit || !editor.canEditSecrets || Boolean(editor.savingKey) || !draft.trim()}
        onClick={() => void editor.save(spec.key, draft, category)}
      >
        <Save size={14} /> {saving ? 'جارٍ الحفظ…' : configured ? 'استبدال' : 'حفظ'}
      </button>
    </div>
  );
}

function SettingToggleRow({
  spec, value, editor, category,
}: { spec: ToggleSpec; value: unknown; editor: Editor; category: string }) {
  const checked = value === true;
  return (
    <div className="setting-row">
      <div className="setting-label" style={{ flex: 1 }}>
        <div style={{ display: 'grid', gap: 4 }}>
          <span>{spec.label}</span>
          {spec.hint && <small style={quiet}>{spec.hint}</small>}
        </div>
        <label className="switch">
          <input
            type="checkbox"
            aria-label={spec.label}
            checked={checked}
            disabled={!editor.canEdit || Boolean(editor.savingKey)}
            onChange={(event) => void editor.save(spec.key, event.target.checked, category)}
          />
          <span />
        </label>
      </div>
    </div>
  );
}

function EditorBody({ editor, children }: { editor: Editor; children: ReactNode }) {
  if (editor.loading && !Object.keys(editor.values).length) return <p role="status" style={quiet}>جارٍ تحميل إعدادات التكامل…</p>;
  if (editor.error && !Object.keys(editor.values).length) {
    return (
      <div style={{ display: 'grid', gap: 10 }}>
        <p role="alert" style={{ ...quiet, color: 'var(--danger, #b91c1c)' }}>تعذر تحميل إعدادات التكامل. تحقق من الاتصال والصلاحية ثم أعد المحاولة.</p>
        <button type="button" style={actionStyle} onClick={() => void editor.refetch()}><RefreshCw size={15} /> إعادة المحاولة</button>
      </div>
    );
  }
  return (
    <div style={{ display: 'grid', gap: 14 }}>
      {!editor.canEdit && <p role="status" style={quiet}>هذه الإعدادات للمدير أو مسؤول المؤسسة فقط؛ العرض للقراءة دون تعديل.</p>}
      <p role="status" style={{ ...quiet, padding: '9px 11px', border: '1px solid var(--border, #cbd5e1)', borderRadius: 8 }}>
        مفاتيح Onyx وWhatsApp السرية محمية بصلاحيات قاعدة البيانات، ولا تُقرأ قيمها إلى المتصفح. المدير ومدير المؤسسة فقط يمكنهما معرفة حالة التهيئة وإدخال قيمة بديلة؛ الموظفون الآخرون لا يحصلون على بيانات هذه المفاتيح.
      </p>
      {children}
      <EditorFeedback editor={editor} />
    </div>
  );
}

export function OnyxIntegrationSettingsPanel() {
  const editor = useIntegrationEditor();
  return (
    <div style={{ display: 'grid', gap: 16 }}>
      <div style={{ border: '1px solid var(--border)', borderRadius: 12, padding: 16, background: 'var(--card)' }}>
        <EditorToolbar editor={editor} label="إعداد اتصال Onyx Pro" />
        <p style={{ ...quiet, marginTop: 8 }}>
          هذه الشاشة تحفظ بيانات الملف التشغيلي فقط. حالة الجاهزية والقراءة الآمنة تُراجع من مساحة Onyx الحالية؛ حفظ بيانات الاتصال لا يعني أن المزامنة الحية مفعّلة.
        </p>
        <div style={{ display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 12, flexWrap: 'wrap', marginTop: 12, padding: '10px 12px', borderRadius: 8, border: '1px solid var(--border, #cbd5e1)' }}>
          <div>
            <strong style={{ fontSize: 13 }}>وضع التشغيل المهيأ</strong>
            <p style={quiet}>هذه قيمة إعداد محفوظة وليست دليلاً على نجاح الاتصال أو تنفيذ مزامنة حية.</p>
          </div>
          <span style={{ padding: '6px 10px', borderRadius: 999, background: editor.values.onyx_live_mode === true ? 'var(--warning, #fef3c7)' : 'var(--muted, #f1f5f9)', color: 'var(--foreground, #0f172a)', fontSize: 12, fontWeight: 750 }}>
            {editor.values.onyx_live_mode === true ? 'Live مُهيأ — غير متحقق' : 'Safe Read-Only / Mock Mode'}
          </span>
        </div>
      </div>
      <EditorBody editor={editor}>
        <IntegrationSection title="بيانات الاتصال غير السرية">
          {ONYX_TEXTS.map((spec) => <SettingTextRow key={spec.key} spec={spec} value={editor.values[spec.key]} editor={editor} category="integrations" />)}
        </IntegrationSection>
        <IntegrationSection title="مفاتيح الاتصال السرية">
          {ONYX_SECRETS.map((spec) => <SettingSecretRow key={spec.key} spec={spec} configured={editor.configured[spec.key] === true} editor={editor} category="integrations" />)}
        </IntegrationSection>
        <IntegrationSection title="عمليات التكامل">
          {ONYX_TOGGLES.map((spec) => <SettingToggleRow key={spec.key} spec={spec} value={editor.values[spec.key]} editor={editor} category="integrations" />)}
        </IntegrationSection>
        <IntegrationSection title="الإعدادات التشغيلية">
          {ONYX_OPERATIONAL_TEXTS.map((spec) => <SettingTextRow key={spec.key} spec={spec} value={editor.values[spec.key]} editor={editor} category="integrations" />)}
        </IntegrationSection>
      </EditorBody>
    </div>
  );
}

export function WhatsAppIntegrationSettingsPanel() {
  const editor = useIntegrationEditor();
  return (
    <div style={{ display: 'grid', gap: 16 }}>
      <div style={{ border: '1px solid var(--border)', borderRadius: 12, padding: 16, background: 'var(--card)' }}>
        <EditorToolbar editor={editor} label="إعداد WhatsApp Business" />
        <p style={{ ...quiet, marginTop: 8 }}>
          حفظ بيانات Meta والقوالب لا يرسل رسائل ولا يفعّل الإرسال. يلزم اعتماد مزوّد WhatsApp الرسمي والتحقق من رقم الوجهة وموافقة المستلم قبل أي إرسال.
        </p>
      </div>
      <EditorBody editor={editor}>
        <IntegrationSection title="بيانات الحساب والويب هوك">
          {WHATSAPP_TEXTS.map((spec) => <SettingTextRow key={spec.key} spec={spec} value={editor.values[spec.key]} editor={editor} category="integrations" />)}
        </IntegrationSection>
        <IntegrationSection title="أسرار Meta">
          {WHATSAPP_SECRETS.map((spec) => <SettingSecretRow key={spec.key} spec={spec} configured={editor.configured[spec.key] === true} editor={editor} category="integrations" />)}
        </IntegrationSection>
        <IntegrationSection title="إعدادات الإشعارات">
          {WHATSAPP_TOGGLES.map((spec) => <SettingToggleRow key={spec.key} spec={spec} value={editor.values[spec.key]} editor={editor} category="integrations" />)}
        </IntegrationSection>
      </EditorBody>
    </div>
  );
}
