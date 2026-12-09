import type { OnyxSnapshotRow } from "./api";

export type OnyxSnapshotPreviewKind = "products" | "customers" | "suppliers" | "product_units";
export type OnyxSnapshotPreviewStatus = "valid" | "warning" | "rejected" | "unknown";
export type OnyxSnapshotPreviewFact = { label: string; value: string };
export type OnyxSnapshotPreviewRow = {
  rowNumber: number;
  matchingCode: string;
  title: string;
  subtitle: string;
  status: OnyxSnapshotPreviewStatus;
  facts: OnyxSnapshotPreviewFact[];
  errors: string[];
};

function displayValue(value: unknown): string | null {
  if (typeof value === "string") {
    const clean = value.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, "").trim();
    return clean ? clean.slice(0, 120) : null;
  }
  if (typeof value === "number" && Number.isFinite(value)) return String(value);
  if (typeof value === "boolean") return value ? "نعم" : "لا";
  return null;
}

function firstValue(data: Record<string, unknown>, ...keys: string[]): string | null {
  for (const key of keys) {
    const value = displayValue(data[key]);
    if (value !== null) return value;
  }
  return null;
}

function collectErrors(value: unknown): string[] {
  const candidates = Array.isArray(value) ? value : typeof value === "string" ? [value] : [];
  return candidates.flatMap((item) => {
    if (typeof item === "string") {
      const clean = item.trim();
      return clean ? [clean.slice(0, 240)] : [];
    }
    if (item && typeof item === "object" && !Array.isArray(item)) {
      const record = item as Record<string, unknown>;
      const message = displayValue(record.reason) ?? displayValue(record.message);
      return message ? [message] : [];
    }
    return [];
  }).slice(0, 5);
}


const SAFE_PREVIEW_FACT_LABELS: Record<OnyxSnapshotPreviewKind, Readonly<Record<string, string>>> = {
  products: {
    unit: "الوحدة", barcode: "الباركود",
    category_name: "التصنيف", description: "الوصف",
    price_wholesale_of_wholesale: "جملة الجملة", price_wholesale: "الجملة", price_retail: "التجزئة",
    warehouse_name: "اسم المخزن", warehouse_code: "كود المخزن", quantity: "رصيد المصدر — غير معتمد",
    available_quantity: "الكمية المتاحة — مصدر", reserved_quantity: "الكمية المحجوزة — مصدر",
    as_of_date: "تاريخ الرصيد", batch_number: "رقم التشغيلة", expiry_date: "تاريخ الانتهاء",
  },
  customers: {
    customer_code: "رقم العميل", business_name: "اسم المؤسسة", customer_name: "اسم العميل",
    contact_name: "اسم المسؤول", phone: "الهاتف", email: "البريد الإلكتروني", address: "العنوان", tax_number: "الرقم الضريبي",
  },
  suppliers: {
    supplier_code: "كود المورد", contact_name: "اسم المسؤول", phone: "الهاتف",
    email: "البريد الإلكتروني", address: "العنوان", supplier_status: "الحالة",
  },
  product_units: {
    item_code: "كود الصنف", unit_code: "كود الوحدة", unit_name: "اسم الوحدة",
    conversion_factor: "معامل التحويل", is_base_unit: "وحدة أساسية",
  },
};

const PRODUCT_SOURCE_COMPLETENESS_FIELDS = new Set([
  "price_wholesale_of_wholesale",
  "price_wholesale",
  "price_retail",
  "warehouse_code",
  "warehouse_name",
  "quantity",
  "available_quantity",
  "reserved_quantity",
  "as_of_date",
]);

function collectSafeFacts(data: Record<string, unknown>, kind: OnyxSnapshotPreviewKind): OnyxSnapshotPreviewFact[] {
  const labels = SAFE_PREVIEW_FACT_LABELS[kind];
  return Object.entries(labels).flatMap(([field, label]) => {
    const value = displayValue(data[field]);
    if (value !== null) return [{ label, value }];
    // A blank source field is materially different from a zero price or stock balance.
    // Make the missing source evidence visible to the manager instead of silently hiding it.
    if (kind === "products" && PRODUCT_SOURCE_COMPLETENESS_FIELDS.has(field)) {
      return [{ label, value: "غير موجود في صف المصدر" }];
    }
    return [];
  });
}

/**
 * Projects only review-safe, dataset-specific fields from a snapshot row.
 * Customer source tier/credit and product cost/internal fields are deliberately omitted.
 */
export function projectOnyxSnapshotPreviewRow(
  row: OnyxSnapshotRow,
  kind: OnyxSnapshotPreviewKind,
): OnyxSnapshotPreviewRow {
  const data = row.data;
  const matchingCode = displayValue(row.canonical_key) ??
    (kind === "products" || kind === "product_units" ? firstValue(data, "item_code")
      : kind === "suppliers" ? firstValue(data, "supplier_code") : firstValue(data, "customer_code")) ??
    "غير متاح";
  const title = kind === "products"
    ? firstValue(data, "product_name", "name") ?? "اسم الصنف غير متاح"
    : kind === "product_units"
      ? firstValue(data, "unit_name") ?? "اسم الوحدة غير متاح"
      : kind === "suppliers"
        ? firstValue(data, "supplier_name", "name") ?? "اسم المورد غير متاح"
        : firstValue(data, "business_name", "customer_name") ?? "اسم العميل غير متاح";
  const subtitle = kind === "products"
    ? firstValue(data, "category_name", "category", "barcode")
    : kind === "product_units"
      ? firstValue(data, "unit_code")
      : firstValue(data, "contact_name", "phone");

  const facts = collectSafeFacts(data, kind);

  const status: OnyxSnapshotPreviewStatus =
    row.status === "valid" || row.status === "warning" || row.status === "rejected"
      ? row.status
      : "unknown";

  return {
    rowNumber: row.row_number,
    matchingCode,
    title,
    subtitle: subtitle ?? "",
    status,
    facts,
    errors: collectErrors(row.errors),
  };
}
