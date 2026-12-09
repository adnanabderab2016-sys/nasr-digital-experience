import {
  customerExternalStatementEntryTypeLabel,
  type CustomerExternalStatement,
} from "@/lib/customer-external-statement";

const PROVIDER_LABELS: Record<CustomerExternalStatement["source_mode"], string> = {
  ONYX: "Onyx Pro",
  MUTAKAMEL: "المتكامل",
};

function csvCell(value: string): string {
  const formulaCandidate = value.replace(/^[\s\u200B\uFEFF]+/u, "");
  const safeValue = /^[=+\-@\t\r]/u.test(formulaCandidate) ? "'" + value : value;
  return '"' + safeValue.replace(/"/g, '""') + '"';
}

/**
 * Exports one server-validated currency only. A separate file is required for
 * every currency so amounts and running balances can never be mixed.
 */
export function buildCustomerExternalStatementCurrencyCsv(
  statement: CustomerExternalStatement,
  currencyCode: string,
): string {
  if (!/^[A-Z]{3}$/.test(currencyCode)) {
    throw new Error("رمز العملة المطلوب تصديره غير صالح.");
  }

  const matches = statement.currencies.filter((currency) => currency.currency_code === currencyCode);
  if (matches.length !== 1) {
    throw new Error("لم يتم العثور على لقطة واحدة موثوقة لهذه العملة.");
  }

  const currency = matches[0];
  if (currency.entries.length > 500 || currency.entries.length > currency.entry_count ||
      currency.details_partial !== (currency.entry_count > currency.entries.length) ||
      (currency.details_partial && currency.entries.length !== 500)) {
    throw new Error("تفاصيل العملة غير مكتملة أو لا تطابق حدود لقطة المصدر.");
  }

  const detailsScope = currency.details_partial
    ? "أحدث 500 حركة فقط؛ الإجماليات والرصيد الختامي من كامل نطاق العملة"
    : "كامل تفاصيل الحركات المتاحة في لقطة العملة";
  const provider = PROVIDER_LABELS[statement.source_mode];

  const rows: string[][] = [[
    "نوع الصف",
    "مصدر الحساب",
    "وقت لقطة المصدر العام (UTC)",
    "وقت لقطة العملة (UTC)",
    "العملة",
    "مرجع الحركة",
    "تاريخ الحركة",
    "تاريخ الاستحقاق",
    "نوع الحركة",
    "رقم المستند المصدر",
    "البيان",
    "مدين",
    "دائن",
    "الرصيد الجاري",
    "إجمالي المدين للعملة",
    "إجمالي الدائن للعملة",
    "الرصيد الختامي للعملة",
    "إجمالي عدد الحركات",
    "عدد التفاصيل المصدرة",
    "نطاق التفاصيل",
  ]];

  rows.push([
    "ملخص العملة",
    provider,
    statement.source_as_of,
    currency.source_as_of,
    currency.currency_code,
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    "",
    currency.total_debit,
    currency.total_credit,
    currency.closing_balance,
    String(currency.entry_count),
    String(currency.entries.length),
    detailsScope,
  ]);

  for (const entry of currency.entries) {
    rows.push([
      "حركة",
      provider,
      statement.source_as_of,
      currency.source_as_of,
      currency.currency_code,
      entry.entry_reference,
      entry.entry_date,
      entry.due_date ?? "",
      customerExternalStatementEntryTypeLabel(entry.entry_type),
      entry.source_document_number ?? "",
      entry.description,
      entry.debit_amount,
      entry.credit_amount,
      entry.running_balance,
      "",
      "",
      "",
      "",
      "",
      detailsScope,
    ]);
  }

  return "\uFEFF" + rows.map((row) => row.map(csvCell).join(",")).join("\r\n") + "\r\n";
}
