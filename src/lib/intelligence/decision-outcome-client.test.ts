import { beforeEach, describe, expect, it, vi } from "vitest";
import { commandDecisionOutcome, createDecisionOutcomeProposal, deferDecisionOutcome, fetchDecisionOutcomeAssignees, fetchDecisionOutcomeCollection, fetchDecisionOutcomes, resumeDeferredDecisionOutcome } from "./decision-outcome-client";

const { rpc } = vi.hoisted(() => ({ rpc: vi.fn() }));
vi.mock("@/lib/supabase", () => ({ supabase: { rpc } }));

const outcome = {
  id: "11111111-1111-4111-8111-111111111111",
  candidateId: "cashflow.expected_collections:YER:2026-10-31:2026-11-30",
  ruleId: "cashflow.collection.followup",
  ruleVersion: "1.0.0",
  state: "PROPOSED",
  version: 1,
  proposedBy: { id: "22222222-2222-4222-8222-222222222222" },
  owner: { id: "22222222-2222-4222-8222-222222222222", label: "مدير المالية" },
  expectedOutcome: "إتمام متابعة التحصيل",
  reason: "مطلوب متابعة",
  createdAt: "2026-10-31T10:00:00.000Z",
  updatedAt: "2026-10-31T10:00:00.000Z",
  approvedAt: null,
  approvedBy: null,
  assignedAt: null,
  executedAt: null,
  measuredOutcome: null,
  eventCount: 1,
  history: [{
    id: "create-event",
    type: "CREATE",
    version: 1,
    actor: { id: "22222222-2222-4222-8222-222222222222", role: "admin" },
    at: "2026-10-31T10:00:00.000Z",
    reason: "مطلوب متابعة",
    owner: "22222222-2222-4222-8222-222222222222",
    idempotencyKey: "create-key",
  }],
};
const proof = {
  metricKey: "cashflow.expected_collections" as const,
  value: 375, unit: "CURRENCY" as const, currency: "YER",
  status: "VERIFIED" as const, completeness: "COMPLETE" as const, quality: "ACCEPTABLE" as const,
  period: { from: "2026-10-31", to: "2026-11-30" }, asOf: "2026-10-31T09:00:00.000Z",
  formulaId: "nasr1.receivables-outstanding", formulaVersion: "1", evidenceIds: ["invoice:one"],
};

const fullMeasurement = {
  ...proof,
  measuredAt: "2026-10-31T10:06:00.000Z",
};
const historyEvent = (id: string, type: string, version: number, at: string, reason: string | null = null) => ({
  id,
  type,
  version,
  actor: { id: "22222222-2222-4222-8222-222222222222", role: "manager" },
  at,
  reason,
  owner: null,
  idempotencyKey: id + "-key",
});
const inReviewOutcome = {
  ...outcome,
  state: "IN_REVIEW",
  updatedAt: "2026-10-31T10:30:00.000Z",
  version: 2,
  eventCount: 2,
  history: [...outcome.history, historyEvent("submit-event", "SUBMIT_FOR_REVIEW", 2, "2026-10-31T10:30:00.000Z")],
};
const measuredOutcome = {
  ...outcome,
  state: "MEASURED",
  version: 7,
  updatedAt: "2026-10-31T10:06:00.000Z",
  approvedAt: "2026-10-31T10:02:00.000Z",
  approvedBy: "22222222-2222-4222-8222-222222222222",
  assignedAt: "2026-10-31T10:03:00.000Z",
  executedAt: "2026-10-31T10:05:00.000Z",
  measuredOutcome: fullMeasurement,
  eventCount: 7,
  history: [
    historyEvent("create-event", "CREATE", 1, "2026-10-31T10:00:00.000Z", "مطلوب متابعة"),
    historyEvent("submit-event", "SUBMIT_FOR_REVIEW", 2, "2026-10-31T10:01:00.000Z"),
    historyEvent("approve-event", "APPROVE", 3, "2026-10-31T10:02:00.000Z", "تمت مراجعة الدليل"),
    historyEvent("assign-event", "ASSIGN", 4, "2026-10-31T10:03:00.000Z"),
    historyEvent("start-event", "START_EXECUTION", 5, "2026-10-31T10:04:00.000Z"),
    historyEvent("complete-event", "COMPLETE_EXECUTION", 6, "2026-10-31T10:05:00.000Z"),
    historyEvent("measure-event", "MEASURE", 7, "2026-10-31T10:06:00.000Z", "تم اعتماد القياس"),
  ],
};

describe("persisted decision outcome client", () => {
  const rankedCandidateSnapshot = {
    schemaVersion: "1.0.0" as const,
    candidateId: outcome.candidateId,
    ruleId: outcome.ruleId,
    ruleVersion: outcome.ruleVersion,
    priority: "P0" as const,
    priorityScore: 400,
    what: "تحصيل مستحقات العميل",
    why: "يوجد رصيد مثبت متأخر",
    risk: "تأخر التحصيل يؤخر السيولة",
    soWhat: "تتطلب الحالة متابعة موثقة",
    whatNext: "راجع الفواتير وسجل نتيجة التواصل",
    owner: "مسؤول التحصيل",
    expectedOutcome: outcome.expectedOutcome,
    impact: null,
    impactStatus: "WITHHELD" as const,
    impactReason: "لم يثبت الأثر",
    proof: {
      evidenceIds: ["customer-invoice:11111111-1111-4111-8111-111111111111"],
      metricKeys: ["receivables.customer_overdue"],
      asOf: "2026-10-31T10:00:00.000Z",
      formulaVersions: ["receivables.customer-invoice-aging@1.0.0"],
    },
    createdAt: outcome.createdAt,
    expiresAt: null,
  };
  beforeEach(() => rpc.mockReset());

  it("fetches only the server-authorized outcome list and strictly projects records", async () => {
    rpc.mockResolvedValue({ data: { items: [outcome], total: 1 }, error: null });
    const result = await fetchDecisionOutcomes();
    expect(rpc).toHaveBeenCalledWith("fetch_decision_outcomes", { p_limit: 50, p_offset: 0 });
    expect(result).toMatchObject({ ok: true, total: 1, items: [{ id: outcome.id, state: "PROPOSED", ownerLabel: "مدير المالية" }] });
  });


  it("loads a complete decision-memory history with stable count, page sizes, unique IDs and a verified first-page fingerprint", async () => {
    const identified = Array.from({ length: 150 }, (_, index) => ({
      ...outcome,
      id: "00000000-0000-4000-8000-" + (index + 1).toString(16).padStart(12, "0"),
    }));
    const firstPage = identified.slice(0, 100);
    const secondPage = identified.slice(100);
    rpc.mockResolvedValueOnce({ data: { items: firstPage, total: 150 }, error: null })
      .mockResolvedValueOnce({ data: { items: secondPage, total: 150 }, error: null })
      .mockResolvedValueOnce({ data: { items: firstPage, total: 150 }, error: null });
    const result = await fetchDecisionOutcomeCollection();
    expect(result).toMatchObject({ ok: true, collection: { total: 150, loaded: 150, pageCount: 2, complete: true, reason: "COMPLETE" } });
    expect(rpc).toHaveBeenNthCalledWith(1, "fetch_decision_outcomes", { p_limit: 100, p_offset: 0 });
    expect(rpc).toHaveBeenNthCalledWith(2, "fetch_decision_outcomes", { p_limit: 100, p_offset: 100 });
    expect(rpc).toHaveBeenNthCalledWith(3, "fetch_decision_outcomes", { p_limit: 100, p_offset: 0 });
  });

  it("returns partial coverage when history changes during pagination", async () => {
    const identified = Array.from({ length: 101 }, (_, index) => ({
      ...outcome,
      id: "00000000-0000-4000-8000-" + (index + 1).toString(16).padStart(12, "0"),
    }));
    rpc.mockResolvedValueOnce({ data: { items: identified.slice(0, 100), total: 101 }, error: null })
      .mockResolvedValueOnce({ data: { items: identified.slice(100), total: 102 }, error: null });
    const result = await fetchDecisionOutcomeCollection();
    expect(result).toMatchObject({ ok: true, collection: { total: 101, loaded: 100, complete: false, reason: "SOURCE_TOTAL_CHANGED" } });
  });

  it("stops decision-memory coverage on a duplicate record across pages", async () => {
    const identified = Array.from({ length: 100 }, (_, index) => ({
      ...outcome,
      id: "00000000-0000-4000-8000-" + (index + 1).toString(16).padStart(12, "0"),
    }));
    rpc.mockResolvedValueOnce({ data: { items: identified, total: 101 }, error: null })
      .mockResolvedValueOnce({ data: { items: [identified[0]], total: 101 }, error: null });
    const result = await fetchDecisionOutcomeCollection();
    expect(result).toMatchObject({ ok: true, collection: { total: 101, loaded: 100, complete: false, reason: "DUPLICATE_RECORD" } });
  });

  it("rejects proposal creation when its immutable candidate snapshot is absent", async () => {
    const result = await createDecisionOutcomeProposal({
      candidateId: outcome.candidateId,
      ruleId: outcome.ruleId,
      ruleVersion: outcome.ruleVersion,
      ownerProfileId: "22222222-2222-4222-8222-222222222222",
      expectedOutcome: outcome.expectedOutcome,
      reason: "مطلوب متابعة",
    } as unknown as Parameters<typeof createDecisionOutcomeProposal>[0]);
    expect(result).toMatchObject({ ok: false, status: "ERROR" });
    expect(rpc).not.toHaveBeenCalled();
  });

  it("creates every proposal through the snapshot RPC with idempotency and no client tenant selector", async () => {
    rpc.mockResolvedValueOnce({
      data: { ok: true, duplicate: false, outcome: { ...outcome, candidateSnapshot: rankedCandidateSnapshot } },
      error: null,
    });
    const result = await createDecisionOutcomeProposal({
      candidateId: outcome.candidateId,
      ruleId: outcome.ruleId,
      ruleVersion: outcome.ruleVersion,
      ownerProfileId: "22222222-2222-4222-8222-222222222222",
      expectedOutcome: outcome.expectedOutcome,
      reason: "مطلوب متابعة",
      candidateSnapshot: rankedCandidateSnapshot,
    });
    expect(rpc).toHaveBeenCalledWith("create_decision_outcome_proposal_with_snapshot", expect.objectContaining({
      p_candidate_id: outcome.candidateId,
      p_owner_profile_id: "22222222-2222-4222-8222-222222222222",
      p_expected_outcome: outcome.expectedOutcome,
      p_candidate_snapshot: rankedCandidateSnapshot,
    }));
    expect(rpc.mock.calls[0][1]).not.toHaveProperty("p_organization_id");
    expect(rpc.mock.calls[0][1].p_idempotency_key).toEqual(expect.any(String));
    expect(result).toMatchObject({ ok: true, duplicate: false });
  });

  it("uses optimistic version and sends only the server-derived metric proof", async () => {
    rpc.mockResolvedValue({ data: { ok: true, duplicate: false, outcome: measuredOutcome }, error: null });
    const result = await commandDecisionOutcome({
      outcomeId: outcome.id, expectedVersion: 6, eventType: "MEASURE",
      measuredOutcome: { ...proof, measuredAt: "2026-10-31T10:00:00.000Z" },
    });
    expect(rpc).toHaveBeenCalledWith("command_decision_outcome", expect.objectContaining({
      p_outcome_id: outcome.id, p_expected_version: 6, p_event_type: "MEASURE",
      p_measured_outcome: expect.objectContaining({ value: 375, currency: "YER", evidenceIds: ["invoice:one"] }),
    }));
    expect(rpc.mock.calls[0][1]).not.toHaveProperty("p_organization_id");
    expect(result).toMatchObject({ ok: true, outcome: { state: "MEASURED", version: 7 } });
  });

  it("requires approval metadata to match the exact approval audit event", async () => {
    const mismatchedTimestamp = {
      ...measuredOutcome,
      approvedAt: "2026-10-31T10:03:30.000Z",
    };
    rpc.mockResolvedValueOnce({ data: { items: [mismatchedTimestamp], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const mismatchedActor = {
      ...measuredOutcome,
      approvedBy: "33333333-3333-4333-8333-333333333333",
    };
    rpc.mockResolvedValueOnce({ data: { items: [mismatchedActor], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const approvalWithoutEvent = {
      ...outcome,
      approvedAt: "2026-10-31T10:02:00.000Z",
      approvedBy: "22222222-2222-4222-8222-222222222222",
    };
    rpc.mockResolvedValueOnce({ data: { items: [approvalWithoutEvent], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("matches assignment and execution timestamps to their audit events", async () => {
    const mismatchedAssignment = {
      ...measuredOutcome,
      assignedAt: "2026-10-31T10:03:30.000Z",
    };
    rpc.mockResolvedValueOnce({ data: { items: [mismatchedAssignment], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const mismatchedExecution = {
      ...measuredOutcome,
      executedAt: "2026-10-31T10:05:30.000Z",
    };
    rpc.mockResolvedValueOnce({ data: { items: [mismatchedExecution], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const assignmentWithoutEvent = {
      ...outcome,
      assignedAt: "2026-10-31T10:03:00.000Z",
    };
    rpc.mockResolvedValueOnce({ data: { items: [assignmentWithoutEvent], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("rejects an approved decision without its approval actor and timestamp", async () => {
    const incompleteApproval = {
      ...outcome,
      state: "APPROVED",
      version: 3,
      updatedAt: "2026-10-31T10:02:00.000Z",
      approvedAt: null,
      approvedBy: null,
      eventCount: 3,
      history: [
        outcome.history[0],
        historyEvent("submit-event", "SUBMIT_FOR_REVIEW", 2, "2026-10-31T10:01:00.000Z"),
        historyEvent("approve-event", "APPROVE", 3, "2026-10-31T10:02:00.000Z", "تمت مراجعة الدليل"),
      ],
    };
    rpc.mockResolvedValue({ data: { items: [incompleteApproval], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("rejects an approval event that skips the required review transition", async () => {
    const approvedWithoutReview = {
      ...outcome,
      state: "APPROVED",
      version: 2,
      updatedAt: "2026-10-31T10:01:00.000Z",
      approvedAt: "2026-10-31T10:01:00.000Z",
      approvedBy: "22222222-2222-4222-8222-222222222222",
      eventCount: 2,
      history: [
        outcome.history[0],
        historyEvent("approve-event", "APPROVE", 2, "2026-10-31T10:01:00.000Z", "تمت مراجعة الدليل"),
      ],
    };
    rpc.mockResolvedValue({ data: { items: [approvedWithoutReview], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("rejects an event count that does not reconcile to the full append-only history", async () => {
    rpc.mockResolvedValue({
      data: { items: [{ ...outcome, eventCount: 2 }], total: 1 },
      error: null,
    });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("rejects gaps, duplicate event IDs and a terminal event inconsistent with state", async () => {
    const withGap = {
      ...outcome,
      version: 2,
      eventCount: 2,
      history: [
        outcome.history[0],
        historyEvent("submit-event", "SUBMIT_FOR_REVIEW", 3, "2026-10-31T10:01:00.000Z"),
      ],
    };
    rpc.mockResolvedValueOnce({ data: { items: [withGap], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const duplicateId = {
      ...outcome,
      version: 2,
      eventCount: 2,
      history: [
        outcome.history[0],
        historyEvent("create-event", "SUBMIT_FOR_REVIEW", 2, "2026-10-31T10:01:00.000Z"),
      ],
    };
    rpc.mockResolvedValueOnce({ data: { items: [duplicateId], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const wrongTerminalState = { ...outcome, state: "IN_REVIEW" };
    rpc.mockResolvedValueOnce({ data: { items: [wrongTerminalState], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("retains verified non-currency measurements with a null period and full lineage", async () => {
    const countMeasurement = {
      ...fullMeasurement,
      metricKey: "orders.completed",
      value: 18,
      unit: "COUNT",
      currency: undefined,
      period: null,
      formulaId: "orders.completed",
      formulaVersion: "1.0.0",
    };
    rpc.mockResolvedValue({
      data: { items: [{ ...measuredOutcome, measuredOutcome: countMeasurement }], total: 1 },
      error: null,
    });

    const result = await fetchDecisionOutcomes();
    expect(result).toMatchObject({
      ok: true,
      items: [{
        state: "MEASURED",
        measuredOutcome: {
          metricKey: "orders.completed",
          value: 18,
          unit: "COUNT",
          currency: null,
          period: null,
          formulaId: "orders.completed",
          formulaVersion: "1.0.0",
          evidenceIds: ["invoice:one"],
        },
      }],
    });
  });

  it("rejects a missing period while retaining an explicitly null period for non-currency measures", async () => {
    const missingPeriod = {
      ...fullMeasurement,
      metricKey: "orders.completed",
      value: 18,
      unit: "COUNT",
      currency: undefined,
    } as Record<string, unknown>;
    delete missingPeriod.period;
    rpc.mockResolvedValueOnce({
      data: { items: [{ ...measuredOutcome, measuredOutcome: missingPeriod }], total: 1 },
      error: null,
    });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const explicitNullPeriod = {
      ...fullMeasurement,
      metricKey: "orders.completed",
      value: 18,
      unit: "COUNT",
      currency: undefined,
      period: null,
    };
    rpc.mockResolvedValueOnce({
      data: { items: [{ ...measuredOutcome, measuredOutcome: explicitNullPeriod }], total: 1 },
      error: null,
    });
    expect(await fetchDecisionOutcomes()).toMatchObject({
      ok: true,
      items: [{ measuredOutcome: { metricKey: "orders.completed", period: null } }],
    });
  });

  it("rejects a non-currency measurement carrying a misleading currency", async () => {
    const malformedMeasurement = {
      ...fullMeasurement,
      metricKey: "orders.completed",
      value: 18,
      unit: "COUNT",
      currency: "YER",
    };
    rpc.mockResolvedValue({
      data: { items: [{ ...measuredOutcome, measuredOutcome: malformedMeasurement }], total: 1 },
      error: null,
    });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("rejects a measured state with missing, malformed or unverified measurement evidence", async () => {
    const withoutMeasurement = {
      ...measuredOutcome,
      measuredOutcome: null,
    };
    rpc.mockResolvedValueOnce({ data: { items: [withoutMeasurement], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const malformedMeasurement = {
      ...measuredOutcome,
      measuredOutcome: { ...fullMeasurement, evidenceIds: ["invoice:one", "invoice:one"] },
    };
    rpc.mockResolvedValueOnce({ data: { items: [malformedMeasurement], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });

    const unverifiedMeasurement = {
      ...measuredOutcome,
      measuredOutcome: { ...fullMeasurement, status: "UNVERIFIED" },
    };
    rpc.mockResolvedValueOnce({ data: { items: [unverifiedMeasurement], total: 1 }, error: null });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("maps stale versions and role denial to safe UI results", async () => {
    rpc.mockResolvedValueOnce({ data: null, error: { code: "40001", message: "internal detail" } });
    expect(await commandDecisionOutcome({ outcomeId: outcome.id, expectedVersion: 1, eventType: "SUBMIT_FOR_REVIEW" }))
      .toMatchObject({ ok: false, status: "STALE" });
    rpc.mockResolvedValueOnce({ data: null, error: { code: "42501", message: "internal detail" } });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "DENIED" });
  });
  it("defers a decision through the manager-only versioned RPC with a mandatory reason", async () => {
    const reason = "المستندات الداعمة لم تكتمل";
    const deferred = {
      ...inReviewOutcome,
      state: "DEFERRED",
      updatedAt: "2026-10-31T11:00:00.000Z",
      version: 3,
      reason,
      eventCount: 3,
      history: [...inReviewOutcome.history, historyEvent("defer-event", "DEFER", 3, "2026-10-31T11:00:00.000Z", reason)],
    };
    rpc.mockResolvedValue({ data: { ok: true, duplicate: false, outcome: deferred }, error: null });
    const result = await deferDecisionOutcome({
      outcomeId: inReviewOutcome.id,
      expectedVersion: 2,
      reason,
    });
    expect(rpc).toHaveBeenCalledWith("defer_decision_outcome", expect.objectContaining({
      p_outcome_id: inReviewOutcome.id,
      p_expected_version: 2,
      p_reason: reason,
    }));
    expect(rpc.mock.calls[0][1]).not.toHaveProperty("p_organization_id");
    expect(result).toMatchObject({ ok: true, outcome: { state: "DEFERRED", version: 3, reason } });
  });

  it("parses only valid immutable candidate-priority snapshots", async () => {
    rpc.mockResolvedValueOnce({
      data: { items: [{ ...outcome, candidateSnapshot: rankedCandidateSnapshot }], total: 1 },
      error: null,
    });
    const valid = await fetchDecisionOutcomes();
    expect(valid).toMatchObject({
      ok: true,
      items: [{ candidateSnapshot: { priority: "P0", priorityScore: 400, impact: null } }],
    });

    rpc.mockResolvedValueOnce({
      data: { items: [{ ...outcome, candidateSnapshot: { ...rankedCandidateSnapshot, priority: "P4" } }], total: 1 },
      error: null,
    });
    expect(await fetchDecisionOutcomes()).toMatchObject({ ok: false, status: "ERROR" });
  });

  it("sends ranked snapshots through the atomic snapshot RPC", async () => {
    rpc.mockResolvedValueOnce({
      data: { ok: true, duplicate: false, outcome: { ...outcome, candidateSnapshot: rankedCandidateSnapshot } },
      error: null,
    });
    const result = await createDecisionOutcomeProposal({
      candidateId: outcome.candidateId,
      ruleId: outcome.ruleId,
      ruleVersion: outcome.ruleVersion,
      ownerProfileId: "22222222-2222-4222-8222-222222222222",
      expectedOutcome: outcome.expectedOutcome,
      reason: "مطلوب متابعة",
      candidateSnapshot: rankedCandidateSnapshot,
    });
    expect(rpc).toHaveBeenCalledWith("create_decision_outcome_proposal_with_snapshot", expect.objectContaining({
      p_candidate_id: outcome.candidateId,
      p_candidate_snapshot: rankedCandidateSnapshot,
    }));
    expect(result).toMatchObject({ ok: true, outcome: { candidateSnapshot: { priority: "P0" } } });
  });

  it("does not send a deferral without a meaningful reason", async () => {
    const result = await deferDecisionOutcome({
      outcomeId: outcome.id,
      expectedVersion: 1,
      reason: "  ",
    });
    expect(result).toMatchObject({ ok: false, status: "ERROR" });
    expect(rpc).not.toHaveBeenCalled();
  });
  it("resubmits a deferred decision with a new reason and expected version", async () => {
    const reason = "تم استكمال المستندات ويمكن إعادة المراجعة";
    const deferred = {
      ...inReviewOutcome,
      state: "DEFERRED",
      updatedAt: "2026-10-31T11:00:00.000Z",
      version: 3,
      eventCount: 3,
      history: [...inReviewOutcome.history, historyEvent("defer-event", "DEFER", 3, "2026-10-31T11:00:00.000Z", "بانتظار المستندات")],
    };
    const resumed = {
      ...deferred,
      state: "IN_REVIEW",
      updatedAt: "2026-10-31T12:00:00.000Z",
      version: 4,
      reason,
      eventCount: 4,
      history: [...deferred.history, historyEvent("resume-event", "RESUBMIT_FOR_REVIEW", 4, "2026-10-31T12:00:00.000Z", reason)],
    };
    rpc.mockResolvedValue({ data: { ok: true, duplicate: false, outcome: resumed }, error: null });
    const result = await resumeDeferredDecisionOutcome({
      outcomeId: inReviewOutcome.id,
      expectedVersion: 3,
      reason,
    });
    expect(rpc).toHaveBeenCalledWith("resume_deferred_decision_outcome", expect.objectContaining({
      p_outcome_id: inReviewOutcome.id,
      p_expected_version: 3,
      p_reason: reason,
    }));
    expect(result).toMatchObject({ ok: true, outcome: { state: "IN_REVIEW", version: 4, reason } });
  });
});


const rankedCandidateSnapshotForClockTests = {
  schemaVersion: "1.0.0" as const,
  candidateId: outcome.candidateId,
  ruleId: outcome.ruleId,
  ruleVersion: outcome.ruleVersion,
  priority: "P0" as const,
  priorityScore: 400,
  what: "متابعة التحصيل",
  why: "يوجد مستحق مثبت",
  risk: "تأخر التحصيل",
  soWhat: "قد يتأخر التدفق النقدي",
  whatNext: "راجع الفواتير",
  owner: "مسؤول التحصيل",
  expectedOutcome: outcome.expectedOutcome,
  impact: null,
  impactStatus: "WITHHELD" as const,
  impactReason: "لا يوجد أثر مالي مثبت",
  proof: {
    evidenceIds: ["invoice:one"],
    metricKeys: ["cashflow.expected_collections"],
    asOf: "2026-10-31T10:00:00.000Z",
    formulaVersions: ["cashflow.collection@1.0.0"],
  },
  createdAt: outcome.createdAt,
  expiresAt: null,
};

async function expectInvalidPersistedOutcome(value: unknown) {
  rpc.mockResolvedValueOnce({ data: { items: [value], total: 1 }, error: null });
  await expect(fetchDecisionOutcomes()).resolves.toMatchObject({ ok: false, status: "ERROR" });
}

describe("decision outcome strict evidence clock and lifecycle chronology", () => {
  it("withholds persisted outcomes with timezone-less and impossible clocks", async () => {
    await expectInvalidPersistedOutcome({ ...outcome, createdAt: "2026-10-31T10:00:00.000" });
    await expectInvalidPersistedOutcome({ ...outcome, updatedAt: "2026-02-30T10:00:00.000Z" });
    await expectInvalidPersistedOutcome({
      ...outcome,
      approvedAt: "2026-10-31T10:02:00.000+14:01",
      approvedBy: "22222222-2222-4222-8222-222222222222",
    });
    await expectInvalidPersistedOutcome({
      ...outcome,
      history: [{ ...outcome.history[0], at: "2026-10-31T10:00:00.000" }],
    });
  });

  it("accepts the ISO maximum timezone offset for persisted lifecycle clocks", async () => {
    const at = "2026-10-31T23:59:59.123456+14:00";
    const valid = {
      ...outcome,
      createdAt: at,
      updatedAt: at,
      history: [{ ...outcome.history[0], at }],
    };
    rpc.mockResolvedValueOnce({ data: { items: [valid], total: 1 }, error: null });
    await expect(fetchDecisionOutcomes()).resolves.toMatchObject({ ok: true, items: [{ state: "PROPOSED" }] });
  });

  it("rejects decision evidence clocks finer than PostgreSQL microseconds", async () => {
    await expectInvalidPersistedOutcome({
      ...outcome,
      candidateSnapshot: {
        ...rankedCandidateSnapshotForClockTests,
        proof: {
          ...rankedCandidateSnapshotForClockTests.proof,
          asOf: "2026-10-31T10:00:00.1234567Z",
        },
      },
    });
  });

  it("rejects measured evidence with an impossible period date", async () => {
    const invalid = {
      ...measuredOutcome,
      measuredOutcome: {
        ...fullMeasurement,
        period: { from: "2026-02-30", to: "2026-10-31" },
      },
    };
    rpc.mockResolvedValueOnce({ data: { items: [invalid], total: 1 }, error: null });
    await expect(fetchDecisionOutcomes()).resolves.toMatchObject({ ok: false, status: "ERROR" });
  });

  it("rejects a measurement timestamp later than the persisted decision update", async () => {
    const invalid = {
      ...measuredOutcome,
      measuredOutcome: {
        ...fullMeasurement,
        measuredAt: "2026-10-31T10:06:00.001Z",
      },
    };
    rpc.mockResolvedValueOnce({ data: { items: [invalid], total: 1 }, error: null });
    await expect(fetchDecisionOutcomes()).resolves.toMatchObject({ ok: false, status: "ERROR" });
  });

  it("rejects candidate evidence clocks after creation, local clocks and invalid expiry", async () => {
    await expectInvalidPersistedOutcome({
      ...outcome,
      candidateSnapshot: {
        ...rankedCandidateSnapshotForClockTests,
        proof: { ...rankedCandidateSnapshotForClockTests.proof, asOf: "2026-10-31T10:00:00.000" },
      },
    });
    await expectInvalidPersistedOutcome({
      ...outcome,
      candidateSnapshot: {
        ...rankedCandidateSnapshotForClockTests,
        proof: { ...rankedCandidateSnapshotForClockTests.proof, asOf: "2026-10-31T10:01:00.000Z" },
      },
    });
    await expectInvalidPersistedOutcome({
      ...outcome,
      candidateSnapshot: {
        ...rankedCandidateSnapshotForClockTests,
        expiresAt: "2026-02-30T10:00:00.000Z",
      },
    });
    await expectInvalidPersistedOutcome({
      ...outcome,
      candidateSnapshot: {
        ...rankedCandidateSnapshotForClockTests,
        expiresAt: "2026-10-31T09:59:59.999Z",
      },
    });
  });
});


describe("decision outcome assignable staff directory", () => {
  beforeEach(() => rpc.mockReset());

  it("sends a selected same-organization assignee and optional handoff reason to the existing command RPC", async () => {
    const staffId = "33333333-3333-4333-8333-333333333333";
    const assigned = {
      ...outcome,
      state: "ASSIGNED",
      version: 4,
      updatedAt: "2026-10-31T10:03:00.000Z",
      approvedAt: "2026-10-31T10:01:00.000Z",
      approvedBy: "22222222-2222-4222-8222-222222222222",
      owner: { id: staffId, label: "مسؤول المخزون" },
      assignedAt: "2026-10-31T10:03:00.000Z",
      eventCount: 4,
      history: [
        outcome.history[0],
        historyEvent("submit-event", "SUBMIT_FOR_REVIEW", 2, "2026-10-31T10:00:30.000Z"),
        historyEvent("approve-event", "APPROVE", 3, "2026-10-31T10:01:00.000Z", "تم اعتماد القرار"),
        historyEvent("assign-event", "ASSIGN", 4, "2026-10-31T10:03:00.000Z", "تسليم متابعة المورد إلى مسؤول المخزون"),
      ],
    };
    rpc.mockResolvedValueOnce({ data: { ok: true, duplicate: false, outcome: assigned }, error: null });
    const result = await commandDecisionOutcome({
      outcomeId: outcome.id,
      expectedVersion: 3,
      eventType: "ASSIGN",
      ownerProfileId: staffId,
      reason: "تسليم متابعة المورد إلى مسؤول المخزون",
    });
    expect(rpc).toHaveBeenCalledWith("command_decision_outcome", expect.objectContaining({
      p_outcome_id: outcome.id,
      p_expected_version: 3,
      p_event_type: "ASSIGN",
      p_owner_profile_id: staffId,
      p_reason: "تسليم متابعة المورد إلى مسؤول المخزون",
    }));
    expect(rpc.mock.calls[0][1]).not.toHaveProperty("p_organization_id");
    expect(result).toMatchObject({ ok: true, outcome: { state: "ASSIGNED", version: 4, ownerProfileId: staffId } });
  });

  it("loads only active assignable roles from the existing tenant-scoped RPC", async () => {
    rpc.mockResolvedValue({
      data: [
        { profile_id: "33333333-3333-4333-8333-333333333333", full_name: "مسؤول المخزون", email: "stock@example.test", roles: ["warehouse", "staff"] },
        { profile_id: "44444444-4444-4444-8444-444444444444", full_name: "عميل", email: "customer@example.test", roles: ["customer"] },
      ],
      error: null,
    });
    const result = await fetchDecisionOutcomeAssignees();
    expect(rpc).toHaveBeenCalledWith("list_operational_task_assignees");
    expect(result).toEqual({
      ok: true,
      items: [{
        profileId: "33333333-3333-4333-8333-333333333333",
        fullName: "مسؤول المخزون",
        email: "stock@example.test",
        roles: ["staff", "warehouse"],
      }],
    });
  });

  it("withholds the full list when any returned member is malformed or duplicated", async () => {
    rpc.mockResolvedValue({
      data: [
        { profile_id: "33333333-3333-4333-8333-333333333333", full_name: "موظف", email: null, roles: ["staff"] },
        { profile_id: "33333333-3333-4333-8333-333333333333", full_name: "مكرر", email: null, roles: ["manager"] },
      ],
      error: null,
    });
    await expect(fetchDecisionOutcomeAssignees()).resolves.toMatchObject({ ok: false, status: "ERROR" });
  });

  it("maps the manager-gated directory denial to a non-success result", async () => {
    rpc.mockResolvedValue({ data: null, error: { code: "42501", message: "internal detail" } });
    await expect(fetchDecisionOutcomeAssignees()).resolves.toMatchObject({ ok: false, status: "DENIED" });
  });
});
