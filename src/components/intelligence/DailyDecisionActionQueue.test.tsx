// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { DailyDecisionActionQueue } from "./DailyDecisionActionQueue";
import * as intelligenceCsv from "@/lib/intelligence/intelligence-csv";
import type { DailyDecisionActionEnvelope } from "@/lib/intelligence/daily-decisions";
import type { DecisionCandidate, DecisionPriority } from "@/lib/intelligence/types";
import type { DecisionOutcomeView } from "@/lib/intelligence/decision-outcome-client";

vi.mock("./ActionCard", () => ({
  ActionCard: ({ decision, state, ctaLabel, onContinue }: {
    decision?: DecisionCandidate | null;
    state?: string;
    ctaLabel?: string;
    onContinue?: (decision: DecisionCandidate) => void;
  }) => decision ? (
    <article>
      <h4>{decision.what}</h4>
      <span>{decision.priority}</span>
      <button type="button" onClick={() => onContinue?.(decision)}>{ctaLabel}</button>
    </article>
  ) : <div role="status">{state}</div>,
}));

function makeAction(id: string, priority: DecisionPriority = "P1", domain = "inventory.dead-stock", what = id): DailyDecisionActionEnvelope<{ candidateId: string }> {
  const priorityScore = priority === "P0" ? 400 : priority === "P1" ? 300 : priority === "P2" ? 200 : 100;
  const decision: DecisionCandidate = {
    id, ruleId: domain, ruleVersion: "1.0.0", priority, priorityScore,
    what, why: "سبب", soWhat: "أهمية", impact: null, impactStatus: "WITHHELD", impactReason: "NOT_VERIFIED",
    whatNext: "مراجعة", proof: { evidenceIds: ["evidence:" + id], metricKeys: ["inventory.available"], asOf: "2026-11-28T00:00:00.000Z", formulaVersions: ["rule@1"] },
    owner: "مسؤول", expectedOutcome: "نتيجة", createdAt: "2026-11-28T00:00:00.000Z", expiresAt: null,
  };
  return { decision, payload: { candidateId: id } };
}

function makeSavedOutcome(candidateId: string, state: DecisionOutcomeView["state"]): DecisionOutcomeView {
  return {
    id: "saved-" + candidateId,
    candidateId,
    ruleId: "test.decision",
    ruleVersion: "1.0.0",
    state,
    version: 1,
    ownerProfileId: null,
    ownerLabel: "مسؤول المتابعة",
    expectedOutcome: "توثيق نتيجة المراجعة",
    reason: "تمت المراجعة",
    createdAt: "2026-11-28T00:00:00.000Z",
    updatedAt: "2026-11-28T00:00:00.000Z",
    approvedAt: null,
    assignedAt: null,
    executedAt: null,
    measuredOutcome: null,
    memorySnapshot: null,
    candidateSnapshot: null,
    eventCount: 1,
    history: [],
  };
}

afterEach(() => { cleanup(); vi.restoreAllMocks(); vi.clearAllMocks(); });

describe("DailyDecisionActionQueue", () => {
  it("paginates beyond the first ten actions and preserves the complete loaded population", () => {
    const actions = Array.from({ length: 12 }, (_, index) => makeAction("action-" + (index + 1), "P1", "inventory.dead-stock", "إجراء رقم " + (index + 1)));
    render(<DailyDecisionActionQueue actions={actions} onPersist={vi.fn()} />);
    expect(screen.getByText("إجراء رقم 1")).toBeInTheDocument();
    expect(screen.queryByText("إجراء رقم 11")).not.toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "التالي" }));
    expect(screen.getByText("إجراء رقم 11")).toBeInTheDocument();
    expect(screen.getByText("إجراء رقم 12")).toBeInTheDocument();
    expect(screen.getByText("صفحة 2 من 2")).toBeInTheDocument();
  });

  it("exports all matching loaded decisions rather than only the current ten-card page", () => {
    const actions = Array.from({ length: 12 }, (_, index) =>
      makeAction("csv-action-" + (index + 1), "P1", "inventory.dead-stock", "إجراء رقم " + (index + 1))
    );
    const download = vi.spyOn(intelligenceCsv, "downloadIntelligenceCsv").mockImplementation(() => undefined);
    render(<DailyDecisionActionQueue actions={actions} sourceOmittedCount={3} onPersist={vi.fn()} />);

    fireEvent.click(screen.getByRole("button", { name: "التالي" }));
    expect(screen.getByText("صفحة 2 من 2")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "تصدير النتائج المطابقة CSV (12)" }));

    expect(download).toHaveBeenCalledOnce();
    const [contents, filename] = download.mock.calls[0];
    expect(filename).toBe("daily-decision-actions.csv");
    expect(contents).toContain("إجراء رقم 1");
    expect(contents).toContain("إجراء رقم 12");
    expect(contents).toContain(",3\r\n");
  });

  it("searches Arabic narratives and reveals only matching candidates", () => {
    const actions = [
      makeAction("customer-1", "P1", "customer.retention", "متابعة العميل المتراجع"),
      makeAction("stock-1", "P2", "inventory.dead-stock", "مراجعة الصنف الراكد"),
    ];
    render(<DailyDecisionActionQueue actions={actions} onPersist={vi.fn()} />);
    fireEvent.change(screen.getByLabelText("بحث في الإجراءات"), { target: { value: "العَمِيل" } });
    expect(screen.getByText("متابعة العميل المتراجع")).toBeInTheDocument();
    expect(screen.queryByText("مراجعة الصنف الراكد")).not.toBeInTheDocument();
  });

  it("filters by priority and business domain, and reports source omissions separately", () => {
    const actions = [
      makeAction("customer-1", "P1", "customer.retention", "متابعة العميل"),
      makeAction("stock-1", "P2", "inventory.dead-stock", "مراجعة المخزون"),
      makeAction("cash-1", "P1", "cashflow.receivable", "متابعة التحصيل"),
    ];
    render(<DailyDecisionActionQueue actions={actions} sourceOmittedCount={4} onPersist={vi.fn()} />);
    expect(screen.getByText(/لم تُحمّل 4 إجراءات إضافية/)).toBeInTheDocument();
    fireEvent.change(screen.getByLabelText("مجال الإجراء"), { target: { value: "CUSTOMER" } });
    fireEvent.change(screen.getByLabelText("الأولوية"), { target: { value: "P1" } });
    expect(screen.getByText("متابعة العميل")).toBeInTheDocument();
    expect(screen.queryByText("مراجعة المخزون")).not.toBeInTheDocument();
    expect(screen.queryByText("متابعة التحصيل")).not.toBeInTheDocument();
  });

  it("filters the queue by unsaved, proposed and approved lifecycle states", () => {
    const unsaved = makeAction("unreviewed", "P1", "customer.retention", "إجراء غير محفوظ");
    const proposed = makeAction("proposed", "P2", "customer.retention", "إجراء مقترح");
    const approved = makeAction("approved", "P1", "inventory.replenishment", "إجراء معتمد");
    const savedOutcomes = new Map<string, DecisionOutcomeView>([
      ["proposed", makeSavedOutcome("proposed", "PROPOSED")],
      ["approved", makeSavedOutcome("approved", "APPROVED")],
    ]);
    render(<DailyDecisionActionQueue
      actions={[unsaved, proposed, approved]}
      savedOutcomes={savedOutcomes}
      onPersist={vi.fn()}
    />);

    const lifecycle = screen.getByLabelText("حالة دورة القرار");
    expect(screen.getByRole("option", { name: "كل الحالات (3)" })).toBeInTheDocument();
    expect(screen.getByRole("option", { name: "غير محفوظ (1)" })).toBeInTheDocument();
    expect(screen.getByRole("option", { name: "مقترح (1)" })).toBeInTheDocument();
    expect(screen.getByRole("option", { name: "معتمد (1)" })).toBeInTheDocument();
    expect(screen.getByText("إجراء غير محفوظ")).toBeInTheDocument();
    expect(screen.getByText("إجراء مقترح")).toBeInTheDocument();
    expect(screen.getByText("إجراء معتمد")).toBeInTheDocument();

    fireEvent.change(lifecycle, { target: { value: "UNSAVED" } });
    expect(screen.getByText("إجراء غير محفوظ")).toBeInTheDocument();
    expect(screen.queryByText("إجراء مقترح")).not.toBeInTheDocument();
    expect(screen.queryByText("إجراء معتمد")).not.toBeInTheDocument();

    fireEvent.change(lifecycle, { target: { value: "APPROVED" } });
    expect(screen.getByText("إجراء معتمد")).toBeInTheDocument();
    expect(screen.queryByText("إجراء غير محفوظ")).not.toBeInTheDocument();
    expect(screen.queryByText("إجراء مقترح")).not.toBeInTheDocument();
  });

  it("searches saved decision reasons and owner metadata", () => {
    const savedAction = makeAction("saved-audit-search", "P1", "customer.retention", "متابعة العميل");
    const freshAction = makeAction("fresh-audit-search", "P2", "inventory.dead-stock", "مراجعة المخزون");
    const outcome: DecisionOutcomeView = {
      ...makeSavedOutcome("saved-audit-search", "APPROVED"),
      ownerLabel: "مسؤول المشتريات",
      reason: "اعتماد المراجعة بعد الاتصال",
      measuredOutcome: {
        metricKey: "customer.repeat_purchase_count",
        value: 18,
        unit: "COUNT" as const,
        currency: null,
        period: { from: "2026-11-01", to: "2026-11-28" },
        asOf: "2026-11-28T13:00:00.000Z",
        measuredAt: "2026-11-28T13:05:00.000Z",
        formulaId: "customer.repeat_purchase",
        formulaVersion: "1.0.0",
        evidenceIds: ["measurement-evidence-1"],
        status: "VERIFIED" as const,
        completeness: "COMPLETE",
        quality: "ACCEPTABLE",
      },
    };
    render(<DailyDecisionActionQueue
      actions={[savedAction, freshAction]}
      savedOutcomes={new Map([[savedAction.payload.candidateId, outcome]])}
      onPersist={vi.fn()}
    />);

    fireEvent.change(screen.getByLabelText("بحث في الإجراءات"), { target: { value: "اعتماد المراجعة" } });
    expect(screen.getByText("متابعة العميل")).toBeInTheDocument();
    expect(screen.queryByText("مراجعة المخزون")).not.toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("بحث في الإجراءات"), { target: { value: "مسؤول المشتريات" } });
    expect(screen.getByText("متابعة العميل")).toBeInTheDocument();
    expect(screen.queryByText("مراجعة المخزون")).not.toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("بحث في الإجراءات"), { target: { value: "customer.repeat_purchase_count" } });
    expect(screen.getByText("متابعة العميل")).toBeInTheDocument();
    expect(screen.queryByText("مراجعة المخزون")).not.toBeInTheDocument();
  });

  it("marks server-saved candidates and prevents a second proposal action", () => {
    const saved: DecisionOutcomeView = {
      id: "saved-outcome-1",
      candidateId: "inventory-decision-1",
      ruleId: "inventory.replenishment",
      ruleVersion: "1.0.0",
      state: "APPROVED",
      version: 2,
      ownerProfileId: null,
      ownerLabel: "مسؤول المشتريات",
      expectedOutcome: "مراجعة إعادة التوريد",
      reason: "تمت المراجعة",
      createdAt: "2026-11-28T00:00:00.000Z",
      updatedAt: "2026-11-28T01:00:00.000Z",
      approvedAt: "2026-11-28T00:30:00.000Z",
      assignedAt: null,
      executedAt: null,
      measuredOutcome: null,
      memorySnapshot: null,
      candidateSnapshot: null,
      eventCount: 2,
      history: [],
    };
    const onPersist = vi.fn();
    const selected = makeAction("inventory-decision-1", "P1", "inventory.replenishment", "توصية توريد موثقة");
    const fresh = makeAction("inventory-decision-2", "P2", "inventory.dead-stock", "مراجعة صنف آخر");
    render(<DailyDecisionActionQueue actions={[selected, fresh]} savedOutcomes={new Map([[saved.candidateId, saved]])} onPersist={onPersist} />);

    expect(screen.getByText("الإجراء محفوظ بالفعل في دورة القرارات")).toBeInTheDocument();
    expect(screen.getByText("الحالة: معتمد · الإصدار 2")).toBeInTheDocument();
    expect(screen.getByText("المسؤول: مسؤول المشتريات")).toBeInTheDocument();
    expect(screen.getByRole("button", { name: "حفظ الإجراء في دورة القرارات" })).toBeInTheDocument();
    expect(screen.getAllByRole("button", { name: "حفظ الإجراء في دورة القرارات" })).toHaveLength(1);
    expect(screen.queryByTestId("daily-saved-decision")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "حفظ الإجراء في دورة القرارات" }));
    expect(onPersist).toHaveBeenCalledWith(fresh.decision, fresh.payload.candidateId);
  });

  it("passes the exact selected candidate identity to the durable persistence callback", () => {
    const onPersist = vi.fn();
    const selected = makeAction("inventory-decision-1", "P1", "inventory.replenishment", "توصية توريد موثقة");
    render(<DailyDecisionActionQueue actions={[selected]} onPersist={onPersist} />);
    fireEvent.click(screen.getByRole("button", { name: "حفظ الإجراء في دورة القرارات" }));
    expect(onPersist).toHaveBeenCalledWith(selected.decision, "inventory-decision-1");
  });

  it("finds an action by the source evidence snapshot day in the mounted queue", () => {
    const base = makeAction("snapshot-action", "P1", "customer.retention", "متابعة العميل من لقطة المصدر");
    const snapshot = {
      ...base,
      decision: {
        ...base.decision,
        proof: { ...base.decision.proof, asOf: "2026-11-15T09:30:00.000Z" },
      },
    };
    const other = makeAction("other-action", "P2", "inventory.dead-stock", "مراجعة المخزون");
    render(<DailyDecisionActionQueue actions={[snapshot, other]} onPersist={vi.fn()} />);

    const search = screen.getByLabelText("بحث في الإجراءات");
    expect(search).toHaveAttribute("placeholder", expect.stringContaining("يوم لقطة المصدر"));
    fireEvent.change(search, { target: { value: "2026-11-15" } });

    expect(screen.getByText("متابعة العميل من لقطة المصدر")).toBeInTheDocument();
    expect(screen.queryByText("مراجعة المخزون")).not.toBeInTheDocument();
  });
});
