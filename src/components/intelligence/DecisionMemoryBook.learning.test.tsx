// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
vi.mock("@/lib/auth", () => ({ useAuth: () => ({ user: null }) }));

import { DecisionMemoryBook } from "./DecisionMemoryBook";
import type { DecisionMemoryBookResult, DecisionMemoryRecord } from "@/lib/intelligence/decision-memory";
import type {
  DecisionPolicyLearningCandidate,
  DecisionPolicyLearningEvent,
} from "@/lib/intelligence/decision-policy-learning-client";

afterEach(() => {
  cleanup();
});

const { suggestions, fetchCandidates, createCandidate, commandCandidate } = vi.hoisted(() => ({
  suggestions: vi.fn(),
  fetchCandidates: vi.fn(),
  createCandidate: vi.fn(),
  commandCandidate: vi.fn(),
}));

vi.mock("@/lib/intelligence/decision-memory", async importOriginal => {
  const actual = await importOriginal<typeof import("@/lib/intelligence/decision-memory")>();
  return { ...actual, buildDecisionPolicyReviewSuggestions: suggestions };
});
vi.mock("@/lib/intelligence/decision-policy-learning-client", () => ({
  fetchDecisionPolicyLearningCandidates: fetchCandidates,
  createDecisionPolicyLearningCandidate: createCandidate,
  commandDecisionPolicyLearningCandidate: commandCandidate,
}));

const actorId = "22222222-2222-4222-8222-222222222222";
const candidateId = "33333333-3333-4333-8333-333333333333";
const decisionId = "44444444-4444-4444-8444-444444444444";
const eventId = "55555555-5555-4555-8555-555555555555";
const at = "2026-11-17T01:00:00.000Z";
const period = { from: "2026-11-17", to: "2026-12-17" };

function makeEvent(type: DecisionPolicyLearningEvent["type"], version: number): DecisionPolicyLearningEvent {
  return {
    id: eventId,
    type,
    version,
    at,
    actorProfileId: actorId,
    actorRole: "manager",
    reason: type === "CREATE" ? null : "مراجعة مرشح التعلم",
  };
}
function makeCandidate(
  state: DecisionPolicyLearningCandidate["state"] = "DRAFT",
  version = 1,
): DecisionPolicyLearningCandidate {
  const history: DecisionPolicyLearningEvent[] = [makeEvent("CREATE", 1)];
  if (version >= 2) history.push(makeEvent("SUBMIT_FOR_REVIEW", 2));
  return {
    id: candidateId,
    ruleId: "cashflow.collection.followup",
    baseProfileVersion: "1.0.0",
    candidateVersion: 2,
    state,
    version,
    createdByProfileId: actorId,
    createdByRole: "manager",
    submittedByProfileId: version >= 2 ? actorId : null,
    submittedAt: version >= 2 ? at : null,
    reviewedByProfileId: state === "APPROVED" || state === "REJECTED" ? "66666666-6666-4666-8666-666666666666" : null,
    reviewedAt: state === "APPROVED" || state === "REJECTED" ? at : null,
    reviewReason: state === "APPROVED" || state === "REJECTED" ? "اعتماد للمراجعة فقط" : null,
    createdAt: at,
    updatedAt: at,
    candidateSnapshot: {
      schemaVersion: "1.0.0",
      purpose: "CALIBRATION_REVIEW_ONLY_NOT_ACTIVE",
      ruleId: "cashflow.collection.followup",
      baseProfileVersion: "1.0.0",
      candidateVersion: 2,
      metricContext: {
        metricKey: "cashflow.expected_collections",
        unit: "CURRENCY",
        currency: "YER",
        unitOfMeasure: null,
        period,
        formulaId: "nasr1.receivables-outstanding",
        formulaVersion: "1",
      },
      sourceDecisionIds: [decisionId],
      sourceMemorySnapshots: [{
        decisionId,
        snapshotId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        version: 1,
        capturedAt: at,
      }],
      observations: [{
        decisionId,
        createdAt: at,
        expected: {
          metricKey: "cashflow.expected_collections", value: 200, unit: "CURRENCY",
          status: "VERIFIED", completeness: "COMPLETE", quality: "ACCEPTABLE",
          currency: "YER", unitOfMeasure: null, period, asOf: at,
          formulaId: "nasr1.receivables-outstanding", formulaVersion: "1",
          evidenceIds: ["dmexpected:snapshot:invoice:1"],
        },
        actual: {
          metricKey: "cashflow.expected_collections", value: 180, unit: "CURRENCY",
          status: "VERIFIED", completeness: "COMPLETE", quality: "ACCEPTABLE",
          currency: "YER", unitOfMeasure: null, period, asOf: at,
          formulaId: "nasr1.receivables-outstanding", formulaVersion: "1",
          evidenceIds: ["dmactual:snapshot:invoice:1"],
        },
        difference: -20, differencePercent: -10, lessons: ["تحسين توقيت المتابعة"],
        evidenceIds: ["dmexpected:snapshot:invoice:1", "dmactual:snapshot:invoice:1"],
      }],
      calibration: {
        sampleCount: 1, meanExpectedValue: 200, meanActualValue: 180,
        meanSignedDifference: -20, medianSignedDifference: -20, meanAbsoluteDifference: 20,
        meanAbsoluteDifferencePercent: 10, percentageSampleCount: 1, zeroBaselineCount: 0,
        aboveExpectedCount: 0, belowExpectedCount: 1, equalExpectedCount: 0,
      },
      lessons: ["تحسين توقيت المتابعة"],
      evidenceIds: ["dmexpected:snapshot:invoice:1", "dmactual:snapshot:invoice:1"],
      activeProfileChanged: false,
      activationInstruction: "NOT_ACTIVE_UNTIL_A_SEPARATE_EXPLICIT_PROFILE_RELEASE",
      sourceCoverage: "SELECTED_VERIFIED_MEASUREMENTS",
    },
    eventCount: history.length,
    history,
  };
}
const suggestion = {
  id: "review-suggestion",
  ruleId: "cashflow.collection.followup",
  ruleVersion: "1.0.0",
  metricKey: "cashflow.expected_collections",
  unit: "CURRENCY" as const,
  currency: "YER",
  unitOfMeasure: null,
  period,
  formulaId: "nasr1.receivables-outstanding",
  formulaVersion: "1",
  status: "DRAFT_REQUIRES_HUMAN_REVIEW" as const,
  observations: [{
    decisionId,
    createdAt: at,
    expected: {
      metricKey: "cashflow.expected_collections", value: 200, unit: "CURRENCY" as const,
      currency: "YER", unitOfMeasure: null, period, asOf: at,
      formulaId: "nasr1.receivables-outstanding", formulaVersion: "1", evidenceIds: ["expected:evidence"],
    },
    actual: {
      metricKey: "cashflow.expected_collections", value: 180, unit: "CURRENCY" as const,
      currency: "YER", unitOfMeasure: null, period, asOf: at,
      formulaId: "nasr1.receivables-outstanding", formulaVersion: "1", evidenceIds: ["actual:evidence"],
    },
    difference: -20,
    differencePercent: -10,
    lessons: ["تحسين توقيت المتابعة"],
    evidenceIds: ["expected:evidence", "actual:evidence"],
  }],
  calibration: {
    sampleCount: 1, meanExpectedValue: 200, meanActualValue: 180,
    meanSignedDifference: -20, medianSignedDifference: -20,
    meanAbsoluteDifference: 20, meanAbsoluteDifferencePercent: 10,
    percentageSampleCount: 1, zeroBaselineCount: 0,
    aboveExpectedCount: 0, belowExpectedCount: 1, equalExpectedCount: 0,
  },
  lessons: ["تحسين توقيت المتابعة"],
  evidenceIds: ["expected:evidence", "actual:evidence"],
  reviewInstruction: "راجع القاعدة دون تفعيل التغيير.",
};
const emptyCompleteResult: DecisionMemoryBookResult = {
  generatedAt: at,
  policyVersion: "1.0.0",
  status: "VERIFIED",
  loadedCount: 0,
  totalCount: 0,
  completeCount: 0,
  partialCount: 0,
  measuredCount: 0,
  verifiedMeasurementCount: 0,
  correctionCount: 0,
  records: [],
  warnings: [],
};


function makeReviewRecord(overrides:Partial<DecisionMemoryRecord>={}):DecisionMemoryRecord {
  return {
    decisionId,
    candidateRef:"cashflow.expected_collections:YER:2026-11-17:2026-12-17",
    ruleId:"cashflow.collection.followup",
    ruleVersion:"1.0.0",
    state:"APPROVED",
    version:2,
    createdAt:"2026-11-17T00:00:00.000Z",
    updatedAt:"2026-11-18T00:00:00.000Z",
    owner:"مدير المالية",
    ownerProfileId:actorId,
    proposedResult:"مراجعة تحصيل مستحقات العملاء الخاصة",
    decisionReason:"متابعة تحصيل موثقة",
    approvalAt:at,
    executionAt:null,
    eventCount:2,
    events:[],
    legacyMeasurement:null,
    candidateSnapshot:null,
    snapshotVersion:1,
    capturedAt:at,
    snapshot:null,
    problem:"تأخر تحصيل مستحقات العملاء الخاصة",
    factsReviewed:true,
    facts:[],
    opinions:[],
    hypotheses:[],
    assumptionsReviewed:true,
    assumptions:[],
    lessonsReviewed:false,
    withheldFacts:0,
    alternatives:[],
    chosenAlternative:null,
    actionTaken:"مراجعة الفواتير المستحقة",
    reviewDisposition:"SCHEDULED",
    reviewAt:"2020-01-02T23:59:59.000Z",
    expectedMetric:null,
    metricComparison:{status:"WITHHELD",expected:null,actual:null,difference:null,differencePercent:null,reason:"لا يوجد قياس بعد"},
    lessons:[],
    corrections:[],
    missingFields:[],
    warnings:[],
    memoryStatus:"PARTIAL",
    precedents:[],
    ...overrides,
  };
}
describe("DecisionMemoryBook outcome learning controls", () => {
  beforeEach(() => {
    suggestions.mockReset().mockReturnValue([suggestion]);
    fetchCandidates.mockReset().mockResolvedValue({ ok: true, items: [], total: 0 });
    createCandidate.mockReset();
    commandCandidate.mockReset();
  });


  it("shows a saved review follow-up queue and filters only the loaded decision records", async () => {
    const record=makeReviewRecord();
    const result:DecisionMemoryBookResult={
      ...emptyCompleteResult,
      status:"PARTIAL",
      loadedCount:1,
      totalCount:3,
      records:[record],
    };
    render(<DecisionMemoryBook result={result}/>);
    expect(screen.getByText("طابور مراجعة القرارات والمتابعة")).toBeInTheDocument();
    expect(screen.getByText(/متأخرة [0-9]+ يوم/)).toBeInTheDocument();
    expect(screen.getByText(/يغطي الطابور 1 قراراً محمّلاً من أصل 3/)).toBeInTheDocument();
    const overdueTile=screen.getByRole("button",{name:/مراجعات متأخرة/});
    expect(overdueTile).toHaveAttribute("aria-pressed","false");
    fireEvent.click(overdueTile);
    expect(screen.getByText(/فئة طابور المراجعة: مراجعات متأخرة/)).toBeInTheDocument();
    const openRecord=await screen.findByRole("button",{name:"فتح السجل والمراجعة"});
    fireEvent.click(openRecord);
    const openReview=await screen.findByRole("button",{name:"توثيق ذاكرة هذا القرار"});
    await waitFor(()=>expect(openReview).toHaveAttribute("aria-expanded","true"));
    expect(screen.getByText(/نتائج البحث: 1 من 1 قراراً محمّلاً/)).toBeInTheDocument();
    fireEvent.click(overdueTile);
    expect(overdueTile).toHaveAttribute("aria-pressed","true");
    expect(screen.getByText(/فئة طابور المراجعة: مراجعات متأخرة/)).toBeInTheDocument();
    fireEvent.click(overdueTile);
    expect(overdueTile).toHaveAttribute("aria-pressed","false");
    expect(screen.queryByText(/فئة طابور المراجعة: مراجعات متأخرة/)).not.toBeInTheDocument();

    const search=screen.getByLabelText("بحث في القرارات المحمّلة");
    fireEvent.change(search,{target:{value:"مصطلح لا يوجد"}});
    expect(screen.getByText("لا توجد قرارات تطابق البحث أو الحالة المحددة.")).toBeInTheDocument();
    fireEvent.change(search,{target:{value:"تحصيل مستحقات"}});
    expect(screen.getAllByText("مراجعة تحصيل مستحقات العملاء الخاصة").length).toBeGreaterThan(0);
    expect(screen.getByText(/نتائج البحث: 1 من 1 قراراً محمّلاً/)).toBeInTheDocument();
    fireEvent.change(screen.getByLabelText("تصفية حسب جودة الذاكرة"),{target:{value:"VERIFIED"}});
    expect(screen.getByText("لا توجد قرارات تطابق البحث أو الحالة المحددة.")).toBeInTheDocument();
    fireEvent.change(screen.getByLabelText("تصفية حسب جودة الذاكرة"),{target:{value:"PARTIAL"}});
    expect(screen.getByText(/نتائج البحث: 1 من 1 قراراً محمّلاً/)).toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("أفق متابعة المراجعات"),{target:{value:"7"}});
    expect(screen.getByText("الأفق: 7 أيام")).toBeInTheDocument();
  });

  it("loads saved learning candidates from the server in pages and preserves the real total", async () => {
    const firstPage = makeCandidate("DRAFT", 1);
    const secondPage = { ...makeCandidate("IN_REVIEW", 2), id: "77777777-7777-4777-8777-777777777777" };
    fetchCandidates
      .mockResolvedValueOnce({ ok: true, items: [firstPage], total: 51 })
      .mockResolvedValueOnce({ ok: true, items: [secondPage], total: 51 })
      .mockResolvedValueOnce({ ok: true, items: [firstPage], total: 51 });
    render(<DecisionMemoryBook result={emptyCompleteResult} />);

    expect(await screen.findByText("مسودة محفوظة")).toBeInTheDocument();
    expect(screen.getByText("عرض 1–1 من 51 مرشحاً · الصفحة 1 من 2")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "التالي" }));
    expect(await screen.findByText("قيد المراجعة المستقلة")).toBeInTheDocument();
    expect(fetchCandidates).toHaveBeenNthCalledWith(2, 50, 50);
    expect(screen.getByText("عرض 51–51 من 51 مرشحاً · الصفحة 2 من 2")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "السابق" }));
    expect(await screen.findByText("مسودة محفوظة")).toBeInTheDocument();
    expect(fetchCandidates).toHaveBeenNthCalledWith(3, 50, 0);
  });

  it("creates a server-owned Candidate v2 from the complete suggestion source IDs", async () => {
    createCandidate.mockResolvedValue({ ok: true, duplicate: false, candidate: makeCandidate() });
    render(<DecisionMemoryBook result={emptyCompleteResult} />);

    const button = await screen.findByRole("button", { name: "إنشاء مرشح تعلم من الأدلة" });
    fireEvent.click(button);

    await screen.findByText(/حُفظ مرشح جديد من الأدلة المصدرية/);
    expect(createCandidate).toHaveBeenCalledWith(expect.objectContaining({
      decisionIds: [decisionId],
      idempotencyKey: expect.any(String),
    }));
    expect(await screen.findByText("Candidate v2 · cashflow.collection.followup")).toBeInTheDocument();
    expect(screen.getByText(/Profile الأساسي: 1.0.0/)).toBeInTheDocument();
    const evidenceToggle=screen.getByText(/عرض القياسات المتوقعة والفعلية والأدلة/);
    fireEvent.click(evidenceToggle);
    expect(screen.getByText("القرار "+decisionId+" · "+at)).toBeInTheDocument();
  });

  it("reuses the same idempotency key when a candidate creation response is unavailable", async () => {
    createCandidate
      .mockResolvedValueOnce({ ok: false, status: "UNAVAILABLE", message: "تعذر الاتصال" })
      .mockResolvedValueOnce({ ok: true, duplicate: false, candidate: makeCandidate() });
    render(<DecisionMemoryBook result={emptyCompleteResult} />);

    const button = await screen.findByRole("button", { name: "إنشاء مرشح تعلم من الأدلة" });
    fireEvent.click(button);
    await screen.findByText("تعذر الاتصال");
    fireEvent.click(button);
    await screen.findByText(/حُفظ مرشح جديد من الأدلة المصدرية/);

    expect(createCandidate).toHaveBeenCalledTimes(2);
    expect(createCandidate.mock.calls[0][0].idempotencyKey).toBe(
      createCandidate.mock.calls[1][0].idempotencyKey,
    );
  });

  it("disables candidate generation for a partial archive instead of learning from a truncated page", async () => {
    const partial = { ...emptyCompleteResult, status: "PARTIAL" as const, loadedCount: 1, totalCount: 2 };
    render(<DecisionMemoryBook result={partial} />);
    const button = await screen.findByRole("button", { name: "إنشاء مرشح تعلم من الأدلة" });
    expect(button).toBeDisabled();
    expect(screen.getByText(/يُحجب الإنشاء حتى اكتمال قراءة كامل سجل القرارات/)).toBeInTheDocument();
    expect(createCandidate).not.toHaveBeenCalled();
  });

  it("reuses the same lifecycle idempotency key after an ambiguous network failure", async () => {
    fetchCandidates.mockResolvedValue({ ok: true, items: [makeCandidate("IN_REVIEW", 2)], total: 1 });
    commandCandidate
      .mockResolvedValueOnce({ ok: false, status: "UNAVAILABLE", message: "نتيجة الاتصال غير مؤكدة" })
      .mockResolvedValueOnce({ ok: true, duplicate: false, candidate: makeCandidate("APPROVED", 3) });
    render(<DecisionMemoryBook result={emptyCompleteResult} />);

    const reason = await screen.findByLabelText("سبب الإجراء (إلزامي)");
    fireEvent.change(reason, { target: { value: "اعتماد المرشح بعد مراجعة القياس." } });
    const button = await screen.findByRole("button", { name: "اعتماد Candidate" });
    fireEvent.click(button);
    await screen.findByText("نتيجة الاتصال غير مؤكدة");
    fireEvent.click(button);
    await screen.findByText(/اعتمد المرشح للمراجعة فقط/);

    expect(commandCandidate).toHaveBeenCalledTimes(2);
    expect(commandCandidate.mock.calls[0][0].idempotencyKey).toBe(
      commandCandidate.mock.calls[1][0].idempotencyKey,
    );
  });

  it("submits a saved candidate to review with a reason and refreshes its server state", async () => {
    fetchCandidates.mockResolvedValue({ ok: true, items: [makeCandidate()], total: 1 });
    commandCandidate.mockResolvedValue({
      ok: true,
      duplicate: false,
      candidate: makeCandidate("IN_REVIEW", 2),
    });
    render(<DecisionMemoryBook result={{ ...emptyCompleteResult, records: [] }} />);

    const reason = await screen.findByLabelText("سبب الإجراء (إلزامي)");
    fireEvent.change(reason, { target: { value: "مراجعة الأدلة وإرسال المرشح للجنة." } });
    fireEvent.click(screen.getByRole("button", { name: "إرسال للمراجعة" }));

    await screen.findByText("قيد المراجعة المستقلة");
    expect(commandCandidate).toHaveBeenCalledWith(expect.objectContaining({
      candidateId,
      expectedVersion: 1,
      eventType: "SUBMIT_FOR_REVIEW",
      reason: "مراجعة الأدلة وإرسال المرشح للجنة.",
    }));
    await waitFor(() => expect(screen.getByText("أُرسل المرشح للمراجعة المستقلة.")).toBeInTheDocument());
  });
});
