import { useState, type ReactNode } from "react";
import { Link } from "@tanstack/react-router";
import {
  Bell,
  Home,
  Menu,
  PackageCheck,
  Search,
  ShoppingBag,
  ShoppingCart,
  UserRound,
} from "lucide-react";
import { StorefrontSideNav } from "@/components/StorefrontCustomerNav";
import "./CustomerRouteShell.css";

const MOBILE_NAV_ITEMS = [
  { to: "/", label: "الرئيسية", icon: Home },
  { to: "/catalog", label: "المتجر", icon: ShoppingBag },
  { to: "/orders", label: "الطلبات", icon: PackageCheck },
  { to: "/profile", label: "حسابي", icon: UserRound },
  { to: "/cart", label: "السلة", icon: ShoppingCart },
] as const;

export function CustomerRouteShell({ children }: { children: ReactNode }) {
  const [sidebarOpen, setSidebarOpen] = useState(true);

  return (
    <div className="customer-route-shell" dir="rtl">
      <header className="customer-route-header" aria-label="رأس مساحة العميل">
        <div className="customer-route-header__identity">
          <button
            type="button"
            className="customer-route-menu-toggle"
            aria-label={sidebarOpen ? "طي قائمة العميل" : "فتح قائمة العميل"}
            aria-expanded={sidebarOpen}
            onClick={() => setSidebarOpen((open) => !open)}
          >
            <Menu size={19} aria-hidden="true" />
          </button>
          <Link to="/" className="customer-route-brand" aria-label="إنجاز — الرئيسية">
            <img src="/icons/injaz-icon.svg" alt="" width={30} height={30} />
            <span>
              <strong>إنجاز</strong>
              <small>مساحة تاجر الأغبري</small>
            </span>
          </Link>
        </div>

        <nav className="customer-route-header__actions" aria-label="اختصارات العميل">
          <Link to="/search/advanced" aria-label="البحث في المنتجات">
            <Search size={17} aria-hidden="true" />
            <span>البحث</span>
          </Link>
          <Link to="/notifications" aria-label="الإشعارات">
            <Bell size={17} aria-hidden="true" />
            <span>الإشعارات</span>
          </Link>
          <Link to="/profile" aria-label="حسابي">
            <UserRound size={17} aria-hidden="true" />
            <span>حسابي</span>
          </Link>
        </nav>
      </header>

      <div className="customer-route-layout">
        <StorefrontSideNav open={sidebarOpen} />
        <div className="customer-route-content">{children}</div>
      </div>

      <nav className="customer-route-mobile-nav" aria-label="التنقل السفلي للعميل">
        {MOBILE_NAV_ITEMS.map(({ to, label, icon: Icon }) => (
          <Link
            key={to}
            to={to as never}
            activeOptions={{ exact: to === "/" }}
            className="customer-route-mobile-nav__item"
            activeProps={{
              className: "customer-route-mobile-nav__item active",
              "aria-current": "page",
            }}
          >
            <Icon size={20} aria-hidden="true" />
            <span>{label}</span>
          </Link>
        ))}
      </nav>
    </div>
  );
}
