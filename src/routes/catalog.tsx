import { completeRouteMeta } from "@/lib/route-metadata";
import { ClientOnly, createFileRoute, useNavigate } from "@tanstack/react-router";
import { Storefront } from "@/components/Storefront";
import { parseCatalogSearch } from "@/lib/catalog-search";

export const Route = createFileRoute("/catalog")({
  validateSearch: (search: Record<string, unknown>) => parseCatalogSearch(search),
  head: () => ({
    meta: completeRouteMeta([
      { title: "الكتالوج | متجر الأغبري" },
      { name: "description", content: "كتالوج حي لأصناف متجر الأغبري مع بحث وتصنيف وفق بيانات الخادم." },
    ]),
  }),
  component: CatalogPage,
});

function CatalogLoadingState() {
  return (
    <main className="storefront" dir="rtl" role="status">
      جار تحميل الكتالوج...
    </main>
  );
}

type CatalogStorefrontProps = {
  query: string;
  categoryId?: string;
  availableOnly: boolean;
  brandId?: string;
  unit?: string;
  priceDisplayableOnly: boolean;
  onExit: () => void;
};

function CatalogStorefront({ query, categoryId, availableOnly, brandId, unit, priceDisplayableOnly, onExit }: CatalogStorefrontProps) {
  return (
    <Storefront
      initialQuery={query}
      initialCategoryId={categoryId}
      initialAvailableOnly={availableOnly}
      initialBrandId={brandId}
      initialUnit={unit}
      initialPriceDisplayableOnly={priceDisplayableOnly}
      onExit={onExit}
    />
  );
}

function CatalogPage() {
  const navigate = useNavigate();
  const { q, category, available, brand, unit, priced } = Route.useSearch();
  const onExit = () => void navigate({ to: "/admin" });

  return (
    <ClientOnly fallback={<CatalogLoadingState />}>
      <CatalogStorefront
        query={q ?? ""}
        categoryId={category}
        availableOnly={available === "1"}
        brandId={brand}
        unit={unit}
        priceDisplayableOnly={priced === "1"}
        onExit={onExit}
      />
    </ClientOnly>
  );
}
