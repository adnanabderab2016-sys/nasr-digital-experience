import { createBackendClient as createClient } from "@/lib/backend/runtime-client";
import { readBoundedTextBody } from "../_shared/bounded-body.ts";
import { createOutboxWorkerHandler } from "./handler.ts";

type WorkerRuntime = {
  env: { get(name: string): string | undefined };
  serve(handler: (request: Request) => Response | Promise<Response>): void;
};

export function createOutboxService(env: Record<string, string | undefined>) {

return createOutboxWorkerHandler({
  getEnv: (name) => env[name],
  readBody: (request) => readBoundedTextBody(
    request.body,
    4096,
    request.headers.get("content-length"),
  ),
  createClient: (url, serviceKey) => {
    const client = createClient(url, serviceKey, {
      auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
    });
    return {
      rpc: async (procedure, parameters) => {
        // RPC names are selected by this worker; generated Supabase function types are unavailable here.
        const result = await client.rpc(procedure as never, parameters as never);
        return { data: result.data, error: result.error };
      },
    };
  },
  createId: () => crypto.randomUUID(),
  logError: (message, context) => console.error(message, context),
});

}
