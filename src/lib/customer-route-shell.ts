export type CustomerRouteShellIdentity = {
  isStaff: boolean;
  profileId?: string | null;
  roles?: readonly string[];
} | null | undefined;

const ROUTES_WITH_OWN_STOREFRONT_NAVIGATION = new Set([
  "/",
  "/store",
  "/catalog",
  "/products",
  "/cart",
  "/checkout",
  "/wishlist",
  "/compare",
  "/search",
]);

const ROUTES_OUTSIDE_CUSTOMER_WORKSPACE = [
  "/admin",
  "/login",
  "/register",
  "/forgot-password",
  "/reset-password",
  "/account.password",
  "/assistant",
  "/company/accept-invitation",
];

export function hasVerifiedCustomerRouteIdentity(
  user: CustomerRouteShellIdentity,
): boolean {
  return Boolean(
    user &&
    user.isStaff === false &&
    user.roles?.includes("customer") &&
    typeof user.profileId === "string" &&
    user.profileId.trim().length > 0
  );
}

export function shouldShowCustomerRouteShell(
  user: CustomerRouteShellIdentity,
  pathname: string,
): boolean {
  if (!hasVerifiedCustomerRouteIdentity(user)) return false;

  const path = pathname.replace(/\/+$/, "") || "/";
  if (
    ROUTES_WITH_OWN_STOREFRONT_NAVIGATION.has(path) ||
    path.startsWith("/product/") ||
    ROUTES_OUTSIDE_CUSTOMER_WORKSPACE.some(
      (excluded) => path === excluded || path.startsWith(excluded + "/"),
    ) ||
    path.startsWith("/invite/") ||
    path.startsWith("/customer/activate/")
  ) {
    return false;
  }

  return true;
}
