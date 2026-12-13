import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, ClientOnly } from "@tanstack/react-router";
import { BarcodeWorkspacePage } from "@/components/CustomerWorkflows";

export const Route = createFileRoute("/barcode")({
  head: () => ({ meta: completeRouteMeta([{ title: "ماسح الباركود | الأغبري" }, { name: "robots", content: "noindex" }]) }),
  component: () => <ClientOnly fallback={<main className="storefront" dir="rtl" role="status">جار تحميل ماسح الباركود...</main>}><BarcodeWorkspacePage /></ClientOnly>,
});
