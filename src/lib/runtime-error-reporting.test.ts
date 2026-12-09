// @vitest-environment jsdom
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  record: vi.fn(),
}));

vi.mock("@/lib/admin-runtime-error-log", () => ({
  recordAdminRuntimeErrorEvent: mocks.record,
}));

import { reportRuntimeError } from "@/lib/runtime-error-reporting";

describe("runtime error reporting privacy", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    mocks.record.mockResolvedValue(false);
    vi.spyOn(console, "error").mockImplementation(() => undefined);
  });

  afterEach(() => vi.restoreAllMocks());

  it("persists only error class, safe boundary context and HTTP status", () => {
    const error = new TypeError("private exception message");
    error.stack = "private stack frame with /customers/customer-secret?token=secret";

    reportRuntimeError(error, { boundary: "tanstack_root_error_component" });

    expect(mocks.record).toHaveBeenCalledWith({
      errorName: "TypeError",
      httpStatus: undefined,
      boundary: "tanstack_root_error_component",
    });
    expect(JSON.stringify(mocks.record.mock.calls)).not.toContain("private exception message");
    expect(JSON.stringify(mocks.record.mock.calls)).not.toContain("customer-secret");
    expect(JSON.stringify(mocks.record.mock.calls)).not.toContain("token=secret");
  });

  it("reports response status without persisting response text", () => {
    const response = new Response("private response body", { status: 503 });
    reportRuntimeError(response, { boundary: "tanstack_root_error_component" });

    expect(mocks.record).toHaveBeenCalledWith({
      errorName: "ResponseError",
      httpStatus: 503,
      boundary: "tanstack_root_error_component",
    });
    expect(JSON.stringify(mocks.record.mock.calls)).not.toContain("private response body");
  });
});
