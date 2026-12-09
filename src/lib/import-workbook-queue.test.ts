import { describe, expect, it } from "vitest";
import {
  createOrResumeImportWorkbookQueue,
  getNextReviewableImportWorkbookSheet,
  getImportWorkbookQueueStorageKey,
  IMPORT_WORKBOOK_QUEUE_STORAGE_KEY,
  parseImportWorkbookQueueStorage,
  summarizeImportWorkbookQueue,
  updateImportWorkbookQueueSheet,
  isWorkbookDuplicateAmbiguous,
} from "./import-workbook-queue";

const sheets = [
  { worksheetName: "Products", detectedKind: "products", headerCount: 14 },
  { worksheetName: "Customers", detectedKind: "customers", headerCount: 8 },
  { worksheetName: "Suppliers", detectedKind: "suppliers", headerCount: 6 },
];

describe("multi-sheet import queue", () => {
  it("keeps supported sheets pending and blocks unsupported apply kinds without hiding them from review", () => {
    const queue = createOrResumeImportWorkbookQueue(null, "sha-1", "onyx.xlsx", sheets);
    expect(queue.sheets.map((sheet) => sheet.status)).toEqual(["pending", "pending", "blocked"]);
    expect(getNextReviewableImportWorkbookSheet(queue)?.worksheetName).toBe("Products");
    const unsupportedFirst = createOrResumeImportWorkbookQueue(null, "sha-2", "onyx.xlsx", [
      sheets[2], sheets[0],
    ]);
    expect(getNextReviewableImportWorkbookSheet(unsupportedFirst)?.worksheetName).toBe("Suppliers");
    expect(getNextReviewableImportWorkbookSheet(unsupportedFirst)?.status).toBe("blocked");
  });

  it("preserves per-sheet mapping and decisions only when the workbook fingerprint is unchanged", () => {
    const first = createOrResumeImportWorkbookQueue(null, "sha-1", "onyx.xlsx", sheets);
    const configured = updateImportWorkbookQueueSheet(first, "Customers", {
      mapping: {
        applicationKind: "customers",
        columnMapping: ["customer_code", "business_name"],
        kindConfirmed: true,
      },
      status: "processed",
      sampleRowCount: 12,
    });
    const resumed = createOrResumeImportWorkbookQueue(configured, "sha-1", "onyx.xlsx", sheets);
    expect(resumed.sheets[1]).toMatchObject({
      status: "processed",
      sampleRowCount: 12,
      mapping: {
        applicationKind: "customers",
        columnMapping: ["customer_code", "business_name"],
        kindConfirmed: true,
      },
    });
    const changedFile = createOrResumeImportWorkbookQueue(resumed, "sha-2", "onyx.xlsx", sheets);
    expect(changedFile.sheets.map((sheet) => sheet.status)).toEqual(["pending", "pending", "blocked"]);
    expect(changedFile.sheets[1].mapping).toBeNull();
  });

  it("invalidates saved worksheet decisions when the detected dataset kind changes for the same file hash", () => {
    const first = createOrResumeImportWorkbookQueue(null, "same-file-hash", "onyx.xlsx", sheets);
    const configured = updateImportWorkbookQueueSheet(first, "Products", {
      mapping: {
        applicationKind: "products",
        columnMapping: ["item_code", "product_name"],
        kindConfirmed: true,
      },
      status: "processed",
      sampleRowCount: 12,
    });

    const redetected = createOrResumeImportWorkbookQueue(configured, "same-file-hash", "onyx.xlsx", [
      { worksheetName: "Products", detectedKind: "customers", headerCount: 14 },
      ...sheets.slice(1),
    ]);

    expect(redetected.sheets[0]).toMatchObject({
      worksheetName: "Products",
      detectedKind: "customers",
      status: "pending",
      sampleRowCount: null,
      mapping: null,
    });
  });

  it("invalidates saved worksheet decisions when the header contract changes for the same file hash", () => {
    const first = createOrResumeImportWorkbookQueue(null, "same-file-hash", "onyx.xlsx", sheets);
    const configured = updateImportWorkbookQueueSheet(first, "Customers", {
      mapping: {
        applicationKind: "customers",
        columnMapping: ["customer_code", "business_name"],
        kindConfirmed: true,
      },
      status: "skipped",
      sampleRowCount: 12,
    });

    const reparsed = createOrResumeImportWorkbookQueue(configured, "same-file-hash", "onyx.xlsx", [
      sheets[0],
      { worksheetName: "Customers", detectedKind: "customers", headerCount: 9 },
      sheets[2],
    ]);

    expect(reparsed.sheets[1]).toMatchObject({
      worksheetName: "Customers",
      detectedKind: "customers",
      headerCount: 9,
      status: "pending",
      sampleRowCount: null,
      mapping: null,
    });
  });

  it("moves explicitly skipped sheets out of pending without changing other sheet states", () => {
    const first = createOrResumeImportWorkbookQueue(null, "sha-1", "onyx.xlsx", sheets);
    const skipped = updateImportWorkbookQueueSheet(first, "Products", { status: "skipped" });
    expect(getNextReviewableImportWorkbookSheet(skipped)?.worksheetName).toBe("Customers");
    expect(summarizeImportWorkbookQueue(skipped)).toEqual({
      pending: 1, processed: 0, skipped: 1, blocked: 1, reviewableSheetNames: ["Customers", "Suppliers"],
    });
  });


  it("marks file-level duplicate lookup as ambiguous only for multi-sheet workbooks", () => {
    expect(isWorkbookDuplicateAmbiguous(0)).toBe(false);
    expect(isWorkbookDuplicateAmbiguous(1)).toBe(false);
    expect(isWorkbookDuplicateAmbiguous(2)).toBe(true);
    expect(isWorkbookDuplicateAmbiguous(12)).toBe(true);
  });

  it("round-trips only bounded workbook metadata through session storage", () => {
    const queue = createOrResumeImportWorkbookQueue(null, "a".repeat(64), "onyx.xlsx", sheets);
    const restored = parseImportWorkbookQueueStorage(JSON.stringify(queue));
    expect(restored).toEqual(queue);
    expect(IMPORT_WORKBOOK_QUEUE_STORAGE_KEY).toContain("v1");
  });

  it("fails closed on malformed, oversized, or structurally unsafe session state", () => {
    expect(parseImportWorkbookQueueStorage(null)).toBeNull();
    expect(parseImportWorkbookQueueStorage("{broken")).toBeNull();
    expect(parseImportWorkbookQueueStorage("x".repeat(256 * 1024 + 1))).toBeNull();
    expect(parseImportWorkbookQueueStorage(JSON.stringify({
      fileHash: "not-a-sha256",
      fileName: "bad.xlsx",
      sheets: [],
    }))).toBeNull();

    const invalidStatus = createOrResumeImportWorkbookQueue(null, "b".repeat(64), "bad.xlsx", sheets);
    invalidStatus.sheets[0].status = "applied" as never;
    expect(parseImportWorkbookQueueStorage(JSON.stringify(invalidStatus))).toBeNull();
  });


  it("isolates workbook tab storage by user and staff profile", () => {
    const first = getImportWorkbookQueueStorageKey("user-a", "profile-a");
    expect(getImportWorkbookQueueStorageKey("user-a", "profile-a")).toBe(first);
    expect(getImportWorkbookQueueStorageKey("user-b", "profile-a")).not.toBe(first);
    expect(getImportWorkbookQueueStorageKey("user-a", "profile-b")).not.toBe(first);
    expect(getImportWorkbookQueueStorageKey(null, "profile-a")).toBeNull();
    expect(getImportWorkbookQueueStorageKey("user-a", null)).toBeNull();
  });

  it("rejects unknown import kinds and oversized column mappings", () => {
    const unknownKind = createOrResumeImportWorkbookQueue(null, "c".repeat(64), "onyx.xlsx", sheets);
    unknownKind.sheets[0].mapping = {
      applicationKind: "supplier" as never,
      columnMapping: [],
      kindConfirmed: true,
    };
    expect(parseImportWorkbookQueueStorage(JSON.stringify(unknownKind))).toBeNull();

    const oversizedMapping = createOrResumeImportWorkbookQueue(null, "d".repeat(64), "onyx.xlsx", sheets);
    oversizedMapping.sheets[0].mapping = {
      applicationKind: "products",
      columnMapping: Array.from({ length: 101 }, () => "item_code"),
      kindConfirmed: true,
    };
    expect(parseImportWorkbookQueueStorage(JSON.stringify(oversizedMapping))).toBeNull();
  });
});
