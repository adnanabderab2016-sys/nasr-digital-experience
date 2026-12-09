// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import type { ReactNode } from "react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";

const mocks = vi.hoisted(() => ({
  auth: { user: null as unknown, ready: true, sessionRevision: 1 },
}));

vi.mock("@/lib/auth", () => ({ useAuth: () => mocks.auth }));
vi.mock("@/components/Login", () => ({ Login: () => <div>تسجيل الدخول</div> }));
vi.mock("@tanstack/react-router", () => ({
  Link: ({ to, children, ...props }: { to: string; children: ReactNode; [key: string]: unknown }) =>
    <a href={to} {...props}>{children}</a>,
}));

import { MyOrders } from "./CustomerOrders";

afterEach(() => cleanup());

describe("customer orders permission boundary", () => {
  it("does not expose internal order administration when a staff identity opens the customer route", () => {
    mocks.auth = {
      user: { id: "staff-user", profileId: "staff-profile", name: "موظف", isStaff: true, roles: ["manager"] },
      ready: true,
      sessionRevision: 1,
    };

    render(<MyOrders />);
    expect(screen.getByText("الطلبات متاحة لحسابات العملاء فقط")).toBeInTheDocument();
    expect(screen.getByRole("link", { name: "العودة إلى الصفحة الرئيسية" })).toHaveAttribute("href", "/");
    expect(document.querySelector('a[href^="/admin"]')).not.toBeInTheDocument();
  });

  it("keeps non-customer roles outside the customer orders workspace", () => {
    mocks.auth = {
      user: { id: "manager-user", profileId: "manager-profile", name: "مسؤول", isStaff: false, roles: ["customer_manager"] },
      ready: true,
      sessionRevision: 2,
    };

    render(<MyOrders />);
    expect(screen.getByRole("alert")).toHaveTextContent("لا تتوفر لهذا الحساب صلاحية عرض طلبات العملاء.");
    expect(screen.queryByRole("link", { name: /إدارة الطلبات|admin/i })).not.toBeInTheDocument();
  });

  it("requires authentication before showing customer orders", () => {
    mocks.auth = { user: null, ready: true, sessionRevision: 3 };
    render(<MyOrders />);
    expect(screen.getByText("تسجيل الدخول")).toBeInTheDocument();
    expect(document.querySelector('a[href^="/admin"]')).not.toBeInTheDocument();
  });
});
