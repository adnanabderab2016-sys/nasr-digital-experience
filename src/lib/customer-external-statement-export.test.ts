import { describe, expect, it } from "vitest";
import { buildCustomerExternalStatementCurrencyCsv } from "./customer-external-statement-export";
import type { CustomerExternalStatement } from "@/lib/customer-external-statement";

const statement: CustomerExternalStatement = {
  source_mode: "ONYX",
  source_as_of: "2026-12-09T08:00:00.000Z",
  details_limit_per_currency: 500,
  currencies: [
    {
      currency_code: "YER",
      source_as_of: "2026-12-09T07:59:00.000Z",
      entry_count: 2,
      total_debit: "1500.0000",
      total_credit: "500.0000",
      closing_balance: "1000.0000",
      details_partial: false,
      entries: [
        {
          entry_reference: "JV-001",
          entry_date: "2026-12-08",
          due_date: "2026-12-20",
          entry_type: "invoice",
          debit_amount: "1500.0000",
          credit_amount: "0",
          running_balance: "1500.0000",
          source_document_number: "INV-001",
          description: "فاتورة مبيعات",
        },
        {
          entry_reference: "RC-001",
          entry_date: "2026-12-09",
          due_date: null,
          entry_type: "payment",
          debit_amount: "0",
          credit_amount: "500.0000",
          running_balance: "1000.0000",
          source_document_number: "RC-001",
          description: "سداد جزئي",
        },
      ],
    },
    {
      currency_code: "USD",
      source_as_of: "2026-12-09T07:58:00.000Z",
      entry_count: 1,
      total_debit: "20.0000",
      total_credit: "0",
      closing_balance: "20.0000",
      details_partial: false,
      entries: [{
        entry_reference: "USD-001",
        entry_date: "2026-12-08",
        due_date: null,
        entry_type: "invoice",
        debit_amount: "20.0000",
        credit_amount: "0",
        running_balance: "20.0000",
        source_document_number: "USD-INV-001",
        description: "فاتورة بالدولار",
      }],
    },
  ],
};

describe("buildCustomerExternalStatementCurrencyCsv", () => {
  it("exports only the selected currency with its own totals and verified source snapshot", () => {
    const csv = buildCustomerExternalStatementCurrencyCsv(statement, "YER");
    expect(csv.startsWith("\uFEFF\"نوع الصف\"")).toBe(true);
    expect(csv).toContain('"Onyx Pro"');
    expect(csv).toContain('"2026-12-09T08:00:00.000Z"');
    expect(csv).toContain('"2026-12-09T07:59:00.000Z"');
    expect(csv).toContain('"YER"');
    expect(csv).toContain('"1500.0000"');
    expect(csv).toContain('"1000.0000"');
    expect(csv).toContain('"INV-001"');
    expect(csv).toContain('"فاتورة مبيعات"');
    expect(csv).not.toContain('"USD"');
    expect(csv).not.toContain('"USD-001"');
    expect(csv).not.toMatch(/customer_id|organization_id|profile_id|supplier_id/);
    expect(csv).toContain("\r\n");
  });

  it("discloses the 500-row partial detail boundary while retaining full currency totals", () => {
    const partialCurrency = {
      ...statement.currencies[0],
      entry_count: 700,
      details_partial: true,
      entries: Array.from({ length: 500 }, (_, index) => ({
        ...statement.currencies[0].entries[0],
        entry_reference: "ENTRY-" + String(index + 1).padStart(3, "0"),
      })),
    };
    const partial = { ...statement, currencies: [partialCurrency] };
    const csv = buildCustomerExternalStatementCurrencyCsv(partial, "YER");
    expect(csv).toContain('"أحدث 500 حركة فقط؛ الإجماليات والرصيد الختامي من كامل نطاق العملة"');
    expect(csv).toContain('"700"');
    expect(csv).toContain('"500"');
    expect(csv).toContain('"1500.0000"');
  });

  it("neutralizes spreadsheet formulas in references, documents and descriptions", () => {
    const risky: CustomerExternalStatement = {
      ...statement,
      currencies: [{
        ...statement.currencies[0],
        entries: [{
          ...statement.currencies[0].entries[0],
          entry_reference: "  =HYPERLINK(\"https://example.invalid\")",
          source_document_number: "\uFEFF+SUM(1,1)",
          description: "\u200B@malicious",
        }],
        entry_count: 1,
        total_debit: "1500.0000",
        total_credit: "0",
        closing_balance: "1500.0000",
      }],
    };
    const csv = buildCustomerExternalStatementCurrencyCsv(risky, "YER");
    expect(csv).toContain(`"'  =HYPERLINK(""https://example.invalid"")"`);
    expect(csv).toContain(`"'﻿+SUM(1,1)"`);
    expect(csv).toContain(`"'​@malicious"`);
  });

  it("rejects an unknown or structurally inconsistent currency and keeps empty statements truthful", () => {
    expect(() => buildCustomerExternalStatementCurrencyCsv(statement, "EUR")).toThrow(/لم يتم العثور/);
    expect(() => buildCustomerExternalStatementCurrencyCsv(statement, "yer")).toThrow(/رمز العملة/);
    const malformed = {
      ...statement,
      currencies: [{ ...statement.currencies[0], details_partial: true }],
    } as CustomerExternalStatement;
    expect(() => buildCustomerExternalStatementCurrencyCsv(malformed, "YER")).toThrow(/حدود لقطة/);

    const empty: CustomerExternalStatement = {
      ...statement,
      currencies: [{
        ...statement.currencies[0],
        entry_count: 0,
        total_debit: "0",
        total_credit: "0",
        closing_balance: "0",
        details_partial: false,
        entries: [],
      }],
    };
    const csv = buildCustomerExternalStatementCurrencyCsv(empty, "YER");
    expect(csv).toContain('"ملخص العملة"');
    expect(csv.split("\r\n")).toHaveLength(3);
  });
});
