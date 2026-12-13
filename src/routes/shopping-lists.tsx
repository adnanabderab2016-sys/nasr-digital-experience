import { completeRouteMeta } from "@/lib/route-metadata";
import { ClientOnly, createFileRoute } from "@tanstack/react-router";
import { CustomerShoppingListsWorkspace } from "@/components/CustomerShoppingListsWorkspace";

export const Route = createFileRoute("/shopping-lists")({
  head: () => ({
    meta: completeRouteMeta([
      { title: "قوائم الشراء الدورية | متجر الأغبري" },
      { name: "description", content: "احفظ قوائم مشتريات منشأتك وشاركها واستوردها وراجعها قبل تحميلها إلى السلة." },
      { name: "robots", content: "noindex" },
    ]),
  }),
  component: () => (
    <ClientOnly fallback={<main className="storefront" dir="rtl" role="status">جار تحميل قوائم مشترياتك...</main>}>
      <CustomerShoppingListsWorkspace />
    </ClientOnly>
  ),
});
