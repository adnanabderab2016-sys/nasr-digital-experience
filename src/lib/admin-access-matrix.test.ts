import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";
import {
  ADMIN_NAV_GROUPS, ADMIN_NAV_ITEMS, ADMIN_NAV_PATHS, ADMIN_OPERATION_RULES, operationAllowed,
  pageAccessReason, roleCanAccessView, rolesCanAccessView,
} from "@/lib/admin-access-matrix";

const routeTreeSource = readFileSync(new URL("../routeTree.gen.ts", import.meta.url), "utf8");
const adminAppSource = readFileSync(new URL("../components/AghbariApp.tsx", import.meta.url), "utf8");
const adminAuditLogSource = readFileSync(new URL("../components/AdminAuditLog.tsx", import.meta.url), "utf8");
const adminStylesSource = readFileSync(new URL("../aghbari.css", import.meta.url), "utf8");
const operationsBarrelSource = readFileSync(new URL("../components/admin/operations/index.ts", import.meta.url), "utf8");
const exportsRouteSource = readFileSync(new URL("../routes/admin_.exports.tsx", import.meta.url), "utf8");

const observabilityScreenBindings = [
  { view: "system-health", component: "SystemHealthScreen" },
  { view: "error-log", component: "ErrorLogScreen" },
  { view: "architecture", component: "ArchitectureScreen" },
  { view: "engine-status", component: "EngineStatusScreen" },
] as const;

describe("admin access presentation contract", () => {
  it("assigns every admin page to exactly one navigation group", () => {
    const ids = ADMIN_NAV_GROUPS.flatMap((group) => [...group.views]);
    expect(new Set(ids).size).toBe(ids.length);
    expect(ids).toHaveLength(29);
    expect(ADMIN_NAV_GROUPS.find(({ id }) => id === 'catalog')?.views).toContain('categories');
    expect(ADMIN_NAV_GROUPS.find(({ id }) => id === 'catalog')?.items).toEqual(ADMIN_NAV_ITEMS.filter(({ id }) => ['products', 'categories', 'pricing', 'offers'].includes(id)));
    expect(ADMIN_NAV_GROUPS).toHaveLength(7);
    expect(ADMIN_NAV_ITEMS).toHaveLength(29);
    expect(ADMIN_NAV_GROUPS.find(({ id }) => id === "finance")?.items).toEqual([
      { id: "finance", label: "الفواتير والتحصيل", path: "/admin/finance" },
    ]);
    expect(ADMIN_NAV_GROUPS.find(({ id }) => id === "administration")?.views).not.toContain("finance");
    expect(new Set(ADMIN_NAV_ITEMS.map(({ path }) => path)).size).toBe(ADMIN_NAV_ITEMS.length);
    expect(ADMIN_NAV_ITEMS.every(({ label, path }) => label.trim().length > 0 && path.startsWith('/admin'))).toBe(true);
    expect(ADMIN_NAV_PATHS.categories).toBe('/admin/categories');
    expect(ADMIN_NAV_PATHS['system-health']).toBe('/admin/system-health');
    expect(ADMIN_NAV_PATHS['error-log']).toBe('/admin/error-log');
    expect(ADMIN_NAV_PATHS.architecture).toBe('/admin/architecture');
    expect(ADMIN_NAV_PATHS['engine-status']).toBe('/admin/engine-status');
    expect(ADMIN_NAV_PATHS.exports).toBe('/admin/exports');
    expect(ADMIN_NAV_GROUPS.find(({ id }) => id === "operations")?.items).toContainEqual({
      id: "exports", label: "مركز التصدير", path: "/admin/exports",
    });
  });


  it("registers every canonical navigation destination in the generated TanStack route tree", () => {
    for (const item of ADMIN_NAV_ITEMS) {
      expect(routeTreeSource, `missing registered route for ${item.id}: ${item.path}`).toContain(`path: '${item.path}'`);
    }
  });

  it("maps each observability view to its lazy screen in the canonical admin view switch", () => {
    for (const { view, component } of observabilityScreenBindings) {
      expect(adminAppSource).toContain(
        `const ${component} = lazy(async () => ({ default: (await import('@/components/admin/operations')).${component} }));`,
      );
      expect(adminAppSource).toMatch(
        new RegExp(`case\\s+["']${view}["']:\\s*return\\s*<${component}\\s*/>;`),
      );
      expect(operationsBarrelSource).toContain(
        `export { ${component} } from "./${component}";`,
      );
    }
  });

  it("mounts the export center inside the authenticated admin shell", () => {
    expect(adminAppSource).toContain("const AsyncExportCenter = lazy(async () => ({ default: (await import('@/components/AsyncExportCenter')).AsyncExportCenter }));");
    expect(adminAppSource).toContain('case "exports":');
    expect(adminAppSource).toContain("return <AsyncExportCenter />;");
    expect(exportsRouteSource).toContain('<AdminApp initialView="exports" />');
  });

  it("keeps export access aligned with the existing Data Center roles", () => {
    for (const role of ["admin", "manager", "staff", "accountant", "customer_manager", "customer"]) {
      expect(roleCanAccessView(role, "exports")).toBe(roleCanAccessView(role, "data"));
    }
    expect(rolesCanAccessView(["staff"], "exports")).toBe(true);
  });

  it("keeps observability destinations restricted to administrator and manager", () => {
    for (const view of ["system-health", "error-log", "architecture", "engine-status"] as const) {
      expect(roleCanAccessView("admin", view)).toBe(true);
      expect(roleCanAccessView("manager", view)).toBe(true);
      expect(roleCanAccessView("staff", view)).toBe(false);
      expect(roleCanAccessView("accountant", view)).toBe(false);
      expect(roleCanAccessView("customer_manager", view)).toBe(false);
      expect(roleCanAccessView("customer", view)).toBe(false);
    }
  });

  it("offers safe CSV export for the server-filtered current audit page", () => {
    expect(adminAuditLogSource).toContain("buildAdminAuditLogPageCsv");
    expect(adminAuditLogSource).toContain("projectAdminAuditLogExportRow");
    expect(adminAuditLogSource).toContain("rows.map((row)");
    expect(adminAuditLogSource).toContain("تصدير الصفحة الحالية CSV");
    expect(adminAuditLogSource).toContain("onExport={exportCurrentPage}");
    expect(adminAuditLogSource).toContain("disabled={!canReadAudit || loading || filteredCount === 0}");
  });

  it("keeps the admin brand return action keyboard reachable", () => {
    expect(adminAppSource).toMatch(
      /<button type="button" className="brand" aria-label="العودة إلى واجهة المتجر" onClick=\{\(\) => setMode\('storefront'\)\}>/,
    );
    expect(adminAppSource).not.toContain('<div className="brand" onClick=');
    expect(adminStylesSource).toContain(".sidebar > button.brand");
    expect(adminStylesSource).toContain("button:focus-visible");
  });

  it("keeps accountant and customer manager scopes separate", () => {
    expect(roleCanAccessView("accountant", "finance")).toBe(true);
    expect(roleCanAccessView("accountant", "products")).toBe(false);
    expect(roleCanAccessView("customer_manager", "customers")).toBe(true);
    expect(roleCanAccessView("customer_manager", "orders")).toBe(false);
    expect(rolesCanAccessView(["staff", "accountant"], "finance")).toBe(true);
  });

  it("exposes supplier payment and invoice workspaces to accountant-only users without granting supplier directory or purchasing access", () => {
    expect(roleCanAccessView("accountant", "finance")).toBe(true);
    expect(roleCanAccessView("accountant", "suppliers")).toBe(false);
    expect(roleCanAccessView("accountant", "purchase-orders")).toBe(false);

    const financeStart = adminAppSource.indexOf('case "finance":');
    const tasksStart = adminAppSource.indexOf('case "tasks":', financeStart);
    expect(financeStart).toBeGreaterThanOrEqual(0);
    expect(tasksStart).toBeGreaterThan(financeStart);
    const financeCase = adminAppSource.slice(financeStart, tasksStart);

    expect(adminAppSource).toContain(
      "const SupplierFinancialWorkspaceHub = lazy(async () => ({ default: (await import('@/components/SupplierFinancialWorkspaceHub')).SupplierFinancialWorkspaceHub }));",
    );
    expect(financeCase).toContain("<SupplierFinancialWorkspaceHub />");
    expect(financeCase).toContain('user.roles.includes("accountant")');
    expect(financeCase).toContain('role === "admin" || role === "manager" || role === "staff"');
  });

  it("explains blocked pages and operations", () => {
    expect(pageAccessReason("accountant", "products")).toContain("المحاسب");
    expect(pageAccessReason("customer_manager", "finance")).toContain("مسؤول العملاء");
    expect(operationAllowed("admin", "role_assignment")).toBe(true);
    expect(operationAllowed("manager", "role_assignment")).toBe(false);
    expect(operationAllowed("staff", "inventory_transfer")).toBe(true);
    expect(operationAllowed("staff", "inventory_reorder_point")).toBe(false);
    expect(operationAllowed("accountant", "finance_manage")).toBe(true);
    expect(operationAllowed("accountant", "pricing_rules_write")).toBe(false);
    expect(ADMIN_OPERATION_RULES.length).toBeGreaterThanOrEqual(14);
  });
});
