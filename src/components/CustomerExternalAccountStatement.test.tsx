// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, describe, expect, it, vi } from "vitest";
import { CustomerExternalAccountStatement, CustomerExternalFinanceEntries } from "./CustomerExternalAccountStatement";
import type { CustomerExternalStatement } from "@/lib/customer-external-statement";

afterEach(cleanup);

const statement: CustomerExternalStatement = {
  source_mode: "ONYX",
  source_as_of: new Date(Date.now() - 5 * 60_000).toISOString(),
  details_limit_per_currency: 500,
  currencies: [
    {
      currency_code: "YER",
      source_as_of: new Date(Date.now() - 4 * 60_000).toISOString(),
      entry_count: 1,
      total_debit: "1500.0000",
      total_credit: "500.0000",
      closing_balance: "1000.0000",
      details_partial: false,
      entries: [{
        entry_reference: "JV-001",
        entry_date: "2026-11-27",
        due_date: null,
        entry_type: "invoice",
        debit_amount: "1500.0000",
        credit_amount: "0",
        running_balance: "1500.0000",
        source_document_number: "INV-001",
        description: "فاتورة مبيعات",
      }],
    },
    {
      currency_code: "USD",
      source_as_of: new Date(Date.now() - 4 * 60_000).toISOString(),
      entry_count: 1,
      total_debit: "25.0000",
      total_credit: "0",
      closing_balance: "25.0000",
      details_partial: false,
      entries: [{
        entry_reference: "JV-USD-001",
        entry_date: "2026-11-27",
        due_date: null,
        entry_type: "opening_balance",
        debit_amount: "25.0000",
        credit_amount: "0",
        running_balance: "25.0000",
        source_document_number: null,
        description: "رصيد افتتاحي",
      }],
    },
  ],
};

describe("customer external account statement workspace", () => {
  it("renders approved ERP rows in separate currency ledgers without app-ledger labels", () => {
    render(<CustomerExternalAccountStatement statement={statement} />);
    expect(screen.getByRole("heading", { name: /كشف الحساب الخارجي — Onyx Pro/ })).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: "كشف YER" })).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: "كشف USD" })).toBeInTheDocument();
    expect(screen.getByText("JV-001")).toBeInTheDocument();
    expect(screen.getByText("JV-USD-001")).toBeInTheDocument();
    expect(screen.getByText("INV-001")).toBeInTheDocument();
    expect(screen.queryByText(/دفتر متجر الأغبري الكامل/)).not.toBeInTheDocument();
    expect(screen.getAllByText(/الرصيد الختامي/)).toHaveLength(2);
    const reviewLinks = screen.getAllByRole("link", { name: /طلب مراجعة الحركة/ });
    expect(reviewLinks).toHaveLength(2);
    expect(reviewLinks[0]).toHaveClass("no-print");
    expect(reviewLinks[1]).toHaveClass("no-print");
    expect(document.querySelector(".customer-external-account-statement")).toBeInTheDocument();
    const yerReview = new URL(reviewLinks[0].getAttribute("href") ?? "", "http://localhost");
    expect(yerReview.pathname).toBe("/service-cases");
    expect(yerReview.searchParams.get("request")).toBe("document_review");
    expect(yerReview.searchParams.get("document")).toBe("INV-001");
    expect(yerReview.searchParams.get("reference")).toBe("JV-001");
    expect(yerReview.searchParams.get("currency")).toBe("YER");
    expect(yerReview.searchParams.get("type")).toBe("invoice");
    expect(yerReview.searchParams.get("source_mode")).toBe("ONYX");
    expect(yerReview.searchParams.get("source_as_of")).toBe(statement.source_as_of);
    const usdReview = new URL(reviewLinks[1].getAttribute("href") ?? "", "http://localhost");
    expect(usdReview.searchParams.get("document")).toBe("JV-USD-001");
    expect(usdReview.searchParams.get("currency")).toBe("USD");
    expect(usdReview.searchParams.get("type")).toBe("opening_balance");
  });

  it("downloads separate YER and USD files without mixing their ledger rows", async () => {
    const originalCreate = Object.getOwnPropertyDescriptor(URL, "createObjectURL");
    const originalRevoke = Object.getOwnPropertyDescriptor(URL, "revokeObjectURL");
    const blobs: Blob[] = [];
    const createObjectURL = vi.fn((blob: Blob) => {
      blobs.push(blob);
      return "blob:external-statement-" + blobs.length;
    });
    const revokeObjectURL = vi.fn();
    Object.defineProperty(URL, "createObjectURL", { configurable: true, value: createObjectURL });
    Object.defineProperty(URL, "revokeObjectURL", { configurable: true, value: revokeObjectURL });

    const readBlob = (blob: Blob) => new Promise<string>((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(String(reader.result ?? ""));
      reader.onerror = () => reject(reader.error);
      reader.readAsText(blob, "utf-8");
    });

    try {
      const { container } = render(<CustomerExternalAccountStatement statement={statement} />);
      fireEvent.click(screen.getByRole("button", { name: "تصدير كشف YER CSV" }));
      await waitFor(() => expect(blobs).toHaveLength(1));
      const yerCsv = await readBlob(blobs[0]);
      expect(yerCsv).toContain('"YER"');
      expect(yerCsv).toContain('"JV-001"');
      expect(yerCsv).not.toContain('"USD"');
      expect(yerCsv).not.toContain('"JV-USD-001"');

      fireEvent.click(screen.getByRole("button", { name: "تصدير كشف USD CSV" }));
      await waitFor(() => expect(blobs).toHaveLength(2));
      const usdCsv = await readBlob(blobs[1]);
      expect(usdCsv).toContain('"USD"');
      expect(usdCsv).toContain('"JV-USD-001"');
      expect(usdCsv).not.toContain('"YER"');
      expect(usdCsv).not.toContain('"JV-001"');

      expect(createObjectURL).toHaveBeenCalledTimes(2);
      expect(container.querySelectorAll("button[aria-label^='تصدير كشف']")).toHaveLength(2);
      expect(document.querySelector("a[download*='yer']") ?? document.querySelector("a[download*='usd']")).toBeNull();
    } finally {
      if (originalCreate) Object.defineProperty(URL, "createObjectURL", originalCreate);
      else Reflect.deleteProperty(URL, "createObjectURL");
      if (originalRevoke) Object.defineProperty(URL, "revokeObjectURL", originalRevoke);
      else Reflect.deleteProperty(URL, "revokeObjectURL");
    }
  });

  it("labels source snapshot times as UTC without claiming they are sync-completion times", () => {
    const { container } = render(<CustomerExternalAccountStatement statement={statement} />);
    expect(container).toHaveTextContent("تاريخ لقطة المصدر (UTC):");
    expect(container).toHaveTextContent("وقت لقطة بيانات العملة (UTC):");
    const displayedTimes = Array.from(container.querySelectorAll("time")).map((element) => element.getAttribute("dateTime"));
    expect(displayedTimes).toEqual([
      statement.source_as_of,
      statement.currencies[0].source_as_of,
      statement.currencies[1].source_as_of,
    ]);
  });

  it("labels capped details while preserving server totals and closing balance", () => {
    const partial: CustomerExternalStatement = {
      ...statement,
      currencies: [{
        ...statement.currencies[0],
        entry_count: 501,
        details_partial: true,
        entries: Array.from({ length: 500 }, (_, index) => ({
          ...statement.currencies[0].entries[0],
          entry_reference: "JV-" + String(index + 1).padStart(3, "0"),
        })),
      }],
    };
    render(<CustomerExternalAccountStatement statement={partial} />);
    expect(screen.getByRole("status")).toHaveTextContent("أحدث 500 حركة فقط");
    expect(screen.getByRole("button", { name: "تصدير كشف YER CSV" })).toBeEnabled();
    expect(screen.getByText("JV-500")).toBeInTheDocument();
    expect(screen.getByText(/١٬٠٠٠|1,000|1000/)).toBeInTheDocument();
  });
});


const externalRowsStatement: CustomerExternalStatement = {
  ...statement,
  currencies: [{
    ...statement.currencies[0],
    entry_count: 3,
    total_debit: "1600.0000",
    total_credit: "550.0000",
    closing_balance: "1050.0000",
    entries: [
      statement.currencies[0].entries[0],
      {
        entry_reference: "RC-001",
        entry_date: "2026-11-28",
        due_date: null,
        entry_type: "payment",
        debit_amount: "0",
        credit_amount: "500.0000",
        running_balance: "1000.0000",
        source_document_number: "RCT-001",
        description: "سند قبض خارجي",
      },
      {
        entry_reference: "CM-001",
        entry_date: "2026-11-28",
        due_date: "2026-11-28",
        entry_type: "credit_note",
        debit_amount: "100.0000",
        credit_amount: "50.0000",
        running_balance: "1050.0000",
        source_document_number: "CN-001",
        description: "إشعار دائن خارجي",
      },
    ],
  }],
};

describe("source-bound ERP customer invoice and payment views", () => {
  it("shows only invoice and credit-note movements in the invoice workspace", () => {
    render(<CustomerExternalFinanceEntries statement={externalRowsStatement} view="invoices" />);
    expect(screen.getByRole("heading", { name: /مستندات وفواتير الحساب — Onyx Pro/ })).toBeInTheDocument();
    expect(screen.getByText("INV-001")).toBeInTheDocument();
    expect(screen.getByText("CN-001")).toBeInTheDocument();
    expect(screen.queryByText("RCT-001")).not.toBeInTheDocument();
    expect(screen.getByText("فاتورة")).toBeInTheDocument();
    expect(screen.getByText("إشعار دائن")).toBeInTheDocument();
    expect(screen.getByText(/ليست ملفات PDF الأصلية/)).toBeInTheDocument();
    const review = screen.getByRole("link", { name: "طلب مراجعة المستند CN-001" });
    const url = new URL(review.getAttribute("href") ?? "", "http://localhost");
    expect(url.pathname).toBe("/service-cases");
    expect(url.searchParams.get("document")).toBe("CN-001");
    expect(url.searchParams.get("currency")).toBe("YER");
    expect(url.searchParams.get("source_mode")).toBe("ONYX");
    expect(url.searchParams.get("source_as_of")).toBe(statement.source_as_of);
  });

  it("shows only payment movements in the payment workspace without fabricating receipt PDFs", () => {
    render(<CustomerExternalFinanceEntries statement={externalRowsStatement} view="payments" />);
    expect(screen.getByRole("heading", { name: /حركات السداد — Onyx Pro/ })).toBeInTheDocument();
    expect(screen.getByText("RCT-001")).toBeInTheDocument();
    expect(screen.queryByText("INV-001")).not.toBeInTheDocument();
    expect(screen.queryByText("CN-001")).not.toBeInTheDocument();
    expect(screen.getByText("سند قبض خارجي")).toBeInTheDocument();
    expect(screen.getByText(/لا ينشئ هذا العرض مستندًا بديلًا/)).toBeInTheDocument();
  });

  it("does not claim invoices are absent when the 500-row detail window is partial", () => {
    const partialPaymentOnly: CustomerExternalStatement = {
      ...externalRowsStatement,
      currencies: [{
        ...externalRowsStatement.currencies[0],
        entry_count: 750,
        details_partial: true,
        entries: [externalRowsStatement.currencies[0].entries[1]],
      }],
    };
    render(<CustomerExternalFinanceEntries statement={partialPaymentOnly} view="invoices" />);
    expect(screen.getByRole("status")).toHaveTextContent("لم تظهر فواتير أو إشعارات");
    expect(screen.getByRole("status")).toHaveTextContent("قد توجد حركات أقدم خارج نطاق التفاصيل الحالية");
    expect(screen.queryByText(/لا توجد فواتير أو إشعارات من هذا النوع/)).not.toBeInTheDocument();
  });

  it("reports no matching movements only when the detail window is complete", () => {
    const completePaymentOnly: CustomerExternalStatement = {
      ...externalRowsStatement,
      currencies: [{
        ...externalRowsStatement.currencies[0],
        details_partial: false,
        entries: [externalRowsStatement.currencies[0].entries[1]],
      }],
    };
    render(<CustomerExternalFinanceEntries statement={completePaymentOnly} view="invoices" />);
    expect(screen.getByRole("status")).toHaveTextContent("لا توجد فواتير أو إشعارات من هذا النوع في لقطة ERP الحالية");
  });
});
