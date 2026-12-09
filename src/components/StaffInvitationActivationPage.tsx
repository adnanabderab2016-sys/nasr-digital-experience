import { useState, type FormEvent } from "react";
import { CheckCircle2, ShieldCheck } from "lucide-react";
import { useAuth } from "@/lib/auth";
import {
  acceptOrganizationStaffInvitation,
  type OrganizationStaffInvitationRole,
} from "@/lib/organization-staff-invitations";

const TOKEN_PATTERN = /^[0-9a-f]{64}$/i;
const roleLabels: Record<OrganizationStaffInvitationRole, string> = {
  manager: "مدير",
  staff: "موظف تشغيل",
  accountant: "محاسب",
  customer_manager: "مسؤول العملاء",
};

const panelStyle = {
  maxWidth: 560,
  margin: "32px auto",
  padding: 22,
  border: "1px solid #dce8e8",
  borderRadius: 16,
  background: "#fff",
  boxShadow: "0 12px 34px rgba(22,58,62,.08)",
} as const;

export function StaffInvitationActivationPage({ token }: { token: string }) {
  const { user, ready, loading, signIn, signUp, signOut } = useAuth();
  const [mode, setMode] = useState<"register" | "login">("register");
  const [name, setName] = useState("");
  const [email, setEmail] = useState(user?.email ?? "");
  const [password, setPassword] = useState("");
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");
  const [accepted, setAccepted] = useState<{
    email: string;
    role: OrganizationStaffInvitationRole;
    replayed: boolean;
  } | null>(null);

  if (!TOKEN_PATTERN.test(token)) {
    return <main dir="rtl" style={panelStyle}><h1>رابط دعوة الموظف غير صالح</h1><p>تحقق من الرابط الذي استلمته من مدير المؤسسة.</p></main>;
  }
  if (!ready) {
    return <main dir="rtl" style={panelStyle} role="status">جارٍ التحقق من جلسة الحساب...</main>;
  }

  async function submitCredentials(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (loading || busy) return;
    setError("");
    setNotice("");
    setBusy(true);
    try {
      const normalizedEmail = email.trim().toLowerCase();
      if (mode === "register") {
        if (name.trim().length < 2) throw new Error("أدخل الاسم الكامل.");
        const result = await signUp(normalizedEmail, password, name.trim(), "email");
        if (result.existingAccount) {
          setMode("login");
          setNotice("هذا البريد مرتبط بحساب دخول. استخدم تسجيل الدخول بالبريد وكلمة المرور.");
        } else if (result.needsConfirmation) {
          setMode("login");
          setNotice("أُنشئ طلب الحساب. أكّد البريد من الرسالة الواردة، ثم افتح رابط الدعوة نفسه لقبولها.");
        } else {
          setNotice("تم إنشاء حساب الدخول. جارٍ تحميل صلاحيات الدعوة من الخادم...");
        }
      } else {
        await signIn(normalizedEmail, password);
        setNotice("تم تسجيل الدخول. جارٍ التحقق من الدعوة والبريد المثبت...");
      }
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "تعذر إكمال تسجيل الحساب.");
    } finally {
      setBusy(false);
    }
  }

  async function switchToInvitedAccount() {
    if (busy) return;
    setBusy(true);
    setError("");
    setNotice("");
    try {
      await signOut();
      setMode("register");
      setEmail("");
      setPassword("");
      setNotice("تم تسجيل الخروج. أدخل البريد الذي استلم الدعوة لتفعيل الحساب.");
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "تعذر تسجيل الخروج من الحساب الحالي.");
    } finally {
      setBusy(false);
    }
  }

  async function acceptInvitation() {
    if (!user || busy) return;
    setBusy(true);
    setError("");
    setNotice("");
    try {
      // Keep the token in component memory for a same-page retry, but remove it from
      // the address bar before the authenticated RPC to reduce accidental disclosure.
      window.history.replaceState(null, "", window.location.origin + "/");
      const result = await acceptOrganizationStaffInvitation(token);
      setAccepted({
        email: result.email,
        role: result.role,
        replayed: result.replayed,
      });
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "تعذر قبول دعوة الموظف.");
    } finally {
      setBusy(false);
    }
  }

  if (accepted) {
    return (
      <main dir="rtl" style={panelStyle}>
        <CheckCircle2 size={34} color="#21784d" />
        <h1 style={{ margin: "12px 0 8px" }}>تم قبول دعوة الموظف</h1>
        <p>تم ربط {accepted.email} بدور «{roleLabels[accepted.role]}» بعد تأكيد البريد والتحقق من المؤسسة على الخادم.</p>
        {accepted.replayed && <p role="status">هذه إعادة محاولة آمنة لعملية قبول سابقة.</p>}
        <button type="button" onClick={() => window.location.assign("/admin")}
          style={{ marginTop: 12, border: 0, borderRadius: 9, padding: "11px 16px", background: "#087f8d", color: "#fff", fontWeight: 800 }}>
          الدخول إلى لوحة الإدارة
        </button>
      </main>
    );
  }

  if (!user) {
    return (
      <main dir="rtl" style={panelStyle}>
        <div style={{ display: "flex", alignItems: "center", gap: 9 }}>
          <ShieldCheck size={27} color="#087f8d" />
          <h1 style={{ margin: 0, fontSize: 23 }}>تفعيل حساب الموظف</h1>
        </div>
        <p style={{ color: "#5d7478", lineHeight: 1.8 }}>
          أنشئ حساباً بالبريد المدعو أو سجّل الدخول به. لن تُمنح أي صلاحية قبل تأكيد البريد وقبول الدعوة والتحقق من المؤسسة على الخادم.
        </p>
        <form onSubmit={(event) => void submitCredentials(event)} style={{ display: "grid", gap: 12 }}>
          {mode === "register" && (
            <label style={{ display: "grid", gap: 5, fontWeight: 700 }}>
              الاسم الكامل
              <input required minLength={2} maxLength={160} value={name} onChange={(event) => setName(event.target.value)}
                style={{ padding: 10, border: "1px solid #cbdada", borderRadius: 8 }} />
            </label>
          )}
          <label style={{ display: "grid", gap: 5, fontWeight: 700 }}>
            البريد الإلكتروني
            <input required type="email" autoComplete="email" maxLength={254} dir="ltr" value={email}
              onChange={(event) => setEmail(event.target.value)}
              style={{ padding: 10, border: "1px solid #cbdada", borderRadius: 8 }} />
          </label>
          <label style={{ display: "grid", gap: 5, fontWeight: 700 }}>
            كلمة المرور
            <input required type="password" minLength={8} autoComplete={mode === "register" ? "new-password" : "current-password"}
              value={password} onChange={(event) => setPassword(event.target.value)}
              style={{ padding: 10, border: "1px solid #cbdada", borderRadius: 8 }} />
          </label>
          {error && <p role="alert" style={{ color: "#9b2c2c", margin: 0 }}>{error}</p>}
          {notice && <p role="status" style={{ color: "#17684d", margin: 0 }}>{notice}</p>}
          <button type="submit" disabled={loading || busy}
            style={{ border: 0, borderRadius: 9, padding: 12, background: "#087f8d", color: "#fff", fontWeight: 800 }}>
            {busy || loading ? "جارٍ التحقق..." : mode === "register" ? "إنشاء حساب بالبريد" : "تسجيل الدخول"}
          </button>
          <button type="button" disabled={busy || loading} onClick={() => { setMode(mode === "register" ? "login" : "register"); setError(""); setNotice(""); }}
            style={{ border: 0, background: "transparent", color: "#087f8d", fontWeight: 700 }}>
            {mode === "register" ? "لدي حساب بالفعل — تسجيل الدخول" : "إنشاء حساب جديد"}
          </button>
        </form>
      </main>
    );
  }

  return (
    <main dir="rtl" style={panelStyle}>
      <ShieldCheck size={30} color="#087f8d" />
      <h1 style={{ margin: "10px 0 6px" }}>قبول دعوة الموظف</h1>
      <p style={{ color: "#60777b", lineHeight: 1.8 }}>
        الحساب الحالي: <b dir="ltr">{user.email}</b>. سيطابق الخادم البريد المؤكد والمؤسسة والدور قبل تفعيل العضوية.
      </p>
      {error && <p role="alert" style={{ color: "#9b2c2c" }}>{error}</p>}
      {notice && <p role="status" style={{ color: "#17684d" }}>{notice}</p>}
      <div style={{ display: "flex", gap: 9, flexWrap: "wrap" }}>
        <button type="button" onClick={() => void acceptInvitation()} disabled={busy}
          style={{ border: 0, borderRadius: 9, padding: "12px 16px", background: "#087f8d", color: "#fff", fontWeight: 800 }}>
          {busy ? "جارٍ التحقق وقبول الدعوة..." : "تحقق من البريد وقبول الدعوة"}
        </button>
        <button type="button" onClick={() => void switchToInvitedAccount()} disabled={busy}
          style={{ border: "1px solid #cbdada", borderRadius: 9, padding: "12px 16px", background: "#fff", color: "#36585d", fontWeight: 700 }}>
          تسجيل الخروج واستخدام البريد المدعو
        </button>
      </div>
    </main>
  );
}
