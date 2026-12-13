import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute } from "@tanstack/react-router";
import { AdvancedStorefrontSearchPage } from "@/components/AdvancedStorefrontSearchPage";

export const Route = createFileRoute("/search/advanced")({
  head: () => ({ meta: completeRouteMeta([{ title: "البحث المتقدم | متجر الأغبري" }]) }),
  component: AdvancedStorefrontSearchPage,
});
