// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";

const mocks = vi.hoisted(() => ({
  auth: { user: null as any, ready: true, sessionRevision: 1 },
  source: vi.fn(),
}));
vi.mock("@/lib/auth", () => ({ useAuth: () => mocks.auth }));
vi.mock("@/lib/customer-financial-source", () => ({
  fetchMyCustomerFinancialSource: mocks.source,
  canReadCustomerAppLedger: (source: any) => Boolean(
    source && source.source_mode === "APP_ONLY" && source.source_status === "active" &&
    !source.is_stale && source.can_read_app_ledger
  ),
}));
vi.mock("@/components/CustomerFinancialSourceNotice", () => ({
  CustomerFinancialSourceNotice: ({ source, loading, error }: any) => (
    <p role={loading ? "status" : error ? "alert" : "note"}>
      {loading ? "جار التحقق" : error || (source ? "مصدر " + source.source_mode : "لا يوجد مصدر")}
    </p>
  ),
}));
vi.mock("@/components/Login", () => ({ Login: () => <div>تسجيل الدخول</div> }));
vi.mock("@tanstack/react-router", () => ({
  Link: ({ to, children, ...props }: any) => <a href={String(to)} {...props}>{children}</a>,
}));

import { CustomerAppLedgerGate } from "./CustomerAppLedgerGate";

const customer = {
  id: "auth-customer",
  profileId: "customer-profile",
  isStaff: false,
  roles: ["customer"],
};
const appOnly = {
  source_mode: "APP_ONLY",
  source_status: "active",
  source_as_of: null,
  last_synced_at: null,
  verified_at: null,
  revision: 1,
  is_stale: false,
  can_read_app_ledger: true,
};
const external = {
  ...appOnly,
  source_mode: "ONYX",
  source_as_of: "2026-12-05T02:00:00Z",
  can_read_app_ledger: false,
};

beforeEach(() => {
  mocks.auth = { user: customer, ready: true, sessionRevision: 1 };
  mocks.source.mockReset();
});
afterEach(() => cleanup());

describe("CustomerAppLedgerGate", () => {
  it("mounts app-ledger pages only after the server confirms APP_ONLY access", async () => {
    mocks.source.mockResolvedValue(appOnly);
    render(<CustomerAppLedgerGate><div>دفتر التطبيق</div></CustomerAppLedgerGate>);
    expect(await screen.findByText("دفتر التطبيق")).toBeInTheDocument();
  });

  it("blocks invoice, payment and statement page content for external-source customers", async () => {
    mocks.source.mockResolvedValue(external);
    render(<CustomerAppLedgerGate><div>دفتر التطبيق</div></CustomerAppLedgerGate>);
    expect(await screen.findByText("مصدر ONYX")).toBeInTheDocument();
    expect(screen.queryByText("دفتر التطبيق")).not.toBeInTheDocument();
    expect(screen.getByRole("link", { name: "فتح المركز المالي" })).toHaveAttribute("href", "/finance");
  });

  it("fails closed when the server cannot confirm the financial source", async () => {
    mocks.source.mockRejectedValue(new Error("تعذر التحقق من مصدر الحساب."));
    render(<CustomerAppLedgerGate><div>دفتر التطبيق</div></CustomerAppLedgerGate>);
    expect(await screen.findByRole("alert")).toHaveTextContent("تعذر التحقق من مصدر الحساب.");
    expect(screen.queryByText("دفتر التطبيق")).not.toBeInTheDocument();
  });

  it("blocks a suspended APP_ONLY binding", async () => {
    mocks.source.mockResolvedValue({ ...appOnly, source_status: "suspended", can_read_app_ledger: false });
    render(<CustomerAppLedgerGate><div>دفتر التطبيق</div></CustomerAppLedgerGate>);
    expect(await screen.findByText("مصدر APP_ONLY")).toBeInTheDocument();
    expect(screen.queryByText("دفتر التطبيق")).not.toBeInTheDocument();
  });
});
