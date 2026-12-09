import {
  ADMIN_ACCESS_ROLES,
  ADMIN_NAV_GROUPS,
  ADMIN_OPERATION_RULES,
  operationAllowed,
  operationDenialReason,
  pageAccessReason,
} from "@/lib/admin-access-matrix";

export const ADMIN_ACCESS_MATRIX_CSV_FILENAME = "aghbari-admin-access-matrix.csv";

const EXECUTION_CAVEAT =
  "عرض توثيقي لسياسة الواجهة؛ هذا ليس إثباتاً لصلاحية الخادم، والتفويض النهائي يبقى لخدمات RPC وسياسات RLS.";

export function escapeAdminAccessCsvCell(value: unknown): string {
  const text = String(value ?? "");
  const protectedText = /^[\u0000-\u0020]*[=+\-@]/.test(text) ? `'${text}` : text;
  return `"${protectedText.replace(/"/g, '""')}"`;
}

/**
 * Exports the canonical UI access registry as a complete role × page and
 * role × operation matrix. This is an explanatory governance snapshot only;
 * it never acts as an authorization decision or writes access configuration.
 */
export function buildAdminAccessMatrixCsv(): string {
  const rows: string[][] = [[
    "نوع المورد",
    "المجموعة",
    "معرّف المورد",
    "اسم المورد",
    "المسار",
    "معرّف الدور",
    "الدور",
    "القرار",
    "الحدود أو سبب القرار",
    "مرجع التنفيذ",
  ]];

  for (const group of ADMIN_NAV_GROUPS) {
    for (const item of group.items) {
      for (const role of ADMIN_ACCESS_ROLES) {
        const reason = pageAccessReason(role.id, item.id);
        const allowed = reason.startsWith("مسموح");
        rows.push([
          "صفحة",
          group.label,
          item.id,
          item.label,
          item.path,
          role.id,
          role.label,
          allowed ? "مسموح" : "ممنوع",
          reason,
          EXECUTION_CAVEAT,
        ]);
      }
    }
  }

  for (const operation of ADMIN_OPERATION_RULES) {
    for (const role of ADMIN_ACCESS_ROLES) {
      const allowed = operationAllowed(role.id, operation.id);
      rows.push([
        "عملية",
        operation.area,
        operation.id,
        operation.label,
        "",
        role.id,
        role.label,
        allowed ? "مسموح" : "ممنوع",
        allowed ? operation.limit : operationDenialReason(role.id, operation.id),
        EXECUTION_CAVEAT,
      ]);
    }
  }

  return "\uFEFF" + rows.map((row) => row.map(escapeAdminAccessCsvCell).join(",")).join("\r\n") + "\r\n";
}
