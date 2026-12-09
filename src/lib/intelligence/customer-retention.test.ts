import { describe, expect, it } from "vitest";
import { buildCustomerRetentionActionQueue, buildCustomerRetentionDecisionCandidates, buildCustomerRetentionReport, type CustomerRetentionRecord, type CustomerRetentionSaleRecord } from "./customer-retention";
import type { EvidencePeriod, EvidenceRecord, MetricSnapshot } from "./types";

const asOf = "2026-11-26T00:00:00.000Z";
const currentPeriod: EvidencePeriod = { from: "2026-11-01", to: "2026-11-25" };
const previousPeriod: EvidencePeriod = { from: "2026-10-07", to: "2026-10-31" };

function sourceMetric(
  id: string,
  value: number | string,
  unit: MetricSnapshot["unit"],
  period: EvidencePeriod,
  currency?: string,
): MetricSnapshot {
  return {
    id,
    key: "customer.retention." + id,
    value,
    unit,
    ...(currency ? { currency } : {}),
    status: "VERIFIED",
    completeness: "COMPLETE",
    quality: "ACCEPTABLE",
    period,
    asOf,
    lineage: {
      evidenceIds: ["evidence:" + id],
      calculatedAt: "2026-11-25T23:55:00.000Z",
      formulaId: "fixture.customer-retention",
      formulaVersion: "1.0.0",
      transformations: [],
    },
    warnings: [],
  };
}

function customer(ref: string, current: number, previous: number, lastOrderAt: string | null): CustomerRetentionRecord {
  return {
    customerRef: ref,
    ordersCurrentPeriod: sourceMetric(ref + ":current", current, "COUNT", currentPeriod),
    ordersPreviousPeriod: sourceMetric(ref + ":previous", previous, "COUNT", previousPeriod),
    lastOrderAt,
  };
}

function sale(ref: string, currency: string, value: string): CustomerRetentionSaleRecord {
  return {
    customerRef: ref,
    currency,
    sales: sourceMetric(ref + ":sales:" + currency, value, "CURRENCY", currentPeriod, currency),
  };
}

function evidence(metric: MetricSnapshot): EvidenceRecord {
  return {
    id: metric.lineage.evidenceIds[0],
    source: { kind: "RPC", name: "test.customer_retention", version: "1.0.0" },
    sourceTimestamp: "2026-11-25T23:50:00.000Z",
    asOf,
    period: metric.period,
    ...(metric.currency ? { currency: metric.currency } : {}),
    status: "VERIFIED",
    completeness: "COMPLETE",
    quality: "ACCEPTABLE",
    warnings: [],
  };
}

function build(
  customers: CustomerRetentionRecord[],
  salesByCurrency: CustomerRetentionSaleRecord[],
  options: {
    truncated?: boolean;
    coverageStatus?: EvidenceRecord["status"];
    evidenceRecords?: EvidenceRecord[];
  } = {},
) {
  const metrics = [
    ...customers.flatMap((item) => [item.ordersCurrentPeriod, item.ordersPreviousPeriod]),
    ...salesByCurrency.map((item) => item.sales),
  ];
  const coverageEvidence: EvidenceRecord = {
    id: "coverage:customers",
    source: { kind: "RPC", name: "test.customer_retention.coverage", version: "1.0.0" },
    sourceTimestamp: "2026-11-25T23:50:00.000Z",
    asOf,
    period: currentPeriod,
    status: options.coverageStatus ?? "VERIFIED",
    completeness: "COMPLETE",
    quality: "ACCEPTABLE",
    warnings: [],
  };
  return buildCustomerRetentionReport({
    id: "retention-fixture",
    asOf,
    period: currentPeriod,
    previousPeriod,
    evidenceRecords: options.evidenceRecords ?? [coverageEvidence, ...metrics.map(evidence)],
    coverage: {
      status: "VERIFIED",
      completeness: "COMPLETE",
      quality: "ACCEPTABLE",
      expectedCustomerCount: customers.length,
      returnedCustomerCount: customers.length,
      expectedSalesRecordCount: salesByCurrency.length,
      returnedSalesRecordCount: salesByCurrency.length,
      truncated: options.truncated ?? false,
      evidenceIds: ["coverage:customers"],
    },
    customers,
    salesByCurrency,
  });
}

function baseline() {
  const customers = [
    customer("c-1", 2, 2, "2026-11-24T12:00:00.000Z"),
    customer("c-2", 0, 3, "2026-09-20T12:00:00.000Z"),
    customer("c-3", 1, 0, "2026-07-01T12:00:00.000Z"),
  ];
  const sales = [
    sale("c-1", "YER", "10.10"),
    sale("c-2", "YER", "5.20"),
    sale("c-3", "USD", "2.30"),
  ];
  return { customers, sales };
}

describe("customer retention intelligence", () => {
  it("calculates unique cohorts, repeat purchase and activity bands from verified records", () => {
    const { customers, sales } = baseline();
    const result = build(customers, sales);

    expect(result.status).toBe("VERIFIED");
    expect(result.population).toEqual({
      total: 3,
      activeCurrentPeriod: 2,
      priorPeriodCohort: 2,
      retainedCustomers: 1,
      repeatPurchaseCustomers: 1,
    });
    expect(result.retentionRate).toBe(50);
    expect(result.repeatPurchaseRate).toBe(50);
    expect(result.averageOrdersPerActiveCustomer).toBe(1.5);
    expect(result.activity).toEqual({
      active30Days: 1,
      cooling31To60Days: 0,
      atRisk61To90Days: 1,
      inactiveOver90Days: 1,
      noOrderDate: 0,
    });
  });

  it("keeps sales totals and concentration isolated by currency", () => {
    const { customers, sales } = baseline();
    const result = build(customers, sales);

    expect(result.focusByCurrency).toEqual([
      { currency: "YER", totalSales: 15.3, top5SalesConcentration: 100, customerCount: 2, status: "VERIFIED" },
      { currency: "USD", totalSales: 2.3, top5SalesConcentration: 100, customerCount: 1, status: "VERIFIED" },
    ]);
  });

  it("rounds top-five sales concentration to exact percentage hundredths", () => {
    const customers = Array.from({ length: 6 }, (_, index) =>
      customer("top-" + index, 1, 0, "2026-11-20T12:00:00.000Z")
    );
    const sales = [10, 20, 30, 40, 50, 70].map((amount, index) =>
      sale("top-" + index, "YER", amount.toFixed(2))
    );
    const result = build(customers, sales);

    expect(result.status).toBe("VERIFIED");
    expect(result.focusByCurrency[0]).toMatchObject({
      currency: "YER",
      totalSales: 220,
      top5SalesConcentration: 95.45,
      customerCount: 6,
      status: "VERIFIED",
    });
  });

  it("withholds population-level conclusions when the aggregate is truncated", () => {
    const { customers, sales } = baseline();
    const result = build(customers, sales, { truncated: true });

    expect(result.status).toBe("NEEDS_REVIEW");
    expect(result.population.total).toBeNull();
    expect(result.retentionRate).toBeNull();
    expect(result.focusByCurrency.every((item) => item.status === "NEEDS_REVIEW")).toBe(true);
    expect(result.warnings).toContain("FULL_CUSTOMER_AGGREGATE_NOT_VERIFIED");
  });

  it("withholds population metrics when duplicate customer identities are returned", () => {
    const first = customer("duplicate", 2, 1, "2026-11-20T12:00:00.000Z");
    const second = customer("duplicate", 1, 0, "2026-11-18T12:00:00.000Z");
    const result = build([first, second], [
      sale("duplicate", "YER", "1.00"),
    ]);

    expect(result.status).toBe("NEEDS_REVIEW");
    expect(result.population.total).toBeNull();
    expect(result.retentionRate).toBeNull();
    expect(result.warnings).toContain("FULL_CUSTOMER_AGGREGATE_NOT_VERIFIED");
  });

  it("withholds an impossible calendar date instead of normalizing it into a valid activity band", () => {
    const result = build(
      [customer("bad-date", 1, 1, "2026-02-31T12:00:00.000Z")],
      [sale("bad-date", "YER", "10.00")],
    );

    expect(result.status).toBe("NEEDS_REVIEW");
    expect(result.customers[0].activity).toBe("UNKNOWN");
    expect(result.customers[0].status).toBe("NEEDS_REVIEW");
    expect(result.population.total).toBeNull();
  });

  it("does not emit an imprecise average when safe source counts overflow when aggregated", () => {
    const customers = [
      customer("large-1", Number.MAX_SAFE_INTEGER, 0, "2026-11-20T12:00:00.000Z"),
      customer("large-2", Number.MAX_SAFE_INTEGER, 0, "2026-11-20T12:00:00.000Z"),
    ];
    const result = build(customers, []);

    expect(result.status).toBe("VERIFIED");
    expect(result.population.activeCurrentPeriod).toBe(2);
    expect(result.averageOrdersPerActiveCustomer).toBeNull();
    expect(result.warnings).toContain("CUSTOMER_ORDER_COUNT_AGGREGATE_OVERFLOW");
  });

  it("withholds currency analytics when source precision exceeds cents", () => {
    const result = build(
      [customer("precision", 1, 0, "2026-11-20T12:00:00.000Z")],
      [sale("precision", "YER", "1.001")],
    );

    expect(result.status).toBe("NEEDS_REVIEW");
    expect(result.focusByCurrency[0]).toMatchObject({
      currency: "YER",
      totalSales: null,
      top5SalesConcentration: null,
      status: "NEEDS_REVIEW",
    });
    expect(result.warnings).toContain("CUSTOMER_CURRENCY_PRECISION_INVALID");
  });
});

describe("customer retention follow-up queue", () => {
  it("prioritizes inactive and at-risk customers before cooling and data-review cases", () => {
    const customers = [
      customer("active", 2, 1, "2026-11-24T12:00:00.000Z"),
      customer("cooling", 0, 2, "2026-10-10T12:00:00.000Z"),
      customer("at-risk", 0, 2, "2026-09-05T12:00:00.000Z"),
      customer("inactive", 0, 1, "2026-07-01T12:00:00.000Z"),
      customer("no-date", 0, 0, null),
    ];
    const report = build(customers, []);
    const queue = buildCustomerRetentionActionQueue(report);

    expect(report.status).toBe("VERIFIED");
    expect(queue.status).toBe("VERIFIED");
    expect(queue.actions.map(item => [item.customerRef, item.action, item.priority])).toEqual([
      ["inactive", "REACTIVATE", "HIGH"],
      ["at-risk", "PREVENT_CHURN", "HIGH"],
      ["cooling", "REENGAGE", "MEDIUM"],
      ["no-date", "VERIFY_ORDER_HISTORY", "REVIEW"],
    ]);
    expect(queue.totalActionable).toBe(4);
    expect(queue.withheldCustomerCount).toBe(0);
  });

  it("carries row-level count evidence into every follow-up action", () => {
    const report = build([
      customer("evidence-customer", 0, 2, "2026-07-01T12:00:00.000Z"),
    ], []);
    const queue = buildCustomerRetentionActionQueue(report);
    expect(report.customers[0].evidenceIds).toEqual([
      "evidence:evidence-customer:current",
      "evidence:evidence-customer:previous",
    ]);
    expect(queue.actions[0].evidenceIds).toEqual(report.customers[0].evidenceIds);
  });

  it("withholds all customer actions when the population coverage is partial", () => {
    const report = build(
      [customer("partial", 0, 2, "2026-07-01T12:00:00.000Z")],
      [],
      { truncated: true },
    );
    const queue = buildCustomerRetentionActionQueue(report);
    expect(queue.status).toBe("NEEDS_REVIEW");
    expect(queue.actions).toEqual([]);
    expect(queue.withheldCustomerCount).toBe(1);
    expect(queue.warnings).toContain("CUSTOMER_RETENTION_POPULATION_NOT_VERIFIED");
  });

  it("loads up to 200 customer actions while reporting the remaining verified source population", () => {
    const customers = Array.from({ length: 205 }, (_, index) =>
      customer("large-cohort-" + String(index + 1).padStart(3, "0"), 0, 1, "2026-07-01T12:00:00.000Z")
    );
    const report = build(customers, []);
    const queue = buildCustomerRetentionActionQueue(report, 200);

    expect(report.status).toBe("VERIFIED");
    expect(queue.status).toBe("VERIFIED");
    expect(queue.actions).toHaveLength(200);
    expect(queue.totalActionable).toBe(205);
    expect(queue.omittedCount).toBe(5);
    expect(queue.withheldCustomerCount).toBe(0);
    expect(queue.actions[0].customerRef).toBe("large-cohort-001");
    expect(queue.actions.at(-1)?.customerRef).toBe("large-cohort-200");
  });

  it("reports truncated queue counts and rejects limits outside the supported range", () => {
    const customers = [
      customer("a", 0, 1, "2026-07-01T12:00:00.000Z"),
      customer("b", 0, 2, "2026-08-01T12:00:00.000Z"),
      customer("c", 0, 1, "2026-10-10T12:00:00.000Z"),
    ];
    const queue = buildCustomerRetentionActionQueue(build(customers, []), 1);
    expect(queue.actions).toHaveLength(1);
    expect(queue.totalActionable).toBe(3);
    expect(queue.omittedCount).toBe(2);
    expect(() => buildCustomerRetentionActionQueue(build(customers, []), 0)).toThrow(RangeError);
    expect(() => buildCustomerRetentionActionQueue(build(customers, []), 201)).toThrow(RangeError);
  });
});


describe("customer retention report clock integrity", () => {
  it.each([
    "2026-11-26T00:00:00", "2026-02-31T00:00:00.000Z", "2026-11-26T25:00:00.000Z", "2026-11-26T00:00:00.0000001Z",
    "2026-11-26T00:00:00.000+14:01", "2026-11-26T00:00:00.000+23:59",
  ])("rejects an invalid report asOf timestamp: %s", invalidAsOf => {
    expect(() => buildCustomerRetentionReport({
      id: "invalid-retention-clock", asOf: invalidAsOf, period: currentPeriod, previousPeriod,
      evidenceRecords: [],
      coverage: {
        status: "VERIFIED", completeness: "COMPLETE", quality: "ACCEPTABLE",
        expectedCustomerCount: 0, returnedCustomerCount: 0, expectedSalesRecordCount: 0,
        returnedSalesRecordCount: 0, truncated: false, evidenceIds: ["coverage:customers"],
      },
      customers: [], salesByCurrency: [],
    })).toThrow("asOf must be a valid timezone-qualified timestamp");
  });
  it("withholds full-population conclusions when coverage evidence has an invalid source clock", () => {
    const { customers, sales } = baseline();
    const metrics = [...customers.flatMap(item => [item.ordersCurrentPeriod, item.ordersPreviousPeriod]), ...sales.map(item => item.sales)];
    const invalidCoverage: EvidenceRecord = {
      id: "coverage:customers", source: { kind: "RPC", name: "test.customer_retention.coverage", version: "1.0.0" },
      sourceTimestamp: "2026-11-25T23:50:00.000+23:59", asOf, period: currentPeriod,
      status: "VERIFIED", completeness: "COMPLETE", quality: "ACCEPTABLE", warnings: [],
    };
    const result = build(customers, sales, { evidenceRecords: [invalidCoverage, ...metrics.map(evidence)] });
    expect(result.status).toBe("NEEDS_REVIEW");
    expect(result.population.total).toBeNull();
    expect(result.warnings).toContain("FULL_CUSTOMER_AGGREGATE_NOT_VERIFIED");
  });
  it("withholds a last-order timestamp even one microsecond after the report snapshot", () => {
    const future = customer("future-submillisecond", 1, 0, "2026-11-26T00:00:00.000001Z");
    const result = build([future], []);

    expect(result.status).toBe("NEEDS_REVIEW");
    expect(result.customers[0]).toMatchObject({
      lastOrderAt: "2026-11-26T00:00:00.000001Z",
      daysSinceLastOrder: null,
      activity: "UNKNOWN",
      status: "NEEDS_REVIEW",
    });
    expect(result.population.total).toBeNull();
  });

  it("rejects coverage evidence later than the report snapshot within the same millisecond", () => {
    const { customers, sales } = baseline();
    const metrics = [
      ...customers.flatMap(item => [item.ordersCurrentPeriod, item.ordersPreviousPeriod]),
      ...sales.map(item => item.sales),
    ];
    const lateCoverage: EvidenceRecord = {
      id: "coverage:customers",
      source: { kind: "RPC", name: "test.customer_retention.coverage", version: "1.0.0" },
      sourceTimestamp: "2026-11-26T00:00:00.000001Z",
      asOf,
      period: currentPeriod,
      status: "VERIFIED",
      completeness: "COMPLETE",
      quality: "ACCEPTABLE",
      warnings: [],
    };
    const result = build(customers, sales, {
      evidenceRecords: [lateCoverage, ...metrics.map(evidence)],
    });

    expect(result.status).toBe("NEEDS_REVIEW");
    expect(result.population.total).toBeNull();
    expect(result.warnings).toContain("FULL_CUSTOMER_AGGREGATE_NOT_VERIFIED");
  });

  it("requires coverage evidence to describe the exact requested period", () => {
    const { customers, sales } = baseline();
    const metrics = [...customers.flatMap(item => [item.ordersCurrentPeriod, item.ordersPreviousPeriod]), ...sales.map(item => item.sales)];
    const mismatchedCoverage: EvidenceRecord = {
      id: "coverage:customers", source: { kind: "RPC", name: "test.customer_retention.coverage", version: "1.0.0" },
      sourceTimestamp: "2026-11-25T23:50:00.000Z", asOf, period: previousPeriod,
      status: "VERIFIED", completeness: "COMPLETE", quality: "ACCEPTABLE", warnings: [],
    };
    const result = build(customers, sales, { evidenceRecords: [mismatchedCoverage, ...metrics.map(evidence)] });
    expect(result.status).toBe("NEEDS_REVIEW");
    expect(result.population.total).toBeNull();
    expect(result.warnings).toContain("FULL_CUSTOMER_AGGREGATE_NOT_VERIFIED");
  });
});
describe("customer retention daily decision integration", () => {
  it("promotes verified follow-ups with the original metric IDs, keys and evidence", () => {
    const report = build([
      customer("inactive-customer", 0, 1, "2026-07-01T12:00:00.000Z"),
      customer("at-risk-customer", 0, 2, "2026-09-05T12:00:00.000Z"),
    ], []);
    const queue = buildCustomerRetentionActionQueue(report);
    const decisions = buildCustomerRetentionDecisionCandidates({ asOf, queue });
    expect(queue.status).toBe("VERIFIED");
    expect(queue.asOf).toBe(asOf);
    expect(decisions.map(item => [item.priority, item.ruleId])).toEqual([
      ["P1", "customers.retention.follow-up"], ["P1", "customers.retention.follow-up"],
    ]);
    expect(decisions[0]).toMatchObject({
      impact: null, impactStatus: "WITHHELD", impactReason: "CUSTOMER_FINANCIAL_VALUE_NOT_AVAILABLE",
      owner: "مسؤول علاقات العملاء",
      proof: {
        evidenceIds: ["evidence:inactive-customer:current", "evidence:inactive-customer:previous"],
        metricKeys: ["customer.retention.inactive-customer:current", "customer.retention.inactive-customer:previous"],
        formulaVersions: ["fixture.customer-retention@1.0.0", "fixture.customer-retention@1.0.0"],
      },
    });
    expect(queue.actions[0].metricIds).toEqual(["inactive-customer:current", "inactive-customer:previous"]);
  });
  it("creates short deterministic customer decision IDs without exposing long customer references", () => {
    const longA = "customer-" + "x".repeat(155) + "A";
    const longB = "customer-" + "x".repeat(155) + "B";
    const report = build([
      customer(longA, 0, 1, "2026-07-01T12:00:00.000Z"),
      customer(longB, 0, 2, "2026-09-05T12:00:00.000Z"),
    ], []);
    const queue = buildCustomerRetentionActionQueue(report);
    const decisions = buildCustomerRetentionDecisionCandidates({ asOf, queue });
    const repeated = buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: buildCustomerRetentionActionQueue(build([
        customer(longA, 0, 1, "2026-07-01T12:00:00.000Z"),
        customer(longB, 0, 2, "2026-09-05T12:00:00.000Z"),
      ], [])),
    });

    expect(queue.status).toBe("VERIFIED");
    expect(decisions).toHaveLength(2);
    expect(decisions.every(item => item.id.length <= 150)).toBe(true);
    expect(decisions.every(item => /^customer\.retention:[0-9a-f]{16}:\d{4}-\d{2}-\d{2}$/.test(item.id))).toBe(true);
    expect(new Set(decisions.map(item => item.id)).size).toBe(2);
    expect(decisions.map(item => item.id)).toEqual(repeated.map(item => item.id));
    expect(decisions.some(item => item.id.includes(longA) || item.id.includes(longB))).toBe(false);
    expect(decisions.every(item => !item.what.includes(longA) && !item.what.includes(longB))).toBe(true);
  });

  it("keeps short customer references out of decision display text", () => {
    const phoneLikeReference = "777123456";
    const queue = buildCustomerRetentionActionQueue(build([
      customer(phoneLikeReference, 0, 1, "2026-07-01T12:00:00.000Z"),
    ], []));
    const candidate = buildCustomerRetentionDecisionCandidates({ asOf, queue })[0];

    expect(candidate).toBeDefined();
    expect(candidate.what).toContain("ضمن قائمة متابعة العملاء");
    expect(candidate.what).not.toContain(phoneLikeReference);
  });

  it("does not promote actions from incomplete population coverage", () => {
    const partial = buildCustomerRetentionActionQueue(build([
      customer("partial-customer", 0, 2, "2026-07-01T12:00:00.000Z"),
    ], [], { truncated: true }));
    expect(buildCustomerRetentionDecisionCandidates({ asOf, queue: partial })).toEqual([]);
  });
  it("rejects stale snapshot and tampered customer recency before creating proposals", () => {
    const queue = buildCustomerRetentionActionQueue(build([
      customer("snapshot-customer", 0, 1, "2026-07-01T12:00:00.000Z"),
    ], []));
    const action = queue.actions[0];

    expect(buildCustomerRetentionDecisionCandidates({
      asOf: "2026-11-27T00:00:00.000Z",
      queue,
    })).toEqual([]);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, asOf: "2026-11-25T00:00:00.000Z" },
    })).toEqual([]);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, actions: [{ ...action, daysSinceLastOrder: 90 }] },
    })).toEqual([]);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, actions: [{ ...action, priority: "MEDIUM" }] },
    })).toEqual([]);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, actions: [{ ...action, activity: "AT_RISK" }] },
    })).toEqual([]);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, actions: [{ ...action, lastOrderAt: "2026-11-27T00:00:00.000Z" }] },
    })).toEqual([]);
  });

  it("rejects inconsistent loaded-versus-total retention queue coverage counts", () => {
    const queue = buildCustomerRetentionActionQueue(build([
      customer("coverage-a", 0, 1, "2026-07-01T12:00:00.000Z"),
      customer("coverage-b", 0, 1, "2026-07-02T12:00:00.000Z"),
      customer("coverage-c", 0, 1, "2026-07-03T12:00:00.000Z"),
    ], []), 1);

    expect(queue).toMatchObject({ status: "VERIFIED", totalActionable: 3, omittedCount: 2 });
    expect(buildCustomerRetentionDecisionCandidates({ asOf, queue })).toHaveLength(1);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, omittedCount: 1 },
    })).toEqual([]);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, totalActionable: 2 },
    })).toEqual([]);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, totalActionable: Number.MAX_SAFE_INTEGER + 1 },
    })).toEqual([]);
  });

  it("revalidates last-order age using the UTC day after applying its source offset", () => {
    const queue = buildCustomerRetentionActionQueue(build([
      customer("offset-crossing-customer", 0, 1, "2026-07-01T23:30:00.000-02:00"),
    ], []));
    expect(queue.actions[0]).toMatchObject({
      activity: "INACTIVE",
      daysSinceLastOrder: 147,
    });
    expect(buildCustomerRetentionDecisionCandidates({ asOf, queue })).toHaveLength(1);
  });

  it("requires no-date review actions to have no order timestamp, no age and zero observed orders", () => {
    const queue = buildCustomerRetentionActionQueue(build([
      customer("no-date-snapshot-customer", 0, 0, null),
    ], []));
    const action = queue.actions[0];

    expect(buildCustomerRetentionDecisionCandidates({ asOf, queue })).toHaveLength(1);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, actions: [{ ...action, lastOrderAt: asOf, daysSinceLastOrder: 0 }] },
    })).toEqual([]);
    expect(buildCustomerRetentionDecisionCandidates({
      asOf,
      queue: { ...queue, actions: [{ ...action, orderCountPrevious: 1 }] },
    })).toEqual([]);
  });

  it("never invents monetary impact for customer follow-up decisions", () => {
    const queue = buildCustomerRetentionActionQueue(build([
      customer("cooling-customer", 0, 1, "2026-10-10T12:00:00.000Z"),
    ], []));
    expect(buildCustomerRetentionDecisionCandidates({ asOf, queue })[0]).toMatchObject({
      impact: null, impactStatus: "WITHHELD", impactReason: "CUSTOMER_FINANCIAL_VALUE_NOT_AVAILABLE",
    });
  });
});
