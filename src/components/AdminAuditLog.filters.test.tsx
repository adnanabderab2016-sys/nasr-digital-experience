// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import type { ReactNode, ButtonHTMLAttributes } from "react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";

type AuditQuery = {
  select: ReturnType<typeof vi.fn>;
  eq: ReturnType<typeof vi.fn>;
  gte: ReturnType<typeof vi.fn>;
  lt: ReturnType<typeof vi.fn>;
  or: ReturnType<typeof vi.fn>;
  order: ReturnType<typeof vi.fn>;
  range: ReturnType<typeof vi.fn>;
};

const mocks = vi.hoisted(() => ({
  useAuth: vi.fn(),
  getCurrentTenantScope: vi.fn(),
  from: vi.fn(),
  queries: [] as AuditQuery[],
}));

vi.mock("@/lib/auth", () => ({ useAuth: mocks.useAuth }));
vi.mock("@/lib/supabase", () => ({
  getCurrentTenantScope: mocks.getCurrentTenantScope,
  supabase: { from: mocks.from },
}));
vi.mock("@/components/AdminPages", () => ({
  AdminPage: ({ children, toolbar, note }: { children: ReactNode; toolbar: ReactNode; note: string }) =>
    <main><output>{note}</output>{toolbar}{children}</main>,
  Button: ({ children, variant: _variant, ...props }: ButtonHTMLAttributes<HTMLButtonElement> & { variant?: string }) =>
    <button {...props}>{children}</button>,
  Empty: ({ text }: { text: string }) => <p role="status">{text}</p>,
  ErrorBox: ({ message }: { message: string }) => <p role="alert">{message}</p>,
  Loading: () => <p role="status">جارٍ التحميل</p>,
  TableWrap: ({ children }: { children: ReactNode }) => <div>{children}</div>,
}));

import { AdminAuditLog } from "@/components/AdminAuditLog";

function createQuery(count = 401) {
  const query = {
    select: vi.fn(),
    eq: vi.fn(),
    gte: vi.fn(),
    lt: vi.fn(),
    or: vi.fn(),
    order: vi.fn(),
    range: vi.fn(),
  };
  query.select.mockReturnValue(query);
  query.eq.mockReturnValue(query);
  query.gte.mockReturnValue(query);
  query.lt.mockReturnValue(query);
  query.or.mockReturnValue(query);
  query.order.mockReturnValue(query);
  query.range.mockResolvedValue({ data: [], error: null, count });
  mocks.queries.push(query);
  return query;
}

describe("AdminAuditLog server-side filters", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.queries.length = 0;
    mocks.useAuth.mockReturnValue({ user: { roles: ["admin"] } });
    mocks.getCurrentTenantScope.mockResolvedValue({ organizationId: "org-current" });
    mocks.from.mockImplementation((table: string) => {
      expect(table).toBe("audit_logs");
      return createQuery();
    });
  });

  afterEach(() => cleanup());

  it("applies action and full local-calendar date bounds before counting and paging the tenant-scoped source", async () => {
    mocks.from.mockImplementation((table: string) => {
      expect(table).toBe("audit_logs");
      const query = createQuery();
      query.range.mockResolvedValue({
        data: [{
          id: "11111111-1111-4111-8111-111111111111",
          actor_id: "22222222-2222-4222-8222-222222222222",
          action: "catalog.category_renamed",
          entity_type: "category",
          entity_id: "33333333-3333-4333-8333-333333333333",
          created_at: "2026-12-08T10:00:00.000Z",
        }],
        error: null,
        count: 401,
      });
      return query;
    });
    render(<AdminAuditLog />);

    expect(screen.getByLabelText("بحث في الإجراء أو الكيان أو المعرّف")).toBeInTheDocument();
    expect(screen.getByPlaceholderText("بحث في كامل سجل المؤسسة"))
      .toHaveAttribute("type", "search");
    expect(screen.getByPlaceholderText("بحث في كامل سجل المؤسسة"))
      .toHaveAttribute("maxlength", "100");
    await waitFor(() => expect(mocks.queries[0]?.range).toHaveBeenCalledWith(0, 199));
    expect(mocks.queries[0]?.eq).toHaveBeenCalledWith("organization_id", "org-current");
    expect(screen.getByRole("status", { name: "صفحة سجل التدقيق" })).toHaveTextContent("صفحة 1 من 3");
    expect(screen.getByText(/نتيجة مطابقة/)).toHaveTextContent(
      `${(401).toLocaleString("ar-YE")} نتيجة مطابقة — 1 في الصفحة ${(1).toLocaleString("ar-YE")}`,
    );

    fireEvent.change(screen.getByLabelText("نوع الإجراء"), {
      target: { value: "catalog.category_renamed" },
    });
    fireEvent.change(screen.getByLabelText("من تاريخ سجل التدقيق"), {
      target: { value: "2026-12-01" },
    });
    fireEvent.change(screen.getByLabelText("إلى تاريخ سجل التدقيق"), {
      target: { value: "2026-12-08" },
    });

    await waitFor(() => expect(mocks.queries.some((query) =>
      query.eq.mock.calls.some(([column, value]) => column === "action" && value === "catalog.category_renamed") &&
      query.gte.mock.calls.some(([column]) => column === "created_at") &&
      query.lt.mock.calls.some(([column]) => column === "created_at"),
    )).toBe(true));
    const latest = [...mocks.queries].reverse().find((query) =>
      query.eq.mock.calls.some(([column, value]) => column === "action" && value === "catalog.category_renamed") &&
      query.gte.mock.calls.some(([column]) => column === "created_at") &&
      query.lt.mock.calls.some(([column]) => column === "created_at"),
    );
    if (!latest) throw new Error("لم يُنشأ استعلام بالخادم يجمع جميع مرشحات التدقيق.");
    expect(latest.eq).toHaveBeenCalledWith("organization_id", "org-current");
    expect(latest.gte).toHaveBeenCalledWith(
      "created_at", new Date(2026, 11, 1, 0, 0, 0, 0).toISOString(),
    );
    expect(latest.lt).toHaveBeenCalledWith(
      "created_at", new Date(2026, 11, 9, 0, 0, 0, 0).toISOString(),
    );
    expect(latest.range).toHaveBeenCalledWith(0, 199);
  });

  it("applies bounded text search to every matching tenant audit record before count and pagination", async () => {
    render(<AdminAuditLog />);
    await waitFor(() => expect(mocks.queries[0]?.range).toHaveBeenCalledWith(0, 199));

    fireEvent.change(screen.getByPlaceholderText("بحث في كامل سجل المؤسسة"), {
      target: { value: "category_renamed" },
    });

    await waitFor(() => expect(mocks.queries.some((query) => query.or.mock.calls.length > 0)).toBe(true));
    const query = [...mocks.queries].reverse().find((candidate) => candidate.or.mock.calls.length > 0);
    if (!query) throw new Error("لم يُرسل بحث سجل التدقيق إلى الخادم.");
    expect(query.or).toHaveBeenCalledWith(
      "action.ilike.*category\\_renamed*,entity_type.ilike.*category\\_renamed*",
    );
    expect(query.or.mock.invocationCallOrder[0]!).toBeLessThan(query.range.mock.invocationCallOrder[0]!);
    expect(query.eq).toHaveBeenCalledWith("organization_id", "org-current");
  });

  it("searches a partial customer UUID through tenant-scoped UUID ranges before pagination", async () => {
    render(<AdminAuditLog />);
    await waitFor(() => expect(mocks.queries[0]?.range).toHaveBeenCalledWith(0, 199));

    fireEvent.change(screen.getByPlaceholderText("بحث في كامل سجل المؤسسة"), {
      target: { value: "20000000" },
    });

    await waitFor(() => expect(mocks.queries.some((query) => query.or.mock.calls.some(([filter]) =>
      typeof filter === "string" && filter.includes("entity_id.gte.20000000-0000-0000-0000-000000000000"),
    ))).toBe(true));
    const query = [...mocks.queries].reverse().find((candidate) =>
      candidate.or.mock.calls.some(([filter]) => typeof filter === "string" && filter.includes("entity_id.gte.20000000-0000-0000-0000-000000000000")),
    );
    if (!query) throw new Error("لم يُرسل بادئة معرّف الكيان إلى استعلام UUID مفهرس.");
    const filter = query.or.mock.calls[0]?.[0];
    expect(filter).toContain("entity_id.lt.20000001-0000-0000-0000-000000000000");
    expect(query.eq).toHaveBeenCalledWith("organization_id", "org-current");
    expect(query.or.mock.invocationCallOrder[0]!).toBeLessThan(query.range.mock.invocationCallOrder[0]!);
  });

  it("does not query audit records for a staff-only session", async () => {
    mocks.useAuth.mockReturnValue({ user: { roles: ["staff"] } });
    render(<AdminAuditLog />);

    expect(await screen.findByRole("alert")).toHaveTextContent("تقتصر قراءة سجل التدقيق على مدير المؤسسة ومدير النظام");
    expect(mocks.from).not.toHaveBeenCalled();
  });

  it("clears all filters together and reloads the unfiltered tenant page", async () => {
    render(<AdminAuditLog />);
    await waitFor(() => expect(mocks.queries[0]?.range).toHaveBeenCalledWith(0, 199));

    fireEvent.change(screen.getByPlaceholderText("بحث في كامل سجل المؤسسة"), {
      target: { value: "category_renamed" },
    });
    fireEvent.change(screen.getByLabelText("نوع الإجراء"), {
      target: { value: "catalog.category_renamed" },
    });
    fireEvent.change(screen.getByLabelText("من تاريخ سجل التدقيق"), {
      target: { value: "2026-12-01" },
    });
    fireEvent.change(screen.getByLabelText("إلى تاريخ سجل التدقيق"), {
      target: { value: "2026-12-08" },
    });
    await waitFor(() => expect(mocks.queries.some((query) => query.or.mock.calls.length > 0)).toBe(true));

    fireEvent.click(screen.getByRole("button", { name: "مسح جميع المرشحات" }));
    expect(screen.getByPlaceholderText("بحث في كامل سجل المؤسسة")).toHaveValue("");
    expect(screen.getByLabelText("نوع الإجراء")).toHaveValue("all");
    expect(screen.getByLabelText("من تاريخ سجل التدقيق")).toHaveValue("");
    expect(screen.getByLabelText("إلى تاريخ سجل التدقيق")).toHaveValue("");

    await waitFor(() => {
      const latest = mocks.queries[mocks.queries.length - 1];
      expect(latest?.range).toHaveBeenCalledWith(0, 199);
      expect(latest?.eq.mock.calls).toEqual([["organization_id", "org-current"]]);
      expect(latest?.gte).not.toHaveBeenCalled();
      expect(latest?.lt).not.toHaveBeenCalled();
      expect(latest?.or).not.toHaveBeenCalled();
    });
  });

  it("exposes the server results as busy to assistive technology while loading", () => {
    mocks.from.mockImplementation((table: string) => {
      expect(table).toBe("audit_logs");
      const query = createQuery();
      query.range.mockReturnValue(new Promise(() => {}));
      return query;
    });
    const { container } = render(<AdminAuditLog />);
    expect(container.querySelector('[aria-busy="true"]')).toBeInTheDocument();
  });

  it("rejects a reversed date range without issuing a query for that invalid filter", async () => {
    render(<AdminAuditLog />);
    await waitFor(() => expect(mocks.queries.length).toBe(1));

    fireEvent.change(screen.getByLabelText("من تاريخ سجل التدقيق"), {
      target: { value: "2026-12-09" },
    });
    await waitFor(() => expect(mocks.queries.length).toBe(2));

    fireEvent.change(screen.getByLabelText("إلى تاريخ سجل التدقيق"), {
      target: { value: "2026-12-08" },
    });

    expect(await screen.findByRole("alert")).toHaveTextContent("تاريخ البداية أو النهاية غير صالح");
    expect(mocks.queries).toHaveLength(2);
  });


  it("clears a stale navigation search and resets pagination when the route search becomes empty", async () => {
    const view = render(<AdminAuditLog initialSearch="catalog.category_renamed" />);
    await waitFor(() => expect(mocks.queries[0]?.or).toHaveBeenCalled());
    await waitFor(() => expect(mocks.queries[0]?.range).toHaveBeenCalledWith(0, 199));

    fireEvent.click(screen.getByRole("button", { name: "التالي" }));
    await waitFor(() => {
      const latest = mocks.queries[mocks.queries.length - 1];
      expect(latest?.range).toHaveBeenCalledWith(200, 399);
    });

    view.rerender(<AdminAuditLog initialSearch="" />);
    expect(screen.getByPlaceholderText("بحث في كامل سجل المؤسسة")).toHaveValue("");

    await waitFor(() => {
      const latest = mocks.queries[mocks.queries.length - 1];
      expect(latest?.range).toHaveBeenCalledWith(0, 199);
      expect(latest?.or).not.toHaveBeenCalled();
    }, { timeout: 2000 });
  });


});
