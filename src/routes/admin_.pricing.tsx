import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, ClientOnly } from "@tanstack/react-router";
import { LazyAdminApp as AdminApp } from "@/components/LazyAdminApp";

import { AdminRouteFallback } from "@/components/AdminRouteFallback";
export const Route = createFileRoute("/admin_/pricing")({
  head: () => ({ meta: completeRouteMeta([{ title: "التسعير والمخزون | الأغبري" }, { name: "robots", content: "noindex" }]) }),
  component: () => <ClientOnly fallback={<AdminRouteFallback />}><AdminApp initialView="pricing" /></ClientOnly>,
});
