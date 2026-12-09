import type { ProductWithInventory, Promotion } from "@/lib/types";

export const CUSTOMER_DISCOVERY_DEFAULT_LIMIT = 8;

function resolveLimit(limit: number | undefined): number {
  if (typeof limit !== "number" || Number.isNaN(limit)) return CUSTOMER_DISCOVERY_DEFAULT_LIMIT;
  return Number.isFinite(limit) && limit > 0 ? Math.floor(limit) : 0;
}

function isPublishedActiveProduct(item: ProductWithInventory): boolean {
  return item.is_active === true && (item.status ?? "active") === "active";
}

function hasKnownPositiveAvailability(item: ProductWithInventory): boolean {
  const available = item.inventory?.quantity_available;
  return typeof available === "number" && Number.isFinite(available) && available > 0;
}

function takeValidItems(
  items: ProductWithInventory[],
  limit: number | undefined,
): ProductWithInventory[] {
  const resolved = resolveLimit(limit);
  if (resolved <= 0) return [];
  const capped = items.filter(
    (item) => isPublishedActiveProduct(item) && hasKnownPositiveAvailability(item),
  );
  return capped.slice(0, resolved);
}

export function selectFeaturedCustomerProducts(
  items: ProductWithInventory[],
  limit: number = CUSTOMER_DISCOVERY_DEFAULT_LIMIT,
): ProductWithInventory[] {
  return takeValidItems(
    items.filter((item) => item.is_featured === true),
    limit,
  );
}

export function selectLatestCustomerProducts(
  items: ProductWithInventory[],
  limit: number = CUSTOMER_DISCOVERY_DEFAULT_LIMIT,
): ProductWithInventory[] {
  const resolved = resolveLimit(limit);
  if (resolved <= 0) return [];
  const dated = items
    .filter((item) => {
      if (!isPublishedActiveProduct(item) || !hasKnownPositiveAvailability(item)) return false;
      return typeof item.created_at === "string" && !Number.isNaN(Date.parse(item.created_at));
    })
    .sort(
      (a, b) => Date.parse(b.created_at as string) - Date.parse(a.created_at as string),
    );
  return dated.slice(0, resolved);
}

export function selectCampaignCustomerProducts(
  items: ProductWithInventory[],
  promotions: Promotion[],
  limit: number = CUSTOMER_DISCOVERY_DEFAULT_LIMIT,
): ProductWithInventory[] {
  const resolved = resolveLimit(limit);
  if (resolved <= 0) return [];
  const now = Date.now();
  const scopedIds = new Set<string>();
  for (const promo of promotions) {
    if (!promo?.is_active) continue;
    if (Number.isNaN(Date.parse(promo.start_date)) || Number.isNaN(Date.parse(promo.end_date))) continue;
    if (Date.parse(promo.start_date) > now || Date.parse(promo.end_date) < now) continue;
    for (const id of promo.product_ids ?? []) scopedIds.add(id);
    for (const id of promo.category_ids ?? []) scopedIds.add(`category:${id}`);
  }
  if (scopedIds.size === 0) return [];
  const matched = items.filter((item) => {
    if (!isPublishedActiveProduct(item) || !hasKnownPositiveAvailability(item)) return false;
    return scopedIds.has(item.id) || (item.category_id ? scopedIds.has(`category:${item.category_id}`) : false);
  });
  return matched.slice(0, resolved);
}
