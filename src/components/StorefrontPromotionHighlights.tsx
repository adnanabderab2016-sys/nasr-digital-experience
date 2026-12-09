import { Link } from "@tanstack/react-router";
import { CalendarDays, Tag } from "lucide-react";
import type { Promotion } from "@/lib/types";

export function StorefrontPromotionHighlights({ promotions }: { promotions: readonly Promotion[] }) {
  const activePromotions = promotions.filter((promotion) => promotion.is_active);

  if (activePromotions.length === 0) return null;

  return (
    <section
      aria-labelledby="sf-promotion-highlights-title"
      data-testid="storefront-promotion-highlights"
      style={{ margin: "18px 0 22px" }}
    >
      <header style={{ display: "flex", alignItems: "center", justifyContent: "space-between", gap: 12, flexWrap: "wrap", marginBottom: 12 }}>
        <div>
          <span style={{ color: "#9a7428", fontSize: 11, fontWeight: 900 }}>حملات معتمدة</span>
          <h2 id="sf-promotion-highlights-title" style={{ margin: "4px 0 0", color: "#264b4e", fontSize: 18, fontWeight: 900 }}>
            العروض التجارية المتاحة
          </h2>
        </div>
        <Link to="/offers" style={{ color: "#087f8d", fontSize: 12, fontWeight: 800, textDecoration: "none" }}>
          عرض جميع الحملات
        </Link>
      </header>

      <div
        style={{
          display: "grid",
          gridTemplateColumns: "repeat(auto-fit, minmax(min(100%, 250px), 1fr))",
          gap: 11,
        }}
      >
        {activePromotions.map((promotion) => (
          <article
            key={promotion.id}
            style={{
              display: "grid",
              alignContent: "start",
              gap: 9,
              minWidth: 0,
              padding: 15,
              border: "1px solid #eadfbf",
              borderRadius: 14,
              background: "linear-gradient(135deg, #fffdf7, #ffffff)",
            }}
          >
            <div style={{ display: "flex", alignItems: "center", gap: 7, color: "#8a6721", fontSize: 11, fontWeight: 900 }}>
              <Tag size={15} aria-hidden="true" />
              حملة منشورة
            </div>
            <h3 style={{ margin: 0, color: "#513f1e", fontSize: 15, lineHeight: 1.6 }}>{promotion.title}</h3>
            {promotion.description ? (
              <p style={{ margin: 0, color: "#657477", fontSize: 12, lineHeight: 1.8 }}>{promotion.description}</p>
            ) : null}
            <div style={{ display: "flex", alignItems: "center", gap: 7, color: "#657477", fontSize: 11 }}>
              <CalendarDays size={14} aria-hidden="true" />
              <span>الفترة: {promotion.start_date} — {promotion.end_date}</span>
            </div>
            <Link
              to="/offers"
              style={{ marginTop: 2, color: "#087f8d", fontSize: 12, fontWeight: 900, textDecoration: "none" }}
            >
              تفاصيل العرض والأصناف المشمولة
            </Link>
          </article>
        ))}
      </div>
    </section>
  );
}
