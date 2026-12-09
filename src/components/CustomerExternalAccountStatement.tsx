import { useState } from "react";
import { Download } from "lucide-react";
import {
  customerExternalStatementEntryTypeLabel,
  formatCustomerExternalStatementAmount,
  type CustomerExternalStatement,
} from "@/lib/customer-external-statement";
import { buildCustomerExternalStatementCurrencyCsv } from "@/lib/customer-external-statement-export";

type Props = { statement: CustomerExternalStatement };

const providerLabels = { ONYX: "Onyx Pro", MUTAKAMEL: "المتكامل" } as const;

function formatSourceTimestampUtc(value: string): string {
  const timestamp = new Date(value);
  if (!Number.isFinite(timestamp.getTime())) return "وقت غير متاح";
  return new Intl.DateTimeFormat("ar-YE", {
    year: "numeric",
    month: "short",
    day: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    timeZone: "UTC",
  }).format(timestamp);
}

function documentReviewHref(
  entry: CustomerExternalStatement["currencies"][number]["entries"][number],
  currencyCode: string,
  sourceMode: CustomerExternalStatement["source_mode"],
  sourceAsOf: string,
): string {
  const params = new URLSearchParams({
    request: "document_review",
    document: entry.source_document_number?.trim() || entry.entry_reference,
    reference: entry.entry_reference,
    currency: currencyCode,
    type: entry.entry_type,
    source_mode: sourceMode,
    source_as_of: sourceAsOf,
  });
  return "/service-cases?" + params.toString();
}

export function CustomerExternalAccountStatement({ statement }: Props) {
  const [exportError, setExportError] = useState<string | null>(null);
  const totalEntries = statement.currencies.reduce((sum, currency) => sum + currency.entry_count, 0);

  function exportCurrency(currencyCode: string) {
    setExportError(null);
    try {
      const csv = buildCustomerExternalStatementCurrencyCsv(statement, currencyCode);
      const blob = new Blob([csv], { type: "text/csv;charset=utf-8;" });
      const url = window.URL.createObjectURL(blob);
      const anchor = document.createElement("a");
      anchor.href = url;
      anchor.download = [
        "aghbari-external-statement",
        statement.source_mode.toLowerCase(),
        currencyCode.toLowerCase(),
        statement.source_as_of.slice(0, 10),
      ].join("-") + ".csv";
      anchor.style.display = "none";
      document.body.appendChild(anchor);
      anchor.click();
      anchor.remove();
      window.setTimeout(() => window.URL.revokeObjectURL(url), 0);
    } catch (cause) {
      setExportError(cause instanceof Error ? cause.message : "تعذر تصدير كشف هذه العملة.");
    }
  }

  return (
    <section className="customer-external-account-statement" dir="rtl" aria-labelledby="external-account-statement-heading" style={{ display: "grid", gap: 14 }}>
      <header className="panel">
<h2 id="external-account-statement-heading" style={{ margin: 0 }}>
          كشف الحساب الخارجي — {providerLabels[statement.source_mode]}
        </h2>
        <p role="note" style={{ marginBottom: 0 }}>
          هذا كشف مستقل من المصدر المعتمد. العملات منفصلة ولا تُجمع مع دفتر متجر الأغبري أو مع بعضها.
          تاريخ لقطة المصدر (UTC): <time dateTime={statement.source_as_of}>{formatSourceTimestampUtc(statement.source_as_of)}</time>.
          {" "}عدد الحركات في جميع العملات: {totalEntries.toLocaleString("ar-YE")}.
        </p>
      </header>

      {statement.currencies.map((currency) => (
        <section key={currency.currency_code} className="panel" aria-labelledby={"external-statement-" + currency.currency_code}>
          <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 12, flexWrap: "wrap" }}>
            <h3 id={"external-statement-" + currency.currency_code} style={{ margin: 0 }}>
              كشف {currency.currency_code}
            </h3>
            <div style={{ display: "flex", alignItems: "center", gap: 10, flexWrap: "wrap" }}>
              <small>وقت لقطة بيانات العملة (UTC): <time dateTime={currency.source_as_of}>{formatSourceTimestampUtc(currency.source_as_of)}</time></small>
              <button
                type="button"
                className="btn secondary no-print"
                aria-label={"تصدير كشف " + currency.currency_code + " CSV"}
                onClick={() => exportCurrency(currency.currency_code)}
              >
                <Download size={15} /> تصدير CSV
              </button>
            </div>
          </div>
          {exportError ? <p className="no-print" role="alert">{exportError}</p> : null}
          <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit,minmax(165px,1fr))", gap: 10, marginTop: 12 }}>
            <article className="report-metric">
              <span>إجمالي المدين</span>
              <strong>{formatCustomerExternalStatementAmount(currency.total_debit, currency.currency_code)}</strong>
            </article>
            <article className="report-metric">
              <span>إجمالي الدائن</span>
              <strong>{formatCustomerExternalStatementAmount(currency.total_credit, currency.currency_code)}</strong>
            </article>
            <article className="report-metric">
              <span>الرصيد الختامي</span>
              <strong>{formatCustomerExternalStatementAmount(currency.closing_balance, currency.currency_code)}</strong>
            </article>
            <article className="report-metric">
              <span>عدد الحركات</span>
              <strong>{currency.entry_count.toLocaleString("ar-YE")}</strong>
            </article>
          </div>
          {currency.details_partial && (
            <p role="status" style={{ color: "#9b4e22", margin: "12px 0" }}>
              يعرض الجدول أحدث 500 حركة فقط؛ الإجماليات والرصيد الختامي أعلاه من كامل نطاق العملة.
            </p>
          )}
          <div className="customer-external-statement-table-wrap" style={{ overflowX: "auto", marginTop: 12 }}>
            <table style={{ width: "100%", borderCollapse: "collapse", minWidth: 850 }}>
              <thead>
                <tr style={{ textAlign: "right", background: "#f4f8f9" }}>
                  <th style={{ padding: 10 }}>التاريخ</th>
                  <th>مرجع الحركة</th>
                  <th>المستند</th>
                  <th>النوع</th>
                  <th>الاستحقاق</th>
                  <th>مدين</th>
                  <th>دائن</th>
                  <th>الرصيد الجاري</th>
                  <th>البيان</th>
                </tr>
              </thead>
              <tbody>
                {currency.entries.map((entry, index) => (
                  <tr key={entry.entry_reference + ":" + index} style={{ borderTop: "1px solid #edf2f3" }}>
                    <td style={{ padding: 10, whiteSpace: "nowrap" }}>{entry.entry_date}</td>
                    <td><strong>{entry.entry_reference}</strong></td>
                    <td>
                      <div style={{ display: "grid", justifyItems: "start", gap: 5 }}>
                        <span>{entry.source_document_number ?? "—"}</span>
                        <a
                          className="btn secondary customer-external-statement-document-action no-print"
                          href={documentReviewHref(entry, currency.currency_code, statement.source_mode, statement.source_as_of)}
                          aria-label={"طلب مراجعة الحركة " + (entry.source_document_number ?? entry.entry_reference)}
                          style={{ textDecoration: "none", fontSize: 12, padding: "4px 8px" }}
                        >
                          طلب مراجعة الحركة
                        </a>
                      </div>
                    </td>
                    <td>{customerExternalStatementEntryTypeLabel(entry.entry_type)}</td>
                    <td>{entry.due_date ?? "—"}</td>
                    <td>{formatCustomerExternalStatementAmount(entry.debit_amount, currency.currency_code)}</td>
                    <td>{formatCustomerExternalStatementAmount(entry.credit_amount, currency.currency_code)}</td>
                    <td><strong>{formatCustomerExternalStatementAmount(entry.running_balance, currency.currency_code)}</strong></td>
                    <td style={{ minWidth: 180 }}>{entry.description || "—"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
            {currency.entries.length === 0 && <p role="status">لا توجد حركات معتمدة لهذه العملة في اللقطة الحالية.</p>}
          </div>
        </section>
      ))}
    </section>
  );
}


type ExternalFinanceView = "invoices" | "payments";

export function CustomerExternalFinanceEntries({
  statement,
  view,
}: {
  statement: CustomerExternalStatement;
  view: ExternalFinanceView;
}) {
  const allowedTypes = view === "invoices"
    ? new Set(["invoice", "debit_note", "credit_note"])
    : new Set(["payment"]);
  const currencies = statement.currencies
    .map((currency) => ({
      ...currency,
      visibleEntries: currency.entries.filter((entry) => allowedTypes.has(entry.entry_type)),
    }))
    .filter((currency) => currency.visibleEntries.length > 0);
  const visibleCount = currencies.reduce((sum, currency) => sum + currency.visibleEntries.length, 0);
  const hasPartialDetailsWithoutMatchingRows = statement.currencies.some(
    (currency) => currency.details_partial &&
      !currency.entries.some((entry) => allowedTypes.has(entry.entry_type)),
  );
  const title = view === "invoices" ? "مستندات وفواتير الحساب" : "حركات السداد";
  const headingId = view === "invoices" ? "external-customer-invoices-heading" : "external-customer-payments-heading";

  return (
    <section className="customer-external-finance-entries" dir="rtl" aria-labelledby={headingId} style={{ display: "grid", gap: 14 }}>
      <header className="panel">
        <h2 id={headingId} style={{ margin: 0 }}>{title} — {providerLabels[statement.source_mode]}</h2>
        <p role="note" style={{ marginBottom: 0 }}>
          هذه قيود قراءة فقط من كشف الحساب الخارجي المعتمد، وليست ملفات PDF الأصلية للمستندات أو إيصالات ERP.
          لا نستخدم دفتر متجر الأغبري بديلًا، ولا نجمع العملات.
          تاريخ لقطة المصدر: {new Date(statement.source_as_of).toLocaleString("ar-YE", { timeZone: "UTC" })}.
          {" "}الحركات المعروضة: {visibleCount.toLocaleString("ar-YE")}.
        </p>
      </header>
      {currencies.map((currency) => (
        <section key={currency.currency_code} className="panel" aria-labelledby={"external-finance-" + view + "-" + currency.currency_code}>
          <div style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 12, flexWrap: "wrap" }}>
            <h3 id={"external-finance-" + view + "-" + currency.currency_code} style={{ margin: 0 }}>
              {title} بعملة {currency.currency_code}
            </h3>
            <small>وقت لقطة بيانات العملة: {new Date(currency.source_as_of).toLocaleString("ar-YE", { timeZone: "UTC" })}</small>
          </div>
          {currency.details_partial && (
            <p role="status" style={{ color: "#9b4e22", margin: "10px 0" }}>
              التفاصيل محدودة بأحدث 500 حركة لهذه العملة؛ لا تمثل القائمة كامل السجل.
            </p>
          )}
          <div style={{ overflowX: "auto", marginTop: 10 }}>
            <table style={{ width: "100%", borderCollapse: "collapse", minWidth: 880 }}>
              <thead>
                <tr style={{ textAlign: "right", background: "#f4f8f9" }}>
                  <th style={{ padding: 10 }}>التاريخ</th>
                  <th>مرجع الحركة</th>
                  <th>المستند المصدر</th>
                  <th>النوع</th>
                  <th>الاستحقاق</th>
                  <th>مدين</th>
                  <th>دائن</th>
                  <th>الرصيد الجاري</th>
                  <th>البيان</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                {currency.visibleEntries.map((entry, index) => (
                  <tr key={entry.entry_reference + ":" + index} style={{ borderTop: "1px solid #edf2f3" }}>
                    <td style={{ padding: 10, whiteSpace: "nowrap" }}>{entry.entry_date}</td>
                    <td><strong>{entry.entry_reference}</strong></td>
                    <td>{entry.source_document_number ?? "—"}</td>
                    <td>{customerExternalStatementEntryTypeLabel(entry.entry_type)}</td>
                    <td>{entry.due_date ?? "—"}</td>
                    <td>{formatCustomerExternalStatementAmount(entry.debit_amount, currency.currency_code)}</td>
                    <td>{formatCustomerExternalStatementAmount(entry.credit_amount, currency.currency_code)}</td>
                    <td><strong>{formatCustomerExternalStatementAmount(entry.running_balance, currency.currency_code)}</strong></td>
                    <td style={{ minWidth: 160 }}>{entry.description || "—"}</td>
                    <td className="no-print">
                      <a
                        href={documentReviewHref(entry, currency.currency_code, statement.source_mode, statement.source_as_of)}
                        aria-label={"طلب مراجعة المستند " + (entry.source_document_number ?? entry.entry_reference)}
                      >
                        طلب مراجعة
                      </a>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      ))}
      {visibleCount === 0 && (
        <p className="panel" role="status">
          {hasPartialDetailsWithoutMatchingRows
            ? `لم تظهر ${view === "invoices" ? "فواتير أو إشعارات" : "حركات سداد"} من هذا النوع ضمن أحدث 500 حركة معروضة. قد توجد حركات أقدم خارج نطاق التفاصيل الحالية؛ لا يمكن الجزم بعدم وجودها.`
            : `لا توجد ${view === "invoices" ? "فواتير أو إشعارات" : "حركات سداد"} من هذا النوع في لقطة ERP الحالية.`}
        </p>
      )}
      <p className="report-note">
        لإعادة طباعة النسخة الرسمية من Onyx Pro أو المتكامل، اطلب مراجعة المستند من السجل أعلاه؛ لا ينشئ هذا العرض مستندًا بديلًا.
      </p>
    </section>
  );
}
