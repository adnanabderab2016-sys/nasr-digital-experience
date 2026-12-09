// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import type { OnyxSnapshotSummary } from "@/lib/api";

const mocks = vi.hoisted(() => ({
  useAuth: vi.fn(),
  fetchOnyxSnapshots: vi.fn(),
}));

vi.mock("@/lib/auth", () => ({ useAuth: mocks.useAuth }));
vi.mock("@/lib/api", () => ({ fetchOnyxSnapshots: mocks.fetchOnyxSnapshots }));
vi.mock("@/components/OnyxInventoryReconciliationActions", () => ({
  OnyxInventoryReconciliationActions: ({ snapshotId }: { snapshotId: string }) => (
    <button type="button" aria-label="تأكيد مصالحة اختبارية" data-testid="reconciliation-snapshot-id">{snapshotId}</button>
  ),
}));

import { OnyxInventoryReconciliationWorkspace } from "./OnyxInventoryReconciliationWorkspace";

const snapshot = {
  id: "a1000000-0000-0000-0000-000000000071",
  source_file_name: "onyx-inventory.xlsx",
  period_key: "2026-11",
  snapshot_version: 2,
  row_count: 3,
  data_quality_score: 96,
  created_at: "2026-11-13T00:00:00.000Z",
} as unknown as OnyxSnapshotSummary;

const targetSnapshot = {
  ...snapshot,
  id: "a1000000-0000-0000-0000-000000000072",
  source_file_name: "stock-balances-target.tsv",
  period_key: "2026-12",
} as unknown as OnyxSnapshotSummary;

describe("Onyx inventory reconciliation dialog accessibility", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.useAuth.mockReturnValue({
      ready: true,
      user: { roles: ["admin"] },
    });
    mocks.fetchOnyxSnapshots.mockResolvedValue([snapshot, targetSnapshot]);
    document.body.style.overflow = "";
  });

  afterEach(() => {
    cleanup();
    document.body.style.overflow = "";
    vi.restoreAllMocks();
  });

  it("moves focus into the dialog, traps Tab, closes with Escape and restores focus", async () => {
    render(<OnyxInventoryReconciliationWorkspace />);

    const launcher = screen.getByRole("button", { name: "مصالحة مخزون أونكس" });
    launcher.focus();
    fireEvent.click(launcher);

    const action = await screen.findByRole("button", { name: "تأكيد مصالحة اختبارية" });
    const dialog = screen.getByRole("dialog", {
      name: "مصالحة المخزون مع لقطة أونكس المعتمدة",
    });
    const close = screen.getByRole("button", { name: "إغلاق مصالحة مخزون أونكس" });

    await waitFor(() => expect(document.activeElement).toBe(close));
    expect(dialog).toHaveAttribute("aria-modal", "true");
    expect(launcher).toHaveAttribute("aria-expanded", "true");
    expect(document.body.style.overflow).toBe("hidden");

    fireEvent.keyDown(document, { key: "Tab", shiftKey: true });
    expect(document.activeElement).toBe(action);

    fireEvent.keyDown(document, { key: "Tab" });
    expect(document.activeElement).toBe(close);

    fireEvent.keyDown(document, { key: "Escape" });
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
    expect(launcher).toHaveAttribute("aria-expanded", "false");
    expect(document.activeElement).toBe(launcher);
    expect(document.body.style.overflow).toBe("");
  });

  it("opens directly on the selected import snapshot without showing a second launcher", async () => {
    const onClose = vi.fn();
    render(
      <OnyxInventoryReconciliationWorkspace
        initialSnapshotId={targetSnapshot.id}
        autoOpen
        showLauncher={false}
        onClose={onClose}
      />,
    );

    expect(await screen.findByRole("dialog", {
      name: "مصالحة المخزون مع لقطة أونكس المعتمدة",
    })).toBeInTheDocument();
    await waitFor(() => {
      expect(screen.getByLabelText("لقطة Onyx الجاهزة للمصالحة")).toHaveValue(targetSnapshot.id);
      expect(screen.getByTestId("reconciliation-snapshot-id")).toHaveTextContent(targetSnapshot.id);
    });
    expect(screen.queryByRole("button", { name: "مصالحة مخزون أونكس" })).not.toBeInTheDocument();

    fireEvent.click(screen.getByRole("button", { name: "إغلاق مصالحة مخزون أونكس" }));
    expect(onClose).toHaveBeenCalledTimes(1);
    await waitFor(() => expect(screen.queryByRole("dialog")).not.toBeInTheDocument());
  });

  it("fails closed when the requested snapshot is unavailable instead of selecting an unrelated snapshot", async () => {
    render(
      <OnyxInventoryReconciliationWorkspace
        initialSnapshotId="missing-snapshot-id"
        autoOpen
        showLauncher={false}
      />,
    );

    expect(await screen.findByRole("dialog", {
      name: "مصالحة المخزون مع لقطة أونكس المعتمدة",
    })).toBeInTheDocument();
    await waitFor(() => {
      expect(screen.getByLabelText("لقطة Onyx الجاهزة للمصالحة")).toHaveValue("");
    });
    expect(screen.getByRole("alert")).toHaveTextContent("لم نحدد لقطة بديلة");
    expect(screen.queryByTestId("reconciliation-snapshot-id")).not.toBeInTheDocument();
  });

  it("does not expose the reconciliation write workspace to staff", () => {
    mocks.useAuth.mockReturnValue({
      ready: true,
      user: { roles: ["staff"] },
    });

    render(<OnyxInventoryReconciliationWorkspace />);

    expect(screen.queryByRole("button", { name: "مصالحة مخزون أونكس" })).not.toBeInTheDocument();
    expect(mocks.fetchOnyxSnapshots).not.toHaveBeenCalled();
  });
});
