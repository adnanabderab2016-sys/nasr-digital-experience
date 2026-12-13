import { invokeCommerceService } from "@/lib/commerce-service";
import { useEffect, useMemo, useState } from "react";
import { supabase } from "@/integrations/supabase/client";
import { ArrowRight, Download, FileSpreadsheet, FileText, PackageCheck, RefreshCw, ShieldCheck } from "lucide-react";
import { fetchActiveInventoryWarehouses, type ActiveInventoryWarehouse } from "@/lib/api";
import { ONYX_PRO_DATASETS, buildOnyxProHeaderCsv, type OnyxProDataset } from "@/lib/onyx-pro-schema";
import {
  buildOnyxProDataCsv,
  buildOnyxProDataWorkbook,
  buildOnyxProWorkbook,
  onyxProDatasetCsvFilename,
  onyxProLiveDatasetCsvFilename,
  onyxProLiveWorkbookFilename,
  onyxProWorkbookFilename,
  ONYX_PRO_WORKBOOK_MIME,
} from "@/lib/onyx-pro-workbook";
import {
  fetchOnyxProLiveExportRecords,
  ONYX_PRO_LIVE_DATASET_IDS,
  type OnyxProLiveDatasetId,
} from "@/lib/onyx-pro-live-export";

const LIVE_DATASET_LABELS: Record<OnyxProLiveDatasetId, string> = {
  products: "الأصناف",
  customers: "العملاء",
  warehouses: "المستودعات",
  stock_balances: "أرصدة المخزون",
};

const ERP_STATUS_OBJECTS = [
  { id: "products", label: "الأصناف", warehouse: false, currency: false },
  { id: "customers", label: "العملاء", warehouse: false, currency: false },
  { id: "warehouses", label: "المستودعات", warehouse: false, currency: false },
  { id: "stock_balances", label: "أرصدة المخزون", warehouse: true, currency: false },
  { id: "product_units", label: "وحدات الأصناف", warehouse: false, currency: false },
  { id: "product_prices", label: "أسعار الأصناف", warehouse: false, currency: true },
  { id: "customer_financial_documents", label: "فواتير العملاء", warehouse: false, currency: true },
  { id: "customer_payment_receipts", label: "سندات قبض العملاء", warehouse: false, currency: true },
  { id: "customer_statement_entries", label: "حركات كشوف الحساب", warehouse: false, currency: true },
] as const;

type ErpStatusObjectId = typeof ERP_STATUS_OBJECTS[number]["id"];
type ErpProvider = "onyx_pro" | "al_mutakamel";
type ErpStatusRow = {
  id: ErpStatusObjectId;
  label: string;
  state: string;
  errorCode: string | null;
  checkpointVersion: number | null;
  completedWatermark: string | null;
  pendingWatermark: string | null;
  lastSuccessfulReadAt: string | null;
  receipts: Array<{ pageNumber: number; httpStatus: number; recordsReceived: number; completed: boolean; recordedAt: string }>;
  failures: Array<{ errorCode: string; httpStatus: number; retryable: boolean; recordedAt: string }>;
};

function isStatusRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function displayErpTimestamp(value: string | null): string {
  if (!value || !Number.isFinite(Date.parse(value))) return "غير متاح";
  return new Intl.DateTimeFormat("ar-YE", { dateStyle: "medium", timeStyle: "short" }).format(new Date(value));
}

function parseErpStatusRow(id: ErpStatusObjectId, label: string, value: unknown): ErpStatusRow {
  if (!isStatusRecord(value) || value.transport_status !== "BLOCKED_VENDOR_EVIDENCE" ||
      value.next_allowed_action !== "READ_STATUS_ONLY" || !isStatusRecord(value.scope_status)) {
    throw new Error("استجابة حالة موصل ERP لا تطابق عقد القراءة الآمنة.");
  }
  const status = value.scope_status;
  const receiptsValue = isStatusRecord(status.receipts) ? status.receipts.records : null;
  const failuresValue = isStatusRecord(status.failures) ? status.failures.records : null;
  if (!["never_read", "initialized", "in_progress", "complete"].includes(String(status.state)) ||
      !Number.isSafeInteger(status.checkpointVersion) || Number(status.checkpointVersion) < 0 ||
      !Array.isArray(receiptsValue) || !Array.isArray(failuresValue)) {
    throw new Error("بيانات نقطة حفظ ERP أو سجلاتها غير صالحة.");
  }
  const receipts = receiptsValue.map((item) => {
    if (!isStatusRecord(item) || !Number.isSafeInteger(item.pageNumber) ||
        !Number.isInteger(item.httpStatus) || typeof item.recordsReceived !== "number" ||
        typeof item.completed !== "boolean" || typeof item.recordedAt !== "string" ||
        !Number.isFinite(Date.parse(item.recordedAt))) throw new Error("إيصال صفحة ERP غير صالح.");
    return { pageNumber: Number(item.pageNumber), httpStatus: Number(item.httpStatus), recordsReceived: Number(item.recordsReceived), completed: item.completed, recordedAt: item.recordedAt };
  });
  const failures = failuresValue.map((item) => {
    if (!isStatusRecord(item) || typeof item.errorCode !== "string" ||
        !/^[A-Z][A-Z0-9_]{0,63}$/.test(item.errorCode) ||
        !Number.isInteger(item.httpStatus) || typeof item.retryable !== "boolean" ||
        typeof item.recordedAt !== "string" || !Number.isFinite(Date.parse(item.recordedAt))) throw new Error("سجل إخفاق ERP غير صالح.");
    return { errorCode: item.errorCode, httpStatus: Number(item.httpStatus), retryable: item.retryable, recordedAt: item.recordedAt };
  });
  const optionalTimestamp = (field: unknown) =>
    typeof field === "string" && Number.isFinite(Date.parse(field)) ? field : null;
  return {
    id, label, state: String(status.state), errorCode: null,
    checkpointVersion: Number(status.checkpointVersion),
    completedWatermark: optionalTimestamp(status.completedWatermark),
    pendingWatermark: optionalTimestamp(status.pendingWatermark),
    lastSuccessfulReadAt: optionalTimestamp(status.lastSuccessfulReadAt),
    receipts, failures,
  };
}

function erpStatusText(row: ErpStatusRow): string {
  if (row.errorCode) return "تعذر قراءة الحالة: " + row.errorCode;
  if (row.state === "complete") return "آخر قراءة مكتملة";
  if (row.state === "in_progress") return "قراءة معلقة وتحتاج استئنافًا";
  if (row.state === "initialized") return "نقطة حفظ موجودة دون قراءة مكتملة";
  return "لم تُسجل قراءة بعد";
}

type Props = {
  onBack: () => void;
  onOpenImport: () => void;
  canManageImports: boolean;
  onOpenSnapshots: () => void;
};

function downloadFile(filename: string, content: BlobPart, mime: string): void {
  const url = URL.createObjectURL(new Blob([content], { type: mime }));
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = filename;
  anchor.style.display = "none";
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function DatasetCard({ dataset, onDownload }: {
  dataset: OnyxProDataset;
  onDownload: (datasetId: string) => void;
}) {
  const required = dataset.fields.filter((field) => field.required);
  return (
    <article className="panel" style={{ display: "grid", gap: 10, minWidth: 0 }}>
      <div style={{ display: "flex", alignItems: "flex-start", justifyContent: "space-between", gap: 10 }}>
        <div>
          <h3 style={{ margin: 0, fontSize: 16 }}>{dataset.label}</h3>
          <p style={{ margin: "5px 0 0", color: "var(--muted-foreground)", fontSize: 12 }}>{dataset.sheetName} · {dataset.fields.length} حقل</p>
        </div>
        <FileText size={19} aria-hidden="true" />
      </div>
      <p style={{ margin: 0, fontSize: 13, lineHeight: 1.7 }}>{dataset.description}</p>
      <div style={{ fontSize: 12, lineHeight: 1.8 }}>
        <strong>مفاتيح المطابقة:</strong> <code>{dataset.keyFields.join(" + ")}</code>
      </div>
      <div style={{ fontSize: 12, lineHeight: 1.8 }}>
        <strong>الحقول الإلزامية:</strong> {required.length ? required.map((field) => field.header).join("، ") : "لا يوجد حقل إلزامي عام؛ تعتمد المتطلبات على نوع الحركة"}
      </div>
      <details>
        <summary style={{ cursor: "pointer", fontSize: 12, fontWeight: 700 }}>عرض جميع رؤوس الحقول ({dataset.fields.length})</summary>
        <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(190px, 1fr))", gap: 6, marginTop: 10 }}>
          {dataset.fields.map((field, index) => (
            <div key={field.field} style={{ display: "flex", gap: 7, alignItems: "baseline", borderBottom: "1px solid var(--border)", padding: "5px 0", fontSize: 12 }}>
              <span style={{ color: "var(--muted-foreground)", minWidth: 20 }}>{index + 1}.</span>
              <span style={{ minWidth: 0 }}>{field.header}{field.required ? <strong style={{ color: "var(--destructive, #b42318)" }}> *</strong> : null}</span>
              <code style={{ marginInlineStart: "auto", fontSize: 10, color: "var(--muted-foreground)" }}>{field.field}</code>
            </div>
          ))}
        </div>
      </details>
      <button type="button" className="btn secondary" onClick={() => onDownload(dataset.id)}>
        <Download size={15} /> تنزيل رؤوس CSV لهذه المجموعة
      </button>
    </article>
  );
}

export function OnyxProExchangeWorkspace({ onBack, onOpenImport, canManageImports, onOpenSnapshots }: Props) {
  const [selectedIds, setSelectedIds] = useState<string[]>(() => ONYX_PRO_DATASETS.map((dataset) => dataset.id));
  const [notice, setNotice] = useState("");
  const [liveSelectedIds, setLiveSelectedIds] = useState<OnyxProLiveDatasetId[]>(["products", "customers", "warehouses", "stock_balances"]);
  const [liveExporting, setLiveExporting] = useState(false);
  const [liveExportNotice, setLiveExportNotice] = useState("");
  const [liveWarehouseId, setLiveWarehouseId] = useState("");
  const [liveWarehouses, setLiveWarehouses] = useState<ActiveInventoryWarehouse[]>([]);
  const [liveWarehousesLoading, setLiveWarehousesLoading] = useState(false);
  const [liveWarehousesError, setLiveWarehousesError] = useState("");
  const [statusProvider, setStatusProvider] = useState<ErpProvider>("onyx_pro");
  const [statusCompany, setStatusCompany] = useState("");
  const [statusBranch, setStatusBranch] = useState("");
  const [statusWarehouse, setStatusWarehouse] = useState("");
  const [statusCurrency, setStatusCurrency] = useState("");
  const [statusLoading, setStatusLoading] = useState(false);
  const [statusRows, setStatusRows] = useState<ErpStatusRow[]>([]);
  const [statusError, setStatusError] = useState("");
  useEffect(() => {
    if (!canManageImports) return;
    let active = true;
    setLiveWarehousesLoading(true);
    setLiveWarehousesError("");
    void fetchActiveInventoryWarehouses()
      .then((rows) => {
        if (active) setLiveWarehouses(rows);
      })
      .catch((cause) => {
        if (active) setLiveWarehousesError(cause instanceof Error ? cause.message : "تعذر تحميل المستودعات النشطة.");
      })
      .finally(() => {
        if (active) setLiveWarehousesLoading(false);
      });
    return () => { active = false; };
  }, [canManageImports]);
  const stockBalancesSelected = liveSelectedIds.includes("stock_balances");
  const stockExportAvailable = !stockBalancesSelected ||
    (!liveWarehousesLoading && !liveWarehousesError && liveWarehouses.length > 0);
  const selectedCount = selectedIds.length;
  const selectionLabel = useMemo(() =>
    ONYX_PRO_DATASETS.filter((dataset) => selectedIds.includes(dataset.id)).map((dataset) => dataset.label).join("، "),
  [selectedIds]);

  function toggleDataset(datasetId: string, checked: boolean) {
    setSelectedIds((current) => checked
      ? [...current, datasetId].filter((id, index, all) => all.indexOf(id) === index)
      : current.filter((id) => id !== datasetId));
  }

  function downloadWorkbook() {
    try {
      const bytes = buildOnyxProWorkbook(selectedIds);
      const binary = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
      downloadFile(onyxProWorkbookFilename(), binary, ONYX_PRO_WORKBOOK_MIME);
      setNotice("تم تجهيز قالب Excel المحدد برؤوس الحقول فقط؛ لا يحتوي على بيانات أعمال أو سجلات تجريبية.");
    } catch (cause) {
      setNotice(cause instanceof Error ? cause.message : "تعذر إنشاء قالب أونكس.");
    }
  }

  function downloadCsv(datasetId: string) {
    try {
      const dataset = ONYX_PRO_DATASETS.find((item) => item.id === datasetId);
      if (!dataset) throw new Error("مجموعة البيانات غير معروفة.");
      const csv = buildOnyxProHeaderCsv(datasetId);
      downloadFile(onyxProDatasetCsvFilename(datasetId), csv, "text/csv;charset=utf-8");
      setNotice("تم تنزيل رؤوس " + dataset.label + " بصيغة CSV.");
    } catch (cause) {
      setNotice(cause instanceof Error ? cause.message : "تعذر تنزيل ملف الرؤوس.");
    }
  }

  function toggleLiveDataset(datasetId: OnyxProLiveDatasetId, checked: boolean) {
    setLiveSelectedIds((current) => checked
      ? [...current, datasetId].filter((id, index, all) => all.indexOf(id) === index)
      : current.filter((id) => id !== datasetId));
  }

  async function refreshErpStatus() {
    if (!canManageImports) {
      setStatusError("قراءة حالة التكامل متاحة للمدير ومدير النظام فقط.");
      return;
    }
    const company = statusCompany.trim();
    const branch = statusBranch.trim();
    const warehouse = statusWarehouse.trim();
    const currency = statusCurrency.trim().toUpperCase();
    if (!company || !branch || company.length > 256 || branch.length > 256) {
      setStatusRows([]);
      setStatusError("أدخل معرف الشركة والفرع الخارجيين الموثقين في إعدادات الخادم.");
      return;
    }
    if (statusCurrency && !/^[A-Z]{3}$/.test(currency)) {
      setStatusRows([]);
      setStatusError("رمز العملة يجب أن يتكون من ثلاثة أحرف كبيرة.");
      return;
    }
    setStatusLoading(true);
    setStatusError("");
    setStatusRows([]);
    try {
      const rows = await Promise.all(ERP_STATUS_OBJECTS.map(async (item): Promise<ErpStatusRow> => {
        if (item.warehouse && !warehouse) {
          return { id: item.id, label: item.label, state: "blocked", errorCode: "WAREHOUSE_SCOPE_REQUIRED", checkpointVersion: null, completedWatermark: null, pendingWatermark: null, lastSuccessfulReadAt: null, receipts: [], failures: [] };
        }
        if (item.currency && !currency) {
          return { id: item.id, label: item.label, state: "blocked", errorCode: "CURRENCY_SCOPE_REQUIRED", checkpointVersion: null, completedWatermark: null, pendingWatermark: null, lastSuccessfulReadAt: null, receipts: [], failures: [] };
        }
        const { data, error } = await invokeCommerceService("erp-read-sync", {
          body: {
            provider: statusProvider,
            object_type: item.id,
            company_external_id: company,
            branch_external_id: branch,
            warehouse_external_id: item.warehouse ? warehouse : null,
            currency_code: item.currency ? currency : null,
            preview_only: true,
            status_only: true,
            receipts_limit: 10,
            receipts_offset: 0,
          },
        });
        if (error) {
          return { id: item.id, label: item.label, state: "error", errorCode: "ERP_STATUS_READ_FAILED", checkpointVersion: null, completedWatermark: null, pendingWatermark: null, lastSuccessfulReadAt: null, receipts: [], failures: [] };
        }
        return parseErpStatusRow(item.id, item.label, data);
      }));
      setStatusRows(rows);
    } catch {
      setStatusError("تعذر قراءة حالة موصل ERP؛ تحقق من جلسة المدير ونطاق الشركة والفرع المعتمدين.");
    } finally {
      setStatusLoading(false);
    }
  }

  async function downloadLiveWorkbook() {
    if (!canManageImports) { setLiveExportNotice("تصدير السجلات الحية متاح للمدير ومدير النظام فقط."); return; }
    if (liveExporting || liveSelectedIds.length === 0) return;
    setLiveExporting(true);
    setLiveExportNotice("");
    try {
      const records = await fetchOnyxProLiveExportRecords(liveSelectedIds, {
        stockWarehouseId: liveSelectedIds.includes("stock_balances") ? liveWarehouseId || null : null,
      });
      const bytes = buildOnyxProDataWorkbook(liveSelectedIds, records);
      const binary = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
      downloadFile(onyxProLiveWorkbookFilename(), binary, ONYX_PRO_WORKBOOK_MIME);
      const counts = liveSelectedIds.map((id) =>
        LIVE_DATASET_LABELS[id] + ": " + (records[id]?.length ?? 0),
      ).join("، ");
      const stockSummary = liveSelectedIds.includes("stock_balances")
        ? " شملت أرصدة المخزون كميات الموجود والمحجوز والمتاح فقط، دون قيم مالية أو تكاليف."
        : " لم تتضمن الورقة أرصدة المخزون لأنها لم تكن ضمن المجموعات المحددة.";
      setLiveExportNotice("تم تنزيل ملف السجلات الحية — " + counts + "." + stockSummary);
    } catch (cause) {
      setLiveExportNotice(cause instanceof Error ? cause.message : "تعذر إنشاء ملف السجلات الحية.");
    } finally {
      setLiveExporting(false);
    }
  }

  async function downloadLiveCsv(datasetId: OnyxProLiveDatasetId) {
    if (!canManageImports) { setLiveExportNotice("تصدير السجلات الحية متاح للمدير ومدير النظام فقط."); return; }
    if (liveExporting) return;
    setLiveExporting(true);
    setLiveExportNotice("");
    try {
      const records = await fetchOnyxProLiveExportRecords([datasetId], {
        stockWarehouseId: datasetId === "stock_balances" ? liveWarehouseId || null : null,
      });
      const rows = records[datasetId] ?? [];
      const csv = buildOnyxProDataCsv(datasetId, rows);
      downloadFile(onyxProLiveDatasetCsvFilename(datasetId), csv, "text/csv;charset=utf-8");
      setLiveExportNotice("تم تنزيل " + LIVE_DATASET_LABELS[datasetId] + " من بيانات النظام الحية: " + rows.length + " سجل. اقتصر الملف على الحقول التشغيلية المسموحة.");
    } catch (cause) {
      setLiveExportNotice(cause instanceof Error ? cause.message : "تعذر إنشاء ملف CSV الحي.");
    } finally {
      setLiveExporting(false);
    }
  }

  return (
    <main dir="rtl" style={{ display: "grid", gap: 18 }}>
      <div className="toolbar">
        <div>
          <span className="toolbar-note">تكامل تبادل البيانات — Onyx Pro</span>
          <h1 style={{ margin: "6px 0 0", fontSize: 24 }}>قواميس الحقول وقوالب أونكس برو</h1>
          <p style={{ margin: "6px 0 0", color: "var(--muted-foreground)", fontSize: 13, lineHeight: 1.7 }}>
            عقد موحد لـ12 ورقة بيانات، ومفاتيح ربط ثابتة، ورؤوس عربية مع أسماء تقنية قابلة للمطابقة.
          </p>
        </div>
        <button type="button" className="btn secondary" onClick={onBack}><ArrowRight size={16} /> العودة لمركز البيانات</button>
      </div>

      {notice && <div role="status" aria-live="polite" className="privacy-note"><ShieldCheck size={17} /><span>{notice}</span></div>}

      <section className="panel" style={{ display: "grid", gap: 12 }} aria-label="حالة تكامل الأنظمة المحاسبية">
        <div className="panel-head">
          <div>
            <h2>مركز تكامل الأنظمة المحاسبية</h2>
            <p>الحالة المعتمدة من وظائف التطبيق الحالية؛ لا يُفترض وجود اتصال خارجي لم يتم اختباره.</p>
          </div>
          <ShieldCheck size={22} />
        </div>
        <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(250px, 1fr))", gap: 10 }}>
          <article style={{ border: "1px solid var(--border)", borderRadius: 10, padding: 12, display: "grid", gap: 7 }}>
            <strong>Onyx Pro</strong>
            <span style={{ fontSize: 13, fontWeight: 700 }}>النقل الخارجي موقوف؛ تتاح قراءة حالة السجل المحلي فقط</span>
            <p style={{ margin: 0, fontSize: 12, lineHeight: 1.8 }}>
              المتاح هو تبادل ملفات وقوالب من خلال مسارات الاستيراد والتصدير واللقطات الحالية. تصدير البيانات هنا يقرأ قاعدة الأغبري ولا يرسلها تلقائيًا إلى خادم Onyx.
            </p>
          </article>
          <article style={{ border: "1px solid var(--border)", borderRadius: 10, padding: 12, display: "grid", gap: 7 }}>
            <strong>المتكامل المحاسبي</strong>
            <span style={{ fontSize: 13, fontWeight: 700 }}>موصل القراءة الخادمي موجود؛ النقل الحي موقوف حتى اعتماد إصدار النظام وواجهته وترخيصه</span>
            <p style={{ margin: 0, fontSize: 12, lineHeight: 1.8 }}>
              لم يُثبت بعد عقد API أو قناة تبادل معتمدة لهذا الإصدار؛ لذلك لا تُعرض مزامنة أو اختبار اتصال على أنهما متاحان.
            </p>
          </article>
        </div>
        <div className="privacy-note" role="note">
          النقل الخارجي متوقف حتى اعتماد وثائق الإصدار والترخيص والواجهة وبيئة الاختبار. الإجراء المتاح هنا قراءة حالة نقطة الحفظ وسجل الإيصالات والإخفاقات المحفوظ فقط؛ لا ينفذ طلبًا إلى ERP ولا يكتب في المبيعات أو المخزون أو الدفتر المالي.
        </div>
        {canManageImports && (
          <section aria-label="مراقبة مزامنة ERP" style={{ display: "grid", gap: 12, borderTop: "1px solid var(--border)", paddingTop: 14 }}>
            <div>
              <h3 style={{ margin: 0 }}>حالة المزامنة وسجل الإثبات</h3>
              <p style={{ margin: "5px 0 0", fontSize: 12, color: "var(--muted-foreground)", lineHeight: 1.7 }}>
                استعلام خادمي للبيانات المحفوظة فقط. يتحقق الخادم من عضوية المؤسسة ودور المدير ومن قائمة النطاقات المسموحة قبل إرجاع أي سجل.
              </p>
            </div>
            <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(190px, 1fr))", gap: 8 }}>
              <label style={{ display: "grid", gap: 5, fontSize: 12, fontWeight: 700 }}>
                مزود ERP
                <select value={statusProvider} onChange={(event) => setStatusProvider(event.target.value as ErpProvider)} disabled={statusLoading}>
                  <option value="onyx_pro">Onyx Pro</option>
                  <option value="al_mutakamel">المتكامل المحاسبي</option>
                </select>
              </label>
              <label style={{ display: "grid", gap: 5, fontSize: 12, fontWeight: 700 }}>
                معرف الشركة الخارجي
                <input value={statusCompany} onChange={(event) => setStatusCompany(event.target.value)} maxLength={256} disabled={statusLoading} />
              </label>
              <label style={{ display: "grid", gap: 5, fontSize: 12, fontWeight: 700 }}>
                معرف الفرع الخارجي
                <input value={statusBranch} onChange={(event) => setStatusBranch(event.target.value)} maxLength={256} disabled={statusLoading} />
              </label>
              <label style={{ display: "grid", gap: 5, fontSize: 12, fontWeight: 700 }}>
                معرف المستودع للأرصدة
                <input value={statusWarehouse} onChange={(event) => setStatusWarehouse(event.target.value)} maxLength={256} disabled={statusLoading} />
              </label>
              <label style={{ display: "grid", gap: 5, fontSize: 12, fontWeight: 700 }}>
                العملة للبيانات المالية والأسعار
                <input value={statusCurrency} onChange={(event) => setStatusCurrency(event.target.value.toUpperCase())} maxLength={3} placeholder="YER" disabled={statusLoading} />
              </label>
            </div>
            <div style={{ display: "flex", flexWrap: "wrap", alignItems: "center", gap: 8 }}>
              <button type="button" className="btn secondary" onClick={() => void refreshErpStatus()} disabled={statusLoading}>
                {statusLoading ? <RefreshCw size={15} /> : <ShieldCheck size={15} />}
                {statusLoading ? "جار قراءة السجل المحفوظ…" : "قراءة حالة الأنواع التسعة"}
              </button>
              <span className="report-note">لا يرسل هذا الإجراء أي طلب إلى مزود ERP.</span>
            </div>
            {statusError && <p role="alert" className="report-note">{statusError}</p>}
            {statusRows.length > 0 && (
              <div style={{ display: "grid", gap: 9 }}>
                {statusRows.map((row) => (
                  <article key={row.id} style={{ border: "1px solid var(--border)", borderRadius: 9, padding: 11, display: "grid", gap: 7 }}>
                    <div style={{ display: "flex", flexWrap: "wrap", alignItems: "center", justifyContent: "space-between", gap: 8 }}>
                      <strong>{row.label}</strong>
                      <span style={{ fontSize: 12, fontWeight: 700 }}>{row.errorCode ? "غير متاح" : erpStatusText(row)}</span>
                    </div>
                    {row.errorCode && <span role="alert" className="report-note">{row.errorCode}</span>}
                    {row.checkpointVersion !== null && (
                      <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(180px, 1fr))", gap: 6, fontSize: 12 }}>
                        <span>إصدار نقطة الحفظ: <strong>{row.checkpointVersion}</strong></span>
                        <span>آخر قراءة مكتملة: <strong>{displayErpTimestamp(row.lastSuccessfulReadAt)}</strong></span>
                        <span>Watermark المكتمل: <strong>{displayErpTimestamp(row.completedWatermark)}</strong></span>
                        {row.pendingWatermark && <span>Watermark المعلق: <strong>{displayErpTimestamp(row.pendingWatermark)}</strong></span>}
                      </div>
                    )}
                    <p className="report-note" style={{ margin: 0 }}>
                      الإجراء التالي المسموح: قراءة الحالة والسجل المحفوظ فقط؛ لا استئناف أو نقل مباشر قبل توثيق الإصدار والترخيص وواجهة المزود.
                    </p>
                    <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(230px, 1fr))", gap: 8 }}>
                      <div>
                        <strong style={{ fontSize: 12 }}>إيصالات الصفحات ({row.receipts.length})</strong>
                        {row.receipts.length === 0
                          ? <p className="report-note">لا توجد إيصالات قراءة محفوظة لهذا النطاق.</p>
                          : row.receipts.map((receipt) => (
                            <p key={receipt.pageNumber + ":" + receipt.recordedAt} className="report-note" style={{ margin: "4px 0" }}>
                              صفحة {receipt.pageNumber} · HTTP {receipt.httpStatus} · {receipt.recordsReceived} سجل · {receipt.completed ? "مكتملة" : "جزئية"} · {displayErpTimestamp(receipt.recordedAt)}
                            </p>
                          ))}
                      </div>
                      <div>
                        <strong style={{ fontSize: 12 }}>سجل الإخفاقات ({row.failures.length})</strong>
                        {row.failures.length === 0
                          ? <p className="report-note">لا توجد إخفاقات محفوظة لهذا النطاق.</p>
                          : row.failures.map((failure, index) => (
                            <p key={failure.errorCode + ":" + failure.recordedAt + ":" + index} className="report-note" style={{ margin: "4px 0" }}>
                              {failure.errorCode} · HTTP {failure.httpStatus} · {failure.retryable ? "قابل لإعادة المحاولة" : "غير قابل لإعادة المحاولة"} · {displayErpTimestamp(failure.recordedAt)}
                            </p>
                          ))}
                      </div>
                    </div>
                  </article>
                ))}
              </div>
            )}
          </section>
        )}
      </section>


      {canManageImports && (
        <section className="panel" style={{ display: "grid", gap: 12 }} aria-label="تصدير بيانات الأغبري الحالية إلى Onyx">
          <div className="panel-head">
            <div>
              <h2>تصدير بيانات الأغبري الحالية إلى Onyx</h2>
              <p>قراءة الأصناف والعملاء والمستودعات وأرصدة المخزون من قاعدة الأغبري الحالية، ثم إعداد Excel أو CSV قابل للتبادل. هذا تصدير من الأغبري وليس قراءة مباشرة من نظام Onyx.</p>
            </div>
            <FileSpreadsheet size={23} />
          </div>
          <div style={{ display: "flex", flexWrap: "wrap", gap: 12 }}>
            {ONYX_PRO_LIVE_DATASET_IDS.map((datasetId) => (
              <label key={datasetId} style={{ display: "flex", gap: 8, alignItems: "center", border: "1px solid var(--border)", borderRadius: 9, padding: 10, fontSize: 13 }}>
                <input
                  type="checkbox"
                  checked={liveSelectedIds.includes(datasetId)}
                  disabled={liveExporting}
                  onChange={(event) => toggleLiveDataset(datasetId, event.target.checked)}
                />
                <span>{LIVE_DATASET_LABELS[datasetId]}</span>
              </label>
            ))}
          </div>
          {stockBalancesSelected && (
            <div style={{ display: "grid", gap: 6, maxWidth: 520 }}>
              <label htmlFor="onyx-live-stock-warehouse" style={{ fontSize: 13, fontWeight: 700 }}>
                نطاق تصدير أرصدة المخزون
              </label>
              <select
                id="onyx-live-stock-warehouse"
                value={liveWarehouseId}
                disabled={liveExporting || liveWarehousesLoading || Boolean(liveWarehousesError)}
                onChange={(event) => setLiveWarehouseId(event.target.value)}
              >
                <option value="">جميع المستودعات النشطة</option>
                {liveWarehouses.map((warehouse) => (
                  <option key={warehouse.id} value={warehouse.id}>
                    {warehouse.name}{warehouse.code ? " — " + warehouse.code : ""}
                  </option>
                ))}
              </select>
              {liveWarehousesLoading && <span className="report-note">جار تحميل المستودعات النشطة…</span>}
              {liveWarehousesError && <span role="alert" className="report-note">{liveWarehousesError}</span>}
              {!liveWarehousesLoading && !liveWarehousesError && liveWarehouses.length === 0 && (
                <span role="alert" className="report-note">لا يوجد مستودع نشط داخل المؤسسة؛ تصدير الأرصدة غير متاح.</span>
              )}
              <span className="report-note">
                {liveWarehouseId
                  ? "سيقتصر تصدير الأرصدة على المستودع المحدد، مع إعادة التحقق من صلاحية المستودع عند القراءة."
                  : "سيشمل التصدير جميع المستودعات النشطة، مع التحقق من تكرار الأكواد واتساق الكميات."}
              </span>
            </div>
          )}
          <div style={{ display: "flex", flexWrap: "wrap", gap: 8 }}>
            <button type="button" className="btn primary" onClick={() => void downloadLiveWorkbook()} disabled={liveExporting || liveSelectedIds.length === 0 || !stockExportAvailable}>
              {liveExporting ? <RefreshCw size={16} /> : <Download size={16} />}
              {liveExporting ? "جار تجهيز البيانات الحية…" : "تنزيل Excel بالبيانات الفعلية"}
            </button>
            {ONYX_PRO_LIVE_DATASET_IDS.map((datasetId) => (
              <button key={datasetId} type="button" className="btn secondary" onClick={() => void downloadLiveCsv(datasetId)} disabled={liveExporting || (datasetId === "stock_balances" && !stockExportAvailable)}>
                <Download size={15} /> CSV {LIVE_DATASET_LABELS[datasetId]} الحية
              </button>
            ))}
          </div>
          {liveExportNotice && <p className="report-note" role="status" aria-live="polite" style={{ margin: 0 }}>{liveExportNotice}</p>}
          <p className="report-note" style={{ margin: 0 }}>
            التصدير الحي للمدير ومدير النظام فقط، وبحد أقصى 10,000 سجل لكل مجموعة. لا يتضمن أسعار الشرائح أو التكلفة أو الهوامش أو أرصدة العملاء وحدود الائتمان أو معرّفات الحسابات؛ وأرصدة المخزون كميات تشغيلية فقط.
          </p>
        </section>
      )}

      <section className="panel" style={{ display: "grid", gap: 12 }}>
        <div className="panel-head">
          <div><h2>إنشاء قالب تبادل شامل</h2><p>ملف واحد بأوراق مستقلة، أو CSV منفصل لكل مجموعة.</p></div>
          <FileSpreadsheet size={23} />
        </div>
        <div style={{ display: "flex", flexWrap: "wrap", gap: 8 }}>
          <button type="button" className="btn secondary" onClick={() => setSelectedIds(ONYX_PRO_DATASETS.map((dataset) => dataset.id))}>تحديد الكل</button>
          <button type="button" className="btn secondary" onClick={() => setSelectedIds([])}>إلغاء التحديد</button>
          <strong style={{ alignSelf: "center", fontSize: 13 }}>{selectedCount} / {ONYX_PRO_DATASETS.length} أوراق محددة</strong>
        </div>
        <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(210px, 1fr))", gap: 8 }}>
          {ONYX_PRO_DATASETS.map((dataset) => (
            <label key={dataset.id} style={{ display: "flex", gap: 8, alignItems: "center", border: "1px solid var(--border)", borderRadius: 9, padding: 10, fontSize: 13 }}>
              <input type="checkbox" checked={selectedIds.includes(dataset.id)} onChange={(event) => toggleDataset(dataset.id, event.target.checked)} />
              <span>{dataset.label}</span>
              <small style={{ marginInlineStart: "auto", color: "var(--muted-foreground)" }}>{dataset.fields.length}</small>
            </label>
          ))}
        </div>
        {selectedCount > 0 && <div style={{ fontSize: 12, color: "var(--muted-foreground)", lineHeight: 1.7 }}>الأوراق المختارة: {selectionLabel}</div>}
        <button type="button" className="btn primary" onClick={downloadWorkbook} disabled={selectedCount === 0}>
          <Download size={16} /> تنزيل قالب Excel متعدد الأوراق
        </button>
      </section>

      <section style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(290px, 1fr))", gap: 12 }}>
        {ONYX_PRO_DATASETS.map((dataset) => <DatasetCard key={dataset.id} dataset={dataset} onDownload={downloadCsv} />)}
      </section>

      <section className="panel" style={{ display: "grid", gap: 10 }}>
        <div className="panel-head"><div><h2>المسارات التشغيلية الموجودة</h2><p>تُستخدم المحركات الموجودة ولا تنشأ مسارات بيانات موازية.</p></div><PackageCheck size={22} /></div>
        <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(230px, 1fr))", gap: 10 }}>
          <div><strong>الأصناف والعملاء</strong><p style={{ fontSize: 12, lineHeight: 1.7 }}>الاستيراد يمر عبر الدفعات ومراجعة التكرار قبل الاعتماد. التصدير الحي يدعم بيانات الأصناف والعملاء والمستودعات النشطة، إضافة إلى أرصدة الصنف والمخزن بكميات الموجود والمحجوز والمتاح.</p></div>
          <div><strong>الوحدات والمخزون</strong><p style={{ fontSize: 12, lineHeight: 1.7 }}>تُرحّل ProductUnits إلى أمر تحويل وحدات ذري بعد اعتماد الأصناف، وتُرحّل StockBalances إلى لقطة مستقلة ثم مصالحة محددة لكل مخزن. الرفع وحده لا يغيّر الأرصدة.</p></div>
          <div><strong>الطلبات وقوائم الأسعار</strong><p style={{ fontSize: 12, lineHeight: 1.7 }}>قوالب Orders وOrderLines وPriceLists وPriceListLines مُعرّفة، لكن استيرادها التشغيلي وتصدير السجلات الحية لهذه المجموعات ما زال غير موصول؛ لا تُمرّر إلى جداول غير مطابقة.</p></div>
        </div>
        <div style={{ display: "flex", flexWrap: "wrap", gap: 8 }}>
          {canManageImports && <button type="button" className="btn primary" onClick={onOpenImport}><RefreshCw size={15} /> استيراد مصنف أونكس متعدد الأوراق</button>}
          <button type="button" className="btn secondary" onClick={onOpenSnapshots}><PackageCheck size={15} /> فتح لقطات أونكس ومصالحة المخزون</button>
          <a className="btn secondary" href="/admin/exports"><Download size={15} /> تصدير الطلبات الحالي</a>
        </div>
        <p className="report-note" style={{ margin: 0 }}>
          أسماء الحقول في القالب هي الأسماء المرجعية للتكامل. مطابقة أسماء الأعمدة الأصلية في نسخة Onyx Pro الفعلية تُحفظ عبر ملف المطابقة بعد استلام تصدير نموذجي من تلك النسخة؛ لم نفترض أن كل منشأة تستخدم العناوين نفسها.
        </p>
      </section>
    </main>
  );
}
