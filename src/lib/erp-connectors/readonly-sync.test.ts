import { describe, expect, it, vi } from "vitest";
import {
  ErpConnectorError,
  OfficialJsonErpReadConnector,
  evaluateErpReadCapability,
  runIncrementalReadOnlyBatch,
  runIncrementalReadOnlySync,
  type ErpCanonicalRecord,
  type ErpCheckpoint,
  type ErpConnection,
  type ErpPersistResult,
  type ErpReadContract,
  type ErpReadConnector,
  type ErpReadPageInput,
  type ErpSyncCheckpointStore,
  type ErpSyncScope,
} from "../../../supabase/functions/_shared/erp-connectors/readonly-sync";

const connection: ErpConnection = {
  provider: "onyx_pro",
  baseUrl: "https://erp.example.test/api/v1",
  allowedHosts: ["erp.example.test"],
  credential: { headerName: "Authorization", prefix: "Bearer ", secret: "test-only-secret" },
};

const productContract: ErpReadContract = {
  provider: "onyx_pro",
  apiVersion: "vendor-confirmed-v1",
  officialDocumentationUrl: "https://vendor.example.test/docs/approved-api",
  objectType: "products",
  path: "items",
  itemsPath: ["data", "items"],
  nextCursorPath: ["meta", "next_cursor"],
  cursorParameter: "cursor",
  modifiedSinceParameter: "modified_since",
  pageSizeParameter: "limit",
  pageSize: 100,
  scopeBindings: {
    parameters: {
      company: "company_id",
      branch: "branch_id",
      warehouse: "warehouse_id",
      currency: "currency_code",
    },
  },
  externalIdPath: ["id"],
  sourceUpdatedAtPath: ["updated_at"],
  fieldPaths: {
    item_code: ["code"],
    name: ["name"],
    barcode: ["barcode"],
    is_active: ["active"],
  },
  requestIdHeader: "x-request-id",
};

const scope: ErpSyncScope = {
  organizationId: "c87c10f5-2e7d-4d67-95f6-e15b37a2e6b0",
  companyExternalId: "company-01",
  branchExternalId: "branch-01",
  warehouseExternalId: null,
  currencyCode: null,
  provider: "onyx_pro",
  objectType: "products",
};

const defaultReadPageScope: ErpReadPageInput["scope"] = {
  companyExternalId: "company-01",
  branchExternalId: "branch-01",
  warehouseExternalId: "WH-A",
  currencyCode: "YER",
};

function readPageInput(input: Partial<Omit<ErpReadPageInput, "scope">> & {
  scope?: ErpReadPageInput["scope"];
} = {}): ErpReadPageInput {
  return {
    cursor: null,
    modifiedSince: null,
    ...input,
    scope: input.scope ?? defaultReadPageScope,
  };
}

function jsonResponse(payload: unknown, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "content-type": "application/json", ...headers },
  });
}

function sourceProduct(id: string, updatedAt = "2026-11-27T10:00:00Z") {
  return { id, code: "000" + id, name: "منتج " + id, barcode: null, active: true, updated_at: updatedAt, cost: 9999, margin: 900 };
}

function record(
  id: string,
  updatedAt: string,
  scopeMetadata: Partial<Pick<ErpCanonicalRecord, "companyExternalId" | "branchExternalId" | "warehouseExternalId" | "currencyCode">> = {},
): ErpCanonicalRecord {
  return {
    provider: "onyx_pro",
    objectType: "products",
    companyExternalId: scope.companyExternalId,
    branchExternalId: scope.branchExternalId,
    warehouseExternalId: scope.warehouseExternalId ?? null,
    currencyCode: scope.currencyCode ?? null,
    ...scopeMetadata,
    externalId: id,
    sourceUpdatedAt: new Date(updatedAt).toISOString(),
    idempotencyKey: "record-" + id,
    fields: { item_code: "000" + id, name: "منتج " + id },
  };
}

function checkpoint(overrides: Partial<ErpCheckpoint> = {}): ErpCheckpoint {
  return {
    version: 0,
    completedWatermark: null,
    cursor: null,
    pendingWatermark: null,
    ...overrides,
  };
}

class InMemoryCheckpointStore implements ErpSyncCheckpointStore {
  state: ErpCheckpoint;
  readonly committed: Array<{
    pageFingerprint: string;
    receipt: { httpStatus: number; externalRequestId: string | null; responseSha256: string };
    records: readonly ErpCanonicalRecord[];
    nextCursor: string | null;
    pendingWatermark: string | null;
    completedWatermark: string | null;
    completed: boolean;
  }> = [];
  duplicateNext = false;

  constructor(initial = checkpoint()) {
    this.state = initial;
  }

  async loadCheckpoint(): Promise<ErpCheckpoint> {
    return { ...this.state };
  }

  async persistPageAtomically(input: {
    scope: ErpSyncScope;
    expectedVersion: number;
    pageFingerprint: string;
    receipt: { httpStatus: number; externalRequestId: string | null; responseSha256: string };
    records: readonly ErpCanonicalRecord[];
    nextCursor: string | null;
    pendingWatermark: string | null;
    completedWatermark: string | null;
    completed: boolean;
  }): Promise<ErpPersistResult> {
    // Idempotency lookup precedes version CAS so a lost response can be replayed safely.
    if (this.committed.some((page) => page.pageFingerprint === input.pageFingerprint)) {
      return {
        checkpoint: { ...this.state },
        counts: { created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
        duplicatePage: true,
      };
    }
    if (input.expectedVersion !== this.state.version) {
      throw new ErpConnectorError("CHECKPOINT_CONFLICT", "stale checkpoint");
    }
    this.committed.push({
      pageFingerprint: input.pageFingerprint,
      receipt: input.receipt,
      records: input.records,
      nextCursor: input.nextCursor,
      pendingWatermark: input.pendingWatermark,
      completedWatermark: input.completedWatermark,
      completed: input.completed,
    });
    this.state = {
      version: this.state.version + 1,
      completedWatermark: input.completedWatermark,
      cursor: input.nextCursor,
      pendingWatermark: input.pendingWatermark,
    };
    return {
      checkpoint: { ...this.state },
      counts: { created: input.records.length, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
      duplicatePage: false,
    };
  }

  async resetExpiredCursor(input: { scope: ErpSyncScope; expectedVersion: number }): Promise<ErpCheckpoint> {
    if (input.expectedVersion !== this.state.version) {
      throw new ErpConnectorError("CHECKPOINT_CONFLICT", "stale reset");
    }
    this.state = {
      version: this.state.version + 1,
      completedWatermark: this.state.completedWatermark,
      cursor: null,
      pendingWatermark: null,
    };
    return { ...this.state };
  }
}

describe("server-side ERP read connector contract", () => {
  it("rejects future-dated source records before projecting a page", async () => {
    const connector = new OfficialJsonErpReadConnector(connection, productContract, {
      now: () => Date.parse("2026-11-28T00:00:00Z"),
      fetcher: vi.fn(async () => jsonResponse({
        data: { items: [sourceProduct("future-dated", "2026-11-28T00:00:01Z")] },
        meta: { next_cursor: null },
      })),
    });
    await expect(connector.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "INVALID_SOURCE_TIMESTAMP" });
  });

  it("rejects unencrypted, unapproved and private network destinations", () => {
    expect(() => new OfficialJsonErpReadConnector(
      { ...connection, baseUrl: "http://erp.example.test" },
      productContract,
    )).toThrowError(/HTTPS/);
    expect(() => new OfficialJsonErpReadConnector(
      { ...connection, baseUrl: "https://other.example.test/api" },
      productContract,
    )).toThrowError(/قائمة المضيفين/);
    expect(() => new OfficialJsonErpReadConnector(
      { ...connection, baseUrl: "https://127.0.0.1/api", allowedHosts: ["127.0.0.1"] },
      productContract,
    )).toThrowError(/اسم مضيف/);
  });

  it("requires an official contract and refuses unsafe or unapproved field mappings", () => {
    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      officialDocumentationUrl: "http://vendor.example.test/api",
    })).toThrowError(/HTTPS/);
    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      fieldPaths: {
        ...productContract.fieldPaths,
        item_code: ["code"],
        name: ["name"],
        gross_margin: ["margin"],
      } as ErpReadContract["fieldPaths"],
    })).toThrowError(/غير مسموح/);
    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      path: "https://attacker.example/steal",
    })).toThrowError(/مسارًا نسبيًا/);
    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      modifiedSinceParameter: undefined,
      cursorParameter: undefined,
      nextCursorPath: undefined,
      pageSizeParameter: undefined,
    })).toThrowError(/cursor أو modified-since/);
  });

  it("rejects malformed provider response and field paths before any HTTP read", () => {
    const fetcher = vi.fn();
    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      itemsPath: ["data", " "] as unknown as readonly string[],
    }, { fetcher })).toThrowError(/مسار الحقل itemsPath غير صالح/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      externalIdPath: ["id", null] as unknown as readonly string[],
    }, { fetcher })).toThrowError(/مسار الحقل externalIdPath غير صالح/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      fieldPaths: {
        ...productContract.fieldPaths,
        item_code: ["code", "\nprivate"] as unknown as readonly string[],
      },
    }, { fetcher })).toThrowError(/مسار الحقل fieldPaths.item_code غير صالح/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      nextCursorPath: ["meta", " next_cursor"] as unknown as readonly string[],
    }, { fetcher })).toThrowError(/مسار cursor التالي في عقد ERP غير صالح/);

    expect(fetcher).not.toHaveBeenCalled();
  });

  it("requires explicit cursor continuation for paged delta reads", async () => {
    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      cursorParameter: undefined,
      nextCursorPath: undefined,
    })).toThrowError(/تقسيم استجابة ERP إلى صفحات يتطلب cursor/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      nextCursorPath: undefined,
    })).toThrowError(/معامل cursor ومسار cursor التالي معًا/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      cursorParameter: undefined,
      nextCursorPath: undefined,
      pageSizeParameter: undefined,
    })).toThrowError(/لا يمكن اعتماد استجابة delta أحادية/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      singlePageComplete: true,
    })).toThrowError(/لا يجوز أن يعلن في الوقت نفسه/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      cursorParameter: undefined,
      nextCursorPath: undefined,
      pageSizeParameter: undefined,
      singlePageComplete: true,
    })).not.toThrow();

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      nextCursorPath: [],
    })).toThrowError(/مسار cursor التالي في عقد ERP غير صالح/);

    let requestedUrl = "";
    const singlePage = new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      cursorParameter: undefined,
      nextCursorPath: undefined,
      pageSizeParameter: undefined,
      singlePageComplete: true,
    }, {
      fetcher: vi.fn(async (url: string | URL | Request) => {
        requestedUrl = String(url);
        return jsonResponse({
          data: { items: [sourceProduct("single-page")] },
          meta: {},
        });
      }),
    });

    const page = await singlePage.readPage(readPageInput({
      cursor: null,
      modifiedSince: "2026-11-27T09:58:00Z",
    }));
    expect(page.records).toHaveLength(1);
    expect(page.nextCursor).toBeNull();
    expect(new URL(requestedUrl).searchParams.get("modified_since"))
      .toBe("2026-11-27T09:58:00.000Z");
    expect(new URL(requestedUrl).searchParams.has("limit")).toBe(false);
  });

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      pageSizeParameter: "cursor",
    })).toThrowError(/أسماء معاملات cursor وmodified-since وحجم الصفحة فريدة/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      pageSizeParameter: "modified_since",
    })).toThrowError(/أسماء معاملات cursor وmodified-since وحجم الصفحة فريدة/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      cursorParameter: "   ",
    })).toThrowError(/معامل cursor غير صالح/);

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      pageSizeParameter: "",
    })).toThrowError(/معامل حجم الصفحة غير صالح/);

  it("does not allow authentication, permission or retryable statuses as cursor-expiry signals", () => {
    for (const statuses of [[401], [403], [408], [425], [429], [500], [200], [404, 404]]) {
      expect(() => new OfficialJsonErpReadConnector(connection, {
        ...productContract,
        cursorExpiredHttpStatuses: statuses,
      })).toThrowError(/حالات انتهاء مؤشر ERP/);
    }

    expect(() => new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      cursorExpiredHttpStatuses: [404, 410],
    })).not.toThrow();
  });

  it("honors a vendor-confirmed 404 cursor-expiry status without weakening authentication errors", async () => {
    const expired = new OfficialJsonErpReadConnector(connection, {
      ...productContract,
      cursorExpiredHttpStatuses: [404],
    }, {
      fetcher: vi.fn(async () => new Response("not found", { status: 404 })),
    });
    await expect(expired.readPage(readPageInput({ cursor: "expired-cursor", modifiedSince: null })))
      .rejects.toMatchObject({ code: "ERP_CURSOR_EXPIRED", httpStatus: 404 });

    const unauthorized = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: vi.fn(async () => new Response("unauthorized", { status: 401 })),
    });
    await expect(unauthorized.readPage(readPageInput({ cursor: "expired-cursor", modifiedSince: null })))
      .rejects.toMatchObject({ code: "ERP_AUTHENTICATION_FAILED", httpStatus: 401 });
  });

  it("refuses sensitive response headers as external request receipts", () => {
    for (const requestIdHeader of ["set-cookie", "authorization", "x-api-key"]) {
      expect(() => new OfficialJsonErpReadConnector(connection, {
        ...productContract,
        requestIdHeader,
      })).toThrowError(/ترويسة تتبع طلب ERP غير مسموح/);
    }
  });

  it("rejects percent-encoded path traversal and encoded separators", () => {
    for (const path of ["items/%2e%2e/admin", "items/%2fadmin", "items/%5cadmin"]) {
      expect(() => new OfficialJsonErpReadConnector(connection, {
        ...productContract,
        path,
      })).toThrowError(/مسارًا نسبيًا/);
    }
  });

  it("binds provider reads to the server scope and rejects source branch/warehouse drift before persistence", async () => {
    let requestedUrl = "";
    const sourceContract: ErpReadContract = {
      ...productContract,
      scopeBindings: {
        parameters: {
          company: "company_id",
          branch: "branch_id",
          warehouse: "warehouse_id",
          currency: "currency_code",
        },
        responsePaths: {
          company: ["company_id"],
          branch: ["branch_id"],
          warehouse: ["warehouse_id"],
        },
      },
    };
    const source = {
      ...sourceProduct("scope-bound"),
      company_id: "company-01",
      branch_id: "branch-01",
      warehouse_id: "warehouse-01",
    };
    const store = new InMemoryCheckpointStore();
    const connector = new OfficialJsonErpReadConnector(connection, sourceContract, {
      fetcher: vi.fn(async (url: string | URL | Request) => {
        requestedUrl = String(url);
        return jsonResponse({ data: { items: [source] }, meta: { next_cursor: null } });
      }),
    });
    const result = await runIncrementalReadOnlySync({
      connector,
      store,
      scope: { ...scope, warehouseExternalId: "warehouse-01", currencyCode: "YER" },
      maxPages: 1,
    });
    const requested = new URL(requestedUrl);
    expect(requested.searchParams.get("company_id")).toBe("company-01");
    expect(requested.searchParams.get("branch_id")).toBe("branch-01");
    expect(requested.searchParams.get("warehouse_id")).toBe("warehouse-01");
    expect(requested.searchParams.get("currency_code")).toBe("YER");
    expect(result.status).toBe("complete");
    expect(store.committed[0].records[0]).toMatchObject({
      companyExternalId: "company-01",
      branchExternalId: "branch-01",
      warehouseExternalId: "warehouse-01",
      currencyCode: "YER",
    });

    for (const mismatch of [
      { ...source, branch_id: "branch-02" },
      { ...source, warehouse_id: "warehouse-02" },
    ]) {
      const isolatedStore = new InMemoryCheckpointStore();
      const mismatched = new OfficialJsonErpReadConnector(connection, sourceContract, {
        fetcher: vi.fn(async () => jsonResponse({
          data: { items: [mismatch] },
          meta: { next_cursor: null },
        })),
      });
      await expect(runIncrementalReadOnlySync({
        connector: mismatched,
        store: isolatedStore,
        scope: { ...scope, warehouseExternalId: "warehouse-01", currencyCode: "YER" },
        maxPages: 1,
      })).rejects.toMatchObject({ code: "ERP_SCOPE_RESPONSE_MISMATCH" });
      expect(isolatedStore.committed).toHaveLength(0);
    }
  });

  it("rejects records from custom connectors that attempt to relabel another branch", async () => {
    const store = new InMemoryCheckpointStore();
    const connector: ErpReadConnector = {
      readPage: vi.fn(async () => ({
        records: [{
          ...record("cross-branch-record", "2026-11-27T10:00:00Z"),
          branchExternalId: "branch-02",
        }],
        nextCursor: null,
        httpStatus: 200,
        externalRequestId: null,
        responseSha256: "b".repeat(64),
      })),
    };
    await expect(runIncrementalReadOnlySync({ connector, store, scope, maxPages: 1 }))
      .rejects.toMatchObject({ code: "ERP_RECORD_SCOPE_MISMATCH" });
    expect(store.committed).toHaveLength(0);
  });

  it("rejects product prices with invalid or cross-scope currencies before persistence", async () => {
    for (const [currency, expected] of [
      ["YERX", "INVALID_ERP_PRICE_CURRENCY"],
      ["USD", "ERP_PRICE_CURRENCY_SCOPE_MISMATCH"],
    ] as const) {
      const store = new InMemoryCheckpointStore();
      const connector: ErpReadConnector = {
        readPage: vi.fn(async () => ({
          records: [{
            ...record("price-currency-" + currency, "2026-11-27T10:00:00Z", {
              currencyCode: "YER",
            }),
            objectType: "product_prices" as const,
            fields: {
              item_code: "000125",
              price_list_code: "WHOLESALE",
              currency_code: currency,
              unit_price: 125,
            },
          }],
          nextCursor: null,
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: "c".repeat(64),
        })),
      };
      await expect(runIncrementalReadOnlySync({
        connector,
        store,
        scope: { ...scope, objectType: "product_prices", currencyCode: "YER" },
        maxPages: 1,
      })).rejects.toMatchObject({ code: expected });
      expect(store.committed).toHaveLength(0);
    }
  });

  it("projects commercial prices by price list and currency without importing supplier cost or margin", async () => {
    const contract: ErpReadContract = {
      ...productContract,
      objectType: "product_prices",
      fieldPaths: {
        item_code: ["item_code"],
        price_list_code: ["price_list"],
        currency_code: ["currency"],
        customer_tier: ["tier"],
        unit_code: ["unit"],
        unit_price: ["price"],
        minimum_quantity: ["minimum"],
        discount_percent: ["discount"],
        is_active: ["active"],
      },
    };
    const connector = new OfficialJsonErpReadConnector(connection, contract, {
      fetcher: vi.fn(async () => jsonResponse({
        data: { items: [{
          id: "price-1",
          updated_at: "2026-11-27T10:00:00Z",
          item_code: "000125",
          price_list: "WHOLESALE",
          currency: "YER",
          tier: "wholesale",
          unit: "CTN",
          price: 1250.5,
          minimum: 3,
          discount: 5,
          active: true,
          supplier_cost: 900,
          gross_margin: 350.5,
        }] },
        meta: { next_cursor: null },
      })),
    });
    const page = await connector.readPage(readPageInput({ cursor: null, modifiedSince: null }));
    expect(page.records[0].fields).toEqual({
      item_code: "000125",
      price_list_code: "WHOLESALE",
      currency_code: "YER",
      customer_tier: "wholesale",
      unit_code: "CTN",
      unit_price: 1250.5,
      minimum_quantity: 3,
      discount_percent: 5,
      is_active: true,
    });
    expect(page.records[0].fields).not.toHaveProperty("supplier_cost");
    expect(page.records[0].fields).not.toHaveProperty("gross_margin");

    const invalid = new OfficialJsonErpReadConnector(connection, contract, {
      fetcher: vi.fn(async () => jsonResponse({
        data: { items: [{
          id: "price-2",
          updated_at: "2026-11-27T10:00:00Z",
          item_code: "000125",
          price_list: "WHOLESALE",
          currency: "YER",
          price: -1,
          discount: 150,
        }] },
        meta: { next_cursor: null },
      })),
    });
    await expect(invalid.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "INVALID_ERP_PRICE" });
  });

  it("projects product unit conversions and requires a factor of one for the base unit", async () => {
    const contract: ErpReadContract = {
      ...productContract,
      objectType: "product_units",
      fieldPaths: {
        item_code: ["item_code"],
        unit_code: ["unit"],
        base_unit_code: ["base_unit"],
        conversion_factor: ["factor"],
        is_base_unit: ["is_base"],
        is_active: ["active"],
      },
    };
    const valid = new OfficialJsonErpReadConnector(connection, contract, {
      fetcher: vi.fn(async () => jsonResponse({
        data: { items: [{
          id: "unit-1",
          updated_at: "2026-11-27T10:00:00Z",
          item_code: "000125",
          unit: "CTN",
          base_unit: "PCS",
          factor: 24,
          is_base: false,
          active: true,
        }] },
        meta: { next_cursor: null },
      })),
    });
    const page = await valid.readPage(readPageInput({ cursor: null, modifiedSince: null }));
    expect(page.records[0].fields).toEqual({
      item_code: "000125",
      unit_code: "CTN",
      base_unit_code: "PCS",
      conversion_factor: 24,
      is_base_unit: false,
      is_active: true,
    });

    const invalidBase = new OfficialJsonErpReadConnector(connection, contract, {
      fetcher: vi.fn(async () => jsonResponse({
        data: { items: [{
          id: "unit-2",
          updated_at: "2026-11-27T10:00:00Z",
          item_code: "000125",
          unit: "PCS",
          base_unit: "PCS",
          factor: 12,
          is_base: true,
          active: true,
        }] },
        meta: { next_cursor: null },
      })),
    });
    await expect(invalidBase.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "INVALID_ERP_UNIT_CONVERSION" });
  });

  it("reads a bounded page, applies the documented delta cursor, and projects only allowlisted fields", async () => {
    let requestedUrl = "";
    let authHeader = "";
    const fetcher = vi.fn(async (url: string | URL | Request, init?: RequestInit) => {
      requestedUrl = String(url);
      authHeader = new Headers(init?.headers).get("authorization") ?? "";
      return jsonResponse({
        data: { items: [sourceProduct("125")] },
        meta: { next_cursor: "next-1" },
      }, 200, { "x-request-id": "request-123" });
    });
    const connector = new OfficialJsonErpReadConnector(connection, productContract, { fetcher });
    const page = await connector.readPage(readPageInput({ cursor: null, modifiedSince: "2026-11-27T09:58:00Z" }));

    const url = new URL(requestedUrl);
    expect(url.origin).toBe("https://erp.example.test");
    expect(url.pathname).toBe("/api/v1/items");
    expect(url.searchParams.get("modified_since")).toBe("2026-11-27T09:58:00.000Z");
    expect(url.searchParams.get("limit")).toBe("100");
    expect(authHeader).toBe("Bearer test-only-secret");
    expect(page.httpStatus).toBe(200);
    expect(page.externalRequestId).toBe("request-123");
    expect(page.nextCursor).toBe("next-1");
    expect(page.records[0]).toMatchObject({
      externalId: "125",
      sourceUpdatedAt: "2026-11-27T10:00:00.000Z",
      fields: { item_code: "000125", name: "منتج 125", barcode: null, is_active: true },
    });
    expect(page.records[0]).not.toHaveProperty("cost");
    expect(page.records[0]).not.toHaveProperty("margin");
    expect(page.records[0].idempotencyKey).toMatch(/^[0-9a-f]{64}$/);
    expect(page.responseSha256).toMatch(/^[0-9a-f]{64}$/);
  });

  it("keeps database-sized ERP request IDs and drops overlong optional receipt metadata", async () => {
    const readRequestId = async (requestId: string) => {
      const fetcher = vi.fn(async () => jsonResponse(
        { data: { items: [sourceProduct("126")] }, meta: { next_cursor: null } },
        200,
        { "x-request-id": requestId },
      ));
      const connector = new OfficialJsonErpReadConnector(connection, productContract, { fetcher });
      const page = await connector.readPage(readPageInput({ cursor: null, modifiedSince: null }));
      expect(page.records).toHaveLength(1);
      expect(fetcher).toHaveBeenCalledTimes(1);
      return page.externalRequestId;
    };

    expect(await readRequestId("R".repeat(128))).toBe("R".repeat(128));
    expect(await readRequestId("R".repeat(129))).toBeNull();
  });

  it("rejects whitespace-padded opaque cursors before checkpoint persistence", async () => {
    const connector = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: vi.fn(async () => jsonResponse({
        data: { items: [sourceProduct("127")] },
        meta: { next_cursor: " next-2 " },
      })),
    });
    const store = new InMemoryCheckpointStore();

    await expect(runIncrementalReadOnlySync({
      connector,
      store,
      scope,
      maxPages: 1,
      maxRecords: 1,
    })).rejects.toMatchObject({ code: "INVALID_ERP_CURSOR" });
    expect(store.committed).toHaveLength(0);
    expect(store.state.cursor).toBeNull();
    expect(store.state.version).toBe(0);
  });

  it("honors the remaining per-run row budget and refuses a provider that ignores it", async () => {
    let requestedUrl = "";
    const bounded = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: vi.fn(async (url: string | URL | Request) => {
        requestedUrl = String(url);
        return jsonResponse({
          data: { items: [sourceProduct("budget-1")] },
          meta: { next_cursor: null },
        });
      }),
    });
    await bounded.readPage(readPageInput({ cursor: null, modifiedSince: null, maxRows: 1 }));
    expect(new URL(requestedUrl).searchParams.get("limit")).toBe("1");

    const noPageLimitContract: ErpReadContract = {
      ...productContract,
      pageSizeParameter: undefined,
    };
    const ignoresBudget = new OfficialJsonErpReadConnector(connection, noPageLimitContract, {
      fetcher: vi.fn(async () => jsonResponse({
        data: { items: [sourceProduct("budget-2"), sourceProduct("budget-3")] },
        meta: { next_cursor: "cursor-after-page" },
      })),
    });
    await expect(ignoresBudget.readPage(readPageInput({
      cursor: null,
      modifiedSince: null,
      maxRows: 1,
    }))).rejects.toMatchObject({ code: "ERP_PAGE_EXCEEDS_RUN_LIMIT" });
  });

  it("uses the opaque source cursor on continuation pages and never follows redirects", async () => {
    let requestedUrl = "";
    const fetcher = vi.fn(async (url: string | URL | Request) => {
      requestedUrl = String(url);
      return jsonResponse({ data: { items: [sourceProduct("9")] }, meta: { next_cursor: null } });
    });
    const connector = new OfficialJsonErpReadConnector(connection, productContract, { fetcher });
    await connector.readPage(readPageInput({ cursor: "cursor/opaque?x=1", modifiedSince: null }));
    expect(new URL(requestedUrl).searchParams.get("cursor")).toBe("cursor/opaque?x=1");

    const redirected = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: vi.fn(async () => new Response(null, { status: 302, headers: { location: "https://attacker.example" } })),
    });
    await expect(redirected.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "ERP_REDIRECT_BLOCKED", httpStatus: 302 });
  });

  it("retries a 429 within a fixed budget and honors a bounded Retry-After", async () => {
    const waits: number[] = [];
    let calls = 0;
    const connector = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: vi.fn(async () => {
        calls += 1;
        return calls === 1
          ? new Response("{}", { status: 429, headers: { "retry-after": "2" } })
          : jsonResponse({ data: { items: [sourceProduct("1")] }, meta: { next_cursor: null } });
      }),
      sleep: async (value) => { waits.push(value); },
      now: () => Date.parse("2026-11-27T10:00:00Z"),
    });
    const page = await connector.readPage(readPageInput({ cursor: null, modifiedSince: null }));
    expect(calls).toBe(2);
    expect(waits).toEqual([2000]);
    expect(page.records).toHaveLength(1);
  });

  it("returns a capped Retry-After hint to the scheduler after bounded 429 retries are exhausted", async () => {
    const waits: number[] = [];
    let calls = 0;
    const store = new InMemoryCheckpointStore();
    const connector = new OfficialJsonErpReadConnector({
      ...connection,
      maxRetries: 1,
      maxRetryDelayMs: 1500,
    }, productContract, {
      fetcher: vi.fn(async () => {
        calls += 1;
        return new Response("{}", {
          status: 429,
          headers: { "retry-after": calls === 1 ? "60" : "30" },
        });
      }),
      sleep: async (milliseconds) => { waits.push(milliseconds); },
    });

    const result = await runIncrementalReadOnlyBatch({
      tasks: [{ scope, connector, store }],
    });

    expect(calls).toBe(2);
    expect(waits).toEqual([1500]);
    expect(result.status).toBe("partial_failure");
    expect(result.tasks[0]).toMatchObject({
      objectType: "products",
      status: "failed",
      errorCode: "ERP_RATE_LIMITED",
      retryable: true,
      retryAfterMs: 1500,
    });
    expect(store.committed).toHaveLength(0);
  });

  it("does not reinterpret a malformed numeric Retry-After value as an HTTP date", async () => {
    const connector = new OfficialJsonErpReadConnector({
      ...connection,
      maxRetries: 0,
    }, productContract, {
      fetcher: vi.fn(async () => new Response("{}", {
        status: 429,
        headers: { "retry-after": "1.5" },
      })),
    });

    await expect(connector.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({
        code: "ERP_RATE_LIMITED",
        retryable: true,
        retryAfterMs: null,
      });
  });

  it("retries HTTP 408 and 425 temporary GET failures within the shared budget", async () => {
    let calls = 0;
    const waits: number[] = [];
    const connector = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: vi.fn(async () => {
        calls += 1;
        if (calls === 1) return new Response("{}", { status: 408 });
        if (calls === 2) return new Response("{}", { status: 425 });
        return jsonResponse({
          data: { items: [sourceProduct("temporary-status-retry")] },
          meta: { next_cursor: null },
        });
      }),
      sleep: async (value) => { waits.push(value); },
    });

    const page = await connector.readPage(readPageInput({ cursor: null, modifiedSince: null }));
    expect(calls).toBe(3);
    expect(waits).toEqual([500, 1000]);
    expect(page.records.map((item) => item.externalId)).toEqual(["temporary-status-retry"]);
  });

  it("shares one bounded retry budget across HTTP status and response-body failures", async () => {
    const waits: number[] = [];
    const requests: string[] = [];
    let calls = 0;
    const connector = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: vi.fn(async (url: string | URL | Request) => {
        requests.push(String(url));
        calls += 1;
        if (calls === 1) {
          return new Response("{}", { status: 429, headers: { "retry-after": "1" } });
        }
        if (calls === 2) {
          const brokenBody = new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(new TextEncoder().encode("{\"data\":"));
              controller.error(new Error("provider connection closed during body transfer"));
            },
          });
          return new Response(brokenBody, { status: 200 });
        }
        return jsonResponse({
          data: { items: [sourceProduct("stream-retry-1")] },
          meta: { next_cursor: null },
        });
      }),
      sleep: async (value) => { waits.push(value); },
      now: () => Date.parse("2026-11-27T10:00:00Z"),
    });

    const page = await connector.readPage(readPageInput({ cursor: "opaque-cursor-1", modifiedSince: null }));
    expect(calls).toBe(3);
    expect(new Set(requests).size).toBe(1);
    expect(waits).toEqual([1000, 1000]);
    expect(page.records.map((item) => item.externalId)).toEqual(["stream-retry-1"]);
  });

  it("stops retrying a broken response stream at the configured retry limit", async () => {
    const waits: number[] = [];
    const fetcher = vi.fn(async () => {
      const brokenBody = new ReadableStream<Uint8Array>({
        start(controller) {
          controller.error(new Error("provider stream interrupted"));
        },
      });
      return new Response(brokenBody, { status: 200 });
    });
    const connector = new OfficialJsonErpReadConnector(
      { ...connection, maxRetries: 1 },
      productContract,
      { fetcher, sleep: async (value) => { waits.push(value); } },
    );

    await expect(connector.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "ERP_RESPONSE_READ_FAILED", retryable: true });
    expect(fetcher).toHaveBeenCalledTimes(2);
    expect(waits).toEqual([500]);
  });

  it("does not retry credential failures and does not expose secrets in safe errors", async () => {
    const fetcher = vi.fn(async () => new Response("secret provider error", { status: 401 }));
    const connector = new OfficialJsonErpReadConnector(connection, productContract, { fetcher });
    await expect(connector.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "ERP_AUTHENTICATION_FAILED", httpStatus: 401 });
    expect(fetcher).toHaveBeenCalledTimes(1);
  });

  it("rejects oversized and malformed provider pages before exposing records", async () => {
    let oversizedBodyCancelled = 0;
    const oversizedFetcher = vi.fn(async () => {
      const body = new ReadableStream<Uint8Array>({
        start(controller) {
          controller.enqueue(new TextEncoder().encode("{}"));
        },
        cancel() {
          oversizedBodyCancelled += 1;
        },
      });
      return new Response(body, {
        status: 200,
        headers: { "content-length": String(5 * 1024 * 1024) },
      });
    });
    const oversized = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: oversizedFetcher,
    });
    await expect(oversized.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "ERP_RESPONSE_TOO_LARGE" });
    expect(oversizedFetcher).toHaveBeenCalledTimes(1);
    expect(oversizedBodyCancelled).toBe(1);

    const malformed = new OfficialJsonErpReadConnector(connection, productContract, {
      fetcher: vi.fn(async () => jsonResponse({ data: { items: "not-an-array" }, meta: {} })),
    });
    await expect(malformed.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "INVALID_ERP_PAGE" });
  });

  it("rejects malformed source timestamps and invalid stock balance equations", async () => {
    const readTimestamp = (timestamp: string, now: () => number = Date.now) => {
      const connector = new OfficialJsonErpReadConnector(connection, productContract, {
        fetcher: vi.fn(async () => jsonResponse({
          data: { items: [sourceProduct("2", timestamp)] },
          meta: { next_cursor: null },
        })),
        now,
      });
      return connector.readPage(readPageInput({ cursor: null, modifiedSince: null }));
    };

    for (const timestamp of [
      "2026-11-27T10:00:00",
      "2026-02-30T12:00:00Z",
      "2025-02-29T12:00:00Z",
      "1900-02-29T12:00:00Z",
      "2100-02-29T12:00:00Z",
      "2026-11-27T24:00:00Z",
      "2026-11-27T23:60:00Z",
      "2026-11-27T23:59:60Z",
      "2026-11-27T10:00:00+00:60",
      "2026-11-27T10:00:00+14:01",
      "2026-11-27T10:00:00-14:01",
      "2026-11-27T10:00:00+14:59",
      "0000-01-01T00:00:00Z",
    ]) {
      await expect(readTimestamp(timestamp))
        .rejects.toMatchObject({ code: "INVALID_SOURCE_TIMESTAMP" });
    }

    await expect(readTimestamp("2026-11-27T10:00:00.1234567Z"))
      .rejects.toMatchObject({ code: "INVALID_SOURCE_TIMESTAMP_PRECISION" });

    await expect(readTimestamp("0001-01-01T00:00:00+14:00"))
      .rejects.toMatchObject({ code: "INVALID_SOURCE_TIMESTAMP_RANGE" });
    await expect(readTimestamp("9999-12-31T23:59:59-14:00"))
      .rejects.toMatchObject({ code: "INVALID_SOURCE_TIMESTAMP_RANGE" });

    for (const timestamp of [
      "2024-02-29T10:00:00Z",
      "2000-02-29T10:00:00Z",
      "0001-01-01T14:00:00+14:00",
      "2024-02-29T10:00:00+14:00",
      "2024-02-29T10:00:00-14:00",
    ]) {
      const page = await readTimestamp(timestamp);
      expect(page.records[0]?.sourceUpdatedAt).toBe(new Date(timestamp).toISOString());
    }

    const maxYearPage = await readTimestamp(
      "9999-12-31T09:59:59-14:00",
      () => Date.UTC(9999, 11, 31, 23, 59, 59, 999),
    );
    expect(maxYearPage.records[0]?.sourceUpdatedAt).toBe("9999-12-31T23:59:59.000Z");

    await expect(readTimestamp(
      "2026-12-01T00:00:00.000001Z",
      () => Date.parse("2026-12-01T00:00:00.000Z"),
    )).rejects.toMatchObject({ code: "INVALID_SOURCE_TIMESTAMP" });

    const microsecondPage = await readTimestamp("2024-02-29T13:00:00.123456+03:00");
    expect(microsecondPage.records[0]?.sourceUpdatedAt).toBe("2024-02-29T10:00:00.123456Z");

    const stockContract: ErpReadContract = {
      ...productContract,
      objectType: "stock_balances",
      fieldPaths: {
        item_code: ["item_code"],
        warehouse_code: ["warehouse_code"],
        quantity_on_hand: ["on_hand"],
        quantity_reserved: ["reserved"],
        quantity_available: ["available"],
      },
    };
    const stock = new OfficialJsonErpReadConnector(connection, stockContract, {
      fetcher: vi.fn(async () => jsonResponse({
        data: {
          items: [{
            id: "stock-1",
            updated_at: "2026-11-27T10:00:00Z",
            item_code: "000125",
            warehouse_code: "WH-A",
            on_hand: 20,
            reserved: 5,
            available: 16,
          }],
        },
        meta: { next_cursor: null },
      })),
    });
    await expect(stock.readPage(readPageInput({ cursor: null, modifiedSince: null })))
      .rejects.toMatchObject({ code: "INVALID_ERP_STOCK_BALANCE" });

    const readStockBalance = (onHand: number, reserved: number, available: number) => {
      const connector = new OfficialJsonErpReadConnector(connection, stockContract, {
        fetcher: vi.fn(async () => jsonResponse({
          data: {
            items: [{
              id: "stock-boundary",
              updated_at: "2026-11-27T10:00:00Z",
              item_code: "000125",
              warehouse_code: "WH-A",
              on_hand: onHand,
              reserved,
              available,
            }],
          },
          meta: { next_cursor: null },
        })),
      });
      return connector.readPage(readPageInput({ cursor: null, modifiedSince: null }));
    };

    await expect(readStockBalance(1, 0.4, 0.6))
      .resolves.toMatchObject({ records: [{ fields: {
        quantity_on_hand: 1,
        quantity_reserved: 0.4,
        quantity_available: 0.6,
      } }] });
    await expect(readStockBalance(1, 0.5, 0.501))
      .rejects.toMatchObject({ code: "INVALID_ERP_STOCK_BALANCE" });
    await expect(readStockBalance(1, 0.5, 0.5001))
      .rejects.toMatchObject({ code: "INVALID_ERP_STOCK_BALANCE" });

    const invalidCanonicalStore = new InMemoryCheckpointStore();
    const invalidCanonicalConnector: ErpReadConnector = {
      readPage: vi.fn(async () => ({
        records: [{
          provider: "onyx_pro" as const,
          objectType: "stock_balances" as const,
          companyExternalId: scope.companyExternalId,
          branchExternalId: scope.branchExternalId,
          warehouseExternalId: "WH-A",
          currencyCode: null,
          externalId: "stock-canonical-boundary",
          sourceUpdatedAt: "2026-11-27T10:00:00Z",
          idempotencyKey: "untrusted-source-key",
          fields: {
            item_code: "000125",
            warehouse_code: "WH-A",
            quantity_on_hand: 1,
            quantity_reserved: 0.5,
            quantity_available: 0.501,
          },
        }],
        nextCursor: null,
        httpStatus: 200,
        externalRequestId: null,
        responseSha256: "a".repeat(64),
      })),
    };
    await expect(runIncrementalReadOnlySync({
      connector: invalidCanonicalConnector,
      store: invalidCanonicalStore,
      scope: { ...scope, objectType: "stock_balances", warehouseExternalId: "WH-A" },
      maxPages: 1,
      maxRecords: 1,
    })).rejects.toMatchObject({ code: "INVALID_ERP_STOCK_BALANCE" });
    expect(invalidCanonicalStore.committed).toHaveLength(0);
  });
});

describe("ERP customer financial projections", () => {
  async function readFinancialProjection(
    objectType: ErpSyncScope["objectType"],
    fields: Record<string, string | number | boolean | null>,
    scopeCurrencyCode: string | null = typeof fields.currency_code === "string" ? fields.currency_code : null,
    rawOnlyFields: Record<string, unknown> = {},
  ) {
    const contract: ErpReadContract = {
      ...productContract,
      objectType,
      fieldPaths: Object.fromEntries(Object.keys(fields).map((field) => [field, [field]])) as ErpReadContract["fieldPaths"],
    };
    const connector = new OfficialJsonErpReadConnector(connection, contract, {
      fetcher: vi.fn(async () => jsonResponse({
        data: {
          items: [{
            id: "ERP-FINANCE-ROW-001",
            updated_at: "2026-11-28T00:30:00Z",
            ...fields,
            ...rawOnlyFields,
          }],
        },
        meta: { next_cursor: null },
      })),
    });
    const store = new InMemoryCheckpointStore();
    const result = await runIncrementalReadOnlySync({
      connector,
      store,
      scope: { ...scope, objectType, currencyCode: scopeCurrencyCode },
      maxPages: 1,
      maxRecords: 10,
    });
    return { result, store };
  }

  it("accepts customer invoices only with currency-bound canonical decimal strings", async () => {
    const { result, store } = await readFinancialProjection("customer_financial_documents", {
      external_customer_id: "ONYX-CUSTOMER-001",
      document_number: "INV-1001",
      document_type: "invoice",
      document_status: "posted",
      issue_date: "2026-11-27",
      due_date: "2026-12-10",
      currency_code: "YER",
      total_amount: "1250.7500",
      paid_amount: "250.7500",
      outstanding_amount: "1000.0000",
    });
    expect(result.status).toBe("complete");
    expect(store.committed[0].records[0].fields.total_amount).toBe("1250.7500");
    expect(store.committed[0].records[0].fields.currency_code).toBe("YER");
  });

  it("rejects customer documents whose exact monetary totals do not reconcile", async () => {
    const inconsistentTotals = [
      { total_amount: "100.00", paid_amount: "75.00", outstanding_amount: "30.00" },
      { total_amount: "100.00", paid_amount: "101.00", outstanding_amount: "0" },
      { total_amount: "100.00", paid_amount: "0", outstanding_amount: "100.01" },
    ];
    for (const amounts of inconsistentTotals) {
      await expect(readFinancialProjection("customer_financial_documents", {
        external_customer_id: "ONYX-CUSTOMER-001",
        document_number: "INV-TOTAL-MISMATCH",
        document_type: "invoice",
        document_status: "posted",
        issue_date: "2026-11-27",
        due_date: "2026-12-10",
        currency_code: "YER",
        ...amounts,
      })).rejects.toMatchObject({ code: "INVALID_ERP_FINANCIAL_TOTALS" });
    }
  });

  it("rejects customer document due dates earlier than issue dates", async () => {
    await expect(readFinancialProjection("customer_financial_documents", {
      external_customer_id: "ONYX-CUSTOMER-001",
      document_number: "INV-REVERSED-DATES",
      document_type: "invoice",
      document_status: "posted",
      issue_date: "2026-12-10",
      due_date: "2026-12-09",
      currency_code: "YER",
      total_amount: "100.00",
    })).rejects.toMatchObject({ code: "INVALID_ERP_FINANCIAL_DATE" });
  });

  it("rejects numeric floating point money before it reaches the checkpoint store", async () => {
    await expect(readFinancialProjection("customer_financial_documents", {
      external_customer_id: "ONYX-CUSTOMER-001",
      document_number: "INV-FLOAT",
      document_type: "invoice",
      document_status: "posted",
      issue_date: "2026-11-27",
      currency_code: "YER",
      total_amount: 1250.75,
    })).rejects.toMatchObject({ code: "INVALID_ERP_FINANCIAL_AMOUNT" });
  });

  it("rejects an impossible calendar date in customer invoice projections", async () => {
    await expect(readFinancialProjection("customer_financial_documents", {
      external_customer_id: "ONYX-CUSTOMER-001",
      document_number: "INV-INVALID-DATE",
      document_type: "invoice",
      document_status: "posted",
      issue_date: "2026-02-31",
      currency_code: "YER",
      total_amount: "100.00",
    })).rejects.toMatchObject({ code: "INVALID_ERP_FINANCIAL_DATE" });
  });

  it("accepts confirmed customer receipts as independent currency-scoped records", async () => {
    const { result, store } = await readFinancialProjection("customer_payment_receipts", {
      external_customer_id: "ONYX-CUSTOMER-001",
      receipt_number: "RCPT-1001",
      receipt_date: "2026-11-28",
      currency_code: "USD",
      amount: "50.0000",
      payment_status: "confirmed",
      payment_method: "bank_transfer",
      applied_document_number: "INV-1001",
    });
    expect(result.status).toBe("complete");
    expect(store.committed[0].records[0].fields.currency_code).toBe("USD");
    expect(store.committed[0].records[0].fields.amount).toBe("50.0000");
  });


  it("accepts a valid ERP customer statement entry and persists only allowlisted fields", async () => {
    const canonicalFields = {
      external_customer_id: "ONYX-CUSTOMER-001",
      entry_reference: "ENTRY-STATEMENT-1001",
      entry_date: "2026-11-27",
      due_date: "2026-12-10",
      currency_code: "YER",
      entry_type: "invoice",
      debit_amount: "1250.7500",
      credit_amount: "0.0000",
      source_document_number: "INV-ERP-1001",
      description: "Approved customer statement entry",
    };
    const { result, store } = await readFinancialProjection(
      "customer_statement_entries",
      canonicalFields,
      "YER",
      { cost: "not-for-customer", margin: "not-for-customer", authorization: "must-not-be-staged" },
    );
    expect(result.status).toBe("complete");
    expect(store.committed).toHaveLength(1);
    expect(store.committed[0].records).toHaveLength(1);
    expect(store.committed[0].records[0].fields).toEqual(canonicalFields);
    expect(store.committed[0].records[0].fields).not.toHaveProperty("cost");
    expect(store.committed[0].records[0].fields).not.toHaveProperty("margin");
    expect(store.committed[0].records[0].fields).not.toHaveProperty("authorization");
    expect(store.committed[0].records[0].currencyCode).toBe("YER");
  });

  it("rejects a financial record whose currency differs from its checkpoint scope", async () => {
    await expect(readFinancialProjection("customer_statement_entries", {
      external_customer_id: "ONYX-CUSTOMER-001",
      entry_reference: "ENTRY-WRONG-CURRENCY",
      entry_date: "2026-11-28",
      currency_code: "USD",
      entry_type: "invoice",
      debit_amount: "100.00",
      credit_amount: "0",
    }, "YER")).rejects.toMatchObject({
      code: "ERP_FINANCIAL_CURRENCY_SCOPE_MISMATCH",
    });
  });

  it("requires each financial object checkpoint to declare an ISO currency scope", async () => {
    await expect(readFinancialProjection("customer_statement_entries", {
      external_customer_id: "ONYX-CUSTOMER-001",
      entry_reference: "ENTRY-NO-CURRENCY-SCOPE",
      entry_date: "2026-11-28",
      currency_code: "YER",
      entry_type: "invoice",
      debit_amount: "100.00",
      credit_amount: "0",
    }, null)).rejects.toMatchObject({
      code: "ERP_FINANCIAL_CURRENCY_SCOPE_REQUIRED",
    });
  });

  it("rejects a statement entry that debits and credits the same amount or neither side", async () => {
    for (const [reference, debit, credit] of [
      ["ENTRY-DUAL", "10.00", "10.00"],
      ["ENTRY-ZERO", "0", "0"],
    ] as const) {
      await expect(readFinancialProjection("customer_statement_entries", {
        external_customer_id: "ONYX-CUSTOMER-001",
        entry_reference: reference,
        entry_date: "2026-11-28",
        currency_code: "YER",
        entry_type: "adjustment",
        debit_amount: debit,
        credit_amount: credit,
      })).rejects.toMatchObject({ code: "INVALID_ERP_STATEMENT_ENTRY" });
    }
  });
});

describe("incremental ERP sync checkpoint orchestration", () => {
  it("normalizes database timestamps with UTC offsets before calculating the overlap", async () => {
    const store = new InMemoryCheckpointStore(checkpoint({
      version: 8,
      completedWatermark: "2026-11-27T09:00:00+00:00",
    }));
    const inputs: ErpReadPageInput[] = [];
    const connector: ErpReadConnector = {
      readPage: async (input) => {
        inputs.push(input);
        return {
          records: [record("offset-1", "2026-11-27T09:30:00Z")],
          nextCursor: null,
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: "8".repeat(64),
        };
      },
    };
    await runIncrementalReadOnlySync({ connector, store, scope, overlapMs: 120_000 });
    expect(inputs[0].modifiedSince).toBe("2026-11-27T08:58:00.000Z");
  });


  it("preserves PostgreSQL microseconds when ordering watermarks and calculating overlap", async () => {
    const completedWatermark = "2026-11-27T09:00:00.123456Z";
    const newerWatermark = "2026-11-27T09:00:00.123789Z";
    const store = new InMemoryCheckpointStore(checkpoint({
      version: 3,
      completedWatermark,
    }));
    const inputs: ErpReadPageInput[] = [];
    const connector: ErpReadConnector = {
      readPage: async (input) => {
        inputs.push(input);
        return {
          records: [{
            ...record("microsecond-1", newerWatermark),
            sourceUpdatedAt: newerWatermark,
          }],
          nextCursor: null,
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: "7".repeat(64),
        };
      },
    };

    const result = await runIncrementalReadOnlySync({
      connector,
      store,
      scope,
      overlapMs: 120_000,
    });

    expect(inputs[0].modifiedSince).toBe("2026-11-27T08:58:00.123456Z");
    expect(result.checkpoint.completedWatermark).toBe(newerWatermark);
    expect(store.committed[0].completedWatermark).toBe(newerWatermark);
  });

  it("commits pages atomically and advances the completed watermark only at the final page", async () => {
    const store = new InMemoryCheckpointStore(checkpoint({
      version: 2,
      completedWatermark: "2026-11-27T09:00:00.000Z",
    }));
    const inputs: ErpReadPageInput[] = [];
    const connector: ErpReadConnector = {
      readPage: async (input) => {
        inputs.push(input);
        if (inputs.length === 1) {
          return {
            records: [record("1", "2026-11-27T09:30:00Z")],
            nextCursor: "page-2",
            httpStatus: 200,
            externalRequestId: null,
            responseSha256: "a".repeat(64),
          };
        }
        return {
          records: [record("2", "2026-11-27T09:40:00Z")],
          nextCursor: null,
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: "b".repeat(64),
        };
      },
    };

    const result = await runIncrementalReadOnlySync({ connector, store, scope, overlapMs: 120_000 });
    expect(inputs).toEqual([
      {
        cursor: null,
        modifiedSince: "2026-11-27T08:58:00.000Z",
        maxRows: 1000,
        scope: {
          companyExternalId: "company-01",
          branchExternalId: "branch-01",
          warehouseExternalId: null,
          currencyCode: null,
        },
      },
      {
        cursor: "page-2",
        modifiedSince: null,
        maxRows: 1000,
        scope: {
          companyExternalId: "company-01",
          branchExternalId: "branch-01",
          warehouseExternalId: null,
          currencyCode: null,
        },
      },
    ]);
    expect(store.committed).toHaveLength(2);
    expect(store.committed[0].receipt).toEqual({
      httpStatus: 200,
      externalRequestId: null,
      responseSha256: "a".repeat(64),
    });
    expect(store.committed[0].completedWatermark).toBe("2026-11-27T09:00:00.000Z");
    expect(store.committed[0].pendingWatermark).toBe("2026-11-27T09:30:00.000Z");
    expect(store.committed[1].completedWatermark).toBe("2026-11-27T09:40:00.000Z");
    expect(store.committed[1].pendingWatermark).toBeNull();
    expect(result.status).toBe("complete");
    expect(result.pagesCommitted).toBe(2);
    expect(result.recordsRead).toBe(2);
    expect(result.counts.created).toBe(2);
  });

  it("rejects invalid price rows from any connector before they reach persistence", async () => {
    const store = new InMemoryCheckpointStore();
    const connector: ErpReadConnector = {
      readPage: async () => ({
        records: [{
          ...record("bad-price", "2026-11-27T10:00:00Z", { currencyCode: "YER" }),
          objectType: "product_prices",
          fields: {
            item_code: "000125",
            price_list_code: "WHOLESALE",
            currency_code: "YER",
            unit_price: -10,
            discount_percent: 25,
          },
        }],
        nextCursor: null,
        httpStatus: 200,
        externalRequestId: null,
        responseSha256: "9".repeat(64),
      }),
    };
    await expect(runIncrementalReadOnlySync({
      connector,
      store,
      scope: { ...scope, objectType: "product_prices", currencyCode: "YER" },
    })).rejects.toMatchObject({ code: "INVALID_ERP_PRICE" });
    expect(store.committed).toHaveLength(0);
  });

  it("keeps a bounded run resumable instead of fetching an unbounded export", async () => {
    const store = new InMemoryCheckpointStore();
    let calls = 0;
    const connector: ErpReadConnector = {
      readPage: async () => {
        calls += 1;
        return {
          records: [record(String(calls), "2026-11-27T10:00:00Z")],
          nextCursor: "page-" + (calls + 1),
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: String(calls).repeat(64),
        };
      },
    };
    const result = await runIncrementalReadOnlySync({
      connector,
      store,
      scope,
      maxPages: 1,
    });
    expect(calls).toBe(1);
    expect(result.status).toBe("continuation_required");
    expect(result.checkpoint.cursor).toBe("page-2");
    expect(result.checkpoint.completedWatermark).toBeNull();
    expect(result.checkpoint.pendingWatermark).toBe("2026-11-27T10:00:00.000Z");
  });

  it("counts a replayed duplicate page against the per-run page budget", async () => {
    const store = new InMemoryCheckpointStore();
    store.persistPageAtomically = async (input) => ({
      checkpoint: {
        version: input.expectedVersion + 1,
        cursor: input.nextCursor,
        pendingWatermark: input.pendingWatermark,
        completedWatermark: input.completedWatermark,
      },
      counts: { created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
      duplicatePage: true,
    });
    let calls = 0;
    const connector: ErpReadConnector = {
      readPage: async () => {
        calls += 1;
        return {
          records: [],
          nextCursor: calls === 1 ? "page-2" : null,
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: String(calls).repeat(64),
        };
      },
    };

    const result = await runIncrementalReadOnlySync({
      connector,
      store,
      scope,
      maxPages: 1,
    });

    expect(calls).toBe(1);
    expect(result.pagesCommitted).toBe(0);
    expect(result.recordsRead).toBe(0);
    expect(result.status).toBe("continuation_required");
    expect(result.checkpoint.cursor).toBe("page-2");
  });

  it("counts rows from a replayed duplicate page against the per-run record budget", async () => {
    const store = new InMemoryCheckpointStore();
    store.persistPageAtomically = async (input) => ({
      checkpoint: {
        version: input.expectedVersion + 1,
        cursor: input.nextCursor,
        pendingWatermark: input.pendingWatermark,
        completedWatermark: input.completedWatermark,
      },
      counts: { created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
      duplicatePage: true,
    });
    let calls = 0;
    const connector: ErpReadConnector = {
      readPage: async () => {
        calls += 1;
        return {
          records: [record("replay-budget-" + calls, "2026-11-27T10:00:00Z")],
          nextCursor: calls === 1 ? "page-2" : null,
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: String(calls).repeat(64),
        };
      },
    };

    const result = await runIncrementalReadOnlySync({
      connector,
      store,
      scope,
      maxPages: 5,
      maxRecords: 1,
    });

    expect(calls).toBe(1);
    expect(result.pagesCommitted).toBe(0);
    expect(result.recordsRead).toBe(1);
    expect(result.status).toBe("continuation_required");
    expect(result.checkpoint.cursor).toBe("page-2");
  });

  it("replays a page after a lost persistence response without duplicating its effect", async () => {
    const store = new InMemoryCheckpointStore();
    const input = {
      scope,
      expectedVersion: 0,
      pageFingerprint: "f".repeat(64),
      receipt: { httpStatus: 200, externalRequestId: "receipt-1", responseSha256: "e".repeat(64) },
      records: [record("replay", "2026-11-27T10:00:00Z")],
      nextCursor: "after-replay",
      pendingWatermark: "2026-11-27T10:00:00.000Z",
      completedWatermark: null,
      completed: false,
    };
    const first = await store.persistPageAtomically(input);
    const replay = await store.persistPageAtomically(input);
    expect(first.duplicatePage).toBe(false);
    expect(replay.duplicatePage).toBe(true);
    expect(replay.checkpoint.version).toBe(1);
    expect(store.committed).toHaveLength(1);
    expect(replay.counts.created).toBe(0);
  });

  it("stops a duplicate non-final page when the checkpoint store makes no progress", async () => {
    const store = new InMemoryCheckpointStore();
    store.persistPageAtomically = async () => ({
      checkpoint: checkpoint(),
      counts: { created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
      duplicatePage: true,
    });
    const readPage = vi.fn(async () => ({
      records: [record("duplicate-stall", "2026-11-27T10:00:00Z")],
      nextCursor: "cursor-that-would-repeat",
      httpStatus: 200,
      externalRequestId: null,
      responseSha256: "e".repeat(64),
    }));

    await expect(runIncrementalReadOnlySync({
      connector: { readPage },
      store,
      scope,
    })).rejects.toMatchObject({ code: "ERP_DUPLICATE_PAGE_NO_PROGRESS" });

    expect(readPage).toHaveBeenCalledTimes(1);
    expect(store.state).toEqual(checkpoint());
    expect(store.committed).toHaveLength(0);
  });

  it("resumes from the atomically saved cursor after a committed page acknowledgement is lost", async () => {
    const store = new InMemoryCheckpointStore();
    const originalPersist = store.persistPageAtomically.bind(store);
    let loseFirstAcknowledgement = true;
    store.persistPageAtomically = async (input) => {
      const result = await originalPersist(input);
      if (loseFirstAcknowledgement) {
        loseFirstAcknowledgement = false;
        throw new Error("simulated lost acknowledgement");
      }
      return result;
    };

    const inputs: ErpReadPageInput[] = [];
    const connector: ErpReadConnector = {
      readPage: async (input) => {
        inputs.push(input);
        if (input.cursor === null) {
          return {
            records: [record("lost-ack-1", "2026-11-27T10:00:00Z")],
            nextCursor: "page-after-lost-ack",
            httpStatus: 200,
            externalRequestId: "receipt-page-1",
            responseSha256: "a".repeat(64),
          };
        }
        return {
          records: [record("lost-ack-2", "2026-11-27T10:01:00Z")],
          nextCursor: null,
          httpStatus: 200,
          externalRequestId: "receipt-page-2",
          responseSha256: "b".repeat(64),
        };
      },
    };

    await expect(runIncrementalReadOnlySync({ connector, store, scope }))
      .rejects.toThrow("simulated lost acknowledgement");
    expect(store.committed).toHaveLength(1);
    expect(store.state).toMatchObject({ version: 1, cursor: "page-after-lost-ack" });

    const resumed = await runIncrementalReadOnlySync({ connector, store, scope });
    expect(inputs.map((input) => input.cursor)).toEqual([null, "page-after-lost-ack"]);
    expect(resumed.status).toBe("complete");
    expect(resumed.pagesCommitted).toBe(1);
    expect(resumed.recordsRead).toBe(1);
    expect(store.committed).toHaveLength(2);
    expect(store.committed.map((page) => page.records[0].externalId))
      .toEqual(["lost-ack-1", "lost-ack-2"]);
    expect(store.committed.map((page) => page.receipt.externalRequestId))
      .toEqual(["receipt-page-1", "receipt-page-2"]);
  });

  it("does not persist a page that exceeds the remaining run budget when a connector ignores maxRows", async () => {
    const store = new InMemoryCheckpointStore();
    const inputs: ErpReadPageInput[] = [];
    const connector: ErpReadConnector = {
      readPage: async (input) => {
        inputs.push(input);
        return {
          records: [
            record("limit-1", "2026-11-27T10:00:00Z"),
            record("limit-2", "2026-11-27T10:01:00Z"),
          ],
          nextCursor: "next-page",
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: "e".repeat(64),
        };
      },
    };
    await expect(runIncrementalReadOnlySync({
      connector,
      store,
      scope,
      maxRecords: 1,
    })).rejects.toMatchObject({ code: "ERP_PAGE_EXCEEDS_RUN_LIMIT" });
    expect(inputs[0].maxRows).toBe(1);
    expect(store.committed).toHaveLength(0);
    expect(store.state.cursor).toBeNull();
    expect(store.state.version).toBe(0);
  });

  it("includes tenant and branch scope in the record idempotency key", async () => {
    const connector: ErpReadConnector = {
      readPage: async (input) => ({
        records: [record("same-external-id", "2026-11-27T10:00:00Z", {
          branchExternalId: input.scope.branchExternalId,
        })],
        nextCursor: null,
        httpStatus: 200,
        externalRequestId: null,
        responseSha256: "f".repeat(64),
      }),
    };
    const firstStore = new InMemoryCheckpointStore();
    const secondStore = new InMemoryCheckpointStore();
    await runIncrementalReadOnlySync({ connector, store: firstStore, scope });
    await runIncrementalReadOnlySync({
      connector,
      store: secondStore,
      scope: {
        ...scope,
        organizationId: "7eb3cb3c-c8df-4b3a-b0be-8c45c5bc9a22",
        branchExternalId: "branch-02",
      },
    });
    expect(firstStore.committed[0].records[0].idempotencyKey)
      .not.toBe(secondStore.committed[0].records[0].idempotencyKey);
  });

  it("recovers once from an expired cursor by replaying the completed watermark overlap", async () => {
    const store = new InMemoryCheckpointStore(checkpoint({
      version: 5,
      completedWatermark: "2026-11-27T10:00:00.000Z",
      cursor: "expired-cursor",
      pendingWatermark: "2026-11-27T10:05:00.000Z",
    }));
    const inputs: ErpReadPageInput[] = [];
    const connector: ErpReadConnector = {
      readPage: async (input) => {
        inputs.push(input);
        if (inputs.length === 1) {
          throw new ErpConnectorError("ERP_CURSOR_EXPIRED", "cursor expired", { httpStatus: 410 });
        }
        return {
          records: [record("3", "2026-11-27T10:06:00Z")],
          nextCursor: null,
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: "c".repeat(64),
        };
      },
    };
    const result = await runIncrementalReadOnlySync({ connector, store, scope });
    expect(inputs).toEqual([
      {
        cursor: "expired-cursor",
        modifiedSince: null,
        maxRows: 1000,
        scope: {
          companyExternalId: "company-01",
          branchExternalId: "branch-01",
          warehouseExternalId: null,
          currencyCode: null,
        },
      },
      {
        cursor: null,
        modifiedSince: "2026-11-27T09:58:00.000Z",
        maxRows: 1000,
        scope: {
          companyExternalId: "company-01",
          branchExternalId: "branch-01",
          warehouseExternalId: null,
          currencyCode: null,
        },
      },
    ]);
    expect(result.status).toBe("complete");
    expect(result.checkpoint.pendingWatermark).toBeNull();
    expect(result.checkpoint.completedWatermark).toBe("2026-11-27T10:06:00.000Z");
  });

  it("allows the provider to reuse an opaque cursor after expired-cursor recovery", async () => {
    const store = new InMemoryCheckpointStore(checkpoint({
      version: 5,
      completedWatermark: "2026-11-27T10:00:00.000Z",
      cursor: "cursor-1",
      pendingWatermark: "2026-11-27T10:03:00.000Z",
    }));
    const inputs: ErpReadPageInput[] = [];
    const connector: ErpReadConnector = {
      readPage: async (input) => {
        inputs.push(input);
        if (inputs.length === 1) {
          return {
            records: [record("replay-1", "2026-11-27T10:04:00Z")],
            nextCursor: "cursor-2",
            httpStatus: 200,
            externalRequestId: null,
            responseSha256: "a".repeat(64),
          };
        }
        if (inputs.length === 2) {
          throw new ErpConnectorError("ERP_CURSOR_EXPIRED", "cursor expired", { httpStatus: 410 });
        }
        if (inputs.length === 3) {
          return {
            records: [record("replay-2", "2026-11-27T10:05:00Z")],
            nextCursor: "cursor-2",
            httpStatus: 200,
            externalRequestId: null,
            responseSha256: "b".repeat(64),
          };
        }
        return {
          records: [record("replay-3", "2026-11-27T10:06:00Z")],
          nextCursor: null,
          httpStatus: 200,
          externalRequestId: null,
          responseSha256: "c".repeat(64),
        };
      },
    };

    const result = await runIncrementalReadOnlySync({
      connector, store, scope, maxPages: 4, maxRecords: 10,
    });

    // The first committed record consumes one row of this run's budget.
    // The expired-cursor request consumes no additional rows, so the reset
    // request keeps the remaining budget at nine instead of restoring ten.
    expect(inputs).toEqual([
      {
        cursor: "cursor-1",
        modifiedSince: null,
        maxRows: 10,
        scope: {
          companyExternalId: "company-01",
          branchExternalId: "branch-01",
          warehouseExternalId: null,
          currencyCode: null,
        },
      },
      {
        cursor: "cursor-2",
        modifiedSince: null,
        maxRows: 9,
        scope: {
          companyExternalId: "company-01",
          branchExternalId: "branch-01",
          warehouseExternalId: null,
          currencyCode: null,
        },
      },
      {
        cursor: null,
        modifiedSince: "2026-11-27T09:58:00.000Z",
        maxRows: 9,
        scope: {
          companyExternalId: "company-01",
          branchExternalId: "branch-01",
          warehouseExternalId: null,
          currencyCode: null,
        },
      },
      {
        cursor: "cursor-2",
        modifiedSince: null,
        maxRows: 8,
        scope: {
          companyExternalId: "company-01",
          branchExternalId: "branch-01",
          warehouseExternalId: null,
          currencyCode: null,
        },
      },
    ]);
    expect(result.status).toBe("complete");
    expect(result.pagesCommitted).toBe(3);
    expect(result.recordsRead).toBe(3);
    expect(result.checkpoint.cursor).toBeNull();
    expect(result.checkpoint.pendingWatermark).toBeNull();
    expect(result.checkpoint.completedWatermark).toBe("2026-11-27T10:06:00.000Z");
    expect(store.committed).toHaveLength(3);
  });

  it("does not continue to write after a stale checkpoint version", async () => {
    const store = new InMemoryCheckpointStore(checkpoint({ version: 5 }));
    store.loadCheckpoint = async () => checkpoint({ version: 4 });
    const connector: ErpReadConnector = {
      readPage: async () => ({
        records: [record("4", "2026-11-27T10:06:00Z")],
        nextCursor: null,
        httpStatus: 200,
        externalRequestId: null,
        responseSha256: "d".repeat(64),
      }),
    };
    await expect(runIncrementalReadOnlySync({ connector, store, scope }))
      .rejects.toMatchObject({ code: "CHECKPOINT_CONFLICT" });
    expect(store.committed).toHaveLength(0);
  });

  it("runs independent object streams sequentially and continues after one object fails safely", async () => {
    const order: string[] = [];
    const productsStore = new InMemoryCheckpointStore();
    const customersStore = new InMemoryCheckpointStore();
    const warehousesStore = new InMemoryCheckpointStore();
    const stockStore = new InMemoryCheckpointStore();
    const emptyPage = (digest: string) => ({
      records: [],
      nextCursor: null,
      httpStatus: 200,
      externalRequestId: null,
      responseSha256: digest.repeat(64),
    });

    const batch = await runIncrementalReadOnlyBatch({
      tasks: [
        {
          scope,
          store: productsStore,
          connector: {
            readPage: async () => {
              order.push("products");
              return emptyPage("a");
            },
          },
        },
        {
          scope: { ...scope, objectType: "customers" },
          store: customersStore,
          connector: {
            readPage: async () => {
              order.push("customers");
              throw new ErpConnectorError(
                "ERP_PERMISSION_DENIED",
                "secret-provider-response-must-not-escape",
                { httpStatus: 403 },
              );
            },
          },
        },
        {
          scope: { ...scope, objectType: "warehouses" },
          store: warehousesStore,
          connector: {
            readPage: async () => {
              order.push("warehouses");
              return emptyPage("b");
            },
          },
        },
        {
          scope: { ...scope, objectType: "stock_balances", warehouseExternalId: "WH-A" },
          store: stockStore,
          connector: {
            readPage: async () => {
              order.push("stock_balances");
              throw new ErpConnectorError(
                "ERP_ACCESS_TOKEN=must-not-leak",
                "provider secret value",
                { retryable: true },
              );
            },
          },
        },
      ],
    });

    expect(order).toEqual(["products", "customers", "warehouses", "stock_balances"]);
    expect(batch.status).toBe("partial_failure");
    expect(batch.completedTasks).toBe(2);
    expect(batch.continuedTasks).toBe(0);
    expect(batch.failedTasks).toBe(2);
    expect(batch.tasks.map((task) => [task.objectType, task.status, task.errorCode])).toEqual([
      ["products", "complete", null],
      ["customers", "failed", "ERP_PERMISSION_DENIED"],
      ["warehouses", "complete", null],
      ["stock_balances", "failed", "ERP_SYNC_UNEXPECTED_FAILURE"],
    ]);
    // Failed objects may already have persisted earlier pages; never fabricate zero counts.
    expect(batch.tasks[1].counts).toBeNull();
    expect(batch.tasks[3].counts).toBeNull();
    expect(batch.tasks[3].retryable).toBe(false);
    expect(JSON.stringify(batch)).not.toContain("secret-provider-response-must-not-escape");
    expect(JSON.stringify(batch)).not.toContain("ERP_ACCESS_TOKEN=must-not-leak");
    expect(productsStore.committed).toHaveLength(1);
    expect(customersStore.committed).toHaveLength(0);
    expect(warehousesStore.committed).toHaveLength(1);
    expect(stockStore.committed).toHaveLength(0);
  });

  it("rejects duplicate tenant/company/branch/warehouse/currency object scopes before any batch side effect", async () => {
    const store = new InMemoryCheckpointStore();
    const readPage = vi.fn(async () => ({
      records: [],
      nextCursor: null,
      httpStatus: 200,
      externalRequestId: null,
      responseSha256: "c".repeat(64),
    }));
    const task = { scope, store, connector: { readPage } };

    await expect(runIncrementalReadOnlyBatch({
      tasks: [task, task],
    })).rejects.toMatchObject({ code: "DUPLICATE_ERP_SYNC_BATCH_SCOPE" });

    expect(readPage).not.toHaveBeenCalled();
    expect(store.committed).toHaveLength(0);
    expect(store.state.version).toBe(0);
  });

  it("binds empty-page replay fingerprints to warehouse and currency even when there are no record keys", async () => {
    const firstStore = new InMemoryCheckpointStore();
    const secondStore = new InMemoryCheckpointStore();
    const connector: ErpReadConnector = {
      readPage: async () => ({
        records: [],
        nextCursor: null,
        httpStatus: 200,
        externalRequestId: "same-source-request",
        responseSha256: "d".repeat(64),
      }),
    };

    await runIncrementalReadOnlySync({
      connector,
      store: firstStore,
      scope: { ...scope, warehouseExternalId: "WH-A", currencyCode: "YER" },
    });
    await runIncrementalReadOnlySync({
      connector,
      store: secondStore,
      scope: { ...scope, warehouseExternalId: "WH-B", currencyCode: "SAR" },
    });

    expect(firstStore.committed[0].pageFingerprint)
      .not.toBe(secondStore.committed[0].pageFingerprint);
  });

  it("does not invent enabled-provider capability when the installed license or endpoint is unknown", () => {
    expect(evaluateErpReadCapability({
      officialContractPresent: false,
      licensed: null,
      endpointEnabled: null,
      credentialsAvailable: false,
      sandboxAvailable: false,
    })).toBe("UNKNOWN");
    expect(evaluateErpReadCapability({
      officialContractPresent: true,
      licensed: false,
      endpointEnabled: true,
      credentialsAvailable: true,
      sandboxAvailable: true,
    })).toBe("BLOCKED_LICENSE");
    expect(evaluateErpReadCapability({
      officialContractPresent: true,
      licensed: true,
      endpointEnabled: true,
      credentialsAvailable: true,
      sandboxAvailable: true,
    })).toBe("READY_FOR_SANDBOX");
  });
});
