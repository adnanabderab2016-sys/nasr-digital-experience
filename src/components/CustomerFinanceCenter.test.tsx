// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";

const mocks = vi.hoisted(() => ({
  auth: { user: null as any, ready: true, sessionRevision: 1 },
  profile: vi.fn(),
  source: vi.fn(),
  revalidate: vi.fn(),
  rpc: vi.fn(),
}));
vi.mock("@/lib/auth", () => ({ useAuth: () => mocks.auth }));
vi.mock("@/lib/customer-account-profile", () => ({ fetchMyCustomerAccountProfile: mocks.profile }));
vi.mock("@/lib/customer-financial-source", () => ({
  fetchMyCustomerFinancialSource: mocks.source,
  canReadCustomerAppLedger: (source: any) => Boolean(source && source.source_mode === "APP_ONLY" &&
    source.source_status === "active" && !source.is_stale && source.can_read_app_ledger),
  revalidateMyCustomerFinancialSourceSnapshot: mocks.revalidate,
}));
vi.mock("@/lib/supabase", () => ({ supabase: { rpc: mocks.rpc } }));
vi.mock("@/lib/commerce-utils", () => ({
  summarizeAccount: vi.fn(() => ({ valid: true, currencies: [{ currency: "YER", invoiced: 1500, paid: 500, outstanding: 1000 }] })),
}));
vi.mock("@/components/Login", () => ({ Login: () => <div>تسجيل الدخول</div> }));
vi.mock("@tanstack/react-router", () => ({
  Link: ({ to, children, ...props }: any) => <a href={String(to)} {...props}>{children}</a>,
}));
import { CustomerFinanceCenterPage } from "./CustomerFinanceCenter";

const profile = {
  customer_code: "AGH-1001", status: "approved", business_name: "مؤسسة الأغبري التجارية",
  contact_name: "مسؤول الحساب", phone: null, email: null, updated_at: "2026-12-05T03:00:00Z",
};
function appOnlySource() {
  return { source_mode: "APP_ONLY", source_status: "active", source_as_of: null, last_synced_at: null,
    verified_at: null, revision: 1, is_stale: false, can_read_app_ledger: true };
}
function externalFixtures() {
  const sourceAsOf = new Date(Date.now() - 120_000).toISOString();
  const currencyAsOf = new Date(Date.now() - 60_000).toISOString();
  const source = { source_mode: "ONYX", source_status: "active", source_as_of: sourceAsOf,
    last_synced_at: currencyAsOf, verified_at: currencyAsOf, revision: 4, is_stale: false, can_read_app_ledger: false };
  const statement = {
    source_mode: "ONYX", source_as_of: sourceAsOf, details_limit_per_currency: 500,
    currencies: [{
      currency_code: "YER", source_as_of: currencyAsOf, entry_count: 2,
      total_debit: "1500.0000", total_credit: "500.0000", closing_balance: "1000.0000",
      details_partial: false,
      entries: [
        { entry_reference: "RC-001", entry_date: "2026-12-05", due_date: null, entry_type: "payment",
          debit_amount: "0", credit_amount: "500.0000", running_balance: "1000.0000",
          source_document_number: "RC-001", description: "سداد جزئي" },
        { entry_reference: "JV-001", entry_date: "2026-12-04", due_date: null, entry_type: "invoice",
          debit_amount: "1500.0000", credit_amount: "0", running_balance: "1500.0000",
          source_document_number: "INV-001", description: "فاتورة مبيعات" },
      ],
    }],
  };
  return { source, statement };
}
beforeEach(() => {
  mocks.auth = { user: { id: "auth-1", profileId: "profile-1", name: "مسؤول الحساب", isStaff: false, roles: ["customer"] },
    ready: true, sessionRevision: 1 };
  mocks.profile.mockResolvedValue(profile);
  mocks.source.mockResolvedValue(appOnlySource());
  mocks.revalidate.mockReset();
  mocks.revalidate.mockImplementation(async (source: any) => ({ source, unchanged: true }));
  mocks.rpc.mockReset();
  mocks.rpc.mockResolvedValue({ data: { source_mode: "APP_ONLY", invoices: [], payments: [] }, error: null });
});
afterEach(() => cleanup());

describe("CustomerFinanceCenterPage", () => {
  it("shows the customer finance center and only app-ledger actions for APP_ONLY", async () => {
    render(<CustomerFinanceCenterPage />);
    expect(await screen.findByRole("heading", { name: "المركز المالي" })).toBeInTheDocument();
    expect(screen.getAllByText(/مؤسسة الأغبري التجارية/).length).toBeGreaterThan(0);
    expect(screen.getByRole("link", { name: "كشف الحساب" })).toHaveAttribute("href", "/statement");
    expect(screen.getByRole("link", { name: "فواتيري" })).toHaveAttribute("href", "/invoices");
    expect(screen.getByRole("link", { name: "دفعاتي" })).toHaveAttribute("href", "/payments");
    expect(await screen.findByText("إجمالي الفواتير · YER")).toBeInTheDocument();
    expect(mocks.rpc).toHaveBeenCalledWith("get_customer_account_statement");
    expect(mocks.revalidate).toHaveBeenCalled();
  });

  it("reads an external statement from the selected ERP and revalidates its source revision", async () => {
    const { source, statement } = externalFixtures();
    mocks.source.mockResolvedValue(source);
    mocks.rpc.mockResolvedValue({ data: { source_mode: "ONYX", external_statement: statement }, error: null });
    mocks.revalidate.mockResolvedValue({ source, unchanged: true });
    render(<CustomerFinanceCenterPage />);
    expect(await screen.findByRole("heading", { name: /كشف الحساب المعتمد — Onyx Pro/ })).toBeInTheDocument();
    expect(screen.getByText("سداد جزئي")).toBeInTheDocument();
    expect(screen.getByText("الرصيد الختامي")).toBeInTheDocument();
    expect(mocks.rpc).toHaveBeenCalledWith("get_customer_account_statement");
    expect(mocks.revalidate).toHaveBeenCalledWith(source);
    expect(screen.queryByRole("link", { name: "فواتيري" })).not.toBeInTheDocument();
  });

  it("does not read an external statement when the source is stale", async () => {
    const { source } = externalFixtures();
    mocks.source.mockResolvedValue({ ...source, is_stale: true });
    render(<CustomerFinanceCenterPage />);
    expect(await screen.findByText(/بيانات المصدر قديمة/)).toBeInTheDocument();
    expect(mocks.rpc).not.toHaveBeenCalled();
    expect(screen.queryByText("الرصيد الختامي")).not.toBeInTheDocument();
  });

  it("hides financial details when the source revision changes during the read", async () => {
    const { source, statement } = externalFixtures();
    mocks.source.mockResolvedValue(source);
    mocks.rpc.mockResolvedValue({ data: { source_mode: "ONYX", external_statement: statement }, error: null });
    mocks.revalidate.mockResolvedValue({ source: { ...source, revision: 5 }, unchanged: false });
    render(<CustomerFinanceCenterPage />);
    expect(await screen.findByRole("alert")).toHaveTextContent(/تغير مصدر الحساب أو توقيت مزامنته/);
    expect(screen.queryByText("سداد جزئي")).not.toBeInTheDocument();
  });

  it("fails closed on external statement read errors without APP_ONLY fallback", async () => {
    const { source } = externalFixtures();
    mocks.source.mockResolvedValue(source);
    mocks.rpc.mockResolvedValue({ data: null, error: new Error("missing ERP scope") });
    render(<CustomerFinanceCenterPage />);
    expect(await screen.findByRole("alert")).toHaveTextContent(/تعذر عرض كشف المصدر الخارجي/);
    expect(screen.queryByRole("link", { name: "فواتيري" })).not.toBeInTheDocument();
    expect(mocks.revalidate).not.toHaveBeenCalled();
  });
});
