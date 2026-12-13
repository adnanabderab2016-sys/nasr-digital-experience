import { createClient, type SupabaseClientOptions } from '@supabase/supabase-js';

/** Request-scoped clients support both JWT and opaque Cloud keys. */
export function createBackendClient(url: string, key: string, options: SupabaseClientOptions<'public'> = {}) {
  const suppliedFetch = options.global?.fetch ?? fetch;
  return createClient(url, key, {
    ...options,
    global: {
      ...options.global,
      fetch: (input, init) => {
        const headers = new Headers(input instanceof Request ? input.headers : undefined);
        new Headers(init?.headers).forEach((value, name) => headers.set(name, value));
        if (key.startsWith('sb_') && headers.get('authorization') === `Bearer ${key}`) headers.delete('authorization');
        headers.set('apikey', key);
        return suppliedFetch(input, { ...init, headers });
      },
    },
  });
}
