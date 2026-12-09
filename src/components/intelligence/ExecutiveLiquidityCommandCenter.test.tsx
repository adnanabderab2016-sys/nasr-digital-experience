// @vitest-environment jsdom
import "@testing-library/jest-dom/vitest";
import { cleanup, render, screen, waitFor, within } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { CashReconciliationWorkspace } from "@/lib/finance-cash-account-reconciliation";
import type { ExecutiveLiquiditySnapshot } from "@/lib/intelligence/executive-liquidity-client";

const mocks = vi.hoisted(() => ({
  fetchExecutiveLiquidity: vi.fn(),
  fetchCashReconciliation: vi.fn(),
  fetchCustomerAging: vi.fn(),
}));

vi.mock("@/lib/auth", () => ({
  useAuth: () => ({ user: { profileId: "admin-profile", roles: ["admin"] } }),
}));
vi.mock("@/lib/intelligence/decision-outcome-client", () => ({
  createDecisionOutcomeProposal: vi.fn(),
}));
vi.mock("@/lib/intelligence/customer-receivable-aging-client", () => ({
  fetchExecutiveCustomerReceivableAging: mocks.fetchCustomerAging,
}));
vi.mock("@/lib/intelligence/executive-liquidity-client", () => ({
  fetchExecutiveLiquidityWorkspace: mocks.fetchExecutiveLiquidity,
}));
vi.mock("@/lib/finance-cash-account-reconciliation", () => ({
  fetchCashReconciliationWorkspace: mocks.fetchCashReconciliation,
}));

import { ExecutiveLiquidityCommandCenter } from "./ExecutiveLiquidityCommandCenter";

const asOf = "2026-11-17T01:00:00.000Z";
const ids = {
  cashMapping: "00000000-0000-4000-8000-000000000001",
  cashAccount: "00000000-0000-4000-8000-000000000011",
  bankMapping: "00000000-0000-4000-8000-000000000002",
  bankAccount: "00000000-0000-4000-8000-000000000012",
  openingEvidence: "OPENING-EVIDENCE-UI-001",
  bankEvidence: "BANK-EVIDENCE-UI-001",
  proposal: "00000000-0000-4000-8000-000000000003",
  statement: "00000000-0000-4000-8000-000000000004",
  submitter: "00000000-0000-4000-8000-000000000005",
  reviewer: "00000000-0000-4000-8000-000000000006",
};

function liquiditySnapshot(): ExecutiveLiquiditySnapshot {
  return {
    status: "OK",
    effectiveRole: "admin",
    asOf,
    period: { from: "2026-11-01", to: "2026-11-17" },
    cashCounts: [],
    cashAccounts: [
      {
        accountId: ids.cashAccount,
        accountCode: "CASH-01",
        accountName: "Main cash account",
        displayName: "Main cash",
        settlementKind: "cash",
        currency: "YER",
        balance: null,
        balanceStatus: "UNAVAILABLE",
        sourceName: "Supplier settlement mapping",
      },
      {
        accountId: ids.bankAccount,
        accountCode: "BANK-01",
        accountName: "Main bank account",
        displayName: "Main bank",
        settlementKind: "bank",
        currency: "YER",
        balance: null,
        balanceStatus: "UNAVAILABLE",
        sourceName: "Supplier settlement mapping",
      },
    ],
    cashMovements: [],
    supplierPayables: [],
    receivables: [],
    cashMovementCoverage: {
      status: "VERIFIED",
      completeness: "COMPLETE",
      unclassifiedPostedCashJournalLines: 0,
      unlinkedCashExpenses: 0,
      unlinkedCustomerPayments: 0,
      formulaId: "cash.source-linked-movements",
      formulaVersion: "1.0.0",
      calculatedAt: asOf,
      warnings: [],
    },
    warnings: [],
  };
}

function reconciliationWorkspace(): CashReconciliationWorkspace {
  return {
    asOf,
    role: "admin",
    accounts: [
      {
        id: ids.cashMapping,
        accountId: ids.cashAccount,
        accountCode: "CASH-01",
        accountName: "Main cash account",
        displayName: "Main cash",
        settlementKind: "cash",
        currency: "YER",
        isActive: true,
      },
      {
        id: ids.bankMapping,
        accountId: ids.bankAccount,
        accountCode: "BANK-01",
        accountName: "Main bank account",
        displayName: "Main bank",
        settlementKind: "bank",
        currency: "YER",
        isActive: true,
      },
    ],
    evidence: [
      {
        id: ids.openingEvidence,
        mappingId: ids.cashMapping,
        evidenceKind: "opening_balance",
        fileName: "opening.pdf",
        mimeType: "application/pdf",
        byteSize: 1024,
        contentSha256: "a".repeat(64),
        storagePath: ids.cashMapping + "/" + ids.openingEvidence + ".pdf",
        createdAt: "2026-11-17T00:10:00.000Z",
        uploadedBy: ids.submitter,
      },
      {
        id: ids.bankEvidence,
        mappingId: ids.bankMapping,
        evidenceKind: "bank_statement",
        fileName: "bank.pdf",
        mimeType: "application/pdf",
        byteSize: 1024,
        contentSha256: "b".repeat(64),
        storagePath: ids.bankMapping + "/" + ids.bankEvidence + ".pdf",
        createdAt: "2026-11-17T00:10:00.000Z",
        uploadedBy: ids.submitter,
      },
    ],
    openingBalances: [
      {
        id: ids.proposal,
        mappingId: ids.cashMapping,
        evidenceId: ids.openingEvidence,
        asOfDate: "2026-11-16",
        openingBalance: "125000.00",
        currency: "YER",
        submittedBy: ids.submitter,
        submittedAt: "2026-11-17T00:20:00.000Z",
        reviewDecision: "approved",
        reviewReason: "مستند افتتاحي مطابق لدفتر الأستاذ",
        reviewedBy: ids.reviewer,
        reviewedAt: "2026-11-17T00:30:00.000Z",
        postedGlBalance: "125000.00",
        postedGlLineCount: 2,
      },
    ],
    statements: [
      {
        id: ids.statement,
        mappingId: ids.bankMapping,
        evidenceId: ids.bankEvidence,
        statementReference: "BANK-STATEMENT-UI-20261116",
        periodFrom: "2026-11-01",
        periodTo: "2026-11-16",
        openingBalance: "120000.00",
        closingBalance: "128500.00",
        currency: "YER",
        createdBy: ids.submitter,
        createdAt: "2026-11-17T00:35:00.000Z",
        lines: [],
        lineCount: 2,
        matchedCount: 2,
        latestRun: {
          id: "00000000-0000-4000-8000-000000000021",
          runNumber: 1,
          outcome: "VERIFIED",
          statementDifference: "0.00",
          ledgerDifference: "0.00",
          unmatchedStatementLines: 0,
          unmatchedLedgerLines: 0,
          statementNetMovement: "8500.00",
          ledgerNetMovement: "8500.00",
          reviewedBy: ids.reviewer,
          reviewedAt: "2026-11-17T00:40:00.000Z",
          reason: "تمت مطابقة الكشف بالكامل",
        },
        isVoided: false,
        voidReason: null,
        voidedBy: null,
        voidedAt: null,
      },
    ],
  };
}

describe("ExecutiveLiquidityCommandCenter verified account balance UI", () => {
  beforeEach(() => {
    mocks.fetchExecutiveLiquidity.mockReset().mockResolvedValue({
      ok: true,
      data: liquiditySnapshot(),
    });
    mocks.fetchCashReconciliation.mockReset().mockResolvedValue(reconciliationWorkspace());
    mocks.fetchCustomerAging.mockReset().mockResolvedValue({
      ok: false,
      status: "UNAVAILABLE",
      message: "customer aging unavailable in this UI fixture",
    });
  });

  afterEach(() => cleanup());

  it("renders verified opening and reconciled bank evidence without inventing a current balance", async () => {
    render(<ExecutiveLiquidityCommandCenter />);
    const commandCenter = await screen.findByRole("region", {
      name: "مركز القيادة المالية والسيولة",
    });
    await waitFor(() => {
      expect(commandCenter).toHaveTextContent(ids.openingEvidence);
      expect(commandCenter).toHaveTextContent("BANK-STATEMENT-UI-20261116");
    });

    const accountTable = commandCenter.querySelector("table");
    expect(accountTable).not.toBeNull();
    const table = within(accountTable as HTMLTableElement);
    expect(table.getAllByText("غير متاح").length).toBe(2);
    expect(commandCenter).toHaveTextContent("لا يُستنتج من الرصيد الافتتاحي وحده");
    expect(mocks.fetchExecutiveLiquidity).toHaveBeenCalledTimes(1);
    expect(mocks.fetchCashReconciliation).toHaveBeenCalledTimes(1);
  });
});
