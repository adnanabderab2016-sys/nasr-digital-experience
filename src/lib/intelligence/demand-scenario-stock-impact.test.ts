import { describe, expect, it } from "vitest";
import { buildDemandScenarioStockImpact } from "./demand-scenario-stock-impact";
import type { DemandScenarioResult } from "./demand-forecast";
import type { ReplenishmentRecommendation } from "./replenishment";

const scenario: DemandScenarioResult = {
  id: "demand-scenario:test", status: "SIMULATED", reason: null,
  productRef: "product-1", productLabel: "منتج تجريبي", unitOfMeasure: "EA",
  changePercent: 50, asOf: "2026-11-28T10:00:00.000Z",
  period: { from: "2026-10-28", to: "2026-11-26" },
  baselinePeriod: { from: "2026-09-28", to: "2026-10-27" },
  horizons: [
    { days: 7, baselineLowQuantity: 10, baselineExpectedQuantity: 14, baselineHighQuantity: 14, scenarioLowQuantity: 15, scenarioExpectedQuantity: 21, scenarioHighQuantity: 21, expectedDeltaQuantity: 7 },
    { days: 30, baselineLowQuantity: 40, baselineExpectedQuantity: 60, baselineHighQuantity: 60, scenarioLowQuantity: 60, scenarioExpectedQuantity: 90, scenarioHighQuantity: 90, expectedDeltaQuantity: 30 },
    { days: 90, baselineLowQuantity: 120, baselineExpectedQuantity: 180, baselineHighQuantity: 180, scenarioLowQuantity: 180, scenarioExpectedQuantity: 270, scenarioHighQuantity: 270, expectedDeltaQuantity: 90 },
  ],
  evidenceIds: ["demand-a","demand-b"],
  metricKeys: ["product.order_items.quantity","product.orders.sample_count"],
  formulaVersions: ["quantity@1","sample@1"],
  formulaId: "product-demand.what-if", formulaVersion: "1.0.0",
  assumptionBoundary: "USER_SUPPLIED", accountingFact: false, limitations: [],
};

const recommendation: ReplenishmentRecommendation = {
  productRef: "product-1", asOf: "2026-11-28T10:00:00.000Z", period: { from: "2026-10-28", to: "2026-11-26" },
  status: "VERIFIED", action: "RECOMMEND", quantityUnit: "EA",
  availableToPromise: 70, incomingPurchaseQuantity: 20, coveredAfterIncoming: 90, reorderPoint: 25,
  dailyDemand: 2, leadTimeDemand: 20, targetStock: 25, recommendedQuantity: 0,
  formulaId: "inventory.replenishment-target", formulaVersion: "1.2.0",
  evidenceIds: ["stock-a","stock-b","demand-a","demand-b"], warnings: [], automaticPurchase: false,
  demandSource: "FORECAST", demandTrend: "INCREASING",
  forecastLeadTimeDemand: { horizonDays: 7, lowQuantity: 10, expectedQuantity: 14, highQuantity: 14 },
  forecastEvidenceIds: ["demand-a","demand-b"],
  forecastMetricKeys: ["product.order_items.quantity","product.orders.sample_count"],
  forecastFormulaVersions: ["quantity@1","sample@1"],
};

describe("demand scenario stock impact", () => {
  it("projects scenario demand against matched verified ATP and lead-time inventory evidence", () => {
    const result = buildDemandScenarioStockImpact({ scenario, recommendations: [recommendation] });
    expect(result).toMatchObject({
      status: "READY", productRef: "product-1", quantityUnit: "EA",
      inventoryAsOf: "2026-11-28T10:00:00.000Z",
      inventoryPeriod: { from: "2026-10-28", to: "2026-11-26" },
      availableToPromise: 70, reorderPoint: 25,
      horizons: [
        { days: 7, baselineRemainingAtp: 56, scenarioRemainingAtp: 49, scenarioPotentialShortfall: 0, belowReorderPoint: false },
        { days: 30, baselineRemainingAtp: 10, scenarioRemainingAtp: -20, scenarioPotentialShortfall: 20, belowReorderPoint: true },
        { days: 90, baselineRemainingAtp: -110, scenarioRemainingAtp: -200, scenarioPotentialShortfall: 200, belowReorderPoint: true },
      ],
      leadTime: {
        sourceHorizonDays: 7,
        baselineDemand: { expected: 14 },
        scenarioDemand: { expected: 21 },
        baselineRemainingAtp: 56,
        scenarioRemainingAtp: 49,
        scenarioPotentialShortfall: 0,
        belowReorderPoint: false,
      },
    });
    expect(result.limitations).toContain("INCOMING_PURCHASE_QUANTITY_EXCLUDED_WITHOUT_RECEIPT_DATE_PROOF");
  });

  it("withholds same-evidence inventory captured at a different instant or period", () => {
    const staleInstant = buildDemandScenarioStockImpact({
      scenario, recommendations: [{ ...recommendation, asOf: "2026-11-28T10:00:00.000001Z" }],
    });
    expect(staleInstant).toMatchObject({
      status: "WITHHELD", reason: "INVENTORY_AND_DEMAND_SNAPSHOT_MISMATCH",
      inventoryAsOf: null, inventoryPeriod: null,
    });
    const differentPeriod = buildDemandScenarioStockImpact({
      scenario, recommendations: [{
        ...recommendation, period: { from: "2026-10-27", to: "2026-11-25" },
      }],
    });
    expect(differentPeriod).toMatchObject({
      status: "WITHHELD", reason: "INVENTORY_AND_DEMAND_SNAPSHOT_MISMATCH",
    });
    const missingSnapshot = buildDemandScenarioStockImpact({
      scenario,
      recommendations: [{ ...recommendation, period: null as unknown as ReplenishmentRecommendation["period"] }],
    });
    expect(missingSnapshot.reason).toBe("INVENTORY_AND_DEMAND_SNAPSHOT_MISMATCH");
  });

  it("withholds projections when inventory fell back to historical demand", () => {
    const result = buildDemandScenarioStockImpact({
      scenario, recommendations: [{ ...recommendation, demandSource: "HISTORICAL" }],
    });
    expect(result.status).toBe("WITHHELD");
    expect(result.reason).toBe("INVENTORY_AND_DEMAND_EVIDENCE_MISMATCH");
    expect(result.horizons).toHaveLength(0);
  });

  it("withholds mismatched evidence, metric keys, formula versions and units", () => {
    expect(buildDemandScenarioStockImpact({
      scenario, recommendations: [{ ...recommendation, forecastEvidenceIds: ["other"] }],
    }).status).toBe("WITHHELD");
    expect(buildDemandScenarioStockImpact({
      scenario, recommendations: [{ ...recommendation, forecastMetricKeys: ["product.order_items.quantity"] }],
    }).status).toBe("WITHHELD");
    expect(buildDemandScenarioStockImpact({
      scenario, recommendations: [{ ...recommendation, forecastFormulaVersions: ["quantity@2"] }],
    }).status).toBe("WITHHELD");
    expect(buildDemandScenarioStockImpact({
      scenario: { ...scenario, unitOfMeasure: "BOX" }, recommendations: [recommendation],
    }).status).toBe("WITHHELD");
  });

  it("withholds duplicate product rows, incomplete inventory metrics and unavailable source", () => {
    expect(buildDemandScenarioStockImpact({ scenario, recommendations: null }).reason).toBe("INVENTORY_SOURCE_UNAVAILABLE");
    expect(buildDemandScenarioStockImpact({ scenario, recommendations: [] }).reason).toBe("PRODUCT_INVENTORY_NOT_UNIQUE");
    expect(buildDemandScenarioStockImpact({ scenario, recommendations: [recommendation, recommendation] }).reason)
      .toBe("PRODUCT_INVENTORY_NOT_UNIQUE");
    expect(buildDemandScenarioStockImpact({
      scenario, recommendations: [{ ...recommendation, availableToPromise: null }],
    }).status).toBe("WITHHELD");
  });

  it("rejects invalid lead-time ranges and incomplete scenario horizons", () => {
    expect(buildDemandScenarioStockImpact({
      scenario, recommendations: [{
        ...recommendation,
        forecastLeadTimeDemand: { horizonDays: 45 as 7, lowQuantity: 1, expectedQuantity: 1, highQuantity: 1 },
      }],
    }).status).toBe("WITHHELD");
    expect(buildDemandScenarioStockImpact({
      scenario: { ...scenario, horizons: [] }, recommendations: [recommendation],
    }).reason).toBe("SCENARIO_HORIZONS_INVALID");
  });

  it("handles complete depletion and a zero-demand assumption", () => {
    const depleted = buildDemandScenarioStockImpact({
      scenario, recommendations: [{ ...recommendation, availableToPromise: 0, reorderPoint: 0 }],
    });
    expect(depleted.status).toBe("READY");
    expect(depleted.horizons[0].scenarioPotentialShortfall).toBe(21);
    const inconsistentAssumption = buildDemandScenarioStockImpact({
      scenario: { ...scenario, changePercent: -100 }, recommendations: [recommendation],
    });
    expect(inconsistentAssumption).toMatchObject({ status: "WITHHELD", reason: "SCENARIO_ASSUMPTION_MISMATCH" });

    const zeroDemandScenario: DemandScenarioResult = {
      ...scenario,
      changePercent: -100,
      horizons: scenario.horizons.map(horizon => ({
        ...horizon,
        scenarioLowQuantity: 0,
        scenarioExpectedQuantity: 0,
        scenarioHighQuantity: 0,
        expectedDeltaQuantity: -horizon.baselineExpectedQuantity,
      })),
    };
    const zeroDemand = buildDemandScenarioStockImpact({
      scenario: zeroDemandScenario, recommendations: [recommendation],
    });
    expect(zeroDemand.status).toBe("READY");
    expect(zeroDemand.horizons.every(item => item.scenarioDemand.expected === 0)).toBe(true);
  });

  it("withholds malformed scenario structures and inventory lineage instead of throwing", () => {
    const malformedHorizons = { ...scenario, horizons: null } as unknown as DemandScenarioResult;
    expect(buildDemandScenarioStockImpact({ scenario: malformedHorizons, recommendations: [recommendation] }).reason)
      .toBe("SCENARIO_HORIZONS_INVALID");

    const malformedHorizonRow = { ...scenario, horizons: [null, ...scenario.horizons.slice(1)] } as unknown as DemandScenarioResult;
    expect(buildDemandScenarioStockImpact({ scenario: malformedHorizonRow, recommendations: [recommendation] }).reason)
      .toBe("SCENARIO_HORIZONS_INVALID");

    const malformedInventoryRow = [null as unknown as ReplenishmentRecommendation];
    expect(buildDemandScenarioStockImpact({ scenario, recommendations: malformedInventoryRow }).reason)
      .toBe("INVENTORY_SOURCE_UNAVAILABLE");

    expect(buildDemandScenarioStockImpact({
      scenario,
      recommendations: [{ ...recommendation, evidenceIds: ["stock-a"] }],
    }).reason).toBe("INVENTORY_AND_DEMAND_EVIDENCE_MISMATCH");

    expect(buildDemandScenarioStockImpact({
      scenario,
      recommendations: [{ ...recommendation, formulaVersion: "" }],
    }).reason).toBe("INVENTORY_AND_DEMAND_EVIDENCE_MISMATCH");

    expect(buildDemandScenarioStockImpact({
      scenario: { ...scenario, productRef: "" },
      recommendations: [recommendation],
    }).reason).toBe("SCENARIO_IDENTITY_INVALID");
  });

  it("retains exact micro-unit demand when scaling horizons and supplier lead time", () => {
    const microScenario: DemandScenarioResult = {
      ...scenario,
      horizons: scenario.horizons.map(horizon => ({
        ...horizon,
        baselineLowQuantity: 0.000001,
        baselineExpectedQuantity: 0.000001,
        baselineHighQuantity: 0.000001,
        scenarioLowQuantity: 0.000002,
        scenarioExpectedQuantity: 0.000002,
        scenarioHighQuantity: 0.000002,
        expectedDeltaQuantity: 0.000001,
      })),
    };
    const microRecommendation: ReplenishmentRecommendation = {
      ...recommendation,
      availableToPromise: 0.00001,
      reorderPoint: 0,
      forecastLeadTimeDemand: {
        horizonDays: 7,
        lowQuantity: 0.000001,
        expectedQuantity: 0.000001,
        highQuantity: 0.000001,
      },
    };
    const result = buildDemandScenarioStockImpact({
      scenario: microScenario,
      recommendations: [microRecommendation],
    });

    expect(result).toMatchObject({
      status: "READY",
      leadTime: {
        baselineDemand: { expected: 0.000001 },
        scenarioDemand: { expected: 0.000002 },
        scenarioRemainingAtp: 0.000008,
        scenarioPotentialShortfall: 0,
      },
    });
    expect(result.horizons.every(item =>
      item.baselineDemand.expected === 0.000001 &&
      item.scenarioDemand.expected === 0.000002 &&
      item.scenarioRemainingAtp === 0.000008 &&
      item.scenarioPotentialShortfall === 0
    )).toBe(true);
  });

  it("treats equality with the reorder point as at the threshold, not above it", () => {
    const result = buildDemandScenarioStockImpact({
      scenario,
      recommendations: [{ ...recommendation, availableToPromise: 70, reorderPoint: 49 }],
    });
    expect(result.status).toBe("READY");
    expect(result.horizons[0]).toMatchObject({
      days: 7,
      scenarioRemainingAtp: 49,
      belowReorderPoint: false,
    });
  });

});
