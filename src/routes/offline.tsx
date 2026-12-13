import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, ClientOnly } from "@tanstack/react-router";
import { OfflineWorkspacePage } from "@/components/CustomerWorkflows";

export const Route = createFileRoute("/offline")({
  head: () => ({ meta: completeRouteMeta([{ title: "العمل دون اتصال | الأغبري" }, { name: "robots", content: "noindex" }]) }),
  component: () => <ClientOnly fallback={<main className="storefront" dir="rtl" role="status">جار تحميل مساحة العمل دون اتصال...</main>}><OfflineWorkspacePage /></ClientOnly>,
});
