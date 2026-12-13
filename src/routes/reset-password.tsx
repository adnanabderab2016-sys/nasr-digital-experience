import { completeRouteMeta } from "@/lib/route-metadata";
import { useState, type FormEvent } from "react";
import { createFileRoute, useNavigate } from "@tanstack/react-router";
import { supabase } from "@/lib/supabase";

export const Route = createFileRoute("/reset-password")({
  head: () => ({
    meta: completeRouteMeta([
      { title: "تعيين كلمة مرور جديدة | الأغبري" },
      { name: "robots", content: "noindex, nofollow" },
      { name: "referrer", content: "no-referrer" },
      { name: "description", content: "أعد تعيين كلمة مرور حسابك في الأغبري." },
      { property: "og:title", content: "تعيين كلمة مرور جديدة | الأغبري" },
      { property: "og:description", content: "أعد تعيين كلمة مرور حسابك." },
    ]),
  }),
  component: ResetPage,
});

function ResetPage() {
  const navigate = useNavigate();
  const [password, setPassword] = useState("");
  const [msg, setMsg] = useState("");
  const [busy, setBusy] = useState(false);

  async function submit(e: FormEvent) {
    e.preventDefault();
    if (password.length < 8) {
      setMsg("كلمة المرور يجب أن تكون 8 أحرف على الأقل");
      return;
    }

    setBusy(true);
    setMsg("");
    try {
      // Keep the authenticated Supabase recovery session as the only password-update path.
      const { error } = await supabase.auth.updateUser({ password });
      if (error) {
        setMsg("انتهت صلاحية الرابط أو حدث خطأ. اطلب رابطاً جديداً.");
        return;
      }
      void navigate({ to: "/" });
    } catch {
      // Network/transport rejection must not leave the form stuck or look successful.
      setMsg("تعذر الاتصال بالخادم. تحقق من اتصالك ثم حاول مجدداً.");
    } finally {
      setBusy(false);
    }
  }

  return (
    <div className="login-screen" dir="rtl"><div className="login-right" style={{ margin: "auto" }}>
      <form className="login-form" onSubmit={submit}>
        <h1>تعيين كلمة مرور جديدة</h1>
        <label className="login-field"><span>كلمة المرور الجديدة</span><div className="login-input-wrap"><input type="password" value={password} onChange={(e) => setPassword(e.target.value)} autoComplete="new-password" /></div></label>
        {msg && <div className="login-error" role="alert">{msg}</div>}
        <button className="login-submit" type="submit" disabled={busy}>{busy ? "جارٍ الحفظ..." : "حفظ"}</button>
      </form>
    </div></div>
  );
}
