import { describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({ rpc: vi.fn() }));
vi.mock("@/lib/supabase", () => ({ supabase: { rpc: mocks.rpc } }));

import { fetchStorefrontCatalogPage, parseStorefrontCartProductDetailsRow, parseStorefrontCatalogFilters } from "./storefront-catalog";

const baseRow = {
  id: "a2000000-0000-4000-8000-000000000001",
  name: "أرز بسمتي",
  item_code: "RICE-A",
  unit: "كيس",
  display_price: null,
  created_at: "2026-11-01T00:00:00.000Z",
  min_order_quantity: 2,
  order_quantity_multiple: 2,
  inventory: null,
};

describe("storefront catalog product freshness", () => {
  it("preserves the exact server updated_at timestamp for the product detail screen", () => {
    const updatedAt = "2026-11-19T08:15:00.000Z";
    const product = parseStorefrontCartProductDetailsRow({ ...baseRow, updated_at: updatedAt });
    expect(product.updated_at).toBe(updatedAt);
  });

  it("does not fabricate a freshness timestamp when the server omits it or returns an invalid value", () => {
    const withoutTimestamp = parseStorefrontCartProductDetailsRow(baseRow);
    const malformedTimestamp = parseStorefrontCartProductDetailsRow({
      ...baseRow,
      updated_at: "not-a-timestamp",
    });
    expect(withoutTimestamp).not.toHaveProperty("updated_at");
    expect(malformedTimestamp).not.toHaveProperty("updated_at");
  });
});

const CATEGORY_ID = "2c4a6e80-1234-4abc-8def-1234567890ab";

describe("storefront catalog category filter boundary", () => {
  it("rejects a malformed category ID before calling the catalog RPC", async () => {
    mocks.rpc.mockReset();

    await expect(fetchStorefrontCatalogPage({
      search: "",
      categoryId: "not-a-category",
      page: 1,
      availableOnly: false,
    })).rejects.toThrow("معرّف التصنيف");

    expect(mocks.rpc).not.toHaveBeenCalled();
  });

  it("forwards a valid category UUID unchanged to the tenant-scoped catalog RPC", async () => {
    mocks.rpc.mockReset().mockResolvedValueOnce({
      data: {
        page: 1,
        page_size: 1,
        total_count: 0,
        total_pages: 0,
        items: [],
      },
      error: null,
    });

    await fetchStorefrontCatalogPage({
      search: "أرز",
      categoryId: CATEGORY_ID,
      page: 1,
      pageSize: 1,
      availableOnly: false,
    });

    expect(mocks.rpc).toHaveBeenCalledWith("get_storefront_catalog_page", {
      p_search: "أرز",
      p_category_id: CATEGORY_ID,
      p_page: 1,
      p_page_size: 1,
      p_available_only: false,
      p_brand_id: null,
      p_unit: null,
      p_price_displayable_only: false,
      p_product_id: null,
    });
  });

  it("keeps advanced filters disabled for an older server response without a filters projection", () => {
    expect(parseStorefrontCatalogFilters(undefined)).toEqual({
      brands: [],
      units: [],
      supportsBrandFilter: false,
      supportsUnitFilter: false,
      supportsPriceDisplayableOnly: false,
    });
  });

  it("enables supported facets when the current server returns complete tenant-wide filter arrays", () => {
    expect(parseStorefrontCatalogFilters({
      brands: [{ id: "a2000000-0000-4000-8000-000000000002", name: "الأغبري", name_en: null }],
      units: ["كيس", "كرتون"],
    })).toEqual({
      brands: [{ id: "a2000000-0000-4000-8000-000000000002", name: "الأغبري", name_en: null }],
      units: ["كيس", "كرتون"],
      supportsBrandFilter: true,
      supportsUnitFilter: true,
      supportsPriceDisplayableOnly: true,
    });
  });

  it("forwards brand, base/alternate unit, price-displayability and product scope to the same server RPC", async () => {
    mocks.rpc.mockReset().mockResolvedValueOnce({
      data: {
        page: 2,
        page_size: 1,
        total_count: 2,
        total_pages: 2,
        filters: { brands: [], units: ["كيس", "كرتون"] },
        items: [{ ...baseRow, id: "a2000000-0000-4000-8000-000000000009", display_price: 42.75 }],
      },
      error: null,
    });

    const brandId = "a2000000-0000-4000-8000-000000000002";
    const productId = "a2000000-0000-4000-8000-000000000003";
    const result = await fetchStorefrontCatalogPage({
      search: "أرز",
      categoryId: null,
      page: 2,
      pageSize: 1,
      availableOnly: true,
      brandId,
      unit: " كرتون ",
      priceDisplayableOnly: true,
      productId,
    });

    expect(mocks.rpc).toHaveBeenCalledWith("get_storefront_catalog_page", {
      p_search: "أرز",
      p_category_id: null,
      p_page: 2,
      p_page_size: 1,
      p_available_only: true,
      p_brand_id: brandId,
      p_unit: "كرتون",
      p_price_displayable_only: true,
      p_product_id: productId,
    });
    expect(result).toMatchObject({
      page: 2,
      pageSize: 1,
      totalCount: 2,
      totalPages: 2,
      filters: {
        supportsBrandFilter: true,
        supportsUnitFilter: true,
        supportsPriceDisplayableOnly: true,
      },
    });
    expect(result.items).toHaveLength(1);
    expect(result.items[0].display_price).toBe(42.75);
  });

  it("forwards cleared advanced filters as null/false rather than retaining stale URL values", async () => {
    mocks.rpc.mockReset().mockResolvedValueOnce({
      data: {
        page: 1,
        page_size: 24,
        total_count: 0,
        total_pages: 0,
        filters: { brands: [], units: [] },
        items: [],
      },
      error: null,
    });

    await fetchStorefrontCatalogPage({
      search: "",
      categoryId: null,
      page: 1,
      availableOnly: false,
      brandId: "",
      unit: " ",
      priceDisplayableOnly: false,
      productId: "",
    });

    expect(mocks.rpc).toHaveBeenCalledWith("get_storefront_catalog_page", {
      p_search: "",
      p_category_id: null,
      p_page: 1,
      p_page_size: 24,
      p_available_only: false,
      p_brand_id: null,
      p_unit: null,
      p_price_displayable_only: false,
      p_product_id: null,
    });
  });
});
