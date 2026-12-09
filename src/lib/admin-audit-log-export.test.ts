import { describe, expect, it } from "vitest";
import {
  buildAdminAuditLogPageCsv,
  projectAdminAuditLogExportRow,
} from "@/lib/admin-audit-log-export";

describe("admin audit log page export", () => {
  it("projects only the display-safe audit fields and shortens identifiers", () => {
    expect(projectAdminAuditLogExportRow({
      actor_id: "actor-1234567890",
      action: "pricing_rule.updated",
      entity_type: "pricing_rule",
      entity_id: "entity-1234567890",
    }, "تعديل قاعدة تسعير", "٧ ديسمبر ٢٠٢٦ ٠٤:٠٠")).toEqual({
      occurredAt: "٧ ديسمبر ٢٠٢٦ ٠٤:٠٠",
      action: "تعديل قاعدة تسعير",
      entityType: "pricing_rule",
      entityId: "entity-1",
      actor: "actor-12",
    });
  });

  it("labels the export as the filtered current page and emits Arabic UTF-8 CSV", () => {
    const csv = buildAdminAuditLogPageCsv(3, [{
      occurredAt: "٧ ديسمبر ٢٠٢٦",
      action: "تعديل قاعدة تسعير",
      entityType: "pricing_rule",
      entityId: "a1b2c3d4",
      actor: "12345678",
    }]);

    expect(csv.startsWith("\uFEFF")).toBe(true);
    expect(csv).toContain('"نطاق التصدير","الصفحة الحالية فقط بعد تطبيق مرشحات البحث ونوع الإجراء والنطاق الزمني؛ لا يمثل كامل سجل المؤسسة."');
    expect(csv).toContain('"بداية النطاق الزمني","غير محدد"');
    expect(csv).toContain('"نهاية النطاق الزمني","غير محدد"');
    expect(csv).toContain('"تفسير التاريخ","تاريخ محلي حسب توقيت الجهاز"');
    expect(csv).toContain('"رقم الصفحة","3"');
    expect(csv).toContain('"عدد السجلات","1"');
    expect(csv).toContain('"التاريخ","الإجراء","نوع الكيان","معرف الكيان (مختصر)","منفذ الحدث (مختصر)"');
    expect(csv).toContain('"a1b2c3d4","12345678"');
    expect(csv.endsWith("\r\n")).toBe(true);
  });

  it("records the applied local date range in the page export", () => {
    const csv = buildAdminAuditLogPageCsv(2, [], { fromDate: "2026-12-01", toDate: "2026-12-08" });
    expect(csv).toContain('"بداية النطاق الزمني","2026-12-01"');
    expect(csv).toContain('"نهاية النطاق الزمني","2026-12-08"');
  });

  it("escapes CSV quotes and neutralizes spreadsheet formulas in text cells", () => {
    const csv = buildAdminAuditLogPageCsv(1, [{
      occurredAt: "  =HYPERLINK(\"https://example.invalid\")",
      action: "+SUM(1,2)",
      entityType: "@cmd",
      entityId: "-1+1",
      actor: "normal",
    }]);

    expect(csv).toContain('"\'  =HYPERLINK(""https://example.invalid"")"');
    expect(csv).toContain('"\'+SUM(1,2)"');
    expect(csv).toContain('"\'@cmd"');
    expect(csv).toContain('"\'-1+1"');
  });

  it("falls back to a safe page number for invalid input", () => {
    expect(buildAdminAuditLogPageCsv(0, [])).toContain('"رقم الصفحة","1"');
  });
});
