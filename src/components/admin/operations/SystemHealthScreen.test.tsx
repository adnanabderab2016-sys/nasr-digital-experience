// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import type { AdminEngineObservation, AdminEngineObservationSnapshot } from "@/lib/admin-operation-engine-observations";

const mocks = vi.hoisted(() => ({
  readAdminEngineObservations: vi.fn(),
}));

vi.mock("@/lib/admin-operation-engine-observations", () => ({
  readAdminEngineObservations: mocks.readAdminEngineObservations,
}));

import { SystemHealthScreen } from "./SystemHealthScreen";

const checkedAt = "2026-12-08T00:00:00.000Z";

function observation(
  id: AdminEngineObservation["id"],
  title: string,
  sourceStatus: AdminEngineObservation["sourceStatus"] = "READABLE",
): AdminEngineObservation {
  return {
    id,
    title,
    source: "public." + id + "_source",
    sourceStatus,
    runtimeStatus: "UNKNOWN",
    checkedAt,
    latencyMs: 15,
    recordCount: sourceStatus === "READABLE_EMPTY" ? 0 : sourceStatus === "READABLE" ? 2 : null,
    latestRecordAt: null,
    summary: "قراءة اختبارية آمنة.",
    boundary: "قراءة فقط؛ لا تثبت تنفيذ المحرك.",
  };
}

function snapshot(statuses: Partial<Record<AdminEngineObservation["id"], AdminEngineObservation["sourceStatus"]>> = {}): AdminEngineObservationSnapshot {
  return {
    checkedAt,
    items: [
      observation("import", "محرك الاستيراد", statuses.import),
      observation("pricing", "محرك التسعير", statuses.pricing ?? "READABLE_EMPTY"),
      observation("ai", "بوابة الذكاء الاصطناعي", statuses.ai ?? "READABLE"),
      observation("onyx", "مصدر لقطات Onyx", statuses.onyx ?? "READABLE"),
      observation("export", "محرك التصدير", statuses.export ?? "READABLE"),
    ],
  };
}

describe("SystemHealthScreen multi-source acceptance", () => {
  beforeEach(() => {
    vi.clearAllMocks();
  });

  afterEach(() => {
    cleanup();
  });

  it("reads five real sources and never promotes source readability to healthy runtime", async () => {
    mocks.readAdminEngineObservations.mockResolvedValueOnce(snapshot());
    render(<SystemHealthScreen />);

    expect(await screen.findByText("محرك الاستيراد")).toBeInTheDocument();
    expect(screen.getByText("محرك التسعير")).toBeInTheDocument();
    expect(screen.getByText("بوابة الذكاء الاصطناعي")).toBeInTheDocument();
    expect(screen.getByText("مصدر لقطات Onyx")).toBeInTheDocument();
    expect(screen.getByText("محرك التصدير")).toBeInTheDocument();
    expect(screen.getByText("غير مثبت · UNKNOWN")).toBeInTheDocument();
    expect(screen.getAllByText("UNKNOWN — غير مثبتة")).toHaveLength(5);
    expect(screen.getByText("5 / 5")).toBeInTheDocument();
    expect(mocks.readAdminEngineObservations).toHaveBeenCalledTimes(1);
  });

  it("shows denied and unavailable sources accurately without calling denied access an outage", async () => {
    mocks.readAdminEngineObservations.mockResolvedValueOnce(snapshot({
      pricing: "DENIED",
      onyx: "UNAVAILABLE",
      export: "TIMEOUT",
    }));
    render(<SystemHealthScreen />);

    expect(await screen.findByText("محجوب بالصلاحية")).toBeInTheDocument();
    expect(screen.getByText("المصدر غير متاح")).toBeInTheDocument();
    expect(screen.getByText("انتهت مهلة الفحص")).toBeInTheDocument();
    expect(screen.getByText("غير متاح · UNAVAILABLE")).toBeInTheDocument();
    expect(screen.getByText("2 / 5")).toBeInTheDocument();
  });

  it("refreshes all source observations and replaces the old snapshot", async () => {
    mocks.readAdminEngineObservations
      .mockResolvedValueOnce(snapshot())
      .mockResolvedValueOnce(snapshot({ import: "TIMEOUT" }));
    render(<SystemHealthScreen />);

    expect(await screen.findByText("محرك الاستيراد")).toBeInTheDocument();
    fireEvent.click(screen.getByRole("button", { name: "إعادة الفحص" }));

    await waitFor(() => expect(mocks.readAdminEngineObservations).toHaveBeenCalledTimes(2));
    expect(await screen.findByText("انتهت مهلة الفحص")).toBeInTheDocument();
    expect(screen.getByText("4 / 5")).toBeInTheDocument();
  });

  it("fails closed on a failed read cycle and does not retain the previous snapshot", async () => {
    mocks.readAdminEngineObservations.mockRejectedValueOnce(new Error("private provider detail"));
    render(<SystemHealthScreen />);

    expect(await screen.findByRole("alert")).toHaveTextContent("تعذر إكمال دورة فحص المصادر");
    expect(screen.queryByText("private provider detail")).not.toBeInTheDocument();
    expect(screen.queryByText("محرك الاستيراد")).not.toBeInTheDocument();
  });

  it("preserves the explicit AI source confirmation label without promoting aggregate health", async () => {
    mocks.readAdminEngineObservations.mockResolvedValueOnce(snapshot({ ai: "READABLE" }));
    render(<SystemHealthScreen />);

    expect(await screen.findByText("استجابة المصدر مؤكدة")).toBeInTheDocument();
    expect(screen.getByText("غير مثبت · UNKNOWN")).toBeInTheDocument();
  });

  it("uses fixed safe AI failure and timeout reasons without rendering raw source messages", async () => {
    mocks.readAdminEngineObservations.mockResolvedValueOnce(snapshot({ ai: "UNAVAILABLE" }));
    const unavailable = render(<SystemHealthScreen />);

    expect(await screen.findByText("المصدر غير متاح")).toBeInTheDocument();
    expect(screen.getByText("تعذرت قراءة المصدر المعتمد حالياً.")).toBeInTheDocument();
    unavailable.unmount();

    mocks.readAdminEngineObservations.mockResolvedValueOnce(snapshot({ ai: "TIMEOUT" }));
    render(<SystemHealthScreen />);

    expect(await screen.findByText("انتهت مهلة الفحص")).toBeInTheDocument();
    expect(screen.getByText("لم يستجب مصدر ميزانية بوابة الذكاء خلال المهلة المحددة.")).toBeInTheDocument();
    expect(screen.getByText("غير متاح · UNAVAILABLE")).toBeInTheDocument();
  });

  it("ignores a late read after unmount", async () => {
    let resolve: (value: AdminEngineObservationSnapshot) => void = () => undefined;
    mocks.readAdminEngineObservations.mockReturnValueOnce(new Promise((done) => { resolve = done; }));
    const view = render(<SystemHealthScreen />);
    view.unmount();
    resolve(snapshot());
    await Promise.resolve();
    expect(screen.queryByText("محرك الاستيراد")).not.toBeInTheDocument();
  });
});
