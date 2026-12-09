import type { DailyDecisionActionEnvelope } from "./daily-decisions";
import type { DecisionOutcomeView } from "./decision-outcome-client";
import { serializeIntelligenceCsv, type IntelligenceCsvCell } from "./intelligence-csv";
import type { DecisionPriority } from "./types";

export type DailyDecisionActionPriority = "ALL" | DecisionPriority;
export type DailyDecisionActionDomain = "ALL" | "INVENTORY" | "CUSTOMER" | "CASHFLOW" | "OTHER";

export interface DailyDecisionActionQueueFilters {
  searchText: string;
  priority: DailyDecisionActionPriority;
  domain: DailyDecisionActionDomain;
  requestedPage: number;
  pageSize?: number;
  searchableMetadata?: ReadonlyMap<string, string>;
}

export interface DailyDecisionActionQueuePage<T> {
  items: DailyDecisionActionEnvelope<T>[];
  filteredItems: DailyDecisionActionEnvelope<T>[];
  page: number;
  pageCount: number;
  pageSize: number;
  totalCount: number;
  searchCount: number;
  firstItemNumber: number;
  lastItemNumber: number;
  countsByPriority: Record<DecisionPriority, number>;
}

/** Normalize Arabic text for merchant search without changing the source snapshot. */
export function normalizeDailyDecisionActionSearch(value: string): string {
  return value
    .normalize("NFKC")
    .replace(/[\u064B-\u065F\u0670\u0640]/g, "")
    .replace(/[أإآٱ]/g, "ا")
    .replace(/ى/g, "ي")
    .replace(/ة/g, "ه")
    .replace(/[\u0660-\u0669]/g, digit => String(digit.charCodeAt(0) - 0x0660))
    .toLocaleLowerCase()
    .trim()
    .replace(/\s+/g, " ");
}

function actionDomain(ruleId: string, candidateId: string): Exclude<DailyDecisionActionDomain, "ALL"> {
  const identity = (ruleId + " " + candidateId).toLocaleLowerCase();
  if (/inventory|stock|replenish/.test(identity)) return "INVENTORY";
  if (/customer|retention|quote/.test(identity)) return "CUSTOMER";
  if (/cashflow|receivable|liquidity|collection/.test(identity)) return "CASHFLOW";
  return "OTHER";
}

function searchableActionText(decision: DailyDecisionActionEnvelope<unknown>["decision"]): string {
  return normalizeDailyDecisionActionSearch([
    decision.id,
    decision.ruleId,
    decision.priority,
    decision.what,
    decision.why,
    decision.soWhat,
    decision.whatNext,
    decision.owner,
    decision.expectedOutcome,
    decision.proof.asOf,
    decision.impact?.currency ?? "",
    decision.impact?.unit ?? "",
    ...decision.proof.metricKeys,
    ...decision.proof.formulaVersions,
    ...decision.proof.evidenceIds,
  ].join(" "));
}

/** Search and page the complete loaded action population; filters never erase source records. */
export function filterAndPaginateDailyDecisionActions<T>(
  actions: readonly DailyDecisionActionEnvelope<T>[],
  filters: DailyDecisionActionQueueFilters,
): DailyDecisionActionQueuePage<T> {
  const query = normalizeDailyDecisionActionSearch(filters.searchText ?? "");
  const domain = filters.domain ?? "ALL";
  const searchMatches = actions.filter(({ decision }) => {
    const domainMatches = domain === "ALL" || actionDomain(decision.ruleId, decision.id) === domain;
    const searchableText = normalizeDailyDecisionActionSearch(
      searchableActionText(decision) + " " + (filters.searchableMetadata?.get(decision.id) ?? ""),
    );
    const queryMatches = !query || searchableText.includes(query);
    return domainMatches && queryMatches;
  });
  const countsByPriority: Record<DecisionPriority, number> = { P0: 0, P1: 0, P2: 0, P3: 0 };
  for (const action of searchMatches) countsByPriority[action.decision.priority] += 1;

  const filtered = filters.priority === "ALL"
    ? searchMatches
    : searchMatches.filter(action => action.decision.priority === filters.priority);
  const requestedSize = Number.isInteger(filters.pageSize) ? Number(filters.pageSize) : 10;
  const pageSize = Math.max(1, Math.min(50, requestedSize));
  const pageCount = Math.ceil(filtered.length / pageSize);
  const requestedPage = Number.isInteger(filters.requestedPage) ? filters.requestedPage : 0;
  const page = pageCount === 0 ? 0 : Math.max(0, Math.min(requestedPage, pageCount - 1));
  const start = page * pageSize;
  const items = filtered.slice(start, start + pageSize);

  return {
    items,
    filteredItems: filtered,
    page,
    pageCount,
    pageSize,
    totalCount: filtered.length,
    searchCount: searchMatches.length,
    firstItemNumber: filtered.length === 0 ? 0 : start + 1,
    lastItemNumber: start + items.length,
    countsByPriority,
  };
}


/** Export every loaded row matching the active queue filters, not only the visible page. */
export function buildDailyDecisionActionQueueCsv<T extends { candidateId: string }>(
  actions: readonly DailyDecisionActionEnvelope<T>[],
  savedOutcomes: ReadonlyMap<string, DecisionOutcomeView> = new Map(),
  sourceOmittedCount = 0,
  filters: Pick<DailyDecisionActionQueueFilters, "searchText" | "priority" | "domain"> & {
    lifecycle?: "ALL" | "UNSAVED" | DecisionOutcomeView["state"];
    loadedCount?: number;
  } = { searchText: "", priority: "ALL", domain: "ALL", lifecycle: "ALL" },
): string {
  const safeOmittedCount = Number.isSafeInteger(sourceOmittedCount) && sourceOmittedCount >= 0
    ? sourceOmittedCount : 0;
  const safeLoadedCount = Number.isSafeInteger(filters.loadedCount) && Number(filters.loadedCount) >= actions.length
    ? Number(filters.loadedCount) : actions.length;
  const stateLabel = (state: DecisionOutcomeView["state"] | "UNSAVED" | null): string => {
    if (state === null || state === "UNSAVED") return "غير محفوظ";
    const labels: Record<DecisionOutcomeView["state"], string> = {
      PROPOSED: "مقترح", IN_REVIEW: "قيد المراجعة", APPROVED: "معتمد",
      REJECTED: "مرفوض", DEFERRED: "مؤجل", ASSIGNED: "مسند",
      EXECUTING: "قيد التنفيذ", EXECUTED: "بانتظار القياس", MEASURED: "مقاس",
    };
    return labels[state];
  };
  const rows = actions.map(action => {
    const decision = action.decision;
    const outcome = savedOutcomes.get(action.payload.candidateId);
    return [
      decision.id, action.payload.candidateId, stateLabel(outcome?.state ?? null),
      outcome?.version ?? null, outcome?.updatedAt ?? "", outcome?.ownerLabel ?? "",
      decision.priority, decision.priorityScore, decision.ruleId, decision.ruleVersion,
      decision.what, decision.why, decision.soWhat, decision.whatNext,
      decision.impactStatus, decision.impact?.value ?? null, decision.impact?.unit ?? "",
      decision.impact?.currency ?? "", decision.impact?.formulaId ?? "",
      decision.impact?.formulaVersion ?? "", decision.impact?.sourceMetricIds.join(" | ") ?? "",
      decision.owner, decision.expectedOutcome, decision.createdAt, decision.expiresAt ?? "",
      decision.proof.asOf, decision.proof.evidenceIds.join(" | "),
      decision.proof.metricKeys.join(" | "), decision.proof.formulaVersions.join(" | "),
      outcome?.reason ?? "", outcome?.eventCount ?? null,
      outcome?.history.map(event => [
        event.type, event.at, event.actorRole, event.reason ?? "",
      ].join(" / ")).join(" | ") ?? "",
      outcome?.measuredOutcome?.metricKey ?? "",
      outcome?.measuredOutcome?.value ?? null,
      outcome?.measuredOutcome?.unit ?? "",
      outcome?.measuredOutcome?.currency ?? "",
      outcome?.measuredOutcome?.status ?? "",
      outcome?.measuredOutcome?.period?.from ?? "",
      outcome?.measuredOutcome?.period?.to ?? "",
      outcome?.measuredOutcome?.asOf ?? "",
      outcome?.measuredOutcome?.measuredAt ?? "",
      outcome?.measuredOutcome?.formulaId ?? "",
      outcome?.measuredOutcome?.formulaVersion ?? "",
      outcome?.measuredOutcome?.evidenceIds.join(" | ") ?? "",
    ] satisfies IntelligenceCsvCell[];
  });
  return serializeIntelligenceCsv([
    ["تقرير", "طابور إجراءات القرار اليومية"],
    ["عدد النتائج المصدرة بعد المرشحات", actions.length],
    ["عدد الإجراءات المحملة من المصادر", safeLoadedCount],
    ["إجراءات متابعة العملاء غير المحملة", safeOmittedCount],
    ["نص البحث", filters.searchText],
    ["الأولوية", filters.priority],
    ["المجال", filters.domain],
    ["حالة دورة القرار", filters.lifecycle ?? "ALL"],
    ["حدود التغطية", "الملف يضم الصفوف المحملة المطابقة فقط؛ لا يعني اكتمال المصدر عند وجود سجلات غير محملة."],
    ["حدود التنفيذ", "التصدير للمتابعة والتدقيق فقط؛ لا ينفذ أوامر أو يغير حالات القرارات."],
    [],
    [
      "معرف القرار", "معرف المرشح", "الحالة", "إصدار الحالة المحفوظة", "آخر تحديث محفوظ",
      "المسؤول المحفوظ", "الأولوية", "درجة الأولوية", "قاعدة القرار", "إصدار القاعدة",
      "الإجراء", "السبب", "الأهمية", "الخطوة التالية", "حالة الأثر", "قيمة الأثر",
      "وحدة الأثر", "عملة الأثر", "معادلة الأثر", "إصدار معادلة الأثر",
      "مؤشرات مصدر الأثر", "مالك الإجراء المقترح", "النتيجة المتوقعة", "وقت الإنشاء",
      "وقت الانتهاء", "وقت لقطة الدليل", "معرفات الأدلة", "مفاتيح المؤشرات",
      "إصدارات المعادلات", "سبب آخر تحديث محفوظ", "عدد أحداث دورة القرار", "ملخص سجل الأحداث",
      "مفتاح مؤشر القياس الفعلي", "قيمة القياس الفعلي", "وحدة القياس الفعلي", "عملة القياس الفعلي",
      "حالة إثبات القياس الفعلي", "فترة القياس من", "فترة القياس إلى", "وقت لقطة القياس",
      "وقت تسجيل القياس", "معادلة القياس", "إصدار معادلة القياس", "أدلة القياس الفعلي",
    ],
    ...rows,
  ]);
}
