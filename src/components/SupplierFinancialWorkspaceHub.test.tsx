// @vitest-environment jsdom
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import "@testing-library/jest-dom/vitest";
import { createElement } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  useAuth: vi.fn(),
  rpc: vi.fn(),
}));

vi.mock("@/lib/auth", () => ({ useAuth: mocks.useAuth }));
vi.mock("@/lib/supabase", () => ({ supabase: { rpc: mocks.rpc } }));
vi.mock("@/components/SupplierPaymentWorkspace", () => ({
  SupplierPaymentWorkspace: () => <div>supplier-payment-workspace-mounted</div>,
}));
vi.mock("@/components/SupplierInvoiceWorkspace", () => ({
  SupplierInvoiceWorkspace: ({ mode, initialInvoiceId }: { mode: string; initialInvoiceId?: string }) =>
    <div>{mode === "capture" ? "supplier-invoice-capture-mounted" : "supplier-invoice-review-mounted"}{initialInvoiceId ? `:${initialInvoiceId}` : ""}</div>,
}));
vi.mock("@/components/SupplierAccountActivityWorkspace", () => ({
  SupplierAccountActivityWorkspace: () => <div>supplier-account-activity-mounted</div>,
}));

import {
  parseSupplierFinanceLedgerAccounts,
  SupplierFinancialWorkspaceHub,
} from "./SupplierFinancialWorkspaceHub";

describe("supplier financial workspace hub", () => {
  afterEach(() => cleanup());

  beforeEach(() => {
    vi.clearAllMocks();
    mocks.useAuth.mockReturnValue({ ready: true, sessionRevision: 1, user: { id: "manager-1", profileId: "manager-profile-1", roles: ["manager"] } });
    mocks.rpc.mockResolvedValue({
      data: {
        accounts: [{
          id: "account-1",
          code: "1101",
          name: "الصندوق الرئيسي",
          account_type: "asset",
          is_active: true,
        }],
      },
      error: null,
    });
  });

  it("parses only verified ledger account projections and rejects malformed account data", () => {
    expect(parseSupplierFinanceLedgerAccounts({
      accounts: [{ id: "account-1", code: "1101", name: "الصندوق", account_type: "asset", is_active: true }],
    })).toEqual([{
      id: "account-1", code: "1101", name: "الصندوق", account_type: "asset", is_active: true,
    }]);
    expect(() => parseSupplierFinanceLedgerAccounts({ accounts: [{ id: "account-1" }] })).toThrow(/تعذر التحقق/);
  });

  it("loads the account list through the same finance-authorized General Ledger RPC and switches existing workspaces", async () => {
    render(createElement(SupplierFinancialWorkspaceHub));

    expect(await screen.findByText("supplier-payment-workspace-mounted")).toBeInTheDocument();
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith("fetch_general_ledger", {
      p_from: null, p_to: null, p_account_id: null, p_limit: 1, p_offset: 0,
    }));

    fireEvent.click(screen.getByRole("tab", { name: "إدخال فواتير الموردين" }));
    expect(await screen.findByText("supplier-invoice-capture-mounted")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("tab", { name: "مراجعة فروقات الأسعار" }));
    expect(await screen.findByText("supplier-invoice-review-mounted")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("tab", { name: "كشف حساب المورد" }));
    expect(await screen.findByText("supplier-account-activity-mounted")).toBeInTheDocument();
  });

  it("supports RTL keyboard navigation with manual tab activation", async () => {
    render(createElement(SupplierFinancialWorkspaceHub));

    const paymentsTab = screen.getByRole("tab", { name: "المدفوعات والتسويات" });
    const captureTab = screen.getByRole("tab", { name: "إدخال فواتير الموردين" });
    const activityTab = screen.getByRole("tab", { name: "كشف حساب المورد" });

    expect(await screen.findByText("supplier-payment-workspace-mounted")).toBeInTheDocument();
    expect(paymentsTab).toHaveAttribute("tabindex", "0");

    paymentsTab.focus();
    fireEvent.keyDown(paymentsTab, { key: "ArrowLeft" });
    expect(captureTab).toHaveFocus();
    expect(captureTab).toHaveAttribute("tabindex", "0");
    expect(captureTab).toHaveAttribute("aria-selected", "false");
    expect(paymentsTab).toHaveAttribute("aria-selected", "true");
    expect(screen.getByText("supplier-payment-workspace-mounted")).toBeInTheDocument();

    fireEvent.click(captureTab);
    expect(captureTab).toHaveAttribute("aria-selected", "true");
    expect(await screen.findByText("supplier-invoice-capture-mounted")).toBeInTheDocument();

    fireEvent.keyDown(captureTab, { key: "End" });
    expect(activityTab).toHaveFocus();
    expect(activityTab).toHaveAttribute("aria-selected", "false");
    expect(captureTab).toHaveAttribute("aria-selected", "true");

    fireEvent.keyDown(activityTab, { key: "Home" });
    expect(paymentsTab).toHaveFocus();

    fireEvent.keyDown(paymentsTab, { key: "ArrowRight" });
    expect(activityTab).toHaveFocus();
    expect(captureTab).toHaveAttribute("aria-selected", "true");

    fireEvent.click(activityTab);
    expect(activityTab).toHaveAttribute("aria-selected", "true");
    expect(await screen.findByText("supplier-account-activity-mounted")).toBeInTheDocument();
  });

  it("opens supplier invoice review and forwards an intelligence invoice reference", async () => {
    const invoiceId = "11111111-1111-4111-8111-111111111111";
    const { rerender } = render(createElement(SupplierFinancialWorkspaceHub));
    expect(await screen.findByText("supplier-payment-workspace-mounted")).toBeInTheDocument();

    rerender(createElement(SupplierFinancialWorkspaceHub, { initialSupplierInvoiceId: invoiceId }));
    expect(await screen.findByText("supplier-invoice-review-mounted:" + invoiceId)).toBeInTheDocument();
    expect(screen.getByRole("tab", { name: "مراجعة فروقات الأسعار" })).toHaveAttribute("aria-selected", "true");
  });

  it("exposes the existing finance workspace to an accountant-only session", async () => {
    mocks.useAuth.mockReturnValue({
      ready: true,
      sessionRevision: 1,
      user: { id: "accountant-1", profileId: "accountant-profile-1", roles: ["accountant"] },
    });

    render(createElement(SupplierFinancialWorkspaceHub));

    expect(await screen.findByText("supplier-payment-workspace-mounted")).toBeInTheDocument();
    expect(screen.getByRole("tablist", { name: "مساحات العمل المالية للموردين" })).toBeInTheDocument();
    expect(screen.getByRole("tab", { name: "المدفوعات والتسويات" })).toHaveAttribute("aria-selected", "true");
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledWith("fetch_general_ledger", {
      p_from: null, p_to: null, p_account_id: null, p_limit: 1, p_offset: 0,
    }));

    fireEvent.click(screen.getByRole("tab", { name: "إدخال فواتير الموردين" }));
    expect(await screen.findByText("supplier-invoice-capture-mounted")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("tab", { name: "كشف حساب المورد" }));
    expect(await screen.findByText("supplier-account-activity-mounted")).toBeInTheDocument();
  });

  it("reloads ledger account options after an authenticated session change", async () => {
    const { rerender } = render(createElement(SupplierFinancialWorkspaceHub));
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledTimes(1));
    mocks.useAuth.mockReturnValue({
      ready: true,
      sessionRevision: 2,
      user: { id: "manager-2", profileId: "manager-profile-2", roles: ["manager"] },
    });
    rerender(createElement(SupplierFinancialWorkspaceHub));
    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledTimes(2));
  });


  it("allows retrying the General Ledger account lookup after an initial read failure", async () => {
    mocks.rpc
      .mockResolvedValueOnce({ data: null, error: new Error("temporary ledger read failure") })
      .mockResolvedValueOnce({
        data: {
          accounts: [{
            id: "account-1",
            code: "1101",
            name: "الصندوق الرئيسي",
            account_type: "asset",
            is_active: true,
          }],
        },
        error: null,
      });

    render(createElement(SupplierFinancialWorkspaceHub));

    expect(await screen.findByRole("alert")).toHaveTextContent("temporary ledger read failure");
    fireEvent.click(screen.getByRole("button", { name: "إعادة تحميل دليل حسابات الأستاذ" }));

    await waitFor(() => expect(mocks.rpc).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.queryByRole("alert")).not.toBeInTheDocument());
    expect(screen.getByText("supplier-payment-workspace-mounted")).toBeInTheDocument();
  });

  it("does not request or expose financial workspaces to a non-finance role", () => {
    mocks.useAuth.mockReturnValue({ ready: true, sessionRevision: 1, user: { id: "staff-1", profileId: "staff-profile-1", roles: ["staff"] } });
    render(createElement(SupplierFinancialWorkspaceHub));

    expect(screen.getByRole("note")).toHaveTextContent("مخصصة للأدوار المالية المخوّلة");
    expect(screen.queryByRole("tablist")).not.toBeInTheDocument();
    expect(mocks.rpc).not.toHaveBeenCalled();
  });
});
