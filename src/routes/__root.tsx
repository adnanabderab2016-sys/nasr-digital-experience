import { QueryClient, QueryClientProvider, useQueryClient } from "@tanstack/react-query";
import {
  Outlet,
  Link,
  createRootRouteWithContext,
  useRouter,
  HeadContent,
  Scripts,
  useRouterState,
  type ErrorComponentProps,
} from "@tanstack/react-router";
import { useEffect, useLayoutEffect, useRef, type ReactNode } from "react";

import appCss from "../styles.css?url";
import { reportRuntimeError } from "../lib/runtime-error-reporting";
import { AuthProvider, useAuth } from "@/lib/auth";
import { resolveRootNavigationItems, type RootNavigationItem } from "@/lib/root-navigation";
import { PwaUpdatePrompt } from "@/components/PwaUpdatePrompt";
import { BUSINESS_BRAND_NAME, BUSINESS_BRAND_NAME_AR, BUSINESS_META_DESCRIPTION, BUSINESS_PWA_THEME_COLOR, PRODUCT_BRAND_NAME } from "@/lib/brand";
import { clearLegacyOfflineCatalogCache, clearOfflineCatalogCache } from "@/lib/offline-catalog-cache";
import { useAdminOrganizationTheme } from "@/lib/useAdminOrganizationTheme";
import { CustomerRouteShell } from "@/components/CustomerRouteShell";
import { hasVerifiedCustomerRouteIdentity, shouldShowCustomerRouteShell } from "@/lib/customer-route-shell";

function NotFoundComponent() {
  return (
    <div className="flex min-h-screen items-center justify-center bg-background px-4">
      <div className="max-w-md text-center">
        <h1 className="text-7xl font-bold text-foreground">404</h1>
        <h2 className="mt-4 text-xl font-semibold text-foreground">الصفحة غير موجودة</h2>
        <p className="mt-2 text-sm text-muted-foreground">
          الصفحة التي تبحث عنها غير موجودة أو تم نقلها.
        </p>
        <div className="mt-6">
          <Link
            to="/"
            className="inline-flex items-center justify-center rounded-md bg-primary px-4 py-2 text-sm font-medium text-primary-foreground transition-colors hover:bg-primary/90"
          >
            العودة للرئيسية
          </Link>
        </div>
      </div>
    </div>
  );
}

function ErrorComponent({ error, reset }: ErrorComponentProps) {
  const router = useRouter();
  useEffect(() => {
    reportRuntimeError(error, { boundary: "tanstack_root_error_component" });
  }, [error]);

  return (
    <div className="flex min-h-screen items-center justify-center bg-background px-4">
      <div className="max-w-md text-center">
        <h1 className="text-xl font-semibold tracking-tight text-foreground">
          تعذر تحميل الصفحة
        </h1>
        <p className="mt-2 text-sm text-muted-foreground">
          حدث خطأ غير متوقع. حاول مرة أخرى أو عد للرئيسية.
        </p>
        <div className="mt-6 flex flex-wrap justify-center gap-2">
          <button
            onClick={() => {
              router.invalidate();
              reset();
            }}
            className="inline-flex items-center justify-center rounded-md bg-primary px-4 py-2 text-sm font-medium text-primary-foreground transition-colors hover:bg-primary/90"
          >
            إعادة المحاولة
          </button>
          <a
            href="/"
            className="inline-flex items-center justify-center rounded-md border border-input bg-background px-4 py-2 text-sm font-medium text-foreground transition-colors hover:bg-accent"
          >
            العودة للرئيسية
          </a>
        </div>
      </div>
    </div>
  );
}

export const Route = createRootRouteWithContext<{ queryClient: QueryClient }>()({
  head: () => ({
    meta: [
      { title: `${PRODUCT_BRAND_NAME} | ${BUSINESS_BRAND_NAME_AR}` },
      { charSet: "utf-8" },
      { name: "viewport", content: "width=device-width, initial-scale=1" },
      { name: "author", content: BUSINESS_BRAND_NAME },
      { name: "description", content: BUSINESS_META_DESCRIPTION },
      { name: "theme-color", content: BUSINESS_PWA_THEME_COLOR },
      { property: "og:type", content: "website" },
      { property: "og:site_name", content: BUSINESS_BRAND_NAME },
      { property: "og:title", content: BUSINESS_BRAND_NAME },
      { property: "og:description", content: BUSINESS_META_DESCRIPTION },
      { property: "og:image", content: "/brand/injaz-logo.svg" },
      { name: "twitter:card", content: "summary_large_image" },
      { name: "twitter:title", content: BUSINESS_BRAND_NAME },
      { name: "twitter:description", content: BUSINESS_META_DESCRIPTION },
      { name: "twitter:image", content: "/brand/injaz-logo.svg" },
    ],
    links: [
      {
        rel: "stylesheet",
        href: appCss,
      },
      { rel: "icon", href: "/icons/injaz-icon.svg?v=injaz-2", type: "image/svg+xml", sizes: "any" },
      { rel: "shortcut icon", href: "/favicon.ico?v=injaz-2", type: "image/x-icon" },
      { rel: "apple-touch-icon", href: "/icons/injaz-icon.svg?v=injaz-2" },
      { rel: "manifest", href: "/manifest.webmanifest" },
      { rel: "preconnect", href: "https://fonts.googleapis.com" },
      { rel: "preconnect", href: "https://fonts.gstatic.com", crossOrigin: "anonymous" },
      { rel: "stylesheet", href: "https://fonts.googleapis.com/css2?family=Cairo:wght@400;500;600;700;800&display=swap" },
    ],
  }),
  shellComponent: RootShell,
  component: RootComponent,
  notFoundComponent: NotFoundComponent,
  errorComponent: ErrorComponent,
});

function RootShell({ children }: { children: ReactNode }) {
  return (
    <html lang="ar" dir="rtl">
      <head>
        <HeadContent />
      </head>
      <body>
        {children}
        <Scripts />
      </body>
    </html>
  );
}

function AuthHealthNotice() {
  const { configurationError } = useAuth();
  if (!configurationError) return null;
  return (
    <div role="alert" dir="rtl" style={{
      position: "relative", zIndex: 1000, padding: "12px 16px",
      background: "#fff3cd", color: "#664d03", borderBottom: "1px solid #ffecb5",
      fontFamily: "Cairo, system-ui, sans-serif", fontSize: 14, lineHeight: 1.8,
    }}>
      <strong>تعذر الاتصال بالخدمات الخلفية.</strong>
      <span style={{ marginInlineStart: 8 }}>{configurationError}</span>
    </div>
  );
}

// Use layout effects in the browser so cached private data is removed before the next identity can paint;
 // fall back to a passive effect during SSR.
const useIsomorphicLayoutEffect = typeof window === "undefined" ? useEffect : useLayoutEffect;

function OrganizationThemeBridge() {
  const { user, sessionRevision = 0 } = useAuth();
  const canReadOrganizationAppearance = Boolean(
    user?.roles.some((role) => role === "admin" || role === "manager"),
  );
  useAdminOrganizationTheme(
    canReadOrganizationAppearance,
    `${user?.profileId ?? "anonymous"}:${sessionRevision}`,
  );
  return null;
}

export function AuthScopedOutlet() {
  const { user, sessionRevision = 0 } = useAuth();
  const queryClient = useQueryClient();
  const router = useRouter();
  const effectiveRoles: string[] = user && Array.isArray(user.roles)
    ? user.roles.filter((role): role is string => typeof role === "string")
    : [];
  const identityScopeKey = user
    ? [user.id, user.profileId, user.isStaff ? "staff" : "customer", [...effectiveRoles].sort().join("\u001e")].join("\u001f")
    : "anonymous";
  // A refreshed session may change server-derived organization/warehouse access while the
  // profile and role tuple stays identical. Include the revision in the boundary key so cached
  // queries and route-local state are cleared before that scope is allowed to paint.
  const identityKey = [identityScopeKey, "session", sessionRevision].join("\u001f");
  const previousIdentityKey = useRef<string | undefined>(undefined);
  const previousIdentityScopeKey = useRef<string | undefined>(undefined);
  const previousProfileId = useRef<string | undefined>(undefined);

  useIsomorphicLayoutEffect(() => {
    const previous = previousIdentityKey.current;
    const previousScope = previousIdentityScopeKey.current;
    const departingProfileId = previousProfileId.current;
    previousIdentityKey.current = identityKey;
    previousIdentityScopeKey.current = identityScopeKey;
    previousProfileId.current = user?.profileId;
    if (previous === undefined || previous === identityKey) return;

    // A session revision can change server-derived tenant access without changing profile/roles.
    // When offline we cannot revalidate that scope, so invalidate the last cached catalog before paint.
    if (
      typeof window !== "undefined" &&
      (previousScope !== identityScopeKey || !navigator.onLine)
    ) {
      clearLegacyOfflineCatalogCache(window.localStorage);
      if (departingProfileId) {
        clearOfflineCatalogCache(window.localStorage, departingProfileId);
      }
      // Neither the departing nor the incoming profile's previously cached catalog
      // can be re-authorized while offline after an identity/session boundary.
      if (!navigator.onLine && user?.profileId) {
        clearOfflineCatalogCache(window.localStorage, user.profileId);
      }
    }

    // TanStack Query data and mutation state may contain tenant-specific finance or inventory results.
    // Drop all cached query state and force active route loaders to re-check the new auth context.
    queryClient.clear();
    void router.invalidate().catch(() => undefined);
  }, [identityKey, identityScopeKey, user?.profileId, queryClient, router]);

  // Remount active route-local state on logout, account switch, profile change or effective-role change.
  return <Outlet key={identityKey} />;
}


function RootNavigationLink({ item }: { item: RootNavigationItem }) {
  return (
    <Link
      to={item[0]}
      activeOptions={{ exact: item[0] === "/" }}
      style={{ color: "var(--background, #fff)", padding: "4px 12px", borderRadius: 999, textDecoration: "none" }}
      activeProps={{ style: { background: "var(--primary, #0e7c66)", color: "var(--primary-foreground, #fff)", padding: "4px 12px", borderRadius: 999, textDecoration: "none" } }}
    >
      {item[1]}
    </Link>
  );
}

function RootNavigation() {
  const { user } = useAuth();
  const items = resolveRootNavigationItems(user);

  return (
    <nav className="no-print" aria-label="التنقل الرئيسي" style={{ display: "flex", gap: 6, justifyContent: "center", flexWrap: "wrap", padding: "6px 10px", background: "var(--foreground, #0f172a)", fontSize: 13 }}>
      {items.map((item) => <RootNavigationLink key={item[0]} item={item} />)}
    </nav>
  );
}

function CustomerAwareRouteOutlet() {
  const { user, ready } = useAuth();
  const pathname = useRouterState({ select: (state) => state.location.pathname });
  const isCustomer = ready && hasVerifiedCustomerRouteIdentity(user);
  const showCustomerShell = ready && shouldShowCustomerRouteShell(user, pathname);

  return (
    <>
      {!isCustomer ? <RootNavigation /> : null}
      {showCustomerShell ? (
        <CustomerRouteShell>
          <AuthScopedOutlet />
        </CustomerRouteShell>
      ) : (
        <AuthScopedOutlet />
      )}
    </>
  );
}

function RootComponent() {
  const { queryClient } = Route.useRouteContext();

  return (
    <QueryClientProvider client={queryClient}>
      {/* Required: nested routes render here. Removing <Outlet /> breaks all child routes. */}
      <AuthProvider>
        <OrganizationThemeBridge />
        <PwaUpdatePrompt />
        <AuthHealthNotice />
        <CustomerAwareRouteOutlet />
      </AuthProvider>
    </QueryClientProvider>
  );
}
