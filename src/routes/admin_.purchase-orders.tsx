import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, ClientOnly } from "@tanstack/react-router";
import { LazyAdminApp as AdminApp } from "@/components/LazyAdminApp";

import { AdminRouteFallback } from "@/components/AdminRouteFallback";
export const Route = createFileRoute("/admin_/purchase-orders")({
  head: () => ({ meta: completeRouteMeta([{ title: "أوامر الشراء | متجر الأغبري" }, { name: "robots", content: "noindex" }]) }),
  component: () => <ClientOnly fallback={<AdminRouteFallback />}><AdminApp initialView="purchase-orders" /></ClientOnly>,
});
