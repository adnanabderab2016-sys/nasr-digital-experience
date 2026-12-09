/**
 * Shared deterministic primitives for every import source.
 * Raw files are streamed and never persisted; callers persist metadata and normalized rows only.
 */
import { ONYX_PRO_HEADER_SYNONYMS } from "./onyx-pro-schema";

export type ImportDatasetKind = "products" | "customers" | "suppliers" | "inventory" | "product_units";

export type ImportProfileMapping = {
  requiredColumns: string[];
  matchingKey: string;
};

/**
 * Stock-balance snapshots use the protected inventory reconciliation contract.
 * Their source identity is warehouse + item (not item alone), since an item may
 * legitimately have one balance row in each warehouse.
 */
export function resolveImportProfileMapping(
  kind: ImportDatasetKind,
  configuredRequiredColumns: readonly string[] | null | undefined,
  configuredMatchingKey: string | null | undefined,
): ImportProfileMapping {
  if (kind === "customers") {
    return { requiredColumns: ["customer_code"], matchingKey: "customer_code" };
  }
  if (kind === "suppliers") {
    return { requiredColumns: ["supplier_code", "supplier_name"], matchingKey: "supplier_code" };
  }
  if (kind === "inventory") {
    return {
      requiredColumns: configuredRequiredColumns?.length
        ? [...configuredRequiredColumns]
        : ["item_code", "quantity", "warehouse_code", "as_of_date"],
      matchingKey: configuredMatchingKey?.trim() || "warehouse_item_key",
    };
  }
  if (kind === "product_units") {
    return {
      requiredColumns: configuredRequiredColumns?.length
        ? [...configuredRequiredColumns]
        : ["item_code", "unit_code", "unit_name", "conversion_factor"],
      matchingKey: configuredMatchingKey?.trim() || "product_unit_key",
    };
  }
  return {
    requiredColumns: configuredRequiredColumns?.length
      ? [...configuredRequiredColumns]
      : ["item_code"],
    matchingKey: configuredMatchingKey?.trim() || "item_code",
  };
}

/** Canonicalize the official Onyx StockBalances field names for its reconciliation schema. */
export function normalizeOnyxStockBalanceHeader(value: string): string {
  const normalized = normalizeHeader(value);
  if (normalized === "product_code") return "item_code";
  if (normalized === "quantity_on_hand") return "quantity";
  return normalized;
}


export type SupportedImportFileExtension = "csv" | "tsv" | "txt" | "xlsx";

/** Reject renamed binary/workbook files before any import job or upload session is created. */
export function assertImportFileSignature(
  extension: SupportedImportFileExtension,
  prefix: Uint8Array,
): void {
  const startsWith = (...signature: number[]) =>
    signature.every((byte, index) => prefix[index] === byte);
  const isZip = startsWith(0x50, 0x4b, 0x03, 0x04);
  const isLegacyOle = startsWith(0xd0, 0xcf, 0x11, 0xe0, 0xa1, 0xb1, 0x1a, 0xe1);
  const isPdf = startsWith(0x25, 0x50, 0x44, 0x46, 0x2d);

  if (extension === "xlsx" && !isZip) {
    if (isLegacyOle) throw new Error("محتوى الملف XLS ثنائي قديم وليس XLSX؛ لا يدعم مركز الاستيراد تحويله تلقائيًا.");
    if (isPdf) throw new Error("محتوى الملف PDF وليس مصنف XLSX؛ لا يمكن قراءته كجدول.");
    throw new Error("امتداد الملف XLSX لا يطابق توقيعه الداخلي؛ تم رفضه قبل إنشاء دفعة الاستيراد.");
  }
  if ((extension === "csv" || extension === "tsv" || extension === "txt") && (isZip || isLegacyOle || isPdf)) {
    const actualFormat = isZip ? "XLSX/ZIP" : isLegacyOle ? "XLS ثنائي" : "PDF";
    throw new Error("محتوى الملف " + actualFormat + " وليس CSV نصيًا؛ غيّر الصيغة إلى CSV أو اختر الامتداد الصحيح.");
  }
}

export const MAX_IMPORT_FILE_BYTES = 100 * 1024 * 1024;
export const MAX_IMPORT_ROWS = 100_000;
export const MAX_IMPORT_COLUMNS = 100;
export const MAX_IMPORT_CELL_CHARS = 4_000;
export const UPLOAD_CHUNK_BYTES = 4 * 1024 * 1024;
export const PROCESSING_CHUNK_ROWS = 1_000;
export const MAX_ARCHIVE_EXPANSION_FACTOR = 10;

// Formula cached results are not trusted as fixed source values during import.
// The visible marker carries the source cell address until row validation rejects the row.
const XLSX_FORMULA_CELL_VALUE_PREFIX = "⟦صيغة Excel غير معتمدة: ";
const XLSX_FORMULA_CELL_VALUE_SUFFIX = "⟧";

function xlsxFormulaCellMarker(cellReference: string): string {
  return XLSX_FORMULA_CELL_VALUE_PREFIX + cellReference.toUpperCase() + XLSX_FORMULA_CELL_VALUE_SUFFIX;
}

function xlsxFormulaCellAddress(value: string): string | null {
  if (!value.startsWith(XLSX_FORMULA_CELL_VALUE_PREFIX) || !value.endsWith(XLSX_FORMULA_CELL_VALUE_SUFFIX)) return null;
  const address = value.slice(XLSX_FORMULA_CELL_VALUE_PREFIX.length, -XLSX_FORMULA_CELL_VALUE_SUFFIX.length);
  return /^[A-Z]{1,3}[1-9][0-9]*$/i.test(address) ? address.toUpperCase() : null;
}

export function isXlsxFormulaCellMarker(value: string): boolean {
  return xlsxFormulaCellAddress(value) !== null;
}

function sortJsonObjectKeys(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(sortJsonObjectKeys);
  if (value && typeof value === 'object') {
    const record = value as Record<string, unknown>;
    return Object.fromEntries(
      Object.keys(record).sort().map((key) => [key, sortJsonObjectKeys(record[key])]),
    );
  }
  return value;
}

/** Stable, recursively key-sorted JSON for fingerprints over persisted configuration. */
export function stableJsonStringify(value: unknown): string {
  const result = JSON.stringify(sortJsonObjectKeys(value));
  if (result === undefined) throw new Error('قيمة إعدادات الاستيراد غير قابلة للبصم.');
  return result;
}


/** Persist rows only for unverified chunks, except the final EOF row which may be missing if a prior run stopped after checkpointing the last chunk. */
export function shouldPersistParsedImportRow(
  chunkNumber: number,
  verifiedChunks: ReadonlySet<number>,
  finalizingCsv = false,
): boolean {
  return finalizingCsv || !verifiedChunks.has(chunkNumber);
}

export type VerifiedImportChunk = {
  chunk_number: number;
  byte_offset: number;
  byte_size: number;
  chunk_hash: string;
};

/**
 * Validate that the server's verified upload manifest is a contiguous prefix of this exact file.
 * A manifest with gaps, altered offsets, wrong chunk lengths or malformed hashes must not be
 * treated as resumable: doing so could skip missing bytes or overwrite rows under a false checkpoint.
 */
export function validateVerifiedImportChunkPrefix(
  chunks: VerifiedImportChunk[],
  fileSize: number,
  chunkSize: number = UPLOAD_CHUNK_BYTES,
): number[] {
  if (!Number.isSafeInteger(fileSize) || fileSize < 1 || fileSize > MAX_IMPORT_FILE_BYTES) {
    throw new Error('حجم الملف غير صالح لاستئناف الاستيراد.');
  }
  if (!Number.isSafeInteger(chunkSize) || chunkSize < 1 || chunkSize > MAX_IMPORT_FILE_BYTES) {
    throw new Error('حجم شريحة الرفع غير صالح.');
  }
  const totalChunks = Math.ceil(fileSize / chunkSize);
  if (chunks.length > totalChunks) throw new Error('سجل شرائح الاستيراد يحتوي على شرائح أكثر من حجم الملف.');
  const sorted = [...chunks].sort((a, b) => a.chunk_number - b.chunk_number);
  const verified: number[] = [];
  for (let index = 0; index < sorted.length; index += 1) {
    const chunk = sorted[index];
    const expectedOffset = index * chunkSize;
    const expectedSize = Math.min(chunkSize, fileSize - expectedOffset);
    if (chunk.chunk_number !== index) {
      throw new Error('تعذر الاستئناف الآمن: سجل الشرائح المحفوظة يحتوي فجوة عند الشريحة ' + index + '.');
    }
    if (chunk.byte_offset !== expectedOffset || chunk.byte_size !== expectedSize ||
        !/^[0-9a-f]{64}$/.test(chunk.chunk_hash)) {
      throw new Error('تعذر الاستئناف الآمن: بيانات الشريحة المحفوظة غير متطابقة عند الشريحة ' + index + '.');
    }
    verified.push(index);
  }
  return verified;
}

const SHA256_K = new Uint32Array([
  0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,
  0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,
  0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,
  0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,
  0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,
  0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,
  0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,
  0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2,
]);

function rotr(value: number, bits: number): number {
  return (value >>> bits) | (value << (32 - bits));
}

/** Incremental SHA-256 implementation avoids buffering a 100MB file just to fingerprint it. */
export class IncrementalSha256 {
  private state = new Uint32Array([0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19]);
  private buffer = new Uint8Array(64);
  private bufferLength = 0;
  private byteLength = 0n;
  private finished = false;

  update(input: Uint8Array): this {
    if (this.finished) throw new Error('SHA-256 digest is already finalized');
    this.byteLength += BigInt(input.byteLength);
    let offset = 0;
    if (this.bufferLength) {
      const take = Math.min(64 - this.bufferLength, input.length);
      this.buffer.set(input.subarray(0, take), this.bufferLength);
      this.bufferLength += take;
      offset += take;
      if (this.bufferLength === 64) {
        this.compress(this.buffer);
        this.bufferLength = 0;
      }
    }
    while (offset + 64 <= input.length) {
      this.compress(input.subarray(offset, offset + 64));
      offset += 64;
    }
    if (offset < input.length) {
      this.buffer.set(input.subarray(offset), 0);
      this.bufferLength = input.length - offset;
    }
    return this;
  }

  digestHex(): string {
    if (this.finished) throw new Error('SHA-256 digest can only be read once');
    const bits = this.byteLength * 8n;
    this.buffer[this.bufferLength++] = 0x80;
    if (this.bufferLength > 56) {
      this.buffer.fill(0, this.bufferLength);
      this.compress(this.buffer);
      this.bufferLength = 0;
    }
    this.buffer.fill(0, this.bufferLength, 56);
    const view = new DataView(this.buffer.buffer);
    view.setUint32(56, Number((bits >> 32n) & 0xffffffffn), false);
    view.setUint32(60, Number(bits & 0xffffffffn), false);
    this.compress(this.buffer);
    this.finished = true;
    return Array.from(this.state, (value) => value.toString(16).padStart(8, '0')).join('');
  }

  private compress(block: Uint8Array): void {
    const words = new Uint32Array(64);
    const view = new DataView(block.buffer, block.byteOffset, block.byteLength);
    for (let i = 0; i < 16; i += 1) words[i] = view.getUint32(i * 4, false);
    for (let i = 16; i < 64; i += 1) {
      const x = words[i - 15];
      const y = words[i - 2];
      const s0 = rotr(x, 7) ^ rotr(x, 18) ^ (x >>> 3);
      const s1 = rotr(y, 17) ^ rotr(y, 19) ^ (y >>> 10);
      words[i] = (words[i - 16] + s0 + words[i - 7] + s1) >>> 0;
    }
    let [a,b,c,d,e,f,g,h] = Array.from(this.state);
    for (let i = 0; i < 64; i += 1) {
      const sigma1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      const choice = (e & f) ^ (~e & g);
      const t1 = (h + sigma1 + choice + SHA256_K[i] + words[i]) >>> 0;
      const sigma0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      const majority = (a & b) ^ (a & c) ^ (b & c);
      const t2 = (sigma0 + majority) >>> 0;
      h = g; g = f; f = e; e = (d + t1) >>> 0;
      d = c; c = b; b = a; a = (t1 + t2) >>> 0;
    }
    const work = [a,b,c,d,e,f,g,h];
    for (let i = 0; i < 8; i += 1) this.state[i] = (this.state[i] + work[i]) >>> 0;
  }
}

export async function hashFileSha256(file: Blob, onProgress?: (processedBytes: number) => void): Promise<string> {
  const digest = new IncrementalSha256();
  for (let offset = 0; offset < file.size; offset += UPLOAD_CHUNK_BYTES) {
    const bytes = new Uint8Array(await file.slice(offset, Math.min(file.size, offset + UPLOAD_CHUNK_BYTES)).arrayBuffer());
    digest.update(bytes);
    onProgress?.(Math.min(file.size, offset + bytes.byteLength));
  }
  return digest.digestHex();
}

const ARABIC_DIACRITICS = /[\u0610-\u061A\u064B-\u065F\u0670\u06D6-\u06ED]/g;

function normalizeHeaderToken(value: string): string {
  return value
    .trim()
    .normalize("NFKC")
    .replace(/\u0640/g, "")
    .replace(ARABIC_DIACRITICS, "")
    .replace(/[أإآٱ]/g, "ا")
    .replace(/ى/g, "ي")
    .toLocaleLowerCase("ar")
    .replace(/[_-]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

const LEGACY_DEFAULT_SYNONYMS: Record<string, string> = {
  // Product identity and Onyx item columns.
  "رقم الصنف": "item_code",
  "الصنف": "item_code",
  "رمز الصنف": "item_code",
  "كود الصنف": "item_code",
  "رقم المنتج": "item_code",
  "رمز المنتج": "item_code",
  "الكود": "item_code",
  "item_code": "item_code",
  "product_code": "item_code",
  "base_unit_name": "unit",
  "اسم الوحدة الأساسية": "unit",
  "quantity_on_hand": "quantity",
  "رصيد المخزون": "quantity",
  "quantity_reserved": "reserved_quantity",
  "quantity_available": "available_quantity",
  "sku": "item_code",
  "code": "item_code",
  "اسم الصنف": "product_name",
  "اسم المنتج": "product_name",
  "المنتج": "product_name",
  "الاسم": "product_name",
  "name": "product_name",
  "product_name": "product_name",
  "الوحدة": "unit",
  "وحدة القياس": "unit",
  "الوحدة الأساسية": "unit",
  "unit": "unit",
  "الباركود": "barcode",
  "باركود": "barcode",
  "barcode": "barcode",
  "الفئة": "category_name",
  "التصنيف": "category_name",
  "category": "category_name",
  "description": "description",
  "الوصف": "description",
  "البيان": "description",

  // Inventory and 27-column Onyx order template fields.
  "المخزن": "warehouse_name",
  "اسم المخزن": "warehouse_name",
  "المستودع": "warehouse_name",
  "كود المخزن": "warehouse_code",
  "رقم المخزن": "warehouse_code",
  "warehouse": "warehouse_name",
  "warehouse_name": "warehouse_name",
  "warehouse_code": "warehouse_code",
  "الكمية": "quantity",
  "الرصيد": "quantity",
  "الرصيد الحالي": "quantity",
  "الرصيد الافتتاحي": "quantity",
  "رصيد أول المدة": "quantity",
  "رصيد المستودع": "quantity",
  "الرصيد بالمخزن": "quantity",
  "رصيد الكمية": "quantity",
  "الكمية المتبقية": "quantity",
  "تاريخ الرصيد": "as_of_date",
  "تاريخ المخزون": "as_of_date",
  "تاريخ الجرد": "as_of_date",
  "تاريخ التسوية": "as_of_date",
  "as_of_date": "as_of_date",
  "الكمية الفعلية": "quantity",
  "المخزون": "quantity",
  "qty": "quantity",
  "quantity": "quantity",
  "الكميات المتاحة": "available_quantity",
  "الكمية المتاحة": "available_quantity",
  "available_quantity": "available_quantity",
  "ك.المجانية": "free_quantity",
  "الكمية المجانية": "free_quantity",
  "free_quantity": "free_quantity",
  "الكمية المحجوزة": "reserved_quantity",
  "حجز الكميات": "reserve_quantities",
  "reserved_quantity": "reserved_quantity",
  "reserve_quantities": "reserve_quantities",
  "رقم الدفعة": "batch_number",
  "رقم التشغيلة": "batch_number",
  "batch_number": "batch_number",
  "تاريخ الانتهاء": "expiry_date",
  "الصلاحية": "expiry_date",
  "expiry_date": "expiry_date",
  "رقم المستفيد": "beneficiary_id",
  "beneficiary_id": "beneficiary_id",
  "مركز التكلفة": "cost_center",
  "cost_center": "cost_center",
  "المشروع": "project",
  "project": "project",
  "النشاط": "activity",
  "activity": "activity",
  "رقم عرض السعر": "quotation_number",
  "quotation_number": "quotation_number",
  "الوحدة العددية": "numeric_unit",
  "numeric_unit": "numeric_unit",
  "الخصم1": "discount_1",
  "الخصم2": "discount_2",
  "الخصم3": "discount_3",
  "discount_1": "discount_1",
  "discount_2": "discount_2",
  "discount_3": "discount_3",
  "نوع الخصم (1-نسبة، 2-مبلغ)": "discount_type",
  "نوع الخصم": "discount_type",
  "discount_type": "discount_type",
  "إلى تاريخ": "reservation_until",
  "حتى تاريخ": "reservation_until",
  "reservation_until": "reservation_until",
  "الطول": "length",
  "length": "length",
  "العرض": "width",
  "width": "width",
  "الارتفاع": "height",
  "height": "height",
  "العدد": "count",
  "count": "count",

  // Product price columns remain source data; they are not applied to the live price grid by import preview.
  "السعر": "price",
  "سعر البيع": "price",
  "price": "price",
  "السعر الأساسي": "base_price",
  "base_price": "base_price",
  "سعر جملة الجملة": "price_wholesale_of_wholesale",
  "جملة الجملة": "price_wholesale_of_wholesale",
  "سعر البيع جملة الجملة": "price_wholesale_of_wholesale",
  "سعر الجملة جملة": "price_wholesale_of_wholesale",
  "price_wholesale_of_wholesale": "price_wholesale_of_wholesale",
  "سعر الجملة": "price_wholesale",
  "سعر البيع جملة": "price_wholesale",
  "سعر البيع بالجملة": "price_wholesale",
  "البيع جملة": "price_wholesale",
  "price_wholesale": "price_wholesale",
  "سعر التجزئة": "price_retail",
  "سعر البيع تجزئة": "price_retail",
  "سعر البيع بالتجزئة": "price_retail",
  "البيع تجزئة": "price_retail",
  "price_retail": "price_retail",
  "التكلفة": "cost",
  "cost": "cost",
  "الإيراد": "revenue",
  "المبيعات": "sales",
  "sales": "sales",
  "revenue": "revenue",
  "التاريخ": "date",
  "date": "date",

  // Customer import aliases. Source tier is intentionally non-authoritative: the manager assigns the commercial tier in Nasr1.
  "العميل": "customer_code",
  "رقم العميل": "customer_code",
  "كود العميل": "customer_code",
  "رقم الزبون": "customer_code",
  "كود الزبون": "customer_code",
  "customer": "customer_code",
  "customer_code": "customer_code",
  "اسم العميل": "customer_name",
  "اسم الزبون": "customer_name",
  "customer_name": "customer_name",
  "اسم المؤسسة": "business_name",
  "اسم المنشأة": "business_name",
  "الاسم التجاري": "business_name",
  "business_name": "business_name",
  "اسم جهة الاتصال": "contact_name",
  "اسم المسؤول": "contact_name",
  "المسؤول": "contact_name",
  "contact_name": "contact_name",
  "رقم الهاتف": "phone",
  "رقم الجوال": "phone",
  "الهاتف": "phone",
  "الجوال": "phone",
  "الجوال الرئيسي": "phone",
  "mobile": "phone",
  "phone": "phone",
  "البريد الإلكتروني": "email",
  "البريد الالكتروني": "email",
  "الإيميل": "email",
  "email": "email",
  "العنوان": "address",
  "العنوان التفصيلي": "address",
  "address": "address",
  "الرقم الضريبي": "tax_number",
  "الرقم الضريبي للمنشأة": "tax_number",
  "tax_number": "tax_number",
  "فئة العميل": "source_customer_tier",
  "شريحة العميل": "source_customer_tier",
  "source_customer_tier": "source_customer_tier",

  // Supplier identity columns.
  "المورد": "supplier_code",
  "اسم المورد": "supplier_name",
  "اسم المورد التجاري": "supplier_name",
  "supplier_name": "supplier_name",
  "كود المورد": "supplier_code",
  "رقم المورد": "supplier_code",
  "supplier": "supplier_code",
  "supplier_code": "supplier_code",
  "مورد": "supplier_code",
  "vendor": "supplier_code",
  "vendor_code": "supplier_code",
  "vendor_name": "supplier_name",
  "vendor_company": "supplier_name",
  "حالة المورد": "supplier_status",
  "حالة الموردين": "supplier_status",
  "supplier_status": "supplier_status",
};

export const DEFAULT_SYNONYMS: Record<string, string> = {
  ...LEGACY_DEFAULT_SYNONYMS,
  ...Object.fromEntries(Object.entries(ONYX_PRO_HEADER_SYNONYMS).filter(([header, canonical]) =>
    !Object.prototype.hasOwnProperty.call(LEGACY_DEFAULT_SYNONYMS, header) ||
    LEGACY_DEFAULT_SYNONYMS[header] === canonical,
  )),
};

const NORMALIZED_DEFAULT_SYNONYMS = new Map(
  Object.entries(DEFAULT_SYNONYMS).map(([key, canonical]) => [normalizeHeaderToken(key), canonical]),
);

export function normalizeHeader(value: string, synonyms: Record<string, string> = DEFAULT_SYNONYMS): string {
  const cleaned = normalizeHeaderToken(value);
  const canonical = synonyms === DEFAULT_SYNONYMS
    ? NORMALIZED_DEFAULT_SYNONYMS.get(cleaned)
    : synonyms[cleaned] ?? Object.entries(synonyms).find(([key]) => normalizeHeaderToken(key) === cleaned)?.[1];

  return canonical ?? cleaned
    .replace(/[^\p{L}\p{N}_]/gu, "_")
    .replace(/_+/g, "_")
    .replace(/^_|_$/g, "");
}



export type ImportDatasetDetectionKind = "products" | "customers" | "suppliers" | "inventory" | "product_units" | "orders" | "pricing" | "ambiguous" | "unknown";
export type ImportDatasetDetection = {
  kind: ImportDatasetDetectionKind;
  matchedFields: string[];
};

export type MappedImportKind = "products" | "customers" | "suppliers" | "inventory" | "product_units";

/**
 * An explicit one-sheet import choice overrides header detection so a combined
 * product/stock worksheet can be staged once as Products and again as StockBalances.
 * Multi-sheet workbooks remain independently classified sheet-by-sheet.
 */
export function resolveImportApplicationKind(
  detectedKind: ImportDatasetDetectionKind,
  explicitKind: MappedImportKind | null,
  fallbackKind: MappedImportKind,
  worksheetCount: number,
): MappedImportKind {
  if (explicitKind && worksheetCount <= 1 &&
      (detectedKind === "products" || detectedKind === "inventory" || detectedKind === "suppliers" || detectedKind === "unknown")) {
    return explicitKind;
  }
  if (["products", "customers", "suppliers", "inventory", "product_units"].includes(detectedKind)) {
    return detectedKind as MappedImportKind;
  }
  return fallbackKind;
}

const IMPORT_MAPPING_FIELDS: Record<MappedImportKind, readonly string[]> = {
  products: [
    "item_code", "product_name", "unit", "barcode", "category_name", "description",
    "base_price", "price_wholesale_of_wholesale", "price_wholesale", "price_retail",
    "warehouse_code", "warehouse_name", "quantity", "available_quantity", "reserved_quantity",
  ],
  customers: [
    "customer_code", "business_name", "customer_name", "contact_name", "phone", "email",
    "address", "tax_number",
  ],
  suppliers: ["supplier_code", "supplier_name", "contact_name", "phone", "email", "address", "supplier_status"],
  inventory: [
    "item_code", "warehouse_code", "warehouse_name", "quantity", "available_quantity",
    "reserved_quantity", "as_of_date", "batch_number", "expiry_date",
  ],
  product_units: ["item_code", "unit_code", "unit_name", "conversion_factor", "is_base_unit"],
};

const REQUIRED_IMPORT_FIELDS: Record<MappedImportKind, readonly string[]> = {
  products: ["item_code", "product_name", "unit"],
  customers: ["customer_code"],
  suppliers: ["supplier_code", "supplier_name"],
  inventory: ["item_code", "quantity", "warehouse_code", "as_of_date"],
  product_units: ["item_code", "unit_code", "unit_name", "conversion_factor"],
};

/** Suggests only unambiguous canonical columns. A generic "price" is deliberately left unmapped. */
export function suggestImportColumnMapping(
  headers: readonly string[],
  kind: MappedImportKind,
  synonyms: Record<string, string> = DEFAULT_SYNONYMS,
): string[] {
  const allowed = new Set(IMPORT_MAPPING_FIELDS[kind]);
  return headers.map((header) => {
    const canonical = normalizeHeader(header, synonyms);
    return allowed.has(canonical) ? canonical : "";
  });
}

/** Rejects duplicate targets and incomplete keys before a staged import job can be created. */
export function validateImportColumnMapping(
  headers: readonly string[],
  mapping: readonly string[],
  kind: MappedImportKind,
): string[] {
  const errors: string[] = [];
  if (!headers.length || headers.length !== mapping.length) {
    return ["عدد تعيينات الأعمدة لا يطابق عدد أعمدة الملف."];
  }
  const allowed = new Set(IMPORT_MAPPING_FIELDS[kind]);
  const assigned = mapping.filter((field) => field !== "");
  for (const field of assigned) {
    if (!allowed.has(field)) errors.push("الحقل غير مسموح لهذا النوع: " + field);
  }
  const duplicates = [...new Set(assigned.filter((field, index) => assigned.indexOf(field) !== index))];
  for (const field of duplicates) errors.push("تم ربط أكثر من عمود بالحقل نفسه: " + field + "؛ اترك عمودًا واحدًا أو تجاهل الآخر.");
  const missing = REQUIRED_IMPORT_FIELDS[kind].filter((field) => !assigned.includes(field));
  if (kind === "customers" && !assigned.includes("business_name") && !assigned.includes("customer_name")) {
    missing.push("business_name أو customer_name");
  }
  if (kind === "inventory" && !assigned.includes("as_of_date")) missing.push("as_of_date");
  if (missing.length) errors.push("حقول إلزامية غير معيّنة: " + missing.join("، ") + ".");
  return [...new Set(errors)];
}


/** Routes complete exchange files before staging so unsupported entities cannot be misapplied. */
export function detectImportDatasetKind(
  headers: readonly string[],
  synonyms: Record<string, string> = DEFAULT_SYNONYMS,
): ImportDatasetDetection {
  const fields = [...new Set(headers
    .filter((header): header is string => typeof header === "string")
    .map((header) => normalizeHeader(header.replace(/^\uFEFF/, ""), synonyms))
    .filter(Boolean))].sort();
  const set = new Set(fields);
  const hasItemCode = set.has("item_code");
  const hasCustomerCode = set.has("customer_code");
  const hasSupplierIdentity = set.has("supplier_code") || set.has("supplier_name");
  const hasWarehouse = set.has("warehouse_code") || set.has("warehouse_name");
  const hasQuantity = set.has("quantity") || set.has("available_quantity");
  const productDetails = [
    "product_name", "unit", "category_name", "barcode", "description",
    "base_price", "price_wholesale_of_wholesale", "price_wholesale", "price_retail",
  ].filter((field) => set.has(field));
  const customerDetails = [
    "business_name", "customer_name", "contact_name", "phone", "email", "address", "tax_number",
  ].filter((field) => set.has(field));
  const inventoryDetails = [
    "warehouse_code", "warehouse_name", "quantity", "available_quantity", "reserved_quantity",
    "batch_number", "expiry_date", "movement_id", "movement_type",
  ].filter((field) => set.has(field));
  const hasInventoryMarkers = hasWarehouse || hasQuantity ||
    set.has("reserved_quantity") || set.has("batch_number") || set.has("expiry_date") ||
    set.has("movement_id") || set.has("external_movement_id") || set.has("movement_type");
  const hasOrderNumber = set.has("order_number") || set.has("external_order_number") || set.has("order_id");
  const hasOrderLineMarkers = [
    "quotation_number", "beneficiary_id", "reserve_quantities", "discount_1", "discount_2", "discount_3",
  ].some((field) => set.has(field));
  const hasPricingMarkers = set.has("price_list_code") || set.has("price_line_id") ||
    (set.has("price_level_code") && set.has("unit_price"));
  const hasProductUnitMarkers = set.has("unit_code") && set.has("unit_name") && set.has("conversion_factor");

  if (hasOrderNumber && (hasCustomerCode || hasItemCode || set.has("order_date"))) {
    return { kind: "orders", matchedFields: fields.filter((field) =>
      ["order_number", "external_order_number", "order_id", "customer_code", "item_code"].includes(field),
    ) };
  }
  if (hasSupplierIdentity && !hasItemCode && !hasCustomerCode) {
    return { kind: "suppliers", matchedFields: fields.filter((field) =>
      ["supplier_code", "supplier_name", "phone", "email", "address", "tax_number"].includes(field),
    ) };
  }
  if (hasItemCode && hasCustomerCode) {
    return { kind: "ambiguous", matchedFields: ["item_code", "customer_code"] };
  }
  if (hasItemCode && hasOrderLineMarkers) {
    return { kind: "orders", matchedFields: fields.filter((field) =>
      ["order_number", "external_order_number", "order_id", "customer_code", "item_code",
        "quotation_number", "beneficiary_id", "reserve_quantities", "discount_1", "discount_2", "discount_3"].includes(field),
    ) };
  }
  if (hasItemCode && hasProductUnitMarkers && !hasWarehouse && !hasPricingMarkers) {
    return { kind: "product_units", matchedFields: ["item_code", "unit_code", "unit_name", "conversion_factor"] };
  }
  if (hasPricingMarkers) {
    return { kind: "pricing", matchedFields: fields.filter((field) =>
      ["price_list_code", "price_line_id", "price_level_code", "product_code", "unit_price", "currency_code"].includes(field),
    ) };
  }
  if (hasCustomerCode && hasInventoryMarkers) {
    return { kind: "ambiguous", matchedFields: ["customer_code", ...inventoryDetails] };
  }
  if (hasCustomerCode) {
    return { kind: "customers", matchedFields: ["customer_code", ...customerDetails] };
  }
  if (set.has("movement_id") || set.has("external_movement_id") || set.has("movement_type")) {
    return { kind: "inventory", matchedFields: inventoryDetails };
  }
  if (hasInventoryMarkers && productDetails.filter((field) => field !== "barcode").length === 0) {
    return { kind: "inventory", matchedFields: inventoryDetails };
  }
  if (hasItemCode && productDetails.length > 0) {
    return { kind: "products", matchedFields: ["item_code", ...productDetails, ...inventoryDetails] };
  }
  if (hasInventoryMarkers) {
    return { kind: "inventory", matchedFields: inventoryDetails };
  }
  return { kind: "unknown", matchedFields: fields };
}

export type ParsedImportRow = {
  row_number: number;
  data: Record<string, unknown>;
  status: 'valid' | 'warning' | 'rejected';
  errors: string[];
};

export type ImportTransformation = {
  field: string;
  operation: 'trim' | 'lowercase' | 'uppercase' | 'remove_spaces' | 'normalize_arabic' | 'replace_literal' | 'to_number' | 'date_iso';
  from?: string;
  to?: string;
};

export type ImportValidationRule = {
  field: string;
  rule: 'required' | 'numeric' | 'integer' | 'min' | 'max' | 'enum' | 'min_length' | 'max_length' | 'safe_pattern';
  value?: string | number;
  values?: string[];
  message?: string;
};

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function isImportProfileFieldName(value: unknown): value is string {
  return typeof value === 'string' && /^[a-z][a-z0-9_]{0,79}$/.test(value);
}

function validateImportTransformationRule(
  value: unknown,
  index: number,
  supportedOperations: ReadonlySet<ImportTransformation['operation']>,
): void {
  if (!isPlainObject(value) || !isImportProfileFieldName(value.field) ||
    typeof value.operation !== 'string' ||
    !supportedOperations.has(value.operation as ImportTransformation['operation'])) {
    throw new Error('قاعدة تحويل رقم ' + (index + 1) + ' غير مدعومة. استخدم field وoperation من قائمة التحويلات المسموحة.');
  }

  if (value.operation !== 'replace_literal') return;
  if (typeof value.from === 'string' && value.from.length <= 200 &&
    typeof value.to === 'string' && value.to.length <= 200) return;
  throw new Error('قاعدة replace_literal تحتاج from وto نصيين لا يتجاوز كل منهما 200 حرف.');
}

const SAFE_IMPORT_PATTERN_CACHE = new Map<string, RegExp>();
const MAX_SAFE_IMPORT_PATTERN_INPUT_LENGTH = 2048;
const UNSAFE_IMPORT_PATTERN = /\\[1-9]|\(\?[=!<:]|\([^)]*[+*{][^)]*\)[+*{]|\([^)]*\|[^)]*\)[+*{]|(?:\.\*){2,}/;

function isUnsafeImportPattern(pattern: string): boolean {
  return UNSAFE_IMPORT_PATTERN.test(pattern);
}

function compileSafeImportPattern(pattern: unknown, field: string): RegExp {
  // Keep user-configurable expressions bounded and reject common exponential-backtracking forms.
  if (typeof pattern !== 'string' || pattern.length > 120 || isUnsafeImportPattern(pattern)) {
    throw new Error('نمط التحقق غير آمن أو طويل؛ استخدم نمطًا بسيطًا محدودًا.');
  }

  const cached = SAFE_IMPORT_PATTERN_CACHE.get(pattern);
  if (cached) return cached;
  try {
    // The pattern is length-bounded and screened above; this is the only allowed dynamic RegExp compilation path.
    // nosemgrep: javascript.lang.security.audit.detect-non-literal-regexp.detect-non-literal-regexp
    const compiled = new RegExp(pattern, 'u');
    if (SAFE_IMPORT_PATTERN_CACHE.size >= 256) {
      const oldest = SAFE_IMPORT_PATTERN_CACHE.keys().next().value;
      if (oldest !== undefined) SAFE_IMPORT_PATTERN_CACHE.delete(oldest);
    }
    SAFE_IMPORT_PATTERN_CACHE.set(pattern, compiled);
    return compiled;
  } catch {
    throw new Error('نمط التحقق ليس تعبيرًا صالحًا للحقل ' + field + '.');
  }
}

function validateSafeImportPattern(pattern: unknown, field: string): void {
  compileSafeImportPattern(pattern, field);
}
function validateImportValidationRule(
  value: unknown,
  index: number,
  supportedRules: ReadonlySet<ImportValidationRule['rule']>,
): void {
  if (!isPlainObject(value) || !isImportProfileFieldName(value.field) ||
    typeof value.rule !== 'string' || !supportedRules.has(value.rule as ImportValidationRule['rule'])) {
    throw new Error('قاعدة تحقق رقم ' + (index + 1) + ' غير مدعومة. استخدم field وrule من قائمة التحقق المسموحة.');
  }

  if (['min', 'max', 'min_length', 'max_length'].includes(value.rule)) {
    const limit = value.value;
    if (typeof limit !== 'number' || !Number.isFinite(limit) || limit < 0 || limit > 1_000_000_000) {
      throw new Error('قيمة الحد في قاعدة ' + value.rule + ' غير صالحة للحقل ' + value.field + '.');
    }
  }

  if (value.rule === 'enum') {
    const validValues = Array.isArray(value.values) && value.values.length <= 100 &&
      value.values.every((item) => typeof item === 'string' && item.length <= 200);
    if (!validValues) {
      throw new Error('قاعدة enum تحتاج قائمة نصية لا تتجاوز 100 قيمة.');
    }
  }

  if (value.rule === 'safe_pattern') validateSafeImportPattern(value.value, value.field);
}

/**
 * Validate a profile's declarative rules before processing any data.
 * These rules are data, never JavaScript expressions or executable code.
 */
export function validateImportProfileRules(transformations: unknown[], validations: unknown[]): void {
  const supportedOperations = new Set<ImportTransformation['operation']>([
    'trim', 'lowercase', 'uppercase', 'remove_spaces', 'normalize_arabic', 'replace_literal', 'to_number', 'date_iso',
  ]);
  transformations.forEach((rule, index) => validateImportTransformationRule(rule, index, supportedOperations));

  const supportedRules = new Set<ImportValidationRule['rule']>([
    'required', 'numeric', 'integer', 'min', 'max', 'enum', 'min_length', 'max_length', 'safe_pattern',
  ]);
  validations.forEach((rule, index) => validateImportValidationRule(rule, index, supportedRules));
}

function normalizeArabicValue(value: string): string {
  return value.toLocaleLowerCase('ar')
    .replace(/[\u0640]/g, '').replace(/\p{M}+/gu, '')
    .replace(/[أإآٱ]/g, 'ا')
    .replace(/ى/g, 'ي')
    .replace(/ة/g, 'ه')
    .replace(/\s+/g, ' ')
    .trim();
}

function toIsoDate(value: string): string | null {
  const input = value.trim();
  let year = 0; let month = 0; let day = 0;
  let match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(input);
  if (match) {
    year = Number(match[1]); month = Number(match[2]); day = Number(match[3]);
  } else {
    match = /^(\d{2})[/. -](\d{2})[/. -](\d{4})$/.exec(input);
    if (!match) return null;
    day = Number(match[1]); month = Number(match[2]); year = Number(match[3]);
  }
  const date = new Date(Date.UTC(year, month - 1, day));
  if (date.getUTCFullYear() !== year || date.getUTCMonth() !== month - 1 || date.getUTCDate() !== day) return null;
  return date.toISOString().slice(0, 10);
}



/**
 * Normalize numeric text without guessing whether a comma is a decimal or grouping mark.
 * Plain decimals and explicitly grouped values are accepted; ambiguous comma-only values fail closed.
 * Arabic-Indic/Persian digits and the Arabic decimal/thousands marks are normalized losslessly.
 */
function normalizeImportNumericValue(value: string): string | null {
  const hasArabicGroupingSeparator = value.includes("\u066c");
  const normalized = value.trim()
    .replace(/[٠-٩]/g, (digit) => String(digit.charCodeAt(0) - 0x0660))
    .replace(/[۰-۹]/g, (digit) => String(digit.charCodeAt(0) - 0x06f0))
    .replace(/\u2212/g, "-")
    .replace(/\u066b/g, ".")
    .replace(/\u066c/g, ",");

  if (/^-?[0-9]+(?:\.[0-9]+)?$/.test(normalized)) {
    return Number.isFinite(Number(normalized)) ? normalized : null;
  }

  const grouped = /^(-?)([0-9]{1,3}(?:,[0-9]{3})+)(\.[0-9]+)?$/.exec(normalized);
  if (!grouped || (!grouped[3] && !hasArabicGroupingSeparator)) return null;

  const canonical = grouped[1] + grouped[2].replace(/,/g, "") + (grouped[3] ?? "");
  return Number.isFinite(Number(canonical)) ? canonical : null;
}

function applyImportTransformation(data: Record<string, unknown>, errors: string[], rule: ImportTransformation): void {
  if (!(rule.field in data) || data[rule.field] == null || data[rule.field] === '') return;
  const value = String(data[rule.field]);
  switch (rule.operation) {
    case 'trim':
      data[rule.field] = value.trim();
      return;
    case 'lowercase':
      data[rule.field] = value.toLocaleLowerCase('ar');
      return;
    case 'uppercase':
      data[rule.field] = value.toLocaleUpperCase('ar');
      return;
    case 'remove_spaces':
      data[rule.field] = value.replace(/\s+/g, '');
      return;
    case 'normalize_arabic':
      data[rule.field] = normalizeArabicValue(value);
      return;
    case 'replace_literal':
      data[rule.field] = value.split(rule.from ?? '').join(rule.to ?? '');
      return;
    case 'to_number': {
      const normalized = normalizeImportNumericValue(value);
      if (normalized === null) {
        errors.push('تعذر تحويل الحقل ' + rule.field + ' إلى رقم صالح؛ راجع الفاصل العشري وفواصل الآلاف.');
        return;
      }
      data[rule.field] = normalized;
      return;
    }
    case 'date_iso': {
      const normalized = toIsoDate(value);
      if (!normalized) {
        errors.push('تعذر توحيد التاريخ في الحقل ' + rule.field + '؛ استخدم YYYY-MM-DD أو DD/MM/YYYY');
        return;
      }
      data[rule.field] = normalized;
      return;
    }
  }
}

function importValidationFailed(value: string, rule: ImportValidationRule): boolean {
  const normalizedNumeric = value !== '' ? normalizeImportNumericValue(value) : null;
  const numeric = normalizedNumeric === null ? Number.NaN : Number(normalizedNumeric);
  switch (rule.rule) {
    case 'required':
      return value.length === 0;
    case 'numeric':
      return value !== '' && normalizedNumeric === null;
    case 'integer':
      return value !== '' && (normalizedNumeric === null || !Number.isInteger(numeric));
    case 'min':
      return value !== '' && (normalizedNumeric === null || numeric < Number(rule.value));
    case 'max':
      return value !== '' && (normalizedNumeric === null || numeric > Number(rule.value));
    case 'enum':
      return value !== '' && !(rule.values ?? []).includes(value);
    case 'min_length':
      return value !== '' && value.length < Number(rule.value);
    case 'max_length':
      return value.length > Number(rule.value);
    case 'safe_pattern':
      return value !== '' && (value.length > MAX_SAFE_IMPORT_PATTERN_INPUT_LENGTH || !compileSafeImportPattern(rule.value, rule.field).test(value));
    default:
      return false;
  }
}

function appendImportValidationErrors(data: Record<string, unknown>, errors: string[], rules: unknown[]): void {
  for (const raw of rules) {
    const rule = raw as ImportValidationRule;
    const rawValue = data[rule.field];
    const value = rawValue == null ? '' : String(rawValue).trim();
    if (importValidationFailed(value, rule)) {
      errors.push(rule.message?.slice(0, 240) || ('قاعدة التحقق ' + rule.rule + ' فشلت للحقل ' + rule.field));
    }
  }
}

export function applyImportProfileRules(
  row: ParsedImportRow,
  transformations: unknown[] = [],
  validations: unknown[] = [],
): ParsedImportRow {
  const data = { ...row.data };
  const errors = [...row.errors];

  for (const raw of transformations) {
    applyImportTransformation(data, errors, raw as ImportTransformation);
  }

  appendImportValidationErrors(data, errors, validations);

  const uniqueErrors = [...new Set(errors)];
  return {
    ...row,
    data,
    errors: uniqueErrors,
    status: uniqueErrors.length ? 'rejected' : row.status,
  };
}

export function validateCsvRow(
  values: string[],
  headers: string[],
  rowNumber: number,
  matchingKey?: string,
  requiredFields: readonly string[] = [],
): ParsedImportRow {
  const data: Record<string, unknown> = {};
  const errors: string[] = [];
  if (values.length > MAX_IMPORT_COLUMNS) errors.push(`عدد الأعمدة يتجاوز ${MAX_IMPORT_COLUMNS}`);
  if (values.length > headers.length) errors.push('عدد خلايا الصف أكبر من عدد أعمدة العناوين');
  for (let index = 0; index < Math.min(headers.length, values.length); index += 1) {
    const header = headers[index];
    const value = values[index] ?? '';
    const formulaAddress = xlsxFormulaCellAddress(value);
    if (formulaAddress !== null) {
      const fieldLabel = header?.trim() || `رقم العمود ${index + 1}`;
      errors.push(`خلية Excel ${formulaAddress} في الحقل "${fieldLabel}" تحتوي على صيغة؛ لم نستخدم نتيجتها المحفوظة. استبدل الصيغة بقيمة ثابتة ثم أعد الاستيراد.`);
      continue;
    }
    if (!header) continue;
    if (value.length > MAX_IMPORT_CELL_CHARS) {
      errors.push(`الخلية ${headers[index]} تتجاوز ${MAX_IMPORT_CELL_CHARS} حرف`);
      continue;
    }
    // Keep all business/source identifiers as strings; never parse their leading zeros away.
    data[headers[index]] = value.trim();
  }
  const standardIdentityKeys = ['item_code', 'customer_code', 'supplier_code'];
  if (matchingKey) {
    if (!String(data[matchingKey] ?? '').trim()) {
      errors.push(`مفتاح المطابقة الإلزامي "${matchingKey}" مفقود أو فارغ`);
    }
  } else if (!standardIdentityKeys.some((field) => String(data[field] ?? '').trim().length > 0)) {
    errors.push('مفتاح الهوية التجاري مطلوب (رمز الصنف أو العميل أو المورد)');
  }
  // Profile-required values must be present in each row, not only in the header.
  // The matching-key branch above emits the more specific identity error for that field.
  for (const field of new Set(requiredFields)) {
    if (field === matchingKey) continue;
    const value = data[field];
    if (value === undefined || (typeof value === 'string' && value.trim() === '')) {
      errors.push(`الحقل الإلزامي "${field}" مفقود أو فارغ`);
    }
  }
  for (const field of ['quantity','revenue','price','cost']) {
    const value = data[field];
    if (value !== undefined && value !== '' &&
        (typeof value !== 'string' || normalizeImportNumericValue(value) === null)) {
      errors.push(`الحقل ${field} يجب أن يكون رقماً صالحاً أو استخدم فاصلًا عشريًا واضحًا`);
    }
  }
  return { row_number: rowNumber, data, status: errors.length ? 'rejected' : 'valid', errors };
}

export type CsvTextEncoding = "utf-8" | "utf-16le" | "utf-16be" | "windows-1256" | "windows-1252";
export type CsvDialect = {
  encoding: CsvTextEncoding;
  delimiter: string;
  bomBytes: number;
};

const CSV_DELIMITERS = [",", ";", "\t", "|"] as const;

function detectCsvDelimiter(sample: string): string {
  const directive = /^\uFEFF?sep=(,|;|\t|\|)\s*(?:\r\n|\r|\n|$)/i.exec(sample);
  if (directive) return directive[1];
  const rows: number[][] = [];
  let counts = [0, 0, 0, 0];
  let quoted = false;
  for (let index = 0; index < sample.length && rows.length < 16; index += 1) {
    const char = sample[index];
    const next = sample[index + 1];
    if (char === "\"" && quoted && next === "\"") {
      index += 1;
      continue;
    }
    if (char === "\"") {
      quoted = !quoted;
      continue;
    }
    if (!quoted) {
      const delimiterIndex = CSV_DELIMITERS.indexOf(char as typeof CSV_DELIMITERS[number]);
      if (delimiterIndex >= 0) counts[delimiterIndex] += 1;
      if (char === "\r" || char === "\n") {
        if (char === "\r" && next === "\n") index += 1;
        if (counts.some((count) => count > 0)) rows.push(counts);
        counts = [0, 0, 0, 0];
      }
    }
  }
  if (counts.some((count) => count > 0) && rows.length < 16) rows.push(counts);
  let bestDelimiter = ",";
  let bestScore = 0;
  for (let candidate = 0; candidate < CSV_DELIMITERS.length; candidate += 1) {
    const frequencies = new Map<number, number>();
    for (const row of rows) {
      const count = row[candidate];
      if (count > 0) frequencies.set(count, (frequencies.get(count) ?? 0) + 1);
    }
    let modeCount = 0;
    let modeFrequency = 0;
    for (const [count, frequency] of frequencies) {
      if (frequency > modeFrequency || (frequency === modeFrequency && count > modeCount)) {
        modeCount = count;
        modeFrequency = frequency;
      }
    }
    const score = modeFrequency * 100 + modeCount;
    if (modeCount > 0 && score > bestScore) {
      bestScore = score;
      bestDelimiter = CSV_DELIMITERS[candidate];
    }
  }
  return bestDelimiter;
}

/**
 * Detects common ERP CSV encodings and delimiters from a bounded file prefix.
 * UTF-8 is preferred; legacy Arabic exports fall back to Windows-1256 only when strict UTF-8 fails.
 */
export function detectCsvDialect(bytes: Uint8Array): CsvDialect {
  if (bytes.length === 0) throw new Error("ملف CSV فارغ.");
  let encoding: CsvTextEncoding = "utf-8";
  let bomBytes = 0;
  if (bytes.length >= 3 && bytes[0] === 0xef && bytes[1] === 0xbb && bytes[2] === 0xbf) {
    bomBytes = 3;
  } else if (bytes.length >= 2 && bytes[0] === 0xff && bytes[1] === 0xfe) {
    encoding = "utf-16le";
    bomBytes = 2;
  } else if (bytes.length >= 2 && bytes[0] === 0xfe && bytes[1] === 0xff) {
    encoding = "utf-16be";
    bomBytes = 2;
  } else {
    let evenNuls = 0;
    let oddNuls = 0;
    for (let index = 0; index < bytes.length; index += 1) {
      if (bytes[index] !== 0) continue;
      if (index % 2 === 0) evenNuls += 1;
      else oddNuls += 1;
    }
    const minimumNuls = Math.max(2, Math.floor(bytes.length / 16));
    if (oddNuls >= minimumNuls && oddNuls > evenNuls * 2) {
      encoding = "utf-16le";
    } else if (evenNuls >= minimumNuls && evenNuls > oddNuls * 2) {
      encoding = "utf-16be";
    } else {
      let validUtf8 = false;
      for (let trim = 0; trim <= Math.min(3, bytes.length); trim += 1) {
        try {
          new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, bytes.length - trim));
          validUtf8 = true;
          break;
        } catch {
          // Ignore only a possible incomplete sequence at the end of this bounded sample.
        }
      }
      if (!validUtf8) {
        const legacyText = new TextDecoder("windows-1256").decode(bytes);
        const arabicLetters = (legacyText.match(/[\u0621-\u064a\u0660-\u0669]/g) ?? []).length;
        encoding = arabicLetters >= 2 ? "windows-1256" : "windows-1252";
      }
    }
  }

  let sampleBytes = bytes.subarray(bomBytes);
  if ((encoding === "utf-16le" || encoding === "utf-16be") && sampleBytes.length % 2 !== 0) {
    sampleBytes = sampleBytes.subarray(0, sampleBytes.length - 1);
  }
  let decoded: string | null = null;
  const maximumTrim = encoding === "utf-8" ? Math.min(3, sampleBytes.length) : 0;
  for (let trim = 0; trim <= maximumTrim; trim += 1) {
    try {
      decoded = new TextDecoder(encoding, {
        fatal: encoding === "utf-8" || encoding.startsWith("utf-16"),
      }).decode(trim ? sampleBytes.subarray(0, sampleBytes.length - trim) : sampleBytes);
      break;
    } catch {
      // A sniffing prefix may end in the middle of a UTF-8 sequence; the streaming decoder reads the full file.
    }
  }
  if (decoded === null) {
    throw new Error("تعذر فك ترميز عينة CSV بأمان؛ احفظ الملف بترميز UTF-8 أو CSV عربي Windows-1256.");
  }
  return { encoding, delimiter: detectCsvDelimiter(decoded), bomBytes };
}

/** Stateful CSV parser with bounded cells, RFC4180 quoting, CRLF, and configurable ERP delimiters. */
export class StreamingCsvParser {
  private pending = "";
  private currentRow: string[] = [];
  private currentCell = "";
  private quoted = false;
  private afterQuote = false;
  private currentCellExceeded = false;
  private rowCount = 0;
  private delimiter: string;
  private firstNonEmptyRow = true;

  constructor(delimiter = ",") {
    if (!CSV_DELIMITERS.includes(delimiter as typeof CSV_DELIMITERS[number])) {
      throw new Error("فاصل CSV غير مدعوم.");
    }
    this.delimiter = delimiter;
  }

  private async emitRow(values: string[], onRow: (values: string[]) => void | Promise<void>): Promise<void> {
    if (!values.some((part) => part.trim() !== "")) return;
    if (this.firstNonEmptyRow) {
      this.firstNonEmptyRow = false;
      // The delimiter sniffer may already have selected the declared separator,
      // which splits Excel's sep directive into ["sep=", ""]. Reassemble this
      // one preamble row before deciding whether to suppress it.
      const directiveText = (values.length === 1 ? values[0] : values.join(this.delimiter)).trim();
      const directive = /^sep=(,|;|\t|\|)$/i.exec(directiveText);
      if (directive) {
        this.delimiter = directive[1];
        return;
      }
    }
    this.rowCount += 1;
    if (this.rowCount > MAX_IMPORT_ROWS + 1) {
      throw new Error("الملف يتجاوز حد " + MAX_IMPORT_ROWS + " صفاً");
    }
    await onRow(values);
  }

  async push(chunk: string, onRow: (values: string[]) => void | Promise<void>, final = false): Promise<void> {
    this.pending += chunk;
    let cursor = 0;
    const appendCellCharacter = (value: string) => {
      if (this.currentCellExceeded) return;
      this.currentCell += value;
      if (this.currentCell.length > MAX_IMPORT_CELL_CHARS) {
        this.currentCell = "";
        this.currentCellExceeded = true;
      }
    };
    const commitCell = () => {
      this.currentRow.push(this.currentCellExceeded ? "x".repeat(MAX_IMPORT_CELL_CHARS + 1) : this.currentCell);
      this.currentCell = "";
      this.currentCellExceeded = false;
      this.afterQuote = false;
    };

    for (; cursor < this.pending.length; cursor += 1) {
      const char = this.pending[cursor];
      const next = this.pending[cursor + 1];
      if (char === "\r" && next === undefined && !final && !this.quoted) break;
      // A quote at the end of a chunk may be either an escaped quote or a closing quote.
      // Keep it until the next chunk disambiguates it.
      if (char === "\"" && cursor + 1 === this.pending.length && !final) break;

      if (this.quoted) {
        if (char === "\"") {
          if (next === "\"") {
            appendCellCharacter("\"");
            cursor += 1;
            continue;
          }
          this.quoted = false;
          this.afterQuote = true;
          continue;
        }
        appendCellCharacter(char);
        continue;
      }

      if (this.afterQuote) {
        if (char === this.delimiter) {
          commitCell();
          continue;
        }
        if (char === "\n" || char === "\r") {
          if (char === "\r" && next === "\n") cursor += 1;
          commitCell();
          const values = this.currentRow;
          this.currentRow = [];
          await this.emitRow(values, onRow);
          continue;
        }
        throw new Error("ملف CSV يحتوي على أحرف بعد إغلاق علامة الاقتباس قبل الفاصل أو نهاية الصف.");
      }

      if (char === "\"") {
        if (this.currentCell.length > 0 || this.currentCellExceeded) {
          throw new Error("ملف CSV يحتوي على علامة اقتباس في منتصف خلية غير مقتبسة.");
        }
        this.quoted = true;
        continue;
      }

      if (char === this.delimiter) {
        commitCell();
        continue;
      }
      if (char === "\n" || char === "\r") {
        if (char === "\r" && next === "\n") cursor += 1;
        commitCell();
        const values = this.currentRow;
        this.currentRow = [];
        await this.emitRow(values, onRow);
        continue;
      }
      appendCellCharacter(char);
    }
    this.pending = this.pending.slice(cursor);
    if (final) {
      if (this.quoted) throw new Error("ملف CSV يحتوي على علامة اقتباس غير مغلقة");
      if (this.currentCell.length || this.currentCellExceeded || this.currentRow.length || this.pending.length) {
        this.currentCell += this.pending;
        this.pending = "";
        this.currentRow.push(this.currentCellExceeded ? "x".repeat(MAX_IMPORT_CELL_CHARS + 1) : this.currentCell);
        this.currentCell = "";
        this.currentCellExceeded = false;
        this.afterQuote = false;
        const values = this.currentRow;
        this.currentRow = [];
        await this.emitRow(values, onRow);
      }
    }
  }
}

/**
 * Mirrors public.is_valid_import_quality_date(text) exactly for the local DQS preview.
 * Empty/whitespace dates are treated as missing (not malformed); non-empty values
 * must be real calendar dates in one of the server-supported formats.
 */
function isValidImportQualityDate(raw: unknown): boolean {
  // Only NULL and an actual empty cell are missing; whitespace-only text is malformed input.
  if (raw === null || raw === undefined || raw === "") return true;
  const rawValue = String(raw);
  if (!rawValue.trim()) return false;
  const value = rawValue.trim();

  let year: number;
  let month: number;
  let day: number;

  const iso = /^([0-9]{4})-([0-9]{2})-([0-9]{2})$/.exec(value);
  if (iso) {
    year = Number(iso[1]);
    month = Number(iso[2]);
    day = Number(iso[3]);
  } else {
    const dayFirst = /^([0-9]{2})([/.-])([0-9]{2})\2([0-9]{4})$/.exec(value);
    if (!dayFirst) return false;
    day = Number(dayFirst[1]);
    month = Number(dayFirst[3]);
    year = Number(dayFirst[4]);
  }

  if (!Number.isInteger(year) || year < 1 || month < 1 || month > 12 || day < 1) return false;
  const leap = year % 400 === 0 || (year % 4 === 0 && year % 100 !== 0);
  const daysInMonth = month === 2 ? (leap ? 29 : 28)
    : [4, 6, 9, 11].includes(month) ? 30 : 31;
  return day <= daysInMonth;
}

export type QualityBreakdown = {
  completeness: number;
  validity: number;
  uniqueness: number;
  consistency: number;
  temporalReferentialIntegrity: number;
};
export type QualityResult = QualityBreakdown & { score: number; label: 'excellent' | 'acceptable' | 'warning' | 'rejected' };

export class DataQualityAccumulator {
  private total = 0;
  private completeFields = 0;
  private requiredFieldCount = 0;
  private validRows = 0;
  private consistentRows = 0;
  private temporalReferentialRows = 0;
  private readonly keys = new Set<string>();

  constructor(private readonly requiredColumns: string[], private readonly matchingKey: string) {}

  add(row: ParsedImportRow): void {
    this.total += 1;
    this.requiredFieldCount += Math.max(this.requiredColumns.length, 1);
    const required = this.requiredColumns.length ? this.requiredColumns : [this.matchingKey];
    this.completeFields += required.filter((field) => String(row.data[field] ?? '').trim() !== '').length;
    if (row.status === 'valid') this.validRows += 1;

    const key = String(row.data[this.matchingKey] ?? '').trim();
    if (key) this.keys.add(key);

    // Keep this set in parity with public.calculate_import_job_quality(uuid) in PostgreSQL.
    const numericFields = ['quantity','revenue','price'];
    const consistent = numericFields.every((field) => {
      const value = row.data[field];
      // PostgreSQL ->> stringifies JSON numeric scalars; NULL and empty text are both unscored.
      if (value === undefined || value === null || value === '') return true;
      return /^-?[0-9]+([.][0-9]+)?$/.test(String(value));
    });
    if (consistent) this.consistentRows += 1;

    // Keep exact parity with public.is_valid_import_quality_date(text), including leap years and whitespace.
    const dateOkay = isValidImportQualityDate(row.data.date);
    if (dateOkay) this.temporalReferentialRows += 1;
  }

  result(): QualityResult {
    const pct = (value: number) => this.total ? (value / this.total) * 100 : 0;
    // The server treats an explicitly empty required_columns list as unconstrained completeness.
    const completeness = !this.total ? 0 : this.requiredColumns.length === 0
      ? 100
      : (this.completeFields / Math.max(this.requiredFieldCount, 1)) * 100;
    const validity = pct(this.validRows);
    const uniqueness = this.total ? (this.keys.size / this.total) * 100 : 0;
    const consistency = pct(this.consistentRows);
    const temporalReferentialIntegrity = pct(this.temporalReferentialRows);
    const score = Math.max(0, Math.min(100, Math.round((completeness + validity + uniqueness + consistency + temporalReferentialIntegrity) / 5)));
    const label = score >= 90 ? 'excellent' : score >= 75 ? 'acceptable' : score >= 50 ? 'warning' : 'rejected';
    return { score, label, completeness, validity, uniqueness, consistency, temporalReferentialIntegrity };
  }
}

export function chooseImportStatus(score: number): 'completed' | 'manual_review' | 'rejected' {
  if (!Number.isFinite(score) || score < 50) return 'rejected';
  if (score < 75) return 'manual_review';
  return 'completed';
}


type XlsxZipEntry = {
  name: string;
  flags: number;
  compressionMethod: number;
  crc32: number;
  compressedSize: number;
  uncompressedSize: number;
  localHeaderOffset: number;
};

const XLSX_CRC32_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let index = 0; index < table.length; index += 1) {
    let value = index;
    for (let bit = 0; bit < 8; bit += 1) {
      value = (value & 1) !== 0 ? (value >>> 1) ^ 0xedb88320 : value >>> 1;
    }
    table[index] = value >>> 0;
  }
  return table;
})();

function updateXlsxCrc32(crc: number, bytes: Uint8Array): number {
  let value = crc >>> 0;
  for (let index = 0; index < bytes.length; index += 1) {
    value = XLSX_CRC32_TABLE[(value ^ bytes[index]) & 0xff] ^ (value >>> 8);
  }
  return value >>> 0;
}

const MAX_XLSX_ENTRY_COUNT = 10_000;
const MAX_XLSX_EXPANDED_BYTES = MAX_IMPORT_FILE_BYTES;
const MAX_XLSX_WORKBOOK_XML_BYTES = 1 * 1024 * 1024;
const MAX_XLSX_RELATIONSHIPS_XML_BYTES = 2 * 1024 * 1024;
const MAX_XLSX_STYLES_XML_BYTES = 4 * 1024 * 1024;
const MAX_XLSX_SHARED_STRINGS_XML_BYTES = 16 * 1024 * 1024;
const MAX_XLSX_SHARED_STRING_COUNT = 250_000;
const MAX_XLSX_SHARED_STRING_CHARS = 4_000_000;

function isValidXlsxXml10Character(codePoint: number): boolean {
  return Number.isInteger(codePoint) && (
    codePoint === 0x09 || codePoint === 0x0a || codePoint === 0x0d ||
    (codePoint >= 0x20 && codePoint <= 0xd7ff) ||
    (codePoint >= 0xe000 && codePoint <= 0xfffd) ||
    (codePoint >= 0x10000 && codePoint <= 0x10ffff)
  );
}

function assertValidXlsxXml10Text(value: string): void {
  for (const character of value) {
    if (!isValidXlsxXml10Character(character.codePointAt(0) ?? -1)) {
      throw new Error("ملف XLSX يحتوي على محرف خارج نطاق XML 1.0.");
    }
  }
}

/**
 * Removes XML comments and converts CDATA sections to escaped text before
 * the bounded worksheet tokenizer sees markup. The carry buffer preserves
 * markers split across decompressor chunks; no worksheet-sized string is built.
 */
function createXlsxXmlMarkupFilter(): (chunk: string, final?: boolean) => string {
  let mode: "text" | "comment" | "cdata" | "processing-instruction" = "text";
  let carry = "";
  let insideTag = false;
  let quote: "'" | '"' | null = null;

  const escapeXmlText = (value: string): string =>
    value.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

  const appendNormalText = (value: string): string => {
    for (const character of value) {
      if (quote !== null) {
        if (character === quote) quote = null;
      } else if (insideTag) {
        if (character === "'" || character === '"') quote = character;
        else if (character === ">") insideTag = false;
      } else if (character === "<") {
        insideTag = true;
      }
    }
    return value;
  };

  return (chunk: string, final = false): string => {
    assertValidXlsxXml10Text(chunk);
    const input = carry + chunk;
    carry = "";
    let cursor = 0;
    let output = "";

    while (cursor < input.length) {
      if (mode === "processing-instruction") {
        const end = input.indexOf("?>", cursor);
        if (end < 0) {
          cursor = Math.max(cursor, input.length - 1);
          break;
        }
        cursor = end + 2;
        mode = "text";
        continue;
      }

      if (mode === "comment") {
        const end = input.indexOf("-->", cursor);
        if (end < 0) {
          const safeEnd = Math.max(cursor, input.length - 2);
          const body = input.slice(cursor, safeEnd);
          if (body.includes("--")) throw new Error("تعليق XML في ملف XLSX يحتوي على تسلسل -- غير صالح.");
          cursor = safeEnd;
          break;
        }
        const body = input.slice(cursor, end);
        if (body.includes("--")) throw new Error("تعليق XML في ملف XLSX يحتوي على تسلسل -- غير صالح.");
        cursor = end + 3;
        mode = "text";
        continue;
      }

      if (mode === "cdata") {
        const end = input.indexOf("]]>", cursor);
        if (end < 0) {
          const safeEnd = Math.max(cursor, input.length - 2);
          output += escapeXmlText(input.slice(cursor, safeEnd));
          cursor = safeEnd;
          break;
        }
        output += escapeXmlText(input.slice(cursor, end));
        cursor = end + 3;
        mode = "text";
        continue;
      }

      const commentStart = input.indexOf("<!--", cursor);
      const cdataStart = input.indexOf("<![CDATA[", cursor);
      const processingInstructionStart = input.indexOf("<?", cursor);
      const doctypeStart = input.indexOf("<!DOCTYPE", cursor);
      const entityStart = input.indexOf("<!ENTITY", cursor);
      const structuralStarts = [commentStart, cdataStart, processingInstructionStart]
        .filter((index) => index >= 0);
      const nextMarkupStart = structuralStarts.length ? Math.min(...structuralStarts) : -1;
      if ((doctypeStart >= 0 && (nextMarkupStart < 0 || doctypeStart < nextMarkupStart)) ||
          (entityStart >= 0 && (nextMarkupStart < 0 || entityStart < nextMarkupStart))) {
        throw new Error("تعريفات DTD وXML entities غير مسموحة في ملفات XLSX.");
      }

      let start = -1;
      let nextMode: "comment" | "cdata" | "processing-instruction" | null = null;
      if (commentStart >= 0 && (cdataStart < 0 || commentStart < cdataStart) &&
          (processingInstructionStart < 0 || commentStart < processingInstructionStart)) {
        start = commentStart;
        nextMode = "comment";
      } else if (cdataStart >= 0 && (processingInstructionStart < 0 || cdataStart < processingInstructionStart)) {
        start = cdataStart;
        nextMode = "cdata";
      } else if (processingInstructionStart >= 0) {
        start = processingInstructionStart;
        nextMode = "processing-instruction";
      }

      if (start < 0 || nextMode === null) {
        const safeEnd = final ? input.length : Math.max(cursor, input.length - 8);
        const segment = input.slice(cursor, safeEnd);
        if (segment.includes("-->") || segment.includes("]]>")) {
          throw new Error("محدد نهاية تعليق أو CDATA غير متوقع في XML الخاص بملف XLSX.");
        }
        output += appendNormalText(segment);
        cursor = safeEnd;
        break;
      }

      const segment = input.slice(cursor, start);
      if (segment.includes("-->") || segment.includes("]]>")) {
        throw new Error("محدد نهاية تعليق أو CDATA غير متوقع في XML الخاص بملف XLSX.");
      }
      output += appendNormalText(segment);
      if (insideTag || quote !== null) {
        throw new Error("تعليق XML أو CDATA داخل خاصية XML غير صالح في ملف XLSX.");
      }

      mode = nextMode;
      cursor = start + (nextMode === "comment" ? 4 : nextMode === "cdata" ? 9 : 2);
    }

    carry = input.slice(cursor);
    if (final && (mode !== "text" || carry.length > 0)) {
      throw new Error("ملف XLSX يحتوي على تعليق XML أو CDATA غير مكتمل.");
    }
    return output;
  };
}

function filterXlsxXmlMarkup(value: string): string {
  const filter = createXlsxXmlMarkupFilter();
  return filter(value, true);
}

function decodeXlsxXmlText(value: string): string {
  const decoded = value.replace(/&([^;]*);/g, (_whole, entity: string) => {
    switch (entity) {
      case "lt": return "<";
      case "gt": return ">";
      case "quot": return '"';
      case "apos": return "'";
      case "amp": return "&";
      default: {
        let codePoint: number;
        if (/^#x[0-9a-f]+$/i.test(entity)) {
          codePoint = Number.parseInt(entity.slice(2), 16);
        } else if (/^#[0-9]+$/.test(entity)) {
          codePoint = Number.parseInt(entity.slice(1), 10);
        } else {
          throw new Error("ملف XLSX يحتوي على كيان XML غير معروف أو غير مدعوم.");
        }
        if (!isValidXlsxXml10Character(codePoint)) {
          throw new Error("ملف XLSX يحتوي على مرجع محرف خارج نطاق XML 1.0.");
        }
        return String.fromCodePoint(codePoint);
      }
    }
  });
  const unparsedText = value.replace(/&([^;]*);/g, "");
  if (unparsedText.includes("&")) {
    throw new Error("ملف XLSX يحتوي على علامة كيان XML غير مكتملة أو غير مهروبة.");
  }
  assertValidXlsxXml10Text(decoded);
  return decoded;
}

function xlsxAttribute(attributes: string, name: string): string | null {
  // XML permits either quote style for attribute values. ERP-generated OOXML
  // files are not required to serialize every attribute with double quotes.
  const pattern = /(?:^|\s)([A-Za-z_][A-Za-z0-9_.:-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')/g;
  let match: RegExpExecArray | null;
  let value: string | null = null;
  while ((match = pattern.exec(attributes))) {
    if (match[1] !== name) continue;
    if (value !== null) throw new Error("ملف XLSX يحتوي على خاصية XML مكررة: " + name);
    value = decodeXlsxXmlText(match[2] ?? match[3] ?? "");
  }
  return value;
}

function xlsxElementText(xml: string, tagName: string): string | null {
  if (tagName !== 'v') return null;
  const match = /<v\b[^>]*>([\s\S]*?)<\/v\s*>/i.exec(xml);
  return match ? decodeXlsxXmlText(match[1].replace(/<[^>]*>/g, '')) : null;
}

function xlsxTextRuns(xml: string): string {
  const parts: string[] = [];
  const pattern = /<t\b[^>]*>([\s\S]*?)<\/t\s*>/g;
  let match: RegExpExecArray | null;
  while ((match = pattern.exec(xml))) parts.push(decodeXlsxXmlText(match[1]));
  return parts.join('');
}

function parseXlsxCellReference(cellReference: string): { columnIndex: number; rowNumber: number } {
  const match = /^([A-Z]{1,3})([1-9][0-9]*)$/i.exec(cellReference);
  if (!match) throw new Error('ملف XLSX يحتوي على مرجع خلية غير صالح.');
  let columnIndex = 0;
  for (const character of match[1].toUpperCase()) columnIndex = columnIndex * 26 + character.charCodeAt(0) - 64;
  const rowNumber = Number(match[2]);
  if (!Number.isSafeInteger(rowNumber) || rowNumber > 1_048_576) {
    throw new Error('ملف XLSX يحتوي على رقم صف خارج الحدود القياسية.');
  }
  return { columnIndex: columnIndex - 1, rowNumber };
}


/**
 * Validate the bounded inner XML fragment of one worksheet row before extracting cells.
 * The row tokenizer is intentionally lightweight; this lexical stack prevents malformed
 * or nested cell markup from being silently skipped by the cell regular expression.
 */
function assertWellFormedXlsxRowFragment(rowXml: string): number {
  const stack: string[] = [];
  let cellCount = 0;
  let tagCount = 0;
  let cursor = 0;

  while (cursor < rowXml.length) {
    const start = rowXml.indexOf("<", cursor);
    if (start < 0) break;

    let end = start + 1;
    let quote: "'" | '"' | null = null;
    for (; end < rowXml.length; end += 1) {
      const character = rowXml[end];
      if (quote !== null) {
        if (character === quote) quote = null;
        continue;
      }
      if (character === "'" || character === '"') {
        quote = character;
        continue;
      }
      if (character === ">") break;
    }
    if (end >= rowXml.length || quote !== null) {
      throw new Error("مقطع XML داخل صف XLSX يحتوي على وسم غير مكتمل.");
    }

    const token = rowXml.slice(start + 1, end).trim();
    if (!token || token.startsWith("!") || token.startsWith("?")) {
      throw new Error("مقطع XML داخل صف XLSX يحتوي على إعلان غير مدعوم.");
    }

    if (token.startsWith("/")) {
      const closingName = token.slice(1);
      if (!/^[A-Za-z_][A-Za-z0-9_.:-]*$/.test(closingName) || stack.pop() !== closingName) {
        throw new Error("مقطع XML داخل صف XLSX يحتوي على إغلاق وسوم غير متطابق.");
      }
    } else {
      const selfClosing = /\/\s*$/.test(token);
      const openingText = selfClosing ? token.replace(/\/\s*$/, "").trim() : token;
      const opening = /^([A-Za-z_][A-Za-z0-9_.:-]*)(?:\s|$)/.exec(openingText);
      if (!opening) {
        throw new Error("مقطع XML داخل صف XLSX يحتوي على اسم وسم غير صالح.");
      }
      const tagName = opening[1];
      const normalizedTagName = tagName.toLocaleLowerCase("en");
      const localTagName = normalizedTagName.slice(normalizedTagName.lastIndexOf(":") + 1);
      if (localTagName === "row" && normalizedTagName !== "row") {
        throw new Error("اسم عنصر الصف في XLSX يستخدم بادئة namespace غير مدعومة؛ تم رفض الورقة بدل تجاهل صفوفها.");
      }
      if (localTagName === "c" && normalizedTagName !== "c") {
        throw new Error("اسم عنصر الخلية في XLSX يستخدم بادئة namespace غير مدعومة؛ تم رفض الصف بدل إسقاط الخلية.");
      }
      if (normalizedTagName === "row") {
        throw new Error("صف XLSX يحتوي على صف متداخل؛ تم رفض الملف لمنع تغيير حدود السجلات.");
      }
      if (normalizedTagName === "c") {
        if (stack.length > 0) {
          throw new Error("خلية XLSX متداخلة داخل عنصر آخر؛ تم رفض الملف لمنع إسقاط الخلايا.");
        }
        cellCount += 1;
      }
      if (!selfClosing) {
        stack.push(tagName);
        if (stack.length > 64) {
          throw new Error("عمق عناصر XML داخل صف XLSX تجاوز الحد الآمن.");
        }
      }
    }

    tagCount += 1;
    if (tagCount > 20_000) {
      throw new Error("عدد عناصر XML داخل صف XLSX تجاوز الحد الآمن.");
    }
    cursor = end + 1;
  }

  if (stack.length > 0) {
    throw new Error("صف XLSX انتهى قبل إغلاق جميع عناصر XML الداخلية.");
  }
  return cellCount;
}

function parseXlsxSharedStrings(xml: string): string[] {
  const values: string[] = [];
  const pattern = /<si\b[^>]*>([\s\S]*?)<\/si\s*>/g;
  let totalCharacters = 0;
  let match: RegExpExecArray | null;
  while ((match = pattern.exec(xml))) {
    if (values.length >= MAX_XLSX_SHARED_STRING_COUNT) {
      throw new Error("جدول النصوص المشتركة في XLSX يتجاوز حد 250,000 قيمة؛ قسّم المصنف إلى ملفات أصغر.");
    }
    const value = xlsxTextRuns(match[1]);
    totalCharacters += value.length;
    if (totalCharacters > MAX_XLSX_SHARED_STRING_CHARS) {
      throw new Error("إجمالي النصوص المشتركة في XLSX يتجاوز حد الذاكرة الآمن البالغ 4,000,000 محرف.");
    }
    values.push(value);
  }
  return values;
}

export type XlsxStyles = { numberFormats: Map<number, string>; cellStyleFormats: number[] };

type XlsxStyleSectionName = "numFmts" | "cellXfs";

type XlsxStyleSection = {
  attributes: string;
  content: string;
};

/** Read one bounded style-table section without silently accepting duplicate or truncated sections. */
function readUniqueXlsxStyleSection(xml: string, name: XlsxStyleSectionName): XlsxStyleSection | null {
  const openingPattern = new RegExp("<" + name + "\\b([^>]*)>", "gi");
  const opening = openingPattern.exec(xml);
  const closingPattern = new RegExp("</" + name + "\\s*>", "gi");
  const closing = closingPattern.exec(xml);

  if (!opening) {
    if (closing) throw new Error("جدول أنماط XLSX يحتوي على قسم " + name + " غير مكتمل.");
    return null;
  }
  if (openingPattern.exec(xml)) {
    throw new Error("جدول أنماط XLSX يحتوي على قسم " + name + " مكرر.");
  }

  const rawAttributes = opening[1];
  const selfClosing = /\/\s*$/.test(rawAttributes);
  const attributes = selfClosing ? rawAttributes.replace(/\/\s*$/, "") : rawAttributes;
  if (selfClosing) {
    if (closing) throw new Error("جدول أنماط XLSX يحتوي على قسم " + name + " غير مكتمل.");
    return { attributes, content: "" };
  }

  if (!closing || closing.index < opening.index + opening[0].length || closingPattern.exec(xml)) {
    throw new Error("جدول أنماط XLSX يحتوي على قسم " + name + " غير مكتمل أو مكرر.");
  }
  return {
    attributes,
    content: xml.slice(opening.index + opening[0].length, closing.index),
  };
}

/** Validate optional SpreadsheetML count attributes against entries actually parsed. */
function assertXlsxStyleSectionCount(
  section: XlsxStyleSection,
  name: XlsxStyleSectionName,
  actualCount: number,
): void {
  const countAttributePresent = /(?:^|\s)count\s*=/.test(section.attributes);
  if (!countAttributePresent) return;
  const rawCount = xlsxAttribute(section.attributes, "count");
  if (rawCount === null || !/^\d+$/.test(rawCount)) {
    throw new Error("جدول أنماط XLSX يحتوي على عدد عناصر غير صالح في القسم " + name + ".");
  }
  const declaredCount = Number(rawCount);
  if (!Number.isSafeInteger(declaredCount) || declaredCount !== actualCount) {
    throw new Error("جدول أنماط XLSX لا يطابق عدد العناصر المعلن في القسم " + name + ".");
  }
}

function parseXlsxStyles(xml: string): XlsxStyles {
  const numberFormats = new Map<number, string>();
  const customFormatSection = readUniqueXlsxStyleSection(xml, "numFmts");
  const customFormats = customFormatSection?.content ?? "";
  const formatPattern = /<numFmt\b([^>]*?)\/?\s*>/g;
  let match: RegExpExecArray | null;
  while ((match = formatPattern.exec(customFormats))) {
    const rawId = xlsxAttribute(match[1], 'numFmtId');
    const code = xlsxAttribute(match[1], 'formatCode');
    if (rawId === null || !/^\d+$/.test(rawId) || code === null) {
      throw new Error("جدول أنماط XLSX يحتوي على تعريف صيغة رقمية ناقص أو غير صالح.");
    }
    const id = Number(rawId);
    if (!Number.isSafeInteger(id) || id > 65_535 || numberFormats.has(id)) {
      throw new Error("جدول أنماط XLSX يحتوي على معرف صيغة رقمية غير صالح أو مكرر.");
    }
    numberFormats.set(id, code);
  }
  if (customFormatSection) {
    assertXlsxStyleSectionCount(customFormatSection, "numFmts", numberFormats.size);
  }

  const cellXfsSection = readUniqueXlsxStyleSection(xml, "cellXfs");
  const xfs = cellXfsSection?.content ?? "";
  const cellStyleFormats: number[] = [];
  const xfPattern = /<xf\b([^>]*?)\/?\s*>/g;
  while ((match = xfPattern.exec(xfs))) {
    const rawId = xlsxAttribute(match[1], 'numFmtId');
    if (rawId !== null && !/^\d+$/.test(rawId)) {
      throw new Error("جدول أنماط XLSX يحتوي على معرف تنسيق خلية غير رقمي.");
    }
    const id = rawId === null ? 0 : Number(rawId);
    if (!Number.isSafeInteger(id) || id < 0 || id > 65_535) {
      throw new Error("جدول أنماط XLSX يحتوي على معرف تنسيق خلية خارج النطاق.");
    }
    cellStyleFormats.push(id);
  }
  if (cellXfsSection) {
    assertXlsxStyleSectionCount(cellXfsSection, "cellXfs", cellStyleFormats.length);
  }

  return { numberFormats, cellStyleFormats };
}
function excelSerialToIso(value: string, date1904: boolean): string {
  const serial = Number(value);
  if (!Number.isFinite(serial) || serial < 0 || serial > 2_958_465) return value;
  const days = date1904 ? serial - 24_107 : serial - (serial < 60 ? 25_568 : 25_569);
  const date = new Date(Math.round(days * 86_400_000));
  if (!Number.isFinite(date.getTime())) return value;
  const iso = date.toISOString();
  return serial % 1 === 0 ? iso.slice(0, 10) : iso.replace(/\.000Z$/, 'Z');
}

function resolveXlsxCellStyleIndex(rawStyleIndex: string | null, styles: XlsxStyles): number {
  if (rawStyleIndex === null) return 0;
  if (!/^\d+$/.test(rawStyleIndex)) {
    throw new Error("خلية XLSX تشير إلى فهرس تنسيق غير صالح؛ تم رفض الملف بدل إسقاط تنسيقها بصمت.");
  }
  const styleIndex = Number(rawStyleIndex);
  const hasImplicitDefaultStyle = styleIndex === 0 && styles.cellStyleFormats.length === 0;
  if (
    !Number.isSafeInteger(styleIndex) ||
    styleIndex < 0 ||
    (!hasImplicitDefaultStyle && styleIndex >= styles.cellStyleFormats.length)
  ) {
    throw new Error("خلية XLSX تشير إلى فهرس تنسيق غير موجود؛ تم رفض الملف بدل تجاهل تنسيقها بصمت.");
  }
  return styleIndex;
}

export function formatXlsxNumber(value: string, styleIndex: number, styles: XlsxStyles, date1904: boolean): string {
  const numFmtId = styles.cellStyleFormats[styleIndex] ?? 0;
  const customCode = styles.numberFormats.get(numFmtId);
  const builtInDate = (numFmtId >= 14 && numFmtId <= 22) || (numFmtId >= 45 && numFmtId <= 47);
  const customDate = Boolean(customCode && /[ymd]/i.test(customCode.replace(/"[^"]*"|\[[^\]]*\]/g, '')));
  if (builtInDate || customDate) return excelSerialToIso(value, date1904);
  if (customCode && /^0+$/.test(customCode) && /^\d+$/.test(value)) return value.padStart(customCode.length, '0');
  return value;
}

export function resolveXlsxSheetPath(target: string): string {
  if (!target || target.length > 1024 || target.includes("\\") || target.includes("\0") ||
      target.includes("?") || target.includes("#")) {
    throw new Error("مسار ورقة XLSX غير صالح.");
  }

  // OPC part names are package-root paths. A relative worksheet target is resolved
  // from /xl/workbook.xml; absolute targets are resolved from the package root.
  const pathSegments = target.startsWith("/")
    ? target.slice(1).split("/")
    : ["xl", ...target.split("/")];
  const resolved: string[] = [];
  for (const segment of pathSegments) {
    if (!segment || segment === ".") continue;
    if (segment === "..") {
      if (resolved.length === 0) {
        throw new Error("علاقة ورقة XLSX تحاول الخروج من جذر حزمة ZIP.");
      }
      resolved.pop();
      continue;
    }
    if (segment.includes(":")) {
      throw new Error("URI خارجي أو مسار قرص غير مسموح في علاقة ورقة XLSX.");
    }
    resolved.push(segment);
  }
  if (resolved.length === 0) throw new Error("مسار ورقة XLSX فارغ بعد التطبيع.");
  return resolved.join("/");
}

async function readXlsxBlobArrayBuffer(blob: Blob): Promise<ArrayBuffer> {
  const nativeArrayBuffer = (blob as Blob & { arrayBuffer?: () => Promise<ArrayBuffer> }).arrayBuffer;
  if (typeof nativeArrayBuffer === 'function') return nativeArrayBuffer.call(blob);
  if (typeof FileReader === 'undefined') throw new Error('المتصفح لا يوفر واجهة قراءة أجزاء ملف XLSX.');
  return new Promise<ArrayBuffer>((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      if (reader.result instanceof ArrayBuffer) resolve(reader.result);
      else reject(new Error('تعذر قراءة جزء من ملف XLSX.'));
    };
    reader.onerror = () => reject(reader.error ?? new Error('تعذر قراءة جزء من ملف XLSX.'));
    reader.readAsArrayBuffer(blob);
  });
}

function xlsxBlobStream(blob: Blob): ReadableStream<Uint8Array> {
  const nativeStream = (blob as Blob & { stream?: () => ReadableStream<Uint8Array> }).stream;
  if (typeof nativeStream === 'function') return nativeStream.call(blob);
  // Fallback is only for test/legacy Blob implementations. Modern browsers use Blob.stream().
  return new ReadableStream<Uint8Array>({
    start(controller) {
      void readXlsxBlobArrayBuffer(blob).then((buffer) => {
        const bytes = new Uint8Array(buffer);
        const segmentBytes = 64 * 1024;
        for (let offset = 0; offset < bytes.length; offset += segmentBytes) {
          controller.enqueue(bytes.slice(offset, Math.min(bytes.length, offset + segmentBytes)));
        }
        controller.close();
      }).catch((cause: unknown) => controller.error(cause));
    },
  });
}

type XlsxZipDirectory = {
  entries: Map<string, XlsxZipEntry>;
  directoryOffset: number;
};

async function readXlsxZipDirectory(file: Blob): Promise<XlsxZipDirectory> {
  if (file.size < 22) throw new Error('ملف XLSX تالف أو أقصر من ترويسة ZIP المطلوبة.');
  const tailStart = Math.max(0, file.size - 22 - 65_535);
  const tail = new Uint8Array(await readXlsxBlobArrayBuffer(file.slice(tailStart)));
  const tailView = new DataView(tail.buffer, tail.byteOffset, tail.byteLength);
  let endOffset = -1;
  for (let offset = tail.length - 22; offset >= Math.max(0, tail.length - 22 - 65_535); offset -= 1) {
    if (tailView.getUint32(offset, true) === 0x06054b50 &&
        offset + 22 + tailView.getUint16(offset + 20, true) === tail.length) {
      endOffset = offset;
      break;
    }
  }
  if (endOffset < 0) throw new Error('ملف XLSX لا يحتوي على نهاية ZIP سليمة.');
  const eocdAbsolute = tailStart + endOffset;
  const disk = tailView.getUint16(endOffset + 4, true);
  const directoryDisk = tailView.getUint16(endOffset + 6, true);
  const entriesOnDisk = tailView.getUint16(endOffset + 8, true);
  const entryCount = tailView.getUint16(endOffset + 10, true);
  const directorySize = tailView.getUint32(endOffset + 12, true);
  const directoryOffset = tailView.getUint32(endOffset + 16, true);
  if (disk !== 0 || directoryDisk !== 0 || entriesOnDisk !== entryCount) throw new Error('ملفات XLSX متعددة الأقراص غير مدعومة.');
  if (entryCount < 1 || entryCount > MAX_XLSX_ENTRY_COUNT || directorySize > 8 * 1024 * 1024 ||
      directoryOffset + directorySize > eocdAbsolute) throw new Error('فهرس XLSX غير صالح أو يتجاوز الحدود الآمنة.');

  const bytes = new Uint8Array(await readXlsxBlobArrayBuffer(file.slice(directoryOffset, directoryOffset + directorySize)));
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const decoder = new TextDecoder('utf-8', { fatal: true });
  const entries = new Map<string, XlsxZipEntry>();
  let offset = 0;
  for (let index = 0; index < entryCount; index += 1) {
    if (offset + 46 > bytes.length || view.getUint32(offset, true) !== 0x02014b50) {
      throw new Error('فهرس ZIP الخاص بملف XLSX يحتوي على سجل غير صالح.');
    }
    const flags = view.getUint16(offset + 8, true);
    const compressionMethod = view.getUint16(offset + 10, true);
    const crc32 = view.getUint32(offset + 16, true);
    const compressedSize = view.getUint32(offset + 20, true);
    const uncompressedSize = view.getUint32(offset + 24, true);
    const nameLength = view.getUint16(offset + 28, true);
    const extraLength = view.getUint16(offset + 30, true);
    const commentLength = view.getUint16(offset + 32, true);
    const localHeaderOffset = view.getUint32(offset + 42, true);
    const nextOffset = offset + 46 + nameLength + extraLength + commentLength;
    if (nextOffset > bytes.length || [compressedSize, uncompressedSize, localHeaderOffset].includes(0xffffffff)) {
      throw new Error('امتداد ZIP64 أو طول سجل غير صالح لا يمكن معالجته بأمان.');
    }
    if ((flags & 0x2041) !== 0 || ![0, 8].includes(compressionMethod)) {
      throw new Error('ضغط أو تشفير إحدى مكونات XLSX غير مدعوم.');
    }
    const name = decoder.decode(bytes.slice(offset + 46, offset + 46 + nameLength));
    if (name.startsWith('/') || name.split('/').includes('..') || entries.has(name)) {
      throw new Error('أسماء مسارات مكونات XLSX غير صالحة أو مكررة.');
    }
    entries.set(name, { name, flags, compressionMethod, crc32, compressedSize, uncompressedSize, localHeaderOffset });
    offset = nextOffset;
  }
  if (offset !== bytes.length) throw new Error('طول فهرس ZIP لا يطابق عدد سجلات XLSX.');
  return { entries, directoryOffset };
}

function parseXlsxCellValue(
  kind: string,
  inner: string,
  styleIndex: number,
  sharedStrings: readonly string[],
  styles: XlsxStyles,
  date1904: boolean,
): string {
  if (kind === "inlineStr") {
    const inline = /<is\b[^>]*>([\s\S]*?)<\/is\s*>/i.exec(inner)?.[1] ?? inner;
    return xlsxTextRuns(inline);
  }

  const raw = xlsxElementText(inner, "v") ?? "";
  switch (kind) {
    case "s": {
      const sharedIndex = Number(raw);
      if (!Number.isInteger(sharedIndex) || sharedIndex < 0 || sharedIndex >= sharedStrings.length) {
        throw new Error('خلية XLSX تشير إلى فهرس نص مشترك غير موجود؛ تم رفض الملف بدل إسقاط القيمة بصمت.');
      }
      return sharedStrings[sharedIndex];
    }
    case "b":
      return raw === "1" ? "TRUE" : raw === "0" ? "FALSE" : raw;
    case "e":
      return raw ? "#ERROR:" + raw : "";
    case "d":
    case "str":
      // SpreadsheetML str cells are already strings, not numeric serials.
      return raw;
    case "n":
      return formatXlsxNumber(raw, styleIndex, styles, date1904);
    default:
      throw new Error("نوع خلية XLSX غير مدعوم (" + kind + ")؛ تم رفض الملف بدل تفسير القيمة بنوع خاطئ.");
  }
}

/**
 * Reads a selected visible XLSX worksheet and emits rows incrementally to the consumer.
 * The raw archive and accumulated data rows are never retained; inflated XML is strictly bounded.
 */
export type XlsxWorksheetSelectionOptions = {
  /** Exact, case-insensitive worksheet names to prefer, in priority order. */
  preferredWorksheetNames?: readonly string[];
  /** Called once after sheet names have been read and the visible target selected. */
  onWorksheetSelected?: (
    worksheetName: string,
    visibleWorksheetNames: string[],
    hiddenWorksheetNames: string[],
  ) => void;
};

/** Reads one selected visible XLSX worksheet. Preferred names make multi-tab exports deterministic. */
export async function parseXlsxFirstWorksheet(
  file: Blob,
  onRow: (values: string[], sourceRowNumber?: number) => void | Promise<void>,
  options: XlsxWorksheetSelectionOptions = {},
): Promise<{ rowCount: number; worksheetName: string; worksheetNames: string[]; hiddenWorksheetNames: string[] }> {
  if (!Number.isSafeInteger(file.size) || file.size < 1 || file.size > MAX_IMPORT_FILE_BYTES) {
    throw new Error('حجم ملف XLSX يجب أن يكون بين 1 بايت و100MB.');
  }
  const { entries, directoryOffset } = await readXlsxZipDirectory(file);
  let expandedBytes = 0;
  const expandedLimit = Math.min(MAX_XLSX_EXPANDED_BYTES, Math.max(file.size * MAX_ARCHIVE_EXPANSION_FACTOR, 5 * 1024 * 1024));

  const readEntry = async (
    name: string,
    required: boolean,
    onTextChunk?: (chunk: string) => void | Promise<void>,
  ): Promise<string | null> => {
    const entry = entries.get(name);
    if (!entry) {
      if (required) throw new Error("ملف XLSX يفتقد المكون المطلوب: " + name);
      return null;
    }
    if (entry.uncompressedSize > expandedLimit || expandedBytes + entry.uncompressedSize > expandedLimit) {
      throw new Error("محتوى XLSX بعد فك الضغط يتجاوز الحد الآمن؛ تم إيقاف القراءة قبل اعتماد أي لقطة.");
    }
    const localBytes = new Uint8Array(await readXlsxBlobArrayBuffer(file.slice(entry.localHeaderOffset, entry.localHeaderOffset + 30)));
    if (localBytes.length !== 30) throw new Error("ترويسة مكون XLSX ناقصة.");
    const local = new DataView(localBytes.buffer, localBytes.byteOffset, localBytes.byteLength);
    const localFlags = local.getUint16(6, true);
    const localCrc32 = local.getUint32(14, true);
    const localCompressedSize = local.getUint32(18, true);
    const localUncompressedSize = local.getUint32(22, true);
    const localNameLength = local.getUint16(26, true);
    const localExtraLength = local.getUint16(28, true);
    if (local.getUint32(0, true) !== 0x04034b50 ||
        localFlags !== entry.flags ||
        local.getUint16(8, true) !== entry.compressionMethod) {
      throw new Error("ترويسة مكون XLSX لا تطابق فهرس ZIP.");
    }
    const localNameBytes = new Uint8Array(await readXlsxBlobArrayBuffer(
      file.slice(entry.localHeaderOffset + 30, entry.localHeaderOffset + 30 + localNameLength),
    ));
    let localName: string;
    try {
      localName = new TextDecoder("utf-8", { fatal: true }).decode(localNameBytes);
    } catch {
      throw new Error("اسم مكون XLSX في الترويسة المحلية يحتوي على ترميز غير صالح.");
    }
    if (localName !== entry.name) throw new Error("اسم مكون XLSX في الترويسة المحلية لا يطابق فهرس ZIP.");
    const hasDataDescriptor = (entry.flags & 0x0008) !== 0;
    if ((!hasDataDescriptor && (
          localCrc32 !== entry.crc32 ||
          localCompressedSize !== entry.compressedSize ||
          localUncompressedSize !== entry.uncompressedSize
        )) ||
        (hasDataDescriptor && (
          (localCrc32 !== 0 && localCrc32 !== entry.crc32) ||
          (localCompressedSize !== 0 && localCompressedSize !== entry.compressedSize) ||
          (localUncompressedSize !== 0 && localUncompressedSize !== entry.uncompressedSize)
        ))) {
      throw new Error("أحجام أو CRC الترويسة المحلية لمكون XLSX لا تطابق فهرس ZIP.");
    }
    const dataStart = entry.localHeaderOffset + 30 + localNameLength + localExtraLength;
    const dataEnd = dataStart + entry.compressedSize;
    if (dataStart < entry.localHeaderOffset + 30 || dataEnd > directoryOffset || dataEnd > file.size) {
      throw new Error("حدود بيانات مكون XLSX غير صالحة أو تتداخل مع فهرس ZIP.");
    }
    const member = file.slice(dataStart, dataEnd);
    let stream: ReadableStream<Uint8Array>;
    if (entry.compressionMethod === 0) {
      stream = xlsxBlobStream(member);
    } else {
      if (typeof DecompressionStream === "undefined") {
        throw new Error("المتصفح لا يدعم فك ضغط XLSX؛ استخدم CSV أو اطلب تحويل الملف.");
      }
      try {
        stream = xlsxBlobStream(member).pipeThrough(
          new DecompressionStream("deflate-raw" as CompressionFormat) as unknown as ReadableWritablePair<Uint8Array, Uint8Array>,
        ) as ReadableStream<Uint8Array>;
      } catch {
        throw new Error("تعذر تهيئة فك ضغط XLSX في هذا المتصفح.");
      }
    }

    const reader = stream.getReader();
    const decoder = new TextDecoder("utf-8", { fatal: true });
    const parts: string[] = [];
    let actualBytes = 0;
    let actualCrc32 = 0xffffffff;
    try {
      while (true) {
        const result = await reader.read();
        if (result.done) break;
        actualBytes += result.value.byteLength;
        actualCrc32 = updateXlsxCrc32(actualCrc32, result.value);
        if (actualBytes > entry.uncompressedSize || expandedBytes + actualBytes > expandedLimit) {
          throw new Error("محتوى XLSX بعد فك الضغط تجاوز الحجم المعلن أو الحد الآمن.");
        }
        let decoded: string;
        try {
          decoded = decoder.decode(result.value, { stream: true });
        } catch {
          throw new Error("محتوى XLSX يحتوي على ترميز UTF-8 غير صالح؛ تم رفض الملف قبل الاعتماد.");
        }
        assertValidXlsxXml10Text(decoded);
        if (decoded) {
          if (onTextChunk) await onTextChunk(decoded);
          else parts.push(decoded);
        }
      }
      let finalText: string;
      try {
        finalText = decoder.decode();
      } catch {
        throw new Error("نهاية مكون XLSX تحتوي على ترميز UTF-8 غير صالح؛ تم رفض الملف قبل الاعتماد.");
      }
      assertValidXlsxXml10Text(finalText);
      if (finalText) {
        if (onTextChunk) await onTextChunk(finalText);
        else parts.push(finalText);
      }
    } catch (cause) {
      try {
        await reader.cancel(cause);
      } catch {
        // Preserve the parser/decompression error; cancellation is best-effort.
      }
      throw cause;
    } finally {
      reader.releaseLock();
    }
    if (actualBytes !== entry.uncompressedSize) {
      throw new Error("حجم مكون XLSX بعد فك الضغط لا يطابق الفهرس.");
    }
    const finalizedCrc32 = (actualCrc32 ^ 0xffffffff) >>> 0;
    if (finalizedCrc32 !== entry.crc32) {
      throw new Error("قيمة CRC لمكون XLSX لا تطابق محتواه بعد فك الضغط؛ تم رفض الملف لمنع استيراد بيانات تالفة.");
    }
    expandedBytes += actualBytes;
    return onTextChunk ? null : parts.join("");
  };

  const assertDeclaredEntrySize = (name: string, maximumBytes: number, errorMessage: string): void => {
    const entry = entries.get(name);
    if (entry && entry.uncompressedSize > maximumBytes) throw new Error(errorMessage);
  };
  // These metadata members are materialized as strings, so they need tighter
  // per-member limits instead of relying only on the workbook-wide expansion cap.
  assertDeclaredEntrySize(
    'xl/workbook.xml',
    MAX_XLSX_WORKBOOK_XML_BYTES,
    "بيانات تعريف المصنف في XLSX تتجاوز حد الحجم الآمن البالغ 1MB.",
  );
  assertDeclaredEntrySize(
    'xl/_rels/workbook.xml.rels',
    MAX_XLSX_RELATIONSHIPS_XML_BYTES,
    "ملف علاقات XLSX يتجاوز حد الحجم الآمن البالغ 2MB.",
  );
  assertDeclaredEntrySize(
    'xl/styles.xml',
    MAX_XLSX_STYLES_XML_BYTES,
    "ملف أنماط XLSX يتجاوز حد الحجم الآمن البالغ 4MB.",
  );
  assertDeclaredEntrySize(
    'xl/sharedStrings.xml',
    MAX_XLSX_SHARED_STRINGS_XML_BYTES,
    "ملف النصوص المشتركة في XLSX يتجاوز حد الحجم الآمن البالغ 16MB.",
  );
  const workbookXml = filterXlsxXmlMarkup((await readEntry('xl/workbook.xml', true)) as string);
  const relsXml = filterXlsxXmlMarkup((await readEntry('xl/_rels/workbook.xml.rels', true)) as string);
  const sharedStringsRaw = await readEntry('xl/sharedStrings.xml', false);
  const sharedStringsXml = sharedStringsRaw === null ? null : filterXlsxXmlMarkup(sharedStringsRaw);
  const stylesRaw = await readEntry('xl/styles.xml', false);
  const stylesXml = stylesRaw === null ? '' : filterXlsxXmlMarkup(stylesRaw);
  const sharedStrings = sharedStringsXml ? parseXlsxSharedStrings(sharedStringsXml) : [];
  const styles = parseXlsxStyles(stylesXml);
  const workbookProperties = /<workbookPr\b([^>]*?)\/?\s*>/i.exec(workbookXml)?.[1] ?? '';
  const date1904 = ['1', 'true'].includes((xlsxAttribute(workbookProperties, 'date1904') ?? '').toLowerCase());
  const sheetsXml = /<sheets\b[^>]*>([\s\S]*?)<\/sheets\s*>/i.exec(workbookXml)?.[1] ?? '';
  const sheetPattern = /<sheet\b([^>]*?)\/?\s*>/g;
  const visibleSheets: Array<{ name: string; relationshipId: string }> = [];
  const allWorksheetNames = new Set<string>();
  const hiddenWorksheetNames: string[] = [];
  const visibleRelationshipIds = new Set<string>();
  let match: RegExpExecArray | null;
  while ((match = sheetPattern.exec(sheetsXml))) {
    const attributes = match[1];
    const name = xlsxAttribute(attributes, 'name');
    if (!name?.trim() || Array.from(name).length > 31) {
      throw new Error('اسم ورقة XLSX مفقود أو يتجاوز حد 31 حرفًا.');
    }
    const normalizedName = name.trim().toLocaleLowerCase('en');
    if (allWorksheetNames.has(normalizedName)) {
      throw new Error('ملف XLSX يحتوي على أسماء أوراق مكررة أو متطابقة دون اعتبار حالة الأحرف: ' + name);
    }
    allWorksheetNames.add(normalizedName);

    const state = xlsxAttribute(attributes, 'state') ?? 'visible';
    if (!['visible', 'hidden', 'veryHidden'].includes(state)) {
      throw new Error('ملف XLSX يحتوي على حالة ورقة غير مدعومة: ' + state);
    }
    if (state === 'hidden' || state === 'veryHidden') {
      hiddenWorksheetNames.push(name);
      continue;
    }

    const relationshipId = xlsxAttribute(attributes, 'r:id');
    if (!relationshipId?.trim() || visibleRelationshipIds.has(relationshipId)) {
      throw new Error('معرّف علاقة ورقة XLSX المرئية مفقود أو مكرر؛ تم رفض المصنف لمنع خلط بيانات الأوراق.');
    }
    if (visibleSheets.length >= 128) {
      throw new Error('يتجاوز مصنف XLSX الحد الآمن البالغ 128 ورقة مرئية.');
    }
    visibleRelationshipIds.add(relationshipId);
    visibleSheets.push({ name, relationshipId });
  }
  if (visibleSheets.length === 0) throw new Error('لم يعثر ملف XLSX على ورقة عمل مرئية قابلة للقراءة.');
  const preferredNames = (options.preferredWorksheetNames ?? []).map((name) => name.trim().toLocaleLowerCase('en')).filter(Boolean);
  const sheet = preferredNames.length > 0
    ? preferredNames.map((name) => visibleSheets.find((candidate) => candidate.name.trim().toLocaleLowerCase('en') === name))
      .find((candidate): candidate is { name: string; relationshipId: string } => Boolean(candidate))
      ?? visibleSheets[0]
    : visibleSheets[0];
  const worksheetNames = visibleSheets.map((item) => item.name);
  options.onWorksheetSelected?.(sheet.name, worksheetNames, hiddenWorksheetNames);
  const relationshipPattern = /<Relationship\b([^>]*?)\/?\s*>/g;
  const relationshipsById = new Map<string, { type: string; target: string | null; external: boolean }>();
  while ((match = relationshipPattern.exec(relsXml))) {
    const attributes = match[1];
    const relationshipId = xlsxAttribute(attributes, 'Id');
    if (!relationshipId) throw new Error('ملف علاقات XLSX يحتوي على علاقة دون معرّف.');
    if (relationshipsById.has(relationshipId)) {
      throw new Error('ملف علاقات XLSX يحتوي على معرّف علاقة مكرر.');
    }
    relationshipsById.set(relationshipId, {
      type: xlsxAttribute(attributes, 'Type') ?? '',
      target: xlsxAttribute(attributes, 'Target'),
      external: (xlsxAttribute(attributes, 'TargetMode') ?? '').toLowerCase() === 'external',
    });
  }

  // Validate all visible worksheet relations before reading even the selected worksheet.
  // Two distinct visible sheets must never alias the same XML file inside the ZIP.
  const worksheetTargets = new Map<string, string>();
  const resolvedWorksheetPaths = new Set<string>();
  for (const visibleSheet of visibleSheets) {
    const relationship = relationshipsById.get(visibleSheet.relationshipId);
    if (!relationship) {
      throw new Error('الورقة المرئية لا تملك علاقة داخلية صالحة في ملف XLSX.');
    }
    if (!relationship.type.endsWith('/worksheet')) {
      throw new Error('الورقة المرئية لا تشير إلى مكون جدول XLSX.');
    }
    if (relationship.external) {
      throw new Error('روابط أوراق XLSX الخارجية غير مسموح بها.');
    }
    if (!relationship.target?.trim()) {
      throw new Error('علاقة ورقة XLSX لا تحتوي على مسار XML.');
    }
    const resolvedPath = resolveXlsxSheetPath(relationship.target);
    if (resolvedWorksheetPaths.has(resolvedPath)) {
      throw new Error('أكثر من ورقة مرئية تشير إلى ملف XML نفسه داخل مصنف XLSX؛ تم رفض المصنف لمنع تكرار بيانات الورقة.');
    }
    if (!entries.has(resolvedPath)) {
      throw new Error('ملف XML المرتبط بإحدى أوراق XLSX المرئية غير موجود داخل المصنف.');
    }
    resolvedWorksheetPaths.add(resolvedPath);
    worksheetTargets.set(visibleSheet.relationshipId, relationship.target);
  }

  const target = worksheetTargets.get(sheet.relationshipId);
  if (!target) throw new Error('تعذر العثور على ملف XML الخاص بورقة XLSX المحددة.');
  let rowCount = 0;
  let lastSourceRowNumber = 0;
  let emittedWorksheetRows = 0;
  let pendingXml = "";
  let insideRow = false;
  let currentSourceRowNumber: number | null = null;
  const maxRowXmlChars = MAX_IMPORT_COLUMNS * MAX_IMPORT_CELL_CHARS + 256 * 1024;

  const registerWorksheetRow = (openingTag: string): number => {
    const rowAttributes = openingTag.slice(4, -1);
    const declaredRow = xlsxAttribute(rowAttributes, "r");
    const sourceRowNumber = declaredRow === null ? lastSourceRowNumber + 1 : Number(declaredRow);
    if (!Number.isSafeInteger(sourceRowNumber) || sourceRowNumber < 1 || sourceRowNumber > 1_048_576 ||
        sourceRowNumber <= lastSourceRowNumber) {
      throw new Error("أرقام صفوف XLSX غير صالحة أو غير مرتبة؛ أوقفنا القراءة لمنع تغيير مواضع السجلات.");
    }
    lastSourceRowNumber = sourceRowNumber;
    rowCount += 1;
    if (rowCount > MAX_IMPORT_ROWS + 1) throw new Error("ورقة XLSX تتجاوز حد 100,000 صف بيانات.");
    return sourceRowNumber;
  };

  const emitWorksheetRow = async (rowXml: string, sourceRowNumber: number): Promise<void> => {
    const expectedCellCount = assertWellFormedXlsxRowFragment(rowXml);
    const values: string[] = [];
    const seenColumns = new Set<number>();
    const cellPattern = /<c\b([^>]*?)(?:\/>|>([\s\S]*?)<\/c\s*>)/g;
    let matchedCellCount = 0;
    let cell: RegExpExecArray | null;
    while ((cell = cellPattern.exec(rowXml))) {
      matchedCellCount += 1;
      const attributes = cell[1];
      const cellReference = xlsxAttribute(attributes, "r") ?? "";
      const reference = parseXlsxCellReference(cellReference);
      const column = reference.columnIndex;
      if (reference.rowNumber !== sourceRowNumber) {
        throw new Error("مرجع خلية XLSX لا يطابق رقم صفها؛ تم رفض الملف بدل تغيير رقم السجل.");
      }
      if (column < 0 || column >= MAX_IMPORT_COLUMNS) {
        throw new Error("ورقة XLSX تتجاوز حد " + MAX_IMPORT_COLUMNS + " عمودًا.");
      }
      if (seenColumns.has(column)) throw new Error("خلية XLSX مكررة داخل الصف " + sourceRowNumber + ".");
      seenColumns.add(column);
      const kind = xlsxAttribute(attributes, "t") ?? "n";
      const styleIndex = resolveXlsxCellStyleIndex(xlsxAttribute(attributes, "s"), styles);
      const inner = cell[2] ?? "";
      values[column] = /<f\b/i.test(inner)
        ? xlsxFormulaCellMarker(cellReference)
        : parseXlsxCellValue(kind, inner, styleIndex, sharedStrings, styles, date1904);
    }
    if (matchedCellCount !== expectedCellCount) {
      throw new Error("تعذر استخراج جميع خلايا صف XLSX المطابق؛ تم رفض الصف بدل إسقاط خلاياه بصمت.");
    }
    if (values.length === 0 || values.every((value) => !value || !value.trim())) return;
    if (emittedWorksheetRows === 0 && values.some(isXlsxFormulaCellMarker)) {
      throw new Error("صف العناوين في ورقة XLSX يحتوي على صيغة؛ استخدم عناوين نصية ثابتة ثم أعد الاستيراد.");
    }
    emittedWorksheetRows += 1;
    await onRow(Array.from({ length: values.length }, (_value, index) => values[index] ?? ""), sourceRowNumber);
    if (rowCount % 128 === 0) await new Promise<void>((resolve) => setTimeout(resolve, 0));
  };

  const consumeWorksheetXmlChunk = async (chunk: string): Promise<void> => {
    pendingXml += chunk;
    while (true) {
      if (!insideRow) {
        const rowStart = pendingXml.search(/<row\b/i);
        if (rowStart < 0) {
          // Retain a short suffix in case the XML token is split across decompressor chunks.
          pendingXml = pendingXml.slice(-4);
          return;
        }
        if (rowStart > 0) pendingXml = pendingXml.slice(rowStart);
        const opening = /<row\b[^>]*>/i.exec(pendingXml);
        if (!opening) {
          if (pendingXml.length > 512) throw new Error("ترويسة صف XLSX أطول من الحد البنيوي المسموح.");
          return;
        }
        const sourceRowNumber = registerWorksheetRow(opening[0]);
        pendingXml = pendingXml.slice(opening[0].length);
        if (/\/\s*>$/.test(opening[0])) continue;
        insideRow = true;
        currentSourceRowNumber = sourceRowNumber;
      }

      const closing = /<\/row\s*>/i.exec(pendingXml);
      if (!closing) {
        if (pendingXml.length > maxRowXmlChars) {
          throw new Error("صف XLSX تجاوز الحد الآمن لحجم XML؛ أوقفنا القراءة قبل إنشاء لقطة.");
        }
        return;
      }
      const rowXml = pendingXml.slice(0, closing.index);
      pendingXml = pendingXml.slice(closing.index + closing[0].length);
      const sourceRowNumber = currentSourceRowNumber;
      insideRow = false;
      currentSourceRowNumber = null;
      if (sourceRowNumber === null) throw new Error("تعذر تحديد رقم صف XLSX أثناء القراءة.");
      await emitWorksheetRow(rowXml, sourceRowNumber);
    }
  };

  const worksheetXmlFilter = createXlsxXmlMarkupFilter();
  await readEntry(resolveXlsxSheetPath(target), true, async (chunk) => {
    const safeChunk = worksheetXmlFilter(chunk);
    if (safeChunk) await consumeWorksheetXmlChunk(safeChunk);
  });
  const finalWorksheetChunk = worksheetXmlFilter("", true);
  if (finalWorksheetChunk) await consumeWorksheetXmlChunk(finalWorksheetChunk);
  if (insideRow) throw new Error("ورقة XLSX انتهت داخل صف غير مكتمل؛ تم رفض الملف.");
  if (rowCount === 0) throw new Error("ورقة XLSX المحددة فارغة أو لا تحتوي على صفوف جدولية.");
  return { rowCount, worksheetName: sheet.name, worksheetNames, hiddenWorksheetNames };
}
