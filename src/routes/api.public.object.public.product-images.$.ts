import { createFileRoute } from '@tanstack/react-router';
import { createBackendClient } from '@/lib/backend/runtime-client';
import { isValidProductImageObjectPath } from '@/lib/product-image-security';

export const Route = createFileRoute('/api/public/object/public/product-images/$')({
  server: { handlers: {
    GET: async ({ request, params }) => {
      const path = params._splat ?? '';
      const [organizationId, productId] = path.split('/');
      if (!organizationId || !productId || !isValidProductImageObjectPath(path, organizationId, productId)) return new Response(null, { status: 404 });
      const url = process.env['SUPABASE_URL']; const key = process.env['SUPABASE_PUBLISHABLE_KEY'];
      if (!url || !key) return new Response(null, { status: 503 });
      // The public projection itself decides whether the product is published.
      const guest = createBackendClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
      const catalog = await guest.rpc('get_storefront_catalog_page', { p_search: '', p_category_id: null, p_page: 1, p_page_size: 1, p_available_only: false, p_brand_id: null, p_unit: null, p_price_displayable_only: false, p_product_id: productId });
      const items = catalog.data && typeof catalog.data === 'object' ? catalog.data.items : null;
      let visible = !catalog.error && Array.isArray(items) && items.some(item => item.id === productId);
      const token = /^Bearer\s+([^\s]+)$/i.exec(request.headers.get('authorization') ?? '')?.[1];
      if (!visible && token) {
        const staff = createBackendClient(url, key, { global: { headers: { Authorization: `Bearer ${token}` } }, auth: { persistSession: false, autoRefreshToken: false } });
        const identity = await staff.auth.getUser(token);
        if (!identity.error && identity.data.user) {
          const scope = await staff.rpc('get_current_tenant_context');
          visible = !scope.error && scope.data?.is_staff === true && scope.data?.organization_id === organizationId;
        }
      }
      if (!visible) return new Response(null, { status: 404, headers: { 'cache-control': 'no-store' } });
      const { supabaseAdmin } = await import('@/integrations/supabase/client.server');
      const product = await supabaseAdmin.from('products').select('image_url,organization_id').eq('id', productId).eq('organization_id', organizationId).maybeSingle();
      const marker = '/object/public/product-images/' + path;
      let linked = !product.error && product.data?.image_url?.endsWith(marker) === true;
      if (!linked) {
        const gallery = await supabaseAdmin.from('product_media').select('url').eq('product_id', productId).limit(8);
        linked = !gallery.error && (gallery.data ?? []).some(item => item.url.endsWith(marker));
      }
      if (!linked) return new Response(null, { status: 404 });
      const file = await supabaseAdmin.storage.from('product-images').download(path);
      if (file.error || !file.data) return new Response(null, { status: 404 });
      return new Response(file.data, { headers: { 'content-type': 'image/webp', 'cache-control': 'private, max-age=60', 'x-content-type-options': 'nosniff' } });
    },
  } },
});
