import { completeRouteMeta } from "@/lib/route-metadata";
import { ClientOnly, createFileRoute } from "@tanstack/react-router";
import { LazyAdminApp as AdminApp } from "@/components/LazyAdminApp";
import { AdminRouteFallback } from "@/components/AdminRouteFallback";

export const Route = createFileRoute("/admin_/exports")({
  head: () => ({ meta: completeRouteMeta([{ title: "تصدير الطلبات | متجر الأغبري" }, { name: "robots", content: "noindex" }]) }),
  component: () => (
    <ClientOnly fallback={<AdminRouteFallback />}>
      <AdminApp initialView="exports" />
    </ClientOnly>
  ),
});
