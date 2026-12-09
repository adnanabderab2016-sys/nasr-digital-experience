import { useCallback, useEffect, useState } from "react";
import { Link } from "@tanstack/react-router";
import { Login } from "@/components/Login";
import { CustomerFinancialSourceNotice } from "@/components/CustomerFinancialSourceNotice";
import { fetchMyCustomerAccountProfile, type CustomerAccountProfile } from "@/lib/customer-account-profile";
import {
  canReadCustomerAppLedger,
  fetchMyCustomerFinancialSource,
  revalidateMyCustomerFinancialSourceSnapshot,
  type CustomerFinancialSource,
} from "@/lib/customer-financial-source";
import {
  customerExternalStatementEntryTypeLabel,
  formatCustomerExternalStatementAmount,
  parseCustomerExternalStatement,
  type CustomerExternalStatement,
} from "@/lib/customer-external-statement";
import { useAuth } from "@/lib/auth";
import { supabase } from "@/lib/supabase";
import { summarizeAccount, type InvoiceAmount, type PaymentAmount } from "@/lib/commerce-utils";

type CustomerAppFinanceCurrencySummary = {
  currency: string;
  invoiced: number;
  paid: number;
  outstanding: number;
};

function formatAppFinanceMoney(value: number, currency: string): string {
  return `${new Intl.NumberFormat("ar-YE", { maximumFractionDigits: 2 }).format(value)} ${currency}`;
}

function dateTime(value: string): string {
  const date = new Date(value);
  return Number.isFinite(date.getTime())
    ? new Intl.DateTimeFormat("ar-YE", { dateStyle: "medium", timeStyle: "short", timeZone: "UTC" }).format(date)
    : "وقت غير متاح";
}
function dateOnly(value: string): string {
  const date = new Date(value + "T00:00:00Z");
  return Number.isFinite(date.getTime())
    ? new Intl.DateTimeFormat("ar-YE", { dateStyle: "medium", timeZone: "UTC" }).format(date)
    : value;
}

function ExternalStatementOverview({ statement }: { statement: CustomerExternalStatement }) {
  const provider = statement.source_mode === "ONYX" ? "Onyx Pro" : "المتكامل";
  const totalEntries = statement.currencies.reduce((sum, currency) => sum + currency.entry_count, 0);
  return (
    <section className="panel" dir="rtl" aria-labelledby="finance-external-statement-heading" style={{ display: "grid", gap: 16 }}>
      <header>
        <h2 id="finance-external-statement-heading" style={{ margin: "0 0 6px" }}>كشف الحساب المعتمد — {provider}</h2>
        <p style={{ margin: 0, color: "var(--muted-foreground, #64748b)", lineHeight: 1.8 }}>
          لقطة المصدر: <time dateTime={statement.source_as_of}>{dateTime(statement.source_as_of)}</time>
          {" · "}عدد الحركات: {totalEntries.toLocaleString("ar-YE")}
          {" · "}كل عملة مستقلة ولا تُجمع مع دفتر متجر الأغبري أو العملات الأخرى.
        </p>
      </header>
      {statement.currencies.map((currency) => (
        <section key={currency.currency_code} aria-labelledby={"finance-currency-" + currency.currency_code}
          style={{ border: "1px solid var(--border, #d8e1e8)", borderRadius: 12, padding: 14, display: "grid", gap: 12 }}>
          <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 10, flexWrap: "wrap" }}>
            <h3 id={"finance-currency-" + currency.currency_code} style={{ margin: 0 }}>حساب {currency.currency_code}</h3>
            <small>آخر تحديث للعملة: {dateTime(currency.source_as_of)}</small>
          </div>
          <div style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(145px, 1fr))", gap: 10 }}>
            {[
              ["إجمالي المدين", currency.total_debit],
              ["إجمالي الدائن", currency.total_credit],
              ["الرصيد الختامي", currency.closing_balance],
            ].map(([label, value]) => (
              <div key={label} style={{ background: "var(--muted, #f4f7f8)", borderRadius: 9, padding: 12 }}>
                <small>{label}</small>
                <strong style={{ display: "block", marginTop: 5, direction: "ltr", textAlign: "right" }}>
                  {formatCustomerExternalStatementAmount(value, currency.currency_code)}
                </strong>
              </div>
            ))}
          </div>
          <div style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
            <h4 style={{ margin: 0 }}>أحدث الحركات</h4>
            <small>{currency.entry_count.toLocaleString("ar-YE")} حركة في المصدر</small>
          </div>
          {currency.entries.length === 0 ? <p style={{ margin: 0 }}>لا توجد حركات تفصيلية في هذه اللقطة.</p> : (
            <div style={{ overflowX: "auto" }}>
              <table aria-label={"أحدث حركات حساب " + currency.currency_code}
                style={{ width: "100%", minWidth: 680, borderCollapse: "collapse", fontSize: 13 }}>
                <thead><tr>
                  {["التاريخ", "المرجع", "النوع", "مدين", "دائن", "الرصيد الجاري"].map((label) =>
                    <th key={label} scope="col" style={{ padding: "9px 8px", textAlign: "right", borderBottom: "1px solid var(--border, #d8e1e8)" }}>{label}</th>)}
                </tr></thead>
                <tbody>
                  {currency.entries.slice(0, 8).map((entry, index) => (
                    <tr key={entry.entry_reference + ":" + index}>
                      <td style={{ padding: "9px 8px", whiteSpace: "nowrap" }}><time dateTime={entry.entry_date}>{dateOnly(entry.entry_date)}</time></td>
                      <td style={{ padding: "9px 8px", direction: "ltr", textAlign: "right" }}>{entry.source_document_number || entry.entry_reference}</td>
                      <td style={{ padding: "9px 8px" }}>
                        <div>{customerExternalStatementEntryTypeLabel(entry.entry_type)}</div>
                        {entry.description ? <small style={{ display: "block", color: "var(--muted-foreground, #64748b)", marginTop: 3 }}>{entry.description}</small> : null}
                      </td>
                      <td style={{ padding: "9px 8px", direction: "ltr", textAlign: "right", whiteSpace: "nowrap" }}>{formatCustomerExternalStatementAmount(entry.debit_amount, currency.currency_code)}</td>
                      <td style={{ padding: "9px 8px", direction: "ltr", textAlign: "right", whiteSpace: "nowrap" }}>{formatCustomerExternalStatementAmount(entry.credit_amount, currency.currency_code)}</td>
                      <td style={{ padding: "9px 8px", direction: "ltr", textAlign: "right", whiteSpace: "nowrap" }}>{formatCustomerExternalStatementAmount(entry.running_balance, currency.currency_code)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
          {currency.details_partial ? (
            <p role="note" style={{ margin: 0, color: "var(--muted-foreground, #64748b)" }}>
              تُعرض أحدث 8 حركات من أصل {currency.entry_count.toLocaleString("ar-YE")}؛ الإجماليات والرصيد الختامي تشمل كامل نطاق العملة.
            </p>
          ) : null}
        </section>
      ))}
    </section>
  );
}

const actionStyle = {
  display: "inline-flex",
  alignItems: "center",
  justifyContent: "center",
  padding: "10px 14px",
  border: "1px solid var(--border, #d8e1e8)",
  borderRadius: 10,
  color: "var(--foreground, #17242a)",
  textDecoration: "none",
  fontWeight: 700,
  fontSize: 13,
  background: "var(--card, #fff)",
} as const;

function CustomerFinanceLinks({ sourceMode }: { sourceMode: CustomerFinancialSource["source_mode"] }) {
  const links = sourceMode === "APP_ONLY"
    ? [
        { to: "/statement" as const, label: "كشف الحساب" },
        { to: "/invoices" as const, label: "فواتيري" },
        { to: "/payments" as const, label: "دفعاتي" },
        { to: "/orders" as const, label: "طلباتي" },
        { to: "/quotes" as const, label: "عروض الأسعار" },
        { to: "/reorder" as const, label: "إعادة الطلب" },
        { to: "/addresses" as const, label: "عناوين التوصيل" },
        { to: "/service-cases" as const, label: "خدمة العملاء" },
        { to: "/assistant" as const, label: "المساعد الذكي" },
      ]
    : [
        { to: "/orders" as const, label: "طلباتي" },
        { to: "/quotes" as const, label: "عروض الأسعار" },
        { to: "/reorder" as const, label: "إعادة الطلب" },
        { to: "/addresses" as const, label: "عناوين التوصيل" },
        { to: "/service-cases" as const, label: "خدمة العملاء" },
        { to: "/assistant" as const, label: "المساعد الذكي" },
      ];
  return <nav aria-label="خدمات الحساب المالي" style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
    {links.map((item) => <Link key={item.to} to={item.to} style={actionStyle}>{item.label}</Link>)}
  </nav>;
}

export function CustomerFinanceCenterPage() {
  const { user, ready, sessionRevision = 0 } = useAuth();
  const [profile, setProfile] = useState<CustomerAccountProfile | null>(null);
  const [source, setSource] = useState<CustomerFinancialSource | null>(null);
  const [externalStatement, setExternalStatement] = useState<CustomerExternalStatement | null>(null);
  const [appSummary, setAppSummary] = useState<CustomerAppFinanceCurrencySummary[] | null>(null);
  const [appSummaryError, setAppSummaryError] = useState("");
  const [sourceError, setSourceError] = useState("");
  const [statementError, setStatementError] = useState("");
  const [loading, setLoading] = useState(true);

  const load = useCallback(async () => {
    setLoading(true);
    setSourceError("");
    setStatementError("");
    setProfile(null);
    setSource(null);
    setExternalStatement(null);
    setAppSummary(null);
    setAppSummaryError("");
    try {
      const [accountProfile, sourceSnapshot] = await Promise.all([
        fetchMyCustomerAccountProfile().catch(() => null),
        fetchMyCustomerFinancialSource(),
      ]);
      setProfile(accountProfile);
      setSource(sourceSnapshot);
      if (sourceSnapshot.source_status !== "active") return;
      if (sourceSnapshot.source_mode === "APP_ONLY") {
        if (!canReadCustomerAppLedger(sourceSnapshot)) throw new Error("لم يؤكد الخادم صلاحية قراءة دفتر التطبيق؛ أوقفنا عرض الروابط المالية.");
        try {
          const response = await supabase.rpc("get_customer_account_statement");
          if (response.error || !response.data || typeof response.data !== "object" || Array.isArray(response.data)) {
            throw new Error("تعذر تحميل ملخص سجلات التطبيق؛ كشف الحساب التفصيلي متاح من روابط الحساب.");
          }
          const payload = response.data as Record<string, unknown>;
          if (payload.source_mode !== "APP_ONLY" || !Array.isArray(payload.invoices) ||
              payload.invoices.length > 200 || !Array.isArray(payload.payments) || payload.payments.length > 500) {
            throw new Error("بيانات ملخص التطبيق غير متوافقة مع مصدر الحساب أو تجاوزت حدود القراءة.");
          }
          const totals = summarizeAccount(payload.invoices as InvoiceAmount[], payload.payments as PaymentAmount[]);
          if (!totals.valid) {
            setAppSummaryError("تعذر احتساب الأرصدة بدقة بسبب قيمة مالية غير صالحة؛ لم نعرض أرقامًا تقديرية.");
            return;
          }
          let verification;
          try {
            verification = await revalidateMyCustomerFinancialSourceSnapshot(sourceSnapshot);
          } catch {
            setSource(null);
            setSourceError("تعذر إعادة التحقق من مصدر الحساب بعد قراءة الملخص؛ أوقفنا عرض الأرقام والروابط المالية.");
            return;
          }
          if (!verification.unchanged) {
            setSource(null);
            setSourceError("تغير مصدر الحساب أثناء قراءة الملخص؛ لم نعرض أرقام الدفتر السابق. حدّث المركز المالي للتحقق من المصدر الجديد.");
            return;
          }
          setAppSummary(totals.currencies.map(({ currency, invoiced, paid, outstanding }) => ({
            currency, invoiced, paid, outstanding,
          })));
        } catch (cause) {
          setAppSummaryError(cause instanceof Error ? cause.message : "تعذر تحميل ملخص سجلات التطبيق.");
        }
        return;
      }
      if (sourceSnapshot.is_stale || !sourceSnapshot.source_as_of) return;

      try {
        const response = await supabase.rpc("get_customer_account_statement");
        if (response.error) throw new Error("تعذرت قراءة كشف الحساب من المصدر المحاسبي المعتمد.");
        const payload = response.data as unknown;
        if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
          throw new Error("أعاد الخادم بنية غير صالحة لكشف الحساب الخارجي.");
        }
        const row = payload as Record<string, unknown>;
        if (row.source_mode !== sourceSnapshot.source_mode) {
          throw new Error("اختلف مصدر كشف الحساب عن مصدر الحساب المعتمد؛ أوقفنا عرض النتيجة.");
        }
        const parsedStatement = parseCustomerExternalStatement(
          row.external_statement,
          sourceSnapshot.source_mode,
          sourceSnapshot.source_as_of,
        );
        const verification = await revalidateMyCustomerFinancialSourceSnapshot(sourceSnapshot);
        if (!verification.unchanged) {
          throw new Error("تغير مصدر الحساب أو توقيت مزامنته أثناء القراءة؛ لم نعرض الكشف ولم نرجع إلى دفتر التطبيق. حدّث المركز المالي للتحقق من المصدر الجديد.");
        }
        setExternalStatement(parsedStatement);
      } catch (cause) {
        setStatementError(cause instanceof Error ? cause.message : "تعذرت قراءة كشف الحساب من المصدر المعتمد.");
      }
    } catch (cause) {
      setSourceError(cause instanceof Error ? cause.message : "تعذر التحقق من ملف العميل ومصدر حسابه المالي.");
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    if (!ready || !user || user.isStaff || !user.roles.includes("customer")) return;
    void load();
  }, [ready, user?.id, user?.profileId, user?.isStaff, user?.roles, sessionRevision, load]);

  if (!ready) return <main className="storefront" dir="rtl" role="status">جارٍ التحقق من حساب العميل...</main>;
  if (!user) return <Login />;
  if (user.isStaff || !user.roles.includes("customer")) {
    return <main className="storefront" dir="rtl" style={{ maxWidth: 900, margin: "0 auto", padding: 20 }}>
      <div role="alert" className="panel">المركز المالي مخصص لحسابات العملاء فقط. لا يمكن لهذه الجلسة عرض بيانات العميل.</div>
    </main>;
  }

  const businessName = profile?.business_name || user.name || "حساب العميل";
  const canNavigateToFinancialDocs = source && source.source_status === "active" &&
    (source.source_mode === "APP_ONLY" ? canReadCustomerAppLedger(source) : !source.is_stale && Boolean(externalStatement));
  return (
    <main className="storefront" dir="rtl" style={{ maxWidth: 1120, margin: "0 auto", padding: "24px 16px 56px", display: "grid", gap: 16 }}>
      <header className="panel" style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 14, flexWrap: "wrap" }}>
        <div>
          <p style={{ color: "var(--muted-foreground, #64748b)", margin: "0 0 4px", fontSize: 13 }}>مساحة حساب العميل</p>
          <h1 style={{ margin: 0, fontSize: 26 }}>المركز المالي</h1>
          <p style={{ margin: "6px 0 0", color: "var(--muted-foreground, #64748b)" }}>
            {businessName}{profile?.customer_code ? " · " + profile.customer_code : ""}
          </p>
        </div>
        <button type="button" onClick={() => { void load(); }} disabled={loading} className="btn secondary" aria-label="تحديث المركز المالي">
          {loading ? "جار التحديث..." : "تحديث البيانات"}
        </button>
      </header>

      <CustomerFinancialSourceNotice source={source} loading={loading && !source} error={sourceError} />

      {profile && profile.status !== "approved" ? (
        <section className="panel" role="alert">حالة الحساب التجاري: {profile.status}. لن نعرض كشوفًا أو حركات مالية قبل اعتماد حساب العميل.</section>
      ) : null}

      {source?.source_mode === "APP_ONLY" && canReadCustomerAppLedger(source) ? (
        <section className="panel" style={{ display: "grid", gap: 14 }}>
          <header>
            <h2 style={{ margin: "0 0 6px", fontSize: 19 }}>ملخص سجلات التطبيق</h2>
            <p style={{ margin: 0, color: "var(--muted-foreground, #64748b)", lineHeight: 1.8 }}>
              هذه الأرقام تخص الفواتير والدفعات المؤكدة في دفتر متجر الأغبري فقط: {businessName}
              {profile?.customer_code ? " (" + profile.customer_code + ")" : ""}. لا تشمل رصيدًا افتتاحيًا أو مديونية خارجية.
            </p>
          </header>
          {appSummaryError ? <p role="alert" style={{ margin: 0, color: "#9b4e22" }}>{appSummaryError}</p> :
            appSummary === null ? <p role="status" style={{ margin: 0 }}>جارٍ تحميل ملخص الحساب...</p> :
            appSummary.length === 0 ? <p style={{ margin: 0, color: "var(--muted-foreground, #64748b)" }}>لا توجد فواتير أو دفعات مسجلة لحسابك في التطبيق بعد.</p> :
            <div style={{ display: "grid", gap: 12 }}>
              {appSummary.map((item) => (
                <section key={item.currency} aria-label={"ملخص عملة " + item.currency}
                  style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(160px, 1fr))", gap: 10 }}>
                  {([
                    ["إجمالي الفواتير", item.invoiced],
                    ["المدفوعات المؤكدة", item.paid],
                    ["المتبقي المستحق", item.outstanding],
                  ] as const).map(([label, value]) => (
                    <article key={label} style={{ border: "1px solid var(--border, #d8e1e8)", borderRadius: 10, padding: 12 }}>
                      <small style={{ color: "var(--muted-foreground, #64748b)" }}>{label} · {item.currency}</small>
                      <strong style={{ display: "block", fontSize: 21, marginTop: 7, direction: "ltr", textAlign: "right" }}>
                        {formatAppFinanceMoney(value, item.currency)}
                      </strong>
                    </article>
                  ))}
                </section>
              ))}
            </div>
          }
          <p style={{ margin: 0, color: "var(--muted-foreground, #64748b)", fontSize: 12 }}>
            كشف الحساب التفصيلي ومستندات الفواتير والدفعات متاحة من روابط الحساب بعد التحقق من المصدر.
          </p>
        </section>
      ) : null}

      {source && source.source_mode !== "APP_ONLY" && source.source_status === "active" && !source.is_stale && source.source_as_of ? (
        externalStatement ? <ExternalStatementOverview statement={externalStatement} /> :
          statementError ? <section className="panel" role="alert" style={{ borderColor: "#d97757" }}>
            <strong>تعذر عرض كشف المصدر الخارجي.</strong><p style={{ marginBottom: 0 }}>{statementError}</p>
          </section> :
          loading ? <section className="panel" role="status">جارٍ تحميل كشف الحساب من المصدر المعتمد والتحقق من نسخته...</section> : null
      ) : null}

      {canNavigateToFinancialDocs ? <CustomerFinanceLinks sourceMode={source!.source_mode} /> :
        source?.source_mode !== "APP_ONLY" && source?.source_status === "active" && !source?.is_stale
          ? <CustomerFinanceLinks sourceMode={source.source_mode} /> : null}
    </main>
  );
}
