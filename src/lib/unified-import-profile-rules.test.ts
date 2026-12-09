import { describe, expect, it } from "vitest";
import { applyImportProfileRules, validateCsvRow } from "@/lib/unified-import";

function validRow(value: string) {
  return {
    row_number: 2,
    data: { quantity: value },
    status: "valid" as const,
    errors: [],
  };
}

describe("localized numeric import rules", () => {
  it("normalizes explicitly grouped English and Arabic numeric values without changing their magnitude", () => {
    const cases: Array<[string, string]> = [
      ["1,234.50", "1234.50"],
      ["١٬٢٣٤٫٥٠", "1234.50"],
      ["۱۲۳۴٫۵۰", "1234.50"],
      ["−١٢٫٥", "-12.5"],
      ["1234.50", "1234.50"],
    ];

    for (const [source, expected] of cases) {
      const result = applyImportProfileRules(validRow(source), [
        { field: "quantity", operation: "to_number" },
      ]);
      expect(result.data.quantity).toBe(expected);
      expect(result.status).toBe("valid");
      expect(result.errors).toEqual([]);
    }
  });

  it("rejects ambiguous comma-only values instead of deleting separators", () => {
    for (const source of ["1,5", "1,234", "١,٥", "1.234,50", "9".repeat(400)]) {
      const result = applyImportProfileRules(validRow(source), [
        { field: "quantity", operation: "to_number" },
      ]);
      expect(result.data.quantity).toBe(source);
      expect(result.status).toBe("rejected");
      expect(result.errors.join(" ")).toContain("فواصل الآلاف");
    }
  });

  it("uses the same locale-safe number parser for numeric, integer, min, and max rules", () => {
    const accepted = applyImportProfileRules(validRow("١٬٢٣٤٫٥٠"), [], [
      { field: "quantity", rule: "numeric" },
      { field: "quantity", rule: "min", value: 1000 },
      { field: "quantity", rule: "max", value: 1300 },
    ]);
    expect(accepted.status).toBe("valid");

    const rejected = applyImportProfileRules(validRow("١٬٢٣٤٫٥٠"), [], [
      { field: "quantity", rule: "integer" },
    ]);
    expect(rejected.status).toBe("rejected");
    expect(rejected.data.quantity).toBe("١٬٢٣٤٫٥٠");

    const ambiguous = applyImportProfileRules(validRow("1,5"), [], [
      { field: "quantity", rule: "numeric" },
    ]);
    expect(ambiguous.status).toBe("rejected");
  });

  it("validates imported quantity fields with Arabic digits and explicit grouping while preserving source text", () => {
    const arabic = validateCsvRow(
      ["000125", "١٬٢٣٤٫٥٠"],
      ["item_code", "quantity"],
      7,
      "item_code",
    );
    expect(arabic.status).toBe("valid");
    expect(arabic.data).toMatchObject({ item_code: "000125", quantity: "١٬٢٣٤٫٥٠" });

    const englishGrouped = validateCsvRow(
      ["000126", "1,234.50"],
      ["item_code", "quantity"],
      8,
      "item_code",
    );
    expect(englishGrouped.status).toBe("valid");

    const ambiguous = validateCsvRow(
      ["000127", "1,5"],
      ["item_code", "quantity"],
      9,
      "item_code",
    );
    expect(ambiguous.status).toBe("rejected");
  });
});
