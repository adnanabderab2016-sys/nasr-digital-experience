import { useCallback, useEffect, useRef, useState, type ReactNode } from "react";
import { Link } from "@tanstack/react-router";
import { Login } from "@/components/Login";
import { CustomerFinancialSourceNotice } from "@/components/CustomerFinancialSourceNotice";
import {
  canReadCustomerAppLedger,
  fetchMyCustomerFinancialSource,
  type CustomerFinancialSource,
} from "@/lib/customer-financial-source";
import { useAuth } from "@/lib/auth";

type GateState =
  | { kind: "checking"; source: null; error: "" }
  | { kind: "ready"; source: CustomerFinancialSource; error: "" }
  | { kind: "error"; source: null; error: string };

export function CustomerAppLedgerGate({ children }: { children: ReactNode }) {
  const { user, ready, sessionRevision = 0 } = useAuth();
  const [state, setState] = useState<GateState>({ kind: "checking", source: null, error: "" });
  const requestSequence = useRef(0);

  const checkSource = useCallback(async () => {
    const requestId = ++requestSequence.current;
    setState({ kind: "checking", source: null, error: "" });
    try {
      const source = await fetchMyCustomerFinancialSource();
      if (requestId !== requestSequence.current) return;
      setState({ kind: "ready", source, error: "" });
    } catch (cause) {
      if (requestId !== requestSequence.current) return;
      setState({
        kind: "error",
        source: null,
        error: cause instanceof Error
          ? cause.message
          : "تعذر التحقق من مصدر الحساب المالي؛ أوقفنا عرض مستندات دفتر التطبيق.",
      });
    }
  }, []);

  useEffect(() => {
    if (!ready || !user || user.isStaff || !user.roles.includes("customer")) return;
    void checkSource();
    let lastForegroundRefreshAt = Date.now();
    const refreshOnForeground = () => {
      if (document.visibilityState !== "visible") return;
      const now = Date.now();
      if (now - lastForegroundRefreshAt < 30_000) return;
      lastForegroundRefreshAt = now;
      void checkSource();
    };
    window.addEventListener("focus", refreshOnForeground);
    document.addEventListener("visibilitychange", refreshOnForeground);
    return () => {
      requestSequence.current += 1;
      window.removeEventListener("focus", refreshOnForeground);
      document.removeEventListener("visibilitychange", refreshOnForeground);
    };
  }, [ready, user?.id, user?.profileId, user?.isStaff, user?.roles, sessionRevision, checkSource]);

  if (!ready) {
    return <main className="storefront" dir="rtl" role="status">جارٍ التحقق من مصدر الحساب المالي...</main>;
  }
  if (!user) return <Login />;
  if (user.isStaff || !user.roles.includes("customer")) {
    return <main className="storefront" dir="rtl"><p role="alert">هذه المستندات مخصصة لحساب العميل.</p></main>;
  }
  if (state.kind === "ready" && canReadCustomerAppLedger(state.source)) return <>{children}</>;

  const loading = state.kind === "checking";
  const source = state.kind === "ready" ? state.source : null;
  const error = state.kind === "error" ? state.error : "";
  return (
    <main className="storefront" dir="rtl" style={{ maxWidth: 1000, margin: "0 auto", padding: "24px 16px 56px" }}>
      <section className="panel" style={{ display: "grid", gap: 12 }}>
        <h1 style={{ margin: 0, fontSize: 23 }}>مستندات الحساب المالي</h1>
        <CustomerFinancialSourceNotice source={source} loading={loading} error={error} />
        {state.kind === "ready" && state.source.source_mode !== "APP_ONLY" ? (
          <p style={{ margin: 0, lineHeight: 1.8 }}>
            لا نعرض فواتير أو دفعات دفتر التطبيق لهذا الحساب. افتح المركز المالي لمراجعة كشف المصدر المحدد دون خلطه بدفتر المتجر.
          </p>
        ) : null}
        <div style={{ display: "flex", gap: 8, flexWrap: "wrap" }}>
          <Link to="/finance" className="btn primary">فتح المركز المالي</Link>
          <button type="button" className="btn secondary" onClick={() => { void checkSource(); }} disabled={loading}>
            {loading ? "جارٍ التحقق..." : "إعادة التحقق"}
          </button>
        </div>
      </section>
    </main>
  );
}
