import type { MappedImportKind } from "./unified-import";

export type ImportWorkbookSheetQueueStatus = "pending" | "processed" | "skipped" | "blocked";
export type ImportWorkbookSheetMapping = {
  applicationKind: MappedImportKind;
  columnMapping: string[];
  kindConfirmed: boolean;
};
export type ImportWorkbookQueueSheetInput = {
  worksheetName: string;
  detectedKind: string;
  headerCount: number;
};
export type ImportWorkbookQueueSheet = ImportWorkbookQueueSheetInput & {
  status: ImportWorkbookSheetQueueStatus;
  sampleRowCount: number | null;
  mapping: ImportWorkbookSheetMapping | null;
};
export type ImportWorkbookQueue = {
  fileHash: string;
  fileName: string;
  sheets: ImportWorkbookQueueSheet[];
};

const UNSUPPORTED_WORKBOOK_KINDS = new Set(["suppliers", "orders", "pricing"]);

export function createOrResumeImportWorkbookQueue(
  previous: ImportWorkbookQueue | null,
  fileHash: string,
  fileName: string,
  sheets: ImportWorkbookQueueSheetInput[],
): ImportWorkbookQueue {
  const canResume = previous?.fileHash === fileHash;
  return {
    fileHash,
    fileName,
    sheets: sheets.map((sheet) => {
      const old = canResume
        ? previous.sheets.find((candidate) => candidate.worksheetName === sheet.worksheetName)
        : undefined;
      // A matching file hash is not enough after parser/detection behavior changes.
      // Reuse decisions only while the derived worksheet contract is unchanged.
      const reusable = old &&
        old.detectedKind === sheet.detectedKind &&
        old.headerCount === sheet.headerCount
        ? old
        : undefined;
      const status: ImportWorkbookSheetQueueStatus =
        reusable?.status ?? (UNSUPPORTED_WORKBOOK_KINDS.has(sheet.detectedKind) ? "blocked" : "pending");
      return {
        ...sheet,
        status,
        sampleRowCount: reusable?.sampleRowCount ?? null,
        mapping: reusable?.mapping
          ? { ...reusable.mapping, columnMapping: [...reusable.mapping.columnMapping] }
          : null,
      };
    }),
  };
}

export function updateImportWorkbookQueueSheet(
  queue: ImportWorkbookQueue,
  worksheetName: string,
  patch: Partial<Pick<ImportWorkbookQueueSheet, "status" | "sampleRowCount" | "mapping">>,
): ImportWorkbookQueue {
  let found = false;
  const sheets = queue.sheets.map((sheet) => {
    if (sheet.worksheetName !== worksheetName) return sheet;
    found = true;
    return {
      ...sheet,
      ...patch,
      mapping: patch.mapping
        ? { ...patch.mapping, columnMapping: [...patch.mapping.columnMapping] }
        : patch.mapping === null ? null : sheet.mapping,
    };
  });
  return found ? { ...queue, sheets } : queue;
}

export function getNextReviewableImportWorkbookSheet(queue: ImportWorkbookQueue) {
  // Blocked means no approved apply contract; it remains reviewable so the user can inspect and skip it.
  return queue.sheets.find((sheet) => sheet.status === "pending" || sheet.status === "blocked") ?? null;
}

export function summarizeImportWorkbookQueue(queue: ImportWorkbookQueue) {
  const pendingSheets = queue.sheets.filter((sheet) => sheet.status === "pending");
  const reviewableSheets = queue.sheets.filter((sheet) => sheet.status === "pending" || sheet.status === "blocked");
  return {
    pending: pendingSheets.length,
    processed: queue.sheets.filter((sheet) => sheet.status === "processed").length,
    skipped: queue.sheets.filter((sheet) => sheet.status === "skipped").length,
    blocked: queue.sheets.filter((sheet) => sheet.status === "blocked").length,
    reviewableSheetNames: reviewableSheets.map((sheet) => sheet.worksheetName),
  };
}

 
/** File-level duplicate lookup cannot safely target a worksheet in a multi-sheet workbook. */
export function isWorkbookDuplicateAmbiguous(worksheetCount: number): boolean {
  return Number.isSafeInteger(worksheetCount) && worksheetCount > 1;
}

export const IMPORT_WORKBOOK_QUEUE_STORAGE_KEY = "nasr1:unified-import-workbook-queue:v1";

const WORKBOOK_QUEUE_KINDS = new Set([
  "products", "customers", "suppliers", "inventory", "product_units",
  "orders", "pricing", "ambiguous", "unknown",
]);
const WORKBOOK_QUEUE_IMPORT_KINDS = new Set(["products", "customers", "inventory", "product_units"]);
const WORKBOOK_QUEUE_STATUSES = new Set(["pending", "processed", "skipped", "blocked"]);
const WORKBOOK_QUEUE_MAX_BYTES = 256 * 1024;

/** Restore bounded worksheet metadata only; never persist the source workbook or row contents. */
export function parseImportWorkbookQueueStorage(raw: string | null): ImportWorkbookQueue | null {
  if (!raw || raw.length > WORKBOOK_QUEUE_MAX_BYTES) return null;
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return null;
  }
  if (!value || typeof value !== "object" || Array.isArray(value)) return null;
  const candidate = value as Record<string, unknown>;
  if (
    typeof candidate.fileHash !== "string" ||
    !/^[a-f0-9]{64}$/i.test(candidate.fileHash) ||
    typeof candidate.fileName !== "string" ||
    !candidate.fileName.trim() ||
    candidate.fileName.length > 512 ||
    !Array.isArray(candidate.sheets) ||
    candidate.sheets.length < 1 ||
    candidate.sheets.length > 128
  ) return null;

  const seenNames = new Set<string>();
  const sheets: ImportWorkbookQueueSheet[] = [];
  for (const rawSheet of candidate.sheets) {
    if (!rawSheet || typeof rawSheet !== "object" || Array.isArray(rawSheet)) return null;
    const sheet = rawSheet as Record<string, unknown>;
    if (
      typeof sheet.worksheetName !== "string" ||
      !sheet.worksheetName.trim() ||
      sheet.worksheetName.length > 256 ||
      seenNames.has(sheet.worksheetName) ||
      typeof sheet.detectedKind !== "string" ||
      !WORKBOOK_QUEUE_KINDS.has(sheet.detectedKind) ||
      !Number.isSafeInteger(sheet.headerCount) ||
      (sheet.headerCount as number) < 0 ||
      (sheet.headerCount as number) > 100 ||
      typeof sheet.status !== "string" ||
      !WORKBOOK_QUEUE_STATUSES.has(sheet.status) ||
      !(sheet.sampleRowCount === null ||
        (Number.isSafeInteger(sheet.sampleRowCount) &&
          (sheet.sampleRowCount as number) >= 0 &&
          (sheet.sampleRowCount as number) <= 1000))
    ) return null;

    let mapping: ImportWorkbookSheetMapping | null = null;
    if (sheet.mapping !== null) {
      if (!sheet.mapping || typeof sheet.mapping !== "object" || Array.isArray(sheet.mapping)) return null;
      const rawMapping = sheet.mapping as Record<string, unknown>;
      if (
        typeof rawMapping.applicationKind !== "string" ||
        !WORKBOOK_QUEUE_IMPORT_KINDS.has(rawMapping.applicationKind) ||
        !Array.isArray(rawMapping.columnMapping) ||
        rawMapping.columnMapping.length > 100 ||
        !rawMapping.columnMapping.every((item) => typeof item === "string" && item.length <= 128) ||
        typeof rawMapping.kindConfirmed !== "boolean"
      ) return null;
      mapping = {
        applicationKind: rawMapping.applicationKind as MappedImportKind,
        columnMapping: [...rawMapping.columnMapping] as string[],
        kindConfirmed: rawMapping.kindConfirmed,
      };
    }
    seenNames.add(sheet.worksheetName);
    sheets.push({
      worksheetName: sheet.worksheetName,
      detectedKind: sheet.detectedKind,
      headerCount: sheet.headerCount as number,
      status: sheet.status as ImportWorkbookSheetQueueStatus,
      sampleRowCount: sheet.sampleRowCount as number | null,
      mapping,
    });
  }
  return {
    fileHash: candidate.fileHash,
    fileName: candidate.fileName,
    sheets,
  };
}

export function getImportWorkbookQueueStorageKey(
  userId: string | null | undefined,
  profileId: string | null | undefined,
): string | null {
  if (!userId?.trim() || !profileId?.trim()) return null;
  return IMPORT_WORKBOOK_QUEUE_STORAGE_KEY + ":" +
    encodeURIComponent(userId.trim()) + ":" + encodeURIComponent(profileId.trim());
}
