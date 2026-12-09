const DAY = /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/;

function validUtcDay(value: string): boolean {
  if (!DAY.test(value)) return false;
  const millis = Date.parse(value + "T00:00:00.000Z");
  return Number.isFinite(millis) && new Date(millis).toISOString().slice(0, 10) === value;
}

/**
 * Parse a strict ISO-8601 instant into PostgreSQL-compatible epoch microseconds.
 * Date.parse keeps milliseconds only, so the remaining three fractional digits
 * are added back without floating-point arithmetic.
 */
export function timestampMicroseconds(value: unknown): bigint | null {
  if (typeof value !== "string") return null;
  const match = /^([0-9]{4}-[0-9]{2}-[0-9]{2})T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.([0-9]{1,6}))?(Z|([+-])((?:0[0-9]|1[0-3]|14)):([0-5][0-9]))$/.exec(value);
  if (!match || !validUtcDay(match[1])) return null;

  if (match[3] !== "Z") {
    const offsetHours = Number(match[5]);
    const offsetMinutes = Number(match[6]);
    if (offsetHours > 14 || (offsetHours === 14 && offsetMinutes !== 0)) return null;
  }

  const epochMilliseconds = Date.parse(value);
  if (!Number.isFinite(epochMilliseconds)) return null;
  const fractionMicros = (match[2] ?? "").padEnd(6, "0");
  const millisecondMicros = BigInt(fractionMicros.slice(0, 3) || "0") * 1000n;
  return BigInt(epochMilliseconds) * 1000n + BigInt(fractionMicros || "0") - millisecondMicros;
}
