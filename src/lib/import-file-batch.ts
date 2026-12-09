export const MAX_IMPORT_BATCH_FILES = 20;

export type ImportFileBatchDescriptor = {
  name: string;
  size: number;
};

export type ImportFileBatchNextAction =
  | "next-worksheet"
  | "reselect-workbook"
  | "next-file"
  | "complete";

export type ImportFileBatchFailureKind = "file" | "worksheet";
export type ImportFileBatchSkipAction = "skip-worksheet" | "skip-file" | "none";

/** Validate the whole selection before processing any file so a bad item is never skipped silently. */
export function validateImportFileBatch(
  files: readonly ImportFileBatchDescriptor[],
  maxFileBytes = 100 * 1024 * 1024,
): string[] {
  const errors: string[] = [];
  if (files.length === 0) return ["اختر ملفًا واحدًا على الأقل."];
  if (files.length > MAX_IMPORT_BATCH_FILES) {
    errors.push("الحد الأعلى لقائمة الاستيراد الواحدة هو " + MAX_IMPORT_BATCH_FILES + " ملفًا.");
  }
  files.forEach((file, index) => {
    const label = file.name?.trim() || "الملف رقم " + (index + 1);
    const extension = label.split(".").pop()?.toLocaleLowerCase("en") ?? "";
    if (!Number.isSafeInteger(file.size) || file.size <= 0) {
      errors.push(label + ": الملف فارغ أو حجمه غير صالح.");
    } else if (file.size > maxFileBytes) {
      errors.push(label + ": يتجاوز الحد المسموح " + Math.round(maxFileBytes / (1024 * 1024)) + "MB.");
    }
    if (extension !== "csv" && extension !== "xlsx") {
      errors.push(label + ": الصيغة غير مدعومة؛ استخدم CSV أو XLSX.");
    }
  });
  return [...new Set(errors)];
}

/** Resolve whether the next user action resumes this workbook or advances the file batch. */
export function getImportFileBatchNextAction(input: {
  fileCount: number;
  currentIndex: number;
  hasReviewableWorksheets: boolean;
  activeFileAvailable: boolean;
}): ImportFileBatchNextAction {
  if (input.hasReviewableWorksheets) {
    return input.activeFileAvailable ? "next-worksheet" : "reselect-workbook";
  }
  if (Number.isSafeInteger(input.fileCount) && Number.isSafeInteger(input.currentIndex) &&
      input.currentIndex >= -1 && input.currentIndex + 1 < input.fileCount) {
    return "next-file";
  }
  return "complete";
}

/** Allow an explicit, user-confirmed skip only for the work item that failed to parse. */
export function getImportFileBatchSkipAction(input: {
  failureKind: ImportFileBatchFailureKind | null;
  fileCount: number;
  currentIndex: number;
  hasReviewableWorksheets: boolean;
  activeFileAvailable: boolean;
}): ImportFileBatchSkipAction {
  if (
    !input.failureKind ||
    !input.activeFileAvailable ||
    !Number.isSafeInteger(input.fileCount) ||
    !Number.isSafeInteger(input.currentIndex) ||
    input.fileCount < 1 ||
    input.currentIndex < 0 ||
    input.currentIndex >= input.fileCount
  ) return "none";

  if (input.failureKind === "worksheet") {
    return input.hasReviewableWorksheets ? "skip-worksheet" : "none";
  }
  return input.hasReviewableWorksheets ? "none" : "skip-file";
}
