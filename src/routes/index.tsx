import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, ClientOnly, useNavigate } from "@tanstack/react-router";
import { Storefront } from "@/components/Storefront";
import { buildAghbariDocumentTitle } from "@/lib/aghbari-brand";

export const Route = createFileRoute("/")({
  head: () => ({
    meta: completeRouteMeta([
      { title: buildAghbariDocumentTitle("متجر الجملة للمواد الغذائية") },
      { name: "description", content: "متجر الأغبري للتجارة بالجملة: كتالوج المواد الغذائية، أسعار ومخزون مباشر، وطلب سريع للمنشآت." },
      { property: "og:title", content: buildAghbariDocumentTitle("متجر الجملة للمواد الغذائية") },
      { property: "og:description", content: "متجر الجملة B2B للمواد الغذائية مع أسعار ومخزون مباشر." },
      { property: "og:type", content: "website" },
      { name: "twitter:card", content: "summary_large_image" },
    ]),
  }),
  component: StorePage,
});

function StorePage() {
  const navigate = useNavigate();
  return (
    <ClientOnly fallback={<main className="storefront" dir="rtl" style={{ minHeight: "100vh" }} role="status">جار تحميل المتجر...</main>}>
      <Storefront onExit={() => void navigate({ to: "/admin" })} />
    </ClientOnly>
  );
}
