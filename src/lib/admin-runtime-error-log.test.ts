// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  rpc: vi.fn(),
}));

vi.mock("@/lib/supabase", () => ({
  supabase: { rpc: mocks.rpc },
}));

import {
  fetchAdminRuntimeErrorEvents,
  recordAdminRuntimeErrorEvent,
} from "@/lib/admin-runtime-error-log";

describe("admin runtime error log data contract", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.rpc.mockResolvedValue({
      data: { accepted: true, inserted: true, reason: "RECORDED" },
      error: null,
    });
  });

  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllGlobals();
  });

  it("sends only safe metadata and excludes arbitrary boundary content", async () => {
    const eventKey = "10000000-0000-4000-8000-000000000001";
    vi.stubGlobal("crypto", { randomUUID: () => eventKey } as unknown as Crypto);

    const accepted = await recordAdminRuntimeErrorEvent({
      errorName: "TypeError",
      boundary: "https://example.test/path?token=secret",
      httpStatus: 500,
    });

    expect(accepted).toBe(true);
    expect(mocks.rpc).toHaveBeenCalledWith("record_admin_runtime_error_event", {
      p_event_key: eventKey,
      p_error_name: "TypeError",
      p_boundary: null,
      p_http_status: 500,
    });
    expect(JSON.stringify(mocks.rpc.mock.calls)).not.toContain("secret");
  });

  it("rejects invalid page bounds and strips unapproved projection fields", async () => {
    await expect(fetchAdminRuntimeErrorEvents({ limit: 101, offset: 0 })).rejects.toThrow(
      "حدود صفحة سجل الأخطاء غير صالحة.",
    );

    mocks.rpc.mockResolvedValueOnce({
      data: {
        items: [{ id: "x", error_name: "TypeError", boundary: "ok", http_status: 500,
          source: "BROWSER", created_at: "2026-12-08T00:00:00.000Z", message: "must not pass" }],
        total: 1,
        limit: 50,
        offset: 0,
      },
      error: null,
    });

    const page = await fetchAdminRuntimeErrorEvents();
    expect(page.items[0]).not.toHaveProperty("message");
    expect(JSON.stringify(page.items)).not.toContain("must not pass");
  });

  it("maps forbidden reads to a role-safe message and suppresses ingestion failures", async () => {
    mocks.rpc.mockResolvedValueOnce({ data: null, error: { code: "42501" } });
    await expect(fetchAdminRuntimeErrorEvents()).rejects.toThrow(
      "قراءة سجل الأخطاء متاحة لمدير المؤسسة ومدير النظام فقط.",
    );

    mocks.rpc.mockRejectedValueOnce(new Error("transport failed"));
    const result = await recordAdminRuntimeErrorEvent({ errorName: "Error" });
    expect(result).toBe(false);
  });
});
