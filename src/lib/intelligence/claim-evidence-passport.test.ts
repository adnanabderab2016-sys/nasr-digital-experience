import { describe, expect, it } from "vitest";
import type { EvidencePassport, EvidenceRecord, MetricSnapshot } from "./types";
import { buildClaimEvidencePassports, type ClaimDraft } from "./claim-evidence-passport";

const asOf = "2026-11-17T00:00:00.000Z";
const period = { from: "2026-10-01", to: "2026-10-31" };

function metric(id: string, key: string, evidenceId: string, overrides: Partial<MetricSnapshot> = {}): MetricSnapshot {
  return {
    id, key, value: 120, unit: "CURRENCY", currency: "YER",
    status: "VERIFIED", completeness: "COMPLETE", quality: "ACCEPTABLE",
    period, asOf,
    lineage: {
      evidenceIds: [evidenceId], calculatedAt: asOf, formulaId: "test.formula", formulaVersion: "1",
      transformations: ["source aggregate"],
    },
    warnings: [],
    ...overrides,
  };
}

function record(
  id: string,
  name: string,
  overrides: Partial<EvidenceRecord> = {},
): EvidenceRecord {
  return {
    id,
    source: { kind: "TABLE", name, recordId: id + "-row", version: "1" },
    sourceTimestamp: "2026-11-16T23:00:00.000Z",
    asOf,
    period,
    currency: "YER",
    status: "VERIFIED",
    completeness: "COMPLETE",
    quality: "ACCEPTABLE",
    warnings: [],
    ...overrides,
  };
}

function passport(metrics: MetricSnapshot[], evidenceRecords: EvidenceRecord[] = [], passportAsOf = asOf): EvidencePassport {
  return {
    id: "passport",
    generatedAt: passportAsOf,
    asOf: passportAsOf,
    status: "VERIFIED",
    completeness: "COMPLETE",
    evidenceRecords,
    metrics,
    warnings: [],
  };
}

const oneMetricClaim = (kind: ClaimDraft["kind"] = "OBSERVATION"): ClaimDraft => ({
  id: "claim-1",
  statement: "الرصيد المستحق للفترة",
  kind,
  metricIds: ["metric-1"],
});

describe("claim evidence passports", () => {
  it("accepts equivalent report, metric and source instants with different valid UTC offsets", () => {
    const built = buildClaimEvidencePassports(
      passport(
        [metric("metric-1", "receivable.outstanding", "invoice-1", { asOf: "2026-11-17T03:00:00.000000+03:00" })],
        [record("invoice-1", "customer_invoices", { asOf: "2026-11-17T01:00:00.000000+01:00" })],
        "2026-11-17T00:00:00.000000Z",
      ),
      [{
        ...oneMetricClaim(),
        confidence: { value: 0.93, basis: "server-sourced validation record", evidenceIds: ["invoice-1"] },
      }],
    );
    expect(built[0].status).toBe("VERIFIED");
    expect(built[0].confidence).toBe(0.93);
  });

  it("binds an observation to verified metrics, exact formulas and source record references without inventing confidence", () => {
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [record("invoice-1", "customer_invoices")]),
      [oneMetricClaim()],
    );
    expect(built[0]).toMatchObject({
      requestedKind: "OBSERVATION",
      classification: "OBSERVATION",
      status: "VERIFIED",
      evidenceIds: ["invoice-1"],
      formulas: [{ metricId: "metric-1", formulaId: "test.formula", formulaVersion: "1" }],
      domains: ["FINANCE"],
      confidence: null,
      rawDrilldown: "SOURCE_REFERENCE_ONLY",
    });
    expect(built[0].boundaries).toContain("CLAIM_CONFIDENCE_NOT_SUPPLIED_BY_SOURCE");
    expect(built[0].boundaries).toContain("RAW_SOURCE_PAYLOAD_NOT_INCLUDED_SOURCE_REFERENCE_ONLY");
  });

  it("keeps a driver explicitly separate from a proven cause", () => {
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [record("invoice-1", "customer_invoices")]),
      [oneMetricClaim("DRIVER")],
    );
    expect(built[0].classification).toBe("DRIVER");
    expect(built[0].causalStatus).toBe("NOT_APPLICABLE");
    expect(built[0].boundaries).toContain("DRIVER_IS_NOT_PROOF_OF_CAUSATION");
  });

  it("downgrades a claimed cause to a driver when no registered causal-study evidence exists", () => {
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [record("invoice-1", "customer_invoices")]),
      [oneMetricClaim("CAUSE")],
    );
    expect(built[0]).toMatchObject({
      requestedKind: "CAUSE",
      classification: "DRIVER",
      causalStatus: "NOT_ESTABLISHED",
      status: "NEEDS_REVIEW",
    });
    expect(built[0].boundaries).toContain("CAUSE_NOT_ESTABLISHED_DRIVER_ONLY");
  });

  it("requires cross-domain review when a claim mixes finance and inventory evidence", () => {
    const built = buildClaimEvidencePassports(
      passport(
        [
          metric("metric-1", "receivable.outstanding", "invoice-1"),
          metric("metric-2", "inventory.on_hand", "stock-1", { unit: "QUANTITY", unitOfMeasure: "وحدة", currency: undefined }),
        ],
        [record("invoice-1", "customer_invoices"), record("stock-1", "inventory_balances", { currency: undefined })],
      ),
      [{ id: "cross-domain", statement: "مطابقة التحصيل مع المخزون", kind: "DRIVER", metricIds: ["metric-1", "metric-2"] }],
    );
    expect(built[0].crossDomainReviewRequired).toBe(true);
    expect(built[0].reviewTags).toContain("CROSS-DOMAIN REVIEW REQUIRED");
    expect(built[0].status).toBe("NEEDS_REVIEW");
  });

  it("accepts a cause only with a separate verified causal-study source, two aligned measures and documented assumptions", () => {
    const built = buildClaimEvidencePassports(
      passport(
        [
          metric("metric-1", "exposure.discount_rate", "invoice-1", { unit: "RATIO", currency: undefined }),
          metric("metric-2", "outcome.margin_rate", "ledger-1", { unit: "RATIO", currency: undefined, asOf: "2026-11-17T03:00:00.000000+03:00" }),
        ],
        [
          record("invoice-1", "customer_invoices", { currency: undefined }),
          record("ledger-1", "general_ledger", { currency: undefined, asOf: "2026-11-17T01:00:00.000000+01:00" }),
          record("causal-1", "causal_studies", {
            source: { kind: "CAUSAL_STUDY", name: "causal_studies", recordId: "study-1", version: "study-v1" },
            asOf: "2026-11-17T02:00:00.000000+02:00",
          }),
        ],
      ),
      [{
        id: "causal-claim",
        statement: "التجربة تثبت أثر الخصم على هامش الربح",
        kind: "CAUSE",
        metricIds: ["metric-1", "metric-2"],
        causalStudy: {
          evidenceIds: ["causal-1"],
          methodology: "difference-in-differences",
          design: "matched control group",
          assumptions: ["parallel trends"],
          confounderAssessment: "promotion season adjusted",
          verifiedAt: asOf,
          reviewedBy: "finance-reviewer",
          confidence: 0.82,
          confidenceBasis: "registered causal study",
        },
      }],
    );
    expect(built[0]).toMatchObject({
      classification: "CAUSE",
      causalStatus: "PROVEN",
      status: "VERIFIED",
      confidence: 0.82,
      confidenceBasis: "registered causal study",
    });
    expect(built[0].evidenceIds).toContain("causal-1");
    expect(built[0].crossDomainReviewRequired).toBe(false);
    expect(built[0].sourceRecords.map((item) => item.source.name)).toContain("causal_studies");
  });

  it("rejects a source as-of one microsecond after the metric snapshot", () => {
    const futureSource = record("invoice-1", "customer_invoices", {
      asOf: "2026-11-17T00:00:00.000001Z",
    });
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [futureSource]),
      [oneMetricClaim()],
    );
    expect(built[0].status).toBe("UNVERIFIED");
    expect(built[0].boundaries).toContain("CLAIM_SOURCE_INTEGRITY_NOT_VERIFIED");
  });

  it("rejects source timestamps one microsecond after a claim snapshot", () => {
    const futureSource = record("invoice-1", "customer_invoices", {
      sourceTimestamp: "2026-11-17T00:00:00.000001Z",
    });
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [futureSource]),
      [oneMetricClaim()],
    );
    expect(built[0].status).toBe("UNVERIFIED");
    expect(built[0].boundaries).toContain("CLAIM_SOURCE_INTEGRITY_NOT_VERIFIED");
  });

  it("rejects source timestamps finer than PostgreSQL microsecond precision", () => {
    const invalidSource = record("invoice-1", "customer_invoices", {
      sourceTimestamp: "2026-11-16T23:00:00.1234567Z",
    });
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [invalidSource]),
      [oneMetricClaim()],
    );
    expect(built[0].status).toBe("UNVERIFIED");
    expect(built[0].boundaries).toContain("CLAIM_SOURCE_INTEGRITY_NOT_VERIFIED");
  });

  it("does not prove a causal claim with verification one microsecond after its snapshot", () => {
    const studyRecord = record("causal-1", "causal_studies", {
      source: { kind: "CAUSAL_STUDY", name: "causal_studies", recordId: "study-1", version: "study-v1" },
    });
    const built = buildClaimEvidencePassports(
      passport([
        metric("metric-1", "exposure.discount_rate", "invoice-1", { unit: "RATIO", currency: undefined }),
        metric("metric-2", "outcome.margin_rate", "ledger-1", { unit: "RATIO", currency: undefined }),
      ], [
        record("invoice-1", "customer_invoices", { currency: undefined }),
        record("ledger-1", "general_ledger", { currency: undefined }),
        studyRecord,
      ]),
      [{
        id: "causal-claim",
        statement: "التجربة تثبت أثر الخصم على هامش الربح",
        kind: "CAUSE",
        metricIds: ["metric-1", "metric-2"],
        causalStudy: {
          evidenceIds: ["causal-1"],
          methodology: "difference-in-differences",
          design: "matched control group",
          assumptions: ["parallel trends"],
          confounderAssessment: "promotion season adjusted",
          verifiedAt: "2026-11-17T00:00:00.000001Z",
          reviewedBy: "finance-reviewer",
          confidence: 0.82,
          confidenceBasis: "registered causal study",
        },
      }],
    );
    expect(built[0].classification).toBe("DRIVER");
    expect(built[0].causalStatus).toBe("NOT_ESTABLISHED");
    expect(built[0].status).toBe("NEEDS_REVIEW");
  });

  it("rejects a metric marked verified when its referenced source record is not verified", () => {
    const unverifiedSource = record("invoice-1", "customer_invoices", { status: "UNVERIFIED" });
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [unverifiedSource]),
      [oneMetricClaim()],
    );
    expect(built[0].status).toBe("UNVERIFIED");
    expect(built[0].boundaries).toContain("CLAIM_SOURCE_INTEGRITY_NOT_VERIFIED");
  });

  it("refuses verified quantity claims when the source unit of measure is missing", () => {
    const quantityMetric = metric("quantity-1", "inventory.available_to_promise", "stock-1", {
      unit: "QUANTITY",
      currency: undefined,
      unitOfMeasure: undefined,
    });
    const built = buildClaimEvidencePassports(
      passport([quantityMetric], [record("stock-1", "inventory_balances", { currency: undefined })]),
      [{ id: "quantity-claim", statement: "الكمية المتاحة", kind: "OBSERVATION", metricIds: ["quantity-1"] }],
    );
    expect(built[0].status).toBe("UNVERIFIED");
    expect(built[0].boundaries).toContain("CLAIM_SOURCE_INTEGRITY_NOT_VERIFIED");
  });

  it("only publishes a confidence score when its supporting source is verified and linked", () => {
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [record("invoice-1", "customer_invoices")]),
      [{
        ...oneMetricClaim(),
        confidence: { value: 0.93, basis: "server-sourced validation record", evidenceIds: ["invoice-1"] },
      }],
    );
    expect(built[0].confidence).toBe(0.93);
    expect(built[0].confidenceBasis).toBe("server-sourced validation record");
    expect(built[0].evidenceIds).toContain("invoice-1");
  });

  it("withholds an unsourced confidence score and refuses missing metrics", () => {
    const built = buildClaimEvidencePassports(
      passport([metric("metric-1", "receivable.outstanding", "invoice-1")], [record("invoice-1", "customer_invoices")]),
      [
        { ...oneMetricClaim(), confidence: { value: 0.94, basis: "reported by the model only", evidenceIds: [] } },
        { id: "missing", statement: "ادعاء بلا مصدر", kind: "OBSERVATION", metricIds: ["unknown"] },
      ],
    );
    expect(built[0].confidence).toBeNull();
    expect(built[0].boundaries).toContain("CLAIM_CONFIDENCE_WITHHELD_INVALID_OR_UNSOURCED");
    expect(built[1].status).toBe("UNVERIFIED");
    expect(built[1].boundaries).toContain("CLAIM_METRIC_SOURCE_MISSING_OR_AMBIGUOUS");
  });

  it.each([
    Number.NaN, Number.POSITIVE_INFINITY, Number.NEGATIVE_INFINITY,
    "NaN", "Infinity", "-Infinity", "not-a-number", "",
  ])("downgrades a claim whose verified metric value is not decimal: %s", value => {
    const built = buildClaimEvidencePassports(
      passport(
        [metric("metric-1", "receivable.outstanding", "invoice-1", { value })],
        [record("invoice-1", "customer_invoices")],
      ),
      [oneMetricClaim()],
    );
    expect(built[0].status).toBe("UNVERIFIED");
    expect(built[0].boundaries).toContain("CLAIM_SOURCE_INTEGRITY_NOT_VERIFIED");
  });

  it("retains an exact decimal string in a source-verified claim", () => {
    const exactValue = "12345678901234567890.123456789";
    const built = buildClaimEvidencePassports(
      passport(
        [metric("metric-1", "receivable.outstanding", "invoice-1", { value: exactValue })],
        [record("invoice-1", "customer_invoices")],
      ),
      [oneMetricClaim()],
    );
    expect(built[0].status).toBe("VERIFIED");
    expect(built[0].metrics[0].value).toBe(exactValue);
  });

});
