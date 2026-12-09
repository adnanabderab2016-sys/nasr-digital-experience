import { describe, expect, it } from "vitest";
import {
  CUSTOMER_ROOT_NAV_ITEMS,
  PUBLIC_ROOT_NAV_ITEMS,
  STAFF_ROOT_NAV_ITEMS,
  resolveRootNavigationItems,
} from "./root-navigation";

const paths = (items: readonly (readonly [string, string])[]) => items.map(([path]) => path);

describe("global navigation role visibility", () => {
  it("keeps guests on public storefront and help destinations", () => {
    expect(resolveRootNavigationItems(null)).toEqual(PUBLIC_ROOT_NAV_ITEMS);
    expect(paths(resolveRootNavigationItems(undefined))).toEqual(["/", "/help"]);
  });

  it("shows customers only their commercial and account destinations", () => {
    const visible = resolveRootNavigationItems({
      isStaff: false,
      roles: ["customer"],
    });
    expect(visible).toEqual(CUSTOMER_ROOT_NAV_ITEMS);
    expect(paths(visible)).toEqual([
      "/",
      "/orders",
      "/returns",
      "/payments",
      "/help",
      "/profile",
      "/finance",
      "/service-cases",
      "/notifications",
    ]);
    expect(paths(visible)).not.toContain("/admin");
    expect(paths(visible)).not.toContain("/admin/notifications");
    expect(paths(visible)).not.toContain("/admin/orders");
    expect(paths(visible)).not.toContain("/admin/finance");
  });

  it("shows staff their work area without exposing customer-only financial shortcuts", () => {
    const visible = resolveRootNavigationItems({
      isStaff: true,
      roles: ["admin", "manager"],
    });
    expect(visible).toEqual(STAFF_ROOT_NAV_ITEMS);
    expect(paths(visible)).toContain("/admin");
    expect(paths(visible)).toContain("/admin/notifications");
    expect(paths(visible)).not.toContain("/orders");
    expect(paths(visible)).not.toContain("/returns");
    expect(paths(visible)).not.toContain("/payments");
    expect(paths(visible)).not.toContain("/finance");
    expect(paths(visible)).not.toContain("/service-cases");
    expect(paths(visible)).not.toContain("/notifications");
  });

  it("fails closed for an authenticated identity without a recognized customer role", () => {
    const visible = resolveRootNavigationItems({
      isStaff: false,
      roles: ["customer_manager"],
    });
    expect(visible).toEqual(PUBLIC_ROOT_NAV_ITEMS);
    expect(paths(visible)).not.toContain("/profile");
    expect(paths(visible)).not.toContain("/admin");
  });
});
