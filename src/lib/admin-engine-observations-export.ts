import type { AdminEngineObservationSnapshot } from "@/lib/admin-operation-engine-observations";

const statusLabels: Record<string, string> = {
  READABLE: "المصدر مقروء",
  READABLE_EMPTY: "المصدر مقروء بلا سجلات",
  DENIED: "محجوب بالصلاحية",
  UNAVAILABLE: "غير متاح",
  INVALID: "استجابة غير صالحة",
  TIMEOUT: "انتهت مهلة الفحص",
};

function csvCell(value: string | number | null): string {
  const raw = value === null ? "" : String(value);
  // Neutralize spreadsheet formula markers even when preceded by tabs or control whitespace.
  const formulaSafe = /^[\u0000-\u0020]*[=+\-@]/.test(raw) ? "'" + raw : raw;
  return '"' + formulaSafe.replace(/"/g, '""') + '"';
}

/**
 * Exports only the currently-read operational source metadata. It deliberately
 * excludes summaries, payloads, error strings, credentials and customer data.
 */
export function buildAdminEngineObservationsCsv(snapshot: AdminEngineObservationSnapshot): string {
  const header = [
    "المحرك",
    "مصدر القراءة",
    "حالة المصدر",
    "حالة التنفيذ",
    "عدد السجلات المقروءة",
    "آخر سجل محفوظ",
    "زمن القراءة بالمللي ثانية",
    "وقت التحقق",
  ];
  const rows = snapshot.items.map((item) => [
    item.title,
    item.source,
    statusLabels[item.sourceStatus] ?? "حالة غير معروفة",
    item.runtimeStatus === "UNKNOWN" ? "غير مثبت" : item.runtimeStatus,
    item.recordCount,
    item.latestRecordAt,
    item.latencyMs,
    item.checkedAt,
  ]);
  return "\uFEFF" + [header, ...rows].map((row) => row.map(csvCell).join(",")).join("\r\n") + "\r\n";
}
