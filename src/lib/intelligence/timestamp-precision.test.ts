import { describe, expect, it } from "vitest";
import { timestampMicroseconds } from "./timestamp-precision";

describe("timestampMicroseconds", () => {
  it("preserves PostgreSQL microsecond precision", () => {
    expect(timestampMicroseconds("2026-11-28T12:00:00.123456Z")).not.toBeNull();
    expect(timestampMicroseconds("2026-11-28T12:00:00.123456Z"))
      .not.toBe(timestampMicroseconds("2026-11-28T12:00:00.123457Z"));
  });

  it("treats equivalent UTC-offset instants as equal", () => {
    expect(timestampMicroseconds("2026-11-28T14:00:00.123456+02:00"))
      .toBe(timestampMicroseconds("2026-11-28T12:00:00.123456Z"));
  });

  it.each([
    "2026-11-28T12:00:00.1234567Z",
    "2026-11-28T12:00:00.123456",
    "2026-11-28T12:00:00.123456+14:01",
    "2026-11-28T12:00:00.123456+15:00",
    "2026-02-31T12:00:00.123456Z",
    "not-a-timestamp",
  ])("rejects unsupported or invalid instant %s", value => {
    expect(timestampMicroseconds(value)).toBeNull();
  });

  it("rejects non-string input", () => {
    expect(timestampMicroseconds(null)).toBeNull();
    expect(timestampMicroseconds(0)).toBeNull();
    expect(timestampMicroseconds({})).toBeNull();
  });
});
