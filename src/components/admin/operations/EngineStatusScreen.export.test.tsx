// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import type { AdminEngineObservationSnapshot } from "@/lib/admin-operation-engine-observations";

const mocks = vi.hoisted(() => ({ readAdminEngineObservations: vi.fn() }));
vi.mock("@/lib/admin-operation-engine-observations", () => ({
  readAdminEngineObservations: mocks.readAdminEngineObservations,
}));

import { EngineStatusScreen } from "@/components/admin/operations/EngineStatusScreen";

const snapshot: AdminEngineObservationSnapshot = {
  checkedAt: "2026-12-08T00:00:00.000Z",
  items: [{
    id: "import",
    title: "محرك الاستيراد",
    source: "public.import_jobs · fetchImportJobsPage",
    sourceStatus: "READABLE",
    runtimeStatus: "UNKNOWN",
    checkedAt: "2026-12-08T00:00:00.000Z",
    latencyMs: 12,
    recordCount: 4,
    latestRecordAt: "2026-12-07T23:00:00.000Z",
    summary: "تمت قراءة أربعة سجلات.",
    boundary: "قراءة محفوظة فقط.",
  }],
};

describe("EngineStatusScreen export", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.readAdminEngineObservations.mockResolvedValue(snapshot);
    Object.defineProperty(window.URL, "createObjectURL", {
      configurable: true,
      value: vi.fn(() => "blob:engine-observations"),
    });
    Object.defineProperty(window.URL, "revokeObjectURL", {
      configurable: true,
      value: vi.fn(),
    });
    vi.spyOn(HTMLAnchorElement.prototype, "click").mockImplementation(() => undefined);
  });

  afterEach(() => {
    cleanup();
    vi.restoreAllMocks();
  });

  it("exports the exact currently loaded engine observation snapshot", async () => {
    render(<EngineStatusScreen />);
    expect(await screen.findByText("محرك الاستيراد")).toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "تصدير لقطة الفحص CSV" }));
    await waitFor(() => expect(window.URL.createObjectURL).toHaveBeenCalledTimes(1));
    expect(HTMLAnchorElement.prototype.click).toHaveBeenCalled();
  });

  it("does not offer an export when no observation items were returned", async () => {
    mocks.readAdminEngineObservations.mockResolvedValueOnce({ ...snapshot, items: [] });
    render(<EngineStatusScreen />);
    expect(await screen.findByText("لم تُرجع مصادر الحالة أي عناصر.")).toBeInTheDocument();
    expect(screen.queryByRole("button", { name: "تصدير لقطة الفحص CSV" })).not.toBeInTheDocument();
  });
});
