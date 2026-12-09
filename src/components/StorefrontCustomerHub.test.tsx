// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { cleanup, fireEvent, render, screen, waitFor, within } from "@testing-library/react";
import type { ReactNode } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  user: null as null | { profileId: string; name: string; isStaff: boolean; roles: string[] },
  sessionRevision: 1,
  fetchProfile: vi.fn(),
}));

vi.mock("@/lib/auth", () => ({
  useAuth: () => ({ user: mocks.user, sessionRevision: mocks.sessionRevision }),
}));

vi.mock("@/lib/customer-account-profile", () => ({
  fetchMyCustomerAccountProfile: mocks.fetchProfile,
}));

vi.mock("@tanstack/react-router", () => ({
  Link: ({ to, children, ...props }: { to: string; children: ReactNode; [key: string]: unknown }) => (
    <a href={to} {...props}>{children}</a>
  ),
}));

import {
  CUSTOMER_HOME_SECTIONS,
  CUSTOMER_HOME_SHORTCUTS,
  shouldShowCustomerHomeHub,
  StorefrontCustomerHub,
} from "./StorefrontCustomerHub";

afterEach(() => cleanup());

const CUSTOMER = {
  profileId: "customer-profile-1",
  name: "مسؤول الحساب",
  isStaff: false,
  roles: ["customer"],
};

const PROFILE = {
  customer_code: "C-001",
  status: "approved" as const,
  business_name: "شركة الاختبار للتجارة",
  contact_name: "مسؤول الاختبار",
  phone: "777123456",
  email: "account@example.test",
  updated_at: "2026-12-07T00:00:00.000Z",
};

describe("storefront customer home hub", () => {
  beforeEach(() => {
    mocks.user = CUSTOMER;
    mocks.sessionRevision = 1;
    mocks.fetchProfile.mockReset().mockResolvedValue(PROFILE);
  });

  it("renders a compact six-action merchant dashboard and excludes staff workspaces", async () => {
    render(<StorefrontCustomerHub />);

    expect(await screen.findByRole("heading", { name: "مرحباً، شركة الاختبار للتجارة" })).toBeInTheDocument();
    expect(screen.getByText("الحساب معتمد")).toBeInTheDocument();
    expect(screen.getByText(/آخر تحديث:/)).toBeInTheDocument();

    const navigation = screen.getByRole("navigation", { name: "اختصارات حساب التاجر" });
    const links = within(navigation).getAllByRole("link");
    expect(links).toHaveLength(6);
    expect(CUSTOMER_HOME_SECTIONS).toHaveLength(1);
    expect(CUSTOMER_HOME_SHORTCUTS).toHaveLength(6);

    const expected = [
      ["/catalog", "تصفح الأصناف"],
      ["/cart", "سلة المشتريات"],
      ["/orders", "طلباتي"],
      ["/reorder", "إعادة الطلب"],
      ["/finance", "مركزي المالي"],
      ["/company/members", "مستخدمو المنشأة"],
    ] as const;

    for (const [path, label] of expected) {
      const link = links.find((item) => item.getAttribute("href") === path);
      expect(link, `missing customer shortcut: ${path}`).toBeDefined();
      expect(link).toHaveTextContent(label);
    }

    expect(navigation.querySelector('a[href^="/admin"], a[href*="supplier"], a[href*="warehouse"]')).not.toBeInTheDocument();
  });

  it("shows an explicit retry when the server cannot verify the customer account status", async () => {
    mocks.fetchProfile
      .mockRejectedValueOnce(new Error("تعذر تحميل الملف التجاري المرتبط بالحساب."))
      .mockResolvedValueOnce({ ...PROFILE, status: "pending" });

    render(<StorefrontCustomerHub />);

    expect(await screen.findByRole("alert")).toHaveTextContent("تعذر التحقق من الحالة");
    fireEvent.click(screen.getByRole("button", { name: "إعادة المحاولة" }));

    expect(await screen.findByText("الحساب قيد المراجعة")).toBeInTheDocument();
    expect(mocks.fetchProfile).toHaveBeenCalledTimes(2);
  });
});

describe("customer home hub access policy", () => {
  it("requires an authenticated customer profile and excludes every staff identity", () => {
    expect(shouldShowCustomerHomeHub(CUSTOMER)).toBe(true);
    expect(shouldShowCustomerHomeHub(null)).toBe(false);
    expect(shouldShowCustomerHomeHub({ ...CUSTOMER, profileId: " " })).toBe(false);
    expect(shouldShowCustomerHomeHub({ ...CUSTOMER, roles: [] })).toBe(false);
    expect(shouldShowCustomerHomeHub({ ...CUSTOMER, isStaff: true, roles: ["customer", "manager"] })).toBe(false);
    expect(shouldShowCustomerHomeHub({ ...CUSTOMER, roles: ["customer_manager"] })).toBe(false);
  });

  it("does not render the customer dashboard for a staff account", () => {
    mocks.fetchProfile.mockReset();
    mocks.user = { ...CUSTOMER, isStaff: true, roles: ["manager"] };
    render(<StorefrontCustomerHub />);
    expect(screen.queryByTestId("storefront-customer-hub")).not.toBeInTheDocument();
    expect(mocks.fetchProfile).not.toHaveBeenCalled();
  });
});
