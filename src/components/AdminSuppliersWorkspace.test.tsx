// @vitest-environment jsdom
import { cleanup, render, screen } from "@testing-library/react";
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({ useAuth: vi.fn() }));

vi.mock("@/lib/auth", () => ({ useAuth: mocks.useAuth }));
vi.mock("@/components/AdminPages", () => ({
  Suppliers: ({ initialSearch, initialSupplierInvoiceId }: {
    initialSearch?: string;
    initialSupplierInvoiceId?: string;
  }) => (
    <div
      data-testid="supplier-master-list"
      data-search={initialSearch ?? ""}
      data-invoice={initialSupplierInvoiceId ?? ""}
    />
  ),
}));
vi.mock("@/components/SupplierFinancialWorkspaceHub", () => ({
  SupplierFinancialWorkspaceHub: ({ initialSupplierInvoiceId }: { initialSupplierInvoiceId?: string }) => (
    <div data-testid="supplier-finance-hub" data-invoice={initialSupplierInvoiceId ?? ""} />
  ),
}));

import { AdminSuppliersWorkspace } from "@/components/AdminSuppliersWorkspace";

describe("admin suppliers workspace finance entry point", () => {
  afterEach(() => cleanup());

  beforeEach(() => {
    vi.clearAllMocks();
    mocks.useAuth.mockReturnValue({ user: { roles: ["admin"] } });
  });

  it.each(["admin", "manager", "accountant"])("mounts supplier financial operations for %s", (role) => {
    mocks.useAuth.mockReturnValue({ user: { roles: [role] } });
    render(<AdminSuppliersWorkspace onNotice={vi.fn()} />);

    expect(screen.getByTestId("supplier-master-list")).toBeInTheDocument();
    expect(screen.getByTestId("supplier-finance-hub")).toBeInTheDocument();
  });

  it.each(["staff", "customer_manager", "customer"])("keeps supplier financial operations hidden for %s", (role) => {
    mocks.useAuth.mockReturnValue({ user: { roles: [role] } });
    render(<AdminSuppliersWorkspace onNotice={vi.fn()} />);

    expect(screen.getByTestId("supplier-master-list")).toBeInTheDocument();
    expect(screen.queryByTestId("supplier-finance-hub")).not.toBeInTheDocument();
  });

  it("preserves the supplier and invoice deep links across the combined workspace", () => {
    const invoiceId = "11111111-1111-4111-8111-111111111111";
    render(
      <AdminSuppliersWorkspace
        onNotice={vi.fn()}
        initialSearch="مؤسسة الميناء"
        initialSupplierInvoiceId={invoiceId}
      />,
    );

    expect(screen.getByTestId("supplier-master-list")).toHaveAttribute("data-search", "مؤسسة الميناء");
    expect(screen.getByTestId("supplier-master-list")).toHaveAttribute("data-invoice", invoiceId);
    expect(screen.getByTestId("supplier-finance-hub")).toHaveAttribute("data-invoice", invoiceId);
  });
});
