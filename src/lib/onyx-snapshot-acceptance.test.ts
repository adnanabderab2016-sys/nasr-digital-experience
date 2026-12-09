import { describe, expect, it } from "vitest";
import {
  getOnyxSnapshotApplicationBlockedMessage,
  isOnyxSnapshotApplicationEnabled,
  isOnyxSnapshotReadyForApplication,
} from "./onyx-snapshot-acceptance";

describe("Onyx staged snapshot application readiness", () => {
  it("allows completed ProductUnits snapshots with a persisted snapshot id", () => {
    expect(isOnyxSnapshotReadyForApplication("product_units", "completed", "snapshot-1")).toBe(true);
  });

  it("allows ProductUnits warning snapshots for the server review/apply workflow", () => {
    expect(isOnyxSnapshotReadyForApplication("product_units", "completed_with_warnings", "snapshot-1")).toBe(true);
  });

  it("keeps StockBalances warning snapshots out of the reconciliation path", () => {
    expect(isOnyxSnapshotReadyForApplication("inventory", "completed_with_warnings", "snapshot-1")).toBe(false);
  });

  it("rejects a completion status without a persisted snapshot id", () => {
    expect(isOnyxSnapshotReadyForApplication("product_units", "completed_with_warnings", null)).toBe(false);
  });
});

describe("Onyx snapshot application gates", () => {
  it("enables product and supplier snapshot application only after the matching server migrations are deployed", () => {
    expect(isOnyxSnapshotApplicationEnabled("products")).toBe(true);
    expect(isOnyxSnapshotApplicationEnabled("customers")).toBe(true);
    expect(isOnyxSnapshotApplicationEnabled("suppliers")).toBe(true);
    expect(isOnyxSnapshotApplicationEnabled("product_units")).toBe(true);
    expect(getOnyxSnapshotApplicationBlockedMessage("products")).toBeNull();
    expect(getOnyxSnapshotApplicationBlockedMessage("suppliers")).toBeNull();
    expect(getOnyxSnapshotApplicationBlockedMessage("customers")).toBeNull();
  });

  it("keeps inventory approval in its separate reconciliation workflow", () => {
    expect(isOnyxSnapshotApplicationEnabled("inventory")).toBe(true);
    expect(getOnyxSnapshotApplicationBlockedMessage("inventory")).toBeNull();
  });
});
