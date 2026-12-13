import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, Outlet } from "@tanstack/react-router";

export const Route = createFileRoute("/orders")({
  head: () => ({ meta: completeRouteMeta([{ title: "سجل الطلبات | متجر الأغبري" }]) }),
  component: () => <Outlet />,
});
