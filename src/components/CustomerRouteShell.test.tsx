// @vitest-environment jsdom
import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, within } from "@testing-library/react";
import type { ReactNode } from "react";

vi.mock("@tanstack/react-router", () => ({
  Link: ({ to, children, ...props }: { to: string; children: ReactNode; [key: string]: unknown }) => (
    <a href={to} {...props}>{children}</a>
  ),
}));

import { CustomerRouteShell } from "./CustomerRouteShell";

afterEach(() => cleanup());

describe("customer route shell", () => {
  it("exposes the same 11 customer destinations and five mobile essentials on standalone pages", () => {
    render(<CustomerRouteShell><div>محتوى صفحة العميل</div></CustomerRouteShell>);

    const sidebar = screen.getByRole("complementary", { name: "قائمة العميل الرئيسية" });
    expect(within(sidebar).getAllByRole("link")).toHaveLength(11);
    expect(within(sidebar).getByRole("link", { name: "حسابي وإعداداتي" })).toHaveAttribute("href", "/profile");
    expect(within(sidebar).queryByRole("link", { name: /الإدارة|الموردين|المخازن/ })).not.toBeInTheDocument();

    const mobileNav = screen.getByRole("navigation", { name: "التنقل السفلي للعميل" });
    expect(within(mobileNav).getAllByRole("link")).toHaveLength(5);
    expect(within(mobileNav).getByRole("link", { name: "حسابي" })).toHaveAttribute("href", "/profile");
    expect(within(mobileNav).getByRole("link", { name: "السلة" })).toHaveAttribute("href", "/cart");

    expect(screen.getByRole("link", { name: "الإشعارات" })).toHaveAttribute("href", "/notifications");
    expect(screen.getByText("محتوى صفحة العميل")).toBeInTheDocument();
  });

  it("allows the desktop customer sidebar to collapse and reopen", () => {
    render(<CustomerRouteShell><div>الصفحة</div></CustomerRouteShell>);
    const sidebar = screen.getByRole("complementary", { name: "قائمة العميل الرئيسية" });
    const toggle = screen.getByRole("button", { name: "طي قائمة العميل" });
    fireEvent.click(toggle);
    expect(sidebar).toHaveAttribute("aria-hidden", "true");
    expect(screen.getByRole("button", { name: "فتح قائمة العميل" })).toHaveAttribute("aria-expanded", "false");
  });
});
