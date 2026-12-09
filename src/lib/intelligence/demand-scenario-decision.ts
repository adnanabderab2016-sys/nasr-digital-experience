import type { DemandScenarioResult } from "./demand-forecast";
import { decimalToMinorUnits } from "./financial-precision";
import { timestampMicroseconds } from "./timestamp-precision";
import type { DemandScenarioStockHorizon, DemandScenarioStockImpact } from "./demand-scenario-stock-impact";
import type { DecisionCandidate } from "./types";

const boundedText = (value: string, maximum: number) => value.trim().slice(0, maximum);

/** Stable, bounded, non-security fingerprint used only for idempotent candidate identity. */
function fingerprint64(value: string): string {
  let hash = 0xcbf29ce484222325n;
  const prime = 0x100000001b3n;
  for (let index = 0; index < value.length; index += 1) {
    hash = BigInt.asUintN(64, (hash ^ BigInt(value.charCodeAt(index))) * prime);
  }
  return hash.toString(16).padStart(16, "0");
}

function validEvidenceIds(value: unknown): value is string[] {
  return Array.isArray(value) && value.length > 0 && value.length <= 500 &&
    value.every(item => typeof item === "string" && item.trim().length > 0) &&
    new Set(value).size === value.length;
}

function sameSet(left: string[], right: string[]): boolean {
  if (left.length !== right.length) return false;
  const sortedRight = [...right].sort();
  return [...left].sort().every((value, index) => value === sortedRight[index]);
}

const DAY_MS = 86_400_000;

function validCalendarDay(value: unknown): value is string {
  if (typeof value !== "string" || !/^[0-9]{4}-[0-9]{2}-[0-9]{2}$/.test(value)) return false;
  const millis = Date.parse(value + "T00:00:00.000Z");
  return Number.isFinite(millis) && new Date(millis).toISOString().slice(0, 10) === value;
}

/** Keep the persisted scenario inside the same complete, adjacent source window as its forecast. */
function validScenarioEvidencePeriods(scenario: DemandScenarioResult): boolean {
  const current = scenario.period;
  const baseline = scenario.baselinePeriod;
  if (!current || !baseline ||
      !validCalendarDay(current.from) || !validCalendarDay(current.to) ||
      !validCalendarDay(baseline.from) || !validCalendarDay(baseline.to)) {
    return false;
  }

  const currentStart = Date.parse(current.from + "T00:00:00.000Z");
  const currentEnd = Date.parse(current.to + "T00:00:00.000Z");
  const baselineStart = Date.parse(baseline.from + "T00:00:00.000Z");
  const baselineEnd = Date.parse(baseline.to + "T00:00:00.000Z");
  const currentDays = (currentEnd - currentStart) / DAY_MS + 1;
  const baselineDays = (baselineEnd - baselineStart) / DAY_MS + 1;
  if (typeof scenario.asOf !== "string") return false;
  const snapshotDay = new Date(Date.parse(scenario.asOf)).toISOString().slice(0, 10);

  return currentDays > 0 && currentDays === baselineDays &&
    baselineEnd + DAY_MS === currentStart &&
    current.to === snapshotDay;
}

function validDemandBand(value: unknown): boolean {
  if (!value || typeof value !== "object") return false;
  const band = value as { low?: unknown; expected?: unknown; high?: unknown };
  return [band.low, band.expected, band.high].every(item =>
    typeof item === "number" && Number.isFinite(item) && item >= 0
  ) && (band.low as number) <= (band.expected as number) &&
    (band.expected as number) <= (band.high as number);
}

function scaleDemandUnits(units: bigint, changePercent: number): bigint | null {
  if (units < 0n || !Number.isInteger(changePercent) ||
      changePercent < -100 || changePercent > 300) return null;
  return (units * BigInt(100 + changePercent) + 50n) / 100n;
}

function scaledDemandMinorUnits(value: number, changePercent: number): bigint | null {
  const units = decimalToMinorUnits(value, 6);
  return units === null ? null : scaleDemandUnits(units, changePercent);
}

/** Revalidate the exact source scenario instead of trusting a UI-shaped payload. */
function validScenarioDemandHorizon(value: unknown, changePercent: number): boolean {
  if (!value || typeof value !== "object") return false;
  const horizon = value as {
    baselineLowQuantity?: unknown;
    baselineExpectedQuantity?: unknown;
    baselineHighQuantity?: unknown;
    scenarioLowQuantity?: unknown;
    scenarioExpectedQuantity?: unknown;
    scenarioHighQuantity?: unknown;
    expectedDeltaQuantity?: unknown;
  };
  const baseline = [
    horizon.baselineLowQuantity,
    horizon.baselineExpectedQuantity,
    horizon.baselineHighQuantity,
  ].map(item => decimalToMinorUnits(item, 6));
  const projected = [
    horizon.scenarioLowQuantity,
    horizon.scenarioExpectedQuantity,
    horizon.scenarioHighQuantity,
  ].map(item => decimalToMinorUnits(item, 6));
  const delta = decimalToMinorUnits(horizon.expectedDeltaQuantity, 6, true);
  if (baseline.some(item => item === null || item < 0n) ||
      projected.some(item => item === null || item < 0n) || delta === null ||
      baseline[0]! > baseline[1]! || baseline[1]! > baseline[2]! ||
      projected[0]! > projected[1]! || projected[1]! > projected[2]!) return false;
  const expectedProjection = baseline.map(item =>
    item === null ? null : scaleDemandUnits(item, changePercent)
  );
  return expectedProjection.every((item, index) => item !== null && item === projected[index]) &&
    delta === projected[1]! - baseline[1]!;
}

function matchesDemandBand(
  actual: { low: number; expected: number; high: number },
  low: number,
  expected: number,
  high: number,
): boolean {
  const actualUnits = [actual.low, actual.expected, actual.high].map(item => decimalToMinorUnits(item, 6));
  const expectedUnits = [low, expected, high].map(item => decimalToMinorUnits(item, 6));
  return actualUnits.every((item, index) => item !== null && item === expectedUnits[index]);
}

function matchesScaledDemandBand(
  actual: { low: number; expected: number; high: number },
  baseline: { low: number; expected: number; high: number },
  changePercent: number,
): boolean {
  const actualUnits = [actual.low, actual.expected, actual.high].map(item => decimalToMinorUnits(item, 6));
  const expectedUnits = [baseline.low, baseline.expected, baseline.high]
    .map(item => scaledDemandMinorUnits(item, changePercent));
  return actualUnits.every((item, index) => item !== null && item === expectedUnits[index]);
}

function isBelowReorderPoint(remaining: number, reorderPoint: number): boolean | null {
  const remainingUnits = decimalToMinorUnits(remaining, 6, true);
  const reorderUnits = decimalToMinorUnits(reorderPoint, 6);
  return remainingUnits === null || reorderUnits === null ? null : remainingUnits < reorderUnits;
}

function validStockHorizon(value: unknown, days: 7 | 30 | 90): value is DemandScenarioStockHorizon {
  if (!value || typeof value !== "object") return false;
  const horizon = value as DemandScenarioStockHorizon;
  return horizon.days === days &&
    validDemandBand(horizon.baselineDemand) &&
    validDemandBand(horizon.scenarioDemand) &&
    [horizon.baselineRemainingAtp, horizon.scenarioRemainingAtp, horizon.scenarioPotentialShortfall]
      .every(item => typeof item === "number" && Number.isFinite(item)) &&
    horizon.scenarioPotentialShortfall >= 0 &&
    typeof horizon.belowReorderPoint === "boolean";
}

function matchesBalance(actual: number, available: number, demand: number): boolean {
  const actualMinorUnits = decimalToMinorUnits(actual, 6, true);
  const availableMinorUnits = decimalToMinorUnits(available, 6);
  const demandMinorUnits = decimalToMinorUnits(demand, 6);
  return actualMinorUnits !== null && availableMinorUnits !== null && demandMinorUnits !== null &&
    actualMinorUnits === availableMinorUnits - demandMinorUnits;
}

function matchesShortfall(actual: number, demand: number, available: number): boolean {
  const actualMinorUnits = decimalToMinorUnits(actual, 6);
  const demandMinorUnits = decimalToMinorUnits(demand, 6);
  const availableMinorUnits = decimalToMinorUnits(available, 6);
  if (actualMinorUnits === null || demandMinorUnits === null || availableMinorUnits === null) return false;
  const expectedMinorUnits = demandMinorUnits > availableMinorUnits
    ? demandMinorUnits - availableMinorUnits
    : 0n;
  return actualMinorUnits === expectedMinorUnits;
}

function validStockImpactForScenario(
  impact: DemandScenarioStockImpact | null | undefined,
  scenario: DemandScenarioResult,
): impact is DemandScenarioStockImpact {
  if (!impact || typeof impact !== "object" || impact.status !== "READY" ||
      impact.productRef !== scenario.productRef || impact.quantityUnit !== scenario.unitOfMeasure ||
      timestampMicroseconds(impact.inventoryAsOf) === null ||
      timestampMicroseconds(impact.inventoryAsOf) !== timestampMicroseconds(scenario.asOf) ||
      !impact.inventoryPeriod ||
      impact.inventoryPeriod.from !== scenario.period?.from ||
      impact.inventoryPeriod.to !== scenario.period?.to ||
      typeof impact.availableToPromise !== "number" || !Number.isFinite(impact.availableToPromise) ||
      impact.availableToPromise < 0 ||
      typeof impact.reorderPoint !== "number" || !Number.isFinite(impact.reorderPoint) ||
      impact.reorderPoint < 0 ||
      !validEvidenceIds(impact.inventoryEvidenceIds) ||
      !validEvidenceIds(impact.demandEvidenceIds) ||
      !sameSet(impact.demandEvidenceIds, scenario.evidenceIds) ||
      typeof impact.inventoryFormulaId !== "string" || !impact.inventoryFormulaId.trim() ||
      typeof impact.inventoryFormulaVersion !== "string" || !impact.inventoryFormulaVersion.trim() ||
      !Array.isArray(impact.horizons) || impact.horizons.length !== 3 ||
      ![7, 30, 90].every(days => impact.horizons.some(item =>
        item && validStockHorizon(item, days as 7 | 30 | 90)
      )) ||
      !impact.leadTime || typeof impact.leadTime !== "object" ||
      ![7, 30, 90].includes(impact.leadTime.sourceHorizonDays) ||
      !validDemandBand(impact.leadTime.baselineDemand) ||
      !validDemandBand(impact.leadTime.scenarioDemand) ||
      [impact.leadTime.baselineRemainingAtp, impact.leadTime.scenarioRemainingAtp, impact.leadTime.scenarioPotentialShortfall]
        .some(item => typeof item !== "number" || !Number.isFinite(item)) ||
      impact.leadTime.scenarioPotentialShortfall < 0 ||
      typeof impact.leadTime.belowReorderPoint !== "boolean") {
    return false;
  }

  const changePercent = scenario.changePercent;
  if (typeof changePercent !== "number" || !Number.isInteger(changePercent) ||
      changePercent < -100 || changePercent > 300) return false;
  const horizonsMatchScenario = [7, 30, 90].every(days => {
    const scenarioHorizon = scenario.horizons.find(item => item.days === days);
    const impactHorizon = impact.horizons.find(item => item.days === days);
    return Boolean(scenarioHorizon && impactHorizon &&
      matchesDemandBand(
        impactHorizon.baselineDemand,
        scenarioHorizon.baselineLowQuantity,
        scenarioHorizon.baselineExpectedQuantity,
        scenarioHorizon.baselineHighQuantity,
      ) &&
      matchesDemandBand(
        impactHorizon.scenarioDemand,
        scenarioHorizon.scenarioLowQuantity,
        scenarioHorizon.scenarioExpectedQuantity,
        scenarioHorizon.scenarioHighQuantity,
      ));
  });
  const horizonBalancesAreCoherent = impact.horizons.every(item => {
    const below = isBelowReorderPoint(item.scenarioRemainingAtp, impact.reorderPoint!);
    return matchesBalance(item.baselineRemainingAtp, impact.availableToPromise!, item.baselineDemand.expected) &&
      matchesBalance(item.scenarioRemainingAtp, impact.availableToPromise!, item.scenarioDemand.expected) &&
      matchesShortfall(item.scenarioPotentialShortfall, item.scenarioDemand.expected, impact.availableToPromise!) &&
      below !== null && item.belowReorderPoint === below;
  });
  const leadBelowReorder = isBelowReorderPoint(
    impact.leadTime.scenarioRemainingAtp,
    impact.reorderPoint,
  );
  const leadTimeBalancesAreCoherent =
    matchesScaledDemandBand(impact.leadTime.scenarioDemand, impact.leadTime.baselineDemand, changePercent) &&
    matchesBalance(impact.leadTime.baselineRemainingAtp, impact.availableToPromise, impact.leadTime.baselineDemand.expected) &&
    matchesBalance(impact.leadTime.scenarioRemainingAtp, impact.availableToPromise, impact.leadTime.scenarioDemand.expected) &&
    matchesShortfall(impact.leadTime.scenarioPotentialShortfall, impact.leadTime.scenarioDemand.expected, impact.availableToPromise) &&
    leadBelowReorder !== null && impact.leadTime.belowReorderPoint === leadBelowReorder;
  return horizonsMatchScenario && horizonBalancesAreCoherent && leadTimeBalancesAreCoherent;
}

/**
 * Convert a verified what-if simulation into a PROPOSED daily decision candidate.
 * The assumption is preserved as user input; it is never promoted to financial impact.
 */
export function buildDemandScenarioDecisionCandidate(
  scenario: DemandScenarioResult,
  stockImpact?: DemandScenarioStockImpact | null,
): DecisionCandidate | null {
  if (
    !scenario ||
    scenario.status !== "SIMULATED" ||
    scenario.assumptionBoundary !== "USER_SUPPLIED" ||
    scenario.accountingFact !== false ||
    !Number.isInteger(scenario.changePercent) ||
    scenario.changePercent === null ||
    scenario.changePercent < -100 ||
    scenario.changePercent > 300 ||
    typeof scenario.productRef !== "string" || !scenario.productRef.trim() ||
    typeof scenario.productLabel !== "string" || !scenario.productLabel.trim() ||
    typeof scenario.unitOfMeasure !== "string" || !scenario.unitOfMeasure.trim() ||
    typeof scenario.formulaId !== "string" || !scenario.formulaId.trim() ||
    typeof scenario.formulaVersion !== "string" || !scenario.formulaVersion.trim() ||
    !scenario.asOf ||
    timestampMicroseconds(scenario.asOf) === null ||
    !scenario.period || !scenario.baselinePeriod ||
    !validScenarioEvidencePeriods(scenario) ||
    !Array.isArray(scenario.horizons) ||
    scenario.horizons.length !== 3 ||
    scenario.horizons.some(horizon => !horizon || typeof horizon !== "object") ||
    !Array.isArray(scenario.evidenceIds) ||
    scenario.evidenceIds.length === 0 ||
    scenario.evidenceIds.some((id) => typeof id !== "string" || !id.trim()) ||
    new Set(scenario.evidenceIds).size !== scenario.evidenceIds.length ||
    !Array.isArray(scenario.metricKeys) ||
    scenario.metricKeys.length === 0 ||
    scenario.metricKeys.some((key) => typeof key !== "string" || !key.trim()) ||
    !Array.isArray(scenario.formulaVersions) ||
    scenario.formulaVersions.length === 0 ||
    scenario.formulaVersions.some((version) => typeof version !== "string" || !version.trim())
  ) {
    return null;
  }

  const expectedHorizons = [7, 30, 90];
  const orderedHorizons = [...scenario.horizons].sort((left, right) => left.days - right.days);
  if (orderedHorizons.some((horizon, index) =>
    horizon.days !== expectedHorizons[index] ||
    !validScenarioDemandHorizon(horizon, scenario.changePercent!)
  )) return null;

  const assumption = scenario.changePercent > 0 ? "+" + scenario.changePercent : String(scenario.changePercent);
  const stockImpactLeadTime = stockImpact?.status === "READY" ? stockImpact.leadTime : null;
  const validStockImpact = stockImpact?.status === "READY" && stockImpactLeadTime !== null &&
    validStockImpactForScenario(stockImpact, scenario);
  if (stockImpact?.status === "READY" && !validStockImpact) return null;
  const identity = [
    scenario.productRef,
    scenario.asOf,
    scenario.period.from,
    scenario.period.to,
    scenario.baselinePeriod.from,
    scenario.baselinePeriod.to,
    String(scenario.changePercent),
    scenario.formulaId,
    scenario.formulaVersion,
    [...scenario.evidenceIds].sort().join(","),
    [...scenario.metricKeys].sort().join(","),
    [...scenario.formulaVersions].sort().join(","),
    ...(validStockImpact ? [
      [...stockImpact.inventoryEvidenceIds].sort().join(","),
      stockImpact.inventoryFormulaId,
      stockImpact.inventoryFormulaVersion,
    ] : []),
  ].join("|");
  const candidateId = "demand.whatif:" + fingerprint64(identity);
  const inventorySummary = validStockImpact && stockImpactLeadTime
    ? " لقطة المخزون: ATP " + stockImpact.availableToPromise + " " + scenario.unitOfMeasure +
      "، ونقطة إعادة الطلب " + stockImpact.reorderPoint + " " + scenario.unitOfMeasure +
      "؛ المتبقي الافتراضي بعد 7/30/90 يوماً: " +
      [...stockImpact.horizons].sort((a, b) => a.days - b.days).map(item =>
        item.days + " يوم " + item.scenarioRemainingAtp + " (عجز محتمل " + item.scenarioPotentialShortfall + ")"
      ).join("، ") +
      "؛ والتقدير المحسوب لمهلة المورد باستخدام أفق توقع " + stockImpactLeadTime.sourceHorizonDays + " يوم، العجز المحتمل " +
      stockImpactLeadTime.scenarioPotentialShortfall + ". هذا إسقاط محافظ ATP ناقص الطلب؛ يستبعد الوارد لعدم ثبوت تواريخ الاستلام، وليس رصيداً مرحّلاً."
    : "";
  const evidenceIds = [...new Set([
    ...scenario.evidenceIds,
    ...(validStockImpact ? stockImpact.inventoryEvidenceIds : []),
  ])];
  const formulaVersions = [...new Set([
    scenario.formulaId + "@" + scenario.formulaVersion,
    ...scenario.formulaVersions,
    ...(validStockImpact ? [stockImpact.inventoryFormulaId + "@" + stockImpact.inventoryFormulaVersion] : []),
  ])];
  if (evidenceIds.length > 500 || formulaVersions.length > 50) return null;
  const what = boundedText("محاكاة تغير الطلب — " + scenario.productLabel + " (" + assumption + "%)", 500);
  const horizonSummary = orderedHorizons.map((horizon) =>
    horizon.days + " يوماً: " + horizon.baselineExpectedQuantity + " → " +
    horizon.scenarioExpectedQuantity + " " + scenario.unitOfMeasure +
    " (فرق " + (horizon.expectedDeltaQuantity > 0 ? "+" : "") + horizon.expectedDeltaQuantity + ")"
  ).join("؛ ");
  const why = boundedText(
    "افتراض إداري يدوي بتغير معدل الطلب بنسبة " + assumption + "%، مطبق على توقع موثق للمنتج " +
    scenario.productLabel + " للفترة " + scenario.period.from + " إلى " + scenario.period.to +
    ". نتائج الأساس مقابل السيناريو: " + horizonSummary + inventorySummary +
    ". هذه نتائج افتراضية وليست طلباً محققاً أو مبيعات أو كمية شحن أو رصيداً مرحلاً.",
    2000,
  );
  const soWhat = boundedText(
    validStockImpact && stockImpact.horizons.some(item => item.scenarioPotentialShortfall > 0)
      ? "تشير المحاكاة إلى عجز محتمل أمام ATP في واحد أو أكثر من الآفاق؛ يجب مراجعة الاستلامات والطلب الفعلي قبل أي قرار شراء."
      : "توضح المحاكاة حساسية كميات الطلب المفترضة على الآفاق الزمنية؛ ولا تثبت وحدها حاجة شراء أو ربحية أو توفر سيولة.",
    2000,
  );
  const whatNext = boundedText(
    "راجع الفرضية مع مسؤول المبيعات والمخزون، وسجّل مراجعة مستقلة للطلب الفعلي بعد اكتمال الأفق؛ لا تنفذ شراءً أو تغيير مخزون من هذه المحاكاة وحدها.",
    2000,
  );

  return {
    id: candidateId,
    ruleId: "demand.scenario.what-if",
    ruleVersion: "1.0.0",
    priority: "P3",
    priorityScore: 100,
    what,
    why,
    soWhat,
    impact: null,
    impactStatus: "WITHHELD",
    impactReason: "USER_SUPPLIED_DEMAND_SCENARIO_IS_NOT_VERIFIED_FINANCIAL_IMPACT",
    whatNext,
    proof: {
      evidenceIds,
      metricKeys: [...scenario.metricKeys],
      asOf: scenario.asOf,
      formulaVersions,
    },
    owner: "مدير المبيعات والمخزون",
    expectedOutcome: boundedText("نتيجة السيناريو المسجلة — " + horizonSummary + inventorySummary + ". المطلوب مراجعة الفرضية مقابل الطلب الفعلي والاستلامات قبل أي إجراء.", 2000),
    createdAt: scenario.asOf,
    expiresAt: null,
  };
}
