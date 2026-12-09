// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";

const mocks = vi.hoisted(() => ({
  fetch: vi.fn(),
}));

vi.mock("@/lib/admin-runtime-error-log", () => ({
  ADMIN_RUNTIME_ERROR_PAGE_SIZE: 50,
  fetchAdminRuntimeErrorEvents: mocks.fetch,
}));

import { ErrorLogScreen } from "@/components/admin/operations/ErrorLogScreen";

const firstEvent = {
  id: "10000000-0000-4000-8000-000000000001",
  error_name: "TypeError",
  boundary: "storefront.checkout",
  http_status: 500,
  source: "BROWSER" as const,
  created_at: "2026-12-08T00:00:00.000Z",
};

describe("persistent admin error log screen", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.fetch.mockResolvedValue({ items: [firstEvent], total: 1, limit: 50, offset: 0 });
  });

  afterEach(() => cleanup());

  it("renders source-backed error metadata without raw message or stack fields", async () => {
    render(<ErrorLogScreen />);

    expect(await screen.findByText("TypeError")).toBeInTheDocument();
    expect(screen.getByText("storefront.checkout")).toBeInTheDocument();
    expect(screen.getByText("HTTP 500")).toBeInTheDocument();
    expect(screen.getByText("المصدر: المتصفح")).toBeInTheDocument();
    expect(mocks.fetch).toHaveBeenCalledWith({ limit: 50, offset: 0, errorName: null });
  });

  it("loads the next server page and resets to the first page when the type filter changes", async () => {
    mocks.fetch.mockImplementation(({ offset, errorName }: { offset: number; errorName: string | null }) => {
      if (errorName === "TypeError") {
        return Promise.resolve({ items: [], total: 0, limit: 50, offset });
      }
      if (offset === 50) {
        return Promise.resolve({
          items: [{ ...firstEvent, id: "older-event", error_name: "Error" }],
          total: 51,
          limit: 50,
          offset,
        });
      }
      return Promise.resolve({ items: [firstEvent], total: 51, limit: 50, offset });
    });
    render(<ErrorLogScreen />);

    expect(await screen.findByText("TypeError")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "التالي" }));
    await waitFor(() => expect(mocks.fetch).toHaveBeenLastCalledWith({ limit: 50, offset: 50, errorName: null }));
    expect(await screen.findByText("Error", { selector: "strong" })).toBeInTheDocument();

    fireEvent.change(screen.getByLabelText("نوع الخطأ"), { target: { value: "TypeError" } });
    await waitFor(() => expect(mocks.fetch).toHaveBeenLastCalledWith({ limit: 50, offset: 0, errorName: "TypeError" }));
    expect(await screen.findByText("لا توجد أخطاء مسجلة ضمن المرشح الحالي.")).toBeInTheDocument();
  });

  it("surfaces permission and source failures without inventing an empty result", async () => {
    mocks.fetch.mockRejectedValue(new Error("قراءة سجل الأخطاء متاحة لمدير المؤسسة ومدير النظام فقط."));
    render(<ErrorLogScreen />);

    expect(await screen.findByRole("alert")).toHaveTextContent(
      "قراءة سجل الأخطاء متاحة لمدير المؤسسة ومدير النظام فقط.",
    );
    expect(screen.queryByText("لا توجد أخطاء مسجلة ضمن المرشح الحالي.")).not.toBeInTheDocument();
  });

  it("shows a truthful empty state when the server confirms zero rows", async () => {
    mocks.fetch.mockResolvedValue({ items: [], total: 0, limit: 50, offset: 0 });
    render(<ErrorLogScreen />);

    expect(await screen.findByText("لا توجد أخطاء مسجلة ضمن المرشح الحالي.")).toHaveAttribute("role", "status");
  });
});
