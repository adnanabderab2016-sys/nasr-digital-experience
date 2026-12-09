import { describe, expect, it } from "vitest";
import { buildEvidencePassport, type BuildEvidencePassportInput } from "./evidence-passport";

const AS_OF = "2026-11-26T12:00:00.000Z";
const GENERATED_AT = "2026-11-26T12:05:00.000Z";

function input(overrides: {
  generatedAt?: string;
  asOf?: string;
  sourceTimestamp?: string;
  metricAsOf?: string;
  sourceAsOf?: string;
  calculatedAt?: string;
} = {}): BuildEvidencePassportInput {
  const asOf = overrides.asOf ?? AS_OF;
  const metricAsOf = overrides.metricAsOf ?? asOf;
  const sourceAsOf = overrides.sourceAsOf ?? metricAsOf;
  return {
    id: "passport-test",
    generatedAt: overrides.generatedAt ?? GENERATED_AT,
    asOf,
    evidenceRecords: [{
      id: "source:1",
      source: { kind: "RPC", name: "test.evidence_passport", version: "1.0.0" },
      sourceTimestamp: overrides.sourceTimestamp ?? "2026-11-26T11:55:00.000Z",
      asOf: sourceAsOf,
      period: null,
      status: "VERIFIED",
      completeness: "COMPLETE",
      quality: "ACCEPTABLE",
      warnings: [],
    }],
    metrics: [{
      id: "metric:1",
      key: "test.count",
      value: 10,
      unit: "COUNT",
      status: "VERIFIED",
      completeness: "COMPLETE",
      quality: "ACCEPTABLE",
      period: null,
      asOf: metricAsOf,
      lineage: {
        evidenceIds: ["source:1"],
        calculatedAt: overrides.calculatedAt ?? "2026-11-26T11:58:00.000Z",
        formulaId: "test.count",
        formulaVersion: "1.0.0",
        transformations: [],
      },
      warnings: [],
    }],
  };
}

describe("evidence passport strict clock contract", () => {
  it("preserves a metric only when the report, source and calculation clocks are coherent", () => {
    const result = buildEvidencePassport(input());
    expect(result.status).toBe("VERIFIED");
    expect(result.metrics[0]).toMatchObject({ status: "VERIFIED", completeness: "COMPLETE" });
  });

  it("accepts equivalent report, metric and source as-of instants with different valid UTC offsets", () => {
    const result = buildEvidencePassport(input({
      asOf: "2026-11-26T09:00:00.000000Z",
      metricAsOf: "2026-11-26T12:00:00.000000+03:00",
      sourceAsOf: "2026-11-26T11:00:00.000000+02:00",
      sourceTimestamp: "2026-11-26T08:55:00.000000Z",
    }));
    expect(result.status).toBe("VERIFIED");
    expect(result.metrics[0].status).toBe("VERIFIED");
  });

  it("rejects a metric as-of one microsecond after the report snapshot", () => {
    const result = buildEvidencePassport(input({
      asOf: "2026-11-26T12:00:00.000000Z",
      metricAsOf: "2026-11-26T12:00:00.000001Z",
    }));
    expect(result.metrics[0].status).toBe("NEEDS_REVIEW");
    expect(result.metrics[0].warnings).toContain("METRIC_AS_OF_MISMATCH");
  });

  it("rejects a source as-of one microsecond after its metric snapshot", () => {
    const result = buildEvidencePassport(input({
      sourceAsOf: "2026-11-26T12:00:00.000001Z",
    }));
    expect(result.metrics[0].status).toBe("NEEDS_REVIEW");
    expect(result.metrics[0].warnings).toContain("SOURCE_AS_OF_MISMATCH");
  });

  it.each([
    ["timezone-less timestamp", "2026-11-26T12:00:00.000"],
    ["impossible calendar date", "2026-02-31T12:00:00.000Z"],
    ["hour beyond 23", "2026-11-26T25:00:00.000Z"],
    ["minute beyond 59", "2026-11-26T12:60:00.000Z"],
    ["second beyond 59", "2026-11-26T12:00:60.000Z"],
    ["more than PostgreSQL microsecond precision", "2026-11-26T12:00:00.1234567Z"],
    ["UTC offset beyond 14 hours", "2026-11-26T12:00:00.000+14:01"],
  ])("rejects an invalid top-level report clock: %s", (_label, timestamp) => {
    expect(() => buildEvidencePassport(input({ generatedAt: timestamp })))
      .toThrow("generatedAt and asOf must be valid timezone-qualified timestamps");
    expect(() => buildEvidencePassport(input({ asOf: timestamp })))
      .toThrow("generatedAt and asOf must be valid timezone-qualified timestamps");
  });

  it("accepts six-digit PostgreSQL microseconds across the report, source and calculation clocks", () => {
    const precise = "2026-11-26T12:00:00.123456Z";
    const result = buildEvidencePassport(input({
      generatedAt: "2026-11-26T12:05:00.123456Z",
      asOf: precise,
      sourceTimestamp: precise,
      calculatedAt: precise,
    }));
    expect(result.status).toBe("VERIFIED");
    expect(result.metrics[0].status).toBe("VERIFIED");
  });

  it("withholds a source one microsecond after its metric even when Date.parse collapses both clocks", () => {
    const asOf = "2026-11-26T12:00:00.123456Z";
    const result = buildEvidencePassport(input({
      asOf,
      sourceTimestamp: "2026-11-26T12:00:00.123457Z",
    }));
    expect(result.metrics[0].status).toBe("NEEDS_REVIEW");
    expect(result.metrics[0].warnings).toContain("SOURCE_TIMESTAMP_AFTER_METRIC_AS_OF");
  });

  it("rejects an as-of instant later than the report generation instant", () => {
    expect(() => buildEvidencePassport(input({
      generatedAt: "2026-11-26T12:04:00.000Z",
      asOf: "2026-11-26T12:06:00.000Z",
    }))).toThrow("asOf cannot be after generatedAt");
  });

  it.each([
    ["timezone-less source time", "2026-11-26T11:55:00.000"],
    ["impossible source date", "2026-02-31T11:55:00.000Z"],
    ["out-of-range source clock", "2026-11-26T25:55:00.000Z"],
    ["over-precision source time", "2026-11-26T11:55:00.1234567Z"],
    ["unsupported source offset", "2026-11-26T11:55:00.000+15:00"],
  ])("withholds VERIFIED status for invalid source timestamps: %s", (_label, sourceTimestamp) => {
    const result = buildEvidencePassport(input({ sourceTimestamp }));
    expect(result.metrics[0].status).toBe("NEEDS_REVIEW");
    expect(result.metrics[0].warnings).toContain("SOURCE_TIMESTAMP_INVALID");
    expect(result.status).toBe("NEEDS_REVIEW");
  });

  it("withholds a metric when its source timestamp is after the metric as-of instant", () => {
    const result = buildEvidencePassport(input({
      sourceTimestamp: "2026-11-26T12:00:01.000Z",
    }));
    expect(result.metrics[0].status).toBe("NEEDS_REVIEW");
    expect(result.metrics[0].warnings).toContain("SOURCE_TIMESTAMP_AFTER_METRIC_AS_OF");
  });

  it("rejects an as-of instant one microsecond after report generation", () => {
    expect(() => buildEvidencePassport(input({
      generatedAt: "2026-11-26T12:00:00.123456Z",
      asOf: "2026-11-26T12:00:00.123457Z",
    }))).toThrow("asOf cannot be after generatedAt");
  });

  it("allows calculation after the data as-of instant when it precedes report generation", () => {
    const result = buildEvidencePassport(input({
      calculatedAt: "2026-11-26T12:03:00.000Z",
    }));
    expect(result.metrics[0].status).toBe("VERIFIED");
    expect(result.metrics[0].warnings).not.toContain("METRIC_CALCULATED_AFTER_REPORT_GENERATION");
  });

  it("withholds a verified metric calculated one microsecond after report generation", () => {
    const result = buildEvidencePassport(input({
      calculatedAt: "2026-11-26T12:05:00.000001Z",
    }));
    expect(result.metrics[0].status).toBe("NEEDS_REVIEW");
    expect(result.metrics[0].warnings).toContain("METRIC_CALCULATED_AFTER_REPORT_GENERATION");
    expect(result.status).toBe("NEEDS_REVIEW");
  });

  it("accepts a calculation at the exact report-generation microsecond", () => {
    const generatedAt = "2026-11-26T12:05:00.123456Z";
    const result = buildEvidencePassport(input({
      generatedAt,
      calculatedAt: generatedAt,
    }));
    expect(result.metrics[0].status).toBe("VERIFIED");
  });

  it("preserves the calculation-clock warning on metrics already needing review", () => {
    const report = input({ calculatedAt: "2026-11-26T12:00:00.000" });
    report.metrics[0].status = "NEEDS_REVIEW";
    report.metrics[0].warnings = ["DOMAIN_REVIEW_REQUIRED"];
    const result = buildEvidencePassport(report);
    expect(result.metrics[0].status).toBe("NEEDS_REVIEW");
    expect(result.metrics[0].warnings).toContain("DOMAIN_REVIEW_REQUIRED");
    expect(result.metrics[0].warnings).toContain("METRIC_CALCULATION_TIMESTAMP_INVALID");
  });

  it.each([
    Number.NaN, Number.POSITIVE_INFINITY, Number.NEGATIVE_INFINITY,
    "NaN", "Infinity", "-Infinity", "not-a-number", "",
  ])("withholds a verified metric with a non-decimal value: %s", value => {
    const report = input();
    report.metrics[0].value = value;
    const result = buildEvidencePassport(report);
    expect(result.metrics[0].status).toBe("UNVERIFIED");
    expect(result.metrics[0].warnings).toContain("METRIC_VALUE_INVALID");
    expect(result.status).toBe("UNVERIFIED");
  });

  it("preserves exact high-precision decimal strings without converting them to Number", () => {
    const report = input();
    report.metrics[0].value = "12345678901234567890.123456789";
    const result = buildEvidencePassport(report);
    expect(result.metrics[0].status).toBe("VERIFIED");
    expect(result.metrics[0].value).toBe("12345678901234567890.123456789");
  });

});
