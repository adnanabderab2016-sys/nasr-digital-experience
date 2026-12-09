export type OnyxStagedSnapshotKind = "products" | "customers" | "suppliers" | "inventory" | "product_units";

/**
 * ProductUnits snapshots may contain review-only metadata warnings; the
 * server-side application RPC accepts completed_with_warnings. StockBalances
 * keeps its stricter completion gate until its reconciliation contract says otherwise.
 */
export function isOnyxSnapshotReadyForApplication(
  kind: OnyxStagedSnapshotKind,
  status: string,
  snapshotId: string | null | undefined,
): boolean {
  if (!snapshotId) return false;
  if (status === "completed") return true;
  return kind === "product_units" && status === "completed_with_warnings";
}

// The canonical Nasr1 production database now has the tenant-scoped product
// upsert and supplier snapshot/profile migrations applied and verified on
// PostgreSQL 17.11. These gates are enabled only after the server contract exists.
export const PRODUCT_SNAPSHOT_APPLICATION_ENABLED = true;
export const SUPPLIER_SNAPSHOT_APPLICATION_ENABLED = true;

export function isOnyxSnapshotApplicationEnabled(
  kind: OnyxStagedSnapshotKind,
): boolean {
  if (kind === "products") return PRODUCT_SNAPSHOT_APPLICATION_ENABLED;
  if (kind === "suppliers") return SUPPLIER_SNAPSHOT_APPLICATION_ENABLED;
  return true;
}

export function getOnyxSnapshotApplicationBlockedMessage(
  kind: OnyxStagedSnapshotKind,
): string | null {
  if (kind === "products" && !PRODUCT_SNAPSHOT_APPLICATION_ENABLED) {
    return "تطبيق لقطة الأصناف متوقف حتى يتوفر مسار اعتماد خادمي آمن.";
  }
  if (kind === "suppliers" && !SUPPLIER_SNAPSHOT_APPLICATION_ENABLED) {
    return "تطبيق لقطة الموردين متوقف حتى يتوفر ملف الموردين وقيد الاعتماد في قاعدة البيانات.";
  }
  return null;
}


export const PRODUCT_SNAPSHOT_APPLICATION_BLOCKED_MESSAGE =
  "اعتماد لقطة الأصناف متوقف؛ تحقق من صلاحية المدير واتصال قاعدة البيانات ثم أعد المحاولة.";
