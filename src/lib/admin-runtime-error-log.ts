import { supabase } from "@/lib/supabase";

export const ADMIN_RUNTIME_ERROR_PAGE_SIZE = 50;

export type AdminRuntimeErrorEvent = {
  id: string;
  error_name: string;
  boundary: string | null;
  http_status: number | null;
  source: "BROWSER";
  created_at: string;
};

export type AdminRuntimeErrorPage = {
  items: AdminRuntimeErrorEvent[];
  total: number;
  limit: number;
  offset: number;
};

export type RuntimeErrorEventInput = {
  errorName: string;
  boundary?: string;
  httpStatus?: number;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function isSafeErrorName(value: unknown): value is string {
  return typeof value === "string" && /^[A-Za-z][A-Za-z0-9_.-]{0,63}$/.test(value);
}

function parseRuntimeErrorEvent(value: unknown): AdminRuntimeErrorEvent {
  if (
    !isRecord(value) ||
    typeof value.id !== "string" ||
    !isSafeErrorName(value.error_name) ||
    !(value.boundary === null || (
      typeof value.boundary === "string" &&
      /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,79}$/.test(value.boundary)
    )) ||
    !(value.http_status === null || (
      typeof value.http_status === "number" &&
      Number.isInteger(value.http_status) &&
      value.http_status >= 100 &&
      value.http_status <= 599
    )) ||
    value.source !== "BROWSER" ||
    typeof value.created_at !== "string" ||
    !Number.isFinite(Date.parse(value.created_at))
  ) {
    throw new Error("استجابة سجل الأخطاء لا تطابق عقد البيانات الآمن.");
  }

  return {
    id: value.id,
    error_name: value.error_name,
    boundary: value.boundary,
    http_status: value.http_status,
    source: "BROWSER",
    created_at: value.created_at,
  };
}

export async function fetchAdminRuntimeErrorEvents(input: {
  limit?: number;
  offset?: number;
  errorName?: string | null;
} = {}): Promise<AdminRuntimeErrorPage> {
  const limit = input.limit ?? ADMIN_RUNTIME_ERROR_PAGE_SIZE;
  const offset = input.offset ?? 0;

  if (!Number.isInteger(limit) || limit < 1 || limit > 100 ||
      !Number.isInteger(offset) || offset < 0 || offset > 10000) {
    throw new Error("حدود صفحة سجل الأخطاء غير صالحة.");
  }
  if (input.errorName && !isSafeErrorName(input.errorName)) {
    throw new Error("مرشح نوع الخطأ غير صالح.");
  }

  const { data, error } = await supabase.rpc("list_admin_runtime_error_events", {
    p_limit: limit,
    p_offset: offset,
    p_error_name: input.errorName ?? null,
  });

  if (error) {
    if (error.code === "42501") {
      throw new Error("قراءة سجل الأخطاء متاحة لمدير المؤسسة ومدير النظام فقط.");
    }
    throw new Error("تعذر تحميل سجل الأخطاء من المصدر الدائم. حاول التحديث.");
  }

  if (
    !isRecord(data) ||
    !Array.isArray(data.items) ||
    typeof data.total !== "number" ||
    !Number.isSafeInteger(data.total) ||
    data.total < 0 ||
    data.limit !== limit ||
    data.offset !== offset
  ) {
    throw new Error("استجابة سجل الأخطاء لا تطابق عقد الصفحة الآمن.");
  }

  const items = data.items.map(parseRuntimeErrorEvent);
  if (items.length > limit || items.length > data.total) {
    throw new Error("عدد سجلات الأخطاء لا يطابق حدود الصفحة.");
  }

  return { items, total: data.total, limit, offset };
}

/**
 * Send metadata only. The error message, stack, route, query string, request
 * body, identifiers and arbitrary context never cross the browser boundary.
 * Failures are swallowed to avoid a recursive diagnostics loop.
 */
export async function recordAdminRuntimeErrorEvent(input: RuntimeErrorEventInput): Promise<boolean> {
  if (typeof window === "undefined") return false;

  const eventKey = globalThis.crypto?.randomUUID?.();
  if (!eventKey) return false;

  const errorName = isSafeErrorName(input.errorName) ? input.errorName : "UnknownError";
  const boundary = typeof input.boundary === "string" &&
    /^[A-Za-z0-9][A-Za-z0-9_.:-]{0,79}$/.test(input.boundary)
    ? input.boundary
    : null;
  const httpStatus = typeof input.httpStatus === "number" &&
    Number.isInteger(input.httpStatus) &&
    input.httpStatus >= 100 &&
    input.httpStatus <= 599
    ? input.httpStatus
    : null;

  try {
    const { data, error } = await supabase.rpc("record_admin_runtime_error_event", {
      p_event_key: eventKey,
      p_error_name: errorName,
      p_boundary: boundary,
      p_http_status: httpStatus,
    });
    if (error || !isRecord(data)) return false;
    return data.accepted === true;
  } catch {
    return false;
  }
}
