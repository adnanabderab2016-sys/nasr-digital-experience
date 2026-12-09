// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, render, screen, within } from "@testing-library/react";
import type { ReactNode } from "react";
import type { Promotion } from "@/lib/types";

vi.mock("@tanstack/react-router", () => ({
  Link: ({ to, children, ...props }: { to: string; children: ReactNode; [key: string]: unknown }) => (
    <a href={to} {...props}>{children}</a>
  ),
}));

import { StorefrontPromotionHighlights } from "./StorefrontPromotionHighlights";

afterEach(() => cleanup());

const promotions: Promotion[] = [
  {
    id: "offer-1",
    title: "عرض التاجر النشط",
    description: "شروط الحملة محفوظة من النظام",
    discount_type: "percentage",
    discount_value: 5,
    start_date: "2026-12-01",
    end_date: "2026-12-31",
    is_active: true,
    created_at: "2026-11-30T00:00:00.000Z",
  },
  {
    id: "offer-2",
    title: "عرض متوقف",
    description: null,
    discount_type: "fixed",
    discount_value: 0,
    start_date: "2026-11-01",
    end_date: "2026-11-30",
    is_active: false,
    created_at: "2026-10-31T00:00:00.000Z",
  },
];

describe("storefront promotion highlights", () => {
  it("shows only active server campaigns and links to their real details page", () => {
    render(<StorefrontPromotionHighlights promotions={promotions} />);
    const section = screen.getByTestId("storefront-promotion-highlights");
    expect(within(section).getByText("عرض التاجر النشط")).toBeInTheDocument();
    expect(within(section).queryByText("عرض متوقف")).not.toBeInTheDocument();
    expect(within(section).getByText("شروط الحملة محفوظة من النظام")).toBeInTheDocument();
    expect(within(section).getByText(/2026-12-01 — 2026-12-31/)).toBeInTheDocument();
    expect(within(section).getAllByRole("link")).toHaveLength(2);
    for (const link of within(section).getAllByRole("link")) {
      expect(link).toHaveAttribute("href", "/offers");
    }
    expect(within(section).queryByText(/5%/)).not.toBeInTheDocument();
  });

  it("renders no promotional space when there are no active server campaigns", () => {
    const { container } = render(
      <StorefrontPromotionHighlights promotions={promotions.map((promotion) => ({ ...promotion, is_active: false }))} />,
    );
    expect(container).toBeEmptyDOMElement();
  });
});
