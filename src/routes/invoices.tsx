import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, ClientOnly } from "@tanstack/react-router";
import { CustomerInvoicesPage } from "@/components/CustomerWorkflows";

export const Route = createFileRoute("/invoices")({
  head: () => ({ meta: completeRouteMeta([{ title: "الفواتير | الأغبري" }, { name: "robots", content: "noindex" }]) }),
  component: () => <ClientOnly fallback={<main className="storefront" dir="rtl" role="status">جار تحميل الفواتير...</main>}><CustomerInvoicesPage /></ClientOnly>,
});
