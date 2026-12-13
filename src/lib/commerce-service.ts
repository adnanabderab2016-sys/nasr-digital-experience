import { supabase } from '@/lib/supabase';

export type CommerceService = 'product-image-upload' | 'async-export-worker' | 'async-export-download' | 'ai-gateway' | 'erp-read-sync' | 'outbox-worker';
export async function invokeCommerceService(service: CommerceService, options: { body?: unknown; headers?: Record<string, string> } = {}): Promise<{ data: Record<string, unknown> | null; error: Error | null }> {
  try {
    const { data: session, error } = await supabase.auth.getSession();
    if (error || !session.session?.access_token) return { data: null, error: new Error('يجب تسجيل الدخول لإتمام العملية.') };
    const headers = new Headers(options.headers);
    headers.set('authorization', `Bearer ${session.session.access_token}`);
    const binary = options.body instanceof Blob;
    if (!binary) headers.set('content-type', 'application/json');
    const response = await fetch(`/api/public/commerce/${service}`, {
      method: 'POST', headers,
      body: binary ? options.body as Blob : JSON.stringify(options.body ?? {}),
    });
    const payload: unknown = await response.json();
    const data = payload && typeof payload === 'object' && !Array.isArray(payload) ? payload as Record<string, unknown> : null;
    return { data, error: response.ok ? null : new Error('تعذر إتمام العملية. تحقق من صلاحيات الحساب وإعداد الخدمة.') };
  } catch {
    return { data: null, error: new Error('تعذر الاتصال بالخدمة؛ حاول مجددًا.') };
  }
}
