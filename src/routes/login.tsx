import { completeRouteMeta } from "@/lib/route-metadata";
import { createFileRoute, ClientOnly, useNavigate } from "@tanstack/react-router";
import { Login } from "@/components/Login";

export const Route = createFileRoute("/login")({
  head: () => ({
    meta: completeRouteMeta([
      { title: "تسجيل الدخول | الأغبري" },
      { name: "description", content: "سجّل الدخول أو أنشئ حساباً تجارياً في منصة الأغبري." },
      { property: "og:title", content: "تسجيل الدخول | الأغبري" },
      { property: "og:description", content: "الدخول إلى حسابك التجاري في الأغبري." },
    ]),
  }),
  component: LoginPage,
});

function LoginPage() {
  const navigate = useNavigate();
  return <ClientOnly fallback={<main className="storefront" dir="rtl" role="status">جار تحميل تسجيل الدخول...</main>}><Login onDone={() => void navigate({ to: "/" })} /></ClientOnly>;
}
