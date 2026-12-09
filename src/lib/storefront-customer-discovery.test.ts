import { describe, expect, it } from "vitest";
import type { ProductWithInventory, Promotion } from "@/lib/types";
import {
  selectCampaignCustomerProducts,
  selectFeaturedCustomerProducts,
  selectLatestCustomerProducts,
} from "./storefront-customer-discovery";

function product(
  id: string,
  overrides: Partial<ProductWithInventory> = {},
): ProductWithInventory {
  return {
    id,
    name: id,
    item_code: id,
    unit: "كرتون",
    category_id: null,
    is_featured: true,
    is_active: true,
    status: "active",
    created_at: "2026-12-01T10:00:00.000Z",
    inventory: { quantity_available: 5 } as ProductWithInventory["inventory"],
    ...overrides,
  } as ProductWithInventory;
}

const activePromotion: Promotion = {
  id: "campaign-1",
  title: "حملة منشورة",
  description: null,
  discount_type: "percentage",
  discount_value: 10,
  product_ids: ["campaign-item"],
  category_ids: ["category-in-campaign"],
  start_date: "2026-12-01",
  end_date: "2026-12-31",
  is_active: true,
  created_at: "2026-11-30T00:00:00.000Z",
};

describe("selectFeaturedCustomerProducts", () => {
  it("shows only server-featured active products with known positive availability", () => {
    const result = selectFeaturedCustomerProducts([
      product("featured"),
      product("not-featured", { is_featured: false }),
      product("inactive", { status: "inactive" }),
      product("out-of-stock", { inventory: { quantity_available: 0 } as ProductWithInventory["inventory"] }),
      product("unknown-stock", { inventory: undefined }),
      product("not-published", { is_active: false }),
    ]);

    expect(result.map((item) => item.id)).toEqual(["featured"]);
  });

  it("caps the section and treats a zero/invalid limit as empty", () => {
    const items = Array.from({ length: 12 }, (_, index) => product("product-" + index));
    expect(selectFeaturedCustomerProducts(items, 3)).toHaveLength(3);
    expect(selectFeaturedCustomerProducts(items, 0)).toEqual([]);
    expect(selectFeaturedCustomerProducts(items, Number.NaN)).toHaveLength(8);
  });
});

describe("selectLatestCustomerProducts", () => {
  it("orders valid publication dates and excludes unknown or unavailable stock", () => {
    const result = selectLatestCustomerProducts([
      product("older", { created_at: "2026-11-01T00:00:00.000Z" }),
      product("newest", { created_at: "2026-12-04T00:00:00.000Z" }),
      product("middle", { created_at: "2026-12-02T00:00:00.000Z" }),
      product("unknown-date", { created_at: undefined }),
      product("invalid-date", { created_at: "not-a-date" }),
      product("unknown-stock", { inventory: undefined }),
      product("out-of-stock", { inventory: { quantity_available: 0 } as ProductWithInventory["inventory"] }),
    ]);

    expect(result.map((item) => item.id)).toEqual(["newest", "middle", "older"]);
  });
});

describe("selectCampaignCustomerProducts", () => {
  it("selects only current server-published campaign product/category scope", () => {
    const result = selectCampaignCustomerProducts([
      product("campaign-item"),
      product("category-item", { category_id: "category-in-campaign" }),
      product("unrelated-item", { is_featured: true }),
      product("unknown-stock", { inventory: undefined }),
      product("inactive-campaign-item", { status: "inactive" }),
    ], [activePromotion]);

    expect(result.map((item) => item.id)).toEqual(["campaign-item", "category-item"]);
  });

  it("does not manufacture campaign scope or show products from inactive campaigns", () => {
    expect(selectCampaignCustomerProducts([product("campaign-item")], [])).toEqual([]);
    expect(selectCampaignCustomerProducts([product("campaign-item")], [{ ...activePromotion, is_active: false }])).toEqual([]);
  });
});
