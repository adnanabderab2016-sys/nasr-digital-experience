import { describe, expect, it } from "vitest";
import { buildAdminAuditLogDateBounds, buildAdminAuditLogSearchFilter, filterAdminAuditLogByLocalDateRange } from "@/lib/admin-audit-log-filters";

describe("admin audit log local date range", () => {
  const dayStart = new Date(2026, 11, 8);
  const nextDayStart = new Date(2026, 11, 9);
  const previousDay = new Date(2026, 11, 7, 23, 59, 59, 999);
  const finalMillisecond = new Date(nextDayStart.getTime() - 1);
  const rows = [
    { id: "before", created_at: previousDay.toISOString() },
    { id: "start", created_at: dayStart.toISOString() },
    { id: "inside", created_at: new Date(2026, 11, 8, 12, 30).toISOString() },
    { id: "end", created_at: finalMillisecond.toISOString() },
    { id: "after", created_at: nextDayStart.toISOString() },
  ];

  it("builds a bounded OR search over audit identifiers and strips PostgREST syntax", () => {
    expect(buildAdminAuditLogSearchFilter("  category_renamed  ")).toBe(
      "action.ilike.*category\\_renamed*,entity_type.ilike.*category\\_renamed*",
    );
    expect(buildAdminAuditLogSearchFilter("11111111-1111-4111-8111-111111111111")).toBe(
      "id.eq.11111111-1111-4111-8111-111111111111,actor_id.eq.11111111-1111-4111-8111-111111111111,entity_id.eq.11111111-1111-4111-8111-111111111111,action.ilike.*11111111-1111-4111-8111-111111111111*,entity_type.ilike.*11111111-1111-4111-8111-111111111111*",
    );
    expect(buildAdminAuditLogSearchFilter("*,action.eq.admin")).toBe(
      "action.ilike.*action.eq.admin*,entity_type.ilike.*action.eq.admin*",
    );
    expect(buildAdminAuditLogSearchFilter("customer.status_changed")).toBe(
      "action.ilike.*customer.status\\_changed*,entity_type.ilike.*customer.status\\_changed*",
    );
    expect(buildAdminAuditLogSearchFilter("20000000")).toBe(
      "and(entity_id.gte.20000000-0000-0000-0000-000000000000,entity_id.lt.20000001-0000-0000-0000-000000000000)," +
      "and(actor_id.gte.20000000-0000-0000-0000-000000000000,actor_id.lt.20000001-0000-0000-0000-000000000000)," +
      "and(id.gte.20000000-0000-0000-0000-000000000000,id.lt.20000001-0000-0000-0000-000000000000)," +
      "action.ilike.*20000000*,entity_type.ilike.*20000000*",
    );
    expect(buildAdminAuditLogSearchFilter("20000000000000000000000000000000")).toBe(
      "id.eq.20000000-0000-0000-0000-000000000000,actor_id.eq.20000000-0000-0000-0000-000000000000,entity_id.eq.20000000-0000-0000-0000-000000000000,action.ilike.*20000000000000000000000000000000*,entity_type.ilike.*20000000000000000000000000000000*",
    );
    expect(buildAdminAuditLogSearchFilter("  !!!  ")).toBeNull();
    expect(() => buildAdminAuditLogSearchFilter("x".repeat(101))).toThrow("100 حرف");
  });

  it("includes both calendar-day boundaries and excludes adjacent days", () => {
    expect(filterAdminAuditLogByLocalDateRange(rows, "2026-12-08", "2026-12-08").map((row) => row.id))
      .toEqual(["start", "inside", "end"]);
  });

  it("supports an open start or end bound", () => {
    expect(filterAdminAuditLogByLocalDateRange(rows, "2026-12-08", "").map((row) => row.id))
      .toEqual(["start", "inside", "end", "after"]);
    expect(filterAdminAuditLogByLocalDateRange(rows, "", "2026-12-08").map((row) => row.id))
      .toEqual(["before", "start", "inside", "end"]);
  });

  it("returns the original rows when no date range is selected", () => {
    expect(filterAdminAuditLogByLocalDateRange(rows, "", "")).toEqual(rows);
  });

  it("fails closed for impossible dates, malformed values and reversed ranges", () => {
    expect(filterAdminAuditLogByLocalDateRange(rows, "2026-02-30", "")).toEqual([]);
    expect(filterAdminAuditLogByLocalDateRange(rows, "not-a-date", "")).toEqual([]);
    expect(filterAdminAuditLogByLocalDateRange(rows, "2026-12-09", "2026-12-08")).toEqual([]);
    expect(filterAdminAuditLogByLocalDateRange([{ created_at: "not-a-timestamp" }], "2026-12-08", ""))
      .toEqual([]);
  });

  it("builds a full local calendar interval with an exclusive next-day end", () => {
    const bounds = buildAdminAuditLogDateBounds("2026-12-01", "2026-12-08");
    expect(bounds.fromInclusive).toBe(new Date(2026, 11, 1, 0, 0, 0, 0).toISOString());
    expect(bounds.toExclusive).toBe(new Date(2026, 11, 9, 0, 0, 0, 0).toISOString());
  });

  it("allows an open start or end boundary", () => {
    expect(buildAdminAuditLogDateBounds("2026-12-01", "")).toEqual({
      fromInclusive: new Date(2026, 11, 1, 0, 0, 0, 0).toISOString(),
      toExclusive: null,
    });
    expect(buildAdminAuditLogDateBounds("", "2026-12-08")).toEqual({
      fromInclusive: null,
      toExclusive: new Date(2026, 11, 9, 0, 0, 0, 0).toISOString(),
    });
    expect(buildAdminAuditLogDateBounds("", "")).toEqual({
      fromInclusive: null,
      toExclusive: null,
    });
  });

  it.each(["2026-02-29", "2026-13-01", "08-12-2026"])("rejects invalid calendar date %s", (value) => {
    expect(() => buildAdminAuditLogDateBounds(value, "")).toThrow(RangeError);
  });

  it("rejects a start date after the end date before any query runs", () => {
    expect(() => buildAdminAuditLogDateBounds("2026-12-09", "2026-12-08"))
      .toThrow("تاريخ البداية لا يمكن أن يأتي بعد تاريخ النهاية.");
  });

});
