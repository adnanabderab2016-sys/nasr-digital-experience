import { createFileRoute } from '@tanstack/react-router';
import { createBackendClient } from '@/lib/backend/runtime-client';
import { canAccessCommerceService } from '@/lib/backend/service-access';

const SERVICES = new Set(['product-image-upload', 'async-export-worker', 'async-export-download', 'ai-gateway', 'erp-read-sync', 'outbox-worker']);
function fail(status: number, error: string) {
  return Response.json({ error }, { status, headers: { 'cache-control': 'private, no-store', 'x-content-type-options': 'nosniff' } });
}
export const Route = createFileRoute('/api/public/commerce/$service')({
  server: { handlers: {
    POST: async ({ request, params }) => {
      if (!SERVICES.has(params.service)) return fail(404, 'unknown_service');
      const url = process.env['SUPABASE_URL'];
      const key = process.env['SUPABASE_PUBLISHABLE_KEY'];
      if (!url || !key) return fail(503, 'service_not_configured');
      const token = /^Bearer\s+([^\s]+)$/i.exec(request.headers.get('authorization') ?? '')?.[1];
      if (!token || token.length > 8192) return fail(401, 'unauthorized');
      const user = createBackendClient(url, key, { global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false, autoRefreshToken: false } });
      const identity = await user.auth.getUser(token);
      if (identity.error || !identity.data.user) return fail(401, 'unauthorized');
      const profile = await user.from('profiles').select('id,is_active').eq('auth_user_id', identity.data.user.id).maybeSingle();
      if (profile.error || !profile.data?.is_active) return fail(403, 'active_profile_required');
      const roleRows = await user.from('user_roles').select('role').eq('profile_id', profile.data.id).limit(50);
      if (roleRows.error || !canAccessCommerceService(params.service, (roleRows.data ?? []).map(row => String(row.role)))) return fail(403, 'forbidden');
      // Read private configuration only after verifying the caller and its service-specific role.
      const env: Record<string, string | undefined> = {
        SUPABASE_URL: url, SUPABASE_ANON_KEY: key, SUPABASE_PUBLISHABLE_KEY: key,
        SUPABASE_SERVICE_ROLE_KEY: process.env['SUPABASE_SERVICE_ROLE_KEY'],
        OUTBOX_WORKER_SECRET: process.env['OUTBOX_WORKER_SECRET'] ?? process.env['LOVABLE_CRON_SECRET'],
        ASYNC_EXPORT_WORKER_SECRET: process.env['ASYNC_EXPORT_WORKER_SECRET'],
        ERP_SYNC_ALLOWED_ORIGINS: new URL(request.url).origin,
        ERP_CURSOR_ENCRYPTION_KEY: process.env['ERP_CURSOR_ENCRYPTION_KEY'],
      };
      for (const prefix of ['AI_GEMINI', 'AI_OPENAI_COMPATIBLE']) for (const suffix of ['API_KEY', 'INPUT_COST_PER_1K', 'OUTPUT_COST_PER_1K']) env[`${prefix}_${suffix}`] = process.env[`${prefix}_${suffix}`];
      for (const prefix of ['ONYX_PRO', 'AL_MUTAKAMEL']) for (const suffix of ['ORGANIZATION_ID', 'ALLOWED_SCOPES_JSON', 'API_BASE_URL', 'API_TOKEN', 'API_ALLOWED_HOSTS', 'READ_CONTRACTS_JSON', 'LICENSE_CONFIRMED', 'ENDPOINT_CONFIRMED', 'SANDBOX_AVAILABLE', 'API_TOKEN_HEADER', 'API_TOKEN_PREFIX']) env[`${prefix}_${suffix}`] = process.env[`${prefix}_${suffix}`];
      try {
        if (params.service === 'product-image-upload') {
          const { createProductImageService } = await import('@/lib/backend/product-image-upload/service.server');
          const origin = new URL(request.url); origin.protocol = 'https:';
          return await createProductImageService(env, origin.origin)(request);
        }
        if (params.service === 'async-export-worker') {
          const { createExportWorkerService } = await import('@/lib/backend/async-export-worker/service.server');
          return await createExportWorkerService(env)(request);
        }
        if (params.service === 'async-export-download') {
          const { createExportDownloadService } = await import('@/lib/backend/async-export-download/service.server');
          return await createExportDownloadService(env)(request);
        }
        if (params.service === 'ai-gateway') {
          const { createAiService } = await import('@/lib/backend/ai-gateway/service.server');
          return await createAiService(env)(request);
        }
        if (params.service === 'erp-read-sync') {
          const { createErpService } = await import('@/lib/backend/erp-read-sync/service.server');
          return await createErpService(env)(request);
        }
        const { createOutboxService } = await import('@/lib/backend/outbox-worker/service.server');
        const headers = new Headers(request.headers);
        headers.set('x-outbox-worker-secret', env['OUTBOX_WORKER_SECRET'] ?? '');
        return await createOutboxService(env)(new Request(request, { headers }));
      } catch {
        return fail(503, 'service_unavailable');
      }
    },
  } },
});
