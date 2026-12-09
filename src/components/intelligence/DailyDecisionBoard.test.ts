import { describe, expect, it } from "vitest";
import type { DecisionMemoryRecord } from "@/lib/intelligence/decision-memory";
import {
  buildDailyDecisionBoardCsv,
  filterDailyDecisionRecords,
  normalizeDailyDecisionSearch,
  selectDailyDecisionBoardRows,
  summarizeDailyDecisionQueue,
} from "./DailyDecisionBoard";

const NOW = Date.parse("2026-11-28T10:00:00.000Z");
const ALL_FILTERS = {
  searchText: "",
  state: "ALL" as const,
  owner: "ALL",
  priority: "ALL" as const,
  due: "ALL" as const,
};

function decision(
  id: string,
  state: DecisionMemoryRecord["state"],
  overrides: Partial<DecisionMemoryRecord> = {},
): DecisionMemoryRecord {
  return {
    decisionId: id,
    candidateRef: "candidate-" + id,
    ruleId: "SUPPLIER_FOLLOW_UP",
    ruleVersion: "1",
    state,
    version: 1,
    createdAt: "2026-11-27T08:00:00.000Z",
    updatedAt: "2026-11-27T08:00:00.000Z",
    owner: "فريق المشتريات",
    ownerProfileId: null,
    proposedResult: "متابعة قرار " + id,
    decisionReason: null,
    approvalAt: null,
    executionAt: null,
    eventCount: 0,
    events: [],
    legacyMeasurement: null,
    candidateSnapshot: null,
    snapshotVersion: null,
    capturedAt: null,
    snapshot: null,
    problem: null,
    factsReviewed: false,
    facts: [],
    opinions: [],
    hypotheses: [],
    assumptionsReviewed: false,
    assumptions: [],
    lessonsReviewed: false,
    withheldFacts: 0,
    alternatives: [],
    chosenAlternative: null,
    actionTaken: null,
    reviewDisposition: "NOT_SCHEDULED",
    reviewAt: null,
    expectedMetric: null,
    metricComparison: {
      status: "WITHHELD",
      expected: null,
      actual: null,
      difference: null,
      differencePercent: null,
      reason: "NO_MEASUREMENT",
    },
    lessons: [],
    corrections: [],
    missingFields: [],
    warnings: [],
    memoryStatus: "PARTIAL",
    precedents: [],
    ...overrides,
  };
}

function withPriority(
  id: string,
  state: DecisionMemoryRecord["state"],
  priority: "P0" | "P1" | "P2" | "P3",
  owner = "فريق المشتريات",
): DecisionMemoryRecord {
  return decision(id, state, {
    owner,
    candidateSnapshot: { priority, priorityScore: 1 } as unknown as NonNullable<DecisionMemoryRecord["candidateSnapshot"]>,
  });
}

describe("daily decision work queue", () => {
  it("keeps deferred proposals open while excluding rejected and measured decisions", () => {
    const records = [
      decision("proposal", "PROPOSED"),
      decision("deferred", "DEFERRED"),
      decision("measured", "MEASURED"),
      decision("rejected", "REJECTED"),
    ];

    expect(filterDailyDecisionRecords(records, { ...ALL_FILTERS, state: "OPEN" }, NOW)
      .map(item => item.decisionId).sort()).toEqual(["deferred", "proposal"]);
  });

  it("searches Arabic state labels as well as decision text and normalizes Arabic variants", () => {
    const supplier = decision("supplier", "IN_REVIEW", {
      owner: "Rami",
      proposedResult: "مراجعة التزام المورد",
      decisionReason: "Supplier due balance needs follow-up",
    });

    expect(filterDailyDecisionRecords(
      [supplier], { ...ALL_FILTERS, searchText: "قيد المراجعة" }, NOW,
    ).map(item => item.decisionId)).toEqual(["supplier"]);
    expect(filterDailyDecisionRecords(
      [supplier], { ...ALL_FILTERS, searchText: "المورد" }, NOW,
    ).map(item => item.decisionId)).toEqual(["supplier"]);
    expect(filterDailyDecisionRecords(
      [supplier], { ...ALL_FILTERS, searchText: "rami" }, NOW,
    ).map(item => item.decisionId)).toEqual(["supplier"]);
    expect(normalizeDailyDecisionSearch("إِجْرَاء مُؤَجَّل"))
      .toBe(normalizeDailyDecisionSearch("اجراء مؤجل"));
    expect(normalizeDailyDecisionSearch("المـُورِّد"))
      .toBe(normalizeDailyDecisionSearch("المورد"));
  });

  it("separates overdue, 24-hour, seven-day and unscheduled reviews", () => {
    const late = decision("late", "ASSIGNED", {
      reviewDisposition: "SCHEDULED",
      reviewAt: "2026-11-28T09:00:00.000Z",
    });
    const dueNow = decision("due-now", "IN_REVIEW", {
      reviewDisposition: "SCHEDULED",
      reviewAt: "2026-11-28T10:00:00.000Z",
    });
    const dueSoon = decision("soon", "IN_REVIEW", {
      reviewDisposition: "SCHEDULED",
      reviewAt: "2026-11-28T22:00:00.000Z",
    });
    const dueThisWeek = decision("week", "APPROVED", {
      reviewDisposition: "SCHEDULED",
      reviewAt: "2026-12-02T10:00:00.000Z",
    });
    const noSchedule = decision("no-date", "PROPOSED", {
      reviewDisposition: "NOT_SCHEDULED",
    });
    const awaitingMeasurement = decision("awaiting", "EXECUTED", {
      reviewDisposition: "SCHEDULED",
      reviewAt: "2026-11-28T08:00:00.000Z",
    });
    const terminal = decision("closed", "MEASURED", {
      reviewDisposition: "SCHEDULED",
      reviewAt: "2026-11-28T08:00:00.000Z",
    });
    const records = [late, dueNow, dueSoon, dueThisWeek, noSchedule, awaitingMeasurement, terminal];

    expect(filterDailyDecisionRecords(records, { ...ALL_FILTERS, due: "OVERDUE" }, NOW)
      .map(item => item.decisionId).sort()).toEqual(["due-now", "late"]);
    expect(filterDailyDecisionRecords(records, { ...ALL_FILTERS, due: "DUE_24H" }, NOW)
      .map(item => item.decisionId)).toEqual(["soon"]);
    expect(filterDailyDecisionRecords(records, { ...ALL_FILTERS, due: "DUE_7_DAYS" }, NOW)
      .map(item => item.decisionId)).toEqual(["week"]);
    expect(filterDailyDecisionRecords(records, { ...ALL_FILTERS, due: "UNSCHEDULED" }, NOW)
      .map(item => item.decisionId)).toEqual(["no-date"]);

    expect(summarizeDailyDecisionQueue(records, NOW)).toEqual({
      open: 6,
      overdue: 2,
      dueWithin24Hours: 1,
      dueWithinSevenDays: 1,
      unscheduled: 1,
      inReview: 2,
      awaitingMeasurement: 1,
    });
  });

  it("filters by saved owner and priority without reclassifying historical records", () => {
    const salesP1 = withPriority("sales-p1", "IN_REVIEW", "P1", "فريق المبيعات");
    const salesP2 = withPriority("sales-p2", "APPROVED", "P2", "فريق المبيعات");
    const legacy = decision("legacy", "PROPOSED", {
      owner: "فريق المبيعات",
      candidateSnapshot: null,
    });
    const procurement = withPriority("procurement", "PROPOSED", "P1");

    expect(filterDailyDecisionRecords(
      [salesP1, salesP2, legacy, procurement],
      { ...ALL_FILTERS, owner: "فريق المبيعات", priority: "P1" },
      NOW,
    ).map(item => item.decisionId)).toEqual(["sales-p1"]);
    expect(filterDailyDecisionRecords(
      [salesP1, salesP2, legacy, procurement],
      { ...ALL_FILTERS, owner: "فريق المبيعات", priority: "UNRANKED" },
      NOW,
    ).map(item => item.decisionId)).toEqual(["legacy"]);
    expect(filterDailyDecisionRecords(
      [salesP1, salesP2, legacy, procurement],
      { ...ALL_FILTERS, owner: "فريق المشتريات", priority: "P1" },
      NOW,
    ).map(item => item.decisionId)).toEqual(["procurement"]);
  });

  it("sorts and paginates the full filtered set without losing records", () => {
    const records = Array.from({ length: 23 }, (_, index) =>
      decision("page-" + String(index + 1).padStart(2, "0"), "PROPOSED"),
    );
    const first = selectDailyDecisionBoardRows(records, ALL_FILTERS, NOW, 10, 0);
    const second = selectDailyDecisionBoardRows(records, ALL_FILTERS, NOW, 10, 10);
    const third = selectDailyDecisionBoardRows(records, ALL_FILTERS, NOW, 10, 20);
    const beyond = selectDailyDecisionBoardRows(records, ALL_FILTERS, NOW, 10, 9999);

    expect(first.records).toHaveLength(10);
    expect(second.records).toHaveLength(10);
    expect(third.records).toHaveLength(3);
    expect(third.pageIndex).toBe(2);
    expect(third.matchedCount).toBe(23);
    expect(first.omittedCount).toBe(13);
    expect(third.omittedCount).toBe(20);
    expect(beyond.pageIndex).toBe(2);
    expect([...first.records, ...second.records, ...third.records].map(item => item.decisionId))
      .toEqual(records.map(item => item.decisionId));
  });

  it("keeps owner and priority filters applied before pagination", () => {
    const records = [
      withPriority("sales-01", "PROPOSED", "P1", "فريق المبيعات"),
      withPriority("sales-02", "PROPOSED", "P1", "فريق المبيعات"),
      withPriority("sales-03", "PROPOSED", "P2", "فريق المبيعات"),
      withPriority("warehouse-01", "PROPOSED", "P1", "فريق المستودع"),
    ];

    const page = selectDailyDecisionBoardRows(records, {
      ...ALL_FILTERS,
      owner: "فريق المبيعات",
      priority: "P1",
    }, NOW, 1, 0);

    expect(page.records.map(item => item.decisionId)).toEqual(["sales-01"]);
    expect(page.matchedCount).toBe(2);
    expect(page.pageCount).toBe(2);
  });

  it("exports every supplied filtered row with truthful coverage and spreadsheet formula protection", () => {
    const unsafe = decision("csv-1", "PROPOSED", {
      proposedResult: '=HYPERLINK("https://example.invalid","open")',
      owner: "\t@SUM(A1:A2)",
      decisionReason: 'contains "quotes", commas, and a newline\nsecond line',
      candidateSnapshot: {
        priority: "P1",
        priorityScore: 4.25,
        proof: { evidenceIds: [], metricKeys: [], formulaVersions: [], asOf: null },
      } as unknown as NonNullable<DecisionMemoryRecord["candidateSnapshot"]>,
    });
    const csv = buildDailyDecisionBoardCsv({
      records: [unsafe],
      loadedCount: 1,
      totalCount: 3,
    });

    expect(csv.startsWith("\uFEFF")).toBe(true);
    expect(csv).toContain("نطاق جزئي: 1 من 3");
    expect(csv).toContain("\"'=HYPERLINK(\"\"https://example.invalid\"\",\"\"open\"\")\"");
    expect(csv).toContain("\"'\t@SUM(A1:A2)\"");
    expect(csv).toContain("contains \"\"quotes\"\", commas, and a newline");
    expect(csv).toContain(",4.25,");
    expect(() => buildDailyDecisionBoardCsv({
      records: [unsafe],
      loadedCount: 0,
      totalCount: 0,
    })).toThrow("daily_decision_export_invalid");
    expect(buildDailyDecisionBoardCsv({ records: [], loadedCount: 0, totalCount: 0 }))
      .toContain("decision_id");
  });
});
