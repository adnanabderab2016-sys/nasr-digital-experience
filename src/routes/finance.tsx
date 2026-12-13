import { completeRouteMeta } from "@/lib/route-metadata";
import { ClientOnly, createFileRoute } from "@tanstack/react-router";
import { CustomerFinanceCenterPage } from "@/components/CustomerFinanceCenter";

export const Route = createFileRoute("/finance")({
  head: () => ({
    meta: completeRouteMeta([
      { title: "المركز المالي | إنجاز" },
      { name: "description", content: "مراجعة مصدر الحساب المالي وكشف الحساب المعتمد لحساب العميل." },
      { name: "robots", content: "noindex" },
    ]),
  }),
  component: () => (
    <ClientOnly fallback={<main className="storefront" dir="rtl" role="status">جارٍ تحميل المركز المالي...</main>}>
      <CustomerFinanceCenterPage />
    </ClientOnly>
  ),
});
