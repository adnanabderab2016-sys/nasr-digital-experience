import { describe, expect, it } from "vitest";
import { parseCatalogSearch } from "./catalog-search";

const brandId = "a2000000-0000-4000-8000-000000000002";
const categoryId = "b2000000-0000-4000-8000-000000000003";

describe("catalog route search", () => {
  it("restores category, brand, alternate unit, availability and price-displayability filters", () => {
    expect(parseCatalogSearch({
      q: "  أرز  ",
      category: categoryId,
      available: "1",
      brand: brandId,
      unit: " كرتون ",
      priced: "1",
    })).toEqual({
      q: "أرز",
      category: categoryId,
      available: "1",
      brand: brandId,
      unit: "كرتون",
      priced: "1",
    });
  });

  it("drops malformed identifiers and oversized or blank units", () => {
    expect(parseCatalogSearch({
      category: "not-a-uuid",
      brand: "//another-tenant",
      unit: "ك".repeat(41),
      priced: "yes",
      available: "true",
    })).toEqual({});
  });

  it("does not preserve advanced facets when they are explicitly cleared", () => {
    expect(parseCatalogSearch({
      q: "أرز",
      category: categoryId,
      available: "1",
      brand: "",
      unit: "",
      priced: "",
    })).toEqual({ q: "أرز", category: categoryId, available: "1" });
  });

  it("normalizes numeric and string search flags to the same route state", () => {
    expect(parseCatalogSearch({ available: 1, priced: 1 })).toEqual({
      available: "1",
      priced: "1",
    });
    expect(parseCatalogSearch({ available: "1", priced: "1" })).toEqual({
      available: "1",
      priced: "1",
    });
  });

  it("bounds search text before putting it back in the route state", () => {
    expect(parseCatalogSearch({ q: "أ".repeat(500) }).q?.length).toBeLessThanOrEqual(120);
  });
});
