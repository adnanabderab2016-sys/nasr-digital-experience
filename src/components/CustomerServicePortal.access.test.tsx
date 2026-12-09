// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen } from "@testing-library/react";

const mocks = vi.hoisted(() => ({
  auth: { user: null as unknown, ready: true, sessionRevision: 1 },
}));

vi.mock("@/lib/auth", () => ({ useAuth: () => mocks.auth }));
vi.mock("@/components/Login", () => ({ Login: () => <div>تسجيل الدخول</div> }));
vi.mock("@tanstack/react-router", () => ({
  useLocation: () => ({ pathname: "/service-cases", search: "" }),
}));

import { CustomerServicePortal } from "./CustomerServicePortal";

afterEach(() => cleanup());

describe("customer service portal permission boundary", () => {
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

  it("does not expose the internal service desk when a staff identity opens the customer portal", () => {
    render(<CustomerServicePortal />);

    expect(screen.getByRole("heading", { name: "بوابة خدمة العملاء متاحة لحسابات العملاء فقط" })).toBeInTheDocument();
    expect(screen.getByRole("link", { name: /العودة إلى الصفحة الرئيسية/ })).toHaveAttribute("href", "/");
    expect(document.querySelector('a[href^="/admin"], a[href*="service-desk"]')).not.toBeInTheDocument();
  });

  it("keeps non-customer roles outside the customer service portal", () => {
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

    render(<CustomerServicePortal />);
    expect(screen.getByRole("alert")).toHaveTextContent("لا تتوفر لهذا الحساب صلاحية الوصول إلى بوابة خدمة العملاء.");
    expect(screen.queryByRole("link", { name: /مكتب خدمة العملاء|admin/i })).not.toBeInTheDocument();
  });

  it("requires authentication before showing customer service cases", () => {
    mocks.auth = { user: null, ready: true, sessionRevision: 3 };
    render(<CustomerServicePortal />);
    expect(screen.getByText("تسجيل الدخول")).toBeInTheDocument();
    expect(document.querySelector('a[href^="/admin"]')).not.toBeInTheDocument();
  });
});
