import { Fragment, useEffect, useMemo, useRef, useState, type ChangeEvent } from "react";
import { Check, FileDown, Pause, Play, RefreshCw, ShieldCheck, Upload, XCircle } from "lucide-react";
import {
  applyAdminImportSnapshot, applyOnyxProductUnitSnapshot, cancelImportUploadSession, createImportJob, createImportUploadSession, ensureCustomerImportProfile, ensureSupplierImportProfile, ensureOnyxProductUnitImportProfile, ensureOnyxStockBalanceImportProfile, failImportJobSafely, fetchCentralSynonyms, saveCentralSynonym,
  fetchImportJobsPage, fetchImportProfiles, fetchOnyxSnapshots, fetchOnyxSnapshotRows, rollbackImportSnapshot,
  fetchImportUploadChunks, fetchImportRowErrors, findImportDuplicate, finalizeImportJob, insertImportRows, recordImportUploadChunk, updateImportJob,
  type AdminImportApplicationResult, type ImportRowErrorDetail, type OnyxSnapshotSummary, type OnyxSnapshotRow,
} from "@/lib/api";
import { supabase } from "@/lib/supabase";
import { projectOnyxSnapshotPreviewRow } from "@/lib/onyx-snapshot-preview";
import { getImportFileBatchNextAction, getImportFileBatchSkipAction, validateImportFileBatch, type ImportFileBatchFailureKind } from "@/lib/import-file-batch";
import {
  getOnyxSnapshotApplicationBlockedMessage, isOnyxSnapshotApplicationEnabled,
  isOnyxSnapshotReadyForApplication, PRODUCT_SNAPSHOT_APPLICATION_BLOCKED_MESSAGE,
} from "@/lib/onyx-snapshot-acceptance";
import {
  createOrResumeImportWorkbookQueue, getNextReviewableImportWorkbookSheet, isWorkbookDuplicateAmbiguous,
  getImportWorkbookQueueStorageKey, parseImportWorkbookQueueStorage,
  summarizeImportWorkbookQueue, updateImportWorkbookQueueSheet, type ImportWorkbookQueue,
} from "@/lib/import-workbook-queue";
import { buildOnyxWarehouseItemKey, validateOnyxStockBalanceRow } from "@/lib/onyx-stock-balance-import";
import { buildOnyxProductUnitKey, validateOnyxProductUnitRow } from "@/lib/onyx-product-unit-import";
import { completeImportRequestKey, getOrCreateImportRequestKey } from "@/lib/import-request-key";
import { useFetch } from "@/lib/useFetch";
import { useAuth } from "@/lib/auth";
import { formatNumber } from "@/lib/format";
import { AdminPage, Button, Empty, ErrorBox, Loading, TableWrap } from "@/components/AdminPages";
import { OnyxInventoryReconciliationWorkspace } from "@/components/OnyxInventoryReconciliationWorkspace";
import {
  DataQualityAccumulator, assertImportFileSignature, detectImportDatasetKind, detectCsvDialect, DEFAULT_SYNONYMS, MAX_IMPORT_FILE_BYTES, MAX_IMPORT_COLUMNS, MAX_IMPORT_ROWS, normalizeOnyxStockBalanceHeader,
  PROCESSING_CHUNK_ROWS, UPLOAD_CHUNK_BYTES, IncrementalSha256, StreamingCsvParser, hashFileSha256,
  applyImportProfileRules, normalizeHeader, parseXlsxFirstWorksheet, resolveImportProfileMapping, shouldPersistParsedImportRow, stableJsonStringify, validateCsvRow, validateImportProfileRules, validateVerifiedImportChunkPrefix,
  resolveImportApplicationKind, suggestImportColumnMapping, validateImportColumnMapping,
  type MappedImportKind, type ImportDatasetDetectionKind, type ParsedImportRow, type QualityResult,
} from "@/lib/unified-import";
import type { ImportJob, ImportProfile } from "@/lib/types";

type Stage = "reading" | "detecting" | "mapping" | "validating" | "normalizing" | "deduplicating" | "merging" | "analytics" | "complete";
type DuplicateAction = "ignore" | "replace" | "merge" | "new_version" | "resume";
type SnapshotPreviewState = {
  snapshotId: string;
  importKind: "products" | "customers" | "suppliers" | "product_units";
  rows: OnyxSnapshotRow[];
  loading: boolean;
  error: string;
  offset: number;
  hasMore: boolean;
};
const SNAPSHOT_PREVIEW_PAGE_SIZE = 100;

type ImportTemplate = {
  id: string;
  title: string;
  fileName: string;
  description: string;
  headers: readonly string[];
  supported: boolean;
  limitation?: string;
};

const IMPORT_TEMPLATE_CATALOG: readonly ImportTemplate[] = [
  { id: "products-prices", title: "قالب الأصناف والأسعار", fileName: "injaz-products-prices.csv", description: "هوية الصنف والوحدة وشرائح جملة الجملة والجملة والتجزئة بصورة منفصلة.", headers: ["item_code", "product_name", "unit", "base_price", "price_wholesale_of_wholesale", "price_wholesale", "price_retail"], supported: true },
  { id: "stock-balances", title: "قالب أرصدة المخزون", fileName: "injaz-stock-balances.csv", description: "أرصدة المصدر مرتبطة بالصنف والمخزن وتاريخ الرصيد؛ لا تُرحّل إلى المخزن مباشرة.", headers: ["item_code", "warehouse_code", "warehouse_name", "quantity", "as_of_date"], supported: true },
  { id: "warehouse-analytics", title: "قالب مخزون المستودعات التحليلي", fileName: "injaz-warehouse-stock-analysis.csv", description: "الرصيد والمتاح والمحجوز والتشغيلة وتاريخ الانتهاء للمراجعة والتسوية.", headers: ["item_code", "warehouse_code", "warehouse_name", "quantity", "available_quantity", "reserved_quantity", "as_of_date", "batch_number", "expiry_date"], supported: true },
  { id: "customers", title: "قالب بيانات العملاء", fileName: "injaz-customers.csv", description: "بيانات تعريف العميل والتواصل فقط؛ لا تُحمّل أرصدة أو حدود ائتمان من المصدر.", headers: ["customer_code", "business_name", "customer_name", "contact_name", "phone", "email", "address"], supported: true },
  { id: "suppliers", title: "قالب بيانات الموردين", fileName: "injaz-suppliers.csv", description: "المورد وكود المطابقة وبيانات الاتصال؛ الحقول الغائبة لا تمحو بيانات المورد الحالي.", headers: ["supplier_code", "supplier_name", "contact_name", "phone", "email", "address", "supplier_status"], supported: true },
  { id: "product-units", title: "قالب وحدات الأصناف", fileName: "injaz-product-units.csv", description: "أكواد الوحدات ومعامل التحويل، مع اعتماد مستقل عن الأسعار والمخزون.", headers: ["item_code", "unit_code", "unit_name", "conversion_factor", "is_base_unit"], supported: true },
  { id: "item-movements", title: "قالب حركة الأصناف", fileName: "injaz-item-movements.csv", description: "يتطلب مسار مستندات حركة ومراجعة محاسبية منفصلاً.", headers: ["item_code", "warehouse_code", "movement_date", "movement_type", "quantity", "document_reference"], supported: false, limitation: "غير مدعوم للاعتماد حاليًا؛ لن يوجّه إلى رصيد المخزون أو كتالوج الأصناف." },
  { id: "customer-accounts", title: "قالب حسابات العملاء", fileName: "injaz-customer-accounts.csv", description: "الأرصدة والذمم والحدود المالية تحتاج مسار تسوية حسابات مستقلًا.", headers: ["customer_code", "opening_balance", "currency", "as_of_date"], supported: false, limitation: "بيانات العملاء الأساسية مدعومة؛ ترحيل الأرصدة والذمم غير متاح في مركز الاستيراد." },
  { id: "supplier-accounts", title: "قالب حسابات الموردين", fileName: "injaz-supplier-accounts.csv", description: "أرصدة الموردين والذمم لا تُستورد كحقول تواصل.", headers: ["supplier_code", "opening_balance", "currency", "as_of_date"], supported: false, limitation: "دليل الموردين مدعوم؛ أرصدة الموردين تحتاج تسوية حسابات منفصلة." },
  { id: "cash-boxes", title: "قالب الصناديق", fileName: "injaz-cash-boxes.csv", description: "إنشاء الصناديق والأرصدة الافتتاحية يحتاج صلاحيات ومسار مالية مستقلاً.", headers: ["cashbox_code", "cashbox_name", "currency", "opening_balance"], supported: false, limitation: "غير متاح في محرك الاستيراد؛ لا ينشئ حسابات نقدية أو أرصدة مالية." },
];

function downloadImportTemplate(template: ImportTemplate): void {
  const csvCell = (value: string) => /[",\r\n]/.test(value) ? '"' + value.replace(/"/g, '""') + '"' : value;
  const csv = "\uFEFF" + template.headers.map(csvCell).join(",") + "\r\n";
  const url = URL.createObjectURL(new Blob([csv], { type: "text/csv;charset=utf-8" }));
  const anchor = document.createElement("a");
  anchor.href = url;
  anchor.download = template.fileName;
  document.body.appendChild(anchor);
  anchor.click();
  anchor.remove();
  window.setTimeout(() => URL.revokeObjectURL(url), 1000);
}
type DuplicateResult = {
  duplicate: boolean;
  profile_id: string | null;
  jobs: Array<ImportJob & { upload_session_id?: string | null }>;
  snapshots: Array<{ id: string; status: string; snapshot_version: number }>;
};
type ImportWorkbookSheet = {
  worksheetName: string;
  applicationKind: MappedImportKind;
};
type ImportWizardSheet = {
  worksheetName: string;
  headers: string[];
  detectedKind: ImportDatasetDetectionKind;
};
type ImportWizardDraft = {
  file: File;
  fileHash: string;
  extension: "csv" | "xlsx";
  headers: string[];
  sampleRows: string[][];
  worksheetName: string | null;
  worksheets: ImportWizardSheet[];
  detectedKind: ImportDatasetDetectionKind;
  applicationKind: MappedImportKind;
  columnMapping: string[];
  kindConfirmed: boolean;
  step: "mapping" | "review";
};
const IMPORT_DETECTION_LABELS: Record<ImportDatasetDetectionKind, string> = {
  products: "أصناف", customers: "عملاء", suppliers: "موردون", inventory: "أرصدة مخزون",
  product_units: "وحدات أصناف", orders: "طلبات", pricing: "قائمة أسعار مستقلة", ambiguous: "ملف مختلط", unknown: "غير معروف",
};
const UNSUPPORTED_IMPORT_DETECTIONS = new Set<ImportDatasetDetectionKind>(["orders", "pricing"]);
const IMPORT_KIND_LABELS: Record<MappedImportKind, string> = {
  products: "الأصناف والمنتجات", customers: "العملاء", suppliers: "الموردون", inventory: "أرصدة المخزون (بانتظار التسوية)", product_units: "وحدات الأصناف",
};
const IMPORT_FIELD_LABELS: Record<string, string> = {
  item_code: "رقم الصنف / كود المطابقة", product_name: "اسم الصنف", unit: "الوحدة الأساسية", barcode: "الباركود",
  category_name: "التصنيف", description: "الوصف", base_price: "السعر الأساسي (للمدير)",
  price_wholesale_of_wholesale: "سعر جملة الجملة", price_wholesale: "سعر الجملة", price_retail: "سعر التجزئة",
  warehouse_code: "كود المخزن", warehouse_name: "اسم المخزن", quantity: "رصيد المصدر (غير مرحّل)",
  available_quantity: "الكمية المتاحة (مصدر)", reserved_quantity: "الكمية المحجوزة (مصدر)",
  customer_code: "رقم العميل", business_name: "اسم المؤسسة", customer_name: "اسم العميل", supplier_code: "كود المورد", supplier_name: "اسم المورد", supplier_status: "حالة المورد", contact_name: "اسم المسؤول",
  phone: "الهاتف", email: "البريد الإلكتروني", address: "العنوان", tax_number: "الرقم الضريبي",
  as_of_date: "تاريخ الرصيد / الجرد", batch_number: "رقم التشغيلة", expiry_date: "تاريخ الانتهاء",
  unit_code: "كود الوحدة", unit_name: "اسم الوحدة", conversion_factor: "معامل التحويل", is_base_unit: "وحدة أساسية",
};
const IMPORT_FIELD_OPTIONS: Record<MappedImportKind, string[]> = {
  products: ["item_code", "product_name", "unit", "barcode", "category_name", "description", "base_price", "price_wholesale_of_wholesale", "price_wholesale", "price_retail", "warehouse_code", "warehouse_name", "quantity", "available_quantity", "reserved_quantity"],
  customers: ["customer_code", "business_name", "customer_name", "contact_name", "phone", "email", "address", "tax_number"],
  suppliers: ["supplier_code", "supplier_name", "contact_name", "phone", "email", "address", "supplier_status"],
  inventory: ["item_code", "warehouse_code", "warehouse_name", "quantity", "available_quantity", "reserved_quantity", "as_of_date", "batch_number", "expiry_date"],
  product_units: ["item_code", "unit_code", "unit_name", "conversion_factor", "is_base_unit"],
};
type DuplicatePrompt = {
  file: File;
  fileHash: string;
  profileId: string | null;
  periodKey: string | null;
  sourceSystem: string;
  externalSourceReference: string | null;
  duplicate: DuplicateResult;
  applicationKind: "products" | "customers" | "suppliers" | "inventory" | "product_units";
  worksheetName: string | null;
  columnMapping: string[] | null;
  remainingWorksheets: ImportWorkbookSheet[];
  unsupportedWorksheetNames: string[];
  worksheetCollisionSafeMode: boolean;
};

async function readCsvDialect(file: File): Promise<ReturnType<typeof detectCsvDialect>> {
  const sniffBytes = new Uint8Array(await file.slice(0, Math.min(file.size, 128 * 1024)).arrayBuffer());
  const detected = detectCsvDialect(sniffBytes);
  // TSV is a format contract, not a best-effort delimiter guess.
  return file.name.toLocaleLowerCase("en").endsWith(".tsv")
    ? { ...detected, delimiter: "\t" }
    : detected;
}

async function readImportFileHeaders(
  file: File,
  extension: "csv" | "xlsx",
  preferredWorksheetNames: readonly string[] = ["Products"],
): Promise<{
  headers: string[];
  worksheetName: string | null;
  worksheetNames: string[];
  hiddenWorksheetNames: string[];
}> {
  const capturedHeaderRows: string[][] = [];
  const headerCaptured = Symbol("first-import-header-row");
  let worksheetName: string | null = null;
  let worksheetNames: string[] = [];
  let hiddenWorksheetNames: string[] = [];
  const captureFirstRow = (values: string[]) => {
    if (capturedHeaderRows.length === 0) {
      capturedHeaderRows.push(values);
      throw headerCaptured;
    }
  };

  if (extension === "csv") {
    // The import limits are 100 columns x 4,000 chars per cell; 1 MiB bounds header sniffing.
    const dialect = await readCsvDialect(file);
    const prefix = new Uint8Array(await file.slice(0, Math.min(file.size, 1024 * 1024)).arrayBuffer());
    const parser = new StreamingCsvParser(dialect.delimiter);
    const decoder = new TextDecoder(dialect.encoding, { fatal: dialect.encoding === "utf-8" || dialect.encoding.startsWith("utf-16") });
    try {
      await parser.push(
        decoder.decode(prefix.subarray(dialect.bomBytes), { stream: file.size > prefix.byteLength }),
        captureFirstRow,
        file.size <= prefix.byteLength,
      );
    } catch (cause) {
      if (cause !== headerCaptured) throw cause;
    }
  } else {
    try {
      await parseXlsxFirstWorksheet(file, captureFirstRow, {
        preferredWorksheetNames,
        onWorksheetSelected: (selectedName, visibleNames, hiddenNames) => {
          worksheetName = selectedName;
          worksheetNames = visibleNames;
          hiddenWorksheetNames = hiddenNames;
        },
      });
    } catch (cause) {
      if (cause !== headerCaptured) throw cause;
    }
  }

  const headers = capturedHeaderRows[0];
  if (!headers || headers.length === 0 || headers.every((value) => !String(value ?? "").trim())) {
    throw new Error("تعذر قراءة صف العناوين من الملف؛ لم تُنشأ دفعة استيراد.");
  }
  if (file.name.toLocaleLowerCase("en").endsWith(".txt") && headers.length < 2) {
    throw new Error("ملف TXT لا يحتوي على فاصل جدولي واضح. استخدم ملفًا مفصولًا بأعمدة مثل Tab أو فاصلة أو فاصلة منقوطة؛ لم تُنشأ دفعة.");
  }
  return {
    headers: headers.map((value, index) => index === 0 ? value.replace(/^\uFEFF/, "") : value),
    worksheetName,
    worksheetNames,
    hiddenWorksheetNames,
  };
}

async function readImportWorkbookSheets(file: File): Promise<{
  sheets: Array<{ worksheetName: string; headers: string[] }>;
  hiddenWorksheetNames: string[];
}> {
  const first = await readImportFileHeaders(file, "xlsx", ["Products"]);
  const worksheetNames = first.worksheetNames;
  if (worksheetNames.length === 0 || worksheetNames.length > 12) {
    throw new Error("عدد أوراق مصنف أونكس غير صالح؛ الحد الأعلى 12 ورقة مرئية.");
  }
  const sheets: Array<{ worksheetName: string; headers: string[] }> = [];
  for (const worksheetName of worksheetNames) {
    const selected = worksheetName === first.worksheetName
      ? first
      : await readImportFileHeaders(file, "xlsx", [worksheetName]);
    if (selected.worksheetName !== worksheetName) {
      throw new Error("تعذر تثبيت ورقة " + worksheetName + " أثناء قراءة عناوين المصنف؛ أوقفنا الاستيراد.");
    }
    sheets.push({ worksheetName, headers: selected.headers });
  }
  return { sheets, hiddenWorksheetNames: first.hiddenWorksheetNames };
}


const IMPORT_PREVIEW_SAMPLE_ROWS = 12;

async function readImportFilePreview(
  file: File,
  extension: "csv" | "xlsx",
  preferredWorksheetName?: string | null,
): Promise<{ headers: string[]; sampleRows: string[][]; worksheetName: string | null; worksheetNames: string[]; hiddenWorksheetNames: string[] }> {
  const parsedHeaders: { value: string[] | null } = { value: null };
  const sampleRows: string[][] = [];
  let worksheetName: string | null = null;
  let worksheetNames: string[] = [];
  let hiddenWorksheetNames: string[] = [];
  const previewComplete = Symbol("import-preview-complete");
  const capture = (values: string[]) => {
    if (parsedHeaders.value === null) {
      if (values.length > MAX_IMPORT_COLUMNS) throw new Error("عدد أعمدة الملف يتجاوز الحد الأقصى " + MAX_IMPORT_COLUMNS + ".");
      parsedHeaders.value = values.map((value, index) => index === 0 ? value.replace(/^\uFEFF/, "") : value);
      return;
    }
    if (sampleRows.length < IMPORT_PREVIEW_SAMPLE_ROWS) sampleRows.push([...values]);
    if (sampleRows.length >= IMPORT_PREVIEW_SAMPLE_ROWS) throw previewComplete;
  };

  if (extension === "csv") {
    const dialect = await readCsvDialect(file);
    const parser = new StreamingCsvParser(dialect.delimiter);
    const decoder = new TextDecoder(dialect.encoding, { fatal: dialect.encoding === "utf-8" || dialect.encoding.startsWith("utf-16") });
    try {
      for (let offset = 0; offset < file.size; offset += UPLOAD_CHUNK_BYTES) {
        const bytes = new Uint8Array(await file.slice(offset, Math.min(file.size, offset + UPLOAD_CHUNK_BYTES)).arrayBuffer());
        const finalChunk = offset + bytes.byteLength >= file.size;
        const contentBytes = offset === 0 ? bytes.subarray(dialect.bomBytes) : bytes;
        try {
          await parser.push(decoder.decode(contentBytes, { stream: !finalChunk }), capture, finalChunk);
        } catch (cause) {
          if (cause === previewComplete) break;
          throw cause;
        }
      }
    } catch (cause) {
      if (cause !== previewComplete) throw cause;
    }
  } else {
    try {
      await parseXlsxFirstWorksheet(file, capture, {
        preferredWorksheetNames: preferredWorksheetName ? [preferredWorksheetName] : undefined,
        onWorksheetSelected: (selectedName, visibleNames, hiddenNames) => {
          worksheetName = selectedName;
          worksheetNames = visibleNames;
          hiddenWorksheetNames = hiddenNames;
        },
      });
    } catch (cause) {
      if (cause !== previewComplete) throw cause;
    }
  }

  const headers = parsedHeaders.value;
  if (!headers || headers.length === 0 || headers.every((header) => !String(header ?? "").trim())) {
    throw new Error("لم يعثر القارئ على صف عناوين صالح في الورقة المختارة.");
  }
  if (file.name.toLocaleLowerCase("en").endsWith(".txt") && headers.length < 2) {
    throw new Error("ملف TXT لا يحتوي على فاصل جدولي واضح. استخدم ملفًا مفصولًا بأعمدة مثل Tab أو فاصلة أو فاصلة منقوطة.");
  }
  return { headers, sampleRows, worksheetName, worksheetNames, hiddenWorksheetNames };
}

function unsupportedImportFormatDetails(extension: string): {
  errorSummary: { code: string; message: string; manual_mapping_required: true; no_raw_file_retained: true };
  statusMessage: string;
} {
  const isPdf = extension === "pdf";
  return {
    errorSummary: {
      code: isPdf ? "PDF_TABLE_EXTRACTION_REQUIRED" : "LEGACY_XLS_PARSER_UNAVAILABLE",
      message: isPdf
        ? "لم يتوفر مستخرج جدولي موثوق في هذه النسخة. لم يتم تخمين بيانات PDF أو توليد صفوف وهمية؛ يلزم استخراج/تعيين يدوي قبل الاعتماد."
        : "صيغة XLS الثنائية القديمة غير مدعومة مباشرة. حُفظت الميتاداتا والبصمة فقط؛ احفظ الملف بصيغة XLSX أو CSV ثم أعد الاستيراد.",
      manual_mapping_required: true,
      no_raw_file_retained: true,
    },
    statusMessage: isPdf
      ? "سُجل ملف PDF كمسودة تعيين يدوي دون افتراض أنه جدولي."
      : "سُجل ملف XLS القديم كمسودة؛ احفظ نسخة XLSX أو CSV لإتمام الاستيراد.",
  };
}

const STAGES: Array<{ id: Stage; label: string }> = [
  { id: "reading", label: "قراءة الملف" },
  { id: "detecting", label: "كشف النوع والبصمة" },
  { id: "mapping", label: "توحيد الأعمدة" },
  { id: "validating", label: "التحقق والجودة" },
  { id: "normalizing", label: "تطبيع البيانات وكتابة الشرائح" },
  { id: "deduplicating", label: "منع التكرار" },
  { id: "merging", label: "الدمج/اعتماد النسخة" },
  { id: "analytics", label: "إنشاء اللقطة التحليلية" },
];

function delay(ms: number): Promise<void> {
  return new Promise((resolve) => window.setTimeout(resolve, ms));
}

function describeReconciledImportStatus(
  reconciled: Awaited<ReturnType<typeof failImportJobSafely>>,
): string {
  const snapshotText = reconciled.snapshotId ? " • Snapshot " + reconciled.snapshotId : "";
  if (reconciled.status === "completed" || reconciled.status === "completed_with_warnings") {
    return "أكد الخادم أن الدفعة انتهت بالفعل بالحالة " + reconciled.status + snapshotText + ". لم تُعد العملية ولم تُكرر آثارها.";
  }
  return "أكد الخادم الحالة النهائية " + reconciled.status + " لهذه الدفعة. لم تتم إعادة اعتمادها تلقائيًا.";
}

function formatOptionalRowCount(value: number | null): string {
  return value === null ? "غير متاح" : formatNumber(value);
}

function describeRetryableImportStatus(
  reconciled: Awaited<ReturnType<typeof failImportJobSafely>>,
): string {
  return "حُفظ الفشل كحالة قابلة للاستئناف، وصالح الخادم عدد الصفوف المحفوظة: " +
    formatOptionalRowCount(reconciled.processedRows) +
    "، والمرفوض: " +
    formatOptionalRowCount(reconciled.failedRows) +
    ". استخدم الملف الأصلي نفسه للاستئناف.";
}

export function UnifiedImportEngine({ onNotice, refreshVersion = 0, initialJobId, initialSection }: { onNotice: (message: string) => void; refreshVersion?: number; initialJobId?: string; initialSection?: "upload" | "history" }) {
  const { user } = useAuth();
  const canRollbackImport = Boolean(user?.roles.some((role) => role === "admin" || role === "manager"));
  const [activeCenterTab, setActiveCenterTab] = useState<"import" | "templates" | "security" | "quality">(initialSection === "history" ? "quality" : "import");
  const [qualitySearch, setQualitySearch] = useState("");
  const [qualityFilter, setQualityFilter] = useState<"all" | "completed" | "review" | "failed">("all");
  const [jobs, setJobs] = useState<ImportJob[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [jobsPage, setJobsPage] = useState(1);
  const [jobsTotalCount, setJobsTotalCount] = useState(0);
  const [jobsTotalPages, setJobsTotalPages] = useState(1);
  const [jobsRefreshKey, setJobsRefreshKey] = useState(0);
  const jobsRequestId = useRef(0);
  const refetch = () => {
    setJobsPage(1);
    setJobsRefreshKey((current) => current + 1);
  };

  useEffect(() => {
    let active = true;
    const requestId = ++jobsRequestId.current;
    setLoading(true);
    setError("");
    void fetchImportJobsPage(jobsPage).then((result) => {
      if (!active || requestId !== jobsRequestId.current) return;
      setJobs(result.rows);
      setJobsTotalCount(result.totalCount);
      setJobsTotalPages(result.totalPages);
      if (result.page !== jobsPage) setJobsPage(result.page);
    }).catch((cause) => {
      if (!active || requestId !== jobsRequestId.current) return;
      setError(cause instanceof Error ? cause.message : "تعذر تحميل سجل دفعات الاستيراد.");
      setJobs([]);
      setJobsTotalCount(0);
      setJobsTotalPages(1);
    }).finally(() => {
      if (active && requestId === jobsRequestId.current) setLoading(false);
    });
    return () => { active = false; };
  }, [refreshVersion, jobsPage, jobsRefreshKey]);
  const { data: profiles } = useFetch(fetchImportProfiles, [refreshVersion]);
  const { data: storedSynonyms, refetch: refetchSynonyms } = useFetch(fetchCentralSynonyms, [refreshVersion]);
  const { data: readySnapshots, loading: snapshotsLoading, error: snapshotsError, refetch: refetchSnapshots } =
    useFetch(fetchOnyxSnapshots, [refreshVersion]);
  const [stage, setStage] = useState<Stage | null>(null);
  const [progress, setProgress] = useState(0);
  const [processed, setProcessed] = useState(0);
  const [paused, setPaused] = useState(false);
  const [errorMessage, setErrorMessage] = useState("");
  const [statusMessage, setStatusMessage] = useState("");
  const [profileId, setProfileId] = useState("");
  const [periodKey, setPeriodKey] = useState("");
  const [sourceSystem, setSourceSystem] = useState("manual");
  const [externalSourceReference, setExternalSourceReference] = useState("");
  const [qualityPreview, setQualityPreview] = useState<QualityResult | null>(null);
  const [mappingDraft, setMappingDraft] = useState<ImportWizardDraft | null>(null);
  const [selectedImportFiles, setSelectedImportFiles] = useState<File[]>([]);
  const [selectedImportFileIndex, setSelectedImportFileIndex] = useState(0);
  const [activeImportFile, setActiveImportFile] = useState<File | null>(null);
  const [failedImportWorkItem, setFailedImportWorkItem] = useState<{
    kind: ImportFileBatchFailureKind;
    fileName: string;
    worksheetName: string | null;
  } | null>(null);
  const [workbookQueue, setWorkbookQueue] = useState<ImportWorkbookQueue | null>(null);
  const [hiddenWorksheetNames, setHiddenWorksheetNames] = useState<string[]>([]);
  const [workbookQueueRestored, setWorkbookQueueRestored] = useState(false);
  const [workbookQueueStorageOwnerKey, setWorkbookQueueStorageOwnerKey] = useState<string | null>(null);
  const workbookQueueStorageKey = getImportWorkbookQueueStorageKey(user?.id, user?.profileId);
  const [mappingBusy, setMappingBusy] = useState(false);
  const [mappingError, setMappingError] = useState("");
  const [applicationKind, setApplicationKind] = useState<MappedImportKind>("products");
  const [applicationKindOverride, setApplicationKindOverride] = useState<MappedImportKind | null>(null);
  const [applicationBusyId, setApplicationBusyId] = useState<string | null>(null);
  const [applicationNotice, setApplicationNotice] = useState<{ snapshotId: string; importKind: "products" | "customers" | "suppliers"; result: AdminImportApplicationResult } | null>(null);
  const [snapshotPreview, setSnapshotPreview] = useState<SnapshotPreviewState | null>(null);
  const [reconciliationSnapshotId, setReconciliationSnapshotId] = useState<string | null>(null);
  const snapshotPreviewRequestId = useRef(0);
  const [duplicatePrompt, setDuplicatePrompt] = useState<DuplicatePrompt | null>(null);
  const [rowErrorState, setRowErrorState] = useState<{ jobId: string; rows: ImportRowErrorDetail[]; loading: boolean; error: string; offset: number; hasMore: boolean } | null>(null);
  const rowErrorRequestId = useRef(0);
  const pausedRef = useRef(false);

  useEffect(() => {
    setWorkbookQueueRestored(false);
    try {
      const storedQueue = workbookQueueStorageKey
        ? parseImportWorkbookQueueStorage(window.sessionStorage.getItem(workbookQueueStorageKey))
        : null;
      setWorkbookQueue(storedQueue);
    } catch {
      // Private browsing or browser policy may disable sessionStorage; import still works in memory.
      setWorkbookQueue(null);
    } finally {
      setWorkbookQueueStorageOwnerKey(workbookQueueStorageKey);
      setWorkbookQueueRestored(true);
    }
  }, [workbookQueueStorageKey]);

  useEffect(() => {
    if (!workbookQueueRestored ||
        !workbookQueueStorageKey ||
        workbookQueueStorageOwnerKey !== workbookQueueStorageKey) return;
    try {
      if (workbookQueue) {
        window.sessionStorage.setItem(workbookQueueStorageKey, JSON.stringify(workbookQueue));
      } else {
        window.sessionStorage.removeItem(workbookQueueStorageKey);
      }
    } catch {
      // Storage quota/permission failures do not block importing.
    }
  }, [workbookQueue, workbookQueueRestored, workbookQueueStorageKey, workbookQueueStorageOwnerKey]);
  useEffect(() => {
    if (!initialJobId || loading || !jobs?.some((job) => job.id === initialJobId)) return;
    const timer = window.setTimeout(() => {
      document.getElementById("admin-import-job-" + initialJobId)?.scrollIntoView({ behavior: "smooth", block: "center" });
    }, 0);
    return () => window.clearTimeout(timer);
  }, [initialJobId, loading, jobs]);

  useEffect(() => {
    if (initialSection !== "history" || loading) return;
    const timer = window.setTimeout(() => {
      const history = document.getElementById("admin-import-jobs");
      history?.scrollIntoView({ behavior: "smooth", block: "start" });
      history?.focus({ preventScroll: true });
    }, 0);
    return () => window.clearTimeout(timer);
  }, [initialSection, loading]);
  const cancelRef = useRef(false);
  const runningRef = useRef(false);

  const activeProfileId = profileId || (profiles ?? []).find((p: ImportProfile) => p.profile_name === "Unified CSV" && p.status === "active")?.id || null;
  const selectedImportProfile = (profiles ?? []).find((profile: ImportProfile) => profile.id === activeProfileId);
  const synonymMap = useMemo(() => {
    const result: Record<string, string> = { ...DEFAULT_SYNONYMS };
    const normalizeSource = (value: string) => value.trim().toLocaleLowerCase("ar").replace(/[ـ_-]+/g, " ").replace(/\s+/g, " ");
    for (const row of storedSynonyms ?? []) {
      if (row.profile_id && row.profile_id !== activeProfileId) continue;
      const source = normalizeSource(String(row.source_header ?? ""));
      const target = String(row.canonical_field ?? "").trim();
      if (source && /^[a-z][a-z0-9_]{0,79}$/.test(target)) result[source] = target;
    }
    const selectedProfile = (profiles ?? []).find((p: ImportProfile) => p.id === activeProfileId);
    for (const [sourceHeader, canonicalField] of Object.entries(selectedProfile?.synonyms ?? {})) {
      const source = normalizeSource(sourceHeader);
      const target = String(canonicalField).trim();
      if (source && /^[a-z][a-z0-9_]{0,79}$/.test(target)) result[source] = target;
    }
    return result;
  }, [storedSynonyms, profiles, activeProfileId]);

  function updatePaused(next: boolean) {
    pausedRef.current = next;
    setPaused(next);
    setStatusMessage(next ? "تم الإيقاف المؤقت؛ آخر شريحة معتمدة محفوظة ويمكن الاستئناف بإعادة اختيار الملف نفسه." : "استؤنفت المعالجة.");
  }

  async function handleImportFailure(
    cause: unknown,
    job: ImportJob | null,
    processingConfigFingerprint: string | null,
    checkpointFingerprintPersisted: boolean,
  ): Promise<void> {
    const message = cause instanceof Error ? cause.message : "تعذر معالجة الملف.";
    setStage(null);
    if (!job) {
      setErrorMessage(message);
      await refetch();
      return;
    }

    const failureSummary: Record<string, unknown> = {
      code: "IMPORT_PROCESSING_FAILED",
      message,
      resumable: true,
      no_raw_file_retained: true,
    };
    if (checkpointFingerprintPersisted && processingConfigFingerprint) {
      failureSummary.processing_config_fingerprint = processingConfigFingerprint;
    }

    try {
      const reconciled = await failImportJobSafely(job.id, failureSummary);
      if (reconciled.terminal) {
        // The finalize/cancel RPC may have committed while its response was lost.
        // Keep the server's terminal result; never mark it failed or create another snapshot.
        setErrorMessage("");
        setStatusMessage(describeReconciledImportStatus(reconciled));
        onNotice("حُفظت الحالة النهائية الموجودة للدفعة؛ لم تُحوّل إلى فشل ولم يُكرر الاعتماد.");
      } else {
        setErrorMessage(message);
        setStatusMessage(describeRetryableImportStatus(reconciled));
      }
    } catch (reconcileError) {
      setErrorMessage(message);
      setStatusMessage(
        "تعذر تأكيد حالة الدفعة بعد الفشل: " +
        (reconcileError instanceof Error ? reconcileError.message : "خطأ غير معروف") +
        ". لا تبدأ نسخة بديلة قبل تحديث سجل الدفعات والتحقق من الحالة على الخادم.",
      );
    }
    await refetch();
  }

  async function processFile(
    file: File,
    fileHash: string,
    action: Exclude<DuplicateAction, "ignore" | "resume">,
    existingJob?: ImportJob & { upload_session_id?: string | null },
    selectedProfile: string | null = activeProfileId,
    selectedPeriod: string | null = periodKey.trim() || null,
    selectedSource: string = sourceSystem,
    selectedExternalSourceReference: string | null = existingJob
      ? (existingJob.external_source_reference ?? null)
      : selectedSource === "manual" ? null : externalSourceReference.trim() || null,
    requestedImportKind?: MappedImportKind,
    requestedWorksheetName?: string | null,
    requestedColumnMapping?: string[],
  ): Promise<boolean> {
    if (runningRef.current) return false;
    runningRef.current = true;
    pausedRef.current = false;
    cancelRef.current = false;
    setPaused(false);
    setErrorMessage("");
    setStatusMessage("");
    setProgress(10);
    setProcessed(0);
    setQualityPreview(null);
    const selectedImportKind: MappedImportKind =
      existingJob?.job_type === "unified_import_customers"
        ? "customers"
        : existingJob?.job_type === "inventory"
          ? "inventory"
          : existingJob?.job_type === "product_units"
            ? "product_units"
            : existingJob?.job_type === "unified_import_products" || existingJob?.job_type === "unified_import"
              ? "products"
              : requestedImportKind ?? applicationKind;
    if (selectedImportKind !== "products" && !canRollbackImport) {
      setErrorMessage(selectedImportKind === "inventory"
        ? "استيراد أرصدة المخزون متاح للمدير أو المدير العام فقط."
        : selectedImportKind === "product_units"
          ? "استيراد وحدات الأصناف متاح للمدير أو المدير العام فقط."
          : selectedImportKind === "suppliers"
            ? "استيراد دليل الموردين متاح للمدير أو المدير العام فقط."
            : "استيراد دليل العملاء متاح للمدير أو المدير العام فقط.");
      runningRef.current = false;
      return false;
    }
    if (selectedImportKind !== "inventory" && selectedImportKind !== "product_units") setApplicationKind(selectedImportKind);
    const storedImportSummary = existingJob?.error_summary && typeof existingJob.error_summary === "object"
      ? existingJob.error_summary as Record<string, unknown>
      : null;
    const storedWorksheetName = typeof storedImportSummary?.worksheet_name === "string"
      ? storedImportSummary.worksheet_name
      : null;
    const storedColumnMapping = Array.isArray(storedImportSummary?.column_mapping) &&
      storedImportSummary.column_mapping.every((value): value is string => typeof value === "string")
      ? storedImportSummary.column_mapping
      : null;
    const effectiveColumnMapping = requestedColumnMapping ?? storedColumnMapping;
    const isXlsxImport = /\.(xlsx|xlsm)$/i.test(file.name);
    const defaultWorksheetName = isXlsxImport
      ? selectedImportKind === "inventory" ? "StockBalances" : selectedImportKind === "product_units" ? "ProductUnits" : selectedImportKind === "customers" ? "Customers" : selectedImportKind === "suppliers" ? "Suppliers" : "Products"
      : null;
    const selectedWorksheetName = requestedWorksheetName ?? storedWorksheetName ?? defaultWorksheetName;
    const importJobType = selectedImportKind === "inventory"
      ? "inventory"
      : selectedImportKind === "product_units"
        ? "product_units"
        : selectedImportKind === "customers" ? "unified_import_customers" : selectedImportKind === "suppliers" ? "unified_import_suppliers" : "unified_import_products";
    let job: ImportJob | null = existingJob ?? null;
    let uploadSession: { id: string; import_job_id: string; organization_id: string; profile_id: string | null; profile_version: number | null; period_key: string | null; external_source_reference: string | null; chunk_size_bytes: number; total_chunks: number; verified_chunks: number; status: string; file_hash: string; file_size: number } | null = null;
    let processingConfigFingerprint: string | null = null;
    let checkpointFingerprintPersisted = false;

    try {
      if (selectedImportKind === "suppliers") {
        const supplierProfileId = await ensureSupplierImportProfile();
        if (selectedProfile && selectedProfile !== supplierProfileId) {
          throw new Error("ملف الموردين التعريفي لا يطابق الدفعة المحددة؛ أعد اختيار ملف الموردين قبل الاستئناف.");
        }
        selectedProfile = supplierProfileId;
      } else if (selectedImportKind === "customers") {
        const customerProfileId = await ensureCustomerImportProfile();
        if (selectedProfile && selectedProfile !== customerProfileId) {
          throw new Error("ملف العملاء التعريفي لا يطابق الدفعة المحددة؛ أعد اختيار ملف العملاء قبل الاستئناف.");
        }
        selectedProfile = customerProfileId;
      } else if (selectedImportKind === "inventory") {
        const stockProfileId = await ensureOnyxStockBalanceImportProfile();
        if (selectedProfile && selectedProfile !== stockProfileId) {
          throw new Error("ملف أرصدة أونكس التعريفي لا يطابق الدفعة المحددة؛ أعد اختيار ملف الأرصدة قبل الاستئناف.");
        }
        selectedProfile = stockProfileId;
      } else if (selectedImportKind === "product_units") {
        const unitProfileId = await ensureOnyxProductUnitImportProfile();
        if (selectedProfile && selectedProfile !== unitProfileId) {
          throw new Error("ملف وحدات الأصناف التعريفي لا يطابق الدفعة المحددة؛ أعد اختيار ملف ProductUnits قبل الاستئناف.");
        }
        selectedProfile = unitProfileId;
      }
      if (!job) {
        const { data: authSessionData, error: authSessionError } = await supabase.auth.getSession();
        if (authSessionError) throw authSessionError;
        const authUserId = authSessionData.session?.user.id;
        if (!authUserId) throw new Error("انتهت جلسة الدخول؛ سجّل الدخول مجددًا قبل بدء الاستيراد.");

        const requestAttempt = await getOrCreateImportRequestKey({
          actorId: authUserId,
          fileName: file.name,
          fileHash,
          fileSize: file.size,
          jobType: importJobType,
          profileId: selectedProfile,
          periodKey: selectedPeriod,
          sourceSystem: selectedSource,
          externalSourceReference: selectedExternalSourceReference,
          intent: action,
        });
        job = await createImportJob({
          fileName: file.name,
          fileHash,
          fileSize: file.size,
          jobType: importJobType,
          profileId: selectedProfile,
          periodKey: selectedPeriod,
          sourceSystem: selectedSource,
          externalSourceReference: selectedExternalSourceReference,
          requestKey: requestAttempt.requestKey,
          intent: action,
        });
        completeImportRequestKey(requestAttempt.storageKey);
      }
      if (selectedProfile && job.profile_id && selectedProfile !== job.profile_id) {
        throw new Error("الملف التعريفي المختار لا يطابق الملف التعريفي المقيد بدفعة الاستيراد.");
      }
      // The server may create the default profile while creating the job; bind processing to
      // that persisted profile, not to a possibly stale/empty React query cache.
      selectedProfile = job.profile_id ?? selectedProfile ?? activeProfileId;

      const sourceExtension = file.name.split(".").pop()?.toLocaleLowerCase("en") ?? "";
      if (sourceExtension !== "csv" && sourceExtension !== "tsv" && sourceExtension !== "txt" && sourceExtension !== "xlsx" && sourceExtension !== "xlsm") {
        const unsupported = unsupportedImportFormatDetails(sourceExtension);
        await updateImportJob(job.id, {
          status: "manual_mapping_required",
          data_quality_score: 0,
          error_summary: unsupported.errorSummary,
        });
        setStage(null);
        setStatusMessage(unsupported.statusMessage);
        await refetch();
        return false;
      }
      const extension: "csv" | "xlsx" = (sourceExtension === "xlsx" || sourceExtension === "xlsm") ? "xlsx" : "csv";
      const csvDialect = extension === "csv" ? await readCsvDialect(file) : null;

      const currentProfiles = await fetchImportProfiles();
      const currentSynonyms = await fetchCentralSynonyms();
      const profile = (currentProfiles ?? []).find((p: ImportProfile) => p.id === selectedProfile) as ImportProfile | undefined;
      if (selectedProfile && !profile) {
        throw new Error("تعذر تحميل إصدار الملف التعريفي المقيد بالدفعة؛ لن تتم معالجة صفوف بإعدادات غير مؤكدة.");
      }
      const rawTransformations: unknown = profile?.transformation_rules;
      const rawValidations: unknown = profile?.validation_rules;
      if (profile && (!Array.isArray(rawTransformations) || !Array.isArray(rawValidations))) {
        throw new Error("إعدادات التحويل والتحقق في الملف التعريفي غير صالحة؛ أوقف الاستيراد قبل تجهيز الصفوف.");
      }
      const transformations: unknown[] = Array.isArray(rawTransformations) ? rawTransformations : [];
      const validations: unknown[] = Array.isArray(rawValidations) ? rawValidations : [];
      // Fail fast on malformed declarative profiles before any rows are staged.
      validateImportProfileRules(transformations, validations);
      const profileSynonyms: Record<string, string> = { ...DEFAULT_SYNONYMS };
      const normalizeSynonymSource = (value: string) => value.trim().toLocaleLowerCase("ar").replace(/[ـ_-]+/g, " ").replace(/\s+/g, " ");
      for (const row of currentSynonyms ?? []) {
        if (row.profile_id && row.profile_id !== selectedProfile) continue;
        const source = normalizeSynonymSource(String(row.source_header ?? ""));
        const target = String(row.canonical_field ?? "").trim();
        if (source && /^[a-z][a-z0-9_]{0,79}$/.test(target)) profileSynonyms[source] = target;
      }
      for (const [sourceHeader, canonicalField] of Object.entries(profile?.synonyms ?? {})) {
        const source = normalizeSynonymSource(sourceHeader);
        const target = String(canonicalField).trim();
        if (source && /^[a-z][a-z0-9_]{0,79}$/.test(target)) profileSynonyms[source] = target;
      }
      const ignoredColumns = new Set((profile?.ignored_columns ?? []).map((field) => normalizeHeader(String(field), profileSynonyms)));
      const importMapping = resolveImportProfileMapping(
        selectedImportKind,
        Array.isArray(profile?.required_columns) ? profile.required_columns.map(String) : null,
        typeof profile?.matching_key === "string" ? profile.matching_key : null,
      );
      const requiredColumns = importMapping.requiredColumns;
      const matchingKey = importMapping.matchingKey;
      const processingConfig = {
        importKind: selectedImportKind,
        worksheetName: selectedWorksheetName,
        profileId: selectedProfile,
        profileVersion: profile?.version ?? null,
        reportType: profile?.report_type ?? null,
        source: profile?.source ?? null,
        sourceSystem: selectedSource,
        externalSourceReference: selectedExternalSourceReference,
        requiredColumns,
        optionalColumns: profile?.optional_columns ?? [],
        columnMapping: effectiveColumnMapping,
        ignoredColumns: [...ignoredColumns].sort(),
        matchingKey,
        mergeStrategy: profile?.merge_strategy ?? "manual_review",
        isFullDataset: profile?.is_full_dataset ?? false,
        dateRules: profile?.date_rules ?? {},
        synonyms: Object.entries(profileSynonyms).sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)),
        transformations,
        validations,
        csvDialect,
      };
      processingConfigFingerprint = new IncrementalSha256()
        .update(new TextEncoder().encode(stableJsonStringify(processingConfig)))
        .digestHex();

      setStage("reading");
      uploadSession = await createImportUploadSession(job.id);
      if (uploadSession.file_hash !== fileHash || Number(uploadSession.file_size) !== file.size) {
        throw new Error("جلسة الاستيراد لا تطابق الملف المختار. لا يمكن متابعة المعالجة بأمان.");
      }
      if ((uploadSession.profile_id ?? null) !== (selectedProfile ?? null) ||
          (uploadSession.profile_version ?? null) !== (profile?.version ?? null) ||
          (uploadSession.period_key ?? null) !== (selectedPeriod ?? null) ||
          (uploadSession.external_source_reference ?? null) !== (selectedExternalSourceReference ?? null)) {
        throw new Error("هوية الملف التعريفي أو إصداره أو الفترة لا تطابق جلسة الرفع. أوقفنا الاستئناف حتى لا تختلط نتائج دفعتين.");
      }
      if (uploadSession.chunk_size_bytes !== UPLOAD_CHUNK_BYTES ||
          uploadSession.total_chunks !== Math.ceil(file.size / UPLOAD_CHUNK_BYTES)) {
        throw new Error("إعدادات شرائح جلسة الاستيراد لا تطابق هذا الملف؛ أوقف العملية وابدأ دفعة جديدة.");
      }
      if (["cancelled", "expired", "completed"].includes(uploadSession.status)) {
        throw new Error("جلسة الاستيراد السابقة ملغاة أو منتهية؛ ابدأ دفعة جديدة بدل الكتابة فوق جلسة غير متاحة.");
      }
      const uploadManifest = await fetchImportUploadChunks(uploadSession.id);
      const verifiedChunkNumbers = validateVerifiedImportChunkPrefix(
        uploadManifest, file.size, uploadSession.chunk_size_bytes,
      );
      if (verifiedChunkNumbers.length !== uploadSession.verified_chunks) {
        throw new Error("عدد الشرائح المؤكدة لا يطابق سجل الشرائح؛ تعذر الاستئناف الآمن.");
      }
      const previousSummary = (job.error_summary ?? {}) as Record<string, unknown>;
      const savedFingerprint = previousSummary.processing_config_fingerprint;
      if (verifiedChunkNumbers.length > 0 && typeof savedFingerprint !== "string") {
        throw new Error("هذه دفعة قديمة لا تحفظ بصمة إعدادات المعالجة. ابدأ نسخة استيراد جديدة بدل دمج بيانات ربما استخدمت تعيين أعمدة مختلفًا.");
      }
      if (typeof savedFingerprint === "string" && savedFingerprint !== processingConfigFingerprint) {
        throw new Error("تغير الملف التعريفي أو المرادفات أو قواعد المعالجة منذ بدء الدفعة. تم إيقاف الاستئناف لتجنب خلط صفوف بمعايير مختلفة؛ ابدأ نسخة جديدة.");
      }
      await updateImportJob(job.id, {
        error_summary: {
          ...previousSummary,
          processing_config_fingerprint: processingConfigFingerprint,
          profile_id: selectedProfile,
          profile_version: profile?.version ?? null,
          source_file_hash: fileHash,
          column_mapping: effectiveColumnMapping,
          csv_dialect: csvDialect,
          no_raw_file_retained: true,
        },
      });
      checkpointFingerprintPersisted = true;
      const verifiedChunks = new Set(verifiedChunkNumbers);
      if (verifiedChunks.size > 0) {
        setStatusMessage(extension === "xlsx"
          ? "استئناف XLSX آمن: ستعاد قراءة الورقة كاملة من الملف المطابق، وتُحدّث الصفوف بمفتاح الدفعة ورقم الصف دون إنشاء صفوف مكررة، ثم تُراجع بصمات الشرائح المحفوظة."
          : "استئناف آمن: سيعاد بناء حالة قراءة CSV محليًا، وتُتجاوز كتابة الشرائح المؤكدة، ويستمر الحفظ من أول شريحة غير مؤكدة.");
      }
      const parser = new StreamingCsvParser(csvDialect?.delimiter ?? ",");
      const decoder = new TextDecoder(csvDialect?.encoding ?? "utf-8", { fatal: !csvDialect || csvDialect.encoding === "utf-8" || csvDialect.encoding.startsWith("utf-16") });
      let headers: string[] | null = null;
      let sourceHeaders: string[] | null = null;
      let quality: DataQualityAccumulator | null = null;
      let currentChunkNumber = -1;
      let finalizingCsv = false;
      let dataRows = 0;
      let batch: Array<{ rowNumber: number; data: Record<string, unknown>; status: string; errors: string[] }> = [];

      const flushBatch = async () => {
        if (!batch.length) return;
        const toSave = batch;
        batch = [];
        await insertImportRows(job!.id, toSave);
        setProcessed(dataRows);
        if (quality) setQualityPreview(quality.result());
      };

      const seenStockWarehouseItems = new Set<string>();
      const seenProductUnitKeys = new Set<string>();
      const seenProductUnitNames = new Set<string>();
      const consumeRow = async (values: string[], sourceRowNumber?: number) => {
        if (cancelRef.current) return;
        if (!headers) {
          if (values.length > MAX_IMPORT_COLUMNS) throw new Error("عدد الأعمدة يتجاوز الحد الأقصى " + MAX_IMPORT_COLUMNS);
          sourceHeaders = [...values];
          if (effectiveColumnMapping) {
            const mappingErrors = validateImportColumnMapping(values, effectiveColumnMapping, selectedImportKind);
            if (mappingErrors.length) throw new Error(mappingErrors.join(" "));
          }
          if (effectiveColumnMapping && effectiveColumnMapping.length !== values.length) {
            throw new Error("تغيّر عدد أعمدة الملف عن تعيين الأعمدة المحفوظ؛ أوقفنا المعالجة لحماية البيانات.");
          }
          headers = values.map((value, index) => {
            const canonical = effectiveColumnMapping
              ? effectiveColumnMapping[index] ?? ""
              : normalizeHeader(value, profileSynonyms);
            const stockCanonical = selectedImportKind === "inventory"
              ? normalizeOnyxStockBalanceHeader(canonical)
              : canonical;
            const rawKey = normalizeSynonymSource(value);
            return !canonical || ignoredColumns.has(stockCanonical) || ignoredColumns.has(canonical) || ignoredColumns.has(rawKey)
              ? ""
              : stockCanonical;
          });
          if (!headers.length || headers.every((value) => !value)) throw new Error("صف العناوين فارغ؛ يلزم تعيين الأعمدة يدويًا.");
          if (new Set(headers.filter(Boolean)).size !== headers.filter(Boolean).length) {
            throw new Error("يوجد أكثر من عنوان يتحول إلى العمود نفسه بعد التطبيع؛ راجع قاموس المرادفات.");
          }
          const sourceMatchingKey = selectedImportKind === "inventory" || selectedImportKind === "product_units" ? "item_code" : matchingKey;
          const requiredHeaderSet = new Set([...requiredColumns, sourceMatchingKey]);
          const missingRequiredHeaders = [...requiredHeaderSet].filter((field) => !headers!.includes(field));
          if (missingRequiredHeaders.length > 0) {
            throw new Error("الملف يفتقد أعمدة إلزامية للملف التعريفي الحالي: " + missingRequiredHeaders.join("، ") + ". صحح صف العناوين أو اختر ملفًا تعريفيًا مطابقًا؛ لم يتم اعتماد أي بيانات.");
          }
          setStage("mapping");
          quality = new DataQualityAccumulator(requiredColumns.length ? requiredColumns : [matchingKey], matchingKey);
          return;
        }
        if (values.length > MAX_IMPORT_COLUMNS) throw new Error("صف البيانات تجاوز حد الأعمدة.");
        if (dataRows >= MAX_IMPORT_ROWS) throw new Error("تجاوز الملف الحد الأقصى " + MAX_IMPORT_ROWS + " صف.");
        dataRows += 1;
        const sourceMatchingKey = selectedImportKind === "inventory" || selectedImportKind === "product_units" ? "item_code" : matchingKey;
        const baseRow: ParsedImportRow = validateCsvRow(values, headers, sourceRowNumber ?? dataRows + 1, sourceMatchingKey, requiredColumns);
        const parsed: ParsedImportRow = applyImportProfileRules(baseRow, transformations, validations);
        if (selectedImportKind === "inventory") {
          const itemCode = String(parsed.data.item_code ?? "").trim();
          const warehouseCode = String(parsed.data.warehouse_code ?? "").trim();
          parsed.errors.push(...validateOnyxStockBalanceRow(parsed.data));
          if (itemCode && warehouseCode) {
            const identity = buildOnyxWarehouseItemKey(itemCode, warehouseCode);
            if (seenStockWarehouseItems.has(identity)) {
              parsed.errors.push("يوجد تكرار للصنف نفسه داخل المخزن نفسه؛ اجمع الرصيد في صف واحد قبل الاستيراد.");
            } else {
              seenStockWarehouseItems.add(identity);
            }
            parsed.data.warehouse_item_key = identity;
          }
          if (parsed.errors.length) parsed.status = "rejected";
        }
        if (selectedImportKind === "product_units") {
          const itemCode = String(parsed.data.item_code ?? "").trim();
          const unitCode = String(parsed.data.unit_code ?? "").trim();
          const unitName = String(parsed.data.unit_name ?? "").trim();
          parsed.errors.push(...validateOnyxProductUnitRow(parsed.data));
          if (itemCode && unitCode) {
            const identity = buildOnyxProductUnitKey(itemCode, unitCode);
            if (seenProductUnitKeys.has(identity)) {
              parsed.errors.push("كود الوحدة مكرر للصنف نفسه داخل ورقة ProductUnits.");
            } else {
              seenProductUnitKeys.add(identity);
            }
            parsed.data.product_unit_key = identity;
          }
          if (itemCode && unitName) {
            const nameIdentity = itemCode.toLocaleUpperCase("en") + "::" + unitName.trim().toLocaleLowerCase("en");
            if (seenProductUnitNames.has(nameIdentity)) {
              parsed.errors.push("اسم الوحدة مكرر للصنف نفسه داخل ورقة ProductUnits.");
            } else {
              seenProductUnitNames.add(nameIdentity);
            }
          }
          if (parsed.errors.length) parsed.status = "rejected";
        }
        quality?.add(parsed);
        // Already-verified upload chunks have their structured rows committed before their
        // manifest checkpoint. Reparse those bytes locally to rebuild CSV/quality state, but
        // never write their rows again. The first incomplete chunk is upserted normally.
        if (shouldPersistParsedImportRow(currentChunkNumber, verifiedChunks, finalizingCsv)) {
          // The final unterminated CSV row may not have been staged if a prior run stopped
          // after the final chunk checkpoint but before EOF finalization; upsert it safely.
          batch.push({ rowNumber: parsed.row_number, data: parsed.data, status: parsed.status, errors: parsed.errors });
          if (batch.length >= PROCESSING_CHUNK_ROWS) await flushBatch();
        }
        if (dataRows % 100 === 0) setProcessed(dataRows);
        setStage("validating");
      };

      let processedBytes = 0;
      let xlsxWorksheetName: string | null = null;
      let xlsxWorksheetNames: string[] = [];
      if (extension === "csv") {
        const totalChunks = Math.ceil(file.size / UPLOAD_CHUNK_BYTES);
        for (let chunkNumber = 0; chunkNumber < totalChunks; chunkNumber += 1) {
          while (pausedRef.current && !cancelRef.current) await delay(180);
          if (cancelRef.current) break;
          currentChunkNumber = chunkNumber;
          const byteOffset = chunkNumber * UPLOAD_CHUNK_BYTES;
          const bytes = new Uint8Array(await file.slice(byteOffset, Math.min(file.size, byteOffset + UPLOAD_CHUNK_BYTES)).arrayBuffer());
          const chunkHash = new IncrementalSha256().update(bytes).digestHex();
          const contentBytes = byteOffset === 0 ? bytes.subarray(csvDialect?.bomBytes ?? 0) : bytes;
          await parser.push(decoder.decode(contentBytes, { stream: byteOffset + bytes.length < file.size }), consumeRow, false);
          await flushBatch();
          // A cancellation during row parsing must not certify a partially processed chunk.
          // Its rows are upserted by row number on retry, so leaving the chunk unverified is safe.
          if (cancelRef.current) break;
          if (verifiedChunks.has(chunkNumber)) {
            const checkpoint = uploadManifest[chunkNumber];
            if (!checkpoint || checkpoint.chunk_hash !== chunkHash) {
              throw new Error("بصمة الشريحة " + (chunkNumber + 1) + " تختلف عن نقطة الاستئناف المحفوظة؛ لم يتم تجاوزها.");
            }
          } else {
            await recordImportUploadChunk({
              sessionId: uploadSession.id,
              chunkNumber,
              byteOffset,
              byteSize: bytes.byteLength,
              chunkHash,
            });
          }
          processedBytes += bytes.byteLength;
          setProcessed(dataRows);
          setStage("normalizing");
          setProgress(Math.min(82, 10 + Math.round((processedBytes / Math.max(file.size, 1)) * 72)));
        }
      } else {
        // XLSX row provenance is inside compressed ZIP members, not raw-file byte chunks.
        // A failed run with recorded byte checkpoints is therefore fail-closed above. Fresh or
        // uncheckpointed runs parse once, persist idempotently, then record the raw-byte manifest.
        setStage("reading");
        setProgress(18);
        let worksheetRows = 0;
        const workbook = await parseXlsxFirstWorksheet(file, async (values) => {
          while (pausedRef.current && !cancelRef.current) await delay(180);
          if (cancelRef.current) return;
          currentChunkNumber = -1;
          await consumeRow(values);
          worksheetRows += 1;
          if (worksheetRows % 100 === 0) {
            setProcessed(dataRows);
            setProgress(Math.min(70, 18 + Math.round((worksheetRows / (MAX_IMPORT_ROWS + 1)) * 52)));
          }
        }, {
          preferredWorksheetNames: selectedWorksheetName ? [selectedWorksheetName] : undefined,
        });
        xlsxWorksheetName = workbook.worksheetName;
        xlsxWorksheetNames = workbook.worksheetNames;
        if (cancelRef.current) {
          setProcessed(dataRows);
        } else {
          await flushBatch();
          if (!headers) throw new Error("ورقة XLSX لا تحتوي على صف عناوين صالح.");
          setStage("normalizing");
          setProgress(72);
          const totalChunks = Math.ceil(file.size / UPLOAD_CHUNK_BYTES);
          for (let chunkNumber = 0; chunkNumber < totalChunks; chunkNumber += 1) {
            while (pausedRef.current && !cancelRef.current) await delay(180);
            if (cancelRef.current) break;
            const byteOffset = chunkNumber * UPLOAD_CHUNK_BYTES;
            const bytes = new Uint8Array(await file.slice(byteOffset, Math.min(file.size, byteOffset + UPLOAD_CHUNK_BYTES)).arrayBuffer());
            const chunkHash = new IncrementalSha256().update(bytes).digestHex();
            await recordImportUploadChunk({
              sessionId: uploadSession.id,
              chunkNumber,
              byteOffset,
              byteSize: bytes.byteLength,
              chunkHash,
            });
            processedBytes += bytes.byteLength;
            setProgress(Math.min(82, 72 + Math.round((processedBytes / Math.max(file.size, 1)) * 10)));
          }
        }
      }

      if (cancelRef.current) {
        if (uploadSession) {
          try { await cancelImportUploadSession(uploadSession.id); } catch { /* cancellation of the job remains recorded below */ }
        }
        await updateImportJob(job.id, {
          status: "cancelled",
          error_summary: { code: "CANCELLED_BY_USER", message: "ألغى المستخدم الدفعة؛ لم يتم إنشاء Snapshot.", no_raw_file_retained: true },
        });
        await refetch();
        setStage(null);
        setStatusMessage("ألغيت الدفعة. لم تُحفظ بيانات الملف الخام.");
        return false;
      }

      if (extension === "csv") {
        finalizingCsv = true;
        await parser.push(decoder.decode(), consumeRow, true);
        await flushBatch();
        if (!headers) throw new Error("تعذر اكتشاف صف عناوين صالح في CSV.");
      } else if (!headers) {
        throw new Error("ورقة XLSX لا تحتوي على صف عناوين صالح.");
      }
      setStage("deduplicating");
      setProgress(86);
      await updateImportJob(job.id, {
        total_rows: dataRows,
        processed_rows: dataRows,
        error_summary: {
          no_raw_file_retained: true,
          source_file_hash: fileHash,
          profile_id: selectedProfile,
          profile_version: profile?.version ?? null,
          processing_config_fingerprint: processingConfigFingerprint,
          is_full_dataset: profile?.is_full_dataset === true,
          period_key: selectedPeriod,
          source_system: selectedSource,
          external_source_reference: selectedExternalSourceReference,
          parser: extension === "xlsx" ? "xlsx-selected-worksheet"
            : sourceExtension === "tsv" ? "streaming-tsv"
              : sourceExtension === "txt" ? "streaming-delimited-text" : "streaming-csv",
          source_file_extension: sourceExtension,
          worksheet_name: xlsxWorksheetName,
          worksheet_names: xlsxWorksheetNames,
          source_headers: sourceHeaders ?? [],
          column_mapping: headers ?? [],
          processing_chunk_rows: PROCESSING_CHUNK_ROWS,
          upload_chunk_bytes: UPLOAD_CHUNK_BYTES,
        },
      });
      setStage("merging");
      const result = await finalizeImportJob(job.id, action);
      setStage("analytics");
      setProgress(96);
      setQualityPreview((quality as DataQualityAccumulator | null)?.result() ?? null);
      setProgress(100);
      setStage("complete");
      if (result.status === "manual_review") {
        setStatusMessage("تحتاج الدفعة إلى مراجعة بشرية قبل اعتماد Snapshot. الجودة " + result.data_quality_score + "/100.");
      } else if (result.status === "rejected") {
        setStatusMessage("رُفضت الدفعة وفق نتيجة الجودة " + result.data_quality_score + "/100؛ لم تُنشأ لقطة معتمدة.");
      } else {
        setStatusMessage("انتهت المعالجة: " + result.status + " • DQS " + result.data_quality_score + "/100 • Snapshot " + (result.snapshot_id ?? "غير منشأ"));
      }
      await refetch();
      onNotice(result.status === "completed" ? "اكتمل الاستيراد بجودة " + result.data_quality_score + "/100" : "انتهت الدفعة بالحالة: " + result.status);
      if ((selectedImportKind === "inventory" || selectedImportKind === "product_units") &&
          !isOnyxSnapshotReadyForApplication(selectedImportKind, result.status, result.snapshot_id)) {
        setStatusMessage(selectedImportKind === "inventory"
          ? "لم تُنشأ لقطة StockBalances جاهزة للمصالحة؛ نتيجة الجودة " + result.data_quality_score +
            "/100 والحالة " + result.status + ". صحح الصفوف المرفوضة أو أكمل المراجعة ثم أعد المعالجة؛ لم تتغير أرصدة المخازن."
          : "لم تُنشأ لقطة ProductUnits جاهزة للاعتماد؛ نتيجة الجودة " + result.data_quality_score +
            "/100 والحالة " + result.status + ". صحح الصفوف المرفوضة أو أكمل المراجعة ثم أعد المعالجة؛ لم تتغير تحويلات الوحدات.");
        return false;
      }
      return result.status === "completed" || result.status === "completed_with_warnings" || result.status === "manual_review";
    } catch (cause) {
      await handleImportFailure(
        cause,
        job,
        processingConfigFingerprint,
        checkpointFingerprintPersisted,
      );
      return false;
    } finally {
      runningRef.current = false;
      pausedRef.current = false;
      setPaused(false);
    }
  }

  async function processWorkbookSheets(
    file: File,
    fileHash: string,
    worksheets: ImportWorkbookSheet[],
    unsupportedWorksheetNames: string[],
  ): Promise<void> {
    if (worksheets.length === 0) return;
    for (let index = 0; index < worksheets.length; index += 1) {
      const worksheet = worksheets[index];
      const selectedProfileForFile = worksheet.applicationKind === "suppliers"
        ? await ensureSupplierImportProfile()
        : worksheet.applicationKind === "customers"
          ? await ensureCustomerImportProfile()
        : worksheet.applicationKind === "inventory"
          ? await ensureOnyxStockBalanceImportProfile()
          : worksheet.applicationKind === "product_units"
            ? await ensureOnyxProductUnitImportProfile()
            : activeProfileId;
      const duplicate = await findImportDuplicate(fileHash, selectedProfileForFile, periodKey.trim() || null) as DuplicateResult;
      if (duplicate.duplicate) {
        setDuplicatePrompt({
          file, fileHash, profileId: selectedProfileForFile, periodKey: periodKey.trim() || null,
          sourceSystem, externalSourceReference: sourceSystem === "manual" ? null : externalSourceReference.trim() || null,
          duplicate, applicationKind: worksheet.applicationKind, worksheetName: worksheet.worksheetName,
          columnMapping: null, remainingWorksheets: worksheets.slice(index + 1), unsupportedWorksheetNames,
          worksheetCollisionSafeMode: isWorkbookDuplicateAmbiguous(worksheets.length),
        });
        setStage(null);
        setStatusMessage("توقف المصنف عند ورقة " + worksheet.worksheetName + " لاكتشاف نسخة سابقة؛ لم تُستكمل الأوراق التالية قبل قرارك.");
        return;
      }
      const processed = await processFile(
        file, fileHash, "new_version", undefined, selectedProfileForFile, periodKey.trim() || null,
        sourceSystem, sourceSystem === "manual" ? null : externalSourceReference.trim() || null,
        worksheet.applicationKind, worksheet.worksheetName,
      );
      if (!processed) {
        setStatusMessage("توقف المصنف عند ورقة " + worksheet.worksheetName + " بسبب فشل المعالجة أو رفض الجودة. لم نتابع الأوراق التالية حتى لا تختلط النتائج.");
        return;
      }
    }
    const importedNames = worksheets.map((sheet) => sheet.worksheetName);
    const inventoryIncluded = worksheets.some((sheet) => sheet.applicationKind === "inventory");
    const productUnitsIncluded = worksheets.some((sheet) => sheet.applicationKind === "product_units");
    const unsupportedText = unsupportedWorksheetNames.length
      ? " الأوراق التي لم تُرحّل لعدم وجود مسار اعتماد مطابق: " + unsupportedWorksheetNames.join("، ") + "."
      : " لم توجد أوراق إضافية خارج مسارات الاستيراد المدعومة.";
    setStage("complete");
    setStatusMessage("اكتملت معالجة أوراق المصنف: " + importedNames.join("، ") + "." + unsupportedText +
      (inventoryIncluded ? " لقطة StockBalances جاهزة لمعاينة كل مخزن واعتماد تسويته من مركز لقطات أونكس." : "") +
      (productUnitsIncluded ? " وحدات ProductUnits جاهزة للمعاينة والاعتماد بعد اعتماد لقطة الأصناف أولًا." : "") +
      " لا تُعدّل الأرصدة أو التحويلات عند رفع الملف؛ كل نوع ينتظر أمر اعتماده الخاص.");
  }

  async function selectImportWorksheet(worksheetName: string) {
    const current = mappingDraft;
    if (!current || current.extension !== "xlsx" || mappingBusy) return;
    let queue = workbookQueue;
    if (queue?.fileHash === current.fileHash && current.worksheetName) {
      queue = updateImportWorkbookQueueSheet(queue, current.worksheetName, {
        mapping: {
          applicationKind: current.applicationKind,
          columnMapping: current.columnMapping,
          kindConfirmed: current.kindConfirmed,
        },
        sampleRowCount: current.sampleRows.length,
      });
      setWorkbookQueue(queue);
    }
    const targetSheet = queue?.sheets.find((sheet) => sheet.worksheetName === worksheetName);
    if (targetSheet && (targetSheet.status === "processed" || targetSheet.status === "skipped")) {
      setMappingError("تم اتخاذ قرار سابق لهذه الورقة (" + targetSheet.status + ")؛ لا نعيد معالجتها ضمن نفس قائمة المصنف.");
      return;
    }
    setMappingBusy(true);
    setMappingError("");
    try {
      const preview = await readImportFilePreview(current.file, "xlsx", worksheetName);
      const detection = detectImportDatasetKind(preview.headers, synonymMap);
      const supported = ["products", "customers", "suppliers", "inventory", "product_units"].includes(detection.kind);
      const nextKind = targetSheet?.mapping?.applicationKind ??
        (supported ? detection.kind as MappedImportKind : current.applicationKind);
      const savedMapping = targetSheet?.mapping?.columnMapping;
      const nextMapping = savedMapping?.length === preview.headers.length
        ? [...savedMapping]
        : suggestImportColumnMapping(preview.headers, nextKind, synonymMap);
      if (queue && targetSheet) {
        queue = updateImportWorkbookQueueSheet(queue, worksheetName, {
          sampleRowCount: preview.sampleRows.length,
          mapping: {
            applicationKind: nextKind,
            columnMapping: nextMapping,
            kindConfirmed: targetSheet.mapping?.kindConfirmed ?? supported,
          },
        });
        setWorkbookQueue(queue);
      }
      setMappingDraft({
        ...current,
        headers: preview.headers,
        sampleRows: preview.sampleRows,
        worksheetName: preview.worksheetName,
        detectedKind: detection.kind,
        applicationKind: nextKind,
        columnMapping: nextMapping,
        kindConfirmed: targetSheet?.mapping?.kindConfirmed ?? supported,
        step: "mapping",
      });
    } catch (cause) {
      setMappingError(cause instanceof Error ? cause.message : "تعذرت قراءة الورقة المختارة.");
    } finally {
      setMappingBusy(false);
    }
  }

  function skipCurrentWorkbookSheet() {
    const draft = mappingDraft;
    if (!draft || draft.extension !== "xlsx" || !draft.worksheetName ||
        !workbookQueue || workbookQueue.fileHash !== draft.fileHash) return;
    const nextQueue = updateImportWorkbookQueueSheet(workbookQueue, draft.worksheetName, {
      status: "skipped",
      mapping: {
        applicationKind: draft.applicationKind,
        columnMapping: draft.columnMapping,
        kindConfirmed: draft.kindConfirmed,
      },
      sampleRowCount: draft.sampleRows.length,
    });
    setWorkbookQueue(nextQueue);
    setMappingDraft(null);
    setMappingError("");
    const summary = summarizeImportWorkbookQueue(nextQueue);
    setStatusMessage("تجاوزت الورقة " + draft.worksheetName + " بقرارك دون معالجتها. الأوراق التي ما زالت بانتظار المعاينة أو القرار: " +
      (summary.reviewableSheetNames.join("، ") || "لا توجد") +
      ". أعد اختيار المصنف نفسه لمتابعة الورقة التالية؛ لن تُعتمد أي ورقة تلقائيًا.");
  }

  function changeMappedImportKind(kind: MappedImportKind) {
    const current = mappingDraft;
    if (!current) return;
    const columnMapping = suggestImportColumnMapping(current.headers, kind, synonymMap);
    setMappingDraft({ ...current, applicationKind: kind, columnMapping, kindConfirmed: true, step: "mapping" });
    if (current.extension === "xlsx" && current.worksheetName) {
      setWorkbookQueue((queue) => queue && queue.fileHash === current.fileHash
        ? updateImportWorkbookQueueSheet(queue, current.worksheetName!, {
            mapping: { applicationKind: kind, columnMapping, kindConfirmed: true },
          })
        : queue);
    }
    setMappingError("");
  }

  function changeMappedColumn(index: number, target: string) {
    const current = mappingDraft;
    if (!current) return;
    const previousTarget = current.columnMapping[index] ?? "";
    const sourceHeader = current.headers[index] ?? "";
    const columnMapping = [...current.columnMapping];
    columnMapping[index] = target;
    setMappingDraft({ ...current, columnMapping, step: "mapping" });
    if (current.extension === "xlsx" && current.worksheetName) {
      setWorkbookQueue((queue) => queue && queue.fileHash === current.fileHash
        ? updateImportWorkbookQueueSheet(queue, current.worksheetName!, {
            mapping: {
              applicationKind: current.applicationKind,
              columnMapping,
              kindConfirmed: current.kindConfirmed,
            },
          })
        : queue);
    }
    setMappingError("");
    if (target && target !== previousTarget && sourceHeader.trim() && canRollbackImport) {
      const locale = /^[\x00-\x7f]+$/.test(sourceHeader) ? "en" : "ar";
      void saveCentralSynonym({ sourceHeader, canonicalField: target, profileId: null, locale })
        .then(() => {
          void refetchSynonyms();
          setStatusMessage("تم حفظ ربط «" + sourceHeader + "» بالحقل «" +
            (IMPORT_FIELD_LABELS[target] ?? target) + "» في قاموس المرادفات للمؤسسة لاستخدامه لاحقًا.");
        })
        .catch((cause) => {
          setMappingError("تم تطبيق الربط في الملف الحالي، لكن تعذر حفظه في قاموس المرادفات: " +
            (cause instanceof Error ? cause.message : "خطأ غير معروف") + ".");
        });
    }
  }

  function advanceMappedImportToReview() {
    if (!mappingDraft) return;
    if (mappingDraft.applicationKind === "suppliers" && !isOnyxSnapshotApplicationEnabled("suppliers")) {
      setMappingError(getOnyxSnapshotApplicationBlockedMessage("suppliers") ?? "تفعيل قاعدة الموردين مطلوب قبل التشغيل.");
      return;
    }
    if (UNSUPPORTED_IMPORT_DETECTIONS.has(mappingDraft.detectedKind)) {
      setMappingError("تم التعرف على الملف كـ" + IMPORT_DETECTION_LABELS[mappingDraft.detectedKind] + "، لكن لا يوجد حتى الآن مسار اعتماد خادمي آمن لهذا النوع. أوقفنا المتابعة بدل توجيهه خطأً إلى الأصناف.");
      return;
    }
    if (!mappingDraft.kindConfirmed) {
      setMappingError("لم يُحسم نوع الملف تلقائيًا. اختر نوع السجلات يدويًا من القائمة أولًا ثم راجع التعيين.");
      return;
    }
    const issues = validateImportColumnMapping(mappingDraft.headers, mappingDraft.columnMapping, mappingDraft.applicationKind);
    if (issues.length) {
      setMappingError(issues.join(" "));
      return;
    }
    if (mappingDraft.applicationKind !== "products" && !canRollbackImport) {
      setMappingError("هذا النوع من الاستيراد يتطلب صلاحية المدير أو مدير النظام.");
      return;
    }
    if (mappingDraft.extension === "xlsx" && mappingDraft.worksheetName) {
      setWorkbookQueue((queue) => queue && queue.fileHash === mappingDraft.fileHash
        ? updateImportWorkbookQueueSheet(queue, mappingDraft.worksheetName!, {
            mapping: {
              applicationKind: mappingDraft.applicationKind,
              columnMapping: mappingDraft.columnMapping,
              kindConfirmed: mappingDraft.kindConfirmed,
            },
            sampleRowCount: mappingDraft.sampleRows.length,
          })
        : queue);
    }
    setMappingError("");
    setMappingDraft({ ...mappingDraft, step: "review" });
  }

  async function startMappedImport() {
    const draft = mappingDraft;
    if (!draft || mappingBusy) return;
    if (draft.applicationKind === "suppliers" && !isOnyxSnapshotApplicationEnabled("suppliers")) {
      setMappingError(getOnyxSnapshotApplicationBlockedMessage("suppliers") ?? "تفعيل قاعدة الموردين مطلوب قبل التشغيل.");
      setMappingDraft({ ...draft, step: "mapping" });
      return;
    }
    if (UNSUPPORTED_IMPORT_DETECTIONS.has(draft.detectedKind) || !draft.kindConfirmed) {
      setMappingError(UNSUPPORTED_IMPORT_DETECTIONS.has(draft.detectedKind)
        ? "هذا نوع بيانات معروف لكنه لا يملك معاملة اعتماد خادمية في النظام حاليًا."
        : "يجب اختيار نوع السجلات يدويًا قبل تشغيل الاستيراد.");
      setMappingDraft({ ...draft, step: "mapping" });
      return;
    }
    const issues = validateImportColumnMapping(draft.headers, draft.columnMapping, draft.applicationKind);
    if (issues.length) {
      setMappingError(issues.join(" "));
      setMappingDraft({ ...draft, step: "mapping" });
      return;
    }
    if (draft.applicationKind !== "products" && !canRollbackImport) {
      setMappingError("هذا النوع من الاستيراد يتطلب صلاحية المدير أو مدير النظام.");
      return;
    }
    if (draft.extension === "xlsx" && draft.worksheetName) {
      setWorkbookQueue((queue) => queue && queue.fileHash === draft.fileHash
        ? updateImportWorkbookQueueSheet(queue, draft.worksheetName!, {
            mapping: {
              applicationKind: draft.applicationKind,
              columnMapping: draft.columnMapping,
              kindConfirmed: draft.kindConfirmed,
            },
            sampleRowCount: draft.sampleRows.length,
          })
        : queue);
    }
    setMappingBusy(true);
    setMappingError("");
    setErrorMessage("");
    setStage("detecting");
    setStatusMessage("تم تثبيت تعيين الورقة الحالية. سيُحفظ لكل ورقة قرار وربط مستقل، ولن تُعالج بقية الأوراق تلقائيًا.");
    try {
      const selectedProfileForFile = draft.applicationKind === "suppliers"
        ? await ensureSupplierImportProfile()
        : draft.applicationKind === "customers"
          ? await ensureCustomerImportProfile()
        : draft.applicationKind === "inventory"
          ? await ensureOnyxStockBalanceImportProfile()
          : draft.applicationKind === "product_units"
            ? await ensureOnyxProductUnitImportProfile()
            : activeProfileId;
      const duplicate = await findImportDuplicate(draft.fileHash, selectedProfileForFile, periodKey.trim() || null) as DuplicateResult;
      if (duplicate.duplicate) {
        setDuplicatePrompt({
          file: draft.file,
          fileHash: draft.fileHash,
          profileId: selectedProfileForFile,
          periodKey: periodKey.trim() || null,
          sourceSystem,
          externalSourceReference: sourceSystem === "manual" ? null : externalSourceReference.trim() || null,
          duplicate,
          applicationKind: draft.applicationKind,
          worksheetName: draft.worksheetName,
          columnMapping: [...draft.columnMapping],
          remainingWorksheets: [],
          unsupportedWorksheetNames: [],
          worksheetCollisionSafeMode: draft.extension === "xlsx" && isWorkbookDuplicateAmbiguous(draft.worksheets.length),
        });
        setMappingDraft(null);
        setStage(null);
        setStatusMessage("وجد المحرك دفعة أو لقطة سابقة ببصمة الملف نفسها. اختر الإجراء، وسيُحفظ تعيين الأعمدة مع القرار.");
        return;
      }
      setMappingDraft(null);
      const staged = await processFile(
        draft.file,
        draft.fileHash,
        "new_version",
        undefined,
        selectedProfileForFile,
        periodKey.trim() || null,
        sourceSystem,
        sourceSystem === "manual" ? null : externalSourceReference.trim() || null,
        draft.applicationKind,
        draft.worksheetName,
        [...draft.columnMapping],
      );
      if (staged && draft.extension === "xlsx" && draft.worksheetName) {
        const nextQueue = workbookQueue?.fileHash === draft.fileHash
          ? updateImportWorkbookQueueSheet(workbookQueue, draft.worksheetName, { status: "processed" })
          : null;
        if (nextQueue) {
          setWorkbookQueue(nextQueue);
          const summary = summarizeImportWorkbookQueue(nextQueue);
          setStatusMessage("تم تجهيز ورقة " + draft.worksheetName + ". الأوراق المنجزة " +
            summary.processed + "، المعلقة " + summary.pending + "، المتجاوزة " + summary.skipped +
            "، والمحظورة " + summary.blocked + ". للمعاينة أو القرار: " +
            (summary.reviewableSheetNames.join("، ") || "لا توجد") +
            ". أعد اختيار المصنف نفسه لمتابعة ورقة أخرى؛ لا يحدث استيراد متعدد الأوراق تلقائيًا.");
        }
      } else if (!staged) {
        // Keep the user's column map visible for correction or a deliberate retry.
        setMappingDraft(draft);
      }
    } catch (cause) {
      setStage(null);
      setErrorMessage(cause instanceof Error ? cause.message : "تعذر بدء استيراد الملف بعد مراجعة التعيين.");
      setMappingDraft(draft);
    } finally {
      setMappingBusy(false);
    }
  }

  async function handleFile(event: ChangeEvent<HTMLInputElement>) {
    const files = Array.from(event.target.files ?? []);
    event.target.value = "";
    if (files.length === 0 || runningRef.current || mappingBusy) return;
    if (sourceSystem !== "manual" && !externalSourceReference.trim()) {
      setErrorMessage("مرجع المصدر الخارجي/رقم الدفعة مطلوب عند الاستيراد من Onyx Pro أو ERP أو ملف مورد؛ لم يتم إنشاء دفعة.");
      return;
    }
    const batchErrors = validateImportFileBatch(files);
    if (batchErrors.length) {
      setErrorMessage(batchErrors.join(" "));
      return;
    }
    setSelectedImportFiles(files);
    setSelectedImportFileIndex(0);
    await prepareImportFile(files[0]);
  }

  async function loadNextSelectedImportFile() {
    if (runningRef.current || mappingBusy || mappingDraft || duplicatePrompt || errorMessage ||
        (stage !== null && stage !== "complete")) return;
    const nextAction = getImportFileBatchNextAction({
      fileCount: selectedImportFiles.length,
      currentIndex: selectedImportFileIndex,
      hasReviewableWorksheets: Boolean(
        workbookQueue && summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0,
      ),
      activeFileAvailable: Boolean(activeImportFile),
    });
    if (nextAction === "reselect-workbook") {
      setErrorMessage("تعذر استعادة الملف الحالي من الذاكرة. أعد اختيار المصنف نفسه لمتابعة أوراقه المعلقة.");
      return;
    }
    if (nextAction === "next-worksheet") {
      await prepareImportFile(activeImportFile!);
      return;
    }
    if (nextAction !== "next-file") return;
    const nextIndex = selectedImportFileIndex + 1;
    const nextFile = selectedImportFiles[nextIndex];
    if (!nextFile) return;
    setSelectedImportFileIndex(nextIndex);
    await prepareImportFile(nextFile);
  }

  async function skipFailedImportWorkItem() {
    const failure = failedImportWorkItem;
    if (!failure || !activeImportFile || runningRef.current || mappingBusy || mappingDraft || duplicatePrompt ||
        (stage !== null && stage !== "complete")) return;

    const hasReviewableWorksheets = Boolean(
      workbookQueue && summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0,
    );
    const skipAction = getImportFileBatchSkipAction({
      failureKind: failure.kind,
      fileCount: selectedImportFiles.length,
      currentIndex: selectedImportFileIndex,
      hasReviewableWorksheets,
      activeFileAvailable: Boolean(activeImportFile),
    });

    if (skipAction === "skip-worksheet") {
      const failedSheet = failure.worksheetName
        ? workbookQueue?.sheets.find((sheet) =>
            sheet.worksheetName === failure.worksheetName &&
            (sheet.status === "pending" || sheet.status === "blocked"))
        : undefined;
      if (!workbookQueue || !failedSheet) return;

      const nextQueue = updateImportWorkbookQueueSheet(workbookQueue, failedSheet.worksheetName, {
        status: "skipped",
      });
      setWorkbookQueue(nextQueue);
      setFailedImportWorkItem(null);
      setErrorMessage("");
      setMappingError("");
      setStage(null);
      setProgress(0);
      const summary = summarizeImportWorkbookQueue(nextQueue);
      setStatusMessage(
        "بقرارك: تم تجاوز الورقة المتعذرة " + failedSheet.worksheetName +
        " دون إنشاء دفعة أو اعتماد بياناتها. الأوراق المتبقية للمراجعة: " +
        (summary.reviewableSheetNames.join("، ") || "لا توجد") +
        ". يمكنك متابعة الورقة التالية أو إنهاء المصنف.",
      );
      return;
    }

    if (skipAction !== "skip-file") return;
    const skippedFileName = failure.fileName;
    const nextIndex = selectedImportFileIndex + 1;
    const nextFile = selectedImportFiles[nextIndex];

    setFailedImportWorkItem(null);
    setErrorMessage("");
    setMappingError("");
    setMappingDraft(null);
    setWorkbookQueue(null);
    setHiddenWorksheetNames([]);

    if (nextFile) {
      setSelectedImportFileIndex(nextIndex);
      await prepareImportFile(nextFile);
      setStatusMessage("بقرارك: تم تجاوز الملف " + skippedFileName +
        " دون إنشاء دفعة له. انتقلت القائمة إلى الملف التالي؛ راجع معاينته قبل المتابعة.");
      return;
    }

    setSelectedImportFiles([]);
    setSelectedImportFileIndex(0);
    setActiveImportFile(null);
    setStatusMessage("بقرارك: تم تجاوز الملف " + skippedFileName +
      " دون إنشاء دفعة له. انتهت قائمة الملفات؛ لم تتأثر الملفات التي عولجت سابقًا.");
  }

  function cancelRemainingSelectedImportFiles() {
    if (runningRef.current || mappingBusy || mappingDraft || duplicatePrompt ||
        (stage !== null && stage !== "complete")) return;
    if (workbookQueue && summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0) {
      setStatusMessage("لا يمكن إغلاق قائمة الملفات مع وجود أوراق غير محسومة. أكملها أو تجاوزها صراحةً أولًا.");
      return;
    }
    const remaining = Math.max(0, selectedImportFiles.length - selectedImportFileIndex - 1);
    setSelectedImportFiles([]);
    setSelectedImportFileIndex(0);
    setStatusMessage(remaining
      ? "أُلغيت " + remaining + " ملفات لم تبدأ بعد. لا يتغير سجل أي ملف سبق استيراده."
      : "أُغلقت قائمة الملفات؛ لم تُحذف أي دفعة أو لقطة سابقة.");
  }

  async function prepareImportFile(file: File) {
    if (runningRef.current || mappingBusy) return;
    setFailedImportWorkItem(null);
    setActiveImportFile(file);
    setHiddenWorksheetNames([]);
    if (file.size === 0) { setErrorMessage("الملف فارغ. اختر ملفًا يحتوي على بيانات."); return; }
    if (file.size > MAX_IMPORT_FILE_BYTES) {
      setErrorMessage("حجم الملف يتجاوز الحد المسموح 100MB.");
      return;
    }
    if (sourceSystem !== "manual" && !externalSourceReference.trim()) {
      setErrorMessage("مرجع المصدر الخارجي/رقم الدفعة مطلوب عند الاستيراد من Onyx Pro أو ERP أو ملف مورد؛ لم يتم إنشاء دفعة.");
      return;
    }
    const sourceExtension = file.name.split(".").pop()?.toLocaleLowerCase("en") ?? "";
    if (sourceExtension !== "csv" && sourceExtension !== "tsv" && sourceExtension !== "txt" && sourceExtension !== "xlsx" && sourceExtension !== "xlsm") {
      setErrorMessage("القراءة البنيوية المدعومة حاليًا هي CSV وTSV وTXT المفصول وXLSX. صيغة XLS الثنائية وJSON وPDF والصور لا تُقرأ كجداول في هذا المسار؛ لا يتم تشغيل وحدات ماكرو XLSM.");
      return;
    }
    const extension: "csv" | "xlsx" = (sourceExtension === "xlsx" || sourceExtension === "xlsm") ? "xlsx" : "csv";
    setErrorMessage("");
    setMappingError("");
    setMappingDraft(null);
    setStatusMessage("");
    setStage("reading");
    setProgress(0);
    setMappingBusy(true);
    let preparingWorksheetName: string | null = null;
    try {
      const signaturePrefix = new Uint8Array(await file.slice(0, 8).arrayBuffer());
      assertImportFileSignature(extension, signaturePrefix);
      const fileHash = await hashFileSha256(file, (bytes) => {
        setProgress(Math.round((bytes / Math.max(file.size, 1)) * 10));
      });
      setStage("detecting");
      let worksheets: ImportWizardSheet[] = [];
      let hiddenSheetNames: string[] = [];
      let preview: Awaited<ReturnType<typeof readImportFilePreview>>;
      let selectedQueueSheet: ReturnType<typeof getNextReviewableImportWorkbookSheet> = null;
      let nextQueue: ImportWorkbookQueue | null = null;
      if (extension === "xlsx") {
        const workbookSheets = await readImportWorkbookSheets(file);
        hiddenSheetNames = workbookSheets.hiddenWorksheetNames;
        setHiddenWorksheetNames(hiddenSheetNames);
        worksheets = workbookSheets.sheets.map((sheet) => ({
          worksheetName: sheet.worksheetName,
          headers: sheet.headers,
          detectedKind: detectImportDatasetKind(sheet.headers, synonymMap).kind,
        }));
        nextQueue = createOrResumeImportWorkbookQueue(
          workbookQueue,
          fileHash,
          file.name,
          worksheets.map((sheet) => ({
            worksheetName: sheet.worksheetName,
            detectedKind: sheet.detectedKind,
            headerCount: sheet.headers.length,
          })),
        );
        setWorkbookQueue(nextQueue);
        selectedQueueSheet = getNextReviewableImportWorkbookSheet(nextQueue);
        preparingWorksheetName = selectedQueueSheet?.worksheetName ?? null;
        if (!selectedQueueSheet) {
          setStage(null);
          const summary = summarizeImportWorkbookQueue(nextQueue);
          setStatusMessage("لا توجد أوراق معلقة قابلة للمعالجة. المنجزة " + summary.processed +
            "، المتجاوزة " + summary.skipped + "، والمحظورة " + summary.blocked +
            ". لم تُنشأ دفعة أخرى ولم تُكرر أي ورقة.");
          return;
        }
        const selectedSheet = worksheets.find((sheet) => sheet.worksheetName === selectedQueueSheet?.worksheetName);
        if (!selectedSheet) throw new Error("تعذر العثور على الورقة التالية في المصنف.");
        preview = await readImportFilePreview(file, "xlsx", selectedSheet.worksheetName);
      } else {
        setWorkbookQueue(null);
        preview = await readImportFilePreview(file, "csv");
      }
      const detectedKind = detectImportDatasetKind(preview.headers, synonymMap).kind;
      const supported = ["products", "customers", "suppliers", "inventory", "product_units"].includes(detectedKind);
      const selectedKind = selectedQueueSheet?.mapping?.applicationKind ??
        resolveImportApplicationKind(
          detectedKind,
          extension === "xlsx" && worksheets.length > 1 ? null : applicationKindOverride,
          extension === "xlsx" && worksheets.length > 1 ? "products" : applicationKind,
          extension === "xlsx" ? worksheets.length : 1,
        );
      const savedMapping = selectedQueueSheet?.mapping?.columnMapping;
      const selectedColumnMapping = savedMapping?.length === preview.headers.length
        ? [...savedMapping]
        : suggestImportColumnMapping(preview.headers, selectedKind, synonymMap);
      if (nextQueue && selectedQueueSheet) {
        nextQueue = updateImportWorkbookQueueSheet(nextQueue, selectedQueueSheet.worksheetName, {
          sampleRowCount: preview.sampleRows.length,
          mapping: {
            applicationKind: selectedKind,
            columnMapping: selectedColumnMapping,
            kindConfirmed: selectedQueueSheet.mapping?.kindConfirmed ?? supported,
          },
        });
        setWorkbookQueue(nextQueue);
      }
      setMappingDraft({
        file,
        fileHash,
        extension,
        headers: preview.headers,
        sampleRows: preview.sampleRows,
        worksheetName: preview.worksheetName,
        worksheets,
        detectedKind,
        applicationKind: selectedKind,
        columnMapping: selectedColumnMapping,
        kindConfirmed: selectedQueueSheet?.mapping?.kindConfirmed ??
          (supported || Boolean(
            applicationKindOverride &&
            detectedKind === "unknown" &&
            (extension !== "xlsx" || worksheets.length <= 1),
          )),
        step: "mapping",
      });
      setStage(null);
      setProgress(0);
      setProcessed(0);
      setStatusMessage(
        "اكتملت قراءة بنية الملف. اكتشف النظام النوع: " + detectedKind +
        ". راجع كل عمود وعدّل التعيين قبل الانتقال؛ لم تُنشأ دفعة ولم تتغير بيانات الكتالوج أو المخزون." +
        (hiddenSheetNames.length
          ? " تنبيه: لم تُقرأ الأوراق المخفية التالية: " + hiddenSheetNames.join("، ") +
            ". أظهرها في Excel وأعد اختيار الملف إن كانت تحتوي بيانات مطلوبة؛ لا تُستورد الأوراق المخفية تلقائيًا."
          : "")
      );
    } catch (cause) {
      setStage(null);
      setFailedImportWorkItem({
        kind: preparingWorksheetName ? "worksheet" : "file",
        fileName: file.name,
        worksheetName: preparingWorksheetName,
      });
      setErrorMessage(cause instanceof Error ? cause.message : "تعذرت قراءة الملف وبناء معاينة الأعمدة.");
    } finally {
      setMappingBusy(false);
    }
  }

  async function resolveDuplicate(action: DuplicateAction) {
    if (!duplicatePrompt) return;
    const pending = duplicatePrompt;
    if (pending.worksheetCollisionSafeMode && !["ignore", "new_version"].includes(action)) {
      setErrorMessage("فحص التكرار الحالي يعتمد بصمة ملف Excel الكامل ولا يميز الورقة الحالية عن بقية الأوراق. أوقفنا الاستبدال والدمج والاستئناف في هذا المصنف لمنع تعديل لقطة ورقة أخرى؛ اختر إنشاء نسخة جديدة أو تجاهل الورقة.");
      return;
    }
    setDuplicatePrompt(null);
    if (action === "ignore") {
      if (workbookQueue?.fileHash === pending.fileHash && pending.worksheetName) {
        const nextQueue = updateImportWorkbookQueueSheet(workbookQueue, pending.worksheetName, { status: "skipped" });
        setWorkbookQueue(nextQueue);
        const summary = summarizeImportWorkbookQueue(nextQueue);
        setStatusMessage("تم تجاوز الورقة " + pending.worksheetName + " دون تعديل النسخة السابقة. الأوراق التي ما زالت بانتظار المعاينة أو القرار: " +
          (summary.reviewableSheetNames.join("، ") || "لا توجد") + ". أعد اختيار المصنف نفسه لمتابعة القائمة.");
      } else {
        setStatusMessage("تم تجاوز ورقة " + (pending.worksheetName ?? "CSV") + " دون تعديل النسخة السابقة.");
        await processWorkbookSheets(pending.file, pending.fileHash, pending.remainingWorksheets, pending.unsupportedWorksheetNames);
      }
      return;
    }
    let processed = false;
    if (action === "resume") {
      const openJob = pending.duplicate.jobs.find((item) =>
        ["staging", "uploading", "failed"].includes(item.status) && Boolean(item.upload_session_id),
      );
      if (!openJob) {
        setErrorMessage("لا توجد دفعة غير مكتملة قابلة للاستئناف لهذا الملف.");
        return;
      }
      processed = await processFile(
        pending.file, pending.fileHash, "new_version", openJob, pending.profileId, pending.periodKey,
        openJob.source_system ?? pending.sourceSystem,
        openJob.external_source_reference ?? pending.externalSourceReference,
        pending.applicationKind, pending.worksheetName, pending.columnMapping ?? undefined,
      );
    } else {
      processed = await processFile(
        pending.file, pending.fileHash, action, undefined, pending.profileId, pending.periodKey,
        pending.sourceSystem, pending.externalSourceReference, pending.applicationKind, pending.worksheetName,
        pending.columnMapping ?? undefined,
      );
    }
    if (processed) {
      if (workbookQueue?.fileHash === pending.fileHash && pending.worksheetName) {
        const nextQueue = updateImportWorkbookQueueSheet(workbookQueue, pending.worksheetName, { status: "processed" });
        setWorkbookQueue(nextQueue);
        const summary = summarizeImportWorkbookQueue(nextQueue);
        setStatusMessage("تم تجهيز الورقة " + pending.worksheetName + ". الأوراق التي ما زالت بانتظار المعاينة أو القرار: " +
          (summary.reviewableSheetNames.join("، ") || "لا توجد") + ". أعد اختيار المصنف نفسه لمواصلة المعالجة؛ كل ورقة مستقلة.");
      } else {
        await processWorkbookSheets(pending.file, pending.fileHash, pending.remainingWorksheets, pending.unsupportedWorksheetNames);
      }
    }
  }

  async function resumeFromHistory(event: ChangeEvent<HTMLInputElement>, job: ImportJob & { upload_session_id?: string | null }) {
    const file = event.target.files?.[0];
    event.target.value = "";
    if (!file || runningRef.current) return;
    if (file.size !== job.file_size) {
      setErrorMessage("حجم الملف لا يطابق الدفعة السابقة.");
      return;
    }
    try {
      const fileHash = await hashFileSha256(file);
      if (fileHash !== job.file_hash) {
        setErrorMessage("بصمة الملف لا تطابق الدفعة السابقة؛ اختر الملف الأصلي نفسه.");
        return;
      }
      await processFile(file, fileHash, "new_version", job, job.profile_id ?? activeProfileId, job.period_key ?? null,
        job.source_system ?? sourceSystem, job.external_source_reference ?? null);
    } catch (cause) {
      setErrorMessage(cause instanceof Error ? cause.message : "تعذر استئناف الدفعة.");
    }
  }

  async function rollbackJob(job: ImportJob) {
    if (!canRollbackImport || !["completed", "completed_with_warnings"].includes(job.status)) return;
    const reason = window.prompt("اكتب سبب التراجع عن أحدث لقطة لهذه الدفعة (3 إلى 1000 حرف):", "");
    if (reason === null) return;
    if (reason.trim().length < 3 || reason.trim().length > 1000) {
      setErrorMessage("سبب التراجع مطلوب ويجب أن يكون بين 3 و1000 حرف.");
      return;
    }
    if (!window.confirm("سيؤرشف النظام اللقطة الجاهزة الأحدث المرتبطة بهذه الدفعة فقط، مع الاحتفاظ بجميع الصفوف وسجل التدقيق. لا يمكن أرشفة لقطة أقدم إذا كانت هناك لقطة أحدث. هل تتابع؟")) return;
    setErrorMessage("");
    setStatusMessage("جارٍ التحقق من صلاحية التراجع وحالة أحدث لقطة على الخادم…");
    try {
      const result = await rollbackImportSnapshot(job.id, reason);
      await refetch();
      setStatusMessage(
        result.alreadyRolledBack
          ? "سبق تنفيذ التراجع عن هذه الدفعة؛ أكد الخادم بقاء اللقطة مؤرشفة والصفوف التاريخية محفوظة."
          : "تمت أرشفة اللقطة " + (result.snapshotVersion === null ? "" : "رقم " + formatNumber(result.snapshotVersion) + " ") +
            "وسُجل سبب التراجع وهوية المنفذ في سجل التدقيق. لم تُحذف صفوف اللقطة أو دفعة الاستيراد.",
      );
      onNotice(result.alreadyRolledBack ? "التراجع مسجل مسبقًا؛ لم تتكرر العملية." : "تم التراجع الآمن عن لقطة الاستيراد مع الاحتفاظ بالتاريخ.");
    } catch (cause) {
      const message = cause instanceof Error ? cause.message : "تعذر التراجع الآمن عن لقطة الاستيراد.";
      setErrorMessage(message);
      setStatusMessage("لم يتم تأكيد التراجع. بقيت الصفوف التاريخية محفوظة؛ راجع أحدث حالة على الخادم قبل إعادة المحاولة.");
    }
  }

  async function toggleSnapshotPreview(snapshot: OnyxSnapshotSummary) {
    if (!canRollbackImport || !snapshot.import_kind) return;
    if (snapshotPreview?.snapshotId === snapshot.id) {
      snapshotPreviewRequestId.current += 1;
      setSnapshotPreview(null);
      return;
    }

    const requestId = ++snapshotPreviewRequestId.current;
    setSnapshotPreview({
      snapshotId: snapshot.id,
      importKind: snapshot.import_kind,
      rows: [],
      loading: true,
      error: "",
      offset: 0,
      hasMore: false,
    });
    try {
      const fetched = await fetchOnyxSnapshotRows(snapshot.id, SNAPSHOT_PREVIEW_PAGE_SIZE + 1, 0);
      if (requestId !== snapshotPreviewRequestId.current) return;
      const rows = fetched.slice(0, SNAPSHOT_PREVIEW_PAGE_SIZE);
      setSnapshotPreview({
        snapshotId: snapshot.id,
        importKind: snapshot.import_kind,
        rows,
        loading: false,
        error: "",
        offset: rows.length,
        hasMore: fetched.length > SNAPSHOT_PREVIEW_PAGE_SIZE,
      });
    } catch (cause) {
      if (requestId !== snapshotPreviewRequestId.current) return;
      setSnapshotPreview({
        snapshotId: snapshot.id,
        importKind: snapshot.import_kind,
        rows: [],
        loading: false,
        error: cause instanceof Error ? cause.message : "تعذر تحميل معاينة صفوف اللقطة.",
        offset: 0,
        hasMore: false,
      });
    }
  }

  async function loadMoreSnapshotPreview() {
    const previous = snapshotPreview;
    if (!previous || previous.loading || !previous.hasMore) return;
    const requestId = ++snapshotPreviewRequestId.current;
    setSnapshotPreview({ ...previous, loading: true, error: "" });
    try {
      const fetched = await fetchOnyxSnapshotRows(
        previous.snapshotId,
        SNAPSHOT_PREVIEW_PAGE_SIZE + 1,
        previous.offset,
      );
      if (requestId !== snapshotPreviewRequestId.current) return;
      const nextRows = fetched.slice(0, SNAPSHOT_PREVIEW_PAGE_SIZE);
      setSnapshotPreview({
        ...previous,
        rows: [...previous.rows, ...nextRows],
        loading: false,
        error: "",
        offset: previous.offset + nextRows.length,
        hasMore: fetched.length > SNAPSHOT_PREVIEW_PAGE_SIZE,
      });
    } catch (cause) {
      if (requestId !== snapshotPreviewRequestId.current) return;
      setSnapshotPreview({
        ...previous,
        loading: false,
        error: cause instanceof Error ? cause.message : "تعذر تحميل صفحة المعاينة التالية.",
      });
    }
  }

  async function applyReadySnapshot(snapshot: OnyxSnapshotSummary) {
    if (!canRollbackImport || applicationBusyId) return;
    const importKind = snapshot.import_kind;
    if (!importKind) {
      setErrorMessage("تعذر إثبات نوع دفعة مصدر هذه اللقطة؛ لم يبدأ الاعتماد. أعد معالجة الملف من نوع السجلات الصحيح.");
      return;
    }
    if (!isOnyxSnapshotApplicationEnabled(importKind)) {
      setErrorMessage(
        getOnyxSnapshotApplicationBlockedMessage(importKind) ??
        PRODUCT_SNAPSHOT_APPLICATION_BLOCKED_MESSAGE,
      );
      return;
    }
    if (snapshot.data_quality_score < 75) {
      setErrorMessage("جودة اللقطة أقل من الحد الأدنى للاعتماد؛ أعد معالجة الملف بعد تصحيح الصفوف.");
      return;
    }
    if (importKind === "product_units") {
      if (!window.confirm(
        "اعتماد تحويلات وحدات الأصناف من " + (snapshot.source_file_name ?? snapshot.id) + "؟\\n\\n" +
        "يجب اعتماد ورقة Products أولاً حتى تكون أكواد الأصناف موجودة. سيضيف النظام الوحدات البديلة أو يحدّث معاملها مع الحفاظ على الوحدات السابقة. الوحدة الأساسية لا تُضاف كتحويل بديل. الأسعار والباركود وإعدادات البيع والشراء الواردة في هذه الورقة تبقى للمراجعة ولا تُعتمد هنا."
      )) return;
      setApplicationBusyId(snapshot.id);
      setErrorMessage("");
      try {
        const result = await applyOnyxProductUnitSnapshot(snapshot.id);
        const summary = "اكتمل اعتماد وحدات الأصناف: " + formatNumber(result.units_created) +
          " وحدة جديدة، " + formatNumber(result.units_updated) + " تحويل محدّث، " + formatNumber(result.units_unchanged) + " دون تغيير، " +
          formatNumber(result.base_unit_rows_skipped) + " صف وحدة أساسية مستبعد، و" +
          formatNumber(result.rejected) + " صف مرفوض. " +
          (result.metadata_rows_pending_review ? formatNumber(result.metadata_rows_pending_review) + " صفًا لديه أسعار/خصائص وحدة تنتظر مراجعة مستقلة." : "");
        setStatusMessage(summary);
        onNotice(summary);
        await refetchSnapshots();
      } catch (cause) {
        setErrorMessage(cause instanceof Error ? cause.message : "تعذر اعتماد تحويلات وحدات الأصناف.");
      } finally {
        setApplicationBusyId(null);
      }
      return;
    }
    const description = importKind === "products"
      ? "يُحدّث الصنف الموجود بكوده داخل المؤسسة مع المحافظة على شرائح الأسعار التي لم يرسلها المصدر. الصنف الجديد لا يُنشأ إلا إذا اكتملت شرائح التسعير المطلوبة، ويظل غير منشور حتى المراجعة. أرصدة المخزون لا تُرحّل من هذا المسار."
      : importKind === "suppliers"
        ? "يُحدّث المورد الموجود بكود المورد داخل المؤسسة، مع الحفاظ على الهاتف والبريد والعنوان والبيانات التي لم يرسلها المصدر. المورد الجديد يُنشأ غير نشط افتراضيًا حتى يراجعه المدير. كل تغيير يُسجل في سجل التدقيق."
        : "يُنشأ العملاء الجدد بحالة انتظار وبشريحة تجزئة افتراضية. لا تُستورد أرصدة أو حدود ائتمان أو صلاحيات أو شرائح تجارية معتمدة من ملف المصدر.";
    const kindLabel = importKind === "products" ? "أصناف" : importKind === "suppliers" ? "موردين" : "عملاء";
    if (!window.confirm(
      "اعتماد لقطة " + (snapshot.source_file_name ?? snapshot.id) + " كـ" + kindLabel + "؟\n\n" + description +
      "\n\nيمنع الخادم إعادة تطبيق اللقطة نفسها، ويثبت نوع ملف المصدر ومفتاح المحاولة. تُحتسب السجلات المنشأة والمحدّثة والمتجاوزة والمرفوضة بصورة مستقلة."
    )) return;

    setApplicationBusyId(snapshot.id);
    setErrorMessage("");
    setApplicationNotice(null);
    try {
      const result = await applyAdminImportSnapshot(snapshot.id, importKind);
      setApplicationNotice({ snapshotId: snapshot.id, importKind, result });
      const summary = "اكتمل الاعتماد: أُنشئ " + formatNumber(result.created) +
        "، حُدّث " + formatNumber(result.updated) +
        "، تكرر وتُجاوز " + formatNumber(result.skipped_duplicates) +
        "، مرفوض " + formatNumber(result.rejected) + ".";
      setStatusMessage(summary);
      onNotice(summary);
      await Promise.all([refetch(), refetchSnapshots()]);
    } catch (cause) {
      setErrorMessage(cause instanceof Error ? cause.message : "تعذر اعتماد لقطة الاستيراد.");
    } finally {
      setApplicationBusyId(null);
    }
  }

  async function toggleRowErrors(job: ImportJob) {
    const previous = rowErrorState;
    const requestId = ++rowErrorRequestId.current;
    if (previous?.jobId === job.id && !previous.loading) {
      setRowErrorState(null);
      return;
    }
    setRowErrorState({ jobId: job.id, rows: [], loading: true, error: "", offset: 0, hasMore: false });
    try {
      const rows = await fetchImportRowErrors(job.id, 100, 0);
      if (requestId === rowErrorRequestId.current) {
        setRowErrorState({ jobId: job.id, rows, loading: false, error: "", offset: rows.length, hasMore: rows.length === 100 });
      }
    } catch (cause) {
      if (requestId === rowErrorRequestId.current) {
        setRowErrorState({
          jobId: job.id, rows: [], loading: false,
          error: cause instanceof Error ? cause.message : "تعذر تحميل أسباب رفض الصفوف.",
          offset: 0, hasMore: false,
        });
      }
    }
  }

  async function loadMoreRowErrors(job: ImportJob) {
    const previous = rowErrorState;
    if (!previous || previous.jobId !== job.id || previous.loading || !previous.hasMore) return;
    const requestId = ++rowErrorRequestId.current;
    setRowErrorState({ ...previous, loading: true, error: "" });
    try {
      const nextRows = await fetchImportRowErrors(job.id, 100, previous.offset);
      if (requestId === rowErrorRequestId.current) {
        setRowErrorState({
          jobId: job.id,
          rows: [...previous.rows, ...nextRows],
          loading: false,
          error: "",
          offset: previous.offset + nextRows.length,
          hasMore: nextRows.length === 100,
        });
      }
    } catch (cause) {
      if (requestId === rowErrorRequestId.current) {
        setRowErrorState({
          ...previous, loading: false,
          error: cause instanceof Error ? cause.message : "تعذر تحميل صفحة أخطاء الصفوف التالية.",
        });
      }
    }
  }

  const failedImportSkipAction = getImportFileBatchSkipAction({
    failureKind: failedImportWorkItem?.kind ?? null,
    fileCount: selectedImportFiles.length,
    currentIndex: selectedImportFileIndex,
    hasReviewableWorksheets: Boolean(
      workbookQueue && summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0,
    ),
    activeFileAvailable: Boolean(activeImportFile),
  });

  const selectedImportBatchAction = getImportFileBatchNextAction({
    fileCount: selectedImportFiles.length,
    currentIndex: selectedImportFileIndex,
    hasReviewableWorksheets: Boolean(
      workbookQueue && summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0,
    ),
    activeFileAvailable: Boolean(activeImportFile),
  });

  const mappingCoverage = mappingDraft ? {
    linked: mappingDraft.columnMapping.filter((field) => Boolean(field)).length,
    ignored: mappingDraft.columnMapping.filter((field) => !field).length,
    percent: mappingDraft.headers.length
      ? Math.round(mappingDraft.columnMapping.filter((field) => Boolean(field)).length / mappingDraft.headers.length * 100)
      : 0,
  } : null;
  const qualityJobs = jobs.filter((job) => {
    const search = qualitySearch.trim().toLocaleLowerCase("ar");
    const searchMatch = !search || [job.file_name ?? "", job.source_system ?? "", job.external_source_reference ?? "", job.status].join(" ").toLocaleLowerCase("ar").includes(search);
    const statusMatch = qualityFilter === "all" || (qualityFilter === "completed" && ["completed", "completed_with_warnings"].includes(job.status)) || (qualityFilter === "review" && ["manual_review", "manual_mapping_required", "staging"].includes(job.status)) || (qualityFilter === "failed" && ["failed", "rejected", "cancelled", "rolled_back"].includes(job.status));
    return searchMatch && statusMatch;
  });

  return (
    <AdminPage eyebrow="البيانات والذكاء" title="محرك الاستيراد الموحد" description="قراءة CSV وTSV وTXT المفصول وExcel XLSX/XLSM، اكتشاف النوع، تعيين أعمدة آلي ويدوي، معاينة ومراجعة قبل اعتماد اللقطة." icon={Upload} note="ملف خام لا يغادر المتصفح؛ الحفظ في الخادم يقتصر على الميتاداتا والصفوف المنظمة واللقطات.">
      <nav className="import-center-tabs" role="tablist" aria-label="أقسام مركز البيانات الموحد">
        <button type="button" role="tab" aria-selected={activeCenterTab === "import"} className="import-center-tab" onClick={() => setActiveCenterTab("import")}>الاستيراد الموحد</button>
        <button type="button" role="tab" aria-selected={activeCenterTab === "templates"} className="import-center-tab" onClick={() => setActiveCenterTab("templates")}>مركز القوالب</button>
        <button type="button" role="tab" aria-selected={activeCenterTab === "security"} className="import-center-tab" onClick={() => setActiveCenterTab("security")}>السياسات والأمن</button>
        <button type="button" role="tab" aria-selected={activeCenterTab === "quality"} className="import-center-tab" onClick={() => setActiveCenterTab("quality")}>السجل والجودة</button>
      </nav>
      <div className="import-layout" hidden={activeCenterTab !== "import"}>
        <section className="panel import-upload-panel">
          <div className="import-upload-icon"><Upload size={26} /></div>
          <h2>رفع ملف للمعالجة</h2>
          <p>اقرأ ملفات CSV وTSV وTXT المفصول وExcel XLSX/XLSM مباشرة. يكتشف النظام نوع البيانات ويعرض عناوين كل الأعمدة وعينة فعلية من الصفوف، ثم يتيح ربط كل عمود تلقائيًا أو يدويًا قبل إنشاء دفعة. اختر ورقة Excel المقصودة عند تعدد الأوراق. مسارات الاعتماد المتاحة: الأصناف، العملاء، الموردون، وحدات الأصناف، ولقطات أرصدة المخزون التي تظل بانتظار المصالحة المعتمدة ولا تغيّر رصيد المستودع بمجرد الرفع. الطلبات وقوائم الأسعار المستقلة وحركة الأصناف لا تُوجّه إلى مسار الأصناف؛ تبقى منفصلة حتى تتوفر لها معاملات خادمية مخصصة.</p>
          <div className="form-grid">
            <label className="form-field"><span>نوع البيانات في الملف</span>
              <select value={applicationKindOverride ?? "auto"} disabled={stage !== null || Boolean(duplicatePrompt) || Boolean(mappingDraft)}
                onChange={(event) => {
                  const next = event.target.value;
                  const selected = next === "auto" ? null : next as MappedImportKind;
                  setApplicationKindOverride(selected);
                  setApplicationKind(selected ?? "products");
                  if (selected && selected !== "products") setProfileId("");
                  setApplicationNotice(null);
                }}>
                <option value="auto">اكتشاف تلقائي حسب عناوين الأعمدة</option>
                <option value="products">أصناف المنتجات والأسعار</option>
                <option value="customers" disabled={!canRollbackImport}>دليل العملاء</option>
                <option value="suppliers" disabled={!canRollbackImport || !isOnyxSnapshotApplicationEnabled("suppliers")}>دليل الموردين — اعتماد آمن وتدقيق</option>
                <option value="inventory" disabled={!canRollbackImport}>أرصدة المخزون — StockBalances</option>
                <option value="product_units" disabled={!canRollbackImport}>وحدات الأصناف — ProductUnits</option>
              </select>
              <small>تلقائي افتراضيًا. يمكنك فرض نوع الاستيراد لملف CSV أو TSV أو TXT المفصول أو مصنف XLSX/XLSM ذي ورقة واحدة. المصنف متعدد الأوراق يُصنف كل ورقة فيه بصورة مستقلة.</small>
              {!isOnyxSnapshotApplicationEnabled("suppliers") && <small className="privacy-note" role="status">{getOnyxSnapshotApplicationBlockedMessage("suppliers")}</small>}
              <small>إذا كان ملفك في ورقة واحدة ويجمع الأصناف والأسعار والمخزون، استورده مرتين: اختر «أصناف المنتجات والأسعار» أولًا، ثم أغلق قائمة أوراق المصنف المكتملة وأعد اختيار الملف نفسه مع «أرصدة المخزون — StockBalances». يتطلب مسار المخزون رقم الصنف وكود المخزن والكمية وتاريخ الرصيد؛ لا تُرحّل الأرصدة بمجرد الرفع، بل تبقى للمصالحة والاعتماد المستقل.</small>
              <small>في المصنف متعدد الأوراق تُعالج أوراق Products وCustomers وStockBalances كلٌ على حدة. تُرفض بيانات الوحدات/الدفعات/التشغيلات/الأرقام التسلسلية من مسار StockBalances الحالي لأن المصالحة تعتمد كمية الوحدة الأساسية المجمعة لكل صنف ومخزن.</small>
            </label>
            <label className="form-field"><span>مصدر البيانات</span>
              <select value={sourceSystem} disabled={stage !== null || Boolean(duplicatePrompt)} onChange={(event) => { setSourceSystem(event.target.value); setExternalSourceReference(""); }}>
                <option value="manual">رفع يدوي</option>
                <option value="onyx_pro">Onyx Pro</option>
                <option value="external_erp">نظام ERP خارجي</option>
                <option value="supplier_feed">ملف مورد</option>
              </select>
              <small>يحفظ هذا الاختيار هوية المصدر في سجل الدفعة فقط؛ لا يبدأ مزامنة حية أو اتصالًا خارجيًا.</small>
            </label>
            {sourceSystem !== "manual" && <label className="form-field"><span>مرجع المصدر الخارجي / رقم الدفعة</span>
              <input value={externalSourceReference} disabled={stage !== null || Boolean(duplicatePrompt)}
                onChange={(event) => setExternalSourceReference(event.target.value)}
                maxLength={200} required placeholder="معرّف الدفعة في Onyx أو ERP أو ملف المورد" />
              <small>حتى 200 حرف. يدخل المرجع في هوية الطلب وبصمة المعالجة وسجل الدفعة؛ لا تُرسل أي مزامنة خارجية.</small>
            </label>}
            <label className="form-field"><span>الملف التعريفي</span>
              <select value={profileId} disabled={applicationKindOverride === "customers" || applicationKindOverride === "inventory" || applicationKindOverride === "product_units"}
                onChange={(event) => setProfileId(event.target.value)}>
                <option value="">الملف الموحد (تلقائي)</option>
                {(profiles ?? []).filter((profile: ImportProfile) => profile.status === "active").map((profile: ImportProfile) =>
                  <option key={profile.id} value={profile.id}>{profile.profile_name} — v{profile.version}</option>,
                )}
              </select>
              <small role="status">
                {selectedImportProfile?.is_full_dataset === true
                  ? "هذا الملف التعريفي مصنف كمجموعة كاملة. سيظل الخادم يتحقق من الإصدار وبصمة المعالجة قبل السماح بالاستبدال."
                  : "هذا الملف التعريفي غير مثبت كمجموعة كاملة؛ الاستبدال الكامل محظور. استخدم «دمج» أو «نسخة جديدة» حتى لا تختفي سجلات غائبة عن ملف جزئي."}
              </small>
            </label>
            <label className="form-field"><span>الفترة (اختياري)</span>
              <input value={periodKey} onChange={(event) => setPeriodKey(event.target.value)} maxLength={120} placeholder="مثال: 2026-01 أو 2026-Q1" />
            </label>
          </div>
          <label className="import-dropzone">
            <input
              type="file"
              accept=".csv,.tsv,.txt,.xlsx,.xlsm"
              multiple
              onChange={handleFile}
              disabled={Boolean(stage && stage !== "complete") || mappingBusy || Boolean(mappingDraft) ||
                Boolean(duplicatePrompt) || selectedImportFiles.length > selectedImportFileIndex + 1 ||
                Boolean(workbookQueue && summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0 && activeImportFile)}
            />
            <FileDown size={22} /><strong>اختر ملفات CSV أو TSV أو TXT المفصول أو Excel XLSX/XLSM</strong>
            <span>حتى 20 ملفًا • 100MB لكل ملف • معالجة متتابعة مستقلة مع معاينة واعتماد لكل ملف</span>
          </label>
          {(selectedImportFiles.length > 1 ||
            Boolean(workbookQueue && summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0)) && <div className="privacy-note" role="status">
            {selectedImportBatchAction === "reselect-workbook"
              ? <span>توجد أوراق معلقة في المصنف {workbookQueue?.fileName}. أعد اختيار الملف نفسه من الحقل أعلاه لاستئنافها؛ لا يلزم حفظ محتوى الملف في تخزين دائم.</span>
              : <span>قائمة الملفات: {selectedImportFileIndex + 1} من {selectedImportFiles.length}. الملفات تُقرأ واحدًا تلو الآخر، ولكل ملف بصمته ومعاينته وقراره المستقل. لا تنتقل القائمة قبل حسم أوراق المصنف الحالي. قائمة الملفات المؤجلة في ذاكرة الصفحة فقط.</span>}
            {selectedImportBatchAction === "reselect-workbook"
              ? <strong>إعادة اختيار المصنف مطلوبة للمتابعة.</strong>
              : selectedImportBatchAction === "next-worksheet" || selectedImportBatchAction === "next-file"
                ? <Button variant="outline" disabled={mappingBusy || Boolean(mappingDraft) || Boolean(duplicatePrompt) ||
                    Boolean(errorMessage) || Boolean(stage && stage !== "complete") || runningRef.current}
                    onClick={() => void loadNextSelectedImportFile()}>
                    {selectedImportBatchAction === "next-worksheet" ? "قراءة الورقة التالية" : "قراءة الملف التالي"}
                  </Button>
                : <strong>اكتملت قراءة جميع الملفات المحددة.</strong>}
            <Button variant="ghost" disabled={mappingBusy || Boolean(mappingDraft) || Boolean(duplicatePrompt) ||
              Boolean(stage && stage !== "complete") || runningRef.current ||
              Boolean(workbookQueue && summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0)}
              onClick={cancelRemainingSelectedImportFiles}>إغلاق قائمة الملفات</Button>
          </div>}
          {errorMessage && <div className="form-error"><XCircle size={15} /> {errorMessage}</div>}
          {failedImportSkipAction !== "none" && <Button variant="outline"
            disabled={mappingBusy || runningRef.current || Boolean(mappingDraft) || Boolean(duplicatePrompt)}
            onClick={() => void skipFailedImportWorkItem()}>
            {failedImportSkipAction === "skip-worksheet"
              ? "تجاوز الورقة المتعذرة ومتابعة المصنف"
              : "تجاوز الملف المتعذر ومتابعة القائمة"}
          </Button>}
          {statusMessage && <div className="privacy-note" role="status"><ShieldCheck size={17} /><span>{statusMessage}</span></div>}
          <div className="privacy-note"><ShieldCheck size={17} /><span>الملف الخام لا يُخزن. لا تُحذف سجلات تشغيلية بسبب غيابها من ملف الاستيراد.</span></div>
          {hiddenWorksheetNames.length > 0 && <div className="form-error" role="alert">
            يحتوي المصنف على أوراق مخفية لم يقرأها المركز: <strong>{hiddenWorksheetNames.join("، ")}</strong>.
            أظهر هذه الأوراق في Excel وأعد اختيار الملف إذا كانت تحتوي بيانات مطلوبة؛ الأوراق المخفية لا تُستورد ضمن قائمة الأوراق المرئية.
          </div>}
        </section>

        {workbookQueue && <section className="panel" style={{ gridColumn: "1 / -1" }} aria-labelledby="import-workbook-queue-title">
          <div className="panel-head">
            <div>
              <h2 id="import-workbook-queue-title">قائمة أوراق المصنف</h2>
              <p><strong>{workbookQueue.fileName}</strong> • SHA-256 {workbookQueue.fileHash.slice(0, 14)}…</p>
            </div>
            <Button variant="outline" disabled={mappingBusy || Boolean(stage) || runningRef.current ||
              summarizeImportWorkbookQueue(workbookQueue).reviewableSheetNames.length > 0}
              onClick={() => setWorkbookQueue(null)}>إغلاق القائمة</Button>
          </div>
          <div className="privacy-note" role="status">
            تُحفظ قائمة الأوراق وتعييناتها وقراراتها في sessionStorage الخاص بعلامة التبويب ومقيد بحساب المستخدم وملفه الوظيفي، وتُستعاد بعد تحديث الصفحة؛ لا يُحفظ الملف الخام ولا صفوفه. إذا تغير الحساب أو الملف الوظيفي لا تُستعاد قائمة الحساب السابق. أعد اختيار الملف نفسه لمتابعة المعالجة. تُعالج كل ورقة في دفعة مستقلة وبربط أعمدة مستقل. لا تُقرأ الأوراق الأخرى أو تُعتمد تلقائيًا. بعد إنهاء الورقة الحالية أعد اختيار الملف نفسه لمتابعة أول ورقة للمراجعة؛ تحمي بصمة الملف وفحص التكرار من إعادة تطبيق ورقة سابقة. العدد الظاهر لعينة الصفوف ليس العدد الإجمالي للبيانات.
          </div>
          <TableWrap><table>
            <thead><tr><th>الورقة</th><th>النوع المكتشف</th><th>العناوين</th><th>عينة الصفوف</th><th>الحالة</th></tr></thead>
            <tbody>{workbookQueue.sheets.map((sheet) => <tr key={sheet.worksheetName}>
              <td><strong>{sheet.worksheetName}</strong></td>
              <td>{IMPORT_DETECTION_LABELS[sheet.detectedKind as ImportDatasetDetectionKind] ?? sheet.detectedKind}</td>
              <td>{formatNumber(sheet.headerCount)}</td>
              <td>{sheet.sampleRowCount === null ? "لم تُعاين بعد" : formatNumber(sheet.sampleRowCount) + " (عينة)"}</td>
              <td>{sheet.status === "processed" ? "تمت المعالجة" : sheet.status === "skipped" ? "تم التجاوز بقرار المستخدم" : sheet.status === "blocked" ? "محظورة — لا توجد معاملة اعتماد" : "معلقة — تنتظر مراجعة مستقلة"}</td>
            </tr>)}</tbody>
          </table></TableWrap>
        </section>}

        {mappingDraft && <section className="panel" style={{ gridColumn: "1 / -1" }} aria-labelledby="import-mapping-title">
          <div className="panel-head">
            <div>
              <h2 id="import-mapping-title">{mappingDraft.step === "mapping" ? "المرحلة 1 — تعيين أعمدة الملف" : "المرحلة 2 — مراجعة التعيين قبل الاستيراد"}</h2>
              <p><strong>{mappingDraft.file.name}</strong> • {formatNumber(mappingDraft.headers.length)} عمود • {formatNumber(mappingDraft.sampleRows.length)} صفوف عينة • SHA-256 {mappingDraft.fileHash.slice(0, 14)}…</p>
            </div>
            <span className="badge success">اكتشاف: {IMPORT_DETECTION_LABELS[mappingDraft.detectedKind]}</span>
          </div>
          <div className="form-grid">
            <label className="form-field"><span>نوع السجلات المراد استيرادها</span>
              <select value={mappingDraft.applicationKind} disabled={mappingBusy} onChange={(event) => changeMappedImportKind(event.target.value as MappedImportKind)}>
                {(Object.keys(IMPORT_KIND_LABELS) as MappedImportKind[]).map((kind) => <option key={kind} value={kind}>{IMPORT_KIND_LABELS[kind]}</option>)}
              </select>
              <small>التعرف الآلي اقتراح أولي فقط. يمكنك تغيير نوع السجلات يدويًا؛ لا يسمح المحرك بالاعتماد إذا كان مفتاح المطابقة أو الحقول الإلزامية ناقصة.</small>
            </label>
            {mappingDraft.extension === "xlsx" && mappingDraft.worksheets.length > 1 && <label className="form-field"><span>ورقة Excel الحالية</span>
              <select value={mappingDraft.worksheetName ?? ""} disabled={mappingBusy} onChange={(event) => void selectImportWorksheet(event.target.value)}>
                {mappingDraft.worksheets.map((sheet) => {
                  const queueSheet = workbookQueue?.fileHash === mappingDraft.fileHash
                    ? workbookQueue.sheets.find((item) => item.worksheetName === sheet.worksheetName)
                    : undefined;
                  return <option key={sheet.worksheetName} value={sheet.worksheetName}
                    disabled={Boolean(queueSheet && (queueSheet.status === "processed" || queueSheet.status === "skipped"))}>
                    {sheet.worksheetName} — {IMPORT_DETECTION_LABELS[sheet.detectedKind]} — {queueSheet?.status === "processed" ? "تمت" : queueSheet?.status === "skipped" ? "متجاوزة" : queueSheet?.status === "blocked" ? "محظورة" : "معلقة"}
                  </option>;
                })}
              </select>
              <small>اختر الورقة المطلوبة. يتم قراءة رأسها وعينة بياناتها من الملف نفسه قبل إنشاء الدفعة.</small>
            </label>}
          </div>
          {UNSUPPORTED_IMPORT_DETECTIONS.has(mappingDraft.detectedKind) && <div className="form-error" role="alert">تعرف النظام على الملف كـ{IMPORT_DETECTION_LABELS[mappingDraft.detectedKind]}، لكن لا توجد معاملة اعتماد آمنة لهذا النوع حتى الآن. لن يتم توجيه البيانات إلى مسار الأصناف أو العملاء.</div>}
          {!mappingDraft.kindConfirmed && !UNSUPPORTED_IMPORT_DETECTIONS.has(mappingDraft.detectedKind) && <div className="privacy-note" role="status">النوع غير محسوم آليًا؛ اختر نوع السجلات من القائمة يدويًا قبل الانتقال.</div>}
          <div className="privacy-note"><ShieldCheck size={17} /><span>التعيين الآلي يعتمد المرادفات العربية والإنجليزية المعروفة. أي عمود غير مؤكد يبقى «تجاهل» حتى تعيّنه بنفسك. العمود العام «السعر» لا يُنسب تلقائيًا إلى جملة الجملة أو الجملة أو التجزئة. أرصدة المصدر لا تغيّر المخزون الفعلي عند رفع الملف.</span></div>
          {mappingDraft.step === "mapping" ? <>
            <p><strong>اربط كل عنوان مصدر بالحقل الصحيح في نصر 1.</strong> يمكنك تعديل أي قائمة يدويًا؛ قيم العينة أسفل كل الأعمدة مأخوذة من الملف نفسه.</p>
            {mappingCoverage && <div className="import-mapping-coverage" aria-live="polite">
              <span>تغطية الربط <strong>{formatNumber(mappingCoverage.percent)}%</strong></span>
              <span>أعمدة مرتبطة <strong>{formatNumber(mappingCoverage.linked)}</strong></span>
              <span>أعمدة متجاهلة <strong>{formatNumber(mappingCoverage.ignored)}</strong></span>
              <small>تتغير النسبة فور تعديل القوائم؛ وهي تغطية تعيين الأعمدة وليست درجة ثقة تنبؤية.</small>
            </div>}
            <TableWrap><table>
              <thead><tr>{mappingDraft.headers.map((header, index) => <th key={index} style={{ minWidth: 180, verticalAlign: "top" }}>
                <strong>{header.trim() || "عمود بلا عنوان"}</strong>
                <select aria-label={"تعيين العمود " + (index + 1) + " " + header} value={mappingDraft.columnMapping[index] ?? ""}
                  disabled={mappingBusy} onChange={(event) => changeMappedColumn(index, event.target.value)} style={{ display: "block", width: "100%", marginTop: 6 }}>
                  <option value="">تجاهل هذا العمود</option>
                  {IMPORT_FIELD_OPTIONS[mappingDraft.applicationKind].map((field) => <option key={field} value={field}>{IMPORT_FIELD_LABELS[field] ?? field}</option>)}
                </select>
              </th>)}</tr></thead>
              <tbody>{mappingDraft.sampleRows.map((row, rowIndex) => <tr key={rowIndex}>
                {mappingDraft.headers.map((_, columnIndex) => <td key={columnIndex} style={{ minWidth: 150, maxWidth: 260, whiteSpace: "normal", overflowWrap: "anywhere" }}>{row[columnIndex] ?? "—"}</td>)}
              </tr>)}</tbody>
            </table></TableWrap>
            {!mappingDraft.sampleRows.length && <Empty text="تمت قراءة العناوين ولم يعثر القارئ على صفوف بيانات في الورقة المحددة." />}
            {mappingError && <ErrorBox message={mappingError} />}
            <div className="toolbar-actions" style={{ justifyContent: "flex-end", marginTop: 12 }}>
              <Button variant="outline" disabled={mappingBusy} onClick={() => { setMappingDraft(null); setMappingError(""); setStatusMessage("أُغلقت معاينة الورقة الحالية؛ لم تُعالج."); }}>إلغاء المعاينة</Button>
              {mappingDraft.extension === "xlsx" && workbookQueue?.fileHash === mappingDraft.fileHash && (
                <Button variant="outline" disabled={mappingBusy} onClick={skipCurrentWorkbookSheet}>تجاوز هذه الورقة</Button>
              )}
              <Button disabled={mappingBusy || !mappingDraft.sampleRows.length} onClick={advanceMappedImportToReview}>التالي — مراجعة التعيين</Button>
            </div>
          </> : <>
            <div className="privacy-note"><ShieldCheck size={17} /><span>تم التحقق من وجود الحقول الإلزامية وعدم ربط عمودين بالحقل نفسه. هذه مراجعة أخيرة للتعيين قبل قراءة جميع صفوف الملف؛ لا يوجد اعتماد حتى مراجعة اللقطة والضغط على زر الاعتماد النهائي لاحقًا.</span></div>
            <TableWrap><table><thead><tr><th>عنوان الملف</th><th>الحقل في نصر 1</th><th>الإجراء</th></tr></thead>
              <tbody>{mappingDraft.headers.map((header, index) => <tr key={index}>
                <td>{header || "—"}</td>
                <td>{mappingDraft.columnMapping[index] ? IMPORT_FIELD_LABELS[mappingDraft.columnMapping[index]] ?? mappingDraft.columnMapping[index] : "—"}</td>
                <td>{mappingDraft.columnMapping[index] ? "سيتم إدراجه في الصف المنظم" : "تجاهل"}</td>
              </tr>)}</tbody>
            </table></TableWrap>
            {mappingError && <ErrorBox message={mappingError} />}
            <div className="toolbar-actions" style={{ justifyContent: "flex-end", marginTop: 12 }}>
              <Button variant="outline" disabled={mappingBusy} onClick={() => { setMappingDraft({ ...mappingDraft, step: "mapping" }); setMappingError(""); }}>تعديل التعيين</Button>
              <Button disabled={mappingBusy} onClick={() => void startMappedImport()}>تأكيد التعيين وقراءة جميع الصفوف</Button>
            </div>
          </>}
        </section>}

        {duplicatePrompt && <section className="panel" role="alert" style={{ gridColumn: "1 / -1", borderColor: "#d8c17a" }}>
          <h2>تم اكتشاف ملف مطابق</h2>
          <p>الاسم: <strong>{duplicatePrompt.file.name}</strong> • SHA-256: <code>{duplicatePrompt.fileHash.slice(0, 20)}…</code> • المصدر: {duplicatePrompt.sourceSystem} • مرجع المصدر: {duplicatePrompt.externalSourceReference ?? "غير محدد"} • دفعات سابقة: {duplicatePrompt.duplicate.jobs.length} • لقطات: {duplicatePrompt.duplicate.snapshots.length}</p>
          {duplicatePrompt.worksheetCollisionSafeMode && (
            <div className="privacy-note" role="alert">
              هذا مصنف متعدد الأوراق. فحص التكرار الخادمي الحالي يعتمد بصمة الملف الكامل ولا يميز الورقة الحالية عن ورقة شقيقة. لذلك أوقفنا الاستبدال والدمج والاستئناف هنا؛ المتاح بأمان هو تجاهل الورقة أو إنشاء نسخة جديدة. لا نغيّر لقطة أي ورقة أخرى.
            </div>
          )}
          <div style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
            <Button variant="outline" onClick={() => void resolveDuplicate("ignore")}>تجاهل</Button>
            {!duplicatePrompt.worksheetCollisionSafeMode && duplicatePrompt.duplicate.jobs.some((item) => ["staging", "failed"].includes(item.status) && Boolean(item.upload_session_id)) &&
              <Button variant="secondary" onClick={() => void resolveDuplicate("resume")}>استئناف دفعة غير مكتملة</Button>}
            {!duplicatePrompt.worksheetCollisionSafeMode && <Button variant="secondary" onClick={() => void resolveDuplicate("replace")}>استبدال النسخة</Button>}
            {!duplicatePrompt.worksheetCollisionSafeMode && <Button variant="secondary" onClick={() => void resolveDuplicate("merge")}>دمج وفق سياسة الملف</Button>}
            <Button onClick={() => void resolveDuplicate("new_version")}>إنشاء نسخة جديدة</Button>
          </div>
          {!duplicatePrompt.worksheetCollisionSafeMode && <small style={{ display: "block", marginTop: 8 }}>الاستبدال يؤرشف اللقطة السابقة ولا يمحو سجلها. التعارضات التي تتطلب قرارًا بشريًا توقف الدمج.</small>}
        </section>}

        <section className="panel pipeline-panel">
          <div className="panel-head">
            <div><h2>مراحل المعالجة</h2><p>تقدم فعلي من القراءة والصفوف المحفوظة إلى قرار الخادم واللقطة.</p></div>
            {stage && stage !== "complete" && <div style={{ display: "flex", gap: 8 }}>
              <button className="pause-button" onClick={() => updatePaused(!pausedRef.current)}>{paused ? <Play size={16} /> : <Pause size={16} />}{paused ? "استئناف" : "إيقاف مؤقت"}</button>
              <button className="pause-button" onClick={() => { cancelRef.current = true; pausedRef.current = false; setPaused(false); }}>إلغاء</button>
            </div>}
          </div>
          <div className="pipeline">{STAGES.map((item, index) => {
            const current = stage === item.id;
            const complete = stage === "complete" || (stage && STAGES.findIndex((entry) => entry.id === stage) > index);
            return <div className={"pipeline-step " + (current ? "current" : "") + (complete ? " complete" : "")} key={item.id}>
              <span>{complete ? <Check size={14} /> : index + 1}</span><small>{item.label}</small>
            </div>;
          })}</div>
          {stage && <div className="progress-area">
            <div className="progress-label"><span>المرحلة الحالية: {STAGES.find((item) => item.id === stage)?.label ?? "اكتملت المعالجة"}</span><b>{progress}%</b></div>
            <div className="progress-track"><i style={{ width: progress + "%" }} /></div>
            <small>{formatNumber(processed)} صف تمت معالجته {qualityPreview ? "• DQS أولي " + qualityPreview.score + "/100 (" + (qualityPreview.score >= 90 ? 'ممتاز' : qualityPreview.score >= 75 ? 'مقبول' : qualityPreview.score >= 50 ? 'تحذير' : 'مرفوض') + ")" : ""}</small>
          </div>}
        </section>

        <section className="panel">
          <div className="panel-head">
            <div><h2>اعتماد البيانات إلى الكتالوج والعملاء والموردين ووحدات الأصناف</h2><p>تطبيق لقطة مراجعة جاهزة دون إعادة تحليل الملف أو تعديل السجلات الموجودة.</p></div>

          </div>
          <div className="privacy-note"><ShieldCheck size={17} /><span>
            {applicationKind === "products"
              ? "الأصناف الجديدة تُحفظ غير منشورة. أسعار جملة الجملة والجملة والتجزئة تُقرأ فقط من أعمدتها الصريحة؛ السعر المفرد لا يُعمّم على الفئات. أرصدة المخزون تبقى لقطة بانتظار مطابقة المخزن عبر تسوية أونكس."
              : applicationKind === "suppliers"
                ? "يرتبط المورد بكود المورد داخل المؤسسة. تُحفظ بيانات الاتصال التي لم يرسلها المصدر، ويُنشأ المورد الجديد غير نشط حتى يراجعه المدير؛ لا تُعتمد أرصدة الموردين من هذا المسار."
                : applicationKind === "inventory"
                  ? "هذه لقطة لأرصدة المصدر مرتبطة بالصنف والمخزن وتاريخ الرصيد. لا تغيّر الرصيد الفعلي؛ تعتمد فقط من مسار المصالحة المستقل لكل مخزن."
                  : applicationKind === "product_units"
                    ? "تُراجع تحويلات الوحدات بعد اعتماد الصنف الأساسي. لا تُعتمد أسعار الوحدة أو خصائص البيع والشراء من مسار تحويل الوحدات."
                    : "يُنشأ العملاء الجدد بحالة انتظار وبشريحة تجزئة افتراضية. لا تُستورد أرصدة أو حدود ائتمان أو صلاحيات تجارية معتمدة من ملف المصدر."}
          </span></div>
          {!canRollbackImport && <ErrorBox message="اعتماد اللقطات متاح للمدير أو المدير العام فقط." />}
          {snapshotsLoading ? <Loading /> : snapshotsError ? <ErrorBox message={String(snapshotsError)} /> :
            readySnapshots?.length ? <TableWrap><table>
              <thead><tr><th>ملف المصدر</th><th>النوع</th><th>الصفوف</th><th>الجودة</th><th>التاريخ</th><th>الإجراء</th></tr></thead>
              <tbody>{readySnapshots.map((snapshot) => <Fragment key={snapshot.id}>
                <tr>
                  <td><strong>{snapshot.source_file_name ?? "ملف دون اسم"}</strong><small>{snapshot.source_file_hash.slice(0, 14)}… • v{snapshot.snapshot_version}</small></td>
                  <td>{snapshot.import_kind === "products" ? "أصناف" : snapshot.import_kind === "customers" ? "عملاء" : snapshot.import_kind === "suppliers" ? "موردون" : snapshot.import_kind === "product_units" ? "وحدات الأصناف" : snapshot.report_type === "inventory_stock" ? "أرصدة مخزون — مصالحة مستودعات" : "نوع المصدر غير مؤكد"}<small>{snapshot.report_type}</small></td>
                  <td>{formatNumber(snapshot.row_count)}</td>
                  <td>{formatNumber(snapshot.data_quality_score)}/100</td>
                  <td>{new Date(snapshot.created_at).toLocaleDateString("ar")}</td>
                  <td><div style={{ display: "flex", flexWrap: "wrap", gap: 6 }}>
                    <Button variant="outline" disabled={!canRollbackImport || !snapshot.import_kind || Boolean(applicationBusyId)}
                      onClick={() => void toggleSnapshotPreview(snapshot)}>
                      {snapshotPreview?.snapshotId === snapshot.id ? "إغلاق المعاينة" : "معاينة الصفوف"}
                    </Button>
                    {snapshot.report_type === "inventory_stock" ? (
                      <>
                        <Button variant="outline" disabled={!canRollbackImport}
                          onClick={() => setReconciliationSnapshotId(snapshot.id)}>
                          مصالحة هذا الرصيد
                        </Button>
                        <span className="privacy-note">تفتح اللقطة المحددة مباشرة؛ لا يتغير رصيد المستودع قبل اعتماد المصالحة.</span>
                      </>
                    ) : (
                      <>
                        <Button disabled={!canRollbackImport || Boolean(applicationBusyId) || snapshot.data_quality_score < 75 || !snapshot.import_kind || !isOnyxSnapshotApplicationEnabled(snapshot.import_kind)}
                          onClick={() => void applyReadySnapshot(snapshot)}>
                          {applicationBusyId === snapshot.id ? "جارٍ الاعتماد…" :
                            snapshot.import_kind === "products" && !isOnyxSnapshotApplicationEnabled("products") ? "تطبيق الأصناف متوقف مؤقتًا" :
                            snapshot.import_kind === "products" ? "اعتماد الأصناف" :
                            snapshot.import_kind === "customers" ? "اعتماد العملاء" :
                            snapshot.import_kind === "suppliers" ? "اعتماد الموردين" :
                            snapshot.import_kind === "product_units" ? "اعتماد تحويلات الوحدات" : "النوع غير مؤكد"}
                        </Button>
                        {snapshot.import_kind === "products" && !isOnyxSnapshotApplicationEnabled("products") && (
                          <span className="privacy-note" role="status">{PRODUCT_SNAPSHOT_APPLICATION_BLOCKED_MESSAGE}</span>
                        )}
                      </>
                    )}
                  </div></td>
                </tr>
                {snapshotPreview?.snapshotId === snapshot.id && <tr>
                  <td colSpan={6} style={{ whiteSpace: "normal", minWidth: 320 }}>
                    <div className="privacy-note" style={{ marginBottom: 8 }}>
                      معاينة محدودة لصفوف المصدر قبل الاعتماد ({formatNumber(snapshotPreview.rows.length)} من {formatNumber(snapshot.row_count)}).
                      {snapshotPreview.importKind === "products"
                        ? " الأسعار المعروضة قيم مصدر منفصلة وليست اعتماداً أو نشراً؛ رصيد المصدر غير معتمد حتى تتم التسوية."
                        : snapshotPreview.importKind === "suppliers"
                          ? " تُعرض بيانات المورد في دليل الموردين فقط؛ لا يتضمن هذا المسار رصيدًا ماليًا، والمورد الجديد يبدأ غير نشط."
                          : snapshotPreview.importKind === "product_units"
                          ? " معاينة أكواد الوحدات ومعاملات التحويل فقط. لا تعرض أسعار الوحدة أو خصائص البيع والشراء التي لا تعتمدها هذه العملية."
                          : " فئة العميل وحد الائتمان ورصيد الحساب من المصدر لا تظهر ولا تتحول إلى صلاحية تجارية معتمدة."}
                    </div>
                    {snapshotPreview.error && <ErrorBox message={snapshotPreview.error} />}
                    {snapshotPreview.loading && snapshotPreview.rows.length === 0 ? <Loading /> :
                      snapshotPreview.rows.length === 0 && !snapshotPreview.error
                        ? <Empty text="لا تحتوي اللقطة على صفوف قابلة للمعاينة." />
                        : <TableWrap><table>
                          <thead><tr><th>الصف</th><th>مفتاح المطابقة</th><th>السجل</th><th>البيانات المسموح عرضها</th><th>الحالة</th><th>أسباب المراجعة</th></tr></thead>
                          <tbody>{snapshotPreview.rows.map((row) => {
                            const preview = projectOnyxSnapshotPreviewRow(row, snapshotPreview.importKind);
                            const statusLabel = preview.status === "valid" ? "صالح" : preview.status === "warning" ? "تحذير" : preview.status === "rejected" ? "مرفوض" : "غير مؤكد";
                            const statusClass = preview.status === "valid" ? "success" : preview.status === "rejected" ? "danger" : "warning";
                            return <tr key={row.id}>
                              <td>{formatNumber(preview.rowNumber)}</td>
                              <td><code>{preview.matchingCode}</code></td>
                              <td><strong>{preview.title}</strong>{preview.subtitle && <small>{preview.subtitle}</small>}</td>
                              <td>{preview.facts.length
                                ? preview.facts.map((fact) => <small key={fact.label} style={{ display: "block" }}>{fact.label}: {fact.value}</small>)
                                : "—"}</td>
                              <td><span className={"badge " + statusClass}>{statusLabel}</span></td>
                              <td>{preview.errors.length ? preview.errors.map((reason, index) => <small key={index} style={{ display: "block" }}>{reason}</small>) : "—"}</td>
                            </tr>;
                          })}</tbody>
                        </table></TableWrap>}
                    {snapshotPreview.hasMore && <Button variant="outline" disabled={snapshotPreview.loading} onClick={() => void loadMoreSnapshotPreview()}>
                      {snapshotPreview.loading ? "جارٍ التحميل…" : "تحميل 100 صف إضافي"}
                    </Button>}
                    {snapshotPreview.loading && snapshotPreview.rows.length > 0 && <Loading />}
                  </td>
                </tr>}
              </Fragment>)}</tbody>
            </table></TableWrap> : <Empty text="لا توجد لقطات أونكس جاهزة للاعتماد. عالج ملف CSV أو XLSX أولاً بجودة 75/100 على الأقل." />}
          {applicationNotice && <div className="privacy-note" role="status">
            <ShieldCheck size={17} /><span>
              {applicationNotice.result.idempotent_replay ? "هذه اللقطة سبق اعتمادها؛ أعاد الخادم النتيجة المحفوظة دون تكرار." : "نتيجة الاعتماد المحفوظة: "}
              أُنشئ {formatNumber(applicationNotice.result.created)}، حُدّث {formatNumber(applicationNotice.result.updated)}، التكرارات {formatNumber(applicationNotice.result.skipped_duplicates)}،
              المرفوض {formatNumber(applicationNotice.result.rejected)}.
              {applicationNotice.importKind === "products" && " أسعار تحتاج مراجعة: " + formatNumber(applicationNotice.result.products_needing_price_review) +
                "؛ تصنيفات تحتاج مراجعة: " + formatNumber(applicationNotice.result.products_needing_category_review) +
                "؛ صفوف مخزون تنتظر التسوية: " + formatNumber(applicationNotice.result.stock_rows_pending_reconciliation) + "."}
            </span>
          </div>}
          {applicationNotice?.result.row_errors.length ? <details style={{ marginTop: 10 }}>
            <summary>تفاصيل الصفوف المرفوضة (حتى 50 صفاً)</summary>
            <ol>{applicationNotice.result.row_errors.map((item) => <li key={item.row_number}>الصف {formatNumber(item.row_number)}: {item.reason}</li>)}</ol>
            {applicationNotice.result.row_errors_truncated && <small>عُرض أول 50 سبباً فقط؛ العدد الإجمالي للمرفوضات ظاهر أعلاه.</small>}
          </details> : null}
        </section>

        <section id="admin-import-jobs" tabIndex={-1} aria-labelledby="admin-import-jobs-title" className="panel import-jobs-panel">
          <div className="panel-head"><div><h2 id="admin-import-jobs-title">سجل الدفعات</h2><p>البصمة والميتا والنتائج دون حفظ الملفات الخام</p></div><Button variant="outline" onClick={refetch}><RefreshCw size={15} /> تحديث</Button></div>
          {loading ? <Loading /> : error ? <ErrorBox message={error} /> : jobs.length ? <TableWrap><table>
            <thead><tr><th>الملف</th><th>المصدر</th><th>الحالة</th><th>DQS</th><th>الصفوف</th><th>التاريخ</th><th>الاستئناف</th><th>أخطاء الصفوف</th>{canRollbackImport && <th>التراجع</th>}</tr></thead>
            <tbody>{jobs.map((job) => <Fragment key={job.id}>
              <tr
                id={"admin-import-job-" + job.id}
                aria-current={initialJobId === job.id ? "true" : undefined}
                style={initialJobId === job.id ? { outline: "2px solid var(--primary)", outlineOffset: "-2px", background: "var(--accent, rgba(15, 118, 110, .08))" } : undefined}
              >
                <td><strong>{job.file_name ?? "—"}</strong><small>{job.file_hash?.slice(0, 16) ?? "—"}…</small></td>
                <td>{job.source_system || "manual"}<small>{job.external_source_reference || "لا يوجد مرجع خارجي"}</small></td>
                <td><span className={"badge " + (job.status === "completed" ? "success" : ["rejected", "failed", "cancelled", "rolled_back"].includes(job.status) ? "danger" : "warning")}>{job.status === "manual_mapping_required" ? "تعيين يدوي" : job.status === "manual_review" ? "مراجعة بشرية" : job.status === "rolled_back" ? "تم التراجع مع حفظ التاريخ" : job.status}</span></td>
                <td>{job.data_quality_score == null ? "—" : job.data_quality_score + "/100 (" + (qualityPreview?.score === job.data_quality_score ? qualityPreview.label : job.data_quality_score >= 90 ? "ممتاز" : job.data_quality_score >= 75 ? "مقبول" : job.data_quality_score >= 50 ? "تحذير" : "مرفوض") + ")"}</td>
                <td>{formatNumber(job.processed_rows)} / {formatNumber(job.total_rows)}</td>
                <td>{new Date(job.created_at).toLocaleDateString("ar")}</td>
                <td>{["staging", "failed"].includes(job.status) && job.upload_session_id &&
                  <label className="sf-link" style={{ cursor: "pointer" }}>اختر الملف الأصلي<input type="file" accept=".csv,.tsv,.txt,.xlsx,.xlsm" style={{ display: "none" }} onChange={(event) => void resumeFromHistory(event, job)} /></label>}</td>
                <td>{(Number(job.failed_rows ?? 0) > 0 || ["failed", "rejected"].includes(job.status)) &&
                  <Button variant="outline" onClick={() => void toggleRowErrors(job)}>
                    {rowErrorState?.jobId === job.id && !rowErrorState.loading ? "إخفاء التفاصيل" : "عرض الأسباب"}
                  </Button>}</td>
                {canRollbackImport && <td>{["completed", "completed_with_warnings"].includes(job.status) &&
                  <Button variant="outline" onClick={() => void rollbackJob(job)}>تراجع آمن</Button>}</td>}
              </tr>
              {rowErrorState?.jobId === job.id && <tr><td colSpan={canRollbackImport ? 9 : 8} style={{ whiteSpace: "normal", minWidth: 320 }}>
                {rowErrorState.loading && rowErrorState.rows.length === 0 ? <Loading /> : rowErrorState.error && rowErrorState.rows.length === 0 ? <ErrorBox message={rowErrorState.error} /> : rowErrorState.rows.length === 0
                  ? <Empty text="لا توجد صفوف مرفوضة مسجلة لهذه الدفعة؛ قد يكون الفشل حدث قبل اكتمال قراءة الصفوف." />
                  : <div>
                    <strong>أسباب رفض الصفوف (المحمّل {formatNumber(rowErrorState.rows.length)} صفًا)</strong>
                    <ol>{rowErrorState.rows.map((row) => {
                      const messages = Array.isArray(row.errors)
                        ? row.errors.filter((message): message is string => typeof message === "string" && message.trim().length > 0)
                        : typeof row.errors === "string" && row.errors.trim() ? [row.errors] : [];
                      return <li key={row.row_number}><strong>الصف {formatNumber(row.row_number)}:</strong> {messages.length ? messages.join("؛ ") : "لم يسجل الخادم سببًا نصيًا لهذا الصف."}</li>;
                    })}</ol>
                    {rowErrorState.error && <ErrorBox message={rowErrorState.error} />}
                    {rowErrorState.loading && <Loading />}
                    {rowErrorState.hasMore && <Button variant="outline" disabled={rowErrorState.loading} onClick={() => void loadMoreRowErrors(job)}>
                      {rowErrorState.loading ? "جارٍ تحميل المزيد…" : "تحميل 100 سبب إضافي"}
                    </Button>}
                  </div>}
              </td></tr>}
            </Fragment>)}</tbody>
          </table></TableWrap> : <Empty text={jobsTotalCount > 0 ? "لا توجد دفعات في هذه الصفحة؛ حدّث السجل أو ارجع للصفحة السابقة." : "لا توجد دفعات مستوردة بعد"} />}
          {!loading && !error && <div className="toolbar" aria-label="التنقل في سجل دفعات الاستيراد">
            <span className="toolbar-note" aria-live="polite">
              {formatNumber(jobsTotalCount)} دفعة • الصفحة {formatNumber(jobsPage)} من {formatNumber(jobsTotalPages)} • عرض {formatNumber(jobs.length)} سجلًا
            </span>
            <div className="toolbar-actions">
              <Button variant="outline" disabled={loading || jobsPage <= 1}
                onClick={() => setJobsPage((current) => Math.max(1, current - 1))}>السابق</Button>
              <Button variant="outline" disabled={loading || jobsPage >= jobsTotalPages}
                onClick={() => setJobsPage((current) => Math.min(jobsTotalPages, current + 1))}>التالي</Button>
            </div>
          </div>}
        </section>
      </div>
      <section className="panel import-center-page" role="tabpanel" hidden={activeCenterTab !== "templates"} aria-label="مركز القوالب">
        <div className="panel-head">
          <div><h2>مركز القوالب</h2><p>قوالب CSV جاهزة بعناوين الحقول الرسمية. حمّل القالب المتوافق مع نوع البيانات، ولا تستخدم قالبًا غير مدعوم لترحيل أرصدة أو حركات.</p></div>
          <span className="badge success">{IMPORT_TEMPLATE_CATALOG.filter((template) => template.supported).length} قوالب قابلة للتنزيل</span>
        </div>
        <div className="import-template-grid">
          {IMPORT_TEMPLATE_CATALOG.map((template) => <article className="import-template-card" key={template.id}>
            <div className="import-template-heading"><strong>{template.title}</strong><span className={"badge " + (template.supported ? "success" : "warning")}>{template.supported ? (template.id === "suppliers" && !isOnyxSnapshotApplicationEnabled("suppliers") ? "قالب متاح • الاستيراد ينتظر تفعيل القاعدة" : "مدعوم") : "غير مفعّل"}</span></div>
            <p>{template.description}</p>
            <small>{template.headers.length} أعمدة • {template.fileName}</small>
            {template.limitation && <p className="privacy-note">{template.limitation}</p>}
            <button type="button" className="import-template-action" disabled={!template.supported} onClick={() => downloadImportTemplate(template)}>
              <FileDown size={16} /> تنزيل القالب CSV
            </button>
          </article>)}
        </div>
        <p className="privacy-note">قالب الأصناف والأسعار يتضمن الشرائح الثلاث في أعمدة مستقلة. قالب أرصدة المخزون لا يرحّل الأرصدة؛ يضعها في مسار المصالحة. قالب حسابات العملاء والموردين والصناديق معروض للتوثيق فقط ولا يسمح بتحميله كمسار اعتماد مالي.</p>
      </section>
      <section className="panel import-center-page" role="tabpanel" hidden={activeCenterTab !== "security"} aria-label="السياسات والأمن">
        <div className="panel-head"><div><h2>السياسات والأمن</h2><p>حدود القراءة ومبادئ الاعتماد المفعّلة في المحرك الحالي.</p></div><ShieldCheck size={24} /></div>
        <div className="import-policy-grid">
          <article className="import-policy-card"><strong>الصيغ المدعومة فعليًا</strong><span>CSV UTF-8 / نص مفصول بالفواصل، وExcel XLSX</span><small>يُفحص توقيع الملف قبل إنشاء الدفعة. الامتداد وحده لا يكفي.</small></article>
          <article className="import-policy-card"><strong>الملف والحجم</strong><span>{formatNumber(MAX_IMPORT_FILE_BYTES / (1024 * 1024))} MB كحد أقصى</span><small>{formatNumber(MAX_IMPORT_ROWS)} صف و{formatNumber(MAX_IMPORT_COLUMNS)} عمود كحد أعلى.</small></article>
          <article className="import-policy-card"><strong>التجزئة والاستئناف</strong><span>{formatNumber(UPLOAD_CHUNK_BYTES / (1024 * 1024))} MB للشريحة • {formatNumber(PROCESSING_CHUNK_ROWS)} صف للدفعة</span><small>بصمة SHA-256 وشرائح موثقة؛ يُرفض الاستئناف عند وجود فجوات أو اختلاف بصمة الملف.</small></article>
          <article className="import-policy-card"><strong>البيانات والخصوصية</strong><span>الملف الخام يبقى داخل المتصفح</span><small>الخادم يحفظ بيانات الدفعة والصفوف المنظمة واللقطات؛ لا تُرفع نسخة الملف الخام إلى التخزين.</small></article>
          <article className="import-policy-card"><strong>الصلاحيات</strong><span>الرفع والمعاينة وفق صلاحية المستخدم؛ اعتماد العملاء والموردين والمخزون يتطلب مديرًا أو مدير نظام.</span><small>تُقيد المعاملات بالمؤسسة النشطة وتتحقق من نوع دفعة المصدر في الخادم.</small></article>
          <article className="import-policy-card"><strong>سياسة التكرار</strong><span>الافتراضي: إصدار جديد New version</span><small>يعرض النظام النسخ السابقة ويطلب قرارًا صريحًا. الاستئناف لا يقبل إلا شريحة متصلة من الملف نفسه.</small></article>
        </div>
        <div className="import-policy-warning"><strong>صيغ غير مفعّلة:</strong> XLS القديم، XLSM، TSV وTXT المنفصل، JSON، PDF، PNG، JPG/JPEG وWEBP. ارفع CSV أو XLSX حقيقيًا؛ لن تُقبل هذه الصيغ بمجرد تغيير الامتداد.</div>
        <div className="import-policy-grid">
          <article className="import-policy-card"><strong>الأصناف والأسعار</strong><span>تحديث بكود الصنف</span><small>يحافظ على أسعار الشرائح غير المرسلة. إنشاء الصنف الجديد يتطلب اكتمال شرائح الأسعار الإلزامية.</small></article>
          <article className="import-policy-card"><strong>الموردون</strong><span>اعتماد الموردين مفعّل بكود المورد</span><small>يحدّث المورد المطابق داخل المؤسسة، ويحافظ على حقول الاتصال التي لم يرسلها المصدر، ويسجل الإنشاء والتحديث في سجل التدقيق. يتطلب الاعتماد صلاحية المدير أو مدير النظام.</small></article>
          <article className="import-policy-card"><strong>المخزون</strong><span>لقطة تنتظر التسوية</span><small>لا يوجد ترحيل مباشر للرصيد عند الرفع أو اعتماد بيانات الأصناف.</small></article>
        </div>
      </section>
      <section className="panel import-center-page" role="tabpanel" hidden={activeCenterTab !== "quality"} aria-label="السجل والجودة">
        <div className="panel-head"><div><h2>السجل والجودة</h2><p>ملخص دفعات الاستيراد المسجلة، وحالة التحقق، وأسباب رفض الصفوف، واللقطات الجاهزة للمراجعة.</p></div><button type="button" className="import-template-action" onClick={() => { setJobsPage(1); setJobsRefreshKey((value) => value + 1); }}>تحديث السجل</button></div>
        <div className="import-quality-metrics">
          <article><strong>{formatNumber(jobsTotalCount)}</strong><span>إجمالي الدفعات</span></article>
          <article><strong>{formatNumber(jobs.filter((job) => ["completed", "completed_with_warnings"].includes(job.status)).length)}</strong><span>مكتملة في الصفحة</span></article>
          <article><strong>{formatNumber(jobs.filter((job) => ["manual_review", "manual_mapping_required", "staging"].includes(job.status)).length)}</strong><span>بانتظار المراجعة</span></article>
          <article><strong>{formatNumber(jobs.filter((job) => ["failed", "rejected", "cancelled"].includes(job.status)).length)}</strong><span>متعذرة أو مرفوضة</span></article>
        </div>
        <div className="import-quality-toolbar">
          <input type="search" value={qualitySearch} onChange={(event) => setQualitySearch(event.target.value)} placeholder="ابحث باسم الملف أو المصدر أو الحالة" aria-label="البحث في سجل الاستيراد" />
          <div className="import-quality-filters" role="group" aria-label="تصفية سجل الجودة">
            <button type="button" aria-pressed={qualityFilter === "all"} onClick={() => setQualityFilter("all")}>الكل</button>
            <button type="button" aria-pressed={qualityFilter === "completed"} onClick={() => setQualityFilter("completed")}>مكتملة</button>
            <button type="button" aria-pressed={qualityFilter === "review"} onClick={() => setQualityFilter("review")}>بانتظار المراجعة</button>
            <button type="button" aria-pressed={qualityFilter === "failed"} onClick={() => setQualityFilter("failed")}>متعذرة / مرفوضة</button>
          </div>
        </div>
        {loading ? <Loading /> : error ? <ErrorBox message={String(error)} /> : qualityJobs.length ? <TableWrap><table>
          <thead><tr><th>الملف</th><th>المصدر</th><th>الحالة</th><th>الجودة</th><th>الصفوف المعالجة</th><th>التاريخ</th><th>التفاصيل</th></tr></thead>
          <tbody>{qualityJobs.map((job) => <tr key={job.id}>
            <td><strong>{job.file_name || "ملف دون اسم"}</strong><small>{job.file_hash?.slice(0, 16) ?? "—"}</small></td>
            <td>{job.source_system || "manual"}<small>{job.external_source_reference || "لا يوجد مرجع"}</small></td>
            <td>{job.status === "manual_review" ? "مراجعة بشرية" : job.status === "manual_mapping_required" ? "تعيين يدوي" : job.status}</td>
            <td>{job.data_quality_score == null ? "غير محسوبة" : formatNumber(job.data_quality_score) + "/100"}</td>
            <td>{formatNumber(job.processed_rows)} / {formatNumber(job.total_rows)}</td>
            <td>{new Date(job.created_at).toLocaleDateString("ar")}</td>
            <td>{Number(job.failed_rows ?? 0) > 0 || ["failed", "rejected"].includes(job.status)
              ? <button type="button" className="import-inline-action" onClick={() => void toggleRowErrors(job)}>عرض أسباب الرفض</button>
              : "—"}</td>
          </tr>)}</tbody>
        </table></TableWrap> : <Empty text="لا توجد دفعات تطابق عامل التصفية في الصفحة الحالية." />}
        <div className="toolbar"><span className="toolbar-note">تعرض هذه القائمة الصفحة الحالية من سجل الدفعات ({formatNumber(jobs.length)} من أصل {formatNumber(jobsTotalCount)} دفعة).</span><div className="toolbar-actions">
          <Button variant="outline" disabled={jobsPage <= 1 || loading} onClick={() => setJobsPage((value) => Math.max(1, value - 1))}>السابق</Button>
          <Button variant="outline" disabled={jobsPage >= jobsTotalPages || loading} onClick={() => setJobsPage((value) => Math.min(jobsTotalPages, value + 1))}>التالي</Button>
        </div></div>
        <div className="import-ready-snapshots">
          <h3>اللقطات الجاهزة للمراجعة</h3>
          {snapshotsLoading ? <Loading /> : snapshotsError ? <ErrorBox message={String(snapshotsError)} /> : readySnapshots?.length ? <TableWrap><table>
            <thead><tr><th>الملف</th><th>النوع</th><th>عدد الصفوف</th><th>الجودة</th><th>الإجراء</th></tr></thead>
            <tbody>{readySnapshots.map((snapshot) => <tr key={snapshot.id}>
              <td>{snapshot.source_file_name || "ملف دون اسم"}</td>
              <td>{snapshot.import_kind || "غير مؤكد"}</td>
              <td>{formatNumber(snapshot.row_count)}</td>
              <td>{formatNumber(snapshot.data_quality_score)}/100</td>
              <td><button type="button" className="import-inline-action" onClick={() => { setActiveCenterTab("import"); void toggleSnapshotPreview(snapshot); }}>فتح المعاينة</button></td>
            </tr>)}</tbody></table></TableWrap> : <Empty text="لا توجد لقطات جاهزة للمراجعة." />}
        </div>
      </section>
      {reconciliationSnapshotId && (
        <OnyxInventoryReconciliationWorkspace
          key={reconciliationSnapshotId}
          initialSnapshotId={reconciliationSnapshotId}
          autoOpen
          showLauncher={false}
          onClose={() => setReconciliationSnapshotId(null)}
        />
      )}
    </AdminPage>
  );
}
