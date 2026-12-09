// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen } from "@testing-library/react";
import { AdminAccessMatrix } from "./AdminAccessMatrix";

afterEach(() => {
  cleanup();
  vi.unstubAllGlobals();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe("AdminAccessMatrix selected-role comparison", () => {
  it("compares selected roles and filters the matrix to actual permission differences", () => {
    render(<AdminAccessMatrix />);

    fireEvent.click(screen.getByRole("button", { name: "مقارنة أدوار محددة" }));

    expect(screen.getByRole("checkbox", { name: "اختيار دور مدير النظام للمقارنة" })).toBeChecked();
    expect(screen.getByRole("checkbox", { name: "اختيار دور موظف تشغيل للمقارنة" })).toBeChecked();

    // Page and operation decisions come from the same policy registry used by the app.
    expect(screen.getByTestId("page-finance-admin")).toHaveTextContent("مسموح");
    expect(screen.getByTestId("page-finance-staff")).toHaveTextContent("ممنوع");
    expect(screen.getByTestId("operation-role_assignment-admin")).toHaveTextContent("مسموح");
    expect(screen.getByTestId("operation-role_assignment-staff")).toHaveTextContent("ممنوع");

    // Both roles can open the dashboard, so it is hidden while "differences only" is active.
    expect(screen.queryByTestId("page-dashboard-admin")).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("checkbox", { name: "عرض الفروقات فقط" }));
    expect(screen.getByTestId("page-dashboard-admin")).toBeInTheDocument();
  });

  it("keeps at least two roles selected for a meaningful comparison", () => {
    render(<AdminAccessMatrix />);
    fireEvent.click(screen.getByRole("button", { name: "مقارنة أدوار محددة" }));

    expect(screen.getByRole("checkbox", { name: "اختيار دور مدير النظام للمقارنة" })).toBeDisabled();
    expect(screen.getByRole("checkbox", { name: "اختيار دور موظف تشغيل للمقارنة" })).toBeDisabled();
  });
});


describe("AdminAccessMatrix CSV export", () => {
  it("downloads the complete UTF-8 role, page and operation matrix", async () => {
    vi.useFakeTimers();
    const createObjectURL = vi.fn((_blob: Blob) => "blob:admin-access-matrix");
    const revokeObjectURL = vi.fn();
    vi.stubGlobal("URL", { createObjectURL, revokeObjectURL });
    const anchorClick = vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(function (this: HTMLAnchorElement) {
      expect(this.download).toBe("aghbari-admin-access-matrix.csv");
    });

    render(<AdminAccessMatrix />);
    fireEvent.click(screen.getByRole("button", { name: "تصدير مصفوفة الصلاحيات CSV" }));

    expect(createObjectURL).toHaveBeenCalledTimes(1);
    const blob = createObjectURL.mock.calls[0]?.[0];
    expect(blob).toBeInstanceOf(Blob);
    expect(blob?.type).toBe("text/csv;charset=utf-8");
    expect(anchorClick).toHaveBeenCalledTimes(1);
    expect(screen.getByText("تم إنشاء ملف مصفوفة الصلاحيات وبدء تنزيله.").closest('[role="status"]')).toBeInTheDocument();

    await vi.runOnlyPendingTimersAsync();
    expect(revokeObjectURL).toHaveBeenCalledWith("blob:admin-access-matrix");
  });
  it("shows a recoverable error when the browser cannot create the download URL", () => {
    const createObjectURL = vi.fn(() => { throw new Error("download blocked"); });
    const revokeObjectURL = vi.fn();
    vi.stubGlobal("URL", { createObjectURL, revokeObjectURL });

    render(<AdminAccessMatrix />);
    fireEvent.click(screen.getByRole("button", { name: "تصدير مصفوفة الصلاحيات CSV" }));

    expect(createObjectURL).toHaveBeenCalledTimes(1);
    expect(screen.getByText("تعذر إنشاء ملف المصفوفة؛ أعد المحاولة.").closest('[role="alert"]')).toBeInTheDocument();
    expect(revokeObjectURL).not.toHaveBeenCalled();
  });

});
