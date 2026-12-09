import { useCallback, useEffect, useState } from "react";
import { Copy, RefreshCw, UserPlus, UserX } from "lucide-react";
import {
  createOrganizationStaffInvitation,
  fetchOrganizationStaffInvitations,
  revokeOrganizationStaffInvitation,
  type CreatedOrganizationStaffInvitation,
  type OrganizationStaffInvitation,
  type OrganizationStaffInvitationRole,
  type OrganizationStaffInvitationStatus,
} from "@/lib/organization-staff-invitations";

const roleOptions: Array<{
  value: OrganizationStaffInvitationRole;
  label: string;
}> = [
  { value: "staff", label: "موظف تشغيل" },
  { value: "manager", label: "مدير" },
  { value: "accountant", label: "محاسب" },
  { value: "customer_manager", label: "مسؤول العملاء" },
];

const statusLabels: Record<OrganizationStaffInvitationStatus, string> = {
  pending: "بانتظار القبول",
  accepted: "مقبولة",
  revoked: "ملغاة",
  expired: "منتهية",
};

const roleLabel = (role: OrganizationStaffInvitationRole) =>
  roleOptions.find((option) => option.value === role)?.label ?? role;

const panelStyle = {
  border: "1px solid #dbe7e8",
  borderRadius: 14,
  padding: 16,
  background: "var(--card, #fff)",
} as const;

function dateLabel(value: string): string {
  return new Date(value).toLocaleString("ar-YE", {
    dateStyle: "medium",
    timeStyle: "short",
  });
}

export function OrganizationStaffInvitations() {
  const [rows, setRows] = useState<OrganizationStaffInvitation[]>([]);
  const [email, setEmail] = useState("");
  const [role, setRole] = useState<OrganizationStaffInvitationRole>("staff");
  const [expiresHours, setExpiresHours] = useState("72");
  const [created, setCreated] = useState<CreatedOrganizationStaffInvitation | null>(null);
  const [loading, setLoading] = useState(true);
  const [creating, setCreating] = useState(false);
  const [busyId, setBusyId] = useState<string | null>(null);
  const [confirmRevokeId, setConfirmRevokeId] = useState<string | null>(null);
  const [error, setError] = useState("");
  const [notice, setNotice] = useState("");

  const load = useCallback(async () => {
    setLoading(true);
    setError("");
    try {
      setRows(await fetchOrganizationStaffInvitations());
    } catch (cause) {
      setRows([]);
      setError(cause instanceof Error ? cause.message : "تعذر تحميل سجل الدعوات.");
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => {
    void load();
  }, [load]);

  async function createInvitation(event: React.FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (creating || loading) return;
    const hours = Number(expiresHours);
    setCreating(true);
    setError("");
    setNotice("");
    setCreated(null);
    try {
      const invitation = await createOrganizationStaffInvitation(email, role, hours);
      setCreated(invitation);
      setEmail("");
      setNotice("تم إنشاء رابط الدعوة. لم يُرسل بريد تلقائي؛ انسخ الرابط وشاركه عبر قناة معتمدة.");
      await load();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "تعذر إنشاء الدعوة.");
    } finally {
      setCreating(false);
    }
  }

  async function copyLink() {
    if (!created) return;
    try {
      if (!navigator.clipboard?.writeText) throw new Error("clipboard unavailable");
      await navigator.clipboard.writeText(created.url);
      setNotice("تم نسخ رابط الدعوة.");
    } catch {
      setNotice("تعذر النسخ التلقائي. حدّد الرابط الظاهر وانسخه يدوياً.");
    }
  }

  async function revokeInvitation(invitation: OrganizationStaffInvitation) {
    if (busyId) return;
    setBusyId(invitation.invitation_id);
    setError("");
    setNotice("");
    try {
      await revokeOrganizationStaffInvitation(invitation.invitation_id);
      setConfirmRevokeId(null);
      setNotice("أكد الخادم إلغاء الدعوة وسُجل التغيير في سجل التدقيق.");
      await load();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "تعذر إلغاء الدعوة.");
    } finally {
      setBusyId(null);
    }
  }

  return (
    <section style={{ ...panelStyle, marginBottom: 16 }} aria-labelledby="staff-invitations-title">
      <header style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 12, flexWrap: "wrap" }}>
        <div>
          <h2 id="staff-invitations-title" style={{ margin: "0 0 6px", color: "#234b55" }}>
            <UserPlus size={19} style={{ verticalAlign: "middle", marginInlineEnd: 7 }} />
            دعوات الموظفين وتفعيل الحسابات
          </h2>
          <p style={{ margin: 0, color: "#60777b", fontSize: 13, lineHeight: 1.8 }}>
            الدعوة مرتبطة بهذه المؤسسة وبالبريد المؤكد. لا تمنح مدير النظام، ولا تحوّل حساب عميل إلى حساب موظف.
          </p>
        </div>
        <button type="button" onClick={() => void load()} disabled={loading || creating || busyId !== null}
          style={{ border: "1px solid #d3e1e2", background: "#fff", borderRadius: 9, padding: "9px 12px", display: "inline-flex", alignItems: "center", gap: 7, cursor: "pointer" }}>
          <RefreshCw size={15} /> تحديث السجل
        </button>
      </header>

      <form onSubmit={(event) => void createInvitation(event)} style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit,minmax(190px,1fr))", gap: 12, alignItems: "end", marginTop: 16 }}>
        <label style={{ display: "grid", gap: 6, fontSize: 13, fontWeight: 700 }}>
          البريد الإلكتروني للموظف
          <input type="email" value={email} onChange={(event) => setEmail(event.target.value)} required maxLength={254} autoComplete="email" dir="ltr"
            placeholder="employee@example.com" style={{ width: "100%", boxSizing: "border-box", border: "1px solid #cbdada", borderRadius: 9, padding: 10, font: "inherit" }} />
        </label>
        <label style={{ display: "grid", gap: 6, fontSize: 13, fontWeight: 700 }}>
          الدور المطلوب
          <select value={role} onChange={(event) => setRole(event.target.value as OrganizationStaffInvitationRole)}
            style={{ width: "100%", boxSizing: "border-box", border: "1px solid #cbdada", borderRadius: 9, padding: 10, font: "inherit", background: "#fff" }}>
            {roleOptions.map((option) => <option key={option.value} value={option.value}>{option.label}</option>)}
          </select>
        </label>
        <label style={{ display: "grid", gap: 6, fontSize: 13, fontWeight: 700 }}>
          مدة صلاحية الرابط (ساعة)
          <input type="number" min={1} max={168} step={1} value={expiresHours} onChange={(event) => setExpiresHours(event.target.value)} required
            style={{ width: "100%", boxSizing: "border-box", border: "1px solid #cbdada", borderRadius: 9, padding: 10, font: "inherit" }} />
        </label>
        <button type="submit" disabled={creating || loading}
          style={{ border: 0, borderRadius: 9, padding: "11px 14px", fontWeight: 800, background: "#087f8d", color: "#fff", cursor: creating || loading ? "not-allowed" : "pointer" }}>
          {creating ? "جارٍ إنشاء الدعوة..." : "إنشاء رابط دعوة"}
        </button>
      </form>

      {created && (
        <div style={{ marginTop: 14, border: "1px solid #c5ded6", background: "#f5fbf8", borderRadius: 10, padding: 12 }}>
          <label style={{ display: "grid", gap: 7, fontWeight: 700, fontSize: 13 }}>
            رابط الدعوة — يظهر هنا مرة واحدة فقط
            <input readOnly value={created.url} dir="ltr" onFocus={(event) => event.currentTarget.select()}
              style={{ width: "100%", boxSizing: "border-box", padding: 10, border: "1px solid #cadbd7", borderRadius: 8, background: "#fff", font: "inherit" }} />
          </label>
          <div style={{ display: "flex", alignItems: "center", gap: 10, flexWrap: "wrap", marginTop: 9 }}>
            <button type="button" onClick={() => void copyLink()} style={{ border: 0, borderRadius: 8, padding: "9px 12px", background: "#e3f0ec", color: "#164e43", fontWeight: 800, display: "inline-flex", gap: 7, alignItems: "center" }}>
              <Copy size={15} /> نسخ الرابط
            </button>
            <small style={{ color: "#496b61" }}>ينتهي {dateLabel(created.expires_at)}. احتفظ به وشاركه يدوياً؛ لا نستطيع استعادته من السجل.</small>
          </div>
        </div>
      )}

      {error && <p role="alert" style={{ marginTop: 12, color: "#9b2c2c", background: "#fff4f4", border: "1px solid #edcaca", borderRadius: 8, padding: 10 }}>{error}</p>}
      {notice && <p role="status" style={{ marginTop: 12, color: "#17684d", background: "#f5fbf8", border: "1px solid #c5ded6", borderRadius: 8, padding: 10 }}>{notice}</p>}

      <div style={{ marginTop: 18 }}>
        <h3 style={{ margin: "0 0 8px", fontSize: 15 }}>سجل الدعوات</h3>
        <p style={{ margin: "0 0 10px", color: "#6a7e81", fontSize: 12 }}>
          آخر 100 دعوة. لا يعرض السجل رمز الدعوة ولا يستطيع إعادة إظهار الرابط بعد إغلاق رسالة الإنشاء.
        </p>
        {loading ? <p role="status">جارٍ تحميل سجل الدعوات...</p> : rows.length === 0 ? (
          <p role="status" style={{ padding: 12, border: "1px dashed #cbdada", borderRadius: 9, color: "#60777b" }}>لا توجد دعوات موظفين مسجلة لهذه المؤسسة.</p>
        ) : (
          <div style={{ display: "grid", gap: 9 }}>
            {rows.map((invitation) => (
              <article key={invitation.invitation_id} style={{ display: "flex", justifyContent: "space-between", alignItems: "center", flexWrap: "wrap", gap: 12, borderTop: "1px solid #e5eeee", paddingTop: 11 }}>
                <div style={{ minWidth: 220 }}>
                  <strong dir="auto">{invitation.invited_email}</strong>
                  <div style={{ display: "flex", gap: 8, flexWrap: "wrap", marginTop: 4, color: "#60777b", fontSize: 12 }}>
                    <span>{roleLabel(invitation.invited_role)}</span>
                    <span>· {statusLabels[invitation.status]}</span>
                  </div>
                  <small style={{ display: "block", color: "#71868a", marginTop: 4 }}>
                    ينتهي {dateLabel(invitation.expires_at)} · {invitation.account_linked ? "تم إنشاء ملف الدخول" : invitation.account_created ? "ملف الدعوة قيد الربط" : "لم ينشأ ملف الدخول بعد"}
                    {invitation.accepted_at ? " · قُبلت " + dateLabel(invitation.accepted_at) : ""}
                  </small>
                </div>
                {invitation.status === "pending" && (
                  <div style={{ display: "flex", alignItems: "center", gap: 7 }}>
                    {confirmRevokeId === invitation.invitation_id ? (
                      <>
                        <button type="button" disabled={busyId !== null} onClick={() => void revokeInvitation(invitation)}
                          style={{ border: 0, borderRadius: 8, padding: "8px 10px", background: "#9e3030", color: "#fff", fontWeight: 700 }}>
                          {busyId === invitation.invitation_id ? "جارٍ الإلغاء..." : "تأكيد الإلغاء"}
                        </button>
                        <button type="button" disabled={busyId !== null} onClick={() => setConfirmRevokeId(null)}
                          style={{ border: "1px solid #d9e3e3", borderRadius: 8, padding: "8px 10px", background: "#fff" }}>تراجع</button>
                      </>
                    ) : (
                      <button type="button" disabled={busyId !== null} onClick={() => setConfirmRevokeId(invitation.invitation_id)}
                        style={{ border: "1px solid #edcccc", borderRadius: 8, padding: "8px 10px", background: "#fff7f7", color: "#922b2b", display: "inline-flex", alignItems: "center", gap: 6 }}>
                        <UserX size={14} /> إلغاء الدعوة
                      </button>
                    )}
                  </div>
                )}
              </article>
            ))}
          </div>
        )}
      </div>
    </section>
  );
}
