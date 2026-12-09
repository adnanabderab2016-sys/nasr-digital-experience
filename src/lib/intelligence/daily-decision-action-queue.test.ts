import { describe, expect, it } from "vitest";
import { rankDailyDecisionActions } from "./daily-decisions";
import { buildDailyDecisionActionQueueCsv, filterAndPaginateDailyDecisionActions, normalizeDailyDecisionActionSearch } from "./daily-decision-action-queue";
import type { DailyDecisionActionEnvelope } from "./daily-decisions";
import type { DecisionCandidate, DecisionPriority } from "./types";
import type { DecisionOutcomeView } from "./decision-outcome-client";

function action(id: string, priority: DecisionPriority = "P2", ruleId = "inventory.dead-stock.remediation", what = id): DailyDecisionActionEnvelope<{ candidateId: string }> {
  const score = priority === "P0" ? 400 : priority === "P1" ? 300 : priority === "P2" ? 200 : 100;
  const decision: DecisionCandidate = {
    id,
    ruleId,
    ruleVersion: "1.0.0",
    priority,
    priorityScore: score,
    what,
    why: "سبب موثق",
    soWhat: "الأهمية",
    impact: null,
    impactStatus: "WITHHELD",
    impactReason: "SOURCE_NOT_AVAILABLE",
    whatNext: "راجع المصدر ثم اعتمد الإجراء",
    proof: { evidenceIds: ["evidence:" + id], metricKeys: ["inventory.available"], asOf: "2026-11-28T00:00:00.000Z", formulaVersions: ["inventory.rule@1.0.0"] },
    owner: "مسؤول المتجر",
    expectedOutcome: "نتيجة قابلة للقياس",
    createdAt: "2026-11-28T00:00:00.000Z",
    expiresAt: null,
  };
  return { decision, payload: { candidateId: id } };
}

describe("daily decision action queue", () => {
  it("ranks all actions, not only the ten-card shortlist, and deduplicates stable identities", () => {
    const input = Array.from({ length: 14 }, (_, index) => action("action-" + String(index + 1).padStart(2, "0"), index < 4 ? "P1" : "P2"));
    const ranked = rankDailyDecisionActions([...input, { ...input[0], payload: { candidateId: "duplicate" } }]);
    expect(ranked).toHaveLength(14);
    expect(ranked.slice(0, 4).map(item => item.decision.priority)).toEqual(["P1", "P1", "P1", "P1"]);
    expect(ranked[13].decision.id).toBe("action-14");
  });

  it("normalizes Arabic diacritics, alef variants, ta marbuta and Arabic digits", () => {
    expect(normalizeDailyDecisionActionSearch("إِجْراء ١٢، العميلة")).toBe("اجراء 12، العميله");
  });

  it("searches the full proof and narrative and reports priority counts before the priority filter", () => {
    const actions = [
      action("customer-1", "P1", "customer.retention", "متابعة العَمِيل المتأخر"),
      action("stock-1", "P2", "inventory.dead-stock", "مراجعة الصنف الراكد"),
      action("cash-1", "P2", "cashflow.receivable", "تحصيل مستحق"),
    ];
    const result = filterAndPaginateDailyDecisionActions(actions, {
      searchText: "العميل",
      priority: "P2",
      domain: "CUSTOMER",
      requestedPage: 0,
    });
    expect(result.totalCount).toBe(0);
    expect(result.searchCount).toBe(1);
    expect(result.countsByPriority.P1).toBe(1);
  });

  it("filters by domain and priority, then clamps the requested page after a source shrink", () => {
    const actions = [
      ...Array.from({ length: 12 }, (_, index) => action("stock-" + index, "P1", "inventory.replenishment", "صنف " + index)),
      action("customer-1", "P2", "customer.retention", "متابعة العميل"),
    ];
    const first = filterAndPaginateDailyDecisionActions(actions, {
      searchText: "", priority: "P1", domain: "INVENTORY", requestedPage: 0, pageSize: 5,
    });
    expect(first.totalCount).toBe(12);
    expect(first.pageCount).toBe(3);
    expect(first.countsByPriority.P1).toBe(12);
    const last = filterAndPaginateDailyDecisionActions(actions, {
      searchText: "", priority: "P1", domain: "INVENTORY", requestedPage: 99, pageSize: 5,
    });
    expect(last.page).toBe(2);
    expect(last.items).toHaveLength(2);
    const shrunk = filterAndPaginateDailyDecisionActions(actions.slice(0, 2), {
      searchText: "", priority: "P1", domain: "INVENTORY", requestedPage: 99, pageSize: 5,
    });
    expect(shrunk.page).toBe(0);
    expect(shrunk.items).toHaveLength(2);
  });

  it("searches saved decision audit metadata without mutating the original candidate", () => {
    const candidate = action("saved-search", "P1", "customer.retention", "متابعة العميل");
    const result = filterAndPaginateDailyDecisionActions([candidate], {
      searchText: "اعتماد المراجعة",
      priority: "ALL",
      domain: "ALL",
      requestedPage: 0,
      searchableMetadata: new Map([[candidate.decision.id, "مسؤول المشتريات اعتماد المراجعة بعد تحديث السجل"]]),
    });

    expect(result.items).toHaveLength(1);
    expect(result.items[0].decision).toBe(candidate.decision);
    expect(result.items[0].decision.what).toBe("متابعة العميل");
  });

  it("retains all filtered rows for export even when the visible page contains only a subset", () => {
    const actions = Array.from({ length: 23 }, (_, index) =>
      action("export-" + index, "P1", "customer.retention", "متابعة عميل " + index)
    );
    const result = filterAndPaginateDailyDecisionActions(actions, {
      searchText: "عميل",
      priority: "P1",
      domain: "CUSTOMER",
      requestedPage: 2,
      pageSize: 10,
    });

    expect(result.items).toHaveLength(3);
    expect(result.filteredItems).toHaveLength(23);
    expect(result.totalCount).toBe(23);
  });

  it("exports filtered decisions with Arabic metadata, source omissions and spreadsheet-safe text", () => {
    const injected = action("export-injection", "P1", "customer.retention", "=HYPERLINK(\"https://example.invalid\")");
    const ordinary = action("export-ordinary", "P2", "inventory.replenishment", "مراجعة إعادة التوريد");
    const saved = {
      state: "APPROVED",
      version: 3,
      updatedAt: "2026-11-28T13:00:00.000Z",
      ownerLabel: "مسؤول المشتريات",
      reason: "اعتماد بعد مراجعة الإثبات",
      eventCount: 2,
      history: [{
        id: "event-approved",
        type: "APPROVED",
        version: 3,
        at: "2026-11-28T13:00:00.000Z",
        actorRole: "manager",
        reason: "اعتماد بعد مراجعة الإثبات",
      }],
      measuredOutcome: {
        metricKey: "customer.repeat_purchase_count",
        value: 18,
        unit: "COUNT",
        status: "VERIFIED",
        completeness: "COMPLETE",
        quality: "ACCEPTABLE",
        period: { from: "2026-11-01", to: "2026-11-28" },
        asOf: "2026-11-28T13:00:00.000Z",
        formulaId: "customer.repeat_purchase",
        formulaVersion: "1.0.0",
        measuredAt: "2026-11-28T13:00:00.000Z",
        evidenceIds: ["measurement-evidence-1"],
      },
    } as unknown as DecisionOutcomeView;
    const csv = buildDailyDecisionActionQueueCsv(
      [injected, ordinary],
      new Map([["export-ordinary", saved]]),
      7,
      { searchText: "عميل", priority: "ALL", domain: "ALL", lifecycle: "ALL", loadedCount: 19 },
    );

    expect(csv.startsWith("\uFEFF")).toBe(true);
    expect(csv).toContain("\r\n");
    expect(csv).toContain("طابور إجراءات القرار اليومية");
    expect(csv).toContain("إجراءات متابعة العملاء غير المحملة");
    expect(csv).toContain(",7\r\n");
    expect(csv).toContain('"ALL"');
    expect(csv).toContain("'=HYPERLINK(");
    expect(csv).toContain("مراجعة إعادة التوريد");
    expect(csv).toContain("معتمد");
    expect(csv).toContain("مسؤول المشتريات");
    expect(csv).toContain("اعتماد بعد مراجعة الإثبات");
    expect(csv).toContain('"عدد الإجراءات المحملة من المصادر",19');
    expect(csv).toContain("customer.repeat_purchase_count");
    // Numeric measures remain unquoted; adjacent metric identity and unit stay quoted.
    expect(csv).toContain('"customer.repeat_purchase_count",18,"COUNT"');
    expect(csv).toContain("measurement-evidence-1");
    expect(csv).toContain("APPROVED / 2026-11-28T13:00:00.000Z / manager");
    expect(csv).toContain("حدود التنفيذ");
    expect(csv).toContain("وقت لقطة الدليل");
  });

  it("searches actions by the source snapshot timestamp", () => {
    const base = action("snapshot-review", "P1");
    const snapshot = {
      ...base,
      decision: {
        ...base.decision,
        proof: { ...base.decision.proof, asOf: "2026-11-15T09:30:00.000Z" },
      },
    };
    const result = filterAndPaginateDailyDecisionActions([snapshot, action("other")], {
      searchText: "2026-11-15",
      priority: "ALL",
      domain: "ALL",
      requestedPage: 0,
    });

    expect(result.totalCount).toBe(1);
    expect(result.items[0].decision.id).toBe("snapshot-review");
  });
});
