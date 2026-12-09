export type AdminAuditLogTimestampRow = Readonly<{
  created_at: string;
}>;

function localDayStart(value: string): number | null | undefined {
  if (!value) return null;
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
  if (!match) return undefined;

  const year = Number(match[1]);
  const month = Number(match[2]);
  const day = Number(match[3]);
  const date = new Date(year, month - 1, day);

  if (
    date.getFullYear() !== year ||
    date.getMonth() !== month - 1 ||
    date.getDate() !== day
  ) {
    return undefined;
  }

  return date.getTime();
}

/**
 * Filters only the rows supplied by the caller. Date values are interpreted as
 * local calendar days; the end date is inclusive, including across DST changes.
 */
export function filterAdminAuditLogByLocalDateRange<T extends AdminAuditLogTimestampRow>(
  rows: readonly T[],
  fromDate: string,
  toDate: string,
): T[] {
  if (!fromDate && !toDate) return [...rows];

  const start = localDayStart(fromDate);
  const endStart = localDayStart(toDate);

  if (start === undefined || endStart === undefined) return [];
  if (start !== null && endStart !== null && start > endStart) return [];

  let endExclusive: number | null = null;
  if (endStart !== null) {
    const end = new Date(endStart);
    end.setDate(end.getDate() + 1);
    endExclusive = end.getTime();
  }

  return rows.filter((row) => {
    const timestamp = Date.parse(row.created_at);
    if (!Number.isFinite(timestamp)) return false;
    if (start !== null && timestamp < start) return false;
    if (endExclusive !== null && timestamp >= endExclusive) return false;
    return true;
  });
}


export interface AdminAuditLogDateBounds {
  fromInclusive: string | null;
  toExclusive: string | null;
}

/**
 * Builds local-calendar timestamp bounds for a server query. The end date is
 * exclusive at the following local midnight so the selected final day is whole.
 */
export function buildAdminAuditLogDateBounds(
  fromDate: string,
  toDate: string,
): AdminAuditLogDateBounds {
  const start = localDayStart(fromDate);
  const endStart = localDayStart(toDate);
  if (start === undefined || endStart === undefined) {
    throw new RangeError("تاريخ البداية أو النهاية غير صالح.");
  }
  if (start !== null && endStart !== null && start > endStart) {
    throw new RangeError("تاريخ البداية لا يمكن أن يأتي بعد تاريخ النهاية.");
  }

  let toExclusive: string | null = null;
  if (endStart !== null) {
    const end = new Date(endStart);
    end.setDate(end.getDate() + 1);
    toExclusive = end.toISOString();
  }

  return {
    fromInclusive: start === null ? null : new Date(start).toISOString(),
    toExclusive,
  };
}


const MAX_AUDIT_SEARCH_LENGTH = 100;

function uuidFromHex(value: string): string {
  return `${value.slice(0, 8)}-${value.slice(8, 12)}-${value.slice(12, 16)}-${value.slice(16, 20)}-${value.slice(20, 32)}`;
}

function uuidPrefixRange(value: string): { lower: string; upper: string | null } | null {
  if (!/^[0-9a-f-]+$/i.test(value)) return null;
  const prefix = value.replace(/-/g, "").toLowerCase();
  if (prefix.length < 8 || prefix.length >= 32) return null;

  const lower = uuidFromHex(prefix.padEnd(32, "0"));
  const nextPrefix = (BigInt(`0x${prefix}`) + 1n).toString(16).padStart(prefix.length, "0");
  const upper = nextPrefix.length > prefix.length
    ? null
    : uuidFromHex(nextPrefix.padEnd(32, "0"));
  return { lower, upper };
}

/**
 * Build a tenant-scoped audit search over actions, entities and UUID identifiers.
 * UUID prefixes use typed UUID ranges instead of casting UUID columns to text,
 * preserving B-tree index eligibility. User-supplied PostgREST operators,
 * separators and wildcards are stripped before constructing the OR expression.
 */
export function buildAdminAuditLogSearchFilter(value: string): string | null {
  if (typeof value !== "string") throw new Error("قيمة البحث في سجل التدقيق غير صالحة.");
  const normalized = value.normalize("NFKC").trim();
  if (normalized.length > MAX_AUDIT_SEARCH_LENGTH) {
    throw new Error("عبارة البحث طويلة جدًا؛ الحد الأقصى 100 حرف.");
  }
  const safe = normalized
    .replace(/[^\p{L}\p{N}\s_.-]/gu, " ")
    .replace(/\s+/gu, " ")
    .trim();
  if (!safe) return null;

  const uuidPrefix = uuidPrefixRange(safe);
  const compactUuid = safe.replace(/-/g, "").toLowerCase();
  const fullUuid = /^[0-9a-f]{32}$/.test(compactUuid) &&
    (/^[0-9a-f]{32}$/i.test(safe) ||
      /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(safe));
  const filters = [
    "action.ilike.*" + safe.replace(/_/gu, "\\_") + "*",
    "entity_type.ilike.*" + safe.replace(/_/gu, "\\_") + "*",
  ];
  if (uuidPrefix) {
    for (const column of ["id", "actor_id", "entity_id"]) {
      const bounds = [`${column}.gte.${uuidPrefix.lower}`];
      if (uuidPrefix.upper) bounds.push(`${column}.lt.${uuidPrefix.upper}`);
      filters.unshift("and(" + bounds.join(",") + ")");
    }
  } else if (fullUuid) {
    // Full UUIDs, with or without hyphens, are matched exactly on UUID columns.
    const canonicalUuid = uuidFromHex(compactUuid);
    filters.unshift(
      "id.eq." + canonicalUuid,
      "actor_id.eq." + canonicalUuid,
      "entity_id.eq." + canonicalUuid,
    );
  }
  return filters.join(",");
}
