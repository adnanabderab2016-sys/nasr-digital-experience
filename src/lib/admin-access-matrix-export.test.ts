import { describe, expect, it } from "vitest";
import {
  ADMIN_ACCESS_MATRIX_CSV_FILENAME,
  buildAdminAccessMatrixCsv,
  escapeAdminAccessCsvCell,
} from "@/lib/admin-access-matrix-export";
import {
  ADMIN_ACCESS_ROLES,
  ADMIN_NAV_ITEMS,
  ADMIN_OPERATION_RULES,
} from "@/lib/admin-access-matrix";

describe("admin access matrix CSV export", () => {
  it("exports every registered page and operation for every runtime role", () => {
    const csv = buildAdminAccessMatrixCsv();
    const lines = csv.slice(1).trimEnd().split("\r\n");
    const expectedRows = 1 + (ADMIN_NAV_ITEMS.length + ADMIN_OPERATION_RULES.length) * ADMIN_ACCESS_ROLES.length;

    expect(ADMIN_ACCESS_MATRIX_CSV_FILENAME).toBe("aghbari-admin-access-matrix.csv");
    expect(csv.charCodeAt(0)).toBe(0xfeff);
    expect(lines).toHaveLength(expectedRows);
    expect(lines[0]).toContain('"معرّف المورد"');
    expect(csv).toContain('"صفحة","المالية والذمم","finance","الفواتير والتحصيل","/admin/finance","staff","موظف تشغيل","ممنوع"');
    expect(csv).toContain('"عملية","إدارة النظام","role_assignment","إسناد أدوار مستخدمي المؤسسة","","staff","موظف تشغيل","ممنوع"');
    expect(csv).toContain("التفويض النهائي");
  });

  it("quotes CSV delimiters and neutralizes spreadsheet formula prefixes", () => {
    expect(escapeAdminAccessCsvCell('قال "نعم", ثم غادر')).toBe('"قال ""نعم"", ثم غادر"');
    expect(escapeAdminAccessCsvCell('=HYPERLINK("https://example.invalid")')).toBe('"\'=HYPERLINK(""https://example.invalid"")"');
    expect(escapeAdminAccessCsvCell("  +SUM(1,2)")).toBe('"\'  +SUM(1,2)"');
    expect(escapeAdminAccessCsvCell("موظف")).toBe('"موظف"');
  });
});
