import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute } from "@tanstack/react-router";
import { StorefrontCollectionsPage } from "@/components/StorefrontCollectionsPage";

export const Route = createFileRoute("/categories")({
  head: () => ({ meta: completeRouteMeta([{ title: "التصنيفات | متجر الأغبري" }]) }),
  component: StorefrontCollectionsPage,
});
