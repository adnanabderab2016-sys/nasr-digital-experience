import { completeRouteMeta } from "@/lib/route-metadata";
import { ClientOnly, createFileRoute } from "@tanstack/react-router";
import { StaffInvitationActivationPage } from "@/components/StaffInvitationActivationPage";

export const Route = createFileRoute("/staff/activate/$token")({
  head: () => ({
    meta: completeRouteMeta([
      { title: "تفعيل حساب الموظف | إنجاز — الأغبري" },
      { name: "robots", content: "noindex, nofollow" },
      { name: "referrer", content: "no-referrer" },
    ]),
  }),
  component: StaffInvitationRoutePage,
});

function StaffInvitationRoutePage() {
  const { token } = Route.useParams();
  return (
    <ClientOnly fallback={<main dir="rtl" role="status">جارٍ التحقق من دعوة الموظف...</main>}>
      <StaffInvitationActivationPage token={token} />
    </ClientOnly>
  );
}
