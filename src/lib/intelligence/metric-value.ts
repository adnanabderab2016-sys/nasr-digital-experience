/**
 * Validate a metric value without converting decimal strings to binary floating point.
 * Numeric strings are preserved verbatim so database precision is not lost.
 */
export function isValidMetricValue(value: unknown): value is number | string {
  if (typeof value === "number") return Number.isFinite(value);
  if (typeof value !== "string") return false;
  const normalized = value.trim();
  return normalized.length > 0 &&
    /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?$/.test(normalized);
}
