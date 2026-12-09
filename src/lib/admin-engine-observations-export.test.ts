import { describe, expect, it } from "vitest";
import type { AdminEngineObservationSnapshot } from "@/lib/admin-operation-engine-observations";
import { buildAdminEngineObservationsCsv } from "@/lib/admin-engine-observations-export";

const snapshot: AdminEngineObservationSnapshot = {
  checkedAt: "2026-12-08T00:00:00.000Z",
  items: [{
    id: "import",
    title: "محرك الاستيراد",
    source: "public.import_jobs · fetchImportJobsPage",
    sourceStatus: "READABLE_EMPTY",
    runtimeStatus: "UNKNOWN",
    checkedAt: "2026-12-08T00:00:00.000Z",
    latencyMs: 12,
    recordCount: 0,
    latestRecordAt: null,
    summary: "لا توجد دفعات",
    boundary: "قراءة فقط",
  }],
};

describe("buildAdminEngineObservationsCsv", () => {
  it("exports only safe source-read metadata with an Arabic UTF-8 BOM and CRLF", () => {
    const csv = buildAdminEngineObservationsCsv(snapshot);
    expect(csv.startsWith("\uFEFF")).toBe(true);
    expect(csv).toContain("المحرك");
    expect(csv).toContain("المصدر مقروء بلا سجلات");
    expect(csv).toContain('"0"');
    expect(csv).toContain('"غير مثبت"');
    expect(csv).toContain("\r\n");
    expect(csv).not.toContain("لا توجد دفعات");
    expect(csv).not.toContain("قراءة فقط");
  });

  it("neutralizes spreadsheet formulas and escapes quotes in source values", () => {
    const hostile: AdminEngineObservationSnapshot = {
      checkedAt: snapshot.checkedAt,
      items: [{
        ...snapshot.items[0],
        title: '=HYPERLINK("https://invalid.test")',
        source: '+SUM(1,1)',
      }],
    };
    const csv = buildAdminEngineObservationsCsv(hostile);
    expect(csv).toContain('"\'=HYPERLINK(""https://invalid.test"")"');
    expect(csv).toContain('"\'+SUM(1,1)"');
  });

  it("neutralizes a formula marker preceded by a tab control character", () => {
    const hostile: AdminEngineObservationSnapshot = {
      checkedAt: snapshot.checkedAt,
      items: [{
        ...snapshot.items[0],
        source: "\t=CMD()",
      }],
    };
    const csv = buildAdminEngineObservationsCsv(hostile);
    expect(csv).toContain('"\'\t=CMD()"');
  });

});
