export type AdminAuditLogExportSourceRow = Readonly<{
  actor_id: string | null;
  action: string;
  entity_type: string | null;
  entity_id: string | null;
}>;

export type AdminAuditLogExportRow = Readonly<{
  occurredAt: string;
  action: string;
  entityType: string;
  entityId: string;
  actor: string;
}>;

/** Keep exported identifiers at the same eight-character disclosure level as the visible audit table. */
export function projectAdminAuditLogExportRow(
  row: AdminAuditLogExportSourceRow,
  actionLabel: string,
  occurredAt: string,
): AdminAuditLogExportRow {
  return {
    occurredAt,
    action: actionLabel,
    entityType: row.entity_type ?? "—",
    entityId: row.entity_id ? row.entity_id.slice(0, 8) : "—",
    actor: row.actor_id ? row.actor_id.slice(0, 8) : "النظام",
  };
}

function csvCell(value: string | number): string {
  const text = String(value).replace(/\r\n?/g, "\n");
  const formulaSafe = /^[\s\u0000-\u001f]*[=+\-@]/.test(text) ? "'" + text : text;
  return '"' + formulaSafe.replace(/"/g, '""') + '"';
}

/**
 * Exports only the filtered rows already loaded for the requested page.
 * It deliberately does not imply that the file contains the institution's full audit history.
 */
export function buildAdminAuditLogPageCsv(
  page: number,
  rows: readonly AdminAuditLogExportRow[],
  dateRange: Readonly<{ fromDate?: string; toDate?: string }> = {},
): string {
  const safePage = Number.isSafeInteger(page) && page > 0 ? page : 1;
  const csvRows: readonly (readonly (string | number)[])[] = [
    ["التقرير", "سجل التدقيق"],
    ["نطاق التصدير", "الصفحة الحالية فقط بعد تطبيق مرشحات البحث ونوع الإجراء والنطاق الزمني؛ لا يمثل كامل سجل المؤسسة."],
    ["بداية النطاق الزمني", dateRange.fromDate || "غير محدد"],
    ["نهاية النطاق الزمني", dateRange.toDate || "غير محدد"],
    ["تفسير التاريخ", "تاريخ محلي حسب توقيت الجهاز"],
    ["رقم الصفحة", safePage],
    ["عدد السجلات", rows.length],
    [],
    ["التاريخ", "الإجراء", "نوع الكيان", "معرف الكيان (مختصر)", "منفذ الحدث (مختصر)"],
    ...rows.map((row) => [
      row.occurredAt,
      row.action,
      row.entityType,
      row.entityId,
      row.actor,
    ]),
  ];

  return "\uFEFF" + csvRows.map((row) => row.map(csvCell).join(",")).join("\r\n") + "\r\n";
}
