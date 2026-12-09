import { describe, expect, it } from "vitest";
import {
  getImportFileBatchNextAction,
  getImportFileBatchSkipAction,
  MAX_IMPORT_BATCH_FILES,
  validateImportFileBatch,
} from "./import-file-batch";

describe("sequential import file batch", () => {
  it("validates every selected file before the batch starts", () => {
    expect(validateImportFileBatch([
      { name: "products.csv", size: 10 },
      { name: "customers.xlsx", size: 20 },
    ])).toEqual([]);
    expect(validateImportFileBatch([
      { name: "products.csv", size: 10 },
      { name: "legacy.xls", size: 20 },
    ])).toContain("legacy.xls: الصيغة غير مدعومة؛ استخدم CSV أو XLSX.");
    expect(validateImportFileBatch([
      { name: "empty.csv", size: 0 },
    ])).toContain("empty.csv: الملف فارغ أو حجمه غير صالح.");
  });

  it("rejects selections that exceed the configured count or per-file byte limit", () => {
    const tooMany = Array.from({ length: MAX_IMPORT_BATCH_FILES + 1 }, (_value, index) => ({
      name: "file-" + index + ".csv",
      size: 10,
    }));
    expect(validateImportFileBatch(tooMany).some((message) => message.includes("الحد الأعلى"))).toBe(true);
    expect(validateImportFileBatch([{ name: "large.xlsx", size: 100 * 1024 * 1024 + 1 }]))
      .toContain("large.xlsx: يتجاوز الحد المسموح 100MB.");
  });

  it("keeps workbook sheets ahead of subsequent files and requests re-selection after reload", () => {
    expect(getImportFileBatchNextAction({
      fileCount: 3, currentIndex: 0, hasReviewableWorksheets: true, activeFileAvailable: true,
    })).toBe("next-worksheet");
    expect(getImportFileBatchNextAction({
      fileCount: 3, currentIndex: 0, hasReviewableWorksheets: true, activeFileAvailable: false,
    })).toBe("reselect-workbook");
  });

  it("advances the file only after all current workbook sheets are resolved", () => {
    expect(getImportFileBatchNextAction({
      fileCount: 3, currentIndex: 0, hasReviewableWorksheets: false, activeFileAvailable: true,
    })).toBe("next-file");
    expect(getImportFileBatchNextAction({
      fileCount: 3, currentIndex: 2, hasReviewableWorksheets: false, activeFileAvailable: true,
    })).toBe("complete");
  });
});

describe("explicit recovery after an import item fails to parse", () => {
  const validFileBatch = {
    fileCount: 3,
    currentIndex: 1,
    hasReviewableWorksheets: false,
    activeFileAvailable: true,
  };

  it("allows skipping only a failed file when no workbook worksheet is pending", () => {
    expect(getImportFileBatchSkipAction({
      ...validFileBatch,
      failureKind: "file",
    })).toBe("skip-file");
  });

  it("allows skipping the exact failed worksheet while keeping the workbook queue reviewable", () => {
    expect(getImportFileBatchSkipAction({
      ...validFileBatch,
      failureKind: "worksheet",
      hasReviewableWorksheets: true,
    })).toBe("skip-worksheet");
  });

  it("does not offer skip before a failure, without an active file, or for inconsistent indexes", () => {
    expect(getImportFileBatchSkipAction({ ...validFileBatch, failureKind: null })).toBe("none");
    expect(getImportFileBatchSkipAction({ ...validFileBatch, failureKind: "file", activeFileAvailable: false })).toBe("none");
    expect(getImportFileBatchSkipAction({ ...validFileBatch, failureKind: "file", currentIndex: -1 })).toBe("none");
    expect(getImportFileBatchSkipAction({ ...validFileBatch, failureKind: "file", currentIndex: 3 })).toBe("none");
  });

  it("never skips a whole file while unresolved workbook sheets remain", () => {
    expect(getImportFileBatchSkipAction({
      ...validFileBatch,
      failureKind: "file",
      hasReviewableWorksheets: true,
    })).toBe("none");
    expect(getImportFileBatchSkipAction({
      ...validFileBatch,
      failureKind: "worksheet",
      hasReviewableWorksheets: false,
    })).toBe("none");
  });
});
