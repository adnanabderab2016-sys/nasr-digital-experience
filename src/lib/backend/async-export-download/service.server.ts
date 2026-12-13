import { createBackendClient as createClient } from "@/lib/backend/runtime-client";
import {
  createAsyncExportDownloadHandler,
  type AsyncExportDownloadAdminClient,
  type AsyncExportDownloadUserClient,
} from "../_shared/async-export-download-handler.ts";

type Runtime = {
  env: { get(name: string): string | undefined };
  serve(handler: (request: Request) => Response | Promise<Response>): void;
};

export function createExportDownloadService(env: Record<string, string | undefined>) {

function getRuntimeEnv(name: string): string | undefined {
  return env[name];
}

function createDownloadUserClient(
  url: string,
  anonKey: string,
  token: string,
): AsyncExportDownloadUserClient {
  const user = createClient(url, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
    global: { headers: { Authorization: "Bearer " + token } },
  });
  return {
    auth: { getUser: (accessToken) => user.auth.getUser(accessToken) },
    getMyAsyncExportDownload: async (jobId) => {
      const { data, error } = await user.rpc("get_my_async_export_download", { p_job_id: jobId });
      return { data, error };
    },
  };
}

function createDownloadAdminClient(
  url: string,
  serviceKey: string,
): AsyncExportDownloadAdminClient {
  const admin = createClient(url, serviceKey, {
    auth: { persistSession: false, autoRefreshToken: false, detectSessionInUrl: false },
  });
  return {
    createSignedUrl: async (artifactPath, expiresInSeconds, fileName) => {
      const { data, error } = await admin.storage
        .from("async-export-artifacts")
        .createSignedUrl(artifactPath, expiresInSeconds, { download: fileName });
      return { data, error };
    },
  };
}

return createAsyncExportDownloadHandler({
  getEnv: getRuntimeEnv,
  createUserClient: createDownloadUserClient,
  createAdminClient: createDownloadAdminClient,
});

}
