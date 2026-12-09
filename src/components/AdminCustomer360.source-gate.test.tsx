// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { AdminCustomer360 } from "./AdminCustomer360";

const mocks = vi.hoisted(() => ({
  getTenantScope: vi.fn(),
  loadScopedCustomer: vi.fn(),
  fetchFinancialSource: vi.fn(),
  fetchFinancialSourceHistory: vi.fn(),
  fetchSummary: vi.fn(),
  fetchInteractions: vi.fn(),
  requestFinancialSourceChange: vi.fn(),
  reviewFinancialSourceChange: vi.fn(),
}));

vi.mock("@/components/AdminPages", () => ({
  Button: ({ children, onClick, disabled, type = "button" }: any) => <button type={type} onClick={onClick} disabled={disabled}>{children}</button>,
  Empty: ({ text }: any) => <p>{text}</p>,
  ErrorBox: ({ message }: any) => <p role="alert">{message}</p>,
  Loading: () => <p role="status">جار التحميل...</p>,
  Modal: ({ children, title }: any) => <div role="dialog" aria-label={title}>{children}</div>,
  TableWrap: ({ children }: any) => <div>{children}</div>,
}));
vi.mock("@/lib/api", () => ({
  fetchCustomerInteractions: mocks.fetchInteractions,
  fetchStaffCustomer360Summary: mocks.fetchSummary,
  manageCustomerInteractionFollowUp: vi.fn(),
  recordCustomerInteraction: vi.fn(),
}));
vi.mock("@/lib/supabase", () => ({
  getCurrentTenantScope: mocks.getTenantScope,
  supabase: {
    from: () => ({
      select: () => ({
        eq: () => ({
          eq: () => ({ maybeSingle: mocks.loadScopedCustomer }),
        }),
      }),
    }),
  },
}));
vi.mock("@/lib/customer-financial-source", () => ({
  fetchStaffCustomerFinancialSource: mocks.fetchFinancialSource,
  isSameCustomerFinancialSourceVersion: (expected: any, actual: any) => Boolean(
    expected && actual && expected.revision === actual.revision &&
    expected.source_mode === actual.source_mode && expected.source_status === actual.source_status &&
    expected.source_as_of === actual.source_as_of && expected.last_synced_at === actual.last_synced_at &&
    expected.verified_at === actual.verified_at && expected.is_stale === actual.is_stale &&
    expected.can_read_app_ledger === actual.can_read_app_ledger
  ),
  requestCustomerFinancialSourceChange: mocks.requestFinancialSourceChange,
  reviewCustomerFinancialSourceChange: mocks.reviewFinancialSourceChange,
  fetchCustomerFinancialSourceChangeHistoryPage: mocks.fetchFinancialSourceHistory,
  canReadCustomerAppLedger: (source: any) => Boolean(
    source && source.source_mode === "APP_ONLY" && source.source_status === "active" &&
    !source.is_stale && source.can_read_app_ledger
  ),
}));
vi.mock("@/lib/customer-360-xlsx", () => ({ downloadStaffCustomer360WorkbookXlsx: vi.fn() }));
vi.mock("@/lib/customer-360-print", () => ({ projectStaffCustomer360PrintDocument: vi.fn() }));
vi.mock("@/components/Customer360PrintSheet", () => ({ Customer360PrintSheet: () => null }));
vi.mock("@/components/CustomerServiceCases", () => ({ CustomerServiceCases: () => null }));
vi.mock("@/components/CustomerAssetsPanel", () => ({ CustomerAssetsPanel: () => null }));
vi.mock("@/lib/customer-retention-client", () => ({ fetchCustomerRetentionReport: vi.fn() }));

const customerId = "11111111-1111-4111-8111-111111111111";
const onyxSource = {
  source_mode: "ONYX", source_status: "active",
  source_as_of: "2026-11-27T20:00:00Z", last_synced_at: "2026-11-27T20:05:00Z",
  verified_at: "2026-11-27T19:55:00Z", revision: 2, is_stale: false,
  can_read_app_ledger: false,
};
const appOnlySource = {
  ...onyxSource, source_mode: "APP_ONLY", source_as_of: null,
  last_synced_at: null, verified_at: null, can_read_app_ledger: true,
};

beforeEach(() => {
  mocks.getTenantScope.mockResolvedValue({ organizationId: "22222222-2222-4222-8222-222222222222" });
  mocks.loadScopedCustomer.mockResolvedValue({ data: { id: customerId }, error: null });
  mocks.fetchFinancialSource.mockResolvedValue(onyxSource);
  mocks.fetchSummary.mockRejectedValue(new Error("summary should remain blocked in this test"));
  mocks.fetchInteractions.mockResolvedValue([]);
  mocks.fetchFinancialSourceHistory.mockResolvedValue({ records: [], total: 0, limit: 10, has_more: false, next_cursor: null });
});
afterEach(() => { cleanup(); vi.clearAllMocks(); });

describe("AdminCustomer360 financial source gate", () => {
  it("shows the selected ONYX source and never calls the APP_ONLY finance projection", async () => {
    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    expect(await screen.findByText(/مصدر الحساب المحدد: Onyx Pro/)).toBeInTheDocument();
    expect(screen.getByText(/ملخص Customer 360 المالي غير متاح/)).toBeInTheDocument();
    expect(mocks.fetchFinancialSource).toHaveBeenCalledWith(customerId);
    expect(mocks.fetchSummary).not.toHaveBeenCalled();
  });

  it("does not load Customer 360 when the selected source is suspended", async () => {
    mocks.fetchFinancialSource.mockResolvedValue({ ...appOnlySource, source_status: "suspended", can_read_app_ledger: false });
    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    expect(await screen.findByRole("alert")).toHaveTextContent("مصدر الحساب المالي موقوف");
    expect(mocks.fetchSummary).not.toHaveBeenCalled();
  });

  it("fails closed when the staff source resolver is unavailable", async () => {
    mocks.fetchFinancialSource.mockRejectedValue(new Error("RPC unavailable"));
    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    expect(await screen.findByText(/تعذر التحقق من مصدر الحساب المالي لهذا العميل/)).toBeInTheDocument();
    expect(mocks.fetchSummary).not.toHaveBeenCalled();
  });

  it("calls the ledger summary only after the server confirms APP_ONLY and active", async () => {
    mocks.fetchFinancialSource.mockResolvedValue(appOnlySource);
    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    await waitFor(() => expect(mocks.fetchSummary).toHaveBeenCalledWith(customerId));
    expect(screen.getByText(/مصدر الحساب المالي: دفتر متجر الأغبري/)).toBeInTheDocument();
  });



  it("drops the APP_ONLY summary when the server source changes while the summary is loading", async () => {
    let resolveSummary!: (value: unknown) => void;
    mocks.fetchFinancialSource
      .mockResolvedValueOnce(appOnlySource)
      .mockResolvedValueOnce(onyxSource);
    mocks.fetchSummary.mockImplementationOnce(() => new Promise((resolve) => {
      resolveSummary = resolve;
    }));

    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    await waitFor(() => expect(mocks.fetchSummary).toHaveBeenCalledWith(customerId));

    await act(async () => { resolveSummary({ customer: { id: customerId }, finance_by_currency: [] }); });

    await waitFor(() => expect(mocks.fetchFinancialSource).toHaveBeenCalledTimes(2));
    expect(screen.queryByText(/مصدر الحساب المحدد: Onyx Pro/)).not.toBeInTheDocument();
    expect(screen.getByRole("alert")).toHaveTextContent("تغير مصدر الحساب المالي أثناء تحميل ملخص Customer 360");
    expect(screen.queryByText("التحليل الكامل لملف العميل")).not.toBeInTheDocument();
    expect(screen.queryByText("ملخص الفواتير والتحصيل الكامل حسب العملة")).not.toBeInTheDocument();
    expect(mocks.fetchSummary).toHaveBeenCalledTimes(1);
  });

  it("submits a source-change request with the selected customer, ERP scope and current revision", async () => {
    mocks.requestFinancialSourceChange.mockResolvedValue({
      request_id: "44444444-4444-4444-8444-444444444444",
      status: "pending_reconciliation",
      replayed: false,
      changed: true,
    });
    mocks.fetchFinancialSourceHistory
      .mockResolvedValueOnce({ records: [], total: 0, limit: 10, has_more: false, next_cursor: null })
      .mockResolvedValueOnce({
        records: [{
          request_id: "44444444-4444-4444-8444-444444444444",
          current_source_mode: "APP_ONLY", target_source_mode: "ONYX",
          status: "pending_reconciliation", can_review: false,
          reason: "توحيد حساب العميل مع سجل Onyx Pro",
          review_reason: null, expected_binding_revision: 2,
          requested_at: "2026-11-28T00:00:00Z", reviewed_at: null,
          reconciliation_result: null, reconciliation_source_as_of: null,
          reconciliation_currency_codes: [], reconciliation_record_counts: {},
        }],
        total: 1, limit: 10, has_more: false, next_cursor: null,
      });
    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    expect(await screen.findByText(/إدارة مصدر الحساب المالي/)).toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("المصدر المالي المطلوب"), { target: { value: "ONYX" } });
    fireEvent.change(screen.getByLabelText("مرجع الشركة في ERP"), { target: { value: "ONYX-COMPANY-01" } });
    fireEvent.change(screen.getByLabelText("مرجع الفرع في ERP"), { target: { value: "ONYX-BRANCH-01" } });
    fireEvent.change(screen.getByLabelText("مرجع حساب العميل في ERP"), { target: { value: "ONYX-CUST-0001" } });
    fireEvent.change(screen.getByLabelText("سبب تغيير المصدر"), { target: { value: "توحيد حساب العميل مع سجل Onyx Pro" } });

    fireEvent.click(screen.getByRole("button", { name: "إرسال طلب تغيير مصدر الحساب" }));
    await waitFor(() => expect(mocks.requestFinancialSourceChange).toHaveBeenCalledWith(expect.objectContaining({
      customerId,
      targetSourceMode: "ONYX",
      externalAccountRef: "ONYX-CUST-0001",
      companyExternalRef: "ONYX-COMPANY-01",
      branchExternalRef: "ONYX-BRANCH-01",
      reason: "توحيد حساب العميل مع سجل Onyx Pro",
      expectedBindingRevision: 2,
    })));
    expect(await screen.findByText(/أُنشئ طلب تغيير المصدر/)).toBeInTheDocument();
    expect(screen.getByText(/44444444-4444-4444-8444-444444444444/)).toBeInTheDocument();
    expect(await screen.findByText(/بانتظار المطابقة/)).toBeInTheDocument();
    expect(screen.getByText(/سجل طلبات تغيير المصدر/)).toBeInTheDocument();
    expect(mocks.fetchFinancialSourceHistory).toHaveBeenCalledWith(customerId, 10);
    expect(mocks.fetchSummary).not.toHaveBeenCalled();
  });





  it("loads a next keyset page without duplicating the first request", async () => {
    const first = {
      request_id: "11111111-1111-4111-8111-111111111111",
      current_source_mode: "APP_ONLY", target_source_mode: "ONYX",
      status: "pending_reconciliation", can_review: false,
      reason: "ترحيل حساب العميل إلى ERP", review_reason: null,
      expected_binding_revision: 1, requested_at: "2026-11-28T00:01:00Z",
      reviewed_at: null, reconciliation_result: null, reconciliation_source_as_of: null,
      reconciliation_currency_codes: [], reconciliation_record_counts: {},
    };
    const second = {
      ...first,
      request_id: "22222222-2222-4222-8222-222222222222",
      requested_at: "2026-11-28T00:00:00Z",
    };
    const cursor = { requested_at: first.requested_at, request_id: first.request_id };
    mocks.fetchFinancialSourceHistory
      .mockResolvedValueOnce({ records: [first], total: 2, limit: 10, has_more: true, next_cursor: cursor })
      .mockResolvedValueOnce({ records: [second], total: 2, limit: 10, has_more: false, next_cursor: null });
    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    expect(await screen.findByText(/11111111/)).toBeInTheDocument();
    fireEvent.click(await screen.findByRole("button", { name: "تحميل المزيد من الطلبات" }));
    expect(await screen.findByText(/22222222/)).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "تحميل المزيد من الطلبات" })).not.toBeInTheDocument();
    expect(mocks.fetchFinancialSourceHistory).toHaveBeenNthCalledWith(2, customerId, 10, cursor);
  });

  it("allows an independent checker to approve a matched request and reloads the authoritative source", async () => {
    const requestId = "55555555-5555-4555-8555-555555555555";
    const reviewable = {
      request_id: requestId,
      current_source_mode: "APP_ONLY",
      target_source_mode: "ONYX",
      status: "pending_approval",
      can_review: true,
      reason: "توحيد حساب العميل مع سجل Onyx Pro",
      review_reason: null,
      expected_binding_revision: 2,
      requested_at: "2026-11-28T00:00:00Z",
      reviewed_at: null,
      reconciliation_result: "matched",
      reconciliation_source_as_of: "2026-11-28T00:00:00Z",
      reconciliation_currency_codes: ["YER", "USD"],
      reconciliation_record_counts: { invoices: 2, payments: 1, statement_entries: 3 },
    };
    const completed = {
      ...reviewable,
      status: "approved",
      can_review: false,
      review_reason: "تمت مطابقة الأرصدة وتفعيل المصدر",
      reviewed_at: "2026-11-28T00:30:00Z",
    };
    mocks.fetchFinancialSourceHistory
      .mockResolvedValueOnce({ records: [reviewable], total: 1, limit: 10 })
      .mockResolvedValueOnce({ records: [completed], total: 1, limit: 10 });
    mocks.reviewFinancialSourceChange.mockResolvedValue({
      request_id: requestId, status: "approved", replayed: false,
    });

    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    expect(await screen.findByText(/بانتظار اعتماد المحاسبة/)).toBeInTheDocument();
    fireEvent.click(await screen.findByRole("button", { name: "مراجعة الطلب" }));
    fireEvent.change(screen.getByLabelText("سبب مراجعة 55555555"), {
      target: { value: "تمت مطابقة أرصدة YER وUSD واعتماد التحويل" },
    });
    fireEvent.click(screen.getByRole("button", { name: "اعتماد وتفعيل المصدر" }));

    await waitFor(() => expect(mocks.reviewFinancialSourceChange).toHaveBeenCalledWith(
      requestId, "approve", "تمت مطابقة أرصدة YER وUSD واعتماد التحويل",
    ));
    expect(await screen.findByText("معتمد")).toBeInTheDocument();
    await waitFor(() => expect(mocks.fetchFinancialSource).toHaveBeenCalledTimes(2));
    expect(mocks.fetchSummary).not.toHaveBeenCalled();
  });

  it("does not offer source activation while a request is awaiting reconciliation", async () => {
    const requestId = "77777777-7777-4777-8777-777777777777";
    mocks.fetchFinancialSourceHistory.mockResolvedValue({
      records: [{
        request_id: requestId,
        current_source_mode: "APP_ONLY",
        target_source_mode: "ONYX",
        status: "pending_reconciliation",
        can_review: true,
        reason: "توحيد الحساب مع النظام الخارجي",
        review_reason: null,
        expected_binding_revision: 2,
        requested_at: "2026-11-28T00:00:00Z",
        reviewed_at: null,
        reconciliation_result: "mismatch",
        reconciliation_source_as_of: "2026-11-28T00:00:00Z",
        reconciliation_currency_codes: ["YER"],
        reconciliation_record_counts: { invoices: 2 },
      }],
      total: 1,
      limit: 10,
    });
    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    fireEvent.click(await screen.findByRole("button", { name: "مراجعة الطلب" }));
    expect(screen.queryByRole("button", { name: "اعتماد وتفعيل المصدر" })).not.toBeInTheDocument();
    expect(screen.getByRole("button", { name: "رفض الطلب" })).toBeInTheDocument();
  });

  it("does not render source-change controls for a suspended financial source", async () => {
    mocks.fetchFinancialSource.mockResolvedValue({
      ...onyxSource,
      source_status: "suspended",
    });
    render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    expect(await screen.findByRole("alert")).toHaveTextContent("مصدر الحساب المالي موقوف");
    expect(screen.queryByText("إدارة مصدر الحساب المالي")).not.toBeInTheDocument();
  });

  it("ignores a late financial-source response after the selected customer changes", async () => {
    const otherCustomerId = "33333333-3333-4333-8333-333333333333";
    let resolveFirstSource!: (value: typeof appOnlySource) => void;
    mocks.loadScopedCustomer
      .mockResolvedValueOnce({ data: { id: customerId }, error: null })
      .mockResolvedValueOnce({ data: { id: otherCustomerId }, error: null });
    mocks.fetchFinancialSource.mockImplementation((id: string) => id === customerId
      ? new Promise<typeof appOnlySource>(resolve => { resolveFirstSource = resolve; })
      : Promise.resolve(onyxSource));

    const view = render(<AdminCustomer360 customer={{ id: customerId }} onClose={vi.fn()} />);
    await waitFor(() => expect(mocks.fetchFinancialSource).toHaveBeenCalledWith(customerId));
    view.rerender(<AdminCustomer360 customer={{ id: otherCustomerId }} onClose={vi.fn()} />);
    expect(await screen.findByText(/مصدر الحساب المحدد: Onyx Pro/)).toBeInTheDocument();

    await act(async () => { resolveFirstSource(appOnlySource); });

    expect(screen.getByText(/مصدر الحساب المحدد: Onyx Pro/)).toBeInTheDocument();
    expect(mocks.fetchSummary).not.toHaveBeenCalled();
  });
});
