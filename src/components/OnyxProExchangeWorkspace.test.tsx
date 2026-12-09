// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import "@testing-library/jest-dom/vitest";

const mocks = vi.hoisted(() => ({
  fetchActiveInventoryWarehouses: vi.fn(),
  fetchOnyxProLiveExportRecords: vi.fn(),
  buildOnyxProDataWorkbook: vi.fn(),
  invokeErpReadSync: vi.fn(),
}));

vi.mock("@/integrations/supabase/client", () => ({
  supabase: { functions: { invoke: mocks.invokeErpReadSync } },
}));

vi.mock("@/lib/api", () => ({
  fetchActiveInventoryWarehouses: mocks.fetchActiveInventoryWarehouses,
}));

vi.mock("@/lib/onyx-pro-live-export", () => ({
  ONYX_PRO_LIVE_DATASET_IDS: ["products", "customers", "warehouses", "stock_balances"],
  fetchOnyxProLiveExportRecords: mocks.fetchOnyxProLiveExportRecords,
}));

vi.mock("@/lib/onyx-pro-workbook", () => ({
  buildOnyxProDataCsv: vi.fn(() => ""),
  buildOnyxProDataWorkbook: mocks.buildOnyxProDataWorkbook,
  buildOnyxProWorkbook: vi.fn(() => new Uint8Array([1])),
  onyxProDatasetCsvFilename: vi.fn(() => "Aghbari-Onyx-Headers.csv"),
  onyxProLiveDatasetCsvFilename: vi.fn(() => "Aghbari-Onyx-Live.csv"),
  onyxProLiveWorkbookFilename: vi.fn(() => "Aghbari-Onyx-Live.xlsx"),
  onyxProWorkbookFilename: vi.fn(() => "Aghbari-Onyx-Template.xlsx"),
  ONYX_PRO_WORKBOOK_MIME: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
}));

import { OnyxProExchangeWorkspace } from "./OnyxProExchangeWorkspace";

const warehouses = [
  { id: "warehouse-1", name: "المستودع الرئيسي", code: "WH-01" },
  { id: "warehouse-2", name: "مستودع الفرع", code: "WH-02" },
];

describe("OnyxProExchangeWorkspace live stock export scope", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.fetchActiveInventoryWarehouses.mockResolvedValue(warehouses);
    mocks.fetchOnyxProLiveExportRecords.mockResolvedValue({
      products: [],
      customers: [],
      warehouses: [],
      stock_balances: [],
    });
    mocks.buildOnyxProDataWorkbook.mockReturnValue(new Uint8Array([1, 2, 3]));
    mocks.invokeErpReadSync.mockResolvedValue({
      data: {
        status: "complete",
        transport_status: "BLOCKED_VENDOR_EVIDENCE",
        next_allowed_action: "READ_STATUS_ONLY",
        scope_status: {
          state: "complete",
          checkpointVersion: 3,
          hasCursor: false,
          pendingWatermark: null,
          completedWatermark: "2026-11-28T00:30:00Z",
          lastSuccessfulReadAt: "2026-11-28T00:31:00Z",
          receipts: {
            records: [{
              pageNumber: 1, httpStatus: 200, hasNextCursor: false, recordsReceived: 2,
              counts: { created: 2, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
              completed: true, committedVersion: 3, recordedAt: "2026-11-28T00:31:00Z",
              pendingWatermark: null, completedWatermark: "2026-11-28T00:30:00Z",
            }],
            total: 1, limit: 10, offset: 0, checkpointVersion: 3, hasCursor: false,
          },
          failures: {
            records: [{
              errorCode: "ERP_PROVIDER_NOT_CONFIGURED", httpStatus: 503,
              retryable: false, recordedAt: "2026-11-28T00:20:00Z",
            }],
            total: 1, limit: 10, offset: 0,
          },
        },
      },
      error: null,
    });
    vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => {});
    Object.defineProperty(URL, "createObjectURL", {
      configurable: true,
      value: vi.fn(() => "blob:onyx-export-test"),
    });
    Object.defineProperty(URL, "revokeObjectURL", {
      configurable: true,
      value: vi.fn(),
    });
  });

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("states both ERP transports accurately without claiming a live connection", () => {
    render(
      <OnyxProExchangeWorkspace
        onBack={vi.fn()}
        onOpenImport={vi.fn()}
        canManageImports
        onOpenSnapshots={vi.fn()}
      />,
    );

    const readiness = screen.getByRole("region", { name: "حالة تكامل الأنظمة المحاسبية" });
    expect(readiness).toHaveTextContent("Onyx Pro");
    expect(readiness).toHaveTextContent("المتكامل المحاسبي");
    expect(readiness).toHaveTextContent("لا يرسلها تلقائيًا إلى خادم Onyx");
    expect(readiness).toHaveTextContent("لا ينفذ طلبًا إلى ERP ولا يكتب في المبيعات أو المخزون أو الدفتر المالي");

    expect(screen.getByRole("region", { name: "تصدير بيانات الأغبري الحالية إلى Onyx" })).toBeInTheDocument();
  });

  it("reads stored ERP checkpoint, successful watermark, receipts and redacted failures without vendor transport", async () => {
    render(
      <OnyxProExchangeWorkspace
        onBack={vi.fn()}
        onOpenImport={vi.fn()}
        canManageImports
        onOpenSnapshots={vi.fn()}
      />,
    );
    fireEvent.change(screen.getByLabelText("معرف الشركة الخارجي"), { target: { value: "company-01" } });
    fireEvent.change(screen.getByLabelText("معرف الفرع الخارجي"), { target: { value: "branch-01" } });
    fireEvent.change(screen.getByLabelText("معرف المستودع للأرصدة"), { target: { value: "warehouse-01" } });
    fireEvent.change(screen.getByLabelText("العملة للبيانات المالية والأسعار"), { target: { value: "YER" } });
    fireEvent.click(screen.getByRole("button", { name: "قراءة حالة الأنواع التسعة" }));

    await waitFor(() => expect(mocks.invokeErpReadSync).toHaveBeenCalledTimes(9));
    const receiptCall = mocks.invokeErpReadSync.mock.calls.find(
      (call) => call[1]?.body?.object_type === "customer_payment_receipts",
    );
    expect(receiptCall?.[0]).toBe("erp-read-sync");
    expect(receiptCall?.[1].body).toMatchObject({
      provider: "onyx_pro",
      object_type: "customer_payment_receipts",
      company_external_id: "company-01",
      branch_external_id: "branch-01",
      currency_code: "YER",
      preview_only: true,
      status_only: true,
    });
    expect(screen.getAllByText("آخر قراءة مكتملة").length).toBeGreaterThan(0);
    expect(screen.getAllByText((_, element) => element?.textContent?.trim() === "إصدار نقطة الحفظ: 3").length).toBeGreaterThan(0);
    expect(screen.getAllByText(/ERP_PROVIDER_NOT_CONFIGURED/).length).toBeGreaterThan(0);
    expect(screen.getAllByText(/صفحة 1 · HTTP 200 · 2 سجل/).length).toBeGreaterThan(0);
    expect(screen.getByText(/النقل الخارجي متوقف/)).toBeInTheDocument();
  });

  it("does not query any ERP scope until a company and branch are supplied", async () => {
    render(
      <OnyxProExchangeWorkspace
        onBack={vi.fn()}
        onOpenImport={vi.fn()}
        canManageImports
        onOpenSnapshots={vi.fn()}
      />,
    );
    fireEvent.click(screen.getByRole("button", { name: "قراءة حالة الأنواع التسعة" }));
    expect(await screen.findByRole("alert")).toHaveTextContent("أدخل معرف الشركة والفرع");
    expect(mocks.invokeErpReadSync).not.toHaveBeenCalled();
  });

  it("loads active tenant warehouses and exposes all-warehouse export by default", async () => {
    render(
      <OnyxProExchangeWorkspace
        onBack={vi.fn()}
        onOpenImport={vi.fn()}
        canManageImports
        onOpenSnapshots={vi.fn()}
      />,
    );

    expect(await screen.findByRole("option", { name: "المستودع الرئيسي — WH-01" })).toBeInTheDocument();
    const selector = screen.getByRole("combobox", { name: "نطاق تصدير أرصدة المخزون" });
    expect(selector).toHaveValue("");
    expect(screen.getByRole("option", { name: "جميع المستودعات النشطة" })).toBeInTheDocument();
    expect(mocks.fetchActiveInventoryWarehouses).toHaveBeenCalledTimes(1);
  });

  it("passes a selected warehouse to the live Excel export and confirms the real row counts", async () => {
    render(
      <OnyxProExchangeWorkspace
        onBack={vi.fn()}
        onOpenImport={vi.fn()}
        canManageImports
        onOpenSnapshots={vi.fn()}
      />,
    );

    const selector = await screen.findByRole("combobox", { name: "نطاق تصدير أرصدة المخزون" });
    fireEvent.change(selector, { target: { value: "warehouse-2" } });
    fireEvent.click(screen.getByRole("button", { name: "تنزيل Excel بالبيانات الفعلية" }));

    await waitFor(() => expect(mocks.fetchOnyxProLiveExportRecords).toHaveBeenCalledWith(
      ["products", "customers", "warehouses", "stock_balances"],
      { stockWarehouseId: "warehouse-2" },
    ));
    expect(await screen.findByRole("status")).toHaveTextContent("المستودعات: 0");
    expect(screen.getByRole("status")).toHaveTextContent("أرصدة المخزون: 0");
    expect(mocks.buildOnyxProDataWorkbook).toHaveBeenCalledTimes(1);
  });

  it("disables stock export and reports the warehouse-read failure without claiming success", async () => {
    mocks.fetchActiveInventoryWarehouses.mockRejectedValueOnce(new Error("تعذر تحميل المستودعات"));
    render(
      <OnyxProExchangeWorkspace
        onBack={vi.fn()}
        onOpenImport={vi.fn()}
        canManageImports
        onOpenSnapshots={vi.fn()}
      />,
    );

    expect(await screen.findByRole("alert")).toHaveTextContent("تعذر تحميل المستودعات");
    expect(screen.getByRole("button", { name: "CSV أرصدة المخزون الحية" })).toBeDisabled();
    expect(screen.getByRole("button", { name: "تنزيل Excel بالبيانات الفعلية" })).toBeDisabled();
    expect(mocks.fetchOnyxProLiveExportRecords).not.toHaveBeenCalled();
  });

  it("shows ERP connector readiness without exposing exports to users without import access", () => {
    render(
      <OnyxProExchangeWorkspace
        onBack={vi.fn()}
        onOpenImport={vi.fn()}
        canManageImports={false}
        onOpenSnapshots={vi.fn()}
      />,
    );

    expect(screen.getByRole("region", { name: "حالة تكامل الأنظمة المحاسبية" })).toHaveTextContent("النقل الخارجي موقوف");
    expect(screen.getByRole("region", { name: "حالة تكامل الأنظمة المحاسبية" })).toHaveTextContent("موصل القراءة الخادمي موجود");
    expect(screen.queryByRole("button", { name: "قراءة حالة الأنواع التسعة" })).not.toBeInTheDocument();
    expect(screen.queryByRole("region", { name: "تصدير بيانات الأغبري الحالية إلى Onyx" })).not.toBeInTheDocument();
    expect(mocks.invokeErpReadSync).not.toHaveBeenCalled();
    expect(mocks.fetchActiveInventoryWarehouses).not.toHaveBeenCalled();
  });
});
