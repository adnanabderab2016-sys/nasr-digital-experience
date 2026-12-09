// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import type { ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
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

import { CustomerReturnsPage } from "./CustomerReturnsPage";

afterEach(() => cleanup());

describe("customer returns permission boundary", () => {
  beforeEach(() => {
    mocks.auth = {
      user: {
        id: "staff-user",
        profileId: "staff-profile",
        name: "موظف",
        isStaff: true,
        roles: ["manager"],
      },
      ready: true,
      sessionRevision: 1,
    };
  });

  it("does not expose any internal admin route when a staff identity opens the customer route", () => {
    render(<CustomerReturnsPage />);

    expect(screen.getByRole("heading", { name: "المرتجعات متاحة لحسابات العملاء فقط" })).toBeInTheDocument();
    expect(screen.getByRole("link", { name: /العودة إلى الصفحة الرئيسية/ })).toHaveAttribute("href", "/");
    expect(screen.queryByRole("link", { name: /إدارة|لوحة التحكم|الموظفين|الموردين|المخازن/i })).not.toBeInTheDocument();
    expect(document.querySelector('a[href^="/admin"], a[href*="supplier"], a[href*="warehouse"]')).not.toBeInTheDocument();
  });

  it("keeps customer-manager identities outside the customer returns workspace", () => {
    mocks.auth = {
      user: {
        id: "manager-user",
        profileId: "manager-profile",
        name: "مسؤول",
        isStaff: false,
        roles: ["customer_manager"],
      },
      ready: true,
      sessionRevision: 2,
    };

    render(<CustomerReturnsPage />);
    expect(screen.getByRole("alert")).toHaveTextContent("لا تتوفر لهذا الحساب صلاحية عرض سجل مرتجعات العملاء.");
    expect(screen.queryByRole("link", { name: /admin|إدارة المرتجعات/i })).not.toBeInTheDocument();
  });

  it("requires authentication before showing a customer return workspace", () => {
    mocks.auth = { user: null, ready: true, sessionRevision: 3 };
    render(<CustomerReturnsPage />);
    expect(screen.getByText("تسجيل الدخول")).toBeInTheDocument();
    expect(document.querySelector('a[href^="/admin"]')).not.toBeInTheDocument();
  });
});
