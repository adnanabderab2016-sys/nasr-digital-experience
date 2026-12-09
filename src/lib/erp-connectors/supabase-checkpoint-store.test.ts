import { describe, expect, it, vi } from "vitest";
import { SupabaseErpSyncCheckpointStore } from "../../../supabase/functions/_shared/erp-connectors/supabase-checkpoint-store";
import type { ErpCanonicalRecord, ErpSyncScope } from "../../../supabase/functions/_shared/erp-connectors/readonly-sync";

const CURSOR_KEY = "31".repeat(32);
const SERVICE_ROLE_KEY = "server-only-service-role-key";
const SUPABASE_URL = "http://127.0.0.1:54321";

const scope: ErpSyncScope = {
  organizationId: "c87c10f5-2e7d-4d67-95f6-e15b37a2e6b0",
  companyExternalId: "company-01",
  branchExternalId: "branch-01",
  warehouseExternalId: "warehouse-01",
  currencyCode: "YER",
  provider: "onyx_pro",
  objectType: "products",
};

function store(
  fetcher: typeof fetch,
  limits: { rpcTimeoutMs?: number; maxRpcResponseBytes?: number } = {},
) {
  return new SupabaseErpSyncCheckpointStore({
    supabaseUrl: SUPABASE_URL,
    serviceRoleKey: SERVICE_ROLE_KEY,
    cursorEncryptionKey: CURSOR_KEY,
    fetcher,
    ...limits,
  });
}

function response(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "content-type": "application/json" },
  });
}

function checkpoint(overrides: Record<string, unknown> = {}) {
  return {
    version: 0,
    cursor_ciphertext: null,
    pending_watermark: null,
    completed_watermark: null,
    ...overrides,
  };
}

const record: ErpCanonicalRecord = {
  provider: "onyx_pro",
  objectType: "products",
  companyExternalId: "company-01",
  branchExternalId: "branch-01",
  warehouseExternalId: "warehouse-01",
  currencyCode: "YER",
  externalId: "ERP-PRODUCT-001",
  sourceUpdatedAt: "2026-11-28T00:30:00.123456Z",
  idempotencyKey: "ab".repeat(32),
  fields: { item_code: "000125", name: "منتج تجريبي", barcode: null, is_active: true },
};

describe("SupabaseErpSyncCheckpointStore", () => {
  it("validates server-only connection settings and the encryption key", () => {
    expect(() => new SupabaseErpSyncCheckpointStore({
      supabaseUrl: "https://user:password@example.test",
      serviceRoleKey: SERVICE_ROLE_KEY,
      cursorEncryptionKey: CURSOR_KEY,
    })).toThrowError(/عنوان Supabase/);

    expect(() => new SupabaseErpSyncCheckpointStore({
      supabaseUrl: SUPABASE_URL,
      serviceRoleKey: SERVICE_ROLE_KEY,
      cursorEncryptionKey: "too-short",
    })).toThrowError(/32 بايت/);

    expect(() => new SupabaseErpSyncCheckpointStore({
      supabaseUrl: SUPABASE_URL,
      serviceRoleKey: "",
      cursorEncryptionKey: CURSOR_KEY,
    })).toThrowError(/بيانات اعتماد/);
  });

  it("loads a checkpoint through the service-role RPC and binds the full tenant scope", async () => {
    let requestedUrl = "";
    let requestHeaders = new Headers();
    let requestBody: Record<string, unknown> = {};
    const fetcher = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
      requestedUrl = String(input);
      requestHeaders = new Headers(init?.headers);
      requestBody = JSON.parse(String(init?.body)) as Record<string, unknown>;
      return response(checkpoint());
    });

    const result = await store(fetcher).loadCheckpoint(scope);
    expect(result).toEqual({
      version: 0,
      cursor: null,
      pendingWatermark: null,
      completedWatermark: null,
    });
    expect(new URL(requestedUrl).pathname).toBe("/rest/v1/rpc/load_erp_sync_checkpoint");
    expect(requestHeaders.get("apikey")).toBe(SERVICE_ROLE_KEY);
    expect(requestHeaders.get("authorization")).toBe("Bearer " + SERVICE_ROLE_KEY);
    expect(requestHeaders.get("content-type")).toBe("application/json");
    expect(requestBody).toMatchObject({
      p_organization_id: scope.organizationId,
      p_provider: "onyx_pro",
      p_company_external_id: "company-01",
      p_branch_external_id: "branch-01",
      p_warehouse_external_id: "warehouse-01",
      p_currency_code: "YER",
      p_object_type: "products",
    });
    expect(String(requestBody.p_scope_key)).toMatch(/^[0-9a-f]{64}$/);
  });

  it("encrypts the continuation cursor and commits only the approved canonical projection", async () => {
    const rawCursor = "private-provider-cursor/continuation-002";
    let requestBody: Record<string, unknown> = {};
    let requestedUrl = "";
    const fetcher = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
      requestedUrl = String(input);
      requestBody = JSON.parse(String(init?.body)) as Record<string, unknown>;
      return response({
        checkpoint: checkpoint({
          version: 1,
          cursor_ciphertext: requestBody.p_next_cursor_ciphertext,
          pending_watermark: "2026-11-28T00:30:00.123456+00:00",
        }),
        counts: { created: 1, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
        duplicate_page: false,
      });
    });

    const result = await store(fetcher).persistPageAtomically({
      scope,
      expectedVersion: 0,
      pageFingerprint: "cd".repeat(32),
      receipt: {
        httpStatus: 200,
        externalRequestId: "onyx-request-123",
        responseSha256: "ef".repeat(32),
      },
      records: [record],
      nextCursor: rawCursor,
      pendingWatermark: record.sourceUpdatedAt,
      completedWatermark: null,
      completed: false,
    });

    expect(new URL(requestedUrl).pathname).toBe("/rest/v1/rpc/persist_erp_sync_page_atomically");
    expect(result).toMatchObject({
      checkpoint: {
        version: 1,
        cursor: rawCursor,
        pendingWatermark: "2026-11-28T00:30:00.123456+00:00",
        completedWatermark: null,
      },
      counts: { created: 1, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
      duplicatePage: false,
    });
    expect(requestBody.p_next_cursor_ciphertext).not.toBe(rawCursor);
    expect(String(requestBody.p_next_cursor_ciphertext)).toMatch(/^v1:/);
    expect(String(requestBody.p_next_cursor_ciphertext)).not.toContain(rawCursor);
    expect(requestBody.p_records).toEqual([{
      external_id: record.externalId,
      source_updated_at: record.sourceUpdatedAt,
      idempotency_key: record.idempotencyKey,
      fields: record.fields,
    }]);
    expect(JSON.stringify(requestBody)).not.toContain("companyExternalId");
    expect(JSON.stringify(requestBody)).not.toContain(SERVICE_ROLE_KEY);
  });

  it("treats a re-encrypted replay as the same page and returns the committed cursor", async () => {
    const ciphertexts: string[] = [];
    const rawCursor = "opaque-cursor-after-lost-response";
    const fetcher = vi.fn(async (_input: string | URL | Request, init?: RequestInit) => {
      const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
      const ciphertext = String(body.p_next_cursor_ciphertext);
      ciphertexts.push(ciphertext);
      return response({
        checkpoint: checkpoint({
          version: 1,
          cursor_ciphertext: ciphertexts[0],
          pending_watermark: "2026-11-28T00:30:00Z",
        }),
        counts: ciphertexts.length === 1
          ? { created: 1, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 }
          : { created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
        duplicate_page: ciphertexts.length > 1,
      });
    });
    const checkpointStore = store(fetcher);
    const input = {
      scope,
      expectedVersion: 0,
      pageFingerprint: "a1".repeat(32),
      receipt: { httpStatus: 200, externalRequestId: "same-page", responseSha256: "a2".repeat(32) },
      records: [record],
      nextCursor: rawCursor,
      pendingWatermark: record.sourceUpdatedAt,
      completedWatermark: null,
      completed: false,
    };

    const first = await checkpointStore.persistPageAtomically(input);
    const replay = await checkpointStore.persistPageAtomically(input);

    expect(ciphertexts).toHaveLength(2);
    expect(ciphertexts[0]).not.toBe(ciphertexts[1]);
    expect(first.duplicatePage).toBe(false);
    expect(replay.duplicatePage).toBe(true);
    expect(replay.checkpoint.version).toBe(1);
    expect(replay.checkpoint.cursor).toBe(rawCursor);
    expect(replay.counts).toEqual({ created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 });
  });

  it("decrypts the database cursor on reload without exposing ciphertext to the sync runner", async () => {
    const firstStore = store(vi.fn(async (_input: string | URL | Request, init?: RequestInit) => {
      const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
      return response({
        checkpoint: checkpoint({
          version: 1,
          cursor_ciphertext: body.p_next_cursor_ciphertext,
          pending_watermark: "2026-11-28T00:30:00Z",
        }),
        counts: { created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
        duplicate_page: false,
      });
    }));
    const saved = await firstStore.persistPageAtomically({
      scope,
      expectedVersion: 0,
      pageFingerprint: "12".repeat(32),
      receipt: { httpStatus: 200, externalRequestId: null, responseSha256: "34".repeat(32) },
      records: [],
      nextCursor: "opaque-cursor-from-provider",
      pendingWatermark: "2026-11-28T00:30:00Z",
      completedWatermark: null,
      completed: false,
    });

    let storedCiphertext: string | null = null;
    const reloadStore = store(vi.fn(async (_input: string | URL | Request) => {
      return response(checkpoint({
        version: saved.checkpoint.version,
        cursor_ciphertext: storedCiphertext,
        pending_watermark: saved.checkpoint.pendingWatermark,
      }));
    }));
    // Re-encrypt through a second deterministic observation of the persisted RPC payload.
    const captureStore = store(vi.fn(async (_input: string | URL | Request, init?: RequestInit) => {
      const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
      storedCiphertext = String(body.p_next_cursor_ciphertext);
      return response({
        checkpoint: checkpoint({ version: 1, cursor_ciphertext: storedCiphertext }),
        counts: { created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
        duplicate_page: false,
      });
    }));
    await captureStore.persistPageAtomically({
      scope,
      expectedVersion: 0,
      pageFingerprint: "56".repeat(32),
      receipt: { httpStatus: 200, externalRequestId: null, responseSha256: "78".repeat(32) },
      records: [],
      nextCursor: "opaque-cursor-from-provider",
      pendingWatermark: null,
      completedWatermark: null,
      completed: false,
    });

    const loaded = await reloadStore.loadCheckpoint(scope);
    expect(loaded.cursor).toBe("opaque-cursor-from-provider");
    expect(loaded.cursor).not.toBe(storedCiphertext);
  });

  it("resets only the expired cursor and preserves the last completed watermark", async () => {
    const fetcher = vi.fn(async (_input: string | URL | Request, _init?: RequestInit) => response({
      version: 5,
      cursor_ciphertext: null,
      pending_watermark: null,
      completed_watermark: "2026-11-27T22:00:00+00:00",
    }));
    const result = await store(fetcher).resetExpiredCursor({ scope, expectedVersion: 4 });
    expect(result).toEqual({
      version: 5,
      cursor: null,
      pendingWatermark: null,
      completedWatermark: "2026-11-27T22:00:00+00:00",
    });
    const body = JSON.parse(String(fetcher.mock.calls[0][1]?.body)) as Record<string, unknown>;
    expect(new URL(String(fetcher.mock.calls[0][0])).pathname).toBe("/rest/v1/rpc/reset_erp_sync_expired_cursor");
    expect(body.p_expected_version).toBe(4);
    expect(body).not.toHaveProperty("p_cursor");
  });

  it("fails a stalled checkpoint RPC at its configured timeout and remains safely retryable", async () => {
    const fetcher = vi.fn((_input: string | URL | Request, init?: RequestInit) => {
      const signal = init?.signal;
      return new Promise<Response>((_resolve, reject) => {
        if (signal?.aborted) {
          reject(new Error("aborted"));
          return;
        }
        signal?.addEventListener("abort", () => reject(new Error("aborted")), { once: true });
      });
    });
    const caught = await store(fetcher, { rpcTimeoutMs: 100 }).loadCheckpoint(scope)
      .catch((error: unknown) => error);

    expect(caught).toMatchObject({ code: "ERP_STORE_TIMEOUT", retryable: true });
    expect(fetcher).toHaveBeenCalledTimes(1);
  });

  it("applies the checkpoint RPC timeout while streaming the response body", async () => {
    const fetcher = vi.fn(async (_input: string | URL | Request, init?: RequestInit) => {
      const signal = init?.signal;
      const body = new ReadableStream<Uint8Array>({
        start(controller) {
          controller.enqueue(new TextEncoder().encode("["));
          signal?.addEventListener("abort", () => controller.error(new Error("aborted")), { once: true });
        },
      });
      return new Response(body, { status: 200 });
    });
    const caught = await store(fetcher, { rpcTimeoutMs: 100 }).loadCheckpoint(scope)
      .catch((error: unknown) => error);

    expect(caught).toMatchObject({ code: "ERP_STORE_TIMEOUT", retryable: true });
    expect(fetcher).toHaveBeenCalledTimes(1);
  });

  it("rejects an oversized checkpoint RPC response before parsing its payload", async () => {
    const fetcher = vi.fn(async () => new Response("x".repeat(1025), {
      status: 200,
      headers: { "content-type": "application/json" },
    }));

    await expect(store(fetcher, { maxRpcResponseBytes: 1024 }).loadCheckpoint(scope))
      .rejects.toMatchObject({ code: "ERP_STORE_RESPONSE_TOO_LARGE" });
    expect(fetcher).toHaveBeenCalledTimes(1);
  });

  it("propagates a capped PostgREST Retry-After delay without exposing response metadata", async () => {
    const fetcher = vi.fn(async () => new Response(JSON.stringify({
      message: "rate limited",
    }), {
      status: 429,
      headers: {
        "content-type": "application/json",
        "retry-after": "90",
        "x-internal-debug": "must-not-be-forwarded",
      },
    }));
    const caught = await store(fetcher).loadCheckpoint(scope).catch((error: unknown) => error);

    expect(caught).toMatchObject({
      code: "ERP_STORE_RATE_LIMITED",
      retryable: true,
      retryAfterMs: 30_000,
    });
    expect(caught instanceof Error ? caught.message : String(caught))
      .not.toContain("must-not-be-forwarded");
  });

  it("maps transaction conflicts to retryable safe errors without returning provider or database messages", async () => {
    const fetcher = vi.fn(async () => response({
      code: "40001",
      message: "secret-bearing internal database error",
    }, 400));
    const result = store(fetcher).loadCheckpoint(scope);
    await expect(result).rejects.toMatchObject({
      code: "ERP_CHECKPOINT_CONFLICT",
      retryable: true,
    });
    const caught = await result.catch((error: unknown) => error);
    expect(caught instanceof Error ? caught.message : String(caught)).not.toContain("secret-bearing");
  });

  it("loads a bounded tenant-scoped preview using only approved canonical fields", async () => {
    let requestUrl = "";
    let requestBody: Record<string, unknown> = {};
    const fetcher = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
      requestUrl = String(input);
      requestBody = JSON.parse(String(init?.body)) as Record<string, unknown>;
      return response({
        records: [{
          external_id: "ERP-PRODUCT-001",
          source_updated_at: "2026-11-28T00:30:00Z",
          fields: { item_code: "000125", name: "منتج مرحلي", barcode: null },
          last_disposition: "created",
          last_disposition_reason: null,
        }],
        total: 25,
        limit: 10,
        offset: 5,
        checkpoint_version: 3,
        has_cursor: false,
        pending_watermark: null,
        completed_watermark: "2026-11-28T00:30:00Z",
      });
    });

    const result = await store(fetcher).listStagedRecords({ scope, limit: 10, offset: 5 });
    expect(new URL(requestUrl).pathname).toBe("/rest/v1/rpc/list_erp_sync_staged_records");
    expect(requestBody).toMatchObject({
      p_organization_id: scope.organizationId,
      p_provider: "onyx_pro",
      p_object_type: "products",
      p_limit: 10,
      p_offset: 5,
    });
    expect(result).toEqual({
      records: [{
        externalId: "ERP-PRODUCT-001",
        sourceUpdatedAt: "2026-11-28T00:30:00Z",
        fields: { item_code: "000125", name: "منتج مرحلي", barcode: null },
        lastDisposition: "created",
        lastDispositionReason: null,
      }],
      total: 25,
      limit: 10,
      offset: 5,
      checkpointVersion: 3,
      hasCursor: false,
      pendingWatermark: null,
      completedWatermark: "2026-11-28T00:30:00Z",
    });
    expect(JSON.stringify(result)).not.toContain("idempotency_key");
    expect(JSON.stringify(result)).not.toContain("cursor_ciphertext");
  });

  it("rejects unsafe or nested fields in a staged preview even if the database response is malformed", async () => {
    const fetcher = vi.fn(async () => response({
      records: [{
        external_id: "ERP-PRODUCT-002",
        source_updated_at: "2026-11-28T00:30:00Z",
        fields: { item_code: "000126", supplier_cost: "10.00" },
        last_disposition: "created",
      }],
      total: 1,
      limit: 20,
      offset: 0,
      checkpoint_version: 1,
      has_cursor: false,
      pending_watermark: null,
      completed_watermark: null,
    }));
    await expect(store(fetcher).listStagedRecords({ scope }))
      .rejects.toMatchObject({ code: "ERP_STAGING_PREVIEW_UNSAFE_FIELD" });
  });

  it("rejects unbounded staged preview pagination before making an RPC call", async () => {
    const fetcher = vi.fn(async () => response({}));
    await expect(store(fetcher).listStagedRecords({ scope, limit: 51 }))
      .rejects.toMatchObject({ code: "INVALID_ERP_PREVIEW_LIMIT" });
    await expect(store(fetcher).listStagedRecords({ scope, limit: 10, offset: 5001 }))
      .rejects.toMatchObject({ code: "INVALID_ERP_PREVIEW_LIMIT" });
    expect(fetcher).not.toHaveBeenCalled();
  });

  it("rejects a valid ciphertext transplanted from a different tenant scope", async () => {
    let ciphertext: string | null = null;
    const sourceStore = store(vi.fn(async (_input: string | URL | Request, init?: RequestInit) => {
      const body = JSON.parse(String(init?.body)) as Record<string, unknown>;
      ciphertext = String(body.p_next_cursor_ciphertext);
      return response({
        checkpoint: checkpoint({ version: 1, cursor_ciphertext: ciphertext }),
        counts: { created: 0, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
        duplicate_page: false,
      });
    }));
    await sourceStore.persistPageAtomically({
      scope,
      expectedVersion: 0,
      pageFingerprint: "91".repeat(32),
      receipt: { httpStatus: 200, externalRequestId: null, responseSha256: "92".repeat(32) },
      records: [],
      nextCursor: "tenant-a-private-cursor",
      pendingWatermark: "2026-11-28T00:30:00Z",
      completedWatermark: null,
      completed: false,
    });

    const otherTenantScope = {
      ...scope,
      organizationId: "8e1c5de2-35e0-4bfa-98e7-1c8e5b4f2b7a",
    };
    const destinationStore = store(vi.fn(async () => response(checkpoint({
      version: 1,
      cursor_ciphertext: ciphertext,
      pending_watermark: "2026-11-28T00:30:00Z",
    }))));
    await expect(destinationStore.loadCheckpoint(otherTenantScope))
      .rejects.toMatchObject({ code: "ERP_CURSOR_DECRYPT_FAILED" });
  });

  it("reads scoped checkpoint status with bounded receipt and failure history without exposing cursor material", async () => {
    let requestedUrl = "";
    let requestBody: Record<string, unknown> = {};
    const fetcher = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
      requestedUrl = String(input);
      requestBody = JSON.parse(String(init?.body)) as Record<string, unknown>;
      return response({
        state: "complete",
        checkpoint_version: 3,
        has_cursor: false,
        pending_watermark: null,
        completed_watermark: "2026-11-28T00:30:00Z",
        last_successful_read_at: "2026-11-28T00:31:00Z",
        receipts: {
          records: [{
            page_number: 1,
            http_status: 200,
            has_next_cursor: false,
            records_received: 2,
            counts: { created: 2, updated: 0, unchanged: 0, rejected: 0, conflicted: 0 },
            completed: true,
            committed_version: 3,
            recorded_at: "2026-11-28T00:31:00Z",
            pending_watermark: null,
            completed_watermark: "2026-11-28T00:30:00Z",
          }],
          total: 1,
          limit: 10,
          offset: 0,
          checkpoint_version: 3,
          has_cursor: false,
        },
        failures: {
          records: [{
            error_code: "ERP_PROVIDER_NOT_CONFIGURED",
            http_status: 503,
            retryable: false,
            recorded_at: "2026-11-28T00:20:00Z",
          }],
          total: 1,
          limit: 10,
          offset: 0,
        },
      });
    });

    const result = await store(fetcher).getSyncStatus({ scope, limit: 10, offset: 0 });
    expect(new URL(requestedUrl).pathname).toBe("/rest/v1/rpc/get_erp_sync_scope_status");
    expect(requestBody).toMatchObject({
      p_organization_id: scope.organizationId,
      p_provider: scope.provider,
      p_company_external_id: scope.companyExternalId,
      p_branch_external_id: scope.branchExternalId,
      p_warehouse_external_id: scope.warehouseExternalId,
      p_currency_code: scope.currencyCode,
      p_object_type: scope.objectType,
      p_limit: 10,
      p_offset: 0,
    });
    expect(result).toMatchObject({
      state: "complete",
      checkpointVersion: 3,
      hasCursor: false,
      completedWatermark: "2026-11-28T00:30:00Z",
      lastSuccessfulReadAt: "2026-11-28T00:31:00Z",
      receipts: { total: 1, records: [{ pageNumber: 1, recordsReceived: 2 }] },
      failures: { total: 1, records: [{ errorCode: "ERP_PROVIDER_NOT_CONFIGURED", httpStatus: 503, retryable: false }] },
    });
    expect(JSON.stringify(result)).not.toContain("cursor_ciphertext");
    expect(JSON.stringify(result)).not.toContain("access_token");
    expect(JSON.stringify(result)).not.toContain("raw_payload");
    expect(JSON.stringify(requestBody)).not.toContain(SERVICE_ROLE_KEY);
  });

  it("records only redacted failure metadata through the service-role RPC", async () => {
    let requestedUrl = "";
    let requestBody: Record<string, unknown> = {};
    const failureId = "9a2d4f7c-0e1b-4a5c-9d8e-123456789abc";
    const fetcher = vi.fn(async (input: string | URL | Request, init?: RequestInit) => {
      requestedUrl = String(input);
      requestBody = JSON.parse(String(init?.body)) as Record<string, unknown>;
      return response(failureId);
    });

    await store(fetcher).recordSyncFailure({
      scope,
      errorCode: "ERP_PROVIDER_NOT_CONFIGURED",
      httpStatus: 503,
      retryable: false,
    });
    expect(new URL(requestedUrl).pathname).toBe("/rest/v1/rpc/record_erp_sync_failure");
    expect(requestBody).toMatchObject({
      p_organization_id: scope.organizationId,
      p_provider: scope.provider,
      p_company_external_id: scope.companyExternalId,
      p_branch_external_id: scope.branchExternalId,
      p_warehouse_external_id: scope.warehouseExternalId,
      p_currency_code: scope.currencyCode,
      p_object_type: scope.objectType,
      p_error_code: "ERP_PROVIDER_NOT_CONFIGURED",
      p_http_status: 503,
      p_retryable: false,
    });
    expect(Object.keys(requestBody).sort()).toEqual([
      "p_branch_external_id", "p_company_external_id", "p_currency_code", "p_error_code",
      "p_http_status", "p_object_type", "p_organization_id", "p_provider",
      "p_retryable", "p_scope_key", "p_warehouse_external_id",
    ].sort());
  });

  it("rejects invalid failure metadata and unbounded status pagination before an RPC", async () => {
    const fetcher = vi.fn(async () => response({}));
    const checkpointStore = store(fetcher);
    await expect(checkpointStore.getSyncStatus({ scope, limit: 51 }))
      .rejects.toMatchObject({ code: "INVALID_ERP_STATUS_LIMIT" });
    await expect(checkpointStore.getSyncStatus({ scope, offset: 5001 }))
      .rejects.toMatchObject({ code: "INVALID_ERP_STATUS_LIMIT" });
    await expect(checkpointStore.recordSyncFailure({
      scope, errorCode: "unsafe failure text", httpStatus: 500, retryable: true,
    })).rejects.toMatchObject({ code: "INVALID_ERP_FAILURE_INPUT" });
    await expect(checkpointStore.recordSyncFailure({
      scope, errorCode: "ERP_SYNC_FAILED", httpStatus: 200, retryable: true,
    })).rejects.toMatchObject({ code: "INVALID_ERP_FAILURE_INPUT" });
    expect(fetcher).not.toHaveBeenCalled();
  });

  it("fails closed when the stored cursor is tampered or encrypted with a different key", async () => {
    const fetcher = vi.fn(async () => response(checkpoint({
      version: 2,
      cursor_ciphertext: "v1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
      pending_watermark: "2026-11-28T00:30:00Z",
    })));
    await expect(store(fetcher).loadCheckpoint(scope))
      .rejects.toMatchObject({ code: "ERP_CURSOR_DECRYPT_FAILED" });
  });
});
