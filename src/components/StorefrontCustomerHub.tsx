import { useEffect, useState } from "react";
import { Link } from "@tanstack/react-router";
import {
  Building2,
  ClipboardList,
  PackageCheck,
  ShoppingBag,
  ShoppingCart,
  Wallet,
  type LucideIcon,
} from "lucide-react";
import { useAuth } from "@/lib/auth";
import { fetchMyCustomerAccountProfile, type CustomerAccountProfile } from "@/lib/customer-account-profile";

type CustomerShortcut = {
  to: string;
  title: string;
  description: string;
  icon: LucideIcon;
};

export type CustomerHomeHubIdentity = {
  profileId: string;
  isStaff: boolean;
  roles: readonly string[];
};

export function shouldShowCustomerHomeHub(user: CustomerHomeHubIdentity | null | undefined): boolean {
  return Boolean(
    user &&
    typeof user.profileId === "string" &&
    user.profileId.trim().length > 0 &&
    user.isStaff === false &&
    Array.isArray(user.roles) &&
    user.roles.includes("customer")
  );
}

const quickActions: readonly CustomerShortcut[] = [
  { to: "/catalog", title: "تصفح الأصناف", description: "الكتالوج والأسعار المخصصة لحسابك", icon: ShoppingBag },
  { to: "/cart", title: "سلة المشتريات", description: "راجع الكميات قبل إرسال الطلب", icon: ShoppingCart },
  { to: "/orders", title: "طلباتي", description: "تابع الاعتماد والتجهيز والتسليم", icon: PackageCheck },
  { to: "/reorder", title: "إعادة الطلب", description: "قوائمك الدورية وقوالب مشترياتك", icon: ClipboardList },
  { to: "/finance", title: "مركزي المالي", description: "المصدر المالي والبيانات المصرح بها", icon: Wallet },
  { to: "/company/members", title: "مستخدمو المنشأة", description: "إدارة الأعضاء وفق صلاحيات حسابك", icon: Building2 },
];

export const CUSTOMER_HOME_SECTIONS = [{ title: "اختصارات حساب التاجر", items: quickActions }] as const;
export const CUSTOMER_HOME_SHORTCUTS: readonly CustomerShortcut[] = quickActions;

const ACCOUNT_STATUS_LABELS: Record<CustomerAccountProfile["status"], string> = {
  pending: "الحساب قيد المراجعة",
  approved: "الحساب معتمد",
  rejected: "طلب الحساب مرفوض",
  frozen: "الحساب مجمّد",
  blocked: "الحساب محظور",
  archived: "الحساب مؤرشف",
};

function formatAccountUpdatedAt(value: string): string {
  try {
    return new Intl.DateTimeFormat("ar-YE", {
      dateStyle: "medium",
      timeStyle: "short",
    }).format(new Date(value));
  } catch {
    return "التاريخ غير متاح";
  }
}

export function StorefrontCustomerHub() {
  const { user, sessionRevision } = useAuth();
  const profileId = user?.profileId ?? "";
  const roleKey = Array.isArray(user?.roles) ? [...user.roles].sort().join("|") : "";
  const [profile, setProfile] = useState<CustomerAccountProfile | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");
  const [retryCount, setRetryCount] = useState(0);

  useEffect(() => {
    if (!shouldShowCustomerHomeHub(user)) {
      setProfile(null);
      setLoading(false);
      setError("");
      return;
    }

    let active = true;
    setProfile(null);
    setLoading(true);
    setError("");

    void fetchMyCustomerAccountProfile()
      .then((value) => {
        if (active) setProfile(value);
      })
      .catch((cause: unknown) => {
        if (active) {
          setError(cause instanceof Error ? cause.message : "تعذر التحقق من الملف التجاري.");
        }
      })
      .finally(() => {
        if (active) setLoading(false);
      });

    return () => {
      active = false;
    };
  }, [profileId, roleKey, sessionRevision, retryCount, user?.isStaff]);

  const authenticatedCustomer = user;
  if (!authenticatedCustomer || !shouldShowCustomerHomeHub(authenticatedCustomer)) return null;

  const businessName = profile?.business_name.trim() || authenticatedCustomer.name.trim() || "حسابك التجاري";
  const statusLabel = profile ? ACCOUNT_STATUS_LABELS[profile.status] : null;
  const updatedAt = profile ? formatAccountUpdatedAt(profile.updated_at) : null;

  return (
    <section
      aria-labelledby="sf-customer-hub-title"
      data-testid="storefront-customer-hub"
      style={{
        margin: "0 0 18px",
        padding: "18px",
        border: "1px solid #dce9e8",
        borderRadius: 18,
        background: "linear-gradient(145deg, #ffffff 0%, #f3faf7 100%)",
      }}
    >
      <div style={{ display: "flex", alignItems: "flex-start", justifyContent: "space-between", flexWrap: "wrap", gap: 14 }}>
        <div style={{ minWidth: 0 }}>
          <span style={{ color: "#087f8d", fontSize: 11, fontWeight: 900 }}>مساحة التاجر في إنجاز</span>
          <h2 id="sf-customer-hub-title" style={{ margin: "5px 0 4px", color: "#173b3e", fontSize: 20, fontWeight: 900 }}>
            مرحباً، {businessName}
          </h2>
          <p style={{ margin: 0, color: "#61777a", fontSize: 12, lineHeight: 1.8 }}>
            مشترياتك وطلباتك وخدمات منشأتك في مكان واحد.
          </p>
        </div>

        <div
          aria-live="polite"
          style={{
            display: "grid",
            gap: 5,
            minWidth: 190,
            padding: "10px 13px",
            border: "1px solid #dce9e8",
            borderRadius: 12,
            background: "#ffffff",
          }}
        >
          <span style={{ color: "#718487", fontSize: 10, fontWeight: 800 }}>حالة الحساب التجاري</span>
          {loading ? (
            <span role="status" style={{ color: "#42666b", fontSize: 12 }}>جار التحقق من الحساب...</span>
          ) : error ? (
            <>
              <span role="alert" style={{ color: "#8a6721", fontSize: 12 }}>تعذر التحقق من الحالة</span>
              <button
                type="button"
                onClick={() => setRetryCount((current) => current + 1)}
                style={{ justifySelf: "start", padding: 0, border: 0, background: "transparent", color: "#087f8d", fontSize: 11, fontWeight: 800, cursor: "pointer" }}
              >
                إعادة المحاولة
              </button>
            </>
          ) : (
            <strong style={{ color: profile?.status === "approved" ? "#17684d" : "#8a6721", fontSize: 13 }}>
              {statusLabel ?? "الحالة غير متاحة"}
            </strong>
          )}
          {profile ? (
            <small style={{ color: "#718487", fontSize: 10 }}>
              آخر تحديث: {updatedAt}
            </small>
          ) : null}
        </div>
      </div>

      <nav aria-label="اختصارات حساب التاجر" style={{ display: "grid", gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 165px), 1fr))", gap: 9, marginTop: 16 }}>
        {quickActions.map(({ to, title, description, icon: Icon }) => (
          <Link
            key={to}
            to={to as never}
            style={{
              display: "flex",
              alignItems: "center",
              gap: 9,
              minWidth: 0,
              minHeight: 58,
              padding: "10px 11px",
              border: "1px solid #e1ecea",
              borderRadius: 12,
              background: "#ffffff",
              color: "#17484d",
              textDecoration: "none",
            }}
          >
            <span aria-hidden="true" style={{ width: 32, height: 32, flex: "0 0 32px", display: "grid", placeItems: "center", borderRadius: 9, background: "#e8f4f1", color: "#087f8d" }}>
              <Icon size={17} />
            </span>
            <span style={{ display: "grid", gap: 2, minWidth: 0 }}>
              <strong style={{ fontSize: 12, lineHeight: 1.5 }}>{title}</strong>
              <small style={{ color: "#718487", fontSize: 10, lineHeight: 1.5 }}>{description}</small>
            </span>
          </Link>
        ))}
      </nav>
    </section>
  );
}
