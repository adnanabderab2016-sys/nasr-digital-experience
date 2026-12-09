export type RootNavigationIdentity = {
  isStaff: boolean;
  roles?: readonly string[];
} | null | undefined;

export const PUBLIC_ROOT_NAV_ITEMS = [
  ["/", "المتجر"],
  ["/help", "المساعدة"],
] as const;

export const CUSTOMER_ROOT_NAV_ITEMS = [
  ["/", "المتجر"],
  ["/orders", "طلباتي"],
  ["/returns", "مرتجعاتي"],
  ["/payments", "دفعاتي"],
  ["/help", "المساعدة"],
  ["/profile", "الحساب"],
  ["/finance", "المركز المالي"],
  ["/service-cases", "خدمة العملاء"],
  ["/notifications", "التنبيهات"],
] as const;

export const STAFF_ROOT_NAV_ITEMS = [
  ["/", "المتجر"],
  ["/admin", "لوحة الإدارة"],
  ["/admin/notifications", "إشعارات العمل"],
  ["/profile", "الحساب"],
  ["/help", "المساعدة"],
] as const;

export type RootNavigationItem =
  | (typeof PUBLIC_ROOT_NAV_ITEMS)[number]
  | (typeof CUSTOMER_ROOT_NAV_ITEMS)[number]
  | (typeof STAFF_ROOT_NAV_ITEMS)[number];

/**
 * Resolve global navigation from the verified auth identity only.
 * Unknown and unauthenticated identities fail closed to public destinations.
 */
export function resolveRootNavigationItems(
  user: RootNavigationIdentity,
): readonly RootNavigationItem[] {
  if (user?.isStaff === true) return STAFF_ROOT_NAV_ITEMS;
  if (user?.isStaff === false && user.roles?.includes("customer")) {
    return CUSTOMER_ROOT_NAV_ITEMS;
  }
  return PUBLIC_ROOT_NAV_ITEMS;
}
