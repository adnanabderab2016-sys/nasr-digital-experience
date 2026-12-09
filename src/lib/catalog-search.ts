import { MAX_CATALOG_SEARCH_LENGTH } from "@/lib/commerce-utils";

const CATALOG_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type CatalogSearch = {
  q?: string;
  category?: string;
  available?: "1";
  brand?: string;
  unit?: string;
  priced?: "1";
};

/**
 * Keep only bounded catalog state in the URL. Invalid filters are dropped instead
 * of being passed to the server as malformed identifiers or unbounded text.
 */
export function parseCatalogSearch(search: Record<string, unknown>): CatalogSearch {
  const parsed: CatalogSearch = {};
  if (typeof search.q === "string" && search.q.trim()) {
    parsed.q = search.q.trim().slice(0, MAX_CATALOG_SEARCH_LENGTH);
  }
  if (typeof search.category === "string" && CATALOG_UUID.test(search.category.trim())) {
    parsed.category = search.category.trim();
  }
  if (search.available === "1" || search.available === 1) parsed.available = "1";
  if (typeof search.brand === "string" && CATALOG_UUID.test(search.brand.trim())) {
    parsed.brand = search.brand.trim();
  }
  if (typeof search.unit === "string" && search.unit.trim().length > 0 && search.unit.trim().length <= 40) {
    parsed.unit = search.unit.trim();
  }
  if (search.priced === "1" || search.priced === 1) parsed.priced = "1";
  return parsed;
}
