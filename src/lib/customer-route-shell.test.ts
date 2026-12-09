import { describe, expect, it } from "vitest";
import { hasVerifiedCustomerRouteIdentity, shouldShowCustomerRouteShell } from "./customer-route-shell";

const customer = {
  isStaff: false,
  profileId: "customer-profile-1",
  roles: ["customer"],
} as const;

describe("customer route shell eligibility", () => {
  it("recognizes only complete, authenticated customer identities", () => {
    expect(hasVerifiedCustomerRouteIdentity(customer)).toBe(true);
    expect(hasVerifiedCustomerRouteIdentity(null)).toBe(false);
    expect(hasVerifiedCustomerRouteIdentity({ isStaff: true, roles: ["admin"], profileId: "staff" })).toBe(false);
    expect(hasVerifiedCustomerRouteIdentity({ isStaff: false, roles: ["viewer"], profileId: "profile" })).toBe(false);
    expect(hasVerifiedCustomerRouteIdentity({ isStaff: false, roles: ["customer"], profileId: null })).toBe(false);
    expect(hasVerifiedCustomerRouteIdentity({ isStaff: false, roles: ["customer"], profileId: " " })).toBe(false);
  });

  it("wraps standalone customer workspaces with a verified customer profile", () => {
    for (const path of [
      "/orders",
      "/orders/order-1",
      "/finance",
      "/invoices",
      "/payments",
      "/returns",
      "/profile",
      "/notifications",
      "/offers",
      "/service-cases",
      "/company/members",
      "/search/advanced",
      "/collections",
    ]) {
      expect(shouldShowCustomerRouteShell(customer, path), path).toBe(true);
    }
  });

  it("does not duplicate the navigation already owned by Storefront routes", () => {
    for (const path of [
      "/",
      "/store",
      "/catalog",
      "/products",
      "/cart",
      "/checkout",
      "/wishlist",
      "/compare",
      "/search",
      "/product/product-1",
    ]) {
      expect(shouldShowCustomerRouteShell(customer, path), path).toBe(false);
    }
  });

  it("fails closed for guests, staff, non-customer roles, and incomplete identities", () => {
    expect(shouldShowCustomerRouteShell(null, "/finance")).toBe(false);
    expect(shouldShowCustomerRouteShell({ isStaff: true, roles: ["admin"] }, "/finance")).toBe(false);
    expect(shouldShowCustomerRouteShell({ isStaff: false, roles: ["viewer"], profileId: "profile" }, "/finance")).toBe(false);
    expect(shouldShowCustomerRouteShell({ isStaff: false, roles: ["customer"], profileId: null }, "/finance")).toBe(false);
    expect(shouldShowCustomerRouteShell({ isStaff: false, roles: ["customer"], profileId: " " }, "/finance")).toBe(false);
  });

  it("never wraps administration, sign-in, invitation, or activation routes", () => {
    for (const path of [
      "/admin",
      "/admin/finance",
      "/login",
      "/register",
      "/forgot-password",
      "/reset-password",
      "/invite/token",
      "/customer/activate/token",
      "/company/accept-invitation",
      "/assistant",
    ]) {
      expect(shouldShowCustomerRouteShell(customer, path), path).toBe(false);
    }
  });
});
