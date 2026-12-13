import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, ClientOnly } from "@tanstack/react-router";
import { AdminApp } from "@/components/AghbariApp";

import { AdminRouteFallback } from "@/components/AdminRouteFallback";
export const Route = createFileRoute("/admin_/customers")({
  head: () => ({ meta: completeRouteMeta([{ title: "إدارة العملاء | الأغبري" }, { name: "robots", content: "noindex" }]) }),
  component: () => <ClientOnly fallback={<AdminRouteFallback />}><AdminApp initialView="customers" /></ClientOnly>,
});
