import { useEffect, useMemo, useState } from 'react';
import { Link } from '@tanstack/react-router';
import {
  Bell, ClipboardList, FolderOpen, Headphones, Home, Package, PackageCheck, RotateCcw, ShoppingBag, ShoppingCart, Users, UserRound,
  type LucideIcon,
} from 'lucide-react';
import { useAuth } from '@/lib/auth';
import {
  canRecordRecentlyViewedProducts,
  readRecentlyViewedProducts,
} from '@/lib/recently-viewed-products';
import type { ProductWithInventory } from '@/lib/types';

type BottomNavItem = { to: string; label: string; icon: LucideIcon };

const BOTTOM_NAV_ITEMS: readonly BottomNavItem[] = [
  { to: '/', label: 'الرئيسية', icon: Home },
  { to: '/catalog', label: 'المتجر', icon: ShoppingBag },
  { to: '/orders', label: 'طلباتي', icon: PackageCheck },
  { to: '/profile', label: 'حسابي', icon: UserRound },
  { to: '/cart', label: 'السلة', icon: ShoppingCart },
];

export function StorefrontBottomNav({ cartCount }: { cartCount: number }) {
  return (
    <nav aria-label="التنقل السفلي للعميل" className="sf-bottom-nav" dir="rtl">
      {BOTTOM_NAV_ITEMS.map(({ to, label, icon: Icon }) => (
        <Link
          key={to}
          to={to as never}
          activeOptions={{ exact: to === '/' }}
          className="sf-bottom-nav-item"
          activeProps={{ className: 'sf-bottom-nav-item active', 'aria-current': 'page' }}
        >
          <Icon size={20} aria-hidden="true" />
          {to === '/cart' && cartCount > 0 ? <b className="sf-bottom-nav-badge">{cartCount}</b> : null}
          <span>{label}</span>
        </Link>
      ))}
    </nav>
  );
}

/** Header entry points are rendered only for a verified customer identity. */
export function StorefrontHeaderAccountActions({
  customerAuthenticated,
  compact = false,
}: {
  customerAuthenticated: boolean;
  compact?: boolean;
}) {
  if (!customerAuthenticated) return null;

  const baseLinkStyle = {
    display: 'inline-flex',
    alignItems: 'center',
    gap: 6,
    color: 'inherit',
    textDecoration: 'none',
    fontSize: 11,
    fontWeight: 700,
  } as const;
  const linkStyle = compact
    ? {
        ...baseLinkStyle,
        width: 34,
        height: 34,
        flex: '0 0 34px',
        alignItems: 'center',
        justifyContent: 'center',
        gap: 0,
        padding: 0,
        border: '1px solid var(--aghbari-border)',
        borderRadius: 10,
        background: 'var(--aghbari-surface)',
      }
    : baseLinkStyle;

  return (
    <>
      <Link to="/notifications" aria-label="الإشعارات" title="الإشعارات" style={linkStyle}>
        <Bell size={16} aria-hidden="true" />
        {!compact ? 'الإشعارات' : null}
      </Link>
      <Link to="/profile" aria-label="حسابي" title="حسابي" style={linkStyle}>
        <UserRound size={16} aria-hidden="true" />
        {!compact ? 'حسابي' : null}
      </Link>
    </>
  );
}


type SideNavItem = { to: string; label: string; icon: LucideIcon };

const SIDE_NAV_SECTIONS: readonly { title: string; items: readonly SideNavItem[] }[] = [
  {
    title: 'التسوق',
    items: [
      { to: '/', label: 'الرئيسية', icon: Home },
      { to: '/catalog', label: 'المتجر والكتالوج', icon: ShoppingBag },
      { to: '/offers', label: 'عروضي التجارية', icon: Package },
    ],
  },
  {
    title: 'الطلبات والمالية',
    items: [
      { to: '/orders', label: 'طلباتي', icon: PackageCheck },
      { to: '/invoices', label: 'فواتيري ومدفوعاتي', icon: ClipboardList },
      { to: '/finance', label: 'حسابي المالي وكشف الحساب', icon: UserRound },
      { to: '/returns', label: 'المرتجعات والبلاغات', icon: RotateCcw },
    ],
  },
  {
    title: 'المنشأة والخدمات',
    items: [
      { to: '/wishlist', label: 'المفضلة وقوائم الشراء', icon: FolderOpen },
      { to: '/company/members', label: 'فروع المنشأة والمستخدمون المفوضون', icon: Users },
      { to: '/service-cases', label: 'خدمة العملاء', icon: Headphones },
      { to: '/profile', label: 'حسابي وإعداداتي', icon: UserRound },
    ],
  },
];

export const CUSTOMER_SIDE_NAV_ITEMS: readonly SideNavItem[] = SIDE_NAV_SECTIONS.flatMap((section) => section.items);

export function StorefrontSideNav({ open }: { open: boolean }) {
  return (
    <aside className={`sf-side-nav${open ? ' open' : ''}`} aria-label="قائمة العميل الرئيسية" dir="rtl" aria-hidden={!open}>
      <div className="sf-side-nav-title">مساحة التاجر</div>
      {SIDE_NAV_SECTIONS.map((section) => (
        <section key={section.title} aria-label={section.title}>
          <h3 className="sf-side-nav-title">{section.title}</h3>
          {section.items.map(({ to, label, icon: Icon }) => (
            <Link
              key={`${section.title}-${to}`}
              to={to as never}
              className="sf-side-nav-item"
              activeOptions={{ exact: to === '/' }}
              activeProps={{ className: 'sf-side-nav-item active', 'aria-current': 'page' }}
            >
              <Icon size={17} aria-hidden="true" />
              <span>{label}</span>
            </Link>
          ))}
        </section>
      ))}
    </aside>
  );
}

/**
 * Customer-only "back in stock" list: previously viewed items that were known-unavailable
 * in the viewer's cached history but are currently published with known positive stock.
 */
export function StorefrontBackInStock({ products }: { products: ProductWithInventory[] }) {
  const { user, ready } = useAuth();
  const [viewedIds, setViewedIds] = useState<readonly string[]>([]);

  useEffect(() => {
    const profileId = user?.profileId;
    if (
      typeof window === 'undefined'
      || typeof profileId !== 'string'
      || !profileId.trim()
      || !canRecordRecentlyViewedProducts({
        authReady: ready,
        profileId,
        isStaff: user?.isStaff,
        roles: user?.roles,
      })
    ) {
      setViewedIds([]);
      return;
    }
    setViewedIds(
      readRecentlyViewedProducts(window.localStorage, profileId).map((entry) => entry.id),
    );
  }, [ready, user?.profileId, user?.isStaff, user?.roles]);

  const backInStock = useMemo(() => products.filter((product) => {
    if (!viewedIds.includes(product.id)) return false;
    const available = product.inventory?.quantity_available;
    return typeof available === 'number' && Number.isFinite(available) && available > 0;
  }), [products, viewedIds]);

  if (!backInStock.length) return null;

  return (
    <section
      aria-labelledby="sf-back-in-stock-title"
      data-testid="storefront-back-in-stock"
      className="sf-collection"
      style={{ margin: '18px 0 22px' }}
    >
      <div className="sf-products-head">
        <div>
          <h2 id="sf-back-in-stock-title"><PackageCheck size={19} aria-hidden="true" /> عاد إلى التوفر من مشاهداتك</h2>
          <span>أصناف شاهدتها سابقًا وأصبح رصيدها متاحًا للطلب الآن</span>
        </div>
        <Link to="/catalog" style={{ color: '#087f8d', fontWeight: 800, fontSize: 12, textDecoration: 'none' }}>
          تصفح الكتالوج
        </Link>
      </div>
      <div className="sf-collection-list" role="list">
        {backInStock.slice(0, 8).map((product) => (
          <Link
            key={product.id}
            to="/product/$id"
            params={{ id: product.id }}
            role="listitem"
            style={{
              display: 'flex', alignItems: 'center', gap: 10, padding: '10px 12px',
              border: '1px solid #e1ecea', borderRadius: 12, background: '#fff',
              color: '#17484d', textDecoration: 'none', fontSize: 12, fontWeight: 700,
            }}
          >
            <Package size={15} aria-hidden="true" />
            <span style={{ flex: 1, minWidth: 0, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' }}>{product.name}</span>
            <span style={{ color: '#17684d', fontSize: 11 }}>متاح الآن</span>
          </Link>
        ))}
      </div>
    </section>
  );
}
