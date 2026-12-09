import { recordAdminRuntimeErrorEvent } from "@/lib/admin-runtime-error-log";

type RuntimeErrorContext = {
  boundary?: string;
};

/**
 * Provider-neutral browser diagnostics.
 *
 * Only a bounded error class, an allowlisted boundary key and an HTTP status
 * are persisted. Messages, stack traces, URLs, tokens, customer data and
 * arbitrary context values are never sent to the diagnostic store.
 */
export function reportRuntimeError(error: unknown, context: RuntimeErrorContext = {}) {
  if (typeof window === "undefined") return;

  const errorName =
    error instanceof Error
      ? error.name
      : error instanceof Response
        ? "ResponseError"
        : "UnknownError";
  const httpStatus = error instanceof Response ? error.status : undefined;
  const boundary =
    typeof context.boundary === "string"
      ? context.boundary.slice(0, 80)
      : undefined;

  // The ingestion helper deliberately swallows its own errors to prevent a recursive logging loop.
  void recordAdminRuntimeErrorEvent({ errorName, httpStatus, boundary });

  console.error("[Aghbari] Runtime error", {
    errorName,
    ...(httpStatus !== undefined ? { httpStatus } : {}),
    ...(boundary ? { boundary } : {}),
  });
}
