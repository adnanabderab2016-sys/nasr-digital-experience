-- SOURCE: 20261020170000_finance_document_issuer_identity.sql
CREATE OR REPLACE FUNCTION public.get_finance_document_print_options(p_limit integer DEFAULT 500)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid;
  v_cc bigint; v_ic bigint; v_mc bigint;
  v_customers jsonb; v_invoices jsonb; v_memos jsonb; v_organization_name text;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance()
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to list printable customer documents';
  END IF;
  SELECT NULLIF(pg_catalog.btrim(o.name),'') INTO v_organization_name
    FROM public.organizations o
   WHERE o.id=v_org AND o.is_active;
  IF v_organization_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='active organization identity is unavailable for financial printing';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='finance print option limit must be between 1 and 500';
  END IF;
  SELECT count(*) INTO v_cc FROM public.customers c WHERE c.organization_id=v_org;
  SELECT count(*) INTO v_ic FROM public.customer_invoices i WHERE i.organization_id=v_org;
  SELECT count(*) INTO v_mc FROM public.customer_return_credit_memos m WHERE m.organization_id=v_org AND m.status IN ('draft','posted');
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',c.id,'customer_code',c.customer_code,'business_name',c.business_name,'contact_name',c.contact_name)
    ORDER BY c.business_name,c.customer_code,c.id),'[]'::jsonb) INTO v_customers
    FROM (SELECT c.id,c.customer_code,c.business_name,c.contact_name FROM public.customers c
      WHERE c.organization_id=v_org ORDER BY c.business_name,c.customer_code,c.id LIMIT p_limit) c;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',i.id,'invoice_number',i.invoice_number,'customer_id',i.customer_id,
    'customer_name',COALESCE(NULLIF(btrim(c.business_name),''),NULLIF(btrim(c.contact_name),''),i.customer_id::text),
    'status',i.status,'issued_at',i.issued_at,'currency',i.currency) ORDER BY i.issued_at DESC,i.id),'[]'::jsonb) INTO v_invoices
    FROM (SELECT i.id,i.invoice_number,i.customer_id,i.status,i.issued_at,i.currency FROM public.customer_invoices i
      WHERE i.organization_id=v_org ORDER BY i.issued_at DESC,i.id LIMIT p_limit) i
    JOIN public.customers c ON c.id=i.customer_id AND c.organization_id=v_org;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',m.id,'memo_number',m.memo_number,'customer_id',m.customer_id,
    'customer_name',COALESCE(NULLIF(btrim(c.business_name),''),NULLIF(btrim(c.contact_name),''),m.customer_id::text),
    'invoice_number',i.invoice_number,'status',m.status,'created_at',m.created_at,'currency',m.currency,'total_amount',m.total_amount::text)
    ORDER BY m.created_at DESC,m.id),'[]'::jsonb) INTO v_memos
    FROM (SELECT m.id,m.memo_number,m.customer_id,m.invoice_id,m.status,m.created_at,m.currency,m.total_amount
      FROM public.customer_return_credit_memos m WHERE m.organization_id=v_org AND m.status IN ('draft','posted')
      ORDER BY m.created_at DESC,m.id LIMIT p_limit) m
    JOIN public.customers c ON c.id=m.customer_id AND c.organization_id=v_org
    JOIN public.customer_invoices i ON i.id=m.invoice_id AND i.organization_id=v_org;
  RETURN jsonb_build_object('organization_name',v_organization_name,'customers',v_customers,'customers_has_more',v_cc>p_limit,
    'invoices',v_invoices,'invoices_has_more',v_ic>p_limit,'credit_memos',v_memos,'credit_memos_has_more',v_mc>p_limit,'limit',p_limit);
END;$function$;
REVOKE ALL ON FUNCTION public.get_finance_document_print_options(integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_finance_document_print_options(integer) TO authenticated;
COMMENT ON FUNCTION public.get_finance_document_print_options(integer) IS
  'Tenant-scoped finance print selectors and persisted issuer organization identity for active admin, manager and accountant profiles.';

-- SOURCE: 20261020180000_import_job_request_idempotency.sql
CREATE TABLE IF NOT EXISTS public.import_job_request_keys (
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  request_key uuid NOT NULL,
  request_payload jsonb NOT NULL CHECK (pg_catalog.jsonb_typeof(request_payload) = 'object'),
  import_job_id uuid REFERENCES public.import_jobs(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  PRIMARY KEY (organization_id, actor_profile_id, request_key),
  UNIQUE (import_job_id)
);
GRANT ALL ON TABLE public."import_job_request_keys" TO service_role;
ALTER TABLE public.import_job_request_keys ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.import_job_request_keys FROM PUBLIC, anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION public.create_import_job_idempotent(
  p_request_key uuid,
  p_file_name text,
  p_file_hash text,
  p_file_size bigint,
  p_job_type text,
  p_profile_id uuid DEFAULT NULL,
  p_period_key text DEFAULT NULL,
  p_source_system text DEFAULT 'manual',
  p_intent text DEFAULT 'new_version'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_payload jsonb;
  v_claimed_key uuid;
  v_existing public.import_job_request_keys%ROWTYPE;
  v_job jsonb;
  v_job_id uuid;
  v_period_key text := NULLIF(pg_catalog.left(COALESCE(p_period_key, ''), 120), '');
  v_source_system text := pg_catalog.left(COALESCE(NULLIF(p_source_system, ''), 'manual'), 80);
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'إذن استيراد البيانات مطلوب';
  END IF;
  IF p_request_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'مفتاح محاولة الاستيراد مطلوب';
  END IF;
  IF COALESCE(p_intent, '') NOT IN ('replace', 'merge', 'new_version') THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'نية استيراد غير صالحة';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles AS p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'المؤسسة المرتبطة بالحساب غير صالحة';
  END IF;

  -- Match the canonical create_import_job normalization contract. The nested RPC
  -- remains the single owner of profile validation/defaulting and job creation.
  v_payload := pg_catalog.jsonb_build_object(
    'file_name', p_file_name,
    'file_hash', p_file_hash,
    'file_size', p_file_size,
    'job_type', p_job_type,
    'requested_profile_id', p_profile_id,
    'period_key', v_period_key,
    'source_system', v_source_system,
    'intent', p_intent
  );

  INSERT INTO public.import_job_request_keys (
    organization_id, actor_profile_id, request_key, request_payload
  )
  VALUES (v_org, v_actor, p_request_key, v_payload)
  ON CONFLICT (organization_id, actor_profile_id, request_key) DO NOTHING
  RETURNING request_key INTO v_claimed_key;

  IF v_claimed_key IS NULL THEN
    -- A concurrent insert for the same scoped key waits on the unique constraint;
    -- after it commits, lock/read the completed claim and return its original job.
    SELECT k.* INTO v_existing
      FROM public.import_job_request_keys AS k
     WHERE k.organization_id = v_org
       AND k.actor_profile_id = v_actor
       AND k.request_key = p_request_key
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '40001',
        MESSAGE = 'تعذر حسم مفتاح محاولة الاستيراد؛ أعد المحاولة بالمفتاح نفسه';
    END IF;
    IF v_existing.request_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'مفتاح محاولة الاستيراد مستخدم لعملية أو حمولة مختلفة';
    END IF;
    IF v_existing.import_job_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '40001',
        MESSAGE = 'محاولة الاستيراد لم تكتمل؛ أعد المحاولة بالمفتاح نفسه';
    END IF;
    SELECT pg_catalog.to_jsonb(j) INTO v_job
      FROM public.import_jobs AS j
     WHERE j.id = v_existing.import_job_id
       AND j.organization_id = v_org
       AND j.created_by = v_actor;
    IF v_job IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '40001',
        MESSAGE = 'تعذر استرجاع دفعة الاستيراد المرتبطة بمفتاح المحاولة';
    END IF;
    RETURN v_job;
  END IF;

  -- This call creates the job and resolves the current import profile atomically
  -- inside the same transaction as the request-key claim.
  v_job := public.create_import_job(
    p_file_name,
    p_file_hash,
    p_file_size,
    p_job_type,
    p_profile_id,
    v_period_key,
    v_source_system
  );
  v_job_id := (v_job ->> 'id')::uuid;
  IF v_job_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001',
      MESSAGE = 'تعذر إنشاء دفعة الاستيراد';
  END IF;

  UPDATE public.import_job_request_keys
     SET import_job_id = v_job_id
   WHERE organization_id = v_org
     AND actor_profile_id = v_actor
     AND request_key = p_request_key
     AND request_payload = v_payload
     AND import_job_id IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'تعذر تثبيت دفعة الاستيراد لمفتاح المحاولة';
  END IF;

  RETURN v_job;
END;
$function$;
REVOKE ALL ON FUNCTION public.create_import_job_idempotent(uuid,text,text,bigint,text,uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_import_job_idempotent(uuid,text,text,bigint,text,uuid,text,text,text) TO authenticated;
COMMENT ON TABLE public.import_job_request_keys IS
  'Private organization/profile-scoped request idempotency for import-job creation. File identity and deliberate duplicate-action intent remain separate.';
COMMENT ON FUNCTION public.create_import_job_idempotent(uuid,text,text,bigint,text,uuid,text,text,text) IS
  'Atomically claims an actor-scoped request key, delegates canonical job creation, and replays the same job for identical retries.';

-- SOURCE: 20261020200000_storefront_saved_products.sql
CREATE TABLE IF NOT EXISTS public.storefront_saved_products (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT storefront_saved_products_one_per_profile_product
    UNIQUE (organization_id, profile_id, product_id)
);
GRANT ALL ON TABLE public."storefront_saved_products" TO service_role;
ALTER TABLE public.storefront_saved_products ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.storefront_saved_products FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.list_storefront_saved_products()
RETURNS uuid[]
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '28000', MESSAGE = 'Authentication required';
  END IF;

  SELECT p.id, p.organization_id
    INTO v_profile_id, v_organization_id
  FROM public.profiles AS p
  WHERE p.auth_user_id = auth.uid()
    AND p.is_active = true
  LIMIT 1;

  IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active tenant profile is required';
  END IF;

  RETURN COALESCE(
    ARRAY(
      SELECT s.product_id
      FROM public.storefront_saved_products AS s
      JOIN public.products AS p
        ON p.id = s.product_id
       AND p.organization_id = v_organization_id
       AND p.status = 'active'
      WHERE s.organization_id = v_organization_id
        AND s.profile_id = v_profile_id
      ORDER BY s.created_at DESC, s.product_id
    ),
    ARRAY[]::uuid[]
  );
END
$function$;
REVOKE ALL ON FUNCTION public.list_storefront_saved_products() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.list_storefront_saved_products() TO authenticated;
CREATE OR REPLACE FUNCTION public.set_storefront_saved_product(
  p_product_id uuid,
  p_saved boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
  v_changed boolean := false;
  v_rows integer := 0;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '28000', MESSAGE = 'Authentication required';
  END IF;
  IF p_product_id IS NULL OR p_saved IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Product and saved state are required';
  END IF;

  SELECT p.id, p.organization_id
    INTO v_profile_id, v_organization_id
  FROM public.profiles AS p
  WHERE p.auth_user_id = auth.uid()
    AND p.is_active = true
  LIMIT 1;

  IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active tenant profile is required';
  END IF;

  IF p_saved THEN
    IF NOT EXISTS (
      SELECT 1
      FROM public.products AS p
      WHERE p.id = p_product_id
        AND p.organization_id = v_organization_id
        AND p.status = 'active'
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Product is not available in this storefront tenant';
    END IF;

    INSERT INTO public.storefront_saved_products(organization_id, profile_id, product_id)
    VALUES (v_organization_id, v_profile_id, p_product_id)
    ON CONFLICT (organization_id, profile_id, product_id) DO NOTHING;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    v_changed := v_rows > 0;

    IF v_changed THEN
      INSERT INTO public.audit_logs(organization_id, actor_id, action, entity_type, entity_id, old_value, new_value)
      VALUES (
        v_organization_id, v_profile_id, 'storefront.saved_product.added',
        'storefront_saved_product', p_product_id,
        jsonb_build_object('saved', false), jsonb_build_object('saved', true)
      );
    END IF;
  ELSE
    DELETE FROM public.storefront_saved_products
    WHERE organization_id = v_organization_id
      AND profile_id = v_profile_id
      AND product_id = p_product_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    v_changed := v_rows > 0;

    IF v_changed THEN
      INSERT INTO public.audit_logs(organization_id, actor_id, action, entity_type, entity_id, old_value, new_value)
      VALUES (
        v_organization_id, v_profile_id, 'storefront.saved_product.removed',
        'storefront_saved_product', p_product_id,
        jsonb_build_object('saved', true), jsonb_build_object('saved', false)
      );
    END IF;
  END IF;

  RETURN jsonb_build_object('product_id', p_product_id, 'saved', p_saved, 'changed', v_changed);
END
$function$;
REVOKE ALL ON FUNCTION public.set_storefront_saved_product(uuid, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_storefront_saved_product(uuid, boolean) TO authenticated;

-- SOURCE: 20261020210000_customer_persistent_cart.sql
CREATE TABLE public.customer_carts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'checked_out', 'abandoned')),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  UNIQUE (id, organization_id)
);
GRANT ALL ON TABLE public."customer_carts" TO service_role;
CREATE UNIQUE INDEX customer_carts_one_active_profile_idx
  ON public.customer_carts(organization_id, profile_id)
  WHERE status = 'active';
CREATE TABLE public.customer_cart_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  cart_id uuid NOT NULL,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  quantity integer NOT NULL CHECK (quantity BETWEEN 1 AND 10000),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  UNIQUE (cart_id, product_id),
  FOREIGN KEY (cart_id, organization_id)
    REFERENCES public.customer_carts(id, organization_id) ON DELETE CASCADE
);
GRANT ALL ON TABLE public."customer_cart_items" TO service_role;
CREATE INDEX customer_cart_items_profile_lookup_idx
  ON public.customer_cart_items(organization_id, cart_id, created_at, product_id);
ALTER TABLE public.customer_carts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_cart_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_carts, public.customer_cart_items FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_cart()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_cart_id uuid;
  v_updated_at timestamptz;
  v_items jsonb := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role = 'customer'
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org AND p.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active customer profile required for persistent cart';
  END IF;

  SELECT c.id, c.updated_at
    INTO v_cart_id, v_updated_at
    FROM public.customer_carts AS c
   WHERE c.organization_id = v_org
     AND c.profile_id = v_actor
     AND c.status = 'active'
   LIMIT 1;

  IF v_cart_id IS NOT NULL THEN
    SELECT coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'product_id', i.product_id,
          'quantity', i.quantity
        ) ORDER BY i.created_at, i.product_id
      ),
      '[]'::jsonb
    )
      INTO v_items
      FROM public.customer_cart_items AS i
      JOIN public.products AS p
        ON p.id = i.product_id
       AND p.organization_id = v_org
       AND p.status = 'active'
     WHERE i.organization_id = v_org
       AND i.cart_id = v_cart_id;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'items', coalesce(v_items, '[]'::jsonb),
    'updated_at', v_updated_at
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.sync_customer_cart(p_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_item jsonb;
  v_product_id uuid;
  v_quantity integer;
  v_seen uuid[] := ARRAY[]::uuid[];
  v_validated jsonb := '[]'::jsonb;
  v_cart_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role = 'customer'
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org AND p.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active customer profile required for persistent cart';
  END IF;

  IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_items) > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'cart must be an array of at most 100 product lines';
  END IF;

  -- Validate every line before touching the stored cart. Reject client-supplied price fields,
  -- duplicate IDs, malformed quantities and products outside this active tenant catalog.
  FOR v_item IN
    SELECT entry.value
      FROM pg_catalog.jsonb_array_elements(p_items) AS entry(value)
  LOOP
    IF pg_catalog.jsonb_typeof(v_item) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'each cart line must be an object';
    END IF;

    IF (v_item - ARRAY['product_id', 'quantity']::text[]) <> '{}'::jsonb
       OR NOT (v_item ? 'product_id')
       OR NOT (v_item ? 'quantity') THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'each cart line must contain only product_id and quantity';
    END IF;

    BEGIN
      v_product_id := (v_item ->> 'product_id')::uuid;
      IF (v_item ->> 'quantity') !~ '^[0-9]{1,5}$' THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid cart quantity';
      END IF;
      v_quantity := (v_item ->> 'quantity')::integer;
    EXCEPTION
      WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        RAISE EXCEPTION USING ERRCODE = '22023',
          MESSAGE = 'cart product ID or quantity is malformed';
    END;

    IF v_quantity < 1 OR v_quantity > 10000 THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'cart quantity must be between 1 and 10000';
    END IF;
    IF v_product_id = ANY(v_seen) THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'duplicate product lines must be normalized before cart sync';
    END IF;
    v_seen := pg_catalog.array_append(v_seen, v_product_id);

    IF NOT EXISTS (
      SELECT 1 FROM public.products AS p
       WHERE p.id = v_product_id
         AND p.organization_id = v_org
         AND p.status = 'active'
    ) THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002',
        MESSAGE = 'Product is not available in this storefront tenant';
    END IF;

    v_validated := v_validated || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('product_id', v_product_id, 'quantity', v_quantity)
    );
  END LOOP;

  -- Clearing a never-created cart is a no-op; do not create empty server rows.
  IF pg_catalog.jsonb_array_length(v_validated) = 0 THEN
    SELECT c.id INTO v_cart_id
      FROM public.customer_carts AS c
     WHERE c.organization_id = v_org
       AND c.profile_id = v_actor
       AND c.status = 'active'
     FOR UPDATE;

    IF v_cart_id IS NULL THEN
      RETURN pg_catalog.jsonb_build_object('items', '[]'::jsonb, 'updated_at', NULL);
    END IF;
  ELSE
    -- The partial unique index serializes concurrent first-time cart creation.
    INSERT INTO public.customer_carts(organization_id, profile_id, status)
    VALUES (v_org, v_actor, 'active')
    ON CONFLICT (organization_id, profile_id) WHERE status = 'active'
    DO UPDATE SET updated_at = pg_catalog.now()
    RETURNING id INTO v_cart_id;
  END IF;

  -- One row lock covers delete+insert so parallel syncs cannot produce duplicate or mixed line sets.
  PERFORM 1 FROM public.customer_carts AS c
   WHERE c.id = v_cart_id AND c.organization_id = v_org
   FOR UPDATE;

  DELETE FROM public.customer_cart_items AS i
   WHERE i.organization_id = v_org AND i.cart_id = v_cart_id;

  FOR v_item IN
    SELECT entry.value
      FROM pg_catalog.jsonb_array_elements(v_validated) AS entry(value)
  LOOP
    INSERT INTO public.customer_cart_items(
      organization_id, cart_id, product_id, quantity
    )
    VALUES (
      v_org,
      v_cart_id,
      (v_item ->> 'product_id')::uuid,
      (v_item ->> 'quantity')::integer
    );
  END LOOP;

  UPDATE public.customer_carts
     SET updated_at = pg_catalog.now()
   WHERE id = v_cart_id AND organization_id = v_org;

  RETURN public.get_customer_cart();
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_cart() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.sync_customer_cart(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_cart() TO authenticated;
GRANT EXECUTE ON FUNCTION public.sync_customer_cart(jsonb) TO authenticated;
COMMENT ON TABLE public.customer_carts IS
  'Private profile-scoped customer cart. Client access is RPC-only; no authoritative prices or totals are persisted.';
COMMENT ON TABLE public.customer_cart_items IS
  'Private tenant-scoped product IDs and quantities for cross-device customer cart continuity.';
COMMENT ON FUNCTION public.get_customer_cart() IS
  'Returns only active same-tenant product IDs and quantities for the authenticated customer profile; no prices or totals.';
COMMENT ON FUNCTION public.sync_customer_cart(jsonb) IS
  'Atomically replaces the authenticated customer cart after strict tenant/product/quantity validation; concurrent calls serialize at the cart row.';

-- SOURCE: 20261020220000_staff_catalog_commands.sql
CREATE OR REPLACE FUNCTION public.create_admin_catalog_category(
  p_name text,
  p_parent_id uuid DEFAULT NULL,
  p_code text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_name text := pg_catalog.btrim(coalesce(p_name, ''));
  v_code text := NULLIF(pg_catalog.btrim(coalesce(p_code, '')), '');
  v_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN('admin','manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  IF pg_catalog.length(v_name) < 1 OR pg_catalog.length(v_name) > 100
     OR (v_code IS NOT NULL AND pg_catalog.length(v_code) > 64) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'category name/code length is invalid';
  END IF;

  IF p_parent_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.categories AS parent
    WHERE parent.id = p_parent_id AND parent.organization_id = o
      AND parent.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'active parent category not found in organization';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(o::text || ':cat:' ||
      coalesce(p_parent_id::text, 'root') || ':' ||
      pg_catalog.lower(v_name), 0)
  );

  SELECT c.id INTO v_id
  FROM public.categories AS c
  WHERE c.organization_id = o
    AND c.parent_id IS NOT DISTINCT FROM p_parent_id
    AND pg_catalog.lower(pg_catalog.btrim(c.name)) = pg_catalog.lower(v_name)
    AND c.is_active = true
  ORDER BY c.id
  LIMIT 1
  FOR UPDATE;

  IF v_id IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object('id', v_id, 'name', v_name, 'created', false);
  END IF;

  INSERT INTO public.categories(organization_id, parent_id, name, code, is_active)
  VALUES (o, p_parent_id, v_name, v_code, true)
  RETURNING id INTO v_id;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    o, v_actor, 'catalog.category_created', 'category', v_id,
    '{}'::jsonb,
    pg_catalog.jsonb_build_object('name', v_name, 'parent_id', p_parent_id, 'code', v_code)
  );

  RETURN pg_catalog.jsonb_build_object('id', v_id, 'name', v_name, 'created', true);
END
$function$;
CREATE OR REPLACE FUNCTION public.save_admin_catalog_product(
  p_product_id uuid,
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_allowed_fields text[] := ARRAY[
    'name', 'item_code', 'barcode', 'unit', 'description', 'category_id',
    'base_price', 'price_wholesale_of_wholesale', 'price_wholesale', 'price_retail',
    'status', 'expected_base_price', 'expected_price_wholesale_of_wholesale',
    'expected_price_wholesale', 'expected_price_retail'
  ]::text[];
  v_unsupported_fields text;
  v_name text;
  v_item_code text;
  v_barcode text;
  v_unit text;
  v_description text;
  v_status text;
  v_category_id uuid;
  v_base_price numeric;
  v_vip_price numeric;
  v_wholesale_price numeric;
  v_retail_price numeric;
  v_expected_base_price numeric;
  v_expected_vip_price numeric;
  v_expected_wholesale_price numeric;
  v_expected_retail_price numeric;
  v_old public.products%ROWTYPE;
  v_created boolean := p_product_id IS NULL;
  v_product_id uuid;
  v_before jsonb;
  v_after jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN('admin','manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  IF p_payload IS NULL OR pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog payload must be a JSON object';
  END IF;

  -- Enumerate keys explicitly instead of relying on jsonb subtraction. The DETAIL
  -- records the exact rejected key(s), making allowlist failures diagnosable.
  SELECT pg_catalog.string_agg(k.key_name, ', ' ORDER BY k.key_name)
    INTO v_unsupported_fields
  FROM pg_catalog.jsonb_object_keys(p_payload) AS k(key_name)
  WHERE NOT (k.key_name = ANY (v_allowed_fields));

  IF v_unsupported_fields IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog payload contains unsupported fields',
      DETAIL = 'unsupported fields: ' || v_unsupported_fields;
  END IF;

  IF pg_catalog.jsonb_typeof(p_payload->'name') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(p_payload->'item_code') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(p_payload->'unit') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(p_payload->'base_price') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'price_wholesale_of_wholesale') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'price_wholesale') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'price_retail') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'status') IS DISTINCT FROM 'string'
     OR NOT (p_payload ? 'barcode')
     OR NOT (p_payload ? 'description')
     OR NOT (p_payload ? 'category_id')
     OR (pg_catalog.jsonb_typeof(p_payload->'barcode') IS DISTINCT FROM 'string'
         AND pg_catalog.jsonb_typeof(p_payload->'barcode') IS DISTINCT FROM 'null')
     OR (pg_catalog.jsonb_typeof(p_payload->'description') IS DISTINCT FROM 'string'
         AND pg_catalog.jsonb_typeof(p_payload->'description') IS DISTINCT FROM 'null')
     OR (pg_catalog.jsonb_typeof(p_payload->'category_id') IS DISTINCT FROM 'string'
         AND pg_catalog.jsonb_typeof(p_payload->'category_id') IS DISTINCT FROM 'null') THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog payload is missing required fields or has invalid types';
  END IF;

  IF v_created AND (
       p_payload ? 'expected_base_price'
       OR p_payload ? 'expected_price_wholesale_of_wholesale'
       OR p_payload ? 'expected_price_wholesale'
       OR p_payload ? 'expected_price_retail'
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'expected price values are only valid when editing an existing product';
  END IF;

  IF NOT v_created AND (
       pg_catalog.jsonb_typeof(p_payload->'expected_base_price') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload->'expected_price_wholesale_of_wholesale') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload->'expected_price_wholesale') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload->'expected_price_retail') IS DISTINCT FROM 'number'
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product edit requires expected price values';
  END IF;

  v_name := pg_catalog.btrim(p_payload->>'name');
  v_item_code := pg_catalog.upper(pg_catalog.btrim(p_payload->>'item_code'));
  v_barcode := NULLIF(pg_catalog.btrim(p_payload->>'barcode'), '');
  v_unit := pg_catalog.btrim(p_payload->>'unit');
  v_description := NULLIF(pg_catalog.btrim(p_payload->>'description'), '');
  v_status := p_payload->>'status';

  BEGIN
    v_base_price := (p_payload->>'base_price')::numeric;
    v_vip_price := (p_payload->>'price_wholesale_of_wholesale')::numeric;
    v_wholesale_price := (p_payload->>'price_wholesale')::numeric;
    v_retail_price := (p_payload->>'price_retail')::numeric;
    IF p_payload->'category_id' <> 'null'::jsonb THEN
      v_category_id := (p_payload->>'category_id')::uuid;
    END IF;
    IF NOT v_created THEN
      v_expected_base_price := (p_payload->>'expected_base_price')::numeric;
      v_expected_vip_price := (p_payload->>'expected_price_wholesale_of_wholesale')::numeric;
      v_expected_wholesale_price := (p_payload->>'expected_price_wholesale')::numeric;
      v_expected_retail_price := (p_payload->>'expected_price_retail')::numeric;
    END IF;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog category or price is malformed';
  END;

  IF pg_catalog.length(v_name) < 1 OR pg_catalog.length(v_name) > 200
     OR pg_catalog.length(v_item_code) < 1 OR pg_catalog.length(v_item_code) > 100
     OR pg_catalog.length(v_unit) < 1 OR pg_catalog.length(v_unit) > 40
     OR (v_barcode IS NOT NULL AND pg_catalog.length(v_barcode) > 100)
     OR (v_description IS NOT NULL AND pg_catalog.length(v_description) > 2000)
     OR v_status NOT IN ('active', 'inactive')
     OR v_base_price IS NULL OR v_vip_price IS NULL OR v_wholesale_price IS NULL OR v_retail_price IS NULL
     OR v_base_price::text IN ('NaN', 'Infinity', '-Infinity')
     OR v_vip_price::text IN ('NaN', 'Infinity', '-Infinity')
     OR v_wholesale_price::text IN ('NaN', 'Infinity', '-Infinity')
     OR v_retail_price::text IN ('NaN', 'Infinity', '-Infinity')
     OR least(v_base_price, v_vip_price, v_wholesale_price, v_retail_price) < 0
     OR greatest(v_base_price, v_vip_price, v_wholesale_price, v_retail_price) > 999999999999
     OR v_base_price <> pg_catalog.round(v_base_price, 2)
     OR v_vip_price <> pg_catalog.round(v_vip_price, 2)
     OR v_wholesale_price <> pg_catalog.round(v_wholesale_price, 2)
     OR v_retail_price <> pg_catalog.round(v_retail_price, 2) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog fields or prices are invalid';
  END IF;

  IF v_category_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.categories AS c
    WHERE c.id = v_category_id AND c.organization_id = o AND c.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'active category not found in organization';
  END IF;

  IF NOT v_created THEN
    SELECT p.* INTO v_old
    FROM public.products AS p
    WHERE p.id = p_product_id AND p.organization_id = o
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002',
        MESSAGE = 'product not found in organization';
    END IF;

    v_before := pg_catalog.jsonb_build_object(
      'name', v_old.name, 'item_code', v_old.item_code, 'barcode', v_old.barcode,
      'unit', v_old.unit, 'description', v_old.description,
      'category_id', v_old.category_id, 'status', v_old.status
    );

    UPDATE public.products
       SET name = v_name,
           item_code = v_item_code,
           barcode = v_barcode,
           unit = v_unit,
           description = v_description,
           category_id = v_category_id,
           status = v_status,
           updated_at = pg_catalog.now()
     WHERE id = p_product_id AND organization_id = o;

    v_product_id := p_product_id;
  ELSE
    INSERT INTO public.products(
      organization_id, category_id, name, item_code, barcode, description, unit, status
    )
    VALUES (
      o, v_category_id, v_name, v_item_code, v_barcode, v_description, v_unit, v_status
    )
    RETURNING id INTO v_product_id;

    v_before := '{}'::jsonb;
  END IF;

  -- Use the established price-grid contract for both creation and edits. The
  -- price-grid RPC alone performs optimistic concurrency checks, writes base_price
  -- plus public.product_prices tiers, and records price-change audit events.
  IF v_created THEN
    SELECT g.base_price, g.price_wholesale_of_wholesale, g.price_wholesale, g.price_retail
      INTO v_expected_base_price, v_expected_vip_price, v_expected_wholesale_price, v_expected_retail_price
    FROM public.get_admin_product_price_grid() AS g
    WHERE g.id = v_product_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002',
        MESSAGE = 'new product is missing from the admin price grid';
    END IF;
  END IF;

  BEGIN
    PERFORM public.save_product_price_grid(
      pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', v_product_id,
          'expected_base_price', v_expected_base_price,
          'expected_price_wholesale_of_wholesale', v_expected_vip_price,
          'expected_price_wholesale', v_expected_wholesale_price,
          'expected_price_retail', v_expected_retail_price,
          'base_price', v_base_price,
          'price_wholesale_of_wholesale', v_vip_price,
          'price_wholesale', v_wholesale_price,
          'price_retail', v_retail_price
        )
      )
    );
  EXCEPTION WHEN SQLSTATE '40001' THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'product prices changed after the form opened; reload before saving';
  END;

  v_after := pg_catalog.jsonb_build_object(
    'name', v_name, 'item_code', v_item_code, 'barcode', v_barcode,
    'unit', v_unit, 'description', v_description,
    'category_id', v_category_id, 'status', v_status
  );

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    o, v_actor,
    CASE WHEN v_created THEN 'catalog.product_created' ELSE 'catalog.product_updated' END,
    'product', v_product_id, v_before, v_after
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_product_id, 'status', v_status, 'created', v_created
  );
END
$function$;
CREATE OR REPLACE FUNCTION public.archive_admin_catalog_product(p_product_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_old public.products%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN('admin','manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  SELECT p.* INTO v_old
  FROM public.products AS p
  WHERE p.id = p_product_id AND p.organization_id = o
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'product not found in organization';
  END IF;

  IF v_old.status <> 'inactive' THEN
    UPDATE public.products
       SET status='inactive', updated_at = pg_catalog.now()
     WHERE id = p_product_id AND organization_id = o;

    INSERT INTO public.audit_logs(
      organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
    ) VALUES (
      o, v_actor, 'catalog.product_archived', 'product', p_product_id,
      pg_catalog.jsonb_build_object('status', v_old.status),
      pg_catalog.jsonb_build_object('status', 'inactive')
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object('id', p_product_id, 'status', 'inactive', 'archived', true);
END
$function$;
CREATE OR REPLACE FUNCTION public.archive_admin_catalog_category(p_category_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_old public.categories%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN('admin','manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  SELECT c.* INTO v_old
  FROM public.categories AS c
  WHERE c.id = p_category_id AND c.organization_id = o
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'category not found in organization';
  END IF;

  IF EXISTS (
       SELECT 1 FROM public.products AS p
       WHERE p.organization_id = o AND p.category_id = p_category_id AND p.status = 'active'
     )
     OR EXISTS (
       SELECT 1 FROM public.categories AS child
       WHERE child.organization_id = o AND child.parent_id = p_category_id AND child.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '23503',
      MESSAGE = 'category has active products or child categories; reassign or archive them first';
  END IF;

  IF v_old.is_active THEN
    UPDATE public.categories SET is_active = false
    WHERE id = p_category_id AND organization_id = o;

    INSERT INTO public.audit_logs(
      organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
    ) VALUES (
      o, v_actor, 'catalog.category_archived', 'category', p_category_id,
      pg_catalog.jsonb_build_object('name', v_old.name, 'code', v_old.code, 'is_active', true),
      pg_catalog.jsonb_build_object('name', v_old.name, 'code', v_old.code, 'is_active', false)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object('id', p_category_id, 'is_active', false, 'archived', true);
END
$function$;
REVOKE ALL ON FUNCTION public.create_admin_catalog_category(text,uuid,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.create_admin_catalog_category(text,uuid,text) FROM authenticated;
REVOKE ALL ON FUNCTION public.save_admin_catalog_product(uuid,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.save_admin_catalog_product(uuid,jsonb) FROM authenticated;
REVOKE ALL ON FUNCTION public.archive_admin_catalog_product(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.archive_admin_catalog_product(uuid) FROM authenticated;
REVOKE ALL ON FUNCTION public.archive_admin_catalog_category(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.archive_admin_catalog_category(uuid) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.create_admin_catalog_category(text, uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.save_admin_catalog_product(uuid, jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.archive_admin_catalog_product(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.archive_admin_catalog_category(uuid) TO authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.categories FROM authenticated;
REVOKE UPDATE, DELETE ON TABLE public.products FROM authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.product_prices FROM authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.audit_logs FROM authenticated;

-- SOURCE: 20261020230000_storefront_catalog_pagination.sql
CREATE OR REPLACE FUNCTION public.normalize_storefront_catalog_text(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path=''
AS $function$
  SELECT pg_catalog.btrim(
    pg_catalog.regexp_replace(
      pg_catalog.replace(
        pg_catalog.regexp_replace(
          pg_catalog.regexp_replace(
            coalesce(p_value,''),
            '[ًٌٍَُِّْٰۣۖۗۘۙۚۛۜ۟۠ۡۢۤۥۦۧۨ۩۪ۭ۫۬]',
            '',
            'g'
          ),
          'ـ',
          '',
          'g'
        ),
        'أ',
        'ا'
      ),
      '[إآٱ]',
      'ا',
      'g'
    )
  );
$function$;
CREATE OR REPLACE FUNCTION public.normalize_storefront_catalog_search(p_value text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SET search_path=''
AS $function$
  SELECT pg_catalog.regexp_replace(
    pg_catalog.regexp_replace(
      pg_catalog.replace(
        pg_catalog.replace(
          pg_catalog.replace(
            pg_catalog.lower(public.normalize_storefront_catalog_text(p_value)),
            'ى','ي'
          ),
          'ؤ','و'
        ),
        'ئ','ي'
      ),
      '[^[:alnum:]]+',
      ' ',
      'g'
    ),
    '[[:space:]]+',
    ' ',
    'g'
  );
$function$;
CREATE OR REPLACE FUNCTION public.storefront_catalog_token_matches(
  p_candidate text,
  p_query text
)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
STRICT
SET search_path=''
AS $function$
DECLARE
  v_i integer := 1;
  v_j integer := 1;
  v_edits integer := 0;
  v_candidate_len integer := pg_catalog.char_length(p_candidate);
  v_query_len integer := pg_catalog.char_length(p_query);
BEGIN
  IF p_candidate = '' OR p_query = '' THEN
    RETURN false;
  END IF;
  IF pg_catalog.strpos(p_candidate, p_query) > 0 THEN
    RETURN true;
  END IF;
  IF pg_catalog.abs(v_candidate_len - v_query_len) > 1 OR v_query_len < 4 THEN
    RETURN false;
  END IF;

  WHILE v_i <= v_candidate_len AND v_j <= v_query_len LOOP
    IF pg_catalog.substr(p_candidate, v_i, 1) = pg_catalog.substr(p_query, v_j, 1) THEN
      v_i := v_i + 1;
      v_j := v_j + 1;
    ELSE
      v_edits := v_edits + 1;
      IF v_edits > 1 THEN
        RETURN false;
      END IF;
      IF v_candidate_len = v_query_len THEN
        v_i := v_i + 1;
        v_j := v_j + 1;
      ELSIF v_candidate_len > v_query_len THEN
        v_i := v_i + 1;
      ELSE
        v_j := v_j + 1;
      END IF;
    END IF;
  END LOOP;

  IF v_i <= v_candidate_len OR v_j <= v_query_len THEN
    v_edits := v_edits + 1;
  END IF;
  RETURN v_edits <= 1;
END
$function$;
CREATE OR REPLACE FUNCTION public.get_storefront_catalog_page(
  p_search text DEFAULT NULL,
  p_category_id uuid DEFAULT NULL,
  p_page integer DEFAULT 1,
  p_page_size integer DEFAULT 24,
  p_available_only boolean DEFAULT false
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_context jsonb;
  v_organization_id uuid;
  v_warehouse_id uuid;
  v_is_staff boolean := false;
  v_search text;
  v_search_compact text;
  v_page integer := coalesce(p_page, 1);
  v_page_size integer := coalesce(p_page_size, 24);
  v_offset integer;
  v_total_count bigint := 0;
  v_items jsonb := '[]'::jsonb;
BEGIN
  IF v_page < 1 OR v_page > 100000
     OR v_page_size < 1 OR v_page_size > 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='catalog page must be 1..100000 and page size 1..100';
  END IF;
  IF pg_catalog.length(coalesce(p_search,'')) > 120 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='catalog search is limited to 120 characters';
  END IF;
  IF p_available_only IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='availability filter must be explicit';
  END IF;

  IF auth.uid() IS NULL THEN
    v_context := public.get_public_storefront_context();
  ELSE
    v_context := public.get_current_tenant_context();
  END IF;

  v_organization_id := nullif(v_context->>'organization_id','')::uuid;
  v_warehouse_id := nullif(v_context->>'warehouse_id','')::uuid;
  v_is_staff := coalesce(nullif(v_context->>'is_staff','')::boolean, false);

  IF v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.organizations o
    WHERE o.id = v_organization_id AND o.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active storefront organization is required';
  END IF;

  v_search := pg_catalog.btrim(public.normalize_storefront_catalog_search(p_search));
  v_search_compact := pg_catalog.regexp_replace(v_search, '[[:space:]]+', '', 'g');
  v_offset := (v_page - 1) * v_page_size;

  WITH matched AS MATERIALIZED (
    SELECT
      p.id, p.organization_id, p.category_id, p.name, p.item_code,
      p.barcode, p.description, p.unit, p.image_url, p.status, p.created_at,
      inv.id AS inventory_id,
      inv.quantity_on_hand AS inventory_quantity_on_hand,
      inv.quantity_available AS inventory_quantity_available,
      coalesce(inv.quantity_available, 0)::numeric AS quantity_available
    FROM public.products p
    LEFT JOIN LATERAL (
      SELECT ib.id, ib.quantity_on_hand, ib.quantity_available
      FROM public.inventory_balances ib
      WHERE ib.product_id = p.id
        AND ib.warehouse_id = v_warehouse_id
        AND EXISTS (
          SELECT 1
          FROM public.warehouses w
          WHERE w.id = ib.warehouse_id
            AND w.organization_id = v_organization_id
            AND w.is_active = true
        )
      ORDER BY ib.id
      LIMIT 1
    ) inv ON true
    WHERE p.organization_id = v_organization_id
      AND p.status = 'active'
      AND (p_category_id IS NULL OR p.category_id = p_category_id)
      AND (NOT p_available_only OR
        (v_warehouse_id IS NOT NULL AND coalesce(inv.quantity_available,0) > 0))
      AND (
        v_search = ''
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(p.item_code),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.barcode,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR NOT EXISTS (
          SELECT 1
          FROM pg_catalog.regexp_split_to_table(v_search, '[[:space:]]+') AS q(token)
          WHERE q.token <> ''
            AND NOT EXISTS (
              SELECT 1
              FROM pg_catalog.regexp_split_to_table(
                public.normalize_storefront_catalog_search(p.name),
                '[[:space:]]+'
              ) AS n(token)
              WHERE public.storefront_catalog_token_matches(n.token, q.token)
            )
        )
      )
  ),
  page_rows AS MATERIALIZED (
    SELECT *
    FROM matched
    ORDER BY name, id
    OFFSET v_offset
    LIMIT v_page_size
  ),
  page_prices AS (
    SELECT prices.product_id, prices.unit_price
    FROM public.get_storefront_product_prices(
      (SELECT pg_catalog.array_agg(id) FROM page_rows),
      1
    ) AS prices
  )
  SELECT
    (SELECT pg_catalog.count(*)::bigint FROM matched),
    coalesce(
      (
        SELECT pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'id', r.id,
            'organization_id', r.organization_id,
            'category_id', r.category_id,
            'name', r.name,
            'name_en', NULL,
            'item_code', r.item_code,
            'sku', NULL,
            'barcode', r.barcode,
            'brand_id', NULL,
            'unit', r.unit,
            'description', r.description,
            'image_url', r.image_url,
            'is_active', true,
            'is_featured', false,
            'sort_order', 0,
            'base_price', CASE WHEN v_is_staff THEN prices.unit_price ELSE 0 END,
            'stock_quantity', coalesce(r.inventory_quantity_on_hand,0),
            'reserved_quantity', 0,
            'min_stock_level', 0,
            'status', r.status,
            'created_at', r.created_at,
            'display_price', prices.unit_price,
            'inventory',
              CASE WHEN r.inventory_id IS NULL THEN NULL
                ELSE pg_catalog.jsonb_build_object(
                  'id', r.inventory_id,
                  'organization_id', r.organization_id,
                  'product_id', r.id,
                  'warehouse_id', v_warehouse_id,
                  'quantity_on_hand', coalesce(r.inventory_quantity_on_hand,0),
                  'quantity_available', r.quantity_available
                )
              END
          )
          ORDER BY r.name, r.id
        )
        FROM page_rows r
        JOIN page_prices prices ON prices.product_id = r.id
      ),
      '[]'::jsonb
    )
  INTO v_total_count, v_items;

  RETURN pg_catalog.jsonb_build_object(
    'page', v_page,
    'page_size', v_page_size,
    'total_count', v_total_count,
    'total_pages', CASE WHEN v_total_count = 0 THEN 0
      ELSE ((v_total_count + v_page_size - 1) / v_page_size) END,
    'items', v_items
  );
END
$function$;
REVOKE ALL ON FUNCTION public.normalize_storefront_catalog_text(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.normalize_storefront_catalog_search(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.storefront_catalog_token_matches(text, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) IS
  'Tenant-scoped server-side storefront pagination/search/filter. Returns one caller-authorized price through get_storefront_product_prices and never exposes raw tier-price columns.';

-- SOURCE: 20261020240000_async_export_jobs.sql
CREATE TABLE public.async_export_jobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  requested_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  export_type text NOT NULL CHECK (export_type = 'orders_csv'),
  filters jsonb NOT NULL CHECK (pg_catalog.jsonb_typeof(filters) = 'object'),
  idempotency_key text NOT NULL CHECK (length(idempotency_key) BETWEEN 8 AND 120),
  request_hash text NOT NULL CHECK (request_hash ~ '^[0-9a-f]{32}$'),
  status text NOT NULL DEFAULT 'queued'
    CHECK (status IN ('queued','processing','retry','ready','failed','cancelled','expired')),
  attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count BETWEEN 0 AND 5),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  lease_owner text,
  lease_expires_at timestamptz,
  artifact_path text,
  file_name text,
  content_type text,
  byte_size bigint CHECK (byte_size IS NULL OR byte_size BETWEEN 0 AND 26214400),
  sha256 text CHECK (sha256 IS NULL OR sha256 ~ '^[0-9a-f]{64}$'),
  row_count integer CHECK (row_count IS NULL OR row_count BETWEEN 0 AND 10000),
  error_code text,
  error_message text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  started_at timestamptz,
  completed_at timestamptz,
  expires_at timestamptz,
  UNIQUE (organization_id, requested_by, idempotency_key),
  CHECK (
    (status = 'processing' AND lease_owner IS NOT NULL AND lease_expires_at IS NOT NULL)
    OR
    (status <> 'processing' AND lease_owner IS NULL AND lease_expires_at IS NULL)
  ),
  CHECK (
    (status = 'ready' AND artifact_path IS NOT NULL AND file_name IS NOT NULL
      AND content_type = 'text/csv' AND byte_size IS NOT NULL AND sha256 IS NOT NULL
      AND row_count IS NOT NULL AND expires_at IS NOT NULL)
    OR status <> 'ready'
  )
);
GRANT ALL ON TABLE public."async_export_jobs" TO service_role;
CREATE INDEX async_export_jobs_claim_idx
  ON public.async_export_jobs(status, next_attempt_at, created_at, id)
  WHERE status IN ('queued','retry');
CREATE INDEX async_export_jobs_stale_lease_idx
  ON public.async_export_jobs(lease_expires_at, created_at)
  WHERE status = 'processing';
CREATE INDEX async_export_jobs_owner_idx
  ON public.async_export_jobs(organization_id, requested_by, created_at DESC);
ALTER TABLE public.async_export_jobs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.async_export_jobs FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.async_export_jobs TO service_role;
CREATE OR REPLACE FUNCTION public.request_async_export_job(
  p_export_type text,
  p_filters jsonb,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_from date;
  v_to date;
  v_filters jsonb;
  v_hash text;
  v_job public.async_export_jobs%ROWTYPE;
  v_role_allowed boolean;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated staff required for async exports';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active tenant profile required for async exports';
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.user_roles r
     WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')
  ) INTO v_role_allowed;
  IF NOT v_role_allowed THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='admin, manager or accountant role required for order exports';
  END IF;
  IF p_export_type IS DISTINCT FROM 'orders_csv' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='unsupported asynchronous export type';
  END IF;
  IF p_filters IS NULL OR pg_catalog.jsonb_typeof(p_filters) <> 'object'
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_object_keys(p_filters) AS filter_key(key)
        WHERE filter_key.key NOT IN ('date_from','date_to')
     )
     OR pg_catalog.jsonb_typeof(p_filters->'date_from') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(p_filters->'date_to') IS DISTINCT FROM 'string'
     OR coalesce(p_filters->>'date_from','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
     OR coalesce(p_filters->>'date_to','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order export requires exactly date_from and date_to in YYYY-MM-DD format';
  END IF;
  v_from := (p_filters->>'date_from')::date;
  v_to := (p_filters->>'date_to')::date;
  IF v_to < v_from OR v_to - v_from > 365 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order export date range must be ordered and no longer than 366 calendar days';
  END IF;
  IF p_idempotency_key IS NULL OR length(p_idempotency_key) NOT BETWEEN 8 AND 120
     OR p_idempotency_key !~ '^[A-Za-z0-9:_-]+$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='valid idempotency key required for export request';
  END IF;

  v_filters := pg_catalog.jsonb_build_object('date_from',v_from::text,'date_to',v_to::text);
  v_hash := pg_catalog.md5('orders_csv|' || v_filters::text);

  SELECT * INTO v_job
    FROM public.async_export_jobs j
   WHERE j.organization_id=v_org AND j.requested_by=v_actor
     AND j.idempotency_key=p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_job.request_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='idempotency key reused with different export filters';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'job_id',v_job.id,'status',v_job.status,'already_requested',true,
      'created_at',v_job.created_at
    );
  END IF;

  INSERT INTO public.async_export_jobs(
    organization_id,requested_by,export_type,filters,idempotency_key,request_hash
  ) VALUES (v_org,v_actor,p_export_type,v_filters,p_idempotency_key,v_hash)
  ON CONFLICT (organization_id,requested_by,idempotency_key) DO NOTHING
  RETURNING * INTO v_job;

  IF NOT FOUND THEN
    SELECT * INTO v_job
      FROM public.async_export_jobs j
     WHERE j.organization_id=v_org AND j.requested_by=v_actor
       AND j.idempotency_key=p_idempotency_key
     FOR UPDATE;
    IF v_job.request_hash IS DISTINCT FROM v_hash THEN
      RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='idempotency key reused with different export filters';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'job_id',v_job.id,'status',v_job.status,'already_requested',true,
      'created_at',v_job.created_at
    );
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES (
    v_org,v_actor,'async_export.queued','async_export_job',v_job.id,NULL,
    pg_catalog.jsonb_build_object('export_type',v_job.export_type,'date_from',v_from,'date_to',v_to),
    pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'job_id',v_job.id,'status',v_job.status,'already_requested',false,
    'created_at',v_job.created_at
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.list_my_async_export_jobs(p_limit integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_allowed boolean;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated staff required for export history';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles r
     WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')
  ) INTO v_allowed;
  IF v_org IS NULL OR NOT v_allowed THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='export history permission denied';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='export history limit must be between 1 and 50';
  END IF;

  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'job_id',q.id,'export_type',q.export_type,'status',q.status,
      'row_count',q.row_count,'file_name',q.file_name,'byte_size',q.byte_size,
      'error_code',q.error_code,'error_message',q.error_message,
      'created_at',q.created_at,'completed_at',q.completed_at,'expires_at',q.expires_at
    ) ORDER BY q.created_at DESC,q.id
  ),'[]'::jsonb)
    INTO v_result
    FROM (
      SELECT j.* FROM public.async_export_jobs j
       WHERE j.organization_id=v_org AND j.requested_by=v_actor
       ORDER BY j.created_at DESC,j.id LIMIT p_limit
    ) q;
  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.get_my_async_export_download(p_job_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_allowed boolean;
  v_job public.async_export_jobs%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR p_job_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='export download permission denied';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles r
     WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')
  ) INTO v_allowed;
  IF v_org IS NULL OR NOT v_allowed THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='export download permission denied';
  END IF;

  SELECT j.* INTO v_job
    FROM public.async_export_jobs j
   WHERE j.id=p_job_id AND j.organization_id=v_org AND j.requested_by=v_actor
     AND j.status='ready' AND j.expires_at > pg_catalog.now()
     AND j.artifact_path IS NOT NULL
   LIMIT 1;
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'job_id',v_job.id,'artifact_path',v_job.artifact_path,
    'file_name',v_job.file_name,'content_type',v_job.content_type,
    'expires_at',v_job.expires_at
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.cancel_my_async_export_job(p_job_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_allowed boolean;
  v_job public.async_export_jobs%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR p_job_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='export cancellation permission denied';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles r
     WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')
  ) INTO v_allowed;
  IF v_org IS NULL OR NOT v_allowed THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='export cancellation permission denied';
  END IF;

  UPDATE public.async_export_jobs j
     SET status='cancelled',updated_at=pg_catalog.now(),
         error_code=NULL,error_message=NULL
   WHERE j.id=p_job_id AND j.organization_id=v_org AND j.requested_by=v_actor
     AND j.status IN ('queued','retry')
  RETURNING * INTO v_job;
  IF FOUND THEN
    INSERT INTO public.audit_logs(
      organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
    ) VALUES (
      v_org,v_actor,'async_export.cancelled','async_export_job',v_job.id,
      pg_catalog.jsonb_build_object('status','queued'),
      pg_catalog.jsonb_build_object('status','cancelled'),pg_catalog.now()
    );
    RETURN pg_catalog.jsonb_build_object('job_id',v_job.id,'status',v_job.status,'cancelled',true);
  END IF;

  SELECT j.* INTO v_job
    FROM public.async_export_jobs j
   WHERE j.id=p_job_id AND j.organization_id=v_org AND j.requested_by=v_actor;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='export job not found';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'job_id',v_job.id,'status',v_job.status,'cancelled',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.claim_my_async_export_job(p_job_id uuid,p_worker text)
RETURNS SETOF public.async_export_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_allowed boolean;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR p_job_id IS NULL
     OR coalesce(length(btrim(p_worker)),0) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='export worker claim denied';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles r
     WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')
  ) INTO v_allowed;
  IF v_org IS NULL OR NOT v_allowed THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='export worker claim denied';
  END IF;

  UPDATE public.async_export_jobs j
     SET status=CASE WHEN j.attempt_count>=5 THEN 'failed' ELSE 'retry' END,
         lease_owner=NULL,lease_expires_at=NULL,
         next_attempt_at=CASE WHEN j.attempt_count>=5 THEN j.next_attempt_at ELSE pg_catalog.now() END,
         error_code=CASE WHEN j.attempt_count>=5 THEN 'MAX_ATTEMPTS' ELSE 'WORKER_LEASE_EXPIRED' END,
         error_message=CASE WHEN j.attempt_count>=5 THEN 'Export failed after retry limit' ELSE 'Worker lease expired; retry queued' END,
         updated_at=pg_catalog.now()
   WHERE j.id=p_job_id AND j.organization_id=v_org AND j.requested_by=v_actor
     AND j.status='processing' AND j.lease_expires_at<=pg_catalog.now();

  RETURN QUERY
  UPDATE public.async_export_jobs j
     SET status='processing',attempt_count=j.attempt_count+1,
         lease_owner=p_worker,
         lease_expires_at=pg_catalog.now()+pg_catalog.make_interval(secs=>300),
         started_at=coalesce(j.started_at,pg_catalog.now()),
         error_code=NULL,error_message=NULL,updated_at=pg_catalog.now()
   WHERE j.id=p_job_id AND j.organization_id=v_org AND j.requested_by=v_actor
     AND j.status IN ('queued','retry') AND j.next_attempt_at<=pg_catalog.now()
     AND j.attempt_count<5
  RETURNING j.*;
END;
$function$;
CREATE OR REPLACE FUNCTION public.claim_async_export_jobs(
  p_worker text,p_limit integer DEFAULT 1,p_lease_seconds integer DEFAULT 300,p_job_id uuid DEFAULT NULL
)
RETURNS SETOF public.async_export_jobs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF coalesce(pg_catalog.current_setting('request.jwt.claim.role',true),'') <> 'service_role'
     AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='async export queue requires trusted worker';
  END IF;
  IF coalesce(length(btrim(p_worker)),0) NOT BETWEEN 1 AND 120
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 10
     OR p_lease_seconds IS NULL OR p_lease_seconds < 30 OR p_lease_seconds > 900 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid async export worker lease or batch size';
  END IF;

  UPDATE public.async_export_jobs j
     SET status=CASE WHEN j.attempt_count>=5 THEN 'failed' ELSE 'retry' END,
         lease_owner=NULL,lease_expires_at=NULL,
         next_attempt_at=CASE WHEN j.attempt_count>=5 THEN j.next_attempt_at ELSE pg_catalog.now() END,
         error_code=CASE WHEN j.attempt_count>=5 THEN 'MAX_ATTEMPTS' ELSE 'WORKER_LEASE_EXPIRED' END,
         error_message=CASE WHEN j.attempt_count>=5 THEN 'Export failed after retry limit' ELSE 'Worker lease expired; retry queued' END,
         updated_at=pg_catalog.now()
   WHERE j.status='processing' AND j.lease_expires_at<=pg_catalog.now()
     AND (p_job_id IS NULL OR j.id=p_job_id);

  RETURN QUERY
  WITH picked AS (
    SELECT j.id FROM public.async_export_jobs j
     WHERE j.status IN ('queued','retry') AND j.next_attempt_at<=pg_catalog.now()
       AND j.attempt_count<5 AND (p_job_id IS NULL OR j.id=p_job_id)
     ORDER BY j.next_attempt_at,j.created_at,j.id
     FOR UPDATE SKIP LOCKED LIMIT p_limit
  )
  UPDATE public.async_export_jobs j
     SET status='processing',attempt_count=j.attempt_count+1,
         lease_owner=p_worker,
         lease_expires_at=pg_catalog.now()+pg_catalog.make_interval(secs=>p_lease_seconds),
         started_at=coalesce(j.started_at,pg_catalog.now()),
         error_code=NULL,error_message=NULL,updated_at=pg_catalog.now()
    FROM picked WHERE j.id=picked.id
  RETURNING j.*;
END;
$function$;
CREATE OR REPLACE FUNCTION public.complete_async_export_job(
  p_job_id uuid,p_worker text,p_object_path text,p_file_name text,
  p_content_type text,p_byte_size bigint,p_sha256 text,p_row_count integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_job public.async_export_jobs%ROWTYPE;
BEGIN
  IF coalesce(pg_catalog.current_setting('request.jwt.claim.role',true),'') <> 'service_role'
     AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='async export completion requires trusted worker';
  END IF;
  IF p_job_id IS NULL OR coalesce(length(btrim(p_worker)),0) NOT BETWEEN 1 AND 120
     OR p_file_name IS DISTINCT FROM 'orders.csv'
     OR p_content_type IS DISTINCT FROM 'text/csv'
     OR p_byte_size IS NULL OR p_byte_size < 1 OR p_byte_size > 26214400
     OR p_sha256 IS NULL OR p_sha256 !~ '^[0-9a-f]{64}$'
     OR p_row_count IS NULL OR p_row_count < 1 OR p_row_count > 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid asynchronous export artifact metadata';
  END IF;

  SELECT j.* INTO v_job
    FROM public.async_export_jobs j
   WHERE j.id=p_job_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='async export job not found';
  END IF;
  IF v_job.status<>'processing' OR v_job.lease_owner IS DISTINCT FROM p_worker
     OR v_job.lease_expires_at<=pg_catalog.now() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='async export worker lease mismatch';
  END IF;
  IF p_object_path IS DISTINCT FROM (v_job.organization_id::text || '/' || v_job.id::text || '/orders.csv') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='async export artifact path mismatch';
  END IF;

  UPDATE public.async_export_jobs j
     SET status='ready',artifact_path=p_object_path,file_name=p_file_name,
         content_type=p_content_type,byte_size=p_byte_size,sha256=p_sha256,
         row_count=p_row_count,completed_at=pg_catalog.now(),
         expires_at=pg_catalog.now()+interval '7 days',
         lease_owner=NULL,lease_expires_at=NULL,updated_at=pg_catalog.now(),
         error_code=NULL,error_message=NULL
   WHERE j.id=v_job.id
  RETURNING * INTO v_job;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES (
    v_job.organization_id,v_job.requested_by,'async_export.ready','async_export_job',v_job.id,
    pg_catalog.jsonb_build_object('status','processing'),
    pg_catalog.jsonb_build_object(
      'status','ready','export_type',v_job.export_type,'row_count',v_job.row_count,
      'byte_size',v_job.byte_size,'sha256',v_job.sha256,'expires_at',v_job.expires_at
    ),pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'job_id',v_job.id,'status',v_job.status,'row_count',v_job.row_count,
    'expires_at',v_job.expires_at
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.fail_async_export_job(p_job_id uuid,p_worker text,p_error_code text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_job public.async_export_jobs%ROWTYPE;
  v_status text;
  v_message text;
  v_delay integer;
BEGIN
  IF coalesce(pg_catalog.current_setting('request.jwt.claim.role',true),'') <> 'service_role'
     AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='async export failure reporting requires trusted worker';
  END IF;
  IF p_job_id IS NULL OR coalesce(length(btrim(p_worker)),0) NOT BETWEEN 1 AND 120
     OR p_error_code IS NULL OR p_error_code NOT IN (
       'SOURCE_READ_FAILED','TOO_MANY_ORDERS','TOO_MANY_ITEMS','CUSTOMER_SCOPE_FAILED',
       'NO_APPROVED_ORDERS','NO_ORDER_ITEMS','ARTIFACT_TOO_LARGE','ARTIFACT_UPLOAD_FAILED',
       'ARTIFACT_BUILD_FAILED','INVALID_JOB_FILTERS','MAX_ATTEMPTS'
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid asynchronous export failure code';
  END IF;
  SELECT j.* INTO v_job FROM public.async_export_jobs j WHERE j.id=p_job_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='async export job not found'; END IF;
  IF v_job.status<>'processing' OR v_job.lease_owner IS DISTINCT FROM p_worker
     OR v_job.lease_expires_at<=pg_catalog.now() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='async export worker lease mismatch';
  END IF;

  IF v_job.attempt_count>=5 THEN
    v_status:='failed'; v_delay:=0;
  ELSE
    v_status:='retry';
    v_delay:=LEAST(3600,15*pg_catalog.power(2,LEAST(GREATEST(v_job.attempt_count-1,0),8))::integer);
  END IF;
  v_message := CASE p_error_code
    WHEN 'TOO_MANY_ORDERS' THEN 'Narrow the date range and try again'
    WHEN 'TOO_MANY_ITEMS' THEN 'Narrow the date range and try again'
    WHEN 'CUSTOMER_SCOPE_FAILED' THEN 'An order customer could not be resolved inside the active organization'
    WHEN 'NO_APPROVED_ORDERS' THEN 'No approved orders matched the requested period'
    WHEN 'NO_ORDER_ITEMS' THEN 'An approved order has no exportable items'
    WHEN 'ARTIFACT_TOO_LARGE' THEN 'The export exceeded the permitted file size'
    WHEN 'ARTIFACT_UPLOAD_FAILED' THEN 'The private export artifact could not be saved'
    WHEN 'ARTIFACT_BUILD_FAILED' THEN 'The export file could not be built'
    WHEN 'INVALID_JOB_FILTERS' THEN 'The saved export filters are invalid'
    WHEN 'MAX_ATTEMPTS' THEN 'The export failed after the retry limit'
    ELSE 'Order data could not be read for this export'
  END;

  UPDATE public.async_export_jobs j
     SET status=v_status,
         next_attempt_at=CASE WHEN v_status='retry'
           THEN pg_catalog.now()+pg_catalog.make_interval(secs=>v_delay) ELSE j.next_attempt_at END,
         error_code=CASE WHEN v_status='failed' THEN 'MAX_ATTEMPTS' ELSE p_error_code END,
         error_message=v_message,
         lease_owner=NULL,lease_expires_at=NULL,updated_at=pg_catalog.now()
   WHERE j.id=v_job.id
  RETURNING * INTO v_job;
  IF v_job.status='failed' THEN
    INSERT INTO public.audit_logs(
      organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
    ) VALUES (
      v_job.organization_id,v_job.requested_by,'async_export.failed','async_export_job',v_job.id,
      pg_catalog.jsonb_build_object('status','processing'),
      pg_catalog.jsonb_build_object('status','failed','error_code',v_job.error_code),pg_catalog.now()
    );
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'job_id',v_job.id,'status',v_job.status,'attempt_count',v_job.attempt_count,
    'next_attempt_at',v_job.next_attempt_at,'error_code',v_job.error_code
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.sweep_expired_async_export_jobs(p_limit integer DEFAULT 50)
RETURNS TABLE(job_id uuid, object_path text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_job public.async_export_jobs%ROWTYPE;
BEGIN
  IF coalesce(pg_catalog.current_setting('request.jwt.claim.role',true),'') <> 'service_role'
     AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='async export expiry sweep requires trusted worker';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='expiry sweep limit must be between 1 and 200';
  END IF;
  FOR v_job IN
    SELECT j.* FROM public.async_export_jobs j
     WHERE (j.status='ready' AND j.expires_at<=pg_catalog.now())
        OR (j.status='expired' AND j.artifact_path IS NOT NULL)
     ORDER BY coalesce(j.expires_at,j.created_at),j.id
     FOR UPDATE SKIP LOCKED
     LIMIT p_limit
  LOOP
    IF v_job.status='ready' THEN
      UPDATE public.async_export_jobs j
         SET status='expired',updated_at=pg_catalog.now()
       WHERE j.id=v_job.id
       RETURNING * INTO v_job;
    END IF;
    job_id:=v_job.id;
    object_path:=v_job.artifact_path;
    RETURN NEXT;
  END LOOP;
END;
$function$;
CREATE OR REPLACE FUNCTION public.clear_expired_async_export_artifact(p_job_id uuid,p_object_path text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF coalesce(pg_catalog.current_setting('request.jwt.claim.role',true),'') <> 'service_role'
     AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='async export artifact cleanup requires trusted worker';
  END IF;
  UPDATE public.async_export_jobs j
     SET artifact_path=NULL,file_name=NULL,content_type=NULL,byte_size=NULL,sha256=NULL,updated_at=pg_catalog.now()
   WHERE j.id=p_job_id AND j.status='expired' AND j.artifact_path=p_object_path;
  RETURN FOUND;
END;
$function$;
REVOKE ALL ON FUNCTION public.request_async_export_job(text,jsonb,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.list_my_async_export_jobs(integer) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.get_my_async_export_download(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cancel_my_async_export_job(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.claim_my_async_export_job(uuid,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.claim_async_export_jobs(text,integer,integer,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.complete_async_export_job(uuid,text,text,text,text,bigint,text,integer) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.fail_async_export_job(uuid,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.sweep_expired_async_export_jobs(integer) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.clear_expired_async_export_artifact(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.request_async_export_job(text,jsonb,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_my_async_export_jobs(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_async_export_download(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_my_async_export_job(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.claim_my_async_export_job(uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.claim_async_export_jobs(text,integer,integer,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.complete_async_export_job(uuid,text,text,text,text,bigint,text,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.fail_async_export_job(uuid,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.sweep_expired_async_export_jobs(integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.clear_expired_async_export_artifact(uuid,text) TO service_role;
COMMENT ON TABLE public.async_export_jobs IS
  'Tenant/actor-scoped asynchronous orders CSV jobs with idempotent requests, leased processing, bounded retry, private artifacts and expiry.';

-- SOURCE: 20261021100000_onyx_inventory_reconciliation_apply_rollback.sql
CREATE TABLE IF NOT EXISTS public.onyx_inventory_reconciliation_commands (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  snapshot_id uuid NOT NULL REFERENCES public.onyx_snapshots(id) ON DELETE RESTRICT,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'previewed' CHECK (status IN ('previewed','applied','rolled_back','cancelled')),
  idempotency_key text NOT NULL CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  apply_idempotency_key text CHECK (apply_idempotency_key IS NULL OR apply_idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  rollback_idempotency_key text CHECK (rollback_idempotency_key IS NULL OR rollback_idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  reason text NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 1000),
  snapshot_source_hash text NOT NULL,
  snapshot_report_type text NOT NULL,
  snapshot_metrics jsonb NOT NULL DEFAULT '{}'::jsonb,
  snapshot_row_count integer NOT NULL CHECK (snapshot_row_count > 0),
  source_row_count integer NOT NULL DEFAULT 0 CHECK (source_row_count >= 0),
  adjusted_lines integer NOT NULL DEFAULT 0 CHECK (adjusted_lines >= 0),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  applied_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  applied_at timestamptz,
  rolled_back_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  rolled_back_at timestamptz,
  rollback_reason text CHECK (rollback_reason IS NULL OR char_length(rollback_reason) BETWEEN 1 AND 1000),
  CONSTRAINT onyx_inventory_reconciliation_org_idempotency_unique UNIQUE (organization_id,idempotency_key),
  CONSTRAINT onyx_inventory_reconciliation_terminal_state CHECK (
    (status='previewed' AND applied_at IS NULL AND rolled_back_at IS NULL)
    OR (status='applied' AND applied_at IS NOT NULL AND rolled_back_at IS NULL)
    OR (status='rolled_back' AND applied_at IS NOT NULL AND rolled_back_at IS NOT NULL)
    OR (status='cancelled' AND rolled_back_at IS NOT NULL)
  )
);
GRANT ALL ON TABLE public."onyx_inventory_reconciliation_commands" TO service_role;
CREATE INDEX IF NOT EXISTS onyx_inventory_reconciliation_org_created_idx
  ON public.onyx_inventory_reconciliation_commands(organization_id,created_at DESC);
CREATE INDEX IF NOT EXISTS onyx_inventory_reconciliation_snapshot_idx
  ON public.onyx_inventory_reconciliation_commands(organization_id,snapshot_id,created_at DESC);
CREATE TABLE IF NOT EXISTS public.onyx_inventory_reconciliation_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  command_id uuid NOT NULL REFERENCES public.onyx_inventory_reconciliation_commands(id) ON DELETE RESTRICT,
  snapshot_row_id uuid NOT NULL REFERENCES public.onyx_snapshot_rows(id) ON DELETE RESTRICT,
  source_row_hash text NOT NULL,
  item_code text NOT NULL CHECK (char_length(item_code) BETWEEN 1 AND 200),
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  source_quantity numeric(15,3) NOT NULL CHECK (source_quantity >= 0),
  baseline_balance_exists boolean NOT NULL,
  baseline_quantity_on_hand numeric(15,3) NOT NULL CHECK (baseline_quantity_on_hand >= 0),
  baseline_quantity_reserved numeric(15,3) NOT NULL CHECK (baseline_quantity_reserved >= 0),
  baseline_last_movement_at timestamptz,
  baseline_updated_at timestamptz,
  baseline_movement_count bigint NOT NULL CHECK (baseline_movement_count >= 0),
  baseline_latest_movement_at timestamptz,
  applied_delta numeric(15,3),
  applied_quantity_on_hand numeric(15,3),
  applied_quantity_reserved numeric(15,3),
  applied_last_movement_at timestamptz,
  applied_updated_at timestamptz,
  applied_movement_id uuid,
  applied_movement_created_at timestamptz,
  rollback_movement_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  rolled_back_at timestamptz,
  CONSTRAINT onyx_inventory_reconciliation_command_product_unique UNIQUE(command_id,product_id),
  CONSTRAINT onyx_inventory_reconciliation_command_row_unique UNIQUE(command_id,snapshot_row_id)
);
GRANT ALL ON TABLE public."onyx_inventory_reconciliation_items" TO service_role;
CREATE INDEX IF NOT EXISTS onyx_inventory_reconciliation_items_command_product_idx
  ON public.onyx_inventory_reconciliation_items(command_id,product_id);
ALTER TABLE public.onyx_inventory_reconciliation_commands ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.onyx_inventory_reconciliation_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.onyx_inventory_reconciliation_commands FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.onyx_inventory_reconciliation_items FROM PUBLIC,anon,authenticated;
GRANT ALL ON TABLE public.onyx_inventory_reconciliation_commands TO service_role;
GRANT ALL ON TABLE public.onyx_inventory_reconciliation_items TO service_role;
CREATE OR REPLACE FUNCTION public.get_onyx_reconciliation_warehouses()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid; v_result jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff organization required to read reconciliation warehouses';
  END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',w.id,'name',w.name,'code',w.code) ORDER BY w.name,w.id),'[]'::jsonb)
    INTO v_result FROM public.warehouses w
   WHERE w.organization_id=v_org AND w.is_active;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_onyx_reconciliation_warehouses() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_onyx_reconciliation_warehouses() TO authenticated;
CREATE OR REPLACE FUNCTION public.preview_onyx_inventory_reconciliation(
  p_snapshot_id uuid,
  p_warehouse_id uuid,
  p_idempotency_key text,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_snapshot public.onyx_snapshots%ROWTYPE;
  v_warehouse public.warehouses%ROWTYPE;
  v_existing public.onyx_inventory_reconciliation_commands%ROWTYPE;
  v_command public.onyx_inventory_reconciliation_commands%ROWTYPE;
  v_source public.onyx_snapshot_rows%ROWTYPE;
  v_product public.products%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_key text:=pg_catalog.btrim(COALESCE(p_idempotency_key,''));
  v_reason text:=NULLIF(pg_catalog.btrim(COALESCE(p_reason,'')),'');
  v_code text;
  v_quantity_text text;
  v_quantity numeric(15,3);
  v_balance_exists boolean;
  v_on_hand numeric(15,3);
  v_reserved numeric(15,3);
  v_last_movement_at timestamptz;
  v_updated_at timestamptz;
  v_movement_count bigint;
  v_latest_movement_at timestamptz;
  v_snapshot_actual_rows integer;
  v_unscoped_rows integer;
  v_selected_rows integer:=0;
  v_has_metadata_scope boolean;
  v_has_row_scope boolean;
  v_row_matches boolean;
  v_seen_codes text[]:=ARRAY[]::text[];
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='administrator or manager permission required to preview Onyx stock reconciliation';
  END IF;
  IF p_snapshot_id IS NULL OR p_warehouse_id IS NULL
     OR v_key !~ '^[A-Za-z0-9_-]{16,128}$'
     OR v_reason IS NULL OR pg_catalog.char_length(v_reason)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='snapshot, warehouse, valid idempotency key, and a reason are required';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':onyx-reconcile-preview:'||v_key,0));
  SELECT c.* INTO v_existing FROM public.onyx_inventory_reconciliation_commands c
   WHERE c.organization_id=v_org AND c.idempotency_key=v_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.snapshot_id IS DISTINCT FROM p_snapshot_id
       OR v_existing.warehouse_id IS DISTINCT FROM p_warehouse_id
       OR v_existing.reason IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='idempotency key was reused with a different Onyx reconciliation payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'command_id',v_existing.id,'snapshot_id',v_existing.snapshot_id,'warehouse_id',v_existing.warehouse_id,
      'status',v_existing.status,'source_row_count',v_existing.source_row_count,'adjusted_lines',v_existing.adjusted_lines,
      'created_at',v_existing.created_at,'applied_at',v_existing.applied_at,'rolled_back_at',v_existing.rolled_back_at,
      'idempotent_replay',true
    );
  END IF;

  SELECT w.* INTO v_warehouse FROM public.warehouses w
   WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active warehouse is unavailable in the current organization';
  END IF;
  SELECT s.* INTO v_snapshot FROM public.onyx_snapshots s
   WHERE s.id=p_snapshot_id AND s.organization_id=v_org AND s.status='ready' FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='ready Onyx snapshot is unavailable in the current organization';
  END IF;
  SELECT pg_catalog.count(*)::integer INTO v_snapshot_actual_rows
    FROM public.onyx_snapshot_rows r WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org;
  IF v_snapshot_actual_rows<1 OR v_snapshot_actual_rows IS DISTINCT FROM v_snapshot.row_count THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx snapshot row count does not match its stored source manifest';
  END IF;
  IF v_snapshot.report_type !~* '(inventory|stock|مخزون|رصيد)' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only an inventory/stock Onyx snapshot can change stock balances';
  END IF;

  v_has_metadata_scope :=
    NULLIF(pg_catalog.btrim(COALESCE(v_snapshot.metrics->>'warehouse_id','')),'') IS NOT NULL
    OR NULLIF(pg_catalog.btrim(COALESCE(v_snapshot.metrics->>'warehouse_code','')),'') IS NOT NULL
    OR NULLIF(pg_catalog.btrim(COALESCE(v_snapshot.metrics->>'warehouse_name','')),'') IS NOT NULL;
  IF v_has_metadata_scope THEN
    IF (NULLIF(pg_catalog.btrim(COALESCE(v_snapshot.metrics->>'warehouse_id','')),'') IS NOT NULL
        AND v_snapshot.metrics->>'warehouse_id' IS DISTINCT FROM v_warehouse.id::text)
       OR (NULLIF(pg_catalog.btrim(COALESCE(v_snapshot.metrics->>'warehouse_code','')),'') IS NOT NULL
        AND v_snapshot.metrics->>'warehouse_code' IS DISTINCT FROM v_warehouse.code)
       OR (NULLIF(pg_catalog.btrim(COALESCE(v_snapshot.metrics->>'warehouse_name','')),'') IS NOT NULL
        AND pg_catalog.lower(pg_catalog.btrim(v_snapshot.metrics->>'warehouse_name')) IS DISTINCT FROM pg_catalog.lower(v_warehouse.name)) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx snapshot warehouse metadata does not match the selected warehouse';
    END IF;
  ELSE
    SELECT pg_catalog.count(*) FILTER (WHERE
      NULLIF(pg_catalog.btrim(COALESCE(r.data->>'warehouse_id','')),'') IS NULL
      AND NULLIF(pg_catalog.btrim(COALESCE(r.data->>'warehouse_code','')),'') IS NULL
      AND NULLIF(pg_catalog.btrim(COALESCE(r.data->>'warehouse_name','')),'') IS NULL)::integer
      INTO v_unscoped_rows
      FROM public.onyx_snapshot_rows r WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org;
    IF COALESCE(v_unscoped_rows,0)>0 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx source is not warehouse-scoped; aggregate stock cannot be assigned safely to one warehouse';
    END IF;
  END IF;

  INSERT INTO public.onyx_inventory_reconciliation_commands(
    organization_id,snapshot_id,warehouse_id,status,idempotency_key,reason,
    snapshot_source_hash,snapshot_report_type,snapshot_metrics,snapshot_row_count,created_by
  ) VALUES(v_org,v_snapshot.id,v_warehouse.id,'previewed',v_key,v_reason,
    v_snapshot.source_file_hash,v_snapshot.report_type,v_snapshot.metrics,v_snapshot_actual_rows,v_actor)
  RETURNING * INTO v_command;

  FOR v_source IN
    SELECT r.* FROM public.onyx_snapshot_rows r
     WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org
     ORDER BY r.row_number,r.id
  LOOP
    v_has_row_scope :=
      NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_id','')),'') IS NOT NULL
      OR NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_code','')),'') IS NOT NULL
      OR NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_name','')),'') IS NOT NULL;

    IF v_has_metadata_scope THEN
      IF v_has_row_scope AND (
        (NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_id','')),'') IS NOT NULL AND v_source.data->>'warehouse_id' IS DISTINCT FROM v_warehouse.id::text)
        OR (NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_code','')),'') IS NOT NULL AND v_source.data->>'warehouse_code' IS DISTINCT FROM v_warehouse.code)
        OR (NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_name','')),'') IS NOT NULL AND pg_catalog.lower(pg_catalog.btrim(v_source.data->>'warehouse_name')) IS DISTINCT FROM pg_catalog.lower(v_warehouse.name))
      ) THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx snapshot metadata conflicts with a source row warehouse marker';
      END IF;
      v_row_matches:=true;
    ELSE
      v_row_matches:=v_has_row_scope
        AND (NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_id','')),'') IS NULL OR v_source.data->>'warehouse_id'=v_warehouse.id::text)
        AND (NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_code','')),'') IS NULL OR (v_warehouse.code IS NOT NULL AND v_source.data->>'warehouse_code'=v_warehouse.code))
        AND (NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'warehouse_name','')),'') IS NULL OR pg_catalog.lower(pg_catalog.btrim(v_source.data->>'warehouse_name'))=pg_catalog.lower(v_warehouse.name));
      IF v_row_matches IS DISTINCT FROM true THEN CONTINUE; END IF;
    END IF;

    IF v_source.status NOT IN ('valid','warning') THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='selected Onyx warehouse contains a row that is not valid for stock reconciliation';
    END IF;
    v_code:=NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'item_code',v_source.canonical_key,'')),'');
    v_quantity_text:=NULLIF(pg_catalog.btrim(COALESCE(v_source.data->>'quantity','')),'');
    IF v_code IS NULL OR pg_catalog.char_length(v_code)>200 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx stock row is missing a bounded canonical item_code';
    END IF;
    IF v_quantity_text IS NULL OR v_quantity_text !~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,3})?$' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx stock quantity must be a non-negative decimal with at most three fractional digits';
    END IF;
    v_quantity:=v_quantity_text::numeric(15,3);
    IF v_code=ANY(v_seen_codes) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='duplicate item_code exists in the selected Onyx warehouse rows';
    END IF;
    v_seen_codes:=pg_catalog.array_append(v_seen_codes,v_code);

    SELECT p.* INTO v_product FROM public.products p
     WHERE p.organization_id=v_org AND p.item_code=v_code AND p.status='active' FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx item_code does not resolve to one active product in the current organization';
    END IF;
    SELECT ib.* INTO v_balance FROM public.inventory_balances ib
     WHERE ib.product_id=v_product.id AND ib.warehouse_id=v_warehouse.id;
    v_balance_exists:=FOUND;
    IF v_balance_exists THEN
      v_on_hand:=v_balance.quantity_on_hand;
      v_reserved:=v_balance.quantity_reserved;
      v_last_movement_at:=v_balance.last_movement_at;
      v_updated_at:=v_balance.updated_at;
    ELSE
      v_on_hand:=0;
      v_reserved:=0;
      v_last_movement_at:=NULL;
      v_updated_at:=NULL;
    END IF;
    SELECT pg_catalog.count(*)::bigint,pg_catalog.max(m.created_at)
      INTO v_movement_count,v_latest_movement_at
      FROM public.inventory_movements m
     WHERE m.product_id=v_product.id AND m.warehouse_id=v_warehouse.id;
    IF NOT v_balance_exists AND v_movement_count>0 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='stock balance is missing while movement history exists; manual review is required';
    END IF;
    IF v_quantity<v_reserved THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx target stock is below currently reserved quantity';
    END IF;
    INSERT INTO public.onyx_inventory_reconciliation_items(
      organization_id,command_id,snapshot_row_id,source_row_hash,item_code,product_id,source_quantity,
      baseline_balance_exists,baseline_quantity_on_hand,baseline_quantity_reserved,
      baseline_last_movement_at,baseline_updated_at,baseline_movement_count,baseline_latest_movement_at
    ) VALUES(v_org,v_command.id,v_source.id,v_source.row_hash,v_code,v_product.id,v_quantity,
      v_balance_exists,v_on_hand,v_reserved,v_last_movement_at,v_updated_at,v_movement_count,v_latest_movement_at);
    v_selected_rows:=v_selected_rows+1;
    IF v_selected_rows>5000 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx reconciliation is limited to 5000 source rows per command';
    END IF;
  END LOOP;

  IF v_selected_rows=0 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='no valid Onyx rows could be proven to belong to the selected warehouse';
  END IF;
  UPDATE public.onyx_inventory_reconciliation_commands
     SET source_row_count=v_selected_rows WHERE id=v_command.id;
  RETURN pg_catalog.jsonb_build_object(
    'command_id',v_command.id,'snapshot_id',v_snapshot.id,'warehouse_id',v_warehouse.id,
    'status','previewed','source_row_count',v_selected_rows,'adjusted_lines',0,
    'created_at',v_command.created_at,'applied_at',NULL,'rolled_back_at',NULL,'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.preview_onyx_inventory_reconciliation(uuid,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.preview_onyx_inventory_reconciliation(uuid,uuid,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.apply_onyx_inventory_reconciliation(p_command_id uuid,p_idempotency_key text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_command public.onyx_inventory_reconciliation_commands%ROWTYPE;
  v_snapshot public.onyx_snapshots%ROWTYPE;
  v_item public.onyx_inventory_reconciliation_items%ROWTYPE;
  v_product public.products%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_key text:=pg_catalog.btrim(COALESCE(p_idempotency_key,''));
  v_count integer;
  v_code text;
  v_qty_text text;
  v_qty numeric(15,3);
  v_row_matches boolean;
  v_row_has_scope boolean;
  v_meta_scope boolean;
  v_delta numeric(15,3);
  v_movement_count bigint;
  v_latest_movement_at timestamptz;
  v_now timestamptz;
  v_new_available numeric(15,3);
  v_movement_id uuid;
  v_movement_created_at timestamptz;
  v_adjusted integer:=0;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='administrator or manager permission required to apply Onyx stock reconciliation';
  END IF;
  IF p_command_id IS NULL OR v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='command id and valid apply idempotency key are required';
  END IF;
  SELECT c.* INTO v_command FROM public.onyx_inventory_reconciliation_commands c
   WHERE c.id=p_command_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Onyx reconciliation command is unavailable in the current organization'; END IF;
  IF v_command.status='applied' THEN
    IF v_command.apply_idempotency_key IS DISTINCT FROM v_key THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='command is already applied with a different idempotency key';
    END IF;
    RETURN pg_catalog.jsonb_build_object('command_id',v_command.id,'snapshot_id',v_command.snapshot_id,'warehouse_id',v_command.warehouse_id,'status',v_command.status,
      'source_row_count',v_command.source_row_count,'adjusted_lines',v_command.adjusted_lines,'created_at',v_command.created_at,
      'applied_at',v_command.applied_at,'rolled_back_at',v_command.rolled_back_at,'idempotent_replay',true);
  END IF;
  IF v_command.status<>'previewed' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a previewed Onyx reconciliation can be applied';
  END IF;

  PERFORM 1 FROM public.warehouses w
   WHERE w.id=v_command.warehouse_id AND w.organization_id=v_org AND w.is_active FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='selected warehouse is no longer active in this organization'; END IF;
  SELECT s.* INTO v_snapshot FROM public.onyx_snapshots s
   WHERE s.id=v_command.snapshot_id AND s.organization_id=v_org AND s.status='ready' FOR SHARE;
  IF NOT FOUND OR v_snapshot.source_file_hash IS DISTINCT FROM v_command.snapshot_source_hash
     OR v_snapshot.report_type IS DISTINCT FROM v_command.snapshot_report_type
     OR v_snapshot.metrics IS DISTINCT FROM v_command.snapshot_metrics
     OR v_snapshot.row_count IS DISTINCT FROM v_command.snapshot_row_count THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='Onyx snapshot changed after preview; create a new preview';
  END IF;
  SELECT pg_catalog.count(*)::integer INTO v_count
    FROM public.onyx_snapshot_rows r WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org;
  IF v_count IS DISTINCT FROM v_command.snapshot_row_count THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='Onyx snapshot rows changed after preview; create a new preview';
  END IF;

  -- First pass only locks and validates every product/balance in deterministic product-id order.
  -- No quantity is written until all lines have passed freshness, source, and reservation checks.
  FOR v_item IN SELECT i.* FROM public.onyx_inventory_reconciliation_items i
    WHERE i.command_id=v_command.id AND i.organization_id=v_org ORDER BY i.product_id
  LOOP
    SELECT COALESCE(NULLIF(pg_catalog.btrim(r.data->>'item_code'),''),r.canonical_key),
      NULLIF(pg_catalog.btrim(COALESCE(r.data->>'quantity','')),'')
      INTO v_code,v_qty_text
      FROM public.onyx_snapshot_rows r
     WHERE r.id=v_item.snapshot_row_id AND r.snapshot_id=v_snapshot.id AND r.organization_id=v_org;
    IF NOT FOUND OR v_code IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='source Onyx row was removed after preview';
    END IF;
    -- Read row hash and source values independently to avoid trusting client payload.
    IF (SELECT md5(r.data::text) FROM public.onyx_snapshot_rows r WHERE r.id=v_item.snapshot_row_id) IS DISTINCT FROM v_item.source_row_hash THEN
      RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='source Onyx row hash changed after preview';
    END IF;
    SELECT COALESCE(NULLIF(pg_catalog.btrim(r.data->>'item_code'),''),r.canonical_key),
           NULLIF(pg_catalog.btrim(COALESCE(r.data->>'quantity','')),'')
      INTO v_code,v_qty_text FROM public.onyx_snapshot_rows r
     WHERE r.id=v_item.snapshot_row_id AND r.snapshot_id=v_snapshot.id AND r.organization_id=v_org;
    IF v_code IS DISTINCT FROM v_item.item_code OR v_qty_text IS NULL
       OR v_qty_text !~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,3})?$'
       OR v_qty_text::numeric(15,3) IS DISTINCT FROM v_item.source_quantity THEN
      RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='Onyx source item or quantity changed after preview';
    END IF;

    SELECT p.* INTO v_product FROM public.products p
     WHERE p.id=v_item.product_id AND p.organization_id=v_org AND p.item_code=v_item.item_code AND p.status='active' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='product identity/status changed after Onyx preview'; END IF;

    INSERT INTO public.inventory_balances(product_id,warehouse_id,quantity_on_hand,quantity_reserved,reorder_point)
    SELECT v_item.product_id,v_command.warehouse_id,0,0,COALESCE(v_product.min_stock,0)
     WHERE NOT EXISTS (SELECT 1 FROM public.inventory_balances ib WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_command.warehouse_id)
    ON CONFLICT(product_id,warehouse_id) DO NOTHING;
    SELECT ib.* INTO v_balance FROM public.inventory_balances ib
     WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_command.warehouse_id FOR UPDATE;
    IF NOT FOUND
       OR v_balance.quantity_on_hand IS DISTINCT FROM v_item.baseline_quantity_on_hand
       OR v_balance.quantity_reserved IS DISTINCT FROM v_item.baseline_quantity_reserved
       OR v_balance.last_movement_at IS DISTINCT FROM v_item.baseline_last_movement_at
       OR (v_item.baseline_balance_exists AND v_balance.updated_at IS DISTINCT FROM v_item.baseline_updated_at) THEN
      RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='stock balance or reservation changed after preview; create a new preview';
    END IF;
    SELECT pg_catalog.count(*)::bigint,pg_catalog.max(m.created_at)
      INTO v_movement_count,v_latest_movement_at FROM public.inventory_movements m
     WHERE m.product_id=v_item.product_id AND m.warehouse_id=v_command.warehouse_id;
    IF v_movement_count IS DISTINCT FROM v_item.baseline_movement_count
       OR v_latest_movement_at IS DISTINCT FROM v_item.baseline_latest_movement_at THEN
      RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='stock movement history changed after preview; create a new preview';
    END IF;
    IF v_item.source_quantity<v_balance.quantity_reserved THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Onyx target stock is below the current reserved quantity';
    END IF;
  END LOOP;

  FOR v_item IN SELECT i.* FROM public.onyx_inventory_reconciliation_items i
    WHERE i.command_id=v_command.id AND i.organization_id=v_org ORDER BY i.product_id
  LOOP
    SELECT ib.* INTO v_balance FROM public.inventory_balances ib
     WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_command.warehouse_id FOR UPDATE;
    v_delta:=v_item.source_quantity-v_balance.quantity_on_hand;
    v_movement_id:=NULL;
    v_movement_created_at:=NULL;
    IF v_delta<>0 THEN
      v_now:=pg_catalog.clock_timestamp();
      UPDATE public.inventory_balances SET quantity_on_hand=v_item.source_quantity,last_movement_at=v_now,updated_at=v_now
       WHERE id=v_balance.id
       RETURNING quantity_available INTO v_new_available;
      INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,
        reference_type,reference_id,reason,created_by,created_at)
      VALUES(v_item.product_id,v_command.warehouse_id,'onyx_reconciliation_adjustment',v_delta,v_new_available,
        'onyx_inventory_reconciliation',v_command.id,v_command.reason,v_actor,v_now)
      RETURNING id,created_at INTO v_movement_id,v_movement_created_at;
      v_adjusted:=v_adjusted+1;
    ELSE
      v_new_available:=v_balance.quantity_available;
    END IF;
    SELECT ib.* INTO v_balance FROM public.inventory_balances ib
     WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_command.warehouse_id;
    UPDATE public.onyx_inventory_reconciliation_items SET
      applied_delta=v_delta,applied_quantity_on_hand=v_balance.quantity_on_hand,
      applied_quantity_reserved=v_balance.quantity_reserved,applied_last_movement_at=v_balance.last_movement_at,
      applied_updated_at=v_balance.updated_at,applied_movement_id=v_movement_id,
      applied_movement_created_at=v_movement_created_at
     WHERE id=v_item.id;
  END LOOP;

  UPDATE public.onyx_inventory_reconciliation_commands SET status='applied',apply_idempotency_key=v_key,
    applied_by=v_actor,applied_at=pg_catalog.clock_timestamp(),adjusted_lines=v_adjusted
   WHERE id=v_command.id RETURNING * INTO v_command;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'inventory.onyx_reconciliation.applied','onyx_inventory_reconciliation',v_command.id,
    pg_catalog.jsonb_build_object('status','previewed','snapshot_id',v_command.snapshot_id,'warehouse_id',v_command.warehouse_id),
    pg_catalog.jsonb_build_object('status','applied','source_row_count',v_command.source_row_count,'adjusted_lines',v_adjusted,
      'idempotency_key',v_key,'reason',v_command.reason));
  RETURN pg_catalog.jsonb_build_object('command_id',v_command.id,'snapshot_id',v_command.snapshot_id,'warehouse_id',v_command.warehouse_id,'status','applied',
    'source_row_count',v_command.source_row_count,'adjusted_lines',v_adjusted,'created_at',v_command.created_at,
    'applied_at',v_command.applied_at,'rolled_back_at',NULL,'idempotent_replay',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.apply_onyx_inventory_reconciliation(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.apply_onyx_inventory_reconciliation(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.rollback_onyx_inventory_reconciliation(
  p_command_id uuid,p_idempotency_key text,p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_command public.onyx_inventory_reconciliation_commands%ROWTYPE;
  v_item public.onyx_inventory_reconciliation_items%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_key text:=pg_catalog.btrim(COALESCE(p_idempotency_key,''));
  v_reason text:=NULLIF(pg_catalog.btrim(COALESCE(p_reason,'')),'');
  v_movement_count bigint;
  v_latest_movement_at timestamptz;
  v_now timestamptz;
  v_available numeric(15,3);
  v_movement_id uuid;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='administrator or manager permission required to roll back Onyx stock reconciliation';
  END IF;
  IF p_command_id IS NULL OR v_key !~ '^[A-Za-z0-9_-]{16,128}$'
     OR v_reason IS NULL OR pg_catalog.char_length(v_reason)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='command id, valid rollback idempotency key, and rollback reason are required';
  END IF;
  SELECT c.* INTO v_command FROM public.onyx_inventory_reconciliation_commands c
   WHERE c.id=p_command_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Onyx reconciliation command is unavailable in the current organization'; END IF;
  IF v_command.status='rolled_back' THEN
    IF v_command.rollback_idempotency_key IS DISTINCT FROM v_key OR v_command.rollback_reason IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='command was rolled back with a different idempotency payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object('command_id',v_command.id,'snapshot_id',v_command.snapshot_id,'warehouse_id',v_command.warehouse_id,'status',v_command.status,
      'source_row_count',v_command.source_row_count,'adjusted_lines',v_command.adjusted_lines,'created_at',v_command.created_at,
      'applied_at',v_command.applied_at,'rolled_back_at',v_command.rolled_back_at,'idempotent_replay',true);
  END IF;
  IF v_command.status<>'applied' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only an applied Onyx reconciliation can be rolled back';
  END IF;

  -- Validate the whole applied ledger before creating any compensating movement.
  FOR v_item IN SELECT i.* FROM public.onyx_inventory_reconciliation_items i
    WHERE i.command_id=v_command.id AND i.organization_id=v_org ORDER BY i.product_id
  LOOP
    SELECT ib.* INTO v_balance FROM public.inventory_balances ib
     WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_command.warehouse_id FOR UPDATE;
    IF NOT FOUND
       OR v_balance.quantity_on_hand IS DISTINCT FROM v_item.applied_quantity_on_hand
       OR v_balance.quantity_reserved IS DISTINCT FROM v_item.applied_quantity_reserved
       OR v_balance.last_movement_at IS DISTINCT FROM v_item.applied_last_movement_at
       OR v_balance.updated_at IS DISTINCT FROM v_item.applied_updated_at THEN
      RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='stock or reservations changed after Onyx apply; compensating rollback was denied to preserve later movements';
    END IF;
    SELECT pg_catalog.count(*)::bigint,pg_catalog.max(m.created_at)
      INTO v_movement_count,v_latest_movement_at FROM public.inventory_movements m
     WHERE m.product_id=v_item.product_id AND m.warehouse_id=v_command.warehouse_id;
    IF v_movement_count IS DISTINCT FROM (v_item.baseline_movement_count + CASE WHEN COALESCE(v_item.applied_delta,0)<>0 THEN 1 ELSE 0 END)
       OR (v_item.applied_movement_id IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.inventory_movements m WHERE m.id=v_item.applied_movement_id
           AND m.product_id=v_item.product_id AND m.warehouse_id=v_command.warehouse_id
           AND m.reference_type='onyx_inventory_reconciliation' AND m.reference_id=v_command.id
       ))
       OR (v_item.applied_movement_id IS NOT NULL AND v_latest_movement_at IS DISTINCT FROM v_item.applied_movement_created_at) THEN
      RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='newer or altered stock movement history exists; compensating rollback was denied';
    END IF;
    IF v_item.baseline_quantity_on_hand<v_balance.quantity_reserved THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original quantity is below current reservations; rollback was denied';
    END IF;
  END LOOP;

  FOR v_item IN SELECT i.* FROM public.onyx_inventory_reconciliation_items i
    WHERE i.command_id=v_command.id AND i.organization_id=v_org ORDER BY i.product_id
  LOOP
    IF COALESCE(v_item.applied_delta,0)<>0 THEN
      SELECT ib.* INTO v_balance FROM public.inventory_balances ib
       WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_command.warehouse_id FOR UPDATE;
      v_now:=pg_catalog.clock_timestamp();
      UPDATE public.inventory_balances SET quantity_on_hand=v_item.baseline_quantity_on_hand,last_movement_at=v_now,updated_at=v_now
       WHERE id=v_balance.id RETURNING quantity_available INTO v_available;
      INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,
        reference_type,reference_id,reason,created_by,created_at)
      VALUES(v_item.product_id,v_command.warehouse_id,'onyx_reconciliation_rollback',-v_item.applied_delta,v_available,
        'onyx_inventory_reconciliation_rollback',v_command.id,v_reason,v_actor,v_now)
      RETURNING id INTO v_movement_id;
      UPDATE public.onyx_inventory_reconciliation_items SET rollback_movement_id=v_movement_id,rolled_back_at=v_now WHERE id=v_item.id;
    ELSE
      UPDATE public.onyx_inventory_reconciliation_items SET rolled_back_at=pg_catalog.clock_timestamp() WHERE id=v_item.id;
    END IF;
  END LOOP;

  UPDATE public.onyx_inventory_reconciliation_commands SET status='rolled_back',rollback_idempotency_key=v_key,
    rollback_reason=v_reason,rolled_back_by=v_actor,rolled_back_at=pg_catalog.clock_timestamp()
   WHERE id=v_command.id RETURNING * INTO v_command;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'inventory.onyx_reconciliation.rolled_back','onyx_inventory_reconciliation',v_command.id,
    pg_catalog.jsonb_build_object('status','applied','adjusted_lines',v_command.adjusted_lines,'applied_at',v_command.applied_at),
    pg_catalog.jsonb_build_object('status','rolled_back','reason',v_reason,'idempotency_key',v_key));
  RETURN pg_catalog.jsonb_build_object('command_id',v_command.id,'snapshot_id',v_command.snapshot_id,'warehouse_id',v_command.warehouse_id,'status','rolled_back',
    'source_row_count',v_command.source_row_count,'adjusted_lines',v_command.adjusted_lines,'created_at',v_command.created_at,
    'applied_at',v_command.applied_at,'rolled_back_at',v_command.rolled_back_at,'idempotent_replay',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.rollback_onyx_inventory_reconciliation(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rollback_onyx_inventory_reconciliation(uuid,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.list_onyx_inventory_reconciliation_commands(p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid; v_result jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff organization required to read Onyx reconciliation history';
  END IF;
  IF p_snapshot_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.onyx_snapshots s WHERE s.id=p_snapshot_id AND s.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Onyx snapshot is unavailable in the current organization';
  END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'command_id',c.id,'snapshot_id',c.snapshot_id,'warehouse_id',c.warehouse_id,'warehouse_name',w.name,'warehouse_code',w.code,
    'status',c.status,'reason',c.reason,'source_row_count',c.source_row_count,'adjusted_lines',c.adjusted_lines,
    'created_at',c.created_at,'applied_at',c.applied_at,'rolled_back_at',c.rolled_back_at
  ) ORDER BY c.created_at DESC,c.id DESC),'[]'::jsonb)
    INTO v_result
    FROM (SELECT * FROM public.onyx_inventory_reconciliation_commands
       WHERE organization_id=v_org AND snapshot_id=p_snapshot_id ORDER BY created_at DESC,id DESC LIMIT 50) c
    JOIN public.warehouses w ON w.id=c.warehouse_id AND w.organization_id=v_org;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.list_onyx_inventory_reconciliation_commands(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_onyx_inventory_reconciliation_commands(uuid) TO authenticated;
COMMENT ON TABLE public.onyx_inventory_reconciliation_commands IS
  'Tenant-scoped, idempotent preview/apply/compensating rollback envelope for explicitly warehouse-scoped immutable Onyx snapshots. Authenticated table DML is denied; commands go through guarded SECURITY DEFINER RPCs.';
COMMENT ON TABLE public.onyx_inventory_reconciliation_items IS
  'Immutable preview baseline and source evidence, including reserved quantity, updated timestamp and movement-ledger fingerprint used to reject stale apply/rollback.';
COMMENT ON FUNCTION public.preview_onyx_inventory_reconciliation(uuid,uuid,text,text) IS
  'Creates a read-only, warehouse-proven preview; rejects unscoped aggregate snapshots, invalid/duplicate items and unsafe source quantities.';
COMMENT ON FUNCTION public.apply_onyx_inventory_reconciliation(uuid,text) IS
  'Manager/admin only: validates the original snapshot and all stock/reservation/movement baselines under deterministic row locks, then updates balances, appends movements and audit atomically.';
COMMENT ON FUNCTION public.rollback_onyx_inventory_reconciliation(uuid,text,text) IS
  'Manager/admin only: appends compensating movements only if applied balances, reservations and movement ledger are unchanged; never rewrites past movements.';

-- SOURCE: 20261021130000_target_native_tenant_integrity.sql
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_branches_id_org_uidx ON public.branches(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_categories_id_org_uidx ON public.categories(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_products_id_org_uidx ON public.products(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_warehouses_id_org_uidx ON public.warehouses(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_customers_id_org_uidx ON public.customers(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_orders_id_org_uidx ON public.orders(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_suppliers_id_org_uidx ON public.suppliers(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_profiles_id_org_uidx ON public.profiles(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_purchase_orders_id_org_uidx ON public.purchase_orders(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_purchase_order_items_id_org_uidx ON public.purchase_order_items(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_purchase_receipts_id_org_uidx ON public.purchase_receipts(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_customer_invoices_id_org_uidx ON public.customer_invoices(id,organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_inventory_transfer_batches_id_org_uidx ON public.inventory_transfer_batches(id,organization_id);
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.inventory_balances ib
    JOIN public.products p ON p.id=ib.product_id
    JOIN public.warehouses w ON w.id=ib.warehouse_id
    WHERE p.organization_id IS DISTINCT FROM w.organization_id) THEN
    RAISE EXCEPTION 'tenant integrity preflight: inventory balance product/warehouse tenant mismatch';
  END IF;
  IF EXISTS (SELECT 1 FROM public.inventory_movements im
    JOIN public.products p ON p.id=im.product_id
    JOIN public.warehouses w ON w.id=im.warehouse_id
    WHERE p.organization_id IS DISTINCT FROM w.organization_id) THEN
    RAISE EXCEPTION 'tenant integrity preflight: inventory movement product/warehouse tenant mismatch';
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_items i
    JOIN public.orders o ON o.id=i.order_id
    LEFT JOIN public.products p ON p.id=i.product_id
    WHERE i.product_id IS NOT NULL AND o.organization_id IS DISTINCT FROM p.organization_id) THEN
    RAISE EXCEPTION 'tenant integrity preflight: order item product belongs to another organization';
  END IF;
END $$;
DO $foreign_keys$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.warehouses'::regclass AND conname='tenant_integrity_warehouses_branch_org_fk') THEN
    ALTER TABLE public.warehouses ADD CONSTRAINT tenant_integrity_warehouses_branch_org_fk
      FOREIGN KEY(branch_id,organization_id) REFERENCES public.branches(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.categories'::regclass AND conname='tenant_integrity_categories_parent_org_fk') THEN
    ALTER TABLE public.categories ADD CONSTRAINT tenant_integrity_categories_parent_org_fk
      FOREIGN KEY(parent_id,organization_id) REFERENCES public.categories(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.products'::regclass AND conname='tenant_integrity_products_category_org_fk') THEN
    ALTER TABLE public.products ADD CONSTRAINT tenant_integrity_products_category_org_fk
      FOREIGN KEY(category_id,organization_id) REFERENCES public.categories(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.orders'::regclass AND conname='tenant_integrity_orders_customer_org_fk') THEN
    ALTER TABLE public.orders ADD CONSTRAINT tenant_integrity_orders_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_carts'::regclass AND conname='tenant_integrity_customer_carts_profile_org_fk') THEN
    ALTER TABLE public.customer_carts ADD CONSTRAINT tenant_integrity_customer_carts_profile_org_fk
      FOREIGN KEY(profile_id,organization_id) REFERENCES public.profiles(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_cart_items'::regclass AND conname='tenant_integrity_customer_cart_items_product_org_fk') THEN
    ALTER TABLE public.customer_cart_items ADD CONSTRAINT tenant_integrity_customer_cart_items_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_orders'::regclass AND conname='tenant_integrity_purchase_orders_supplier_org_fk') THEN
    ALTER TABLE public.purchase_orders ADD CONSTRAINT tenant_integrity_purchase_orders_supplier_org_fk
      FOREIGN KEY(supplier_id,organization_id) REFERENCES public.suppliers(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_orders'::regclass AND conname='tenant_integrity_purchase_orders_warehouse_org_fk') THEN
    ALTER TABLE public.purchase_orders ADD CONSTRAINT tenant_integrity_purchase_orders_warehouse_org_fk
      FOREIGN KEY(warehouse_id,organization_id) REFERENCES public.warehouses(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_order_items'::regclass AND conname='tenant_integrity_po_items_parent_org_fk') THEN
    ALTER TABLE public.purchase_order_items ADD CONSTRAINT tenant_integrity_po_items_parent_org_fk
      FOREIGN KEY(purchase_order_id,organization_id) REFERENCES public.purchase_orders(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_order_items'::regclass AND conname='tenant_integrity_po_items_product_org_fk') THEN
    ALTER TABLE public.purchase_order_items ADD CONSTRAINT tenant_integrity_po_items_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_receipts'::regclass AND conname='tenant_integrity_purchase_receipts_order_org_fk') THEN
    ALTER TABLE public.purchase_receipts ADD CONSTRAINT tenant_integrity_purchase_receipts_order_org_fk
      FOREIGN KEY(purchase_order_id,organization_id) REFERENCES public.purchase_orders(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_receipts'::regclass AND conname='tenant_integrity_purchase_receipts_warehouse_org_fk') THEN
    ALTER TABLE public.purchase_receipts ADD CONSTRAINT tenant_integrity_purchase_receipts_warehouse_org_fk
      FOREIGN KEY(warehouse_id,organization_id) REFERENCES public.warehouses(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_receipt_items'::regclass AND conname='tenant_integrity_receipt_items_receipt_org_fk') THEN
    ALTER TABLE public.purchase_receipt_items ADD CONSTRAINT tenant_integrity_receipt_items_receipt_org_fk
      FOREIGN KEY(receipt_id,organization_id) REFERENCES public.purchase_receipts(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_receipt_items'::regclass AND conname='tenant_integrity_receipt_items_po_item_org_fk') THEN
    ALTER TABLE public.purchase_receipt_items ADD CONSTRAINT tenant_integrity_receipt_items_po_item_org_fk
      FOREIGN KEY(purchase_order_item_id,organization_id) REFERENCES public.purchase_order_items(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.purchase_receipt_items'::regclass AND conname='tenant_integrity_receipt_items_product_org_fk') THEN
    ALTER TABLE public.purchase_receipt_items ADD CONSTRAINT tenant_integrity_receipt_items_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_invoices'::regclass AND conname='tenant_integrity_invoices_customer_org_fk') THEN
    ALTER TABLE public.customer_invoices ADD CONSTRAINT tenant_integrity_invoices_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_invoices'::regclass AND conname='tenant_integrity_invoices_order_org_fk') THEN
    ALTER TABLE public.customer_invoices ADD CONSTRAINT tenant_integrity_invoices_order_org_fk
      FOREIGN KEY(order_id,organization_id) REFERENCES public.orders(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_invoice_items'::regclass AND conname='tenant_integrity_invoice_items_invoice_org_fk') THEN
    ALTER TABLE public.customer_invoice_items ADD CONSTRAINT tenant_integrity_invoice_items_invoice_org_fk
      FOREIGN KEY(invoice_id,organization_id) REFERENCES public.customer_invoices(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_invoice_items'::regclass AND conname='tenant_integrity_invoice_items_product_org_fk') THEN
    ALTER TABLE public.customer_invoice_items ADD CONSTRAINT tenant_integrity_invoice_items_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_payments'::regclass AND conname='tenant_integrity_customer_payments_customer_org_fk') THEN
    ALTER TABLE public.customer_payments ADD CONSTRAINT tenant_integrity_customer_payments_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_payments'::regclass AND conname='tenant_integrity_customer_payments_invoice_org_fk') THEN
    ALTER TABLE public.customer_payments ADD CONSTRAINT tenant_integrity_customer_payments_invoice_org_fk
      FOREIGN KEY(invoice_id,organization_id) REFERENCES public.customer_invoices(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_company_contacts'::regclass AND conname='tenant_integrity_company_contacts_customer_org_fk') THEN
    ALTER TABLE public.customer_company_contacts ADD CONSTRAINT tenant_integrity_company_contacts_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_company_memberships'::regclass AND conname='tenant_integrity_company_memberships_customer_org_fk') THEN
    ALTER TABLE public.customer_company_memberships ADD CONSTRAINT tenant_integrity_company_memberships_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.inventory_transfer_batches'::regclass AND conname='tenant_integrity_transfer_batches_source_org_fk') THEN
    ALTER TABLE public.inventory_transfer_batches ADD CONSTRAINT tenant_integrity_transfer_batches_source_org_fk
      FOREIGN KEY(source_warehouse_id,organization_id) REFERENCES public.warehouses(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.inventory_transfer_batches'::regclass AND conname='tenant_integrity_transfer_batches_destination_org_fk') THEN
    ALTER TABLE public.inventory_transfer_batches ADD CONSTRAINT tenant_integrity_transfer_batches_destination_org_fk
      FOREIGN KEY(destination_warehouse_id,organization_id) REFERENCES public.warehouses(id,organization_id);
  END IF;
END;
$foreign_keys$;
CREATE OR REPLACE FUNCTION public.assert_same_tenant_inventory_product_warehouse()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_product_org uuid; v_warehouse_org uuid;
BEGIN
  SELECT p.organization_id INTO v_product_org FROM public.products AS p WHERE p.id=NEW.product_id;
  SELECT w.organization_id INTO v_warehouse_org FROM public.warehouses AS w WHERE w.id=NEW.warehouse_id;
  IF v_product_org IS NULL OR v_warehouse_org IS NULL OR v_product_org IS DISTINCT FROM v_warehouse_org THEN
    RAISE EXCEPTION USING ERRCODE='23514',
      MESSAGE='inventory product and warehouse must belong to the same organization';
  END IF;
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS tenant_integrity_inventory_balances_product_warehouse ON public.inventory_balances;
CREATE TRIGGER tenant_integrity_inventory_balances_product_warehouse
  BEFORE INSERT OR UPDATE OF product_id, warehouse_id ON public.inventory_balances
  FOR EACH ROW EXECUTE FUNCTION public.assert_same_tenant_inventory_product_warehouse();
DROP TRIGGER IF EXISTS tenant_integrity_inventory_movements_product_warehouse ON public.inventory_movements;
CREATE TRIGGER tenant_integrity_inventory_movements_product_warehouse
  BEFORE INSERT OR UPDATE OF product_id, warehouse_id ON public.inventory_movements
  FOR EACH ROW EXECUTE FUNCTION public.assert_same_tenant_inventory_product_warehouse();
CREATE OR REPLACE FUNCTION public.assert_same_tenant_order_item_product()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_order_org uuid; v_product_org uuid;
BEGIN
  SELECT o.organization_id INTO v_order_org FROM public.orders AS o WHERE o.id=NEW.order_id;
  IF v_order_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='order item must reference an existing order organization';
  END IF;
  IF NEW.product_id IS NOT NULL THEN
    SELECT p.organization_id INTO v_product_org FROM public.products AS p WHERE p.id=NEW.product_id;
    IF v_product_org IS NULL OR v_product_org IS DISTINCT FROM v_order_org THEN
      RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='order item product must belong to the order organization';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS tenant_integrity_order_item_product ON public.order_items;
CREATE TRIGGER tenant_integrity_order_item_product
  BEFORE INSERT OR UPDATE OF order_id, product_id ON public.order_items
  FOR EACH ROW EXECUTE FUNCTION public.assert_same_tenant_order_item_product();
REVOKE ALL ON FUNCTION public.assert_same_tenant_inventory_product_warehouse() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.assert_same_tenant_order_item_product() FROM PUBLIC, anon, authenticated;
COMMENT ON INDEX public.tenant_integrity_products_id_org_uidx IS
  'Composite target for tenant-preserving product foreign keys.';
COMMENT ON CONSTRAINT tenant_integrity_products_category_org_fk ON public.products IS
  'Prevents privileged writes from linking a product to a category owned by another organization.';
COMMENT ON CONSTRAINT tenant_integrity_customer_cart_items_product_org_fk ON public.customer_cart_items IS
  'Prevents a cart item from referencing a product outside the cart organization.';

-- SOURCE: 20261021140000_target_native_tenant_integrity_additional.sql
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_import_jobs_id_org_uidx
  ON public.import_jobs(id, organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_onyx_snapshots_id_org_uidx
  ON public.onyx_snapshots(id, organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_onyx_snapshot_rows_id_org_uidx
  ON public.onyx_snapshot_rows(id, organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_onyx_commands_id_org_uidx
  ON public.onyx_inventory_reconciliation_commands(id, organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_sales_quotes_id_org_uidx
  ON public.sales_quotes(id, organization_id);
CREATE UNIQUE INDEX IF NOT EXISTS tenant_integrity_reorder_templates_id_org_uidx
  ON public.reorder_templates(id, organization_id);
DO $additional_tenant_fks$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_addresses'::regclass AND conname='tenant_integrity_customer_addresses_customer_org_fk') THEN
    ALTER TABLE public.customer_addresses ADD CONSTRAINT tenant_integrity_customer_addresses_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_company_invitations'::regclass AND conname='tenant_integrity_company_invitations_customer_org_fk') THEN
    ALTER TABLE public.customer_company_invitations ADD CONSTRAINT tenant_integrity_company_invitations_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_company_invitations'::regclass AND conname='tenant_integrity_company_invitations_inviter_org_fk') THEN
    ALTER TABLE public.customer_company_invitations ADD CONSTRAINT tenant_integrity_company_invitations_inviter_org_fk
      FOREIGN KEY(invited_by,organization_id) REFERENCES public.profiles(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_company_invitations'::regclass AND conname='tenant_integrity_company_invitations_acceptor_org_fk') THEN
    ALTER TABLE public.customer_company_invitations ADD CONSTRAINT tenant_integrity_company_invitations_acceptor_org_fk
      FOREIGN KEY(accepted_by,organization_id) REFERENCES public.profiles(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_activation_invitations'::regclass AND conname='tenant_integrity_activation_invitations_customer_org_fk') THEN
    ALTER TABLE public.customer_activation_invitations ADD CONSTRAINT tenant_integrity_activation_invitations_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_activation_invitations'::regclass AND conname='tenant_integrity_activation_invitations_inviter_org_fk') THEN
    ALTER TABLE public.customer_activation_invitations ADD CONSTRAINT tenant_integrity_activation_invitations_inviter_org_fk
      FOREIGN KEY(invited_by_profile_id,organization_id) REFERENCES public.profiles(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_activation_invitations'::regclass AND conname='tenant_integrity_activation_invitations_acceptor_org_fk') THEN
    ALTER TABLE public.customer_activation_invitations ADD CONSTRAINT tenant_integrity_activation_invitations_acceptor_org_fk
      FOREIGN KEY(accepted_by_profile_id,organization_id) REFERENCES public.profiles(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_company_memberships'::regclass AND conname='tenant_integrity_company_memberships_profile_org_fk') THEN
    ALTER TABLE public.customer_company_memberships ADD CONSTRAINT tenant_integrity_company_memberships_profile_org_fk
      FOREIGN KEY(profile_id,organization_id) REFERENCES public.profiles(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.customer_company_memberships'::regclass AND conname='tenant_integrity_company_memberships_inviter_org_fk') THEN
    ALTER TABLE public.customer_company_memberships ADD CONSTRAINT tenant_integrity_company_memberships_inviter_org_fk
      FOREIGN KEY(invited_by,organization_id) REFERENCES public.profiles(id,organization_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.storefront_saved_products'::regclass AND conname='tenant_integrity_saved_products_profile_org_fk') THEN
    ALTER TABLE public.storefront_saved_products ADD CONSTRAINT tenant_integrity_saved_products_profile_org_fk
      FOREIGN KEY(profile_id,organization_id) REFERENCES public.profiles(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.storefront_saved_products'::regclass AND conname='tenant_integrity_saved_products_product_org_fk') THEN
    ALTER TABLE public.storefront_saved_products ADD CONSTRAINT tenant_integrity_saved_products_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.inventory_transfers'::regclass AND conname='tenant_integrity_inventory_transfers_product_org_fk') THEN
    ALTER TABLE public.inventory_transfers ADD CONSTRAINT tenant_integrity_inventory_transfers_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.inventory_transfers'::regclass AND conname='tenant_integrity_inventory_transfers_source_warehouse_org_fk') THEN
    ALTER TABLE public.inventory_transfers ADD CONSTRAINT tenant_integrity_inventory_transfers_source_warehouse_org_fk
      FOREIGN KEY(source_warehouse_id,organization_id) REFERENCES public.warehouses(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.inventory_transfers'::regclass AND conname='tenant_integrity_transfer_dest_warehouse_org_fk') THEN
    ALTER TABLE public.inventory_transfers ADD CONSTRAINT tenant_integrity_transfer_dest_warehouse_org_fk
      FOREIGN KEY(destination_warehouse_id,organization_id) REFERENCES public.warehouses(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.inventory_transfers'::regclass AND conname='tenant_integrity_inventory_transfers_actor_org_fk') THEN
    ALTER TABLE public.inventory_transfers ADD CONSTRAINT tenant_integrity_inventory_transfers_actor_org_fk
      FOREIGN KEY(created_by,organization_id) REFERENCES public.profiles(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.onyx_snapshots'::regclass AND conname='tenant_integrity_onyx_snapshot_import_org_fk') THEN
    ALTER TABLE public.onyx_snapshots ADD CONSTRAINT tenant_integrity_onyx_snapshot_import_org_fk
      FOREIGN KEY(source_import_job_id,organization_id) REFERENCES public.import_jobs(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.onyx_snapshot_rows'::regclass AND conname='tenant_integrity_onyx_rows_snapshot_org_fk') THEN
    ALTER TABLE public.onyx_snapshot_rows ADD CONSTRAINT tenant_integrity_onyx_rows_snapshot_org_fk
      FOREIGN KEY(snapshot_id,organization_id) REFERENCES public.onyx_snapshots(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.inventory_reconciliation_runs'::regclass AND conname='tenant_integrity_reconciliation_runs_snapshot_org_fk') THEN
    ALTER TABLE public.inventory_reconciliation_runs ADD CONSTRAINT tenant_integrity_reconciliation_runs_snapshot_org_fk
      FOREIGN KEY(snapshot_id,organization_id) REFERENCES public.onyx_snapshots(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.onyx_inventory_reconciliation_commands'::regclass AND conname='tenant_integrity_onyx_commands_snapshot_org_fk') THEN
    ALTER TABLE public.onyx_inventory_reconciliation_commands ADD CONSTRAINT tenant_integrity_onyx_commands_snapshot_org_fk
      FOREIGN KEY(snapshot_id,organization_id) REFERENCES public.onyx_snapshots(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.onyx_inventory_reconciliation_commands'::regclass AND conname='tenant_integrity_onyx_commands_warehouse_org_fk') THEN
    ALTER TABLE public.onyx_inventory_reconciliation_commands ADD CONSTRAINT tenant_integrity_onyx_commands_warehouse_org_fk
      FOREIGN KEY(warehouse_id,organization_id) REFERENCES public.warehouses(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.onyx_inventory_reconciliation_commands'::regclass AND conname='tenant_integrity_onyx_commands_actor_org_fk') THEN
    ALTER TABLE public.onyx_inventory_reconciliation_commands ADD CONSTRAINT tenant_integrity_onyx_commands_actor_org_fk
      FOREIGN KEY(created_by,organization_id) REFERENCES public.profiles(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.onyx_inventory_reconciliation_items'::regclass AND conname='tenant_integrity_onyx_items_command_org_fk') THEN
    ALTER TABLE public.onyx_inventory_reconciliation_items ADD CONSTRAINT tenant_integrity_onyx_items_command_org_fk
      FOREIGN KEY(command_id,organization_id) REFERENCES public.onyx_inventory_reconciliation_commands(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.onyx_inventory_reconciliation_items'::regclass AND conname='tenant_integrity_onyx_items_snapshot_row_org_fk') THEN
    ALTER TABLE public.onyx_inventory_reconciliation_items ADD CONSTRAINT tenant_integrity_onyx_items_snapshot_row_org_fk
      FOREIGN KEY(snapshot_row_id,organization_id) REFERENCES public.onyx_snapshot_rows(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.onyx_inventory_reconciliation_items'::regclass AND conname='tenant_integrity_onyx_items_product_org_fk') THEN
    ALTER TABLE public.onyx_inventory_reconciliation_items ADD CONSTRAINT tenant_integrity_onyx_items_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.sales_quotes'::regclass AND conname='tenant_integrity_sales_quotes_customer_org_fk') THEN
    ALTER TABLE public.sales_quotes ADD CONSTRAINT tenant_integrity_sales_quotes_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id) ON DELETE RESTRICT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.sales_quote_items'::regclass AND conname='tenant_integrity_sales_quote_items_quote_org_fk') THEN
    ALTER TABLE public.sales_quote_items ADD CONSTRAINT tenant_integrity_sales_quote_items_quote_org_fk
      FOREIGN KEY(quote_id,organization_id) REFERENCES public.sales_quotes(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.sales_quote_items'::regclass AND conname='tenant_integrity_sales_quote_items_product_org_fk') THEN
    ALTER TABLE public.sales_quote_items ADD CONSTRAINT tenant_integrity_sales_quote_items_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id) ON DELETE SET NULL (product_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.reorder_templates'::regclass AND conname='tenant_integrity_reorder_templates_customer_org_fk') THEN
    ALTER TABLE public.reorder_templates ADD CONSTRAINT tenant_integrity_reorder_templates_customer_org_fk
      FOREIGN KEY(customer_id,organization_id) REFERENCES public.customers(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.reorder_templates'::regclass AND conname='tenant_integrity_reorder_templates_source_order_org_fk') THEN
    ALTER TABLE public.reorder_templates ADD CONSTRAINT tenant_integrity_reorder_templates_source_order_org_fk
      FOREIGN KEY(source_order_id,organization_id) REFERENCES public.orders(id,organization_id) ON DELETE SET NULL (source_order_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.reorder_template_items'::regclass AND conname='tenant_integrity_reorder_template_items_template_org_fk') THEN
    ALTER TABLE public.reorder_template_items ADD CONSTRAINT tenant_integrity_reorder_template_items_template_org_fk
      FOREIGN KEY(template_id,organization_id) REFERENCES public.reorder_templates(id,organization_id) ON DELETE CASCADE;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.reorder_template_items'::regclass AND conname='tenant_integrity_reorder_template_items_product_org_fk') THEN
    ALTER TABLE public.reorder_template_items ADD CONSTRAINT tenant_integrity_reorder_template_items_product_org_fk
      FOREIGN KEY(product_id,organization_id) REFERENCES public.products(id,organization_id) ON DELETE SET NULL (product_id);
  END IF;
END;
$additional_tenant_fks$;

-- SOURCE: 20261021150000_customer_cart_atomic_checkout.sql
CREATE OR REPLACE FUNCTION public.convert_customer_cart_after_order_commit()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_cart_id uuid;
  v_cart_snapshot jsonb;
BEGIN
  IF NEW.created_by IS NULL OR NEW.organization_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
        WHERE r.profile_id = NEW.created_by AND r.role = 'customer'
     ) THEN
    RETURN NEW;
  END IF;

  SELECT c.id INTO v_cart_id
    FROM public.customer_carts AS c
   WHERE c.organization_id = NEW.organization_id
     AND c.profile_id = NEW.created_by
     AND c.status = 'active'
   FOR UPDATE;
  IF v_cart_id IS NULL THEN RETURN NEW; END IF;

  IF NOT EXISTS (SELECT 1 FROM public.order_items AS oi WHERE oi.order_id = NEW.id)
     OR EXISTS (
       WITH cart_lines AS (
         SELECT i.product_id, pg_catalog.sum(i.quantity::numeric) AS quantity
           FROM public.customer_cart_items AS i
          WHERE i.organization_id = NEW.organization_id AND i.cart_id = v_cart_id
          GROUP BY i.product_id
       ),
       order_lines AS (
         SELECT oi.product_id, pg_catalog.sum(oi.quantity::numeric) AS quantity
           FROM public.order_items AS oi
          WHERE oi.order_id = NEW.id
          GROUP BY oi.product_id
       )
       SELECT 1
         FROM cart_lines AS c FULL OUTER JOIN order_lines AS o USING (product_id)
        WHERE c.quantity IS DISTINCT FROM o.quantity
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'checkout lines do not match active persistent cart; refresh cart and retry';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object('product_id', i.product_id, 'quantity', i.quantity)
      ORDER BY i.product_id
    ), '[]'::jsonb
  )
    INTO v_cart_snapshot
    FROM public.customer_cart_items AS i
   WHERE i.organization_id = NEW.organization_id AND i.cart_id = v_cart_id;

  UPDATE public.customer_carts AS c
     SET status = 'checked_out', updated_at = pg_catalog.now()
   WHERE c.id = v_cart_id AND c.organization_id = NEW.organization_id
     AND c.profile_id = NEW.created_by AND c.status = 'active';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'active persistent cart changed during checkout; retry order';
  END IF;

  DELETE FROM public.customer_cart_items AS i
   WHERE i.organization_id = NEW.organization_id AND i.cart_id = v_cart_id;

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    NEW.organization_id, NEW.created_by, 'customer.cart.checked_out', 'customer_cart', v_cart_id,
    pg_catalog.jsonb_build_object('status', 'active', 'items', v_cart_snapshot),
    pg_catalog.jsonb_build_object('status', 'checked_out', 'order_id', NEW.id)
  );

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.convert_customer_cart_after_order_commit() FROM PUBLIC, anon, authenticated;
DO $cart_trigger$
BEGIN
  EXECUTE 'DROP TRIGGER IF EXISTS customer_cart_atomic_order_conversion ON public.orders';

  EXECUTE $ddl$
    CREATE CONSTRAINT TRIGGER customer_cart_atomic_order_conversion
      AFTER INSERT ON public.orders
      DEFERRABLE INITIALLY DEFERRED
      FOR EACH ROW EXECUTE FUNCTION public.convert_customer_cart_after_order_commit()
  $ddl$;

  EXECUTE $ddl$
    COMMENT ON FUNCTION public.convert_customer_cart_after_order_commit() IS
      'At transaction commit, converts a customer profile’s active persistent cart only when its product/quantity set matches persisted order_items; mismatch aborts the order transaction.'
  $ddl$;

  EXECUTE $ddl$
    COMMENT ON TRIGGER customer_cart_atomic_order_conversion ON public.orders IS
      'Atomic persistent-cart status transition, line cleanup and actor/tenant audit; uses the existing order RPC without a parallel order or pricing path.'
  $ddl$;
END;
$cart_trigger$;

-- SOURCE: 20261021155000_target_native_import_order_query_indexes.sql
CREATE INDEX IF NOT EXISTS import_job_rows_job_item_code_idx
  ON public.import_job_rows (import_job_id, ((data ->> 'item_code')));
CREATE INDEX IF NOT EXISTS orders_customer_history_idx
  ON public.orders (organization_id, customer_id, created_at DESC, id DESC)
  WHERE customer_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS orders_staff_queue_idx
  ON public.orders (organization_id, status, created_at DESC, id DESC);
COMMENT ON INDEX public.import_job_rows_job_item_code_idx IS
  'Supports job-scoped canonical item_code scans used by import quality/duplicate analysis.';
COMMENT ON INDEX public.orders_customer_history_idx IS
  'Supports tenant-scoped customer order history newest-first.';
COMMENT ON INDEX public.orders_staff_queue_idx IS
  'Supports tenant-scoped staff order queues filtered by status newest-first.';

-- SOURCE: 20261021160000_finance_document_print_pagination.sql
CREATE OR REPLACE FUNCTION public.get_finance_document_print_options(p_limit integer, p_offset integer)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid;
  v_cc bigint; v_ic bigint; v_mc bigint;
  v_customers jsonb; v_invoices jsonb; v_memos jsonb; v_organization_name text;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance()
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to list printable customer documents';
  END IF;

  SELECT NULLIF(pg_catalog.btrim(o.name),'') INTO v_organization_name
    FROM public.organizations o WHERE o.id=v_org AND o.is_active;
  IF v_organization_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='active organization identity is unavailable for financial printing';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='finance print option limit must be between 1 and 500';
  END IF;
  IF p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='finance print option offset must be between 0 and 10000000';
  END IF;

  SELECT count(*) INTO v_cc FROM public.customers c WHERE c.organization_id=v_org;
  SELECT count(*) INTO v_ic FROM public.customer_invoices i WHERE i.organization_id=v_org;
  SELECT count(*) INTO v_mc FROM public.customer_return_credit_memos m
    WHERE m.organization_id=v_org AND m.status IN ('draft','posted');

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',c.id,'customer_code',c.customer_code,
    'business_name',c.business_name,'contact_name',c.contact_name)
    ORDER BY c.business_name,c.customer_code,c.id),'[]'::jsonb) INTO v_customers
  FROM (
    SELECT c.id,c.customer_code,c.business_name,c.contact_name FROM public.customers c
    WHERE c.organization_id=v_org ORDER BY c.business_name,c.customer_code,c.id
    LIMIT p_limit OFFSET p_offset
  ) c;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',i.id,'invoice_number',i.invoice_number,'customer_id',i.customer_id,
    'customer_name',COALESCE(NULLIF(btrim(c.business_name),''),NULLIF(btrim(c.contact_name),''),i.customer_id::text),
    'status',i.status,'issued_at',i.issued_at,'currency',i.currency)
    ORDER BY i.issued_at DESC,i.id),'[]'::jsonb) INTO v_invoices
  FROM (
    SELECT i.id,i.invoice_number,i.customer_id,i.status,i.issued_at,i.currency
    FROM public.customer_invoices i WHERE i.organization_id=v_org
    ORDER BY i.issued_at DESC,i.id LIMIT p_limit OFFSET p_offset
  ) i
  JOIN public.customers c ON c.id=i.customer_id AND c.organization_id=v_org;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',m.id,'memo_number',m.memo_number,'customer_id',m.customer_id,
    'customer_name',COALESCE(NULLIF(btrim(c.business_name),''),NULLIF(btrim(c.contact_name),''),m.customer_id::text),
    'invoice_number',i.invoice_number,'status',m.status,'created_at',m.created_at,'currency',m.currency,
    'total_amount',m.total_amount::text) ORDER BY m.created_at DESC,m.id),'[]'::jsonb) INTO v_memos
  FROM (
    SELECT m.id,m.memo_number,m.customer_id,m.invoice_id,m.status,m.created_at,m.currency,m.total_amount
    FROM public.customer_return_credit_memos m
    WHERE m.organization_id=v_org AND m.status IN ('draft','posted')
    ORDER BY m.created_at DESC,m.id LIMIT p_limit OFFSET p_offset
  ) m
  JOIN public.customers c ON c.id=m.customer_id AND c.organization_id=v_org
  JOIN public.customer_invoices i ON i.id=m.invoice_id AND i.organization_id=v_org;

  RETURN jsonb_build_object(
    'organization_name',v_organization_name,
    'customers',v_customers,'customers_has_more',v_cc>(p_offset::bigint+p_limit::bigint),
    'invoices',v_invoices,'invoices_has_more',v_ic>(p_offset::bigint+p_limit::bigint),
    'credit_memos',v_memos,'credit_memos_has_more',v_mc>(p_offset::bigint+p_limit::bigint),
    'limit',p_limit,'offset',p_offset
  );
END;$function$;
REVOKE ALL ON FUNCTION public.get_finance_document_print_options(integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_finance_document_print_options(integer,integer) TO authenticated;
COMMENT ON FUNCTION public.get_finance_document_print_options(integer,integer) IS
  'Tenant-scoped paginated finance print selectors for active admin, manager and accountant profiles; rows are ordered deterministically and offsets are bounded.';

-- SOURCE: 20261021170000_staff_dashboard_metrics_finance_parity.sql
CREATE OR REPLACE FUNCTION public.get_staff_dashboard_metrics()
RETURNS TABLE(
  orders_total bigint,
  orders_pending bigint,
  orders_confirmed bigint,
  orders_preparing bigint,
  orders_ready bigint,
  orders_completed bigint,
  orders_cancelled bigint,
  completed_sales numeric,
  active_customers bigint,
  active_products bigint,
  available_stock numeric,
  receivables_issued numeric
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF auth.uid() IS NULL
     OR v_actor IS NULL
     OR v_org IS NULL
     OR NOT (public.is_staff() OR public.can_manage_finance()) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active same-organization staff or finance permission required';
  END IF;

  RETURN QUERY
  WITH order_rollup AS (
    SELECT
      count(*)::bigint AS orders_total,
      count(*) FILTER (WHERE o.status = 'pending')::bigint AS orders_pending,
      count(*) FILTER (WHERE o.status = 'confirmed')::bigint AS orders_confirmed,
      count(*) FILTER (WHERE o.status IN ('processing','preparing'))::bigint AS orders_preparing,
      count(*) FILTER (WHERE o.status IN ('shipped','ready','dispatched'))::bigint AS orders_ready,
      count(*) FILTER (WHERE o.status IN ('delivered','completed'))::bigint AS orders_completed,
      count(*) FILTER (WHERE o.status IN ('cancelled','canceled','rejected'))::bigint AS orders_cancelled,
      coalesce(sum(o.total_amount) FILTER (WHERE o.status IN ('delivered','completed')),0)::numeric AS completed_sales
    FROM public.orders o
    WHERE o.organization_id = v_org
  ),
  stock_rows AS (
    SELECT p.unit, ib.id AS balance_id, ib.quantity_available
    FROM public.products p
    JOIN public.warehouses w
      ON w.organization_id = p.organization_id
     AND w.is_active = true
    LEFT JOIN public.inventory_balances ib
      ON ib.product_id = p.id
     AND ib.warehouse_id = w.id
    WHERE p.organization_id = v_org
      AND p.status = 'active'
  ),
  stock_rollup AS (
    SELECT CASE
      WHEN NOT EXISTS (
        SELECT 1 FROM public.products p
         WHERE p.organization_id = v_org AND p.status = 'active'
      ) THEN 0::numeric
      WHEN NOT EXISTS (
        SELECT 1 FROM public.warehouses w
         WHERE w.organization_id = v_org AND w.is_active = true
      ) THEN NULL::numeric
      -- A missing product/warehouse balance is unknown, not a zero balance.
      WHEN count(*) FILTER (WHERE sr.balance_id IS NULL) > 0 THEN NULL::numeric
      -- Piece/carton/kg totals are not physically additive.
      WHEN count(DISTINCT sr.unit) > 1 THEN NULL::numeric
      ELSE coalesce(sum(sr.quantity_available),0)::numeric
    END AS available_stock
    FROM stock_rows sr
  ),
  invoice_balances AS (
    SELECT
      i.id,
      i.currency,
      greatest(i.total_amount - coalesce(sum(cp.amount),0),0)::numeric AS outstanding
    FROM public.customer_invoices i
    LEFT JOIN public.customer_payments cp
      ON cp.invoice_id = i.id
     AND cp.organization_id = i.organization_id
    WHERE i.organization_id = v_org
      AND i.status <> 'void'
    GROUP BY i.id, i.currency, i.total_amount
  ),
  receivables_rollup AS (
    SELECT CASE
      -- Do not add values denominated in different currencies.
      WHEN count(DISTINCT ib.currency) FILTER (WHERE ib.outstanding > 0) > 1 THEN NULL::numeric
      ELSE coalesce(sum(ib.outstanding),0)::numeric
    END AS receivables_issued
    FROM invoice_balances ib
  )
  SELECT
    o.orders_total,
    o.orders_pending,
    o.orders_confirmed,
    o.orders_preparing,
    o.orders_ready,
    o.orders_completed,
    o.orders_cancelled,
    o.completed_sales,
    (SELECT count(*)::bigint
       FROM public.customers c
      WHERE c.organization_id = v_org AND c.status = 'approved') AS active_customers,
    (SELECT count(*)::bigint
       FROM public.products p
      WHERE p.organization_id = v_org AND p.status = 'active') AS active_products,
    s.available_stock,
    r.receivables_issued
  FROM order_rollup o
  CROSS JOIN stock_rollup s
  CROSS JOIN receivables_rollup r;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_staff_dashboard_metrics() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_staff_dashboard_metrics() TO authenticated;
COMMENT ON FUNCTION public.get_staff_dashboard_metrics() IS
  'Read-only tenant-scoped legacy dashboard KPI contract. Stock or receivables are NULL when source coverage or common units/currency is insufficient; no parallel treasury ledger is created.';
DO $block$
BEGIN
  IF has_function_privilege('anon', 'public.get_staff_dashboard_metrics()', 'EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute staff dashboard metrics';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.get_staff_dashboard_metrics()', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must execute staff dashboard metrics';
  END IF;
END;
$block$;

-- SOURCE: 20261021180000_target_native_catalog_trigram_search.sql
DO $trigram$
DECLARE
  v_extension_schema text;
BEGIN
  SELECT n.nspname
    INTO v_extension_schema
    FROM pg_catalog.pg_extension AS e
    JOIN pg_catalog.pg_namespace AS n ON n.oid = e.extnamespace
   WHERE e.extname = 'pg_trgm';

  IF v_extension_schema IS NULL THEN
    IF EXISTS (SELECT 1 FROM pg_catalog.pg_namespace WHERE nspname = 'extensions') THEN
      EXECUTE 'CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions';
    ELSE
      EXECUTE 'CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA public';
    END IF;
    SELECT n.nspname
      INTO v_extension_schema
      FROM pg_catalog.pg_extension AS e
      JOIN pg_catalog.pg_namespace AS n ON n.oid = e.extnamespace
     WHERE e.extname = 'pg_trgm';
  END IF;

  IF v_extension_schema IS NULL THEN
    RAISE EXCEPTION 'pg_trgm must be installed before catalog search indexes are created';
  END IF;

  EXECUTE pg_catalog.format(
    'CREATE INDEX IF NOT EXISTS products_org_name_trgm_idx ON public.products USING gin (name %I.gin_trgm_ops) WHERE status = %L',
    v_extension_schema, 'active'
  );
  EXECUTE pg_catalog.format(
    'CREATE INDEX IF NOT EXISTS products_org_item_code_trgm_idx ON public.products USING gin (item_code %I.gin_trgm_ops) WHERE status = %L',
    v_extension_schema, 'active'
  );
END;
$trigram$;
COMMENT ON INDEX public.products_org_name_trgm_idx IS
  'Partial trigram index for tenant-scoped active product-name substring search.';
COMMENT ON INDEX public.products_org_item_code_trgm_idx IS
  'Partial trigram index for tenant-scoped active product item-code/SKU substring search.';

-- SOURCE: 20261021190000_staff_customer_statement_full_print.sql
CREATE OR REPLACE FUNCTION public.get_staff_customer_account_statement_full(p_customer_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE
  v_base jsonb;
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_ic bigint; v_pc bigint; v_mc bigint; v_total bigint;
  v_invoices jsonb; v_payments jsonb; v_credits jsonb;
BEGIN
  v_base:=public.get_staff_customer_account_statement(p_customer_id);

  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance()
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to print a complete customer account statement';
  END IF;

  SELECT count(*) INTO v_ic FROM public.customer_invoices i
   WHERE i.organization_id=v_org AND i.customer_id=p_customer_id;
  SELECT count(*) INTO v_pc FROM public.customer_payments p
   WHERE p.organization_id=v_org AND p.customer_id=p_customer_id;
  SELECT count(*) INTO v_mc FROM public.customer_return_credit_memos m
   WHERE m.organization_id=v_org AND m.customer_id=p_customer_id AND m.status='posted';
  v_total:=v_ic+v_pc+v_mc;
  IF v_total>10000 THEN
    RAISE EXCEPTION USING ERRCODE='54000',MESSAGE='customer statement exceeds full-print row limit';
  END IF;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id',i.id,'invoice_number',i.invoice_number,'status',i.status,'issued_at',i.issued_at,
    'due_at',i.due_at,'currency',i.currency,'subtotal',i.subtotal::text,'tax_amount',i.tax_amount::text,
    'total_amount',i.total_amount::text,'paid_amount',i.paid_amount::text,'credit_memo_amount',i.credit_memo_amount::text,
    'outstanding_amount',(CASE WHEN i.status='void' THEN 0 ELSE GREATEST(i.total_amount-i.paid_amount-i.credit_memo_amount,0) END)::numeric(15,2)::text
  ) ORDER BY i.issued_at DESC,i.id),'[]'::jsonb) INTO v_invoices
  FROM (
    SELECT ci.*,COALESCE(pb.paid,0)::numeric(15,2) AS paid_amount,
      COALESCE(cb.credited,0)::numeric(15,2) AS credit_memo_amount
    FROM public.customer_invoices ci
    LEFT JOIN (
      SELECT cp.invoice_id,sum(cp.amount)::numeric(15,2) AS paid FROM public.customer_payments cp
      WHERE cp.organization_id=v_org AND cp.customer_id=p_customer_id GROUP BY cp.invoice_id
    ) pb ON pb.invoice_id=ci.id
    LEFT JOIN (
      SELECT cm.invoice_id,sum(cm.total_amount)::numeric(15,2) AS credited FROM public.customer_return_credit_memos cm
      WHERE cm.organization_id=v_org AND cm.customer_id=p_customer_id AND cm.status='posted' GROUP BY cm.invoice_id
    ) cb ON cb.invoice_id=ci.id
    WHERE ci.organization_id=v_org AND ci.customer_id=p_customer_id ORDER BY ci.issued_at DESC,ci.id
  ) i;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id',p.id,'invoice_id',p.invoice_id,'invoice_number',i.invoice_number,
    'currency',i.currency,'amount',p.amount::text,'paid_at',p.paid_at,
    'payment_method',p.payment_method,'reference',p.reference
  ) ORDER BY p.paid_at DESC,p.id),'[]'::jsonb) INTO v_payments
  FROM (
    SELECT cp.* FROM public.customer_payments cp
    WHERE cp.organization_id=v_org AND cp.customer_id=p_customer_id ORDER BY cp.paid_at DESC,cp.id
  ) p
  JOIN public.customer_invoices i ON i.id=p.invoice_id AND i.organization_id=v_org AND i.customer_id=p_customer_id;

  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'id',m.id,'memo_number',m.memo_number,'invoice_id',m.invoice_id,
    'invoice_number',i.invoice_number,'currency',m.currency,'subtotal_amount',m.subtotal_amount::text,
    'tax_amount',m.tax_amount::text,'total_amount',m.total_amount::text,'created_at',m.created_at,'posted_at',m.posted_at
  ) ORDER BY m.posted_at DESC,m.id),'[]'::jsonb) INTO v_credits
  FROM (
    SELECT cm.* FROM public.customer_return_credit_memos cm
    WHERE cm.organization_id=v_org AND cm.customer_id=p_customer_id AND cm.status='posted'
    ORDER BY cm.posted_at DESC,cm.id
  ) m
  JOIN public.customer_invoices i ON i.id=m.invoice_id AND i.organization_id=v_org;

  RETURN v_base || jsonb_build_object(
    'invoices',v_invoices,'payments',v_payments,'credits',v_credits,
    'truncated',jsonb_build_object('invoices',false,'payments',false,'credits',false),
    'record_counts',jsonb_build_object('invoices',v_ic,'payments',v_pc,'credits',v_mc,'total',v_total),
    'full_statement',true
  );
END;$function$;
REVOKE ALL ON FUNCTION public.get_staff_customer_account_statement_full(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_staff_customer_account_statement_full(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_staff_customer_account_statement_full(uuid) IS
  'Finance-only complete customer statement print source. Returns all invoice/payment/posted-credit details up to 10000 total rows; fails closed above the limit instead of printing partial details.';

-- SOURCE: 20261021200000_customer_return_credit_memo_reversal.sql
ALTER TABLE public.customer_return_credit_memos
  ADD COLUMN IF NOT EXISTS reversed_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS reversed_at timestamptz,
  ADD COLUMN IF NOT EXISTS reversal_reason text,
  ADD COLUMN IF NOT EXISTS reversal_journal_entry_id uuid;
DO $migration$
DECLARE
  v_constraint record;
BEGIN
  FOR v_constraint IN
    SELECT conname FROM pg_catalog.pg_constraint
     WHERE conrelid='public.customer_return_credit_memos'::regclass
       AND contype='c'
       AND pg_catalog.pg_get_constraintdef(oid) ILIKE '%status%'
  LOOP
    EXECUTE pg_catalog.format('ALTER TABLE public.customer_return_credit_memos DROP CONSTRAINT %I',v_constraint.conname);
  END LOOP;
END;
$migration$;
ALTER TABLE public.customer_return_credit_memos
  ADD CONSTRAINT customer_return_credit_memos_org_reversal_journal_fk
    FOREIGN KEY (organization_id,reversal_journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  ADD CONSTRAINT customer_return_credit_memos_status_reversal_guard CHECK (
    (status='draft'
      AND posted_by_profile_id IS NULL AND posted_at IS NULL
      AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL
      AND reversed_by_profile_id IS NULL AND reversed_at IS NULL AND reversal_reason IS NULL
      AND reversal_journal_entry_id IS NULL)
    OR
    (status='posted'
      AND posted_by_profile_id IS NOT NULL AND posted_at IS NOT NULL
      AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL
      AND reversed_by_profile_id IS NULL AND reversed_at IS NULL AND reversal_reason IS NULL
      AND reversal_journal_entry_id IS NULL)
    OR
    (status='void'
      AND posted_by_profile_id IS NULL AND posted_at IS NULL
      AND voided_by_profile_id IS NOT NULL AND voided_at IS NOT NULL
      AND pg_catalog.char_length(pg_catalog.btrim(COALESCE(void_reason,''))) BETWEEN 5 AND 500
      AND reversed_by_profile_id IS NULL AND reversed_at IS NULL AND reversal_reason IS NULL
      AND reversal_journal_entry_id IS NULL)
    OR
    (status='reversed'
      AND posted_by_profile_id IS NOT NULL AND posted_at IS NOT NULL
      AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL
      AND reversed_by_profile_id IS NOT NULL AND reversed_at IS NOT NULL
      AND pg_catalog.char_length(pg_catalog.btrim(COALESCE(reversal_reason,''))) BETWEEN 5 AND 500
      AND reversal_journal_entry_id IS NOT NULL)
  );
DROP INDEX IF EXISTS public.customer_return_credit_memos_one_active_per_request_uq;
CREATE UNIQUE INDEX customer_return_credit_memos_one_active_per_request_uq
  ON public.customer_return_credit_memos(organization_id,return_request_id)
  WHERE status IN ('draft','posted','reversed');
CREATE TABLE IF NOT EXISTS public.accounting_return_credit_memo_reversals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  credit_memo_id uuid NOT NULL,
  original_journal_entry_id uuid NOT NULL,
  reversal_journal_entry_id uuid NOT NULL,
  source_amount numeric(15,2) NOT NULL CHECK (source_amount > 0),
  source_currency text NOT NULL CHECK (source_currency ~ '^[A-Z]{3}$'),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  reason text NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(reason)) BETWEEN 5 AND 500),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  reversed_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT accounting_return_credit_memo_reversals_org_memo_uq UNIQUE (organization_id,credit_memo_id),
  CONSTRAINT accounting_return_credit_memo_reversals_org_journal_uq UNIQUE (organization_id,reversal_journal_entry_id),
  CONSTRAINT accounting_return_credit_memo_reversals_org_key_uq UNIQUE (organization_id,idempotency_key),
  CONSTRAINT accounting_return_credit_memo_reversals_org_memo_fk
    FOREIGN KEY (organization_id,credit_memo_id)
    REFERENCES public.customer_return_credit_memos(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT accounting_return_credit_memo_reversals_org_original_journal_fk
    FOREIGN KEY (organization_id,original_journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT accounting_return_credit_memo_reversals_org_reversal_journal_fk
    FOREIGN KEY (organization_id,reversal_journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."accounting_return_credit_memo_reversals" TO service_role;
ALTER TABLE public.accounting_return_credit_memo_reversals ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.accounting_return_credit_memo_reversals FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.accounting_return_credit_memo_reversals TO authenticated;
GRANT ALL ON TABLE public.accounting_return_credit_memo_reversals TO service_role;
DROP POLICY IF EXISTS accounting_return_credit_memo_reversals_finance_read
  ON public.accounting_return_credit_memo_reversals;
CREATE POLICY accounting_return_credit_memo_reversals_finance_read
  ON public.accounting_return_credit_memo_reversals
  FOR SELECT TO authenticated
  USING (public.can_manage_finance() AND organization_id=public.current_organization_id());
CREATE OR REPLACE FUNCTION public.reverse_customer_return_credit_memo(
  p_credit_memo_id uuid,p_reason text,p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_reason text:=pg_catalog.btrim(COALESCE(p_reason,''));
  v_memo public.customer_return_credit_memos%ROWTYPE;
  v_source public.accounting_return_credit_memo_postings%ROWTYPE;
  v_original public.accounting_journal_entries%ROWTYPE;
  v_reversal public.accounting_journal_entries%ROWTYPE;
  v_existing public.accounting_return_credit_memo_reversals%ROWTYPE;
  v_line_count integer;
  v_debit numeric(15,2);
  v_credit numeric(15,2);
  v_fingerprint text;
  v_post_result jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to reverse a posted return credit memo';
  END IF;
  IF p_credit_memo_id IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(v_reason) NOT BETWEEN 5 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo id, idempotency key and a 5-500 character reversal reason are required';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':return-credit-memo-reversal:'||p_credit_memo_id::text,0)
  );
  SELECT m.* INTO v_memo FROM public.customer_return_credit_memos m
   WHERE m.id=p_credit_memo_id AND m.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='return credit memo not found in this organization';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'organization_id',v_org,'credit_memo_id',v_memo.id,'reason',v_reason,
    'source_amount',v_memo.total_amount::text,'source_currency',v_memo.currency
  )::text);

  SELECT r.* INTO v_existing FROM public.accounting_return_credit_memo_reversals r
   WHERE r.organization_id=v_org AND r.credit_memo_id=v_memo.id FOR UPDATE;
  IF FOUND THEN
    IF v_existing.idempotency_key IS DISTINCT FROM p_idempotency_key
       OR v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='return credit memo was already reversed; its original reversal is immutable';
    END IF;
    SELECT e.* INTO v_reversal FROM public.accounting_journal_entries e
     WHERE e.id=v_existing.reversal_journal_entry_id AND e.organization_id=v_org;
    IF NOT FOUND OR v_reversal.status<>'posted' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='recorded credit memo reversal journal is not posted; manual reconciliation required';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'credit_memo_id',v_memo.id,'memo_number',v_memo.memo_number,'status',v_memo.status,
      'original_journal_entry_id',v_existing.original_journal_entry_id,
      'reversal_journal_entry_id',v_reversal.id,'reversal_journal_entry_number',v_reversal.entry_number::text,
      'reversal_status',v_reversal.status,'reason',v_existing.reason,'replayed',true
    );
  END IF;
  IF v_memo.status<>'posted' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a posted return credit memo can be reversed; void unposted drafts separately';
  END IF;
  IF v_memo.currency<>'YER' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo currency has no approved reversal policy';
  END IF;

  SELECT sp.* INTO v_source FROM public.accounting_return_credit_memo_postings sp
   WHERE sp.organization_id=v_org AND sp.credit_memo_id=v_memo.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo is missing its authoritative accounting source link';
  END IF;
  SELECT e.* INTO v_original FROM public.accounting_journal_entries e
   WHERE e.id=v_source.journal_entry_id AND e.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_original.status<>'posted'
     OR v_original.source_type<>'customer_return_credit_memo'
     OR v_original.source_reference IS DISTINCT FROM v_memo.id::text
     OR v_source.source_amount IS DISTINCT FROM v_memo.total_amount
     OR v_source.source_currency IS DISTINCT FROM v_memo.currency
     OR v_source.payload_fingerprint IS DISTINCT FROM v_memo.payload_fingerprint
     OR v_original.idempotency_key IS DISTINCT FROM v_source.idempotency_key THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='posted source credit memo and original journal do not reconcile';
  END IF;

  SELECT pg_catalog.count(*)::integer,COALESCE(pg_catalog.sum(l.debit),0)::numeric(15,2),
         COALESCE(pg_catalog.sum(l.credit),0)::numeric(15,2)
    INTO v_line_count,v_debit,v_credit FROM public.accounting_journal_lines l
   WHERE l.organization_id=v_org AND l.journal_entry_id=v_original.id;
  IF v_line_count<2 OR v_debit<=0 OR v_debit<>v_credit
     OR v_debit IS DISTINCT FROM v_memo.total_amount OR v_credit IS DISTINCT FROM v_memo.total_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original credit memo journal does not balance to the exact memo amount';
  END IF;
  IF EXISTS (SELECT 1 FROM public.accounting_journal_entries e
    WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used by another operation';
  END IF;

  INSERT INTO public.accounting_journal_entries(
    organization_id,entry_date,description,source_type,source_reference,status,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,(pg_catalog.now() AT TIME ZONE 'UTC')::date,'عكس إشعار دائن '||v_memo.memo_number,
    'adjustment','customer-return-credit-memo-reversal:'||v_memo.id::text,'draft',p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_reversal;
  INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
  SELECT v_org,v_reversal.id,l.line_number,l.account_id,l.credit,l.debit,
         pg_catalog.left('عكس: '||COALESCE(l.memo,'سطر القيد الأصلي'),300)
    FROM public.accounting_journal_lines l
   WHERE l.organization_id=v_org AND l.journal_entry_id=v_original.id
   ORDER BY l.line_number;
  INSERT INTO public.accounting_return_credit_memo_reversals(
    organization_id,credit_memo_id,original_journal_entry_id,reversal_journal_entry_id,
    source_amount,source_currency,idempotency_key,payload_fingerprint,reason,created_by_profile_id
  ) VALUES (
    v_org,v_memo.id,v_original.id,v_reversal.id,v_memo.total_amount,v_memo.currency,
    p_idempotency_key,v_fingerprint,v_reason,v_actor
  );

  v_post_result:=public.post_general_journal_entry(v_reversal.id);
  IF pg_catalog.jsonb_typeof(v_post_result) IS DISTINCT FROM 'object'
     OR v_post_result->>'status' IS DISTINCT FROM 'posted' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ledger did not confirm reversal journal posting';
  END IF;
  UPDATE public.customer_return_credit_memos
     SET status='reversed',reversed_by_profile_id=v_actor,reversed_at=pg_catalog.now(),
         reversal_reason=v_reason,reversal_journal_entry_id=v_reversal.id
   WHERE id=v_memo.id AND organization_id=v_org AND status='posted';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='credit memo changed before reversal committed; retry using same idempotency key';
  END IF;
  UPDATE public.customers SET current_balance=COALESCE(current_balance,0)+v_memo.total_amount,
         updated_at=pg_catalog.now()
   WHERE id=v_memo.customer_id AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'accounting.customer_return_credit_memo_reversed','customer_return_credit_memo',v_memo.id,
    pg_catalog.jsonb_build_object('status','posted','journal_entry_id',v_original.id,'total_amount',v_memo.total_amount::text),
    pg_catalog.jsonb_build_object('status','reversed','reversal_journal_entry_id',v_reversal.id,
      'reversal_entry_number',v_reversal.entry_number::text,'reason',v_reason,'total_amount',v_memo.total_amount::text,'currency',v_memo.currency));
  RETURN pg_catalog.jsonb_build_object(
    'credit_memo_id',v_memo.id,'memo_number',v_memo.memo_number,'status','reversed',
    'original_journal_entry_id',v_original.id,'reversal_journal_entry_id',v_reversal.id,
    'reversal_journal_entry_number',v_reversal.entry_number::text,'reversal_status','posted','reason',v_reason,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.reverse_customer_return_credit_memo(uuid,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.reverse_customer_return_credit_memo(uuid,text,uuid) TO authenticated;
COMMENT ON FUNCTION public.reverse_customer_return_credit_memo(uuid,text,uuid) IS
  'Posts one balanced source-linked counter-entry for a posted return credit memo; preserves the original journal, restores receivables, audits the actor, and never performs a cash refund or stock movement.';
CREATE OR REPLACE FUNCTION public.fetch_customer_return_credit_memo_queue(p_limit integer DEFAULT 50)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_result jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to review customer return credits';
  END IF;
  IF p_limit IS NULL OR p_limit<1 OR p_limit>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo queue limit must be between 1 and 100';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'accounts',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',a.id,'code',a.code,'name',a.name,'account_type',a.account_type
      ) ORDER BY a.account_type,a.code,a.id)
      FROM public.accounting_accounts a
      WHERE a.organization_id=v_org AND a.is_active
        AND a.account_type IN ('asset','revenue','liability')
    ),'[]'::jsonb),
    'requests',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'request_id',r.id,
        'request_number',r.request_number,
        'order_id',r.order_id,
        'order_number',o.order_number,
        'customer_id',r.customer_id,
        'customer_name',COALESCE(NULLIF(pg_catalog.btrim(c.business_name),''),NULLIF(pg_catalog.btrim(c.contact_name),''),c.id::text),
        'created_at',r.created_at,
        'invoice_id',i.id,
        'invoice_number',i.invoice_number,
        'currency',i.currency,
        'invoice_subtotal',i.subtotal,
        'invoice_tax_amount',i.tax_amount,
        'invoice_total_amount',i.total_amount,
        'invoice_status',i.status,
        'invoice_totals_reconcile',COALESCE(i.subtotal+i.tax_amount=i.total_amount,false),
        'mapping_ready',COALESCE(lines.mapping_ready,false)
          AND i.id IS NOT NULL AND i.status<>'void' AND i.currency='YER'
          AND i.subtotal>=0 AND i.tax_amount>=0 AND i.total_amount>0
          AND pg_catalog.round(i.subtotal+i.tax_amount,2)=i.total_amount,
        'items',COALESCE(lines.items,'[]'::jsonb),
        'credit_memo',memo.data
      ) ORDER BY r.created_at,r.id)
      FROM (
        SELECT rr.*
          FROM public.customer_return_requests rr
         WHERE rr.organization_id=v_org AND rr.status='received'
         ORDER BY rr.created_at DESC,rr.id
         LIMIT p_limit
      ) r
      JOIN public.orders o ON o.id=r.order_id AND o.organization_id=r.organization_id
      JOIN public.customers c ON c.id=r.customer_id AND c.organization_id=r.organization_id
      LEFT JOIN LATERAL (
        SELECT ci.*
          FROM public.customer_invoices ci
         WHERE ci.organization_id=v_org AND ci.order_id=r.order_id AND ci.customer_id=r.customer_id
         ORDER BY ci.issued_at DESC,ci.id DESC
         LIMIT 1
      ) i ON true
      LEFT JOIN LATERAL (
        SELECT
          COALESCE(pg_catalog.bool_and(
            ciitem.id IS NOT NULL
            AND q.received_quantity=ri.requested_quantity
            AND q.received_quantity + COALESCE(credit_history.returned_quantity,0) <= COALESCE(ciitem.quantity,0)
          ),false) AS mapping_ready,
          pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'request_item_id',ri.id,
            'order_item_id',ri.order_item_id,
            'product_id',ri.product_id,
            'item_code',ri.item_code_snapshot,
            'product_name',ri.product_name_snapshot,
            'unit',ri.unit_snapshot,
            'requested_quantity',ri.requested_quantity,
            'received_quantity',q.received_quantity,
            'invoice_item_id',ciitem.id,
            'invoice_item_quantity',ciitem.quantity,
            'invoice_item_line_total',ciitem.line_total,
            'already_credited_quantity',COALESCE(credit_history.returned_quantity,0),
            'remaining_invoice_quantity',GREATEST(COALESCE(ciitem.quantity,0)-COALESCE(credit_history.returned_quantity,0),0)
          ) ORDER BY ri.created_at,ri.id) AS items
        FROM public.customer_return_request_items ri
        LEFT JOIN LATERAL (
          SELECT COALESCE(pg_catalog.sum(rli.received_quantity),0)::numeric(15,3) AS received_quantity
            FROM public.customer_return_receipt_items rli
           WHERE rli.organization_id=v_org AND rli.request_item_id=ri.id
        ) q ON true
        LEFT JOIN public.customer_invoice_items ciitem
          ON ciitem.organization_id=v_org AND ciitem.invoice_id=i.id AND ciitem.order_item_id=ri.order_item_id
        LEFT JOIN LATERAL (
          SELECT COALESCE(pg_catalog.sum(mi.returned_quantity),0)::numeric(15,3) AS returned_quantity
            FROM public.customer_return_credit_memo_items mi
            JOIN public.customer_return_credit_memos m
              ON m.id=mi.credit_memo_id AND m.organization_id=mi.organization_id
           WHERE mi.organization_id=v_org AND mi.invoice_item_id=ciitem.id AND m.status IN ('draft','posted','reversed')
        ) credit_history ON true
        WHERE ri.organization_id=v_org AND ri.return_request_id=r.id
      ) lines ON true
      LEFT JOIN LATERAL (
        SELECT pg_catalog.jsonb_build_object(
          'id',m.id,'memo_number',m.memo_number,'status',m.status,
          'currency',m.currency,'subtotal_amount',m.subtotal_amount,
          'tax_amount',m.tax_amount,'total_amount',m.total_amount,
          'journal_entry_id',je.id,'journal_entry_number',je.entry_number::text,
          'journal_status',je.status,
          'receivable_account_id',sp.receivable_account_id,
          'revenue_account_id',sp.revenue_account_id,'tax_account_id',sp.tax_account_id,
          'created_at',m.created_at,'posted_at',m.posted_at,
          'reversed_at',m.reversed_at,'reversal_reason',m.reversal_reason,
          'reversal_journal_entry_id',rj.id,
          'reversal_journal_entry_number',rj.entry_number::text
        ) AS data
        FROM public.customer_return_credit_memos m
        JOIN public.accounting_return_credit_memo_postings sp
          ON sp.organization_id=m.organization_id AND sp.credit_memo_id=m.id
        JOIN public.accounting_journal_entries je
          ON je.organization_id=sp.organization_id AND je.id=sp.journal_entry_id
        LEFT JOIN public.accounting_return_credit_memo_reversals rev
          ON rev.organization_id=m.organization_id AND rev.credit_memo_id=m.id
        LEFT JOIN public.accounting_journal_entries rj
          ON rj.organization_id=rev.organization_id AND rj.id=rev.reversal_journal_entry_id
        WHERE m.organization_id=v_org AND m.return_request_id=r.id AND m.status<>'void'
        ORDER BY m.created_at DESC,m.id DESC
        LIMIT 1
      ) memo ON true
    ),'[]'::jsonb)
  ) INTO v_result;
  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.prepare_customer_return_credit_memo(
  p_return_request_id uuid,
  p_receivable_account_id uuid,
  p_revenue_account_id uuid,
  p_tax_account_id uuid,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_request public.customer_return_requests%ROWTYPE;
  v_invoice public.customer_invoices%ROWTYPE;
  v_existing record;
  v_line record;
  v_item jsonb;
  v_source_lines jsonb:='[]'::jsonb;
  v_final_lines jsonb:='[]'::jsonb;
  v_request_item_id uuid;
  v_invoice_item_id uuid;
  v_order_item_id uuid;
  v_returned_quantity numeric(15,3);
  v_invoice_quantity numeric(15,3);
  v_invoice_line_total numeric(15,2);
  v_prior_quantity numeric(15,3);
  v_prior_subtotal numeric(15,2);
  v_priormemo_subtotal numeric(15,2):=0;
  v_line_subtotal numeric(15,2);
  v_subtotal numeric(15,2):=0;
  v_prior_tax numeric(15,2):=0;
  v_tax numeric(15,2):=0;
  v_total numeric(15,2):=0;
  v_line_count integer:=0;
  v_fingerprint text;
  v_memo_id uuid;
  v_memo_number text;
  v_entry public.accounting_journal_entries%ROWTYPE;
  v_replay_status text;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to prepare customer return credit memos';
  END IF;
  IF p_return_request_id IS NULL OR p_receivable_account_id IS NULL OR p_revenue_account_id IS NULL OR p_idempotency_key IS NULL
     OR p_receivable_account_id=p_revenue_account_id
     OR p_receivable_account_id=p_tax_account_id
     OR p_revenue_account_id=p_tax_account_id THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='return request, distinct accounts and idempotency key are required';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':return-credit-memo:'||p_return_request_id::text,0)
  );
  SELECT rr.* INTO v_request
    FROM public.customer_return_requests rr
   WHERE rr.id=p_return_request_id AND rr.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND OR v_request.status<>'received' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only fully received customer returns can be credited';
  END IF;

  SELECT ci.* INTO v_invoice
    FROM public.customer_invoices ci
   WHERE ci.organization_id=v_org AND ci.order_id=v_request.order_id AND ci.customer_id=v_request.customer_id
   ORDER BY ci.issued_at DESC,ci.id DESC
   LIMIT 1
   FOR UPDATE;
  IF NOT FOUND OR v_invoice.status='void' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='active source invoice for this return could not be resolved';
  END IF;
  IF v_invoice.currency<>'YER' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only YER invoices can be credited until an approved foreign-exchange policy exists';
  END IF;
  IF v_invoice.total_amount<=0 OR v_invoice.subtotal<0 OR v_invoice.tax_amount<0
     OR pg_catalog.round(v_invoice.subtotal+v_invoice.tax_amount,2) IS DISTINCT FROM v_invoice.total_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice subtotal, stored tax and total do not reconcile; manual source review required';
  END IF;
  IF v_invoice.tax_amount>0 AND v_invoice.subtotal<=0 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='taxed invoice has no positive subtotal; manual tax allocation is required';
  END IF;
  IF (v_invoice.tax_amount>0 AND p_tax_account_id IS NULL) OR (v_invoice.tax_amount=0 AND p_tax_account_id IS NOT NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='select an active tax liability account only when the source invoice contains tax';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=p_receivable_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='asset') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receivable account must be an active asset account in this organization';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=p_revenue_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='revenue') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='sales-return account must be an active revenue account in this organization';
  END IF;
  IF v_invoice.tax_amount>0 AND NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=p_tax_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='liability') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='tax account must be an active liability account in this organization';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.customer_invoice_items ci WHERE ci.organization_id=v_org AND ci.invoice_id=v_invoice.id) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice has no source lines; manual source review required';
  END IF;
  IF (SELECT COALESCE(pg_catalog.sum(ci.line_total),0)::numeric(15,2)
        FROM public.customer_invoice_items ci WHERE ci.organization_id=v_org AND ci.invoice_id=v_invoice.id)
       IS DISTINCT FROM v_invoice.subtotal THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice line amounts do not reconcile to subtotal; manual source review required';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM public.customer_return_request_items ri
      LEFT JOIN LATERAL (
        SELECT COALESCE(pg_catalog.sum(rli.received_quantity),0)::numeric(15,3) AS received_quantity
          FROM public.customer_return_receipt_items rli
         WHERE rli.organization_id=v_org AND rli.request_item_id=ri.id
      ) received ON true
     WHERE ri.organization_id=v_org AND ri.return_request_id=v_request.id
       AND received.received_quantity IS DISTINCT FROM ri.requested_quantity
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='return request has an unreceived or inconsistent quantity; no credit memo was prepared';
  END IF;
  IF EXISTS (
    SELECT 1
      FROM public.customer_return_request_items ri
      LEFT JOIN public.customer_invoice_items ci
        ON ci.organization_id=v_org AND ci.invoice_id=v_invoice.id AND ci.order_item_id=ri.order_item_id
     WHERE ri.organization_id=v_org AND ri.return_request_id=v_request.id AND ci.id IS NULL
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='one or more return lines lack an unambiguous invoice-line link; manual source mapping is required';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'request_item_id',ri.id,
    'invoice_item_id',ci.id,
    'order_item_id',ri.order_item_id,
    'returned_quantity',received.received_quantity,
    'invoice_item_quantity',ci.quantity,
    'invoice_item_line_total',ci.line_total,
    'product_id',ci.product_id,
    'item_code',ci.item_code,
    'description',ci.description,
    'unit',ci.unit
  ) ORDER BY ri.created_at,ri.id),'[]'::jsonb)
    INTO v_source_lines
    FROM public.customer_return_request_items ri
    JOIN public.customer_invoice_items ci
      ON ci.organization_id=v_org AND ci.invoice_id=v_invoice.id AND ci.order_item_id=ri.order_item_id
    LEFT JOIN LATERAL (
      SELECT COALESCE(pg_catalog.sum(rli.received_quantity),0)::numeric(15,3) AS received_quantity
        FROM public.customer_return_receipt_items rli
       WHERE rli.organization_id=v_org AND rli.request_item_id=ri.id
    ) received ON true
   WHERE ri.organization_id=v_org AND ri.return_request_id=v_request.id;
  IF pg_catalog.jsonb_array_length(v_source_lines)<1 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='return invoice source lines are empty';
  END IF;

  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'source_type','customer_return_credit_memo',
    'organization_id',v_org,'return_request_id',v_request.id,'invoice_id',v_invoice.id,
    'currency',v_invoice.currency,'invoice_subtotal',v_invoice.subtotal::text,
    'invoice_tax_amount',v_invoice.tax_amount::text,'invoice_total_amount',v_invoice.total_amount::text,
    'receivable_account_id',p_receivable_account_id,'revenue_account_id',p_revenue_account_id,
    'tax_account_id',p_tax_account_id,'lines',v_source_lines
  )::text);

  IF EXISTS (
    SELECT 1 FROM public.customer_return_credit_memos m
     WHERE m.organization_id=v_org AND m.return_request_id=v_request.id AND m.status='reversed'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='this physical return already has a reversed credit memo; its returned quantity remains consumed and cannot be credited again';
  END IF;

  SELECT m.id,m.memo_number,m.status,m.payload_fingerprint,m.subtotal_amount,m.tax_amount,m.total_amount,
         sp.journal_entry_id,je.entry_number,je.status AS journal_status
    INTO v_existing
    FROM public.customer_return_credit_memos m
    JOIN public.accounting_return_credit_memo_postings sp
      ON sp.organization_id=m.organization_id AND sp.credit_memo_id=m.id
    JOIN public.accounting_journal_entries je
      ON je.organization_id=sp.organization_id AND je.id=sp.journal_entry_id
   WHERE m.organization_id=v_org AND m.return_request_id=v_request.id AND m.status IN ('draft','posted')
   ORDER BY m.created_at DESC,m.id DESC
   LIMIT 1
   FOR UPDATE OF m,je;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='return request already has a credit memo with a different source payload or account mapping';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'credit_memo_id',v_existing.id,'memo_number',v_existing.memo_number,'status',v_existing.status,
      'journal_entry_id',v_existing.journal_entry_id,'journal_entry_number',v_existing.entry_number::text,
      'journal_status',v_existing.journal_status,'subtotal_amount',v_existing.subtotal_amount::text,
      'tax_amount',v_existing.tax_amount::text,'total_amount',v_existing.total_amount::text,
      'currency',v_invoice.currency,'replayed',true
    );
  END IF;

  IF EXISTS(SELECT 1 FROM public.customer_return_credit_memos m WHERE m.organization_id=v_org AND m.idempotency_key=p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo idempotency key has already been used';
  END IF;
  IF EXISTS(SELECT 1 FROM public.accounting_journal_entries je WHERE je.organization_id=v_org AND je.idempotency_key=p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used for another entry';
  END IF;

  FOR v_item IN SELECT value FROM pg_catalog.jsonb_array_elements(v_source_lines) AS entry(value)
  LOOP
    v_request_item_id:=(v_item->>'request_item_id')::uuid;
    v_invoice_item_id:=(v_item->>'invoice_item_id')::uuid;
    v_order_item_id:=(v_item->>'order_item_id')::uuid;
    v_returned_quantity:=(v_item->>'returned_quantity')::numeric;
    v_invoice_quantity:=(v_item->>'invoice_item_quantity')::numeric;
    v_invoice_line_total:=(v_item->>'invoice_item_line_total')::numeric;

    SELECT COALESCE(pg_catalog.sum(mi.returned_quantity),0)::numeric(15,3)
      INTO v_prior_quantity
      FROM public.customer_return_credit_memo_items mi
      JOIN public.customer_return_credit_memos m
        ON m.organization_id=mi.organization_id AND m.id=mi.credit_memo_id
     WHERE mi.organization_id=v_org AND mi.invoice_item_id=v_invoice_item_id
       AND m.status IN ('draft','posted','reversed');
    SELECT COALESCE(pg_catalog.sum(mi.credited_subtotal),0)::numeric(15,2)
      INTO v_prior_subtotal
      FROM public.customer_return_credit_memo_items mi
      JOIN public.customer_return_credit_memos m
        ON m.organization_id=mi.organization_id AND m.id=mi.credit_memo_id
     WHERE mi.organization_id=v_org AND mi.invoice_item_id=v_invoice_item_id
       AND m.status IN ('draft','posted');
    IF v_returned_quantity<=0 OR v_invoice_quantity<=0
       OR v_returned_quantity+v_prior_quantity>v_invoice_quantity THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credited return quantity exceeds the remaining invoice line quantity';
    END IF;

    v_line_subtotal:=LEAST(
      pg_catalog.round(v_invoice_line_total*v_returned_quantity/v_invoice_quantity,2),
      GREATEST(v_invoice_line_total-v_prior_subtotal,0)
    );
    v_subtotal:=v_subtotal+v_line_subtotal;
    v_final_lines:=v_final_lines || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'request_item_id',v_request_item_id,'invoice_item_id',v_invoice_item_id,'order_item_id',v_order_item_id,
      'returned_quantity',v_returned_quantity,'credited_subtotal',v_line_subtotal,
      'product_id',v_item->'product_id','item_code',v_item->'item_code',
      'description',v_item->'description','unit',v_item->'unit'
    ));
    v_line_count:=v_line_count+1;
  END LOOP;
  v_subtotal:=v_subtotal::numeric(15,2);
  SELECT COALESCE(pg_catalog.sum(m.tax_amount),0)::numeric(15,2)
    INTO v_prior_tax
    FROM public.customer_return_credit_memos m
   WHERE m.organization_id=v_org AND m.invoice_id=v_invoice.id AND m.status IN ('draft','posted');
  IF v_invoice.tax_amount>0 THEN
    v_tax:=LEAST(
      pg_catalog.round(v_invoice.tax_amount*v_subtotal/v_invoice.subtotal,2),
      GREATEST(v_invoice.tax_amount-v_prior_tax,0)
    );
  END IF;
  v_total:=(v_subtotal+v_tax)::numeric(15,2);
  SELECT COALESCE(pg_catalog.sum(m.subtotal_amount),0)::numeric(15,2)
    INTO v_priormemo_subtotal
    FROM public.customer_return_credit_memos m
   WHERE m.organization_id=v_org AND m.invoice_id=v_invoice.id AND m.status IN ('draft','posted');
  IF v_subtotal<=0 OR v_total<=0 OR v_subtotal+v_priormemo_subtotal>v_invoice.subtotal THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='return does not produce a positive and unreconciled source credit; manual review required';
  END IF;

  v_memo_id:=gen_random_uuid();
  v_memo_number:='CRM-'||pg_catalog.to_char(pg_catalog.now(),'YYYYMMDD')||'-'||
    pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(v_memo_id::text,'-',''),1,8));
  INSERT INTO public.customer_return_credit_memos(
    id,organization_id,return_request_id,invoice_id,customer_id,memo_number,status,currency,
    subtotal_amount,tax_amount,total_amount,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_memo_id,v_org,v_request.id,v_invoice.id,v_invoice.customer_id,v_memo_number,'draft',v_invoice.currency,
    v_subtotal,v_tax,v_total,p_idempotency_key,v_fingerprint,v_actor
  );

  FOR v_item IN SELECT value FROM pg_catalog.jsonb_array_elements(v_final_lines) AS entry(value)
  LOOP
    INSERT INTO public.customer_return_credit_memo_items(
      organization_id,credit_memo_id,return_request_item_id,invoice_item_id,order_item_id,product_id,
      item_code_snapshot,description_snapshot,unit_snapshot,returned_quantity,credited_subtotal
    ) VALUES (
      v_org,v_memo_id,(v_item->>'request_item_id')::uuid,(v_item->>'invoice_item_id')::uuid,
      (v_item->>'order_item_id')::uuid,
      NULLIF(v_item->>'product_id','null')::uuid,
      NULLIF(v_item->>'item_code','null'),COALESCE(v_item->>'description',''),NULLIF(v_item->>'unit','null'),
      (v_item->>'returned_quantity')::numeric,(v_item->>'credited_subtotal')::numeric
    );
  END LOOP;

  INSERT INTO public.accounting_journal_entries(
    organization_id,entry_date,description,source_type,source_reference,status,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,(pg_catalog.now() AT TIME ZONE 'UTC')::date,'إشعار دائن لمرتجع '||v_memo_number,
    'customer_return_credit_memo',v_memo_id::text,'draft',p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_entry;

  INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
  VALUES(v_org,v_entry.id,1,p_revenue_account_id,v_subtotal,0,'تخفيض إيراد المرتجع '||v_memo_number);
  IF v_tax>0 THEN
    INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
    VALUES(v_org,v_entry.id,2,p_tax_account_id,v_tax,0,'تخفيض الضريبة المستحقة للمرتجع '||v_memo_number);
    INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
    VALUES(v_org,v_entry.id,3,p_receivable_account_id,0,v_total,'تخفيض ذمم العميل '||v_memo_number);
  ELSE
    INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
    VALUES(v_org,v_entry.id,2,p_receivable_account_id,0,v_total,'تخفيض ذمم العميل '||v_memo_number);
  END IF;

  INSERT INTO public.accounting_return_credit_memo_postings(
    organization_id,credit_memo_id,journal_entry_id,source_amount,source_currency,
    receivable_account_id,revenue_account_id,tax_account_id,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,v_memo_id,v_entry.id,v_total,v_invoice.currency,p_receivable_account_id,p_revenue_account_id,
    p_tax_account_id,p_idempotency_key,v_fingerprint,v_actor
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'accounting.customer_return_credit_memo_draft_created','customer_return_credit_memo',v_memo_id,'{}'::jsonb,
    pg_catalog.jsonb_build_object('memo_number',v_memo_number,'request_id',v_request.id,'invoice_id',v_invoice.id,
      'journal_entry_id',v_entry.id,'subtotal_amount',v_subtotal::text,'tax_amount',v_tax::text,
      'total_amount',v_total::text,'currency',v_invoice.currency,'line_count',v_line_count));
  RETURN pg_catalog.jsonb_build_object(
    'credit_memo_id',v_memo_id,'memo_number',v_memo_number,'status','draft',
    'journal_entry_id',v_entry.id,'journal_entry_number',v_entry.entry_number::text,'journal_status',v_entry.status,
    'subtotal_amount',v_subtotal::text,'tax_amount',v_tax::text,'total_amount',v_total::text,
    'currency',v_invoice.currency,'replayed',false
  );
END;
$function$;

-- SOURCE: 20261021210000_purchase_receipt_accounting.sql
CREATE TABLE public.purchase_receipt_accounting_postings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  receipt_id uuid NOT NULL REFERENCES public.purchase_receipts(id) ON DELETE RESTRICT,
  journal_entry_id uuid NOT NULL,
  source_amount numeric(18,2) NOT NULL CHECK (source_amount > 0 AND source_amount < 10000000000000000),
  source_currency text NOT NULL CHECK (source_currency ~ '^[A-Z]{3}$'),
  inventory_account_id uuid NOT NULL,
  payable_account_id uuid NOT NULL,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id, journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, inventory_account_id)
    REFERENCES public.accounting_accounts(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, payable_account_id)
    REFERENCES public.accounting_accounts(organization_id, id) ON DELETE RESTRICT,
  UNIQUE (organization_id, receipt_id),
  UNIQUE (organization_id, journal_entry_id),
  UNIQUE (organization_id, idempotency_key),
  CHECK (inventory_account_id <> payable_account_id)
);
GRANT ALL ON TABLE public."purchase_receipt_accounting_postings" TO service_role;
ALTER TABLE public.purchase_receipt_accounting_postings ENABLE ROW LEVEL SECURITY;
CREATE POLICY purchase_receipt_accounting_finance_read_same_org
  ON public.purchase_receipt_accounting_postings
  FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id
      FROM public.profiles p
      WHERE p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
    )
  );
GRANT SELECT ON public.purchase_receipt_accounting_postings TO authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON public.purchase_receipt_accounting_postings FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.purchase_receipt_accounting_postings TO service_role;
CREATE OR REPLACE FUNCTION public.fetch_purchase_receipt_accounting_queue(
  p_purchase_order_id uuid DEFAULT NULL,
  p_limit integer DEFAULT 50
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_accounts jsonb;
  v_receipts jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'finance permission required for purchase receipt accounting';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'purchase receipt accounting limit must be between 1 and 200';
  END IF;
  IF p_purchase_order_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.purchase_orders po WHERE po.id = p_purchase_order_id AND po.organization_id = v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'purchase order is not available in this organization';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', a.id,
    'code', a.code,
    'name', a.name,
    'account_type', a.account_type,
    'is_active', a.is_active
  ) ORDER BY a.code), '[]'::jsonb)
  INTO v_accounts
  FROM public.accounting_accounts a
  WHERE a.organization_id = v_org
    AND a.is_active
    AND a.account_type IN ('asset', 'liability');

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.to_jsonb(q) ORDER BY q.received_at DESC), '[]'::jsonb)
  INTO v_receipts
  FROM (
    SELECT
      r.id AS receipt_id,
      r.receipt_number,
      r.purchase_order_id,
      po.purchase_order_number,
      s.name AS supplier_name,
      w.name AS warehouse_name,
      r.received_at,
      r.received_cost,
      o.currency,
      (
        COALESCE(costs.line_count, 0) > 0
        AND COALESCE(costs.costs_complete, false)
        AND costs.line_total = r.received_cost
        AND r.received_cost IS NOT NULL
      ) AS costs_complete,
      posting.journal_entry_id,
      posting.inventory_account_id,
      posting.payable_account_id,
      journal.status AS journal_status,
      journal.entry_number::text AS journal_entry_number
    FROM public.purchase_receipts r
    JOIN public.purchase_orders po
      ON po.id = r.purchase_order_id AND po.organization_id = r.organization_id
    JOIN public.suppliers s
      ON s.id = po.supplier_id AND s.organization_id = po.organization_id
    JOIN public.warehouses w
      ON w.id = r.warehouse_id AND w.organization_id = r.organization_id
    JOIN public.organizations o ON o.id = r.organization_id
    LEFT JOIN LATERAL (
      SELECT
        pg_catalog.count(*)::integer AS line_count,
        pg_catalog.bool_and(i.unit_cost IS NOT NULL AND i.line_total IS NOT NULL) AS costs_complete,
        pg_catalog.sum(i.line_total)::numeric(18,2) AS line_total
      FROM public.purchase_receipt_items i
      WHERE i.organization_id = r.organization_id AND i.receipt_id = r.id
    ) costs ON true
    LEFT JOIN public.purchase_receipt_accounting_postings posting
      ON posting.organization_id = r.organization_id AND posting.receipt_id = r.id
    LEFT JOIN public.accounting_journal_entries journal
      ON journal.organization_id = posting.organization_id AND journal.id = posting.journal_entry_id
    WHERE r.organization_id = v_org
      AND (p_purchase_order_id IS NULL OR r.purchase_order_id = p_purchase_order_id)
    ORDER BY r.received_at DESC
    LIMIT p_limit
  ) q;

  RETURN pg_catalog.jsonb_build_object('accounts', v_accounts, 'receipts', v_receipts);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_receipt_accounting_queue(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_receipt_accounting_queue(uuid, integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.prepare_purchase_receipt_accounting_draft(
  p_receipt_id uuid,
  p_inventory_account_id uuid,
  p_payable_account_id uuid,
  p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_receipt public.purchase_receipts%ROWTYPE;
  v_supplier_name text;
  v_currency text;
  v_line_count integer;
  v_costs_complete boolean;
  v_line_total numeric(18,2);
  v_fingerprint text;
  v_existing public.purchase_receipt_accounting_postings%ROWTYPE;
  v_existing_journal public.accounting_journal_entries%ROWTYPE;
  v_journal public.accounting_journal_entries%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'finance permission required to prepare a purchase receipt journal';
  END IF;
  IF p_receipt_id IS NULL OR p_inventory_account_id IS NULL OR p_payable_account_id IS NULL OR p_idempotency_key IS NULL
     OR p_inventory_account_id = p_payable_account_id THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'receipt, distinct accounts and idempotency key are required';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':purchase-receipt-accounting:' || p_receipt_id::text, 0)
  );

  SELECT r.* INTO v_receipt
  FROM public.purchase_receipts r
  WHERE r.id = p_receipt_id AND r.organization_id = v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'purchase receipt is not available in this organization';
  END IF;

  SELECT o.currency, s.name INTO v_currency, v_supplier_name
  FROM public.purchase_receipts r
  JOIN public.purchase_orders po ON po.id = r.purchase_order_id AND po.organization_id = r.organization_id
  JOIN public.suppliers s ON s.id = po.supplier_id AND s.organization_id = po.organization_id
  JOIN public.organizations o ON o.id = r.organization_id
  WHERE r.id = v_receipt.id AND r.organization_id = v_org;

  IF v_currency <> 'YER' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'purchase receipt journal supports YER only until an explicit multi-currency ledger policy exists';
  END IF;
  IF v_receipt.received_cost IS NULL OR v_receipt.received_cost <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'purchase receipt has no positive source-backed received cost';
  END IF;

  SELECT
    pg_catalog.count(*)::integer,
    COALESCE(pg_catalog.bool_and(i.unit_cost IS NOT NULL AND i.line_total IS NOT NULL), false),
    pg_catalog.sum(i.line_total)::numeric(18,2)
  INTO v_line_count, v_costs_complete, v_line_total
  FROM public.purchase_receipt_items i
  WHERE i.organization_id = v_org AND i.receipt_id = v_receipt.id;

  IF v_line_count < 1 OR NOT v_costs_complete OR v_line_total IS DISTINCT FROM v_receipt.received_cost THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'purchase receipt costs are missing or do not reconcile to source lines';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.accounting_accounts a
    WHERE a.id = p_inventory_account_id AND a.organization_id = v_org
      AND a.is_active AND a.account_type = 'asset'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'inventory debit account must be an active asset account in this organization';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.accounting_accounts a
    WHERE a.id = p_payable_account_id AND a.organization_id = v_org
      AND a.is_active AND a.account_type = 'liability'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'supplier payable credit account must be an active liability account in this organization';
  END IF;

  v_fingerprint := pg_catalog.md5(pg_catalog.jsonb_build_object(
    'source_type', 'purchase_receipt',
    'receipt_id', v_receipt.id,
    'receipt_number', v_receipt.receipt_number,
    'amount', v_receipt.received_cost::text,
    'currency', v_currency,
    'inventory_account_id', p_inventory_account_id,
    'payable_account_id', p_payable_account_id
  )::text);

  SELECT posting.* INTO v_existing
  FROM public.purchase_receipt_accounting_postings posting
  WHERE posting.organization_id = v_org AND posting.receipt_id = v_receipt.id
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'purchase receipt already has an accounting draft with a different account mapping';
    END IF;
    SELECT e.* INTO v_existing_journal
    FROM public.accounting_journal_entries e
    WHERE e.organization_id = v_org AND e.id = v_existing.journal_entry_id;
    RETURN pg_catalog.jsonb_build_object(
      'receipt_id', v_receipt.id,
      'receipt_number', v_receipt.receipt_number,
      'journal_entry_id', v_existing_journal.id,
      'journal_entry_number', v_existing_journal.entry_number::text,
      'status', v_existing_journal.status,
      'source_amount', v_existing.source_amount,
      'source_currency', v_existing.source_currency,
      'replayed', true
    );
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.accounting_journal_entries e
    WHERE e.organization_id = v_org AND e.idempotency_key = p_idempotency_key
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'journal idempotency key has already been used by another entry';
  END IF;

  INSERT INTO public.accounting_journal_entries(
    organization_id, entry_date, description, source_type, source_reference, status,
    idempotency_key, payload_fingerprint, created_by_profile_id
  ) VALUES (
    v_org,
    v_receipt.received_at::date,
    pg_catalog.left('استلام شراء ' || v_receipt.receipt_number || ' - ' || v_supplier_name, 230),
    'purchase_receipt',
    v_receipt.receipt_number,
    'draft',
    p_idempotency_key,
    v_fingerprint,
    v_profile
  ) RETURNING * INTO v_journal;

  INSERT INTO public.accounting_journal_lines(
    organization_id, journal_entry_id, line_number, account_id, debit, credit, memo
  ) VALUES
    (v_org, v_journal.id, 1, p_inventory_account_id, v_receipt.received_cost, 0, 'قيمة المخزون المستلم حسب إيصال المصدر'),
    (v_org, v_journal.id, 2, p_payable_account_id, 0, v_receipt.received_cost, 'استحقاق المورد؛ دون إثبات سداد نقدي');

  INSERT INTO public.purchase_receipt_accounting_postings(
    organization_id, receipt_id, journal_entry_id, source_amount, source_currency,
    inventory_account_id, payable_account_id, idempotency_key, payload_fingerprint, created_by_profile_id
  ) VALUES (
    v_org, v_receipt.id, v_journal.id, v_receipt.received_cost, v_currency,
    p_inventory_account_id, p_payable_account_id, p_idempotency_key, v_fingerprint, v_profile
  );

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_profile, 'accounting.purchase_receipt_journal_draft_created',
    'purchase_receipt', v_receipt.id, '{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'receipt_number', v_receipt.receipt_number,
      'journal_entry_id', v_journal.id,
      'journal_entry_number', v_journal.entry_number::text,
      'source_amount', v_receipt.received_cost::text,
      'source_currency', v_currency,
      'supplier_name', v_supplier_name,
      'inventory_account_id', p_inventory_account_id,
      'payable_account_id', p_payable_account_id,
      'status', 'draft'
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'receipt_id', v_receipt.id,
    'receipt_number', v_receipt.receipt_number,
    'journal_entry_id', v_journal.id,
    'journal_entry_number', v_journal.entry_number::text,
    'status', 'draft',
    'source_amount', v_receipt.received_cost,
    'source_currency', v_currency,
    'replayed', false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.prepare_purchase_receipt_accounting_draft(uuid, uuid, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.prepare_purchase_receipt_accounting_draft(uuid, uuid, uuid, uuid) TO authenticated;

-- SOURCE: 20261021220000_operational_task_purchase_workflows.sql
CREATE OR REPLACE FUNCTION public.operational_tasks_from_purchase_order()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_status text := lower(coalesce(NEW.status, ''));
  v_label text := coalesce(nullif(NEW.purchase_order_number, ''), NEW.id::text);
  v_remaining numeric(15,3) := 0;
  v_line_count integer := 0;
  v_status_changed boolean := TG_OP = 'INSERT';
BEGIN
  IF TG_OP = 'UPDATE' THEN
    v_status_changed := OLD.status IS DISTINCT FROM NEW.status;
  END IF;

  IF v_status IN ('submitted', 'partially_received') THEN
    SELECT count(*)::integer,
           coalesce(sum(i.quantity_ordered - i.quantity_received), 0)::numeric(15,3)
      INTO v_line_count, v_remaining
      FROM public.purchase_order_items i
     WHERE i.organization_id = NEW.organization_id
       AND i.purchase_order_id = NEW.id;

    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'متابعة استلام أمر الشراء ' || v_label,
      CASE WHEN v_status = 'partially_received' THEN
        'أمر الشراء استُلم جزئيًا؛ الكمية المتبقية حسب بنود الأمر: ' || v_remaining::text || '. راجع الإيصالات وحالة المورد.'
      ELSE
        'أمر الشراء معتمد للإرسال إلى المورد ويحتاج متابعة التوريد والاستلام الفعلي.'
      END,
      'purchasing',
      CASE WHEN v_status = 'partially_received' THEN 'high' ELSE 'medium' END,
      'purchase_order_receiving',
      'purchase-order-receiving:' || NEW.id::text,
      'purchase_orders',
      NEW.id,
      NULL,
      jsonb_build_object(
        'purchase_order_number', v_label,
        'status', v_status,
        'remaining_quantity', v_remaining,
        'line_count', v_line_count,
        'warehouse_id', NEW.warehouse_id
      ),
      v_status_changed
    );
  ELSIF v_status IN ('received', 'cancelled') THEN
    UPDATE public.ai_tasks
       SET status = 'completed',
           completed_at = coalesce(completed_at, now()),
           completed_by = NULL,
           resolution_note = CASE WHEN v_status = 'received'
             THEN 'أُغلقت تلقائيًا بعد اكتمال الاستلام الفعلي لأمر الشراء.'
             ELSE 'أُغلقت تلقائيًا بعد إلغاء أمر الشراء من المصدر.'
           END,
           updated_at = now()
     WHERE organization_id = NEW.organization_id
       AND source_event_key = 'purchase-order-receiving:' || NEW.id::text
       AND status IN ('pending', 'in_progress');
  END IF;
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS operational_tasks_purchase_order_event ON public.purchase_orders;
CREATE TRIGGER operational_tasks_purchase_order_event
AFTER INSERT OR UPDATE OF status, updated_at ON public.purchase_orders
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_purchase_order();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_purchase_receipt()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_currency text;
BEGIN
  SELECT o.currency INTO v_currency
    FROM public.organizations o
   WHERE o.id = NEW.organization_id;

  -- A journal already linked to this receipt is authoritative: subsequent receipt
  -- row updates must not reopen finance work or reconstruct stale cost-review tasks.
  IF EXISTS (
    SELECT 1 FROM public.purchase_receipt_accounting_postings posting
     WHERE posting.organization_id = NEW.organization_id
       AND posting.receipt_id = NEW.id
  ) THEN
    UPDATE public.ai_tasks
       SET status = 'completed',
           completed_at = coalesce(completed_at, now()),
           completed_by = NULL,
           resolution_note = 'أُغلقت المهمة بعد وجود ارتباط محاسبي محفوظ للإيصال.',
           updated_at = now()
     WHERE organization_id = NEW.organization_id
       AND source_entity_type = 'purchase_receipts'
       AND source_entity_id = NEW.id
       AND status IN ('pending', 'in_progress');
    RETURN NEW;
  END IF;

  IF NEW.received_cost IS NOT NULL AND NEW.received_cost > 0 THEN
    -- Receipt creation may precede the UPDATE that finalizes received_cost.
    -- Resolve a cost-review task that was correctly opened while the cost was NULL.
    UPDATE public.ai_tasks
       SET status = 'completed',
           completed_at = coalesce(completed_at, now()),
           completed_by = NULL,
           resolution_note = 'أُغلقت بعد تسجيل تكلفة مصدرية موجبة للإيصال؛ انتقلت المتابعة إلى المحاسبة.',
           updated_at = now()
     WHERE organization_id = NEW.organization_id
       AND source_event_key = 'purchase-receipt-cost-review:' || NEW.id::text
       AND status IN ('pending', 'in_progress');

    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'إعداد مسودة القيد لإيصال الشراء ' || NEW.receipt_number,
      'سُجل إيصال استلام فعلي بتكلفة مصدرية؛ يلزم على المحاسبة التحقق من البنود والحسابات وإعداد مسودة القيد.',
      'accountant', 'medium', 'purchase_receipt_accounting_draft',
      'purchase-receipt-accounting:' || NEW.id::text, 'purchase_receipts', NEW.id, NULL,
      jsonb_build_object(
        'receipt_number', NEW.receipt_number, 'source_amount', NEW.received_cost,
        'source_currency', v_currency, 'purchase_order_id', NEW.purchase_order_id
      ),
      false
    );
  ELSE
    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'استكمال التكلفة المصدرية لإيصال الشراء ' || NEW.receipt_number,
      'تكلفة الإيصال غير مثبتة أو غير موجبة في المصدر؛ لا تُنشئ قيدًا بصفر أو تقدير. طابق مستند المورد وسجّل التكلفة المصدرية المعتمدة أولًا.',
      'purchasing', 'high', 'purchase_receipt_cost_review',
      'purchase-receipt-cost-review:' || NEW.id::text, 'purchase_receipts', NEW.id, NULL,
      jsonb_build_object(
        'receipt_number', NEW.receipt_number, 'source_amount', NEW.received_cost,
        'source_currency', v_currency, 'purchase_order_id', NEW.purchase_order_id,
        'requires_source_cost_reconciliation', true
      ),
      false
    );
  END IF;
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS operational_tasks_purchase_receipt_event ON public.purchase_receipts;
CREATE TRIGGER operational_tasks_purchase_receipt_event
AFTER INSERT OR UPDATE OF received_cost ON public.purchase_receipts
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_purchase_receipt();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_purchase_receipt_accounting()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  UPDATE public.ai_tasks
     SET status = 'completed',
         completed_at = coalesce(completed_at, now()),
         completed_by = NULL,
         resolution_note = 'أُغلقت مهمة مسودة القيد بعد إنشاء الارتباط المحاسبي للمصدر.',
         updated_at = now()
   WHERE organization_id = NEW.organization_id
     AND source_entity_type = 'purchase_receipts'
     AND source_entity_id = NEW.receipt_id
     AND task_role = 'accountant'
     AND source_event_key = 'purchase-receipt-accounting:' || NEW.receipt_id::text
     AND status IN ('pending', 'in_progress');

  UPDATE public.ai_tasks
     SET status = 'completed',
         completed_at = coalesce(completed_at, now()),
         completed_by = NULL,
         resolution_note = 'أُغلقت مهمة استكمال التكلفة بعد نجاح إنشاء مسودة القيد المرتبطة بالإيصال.',
         updated_at = now()
   WHERE organization_id = NEW.organization_id
     AND source_entity_type = 'purchase_receipts'
     AND source_entity_id = NEW.receipt_id
     AND task_role = 'purchasing'
     AND source_event_key = 'purchase-receipt-cost-review:' || NEW.receipt_id::text
     AND status IN ('pending', 'in_progress');
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS operational_tasks_purchase_receipt_accounting_event ON public.purchase_receipt_accounting_postings;
CREATE TRIGGER operational_tasks_purchase_receipt_accounting_event
AFTER INSERT ON public.purchase_receipt_accounting_postings
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_purchase_receipt_accounting();
DO $block$
BEGIN
  IF to_regprocedure('public.refresh_operational_tasks_pre_purchase_v1()') IS NULL THEN
    EXECUTE 'ALTER FUNCTION public.refresh_operational_tasks() RENAME TO refresh_operational_tasks_pre_purchase_v1';
  END IF;
END
$block$;
REVOKE ALL ON FUNCTION public.refresh_operational_tasks_pre_purchase_v1() FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.refresh_operational_tasks()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.current_organization_id();
  v_existing_result jsonb;
  v_count integer := 0;
  r record;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'administrator or manager permission required to refresh tasks';
  END IF;
  v_existing_result := public.refresh_operational_tasks_pre_purchase_v1();

  FOR r IN
    SELECT po.id, po.purchase_order_number, po.status, po.warehouse_id,
           count(i.id)::integer AS line_count,
           coalesce(sum(i.quantity_ordered - i.quantity_received), 0)::numeric(15,3) AS remaining_quantity
      FROM public.purchase_orders po
      LEFT JOIN public.purchase_order_items i
        ON i.organization_id = po.organization_id AND i.purchase_order_id = po.id
     WHERE po.organization_id = v_org AND po.status IN ('submitted', 'partially_received')
     GROUP BY po.id, po.purchase_order_number, po.status, po.warehouse_id
  LOOP
    PERFORM public.upsert_operational_task(
      v_org,
      'متابعة استلام أمر الشراء ' || coalesce(r.purchase_order_number, r.id::text),
      CASE WHEN r.status = 'partially_received' THEN
        'أمر الشراء استُلم جزئيًا؛ الكمية المتبقية حسب بنود الأمر: ' || r.remaining_quantity::text || '. راجع الإيصالات وحالة المورد.'
      ELSE
        'أمر الشراء معتمد للإرسال إلى المورد ويحتاج متابعة التوريد والاستلام الفعلي.'
      END,
      'purchasing',
      CASE WHEN r.status = 'partially_received' THEN 'high' ELSE 'medium' END,
      'purchase_order_receiving',
      'purchase-order-receiving:' || r.id::text, 'purchase_orders', r.id, NULL,
      jsonb_build_object(
        'purchase_order_number', coalesce(r.purchase_order_number, r.id::text),
        'status', r.status, 'remaining_quantity', r.remaining_quantity,
        'line_count', r.line_count, 'warehouse_id', r.warehouse_id
      ),
      false
    );
    v_count := v_count + 1;
  END LOOP;

  FOR r IN
    SELECT pr.id, pr.receipt_number, pr.received_cost, pr.purchase_order_id, o.currency
      FROM public.purchase_receipts pr
      JOIN public.organizations o ON o.id = pr.organization_id
     WHERE pr.organization_id = v_org
       AND NOT EXISTS (
         SELECT 1 FROM public.purchase_receipt_accounting_postings posting
          WHERE posting.organization_id = pr.organization_id AND posting.receipt_id = pr.id
       )
  LOOP
    IF r.received_cost IS NOT NULL AND r.received_cost > 0 THEN
      UPDATE public.ai_tasks
         SET status = 'completed', completed_at = coalesce(completed_at, now()),
             completed_by = NULL,
             resolution_note = 'أُغلقت بعد تسجيل تكلفة مصدرية موجبة للإيصال؛ انتقلت المتابعة إلى المحاسبة.',
             updated_at = now()
       WHERE organization_id = v_org
         AND source_event_key = 'purchase-receipt-cost-review:' || r.id::text
         AND status IN ('pending', 'in_progress');

      PERFORM public.upsert_operational_task(
        v_org, 'إعداد مسودة القيد لإيصال الشراء ' || r.receipt_number,
        'سُجل إيصال استلام فعلي بتكلفة مصدرية؛ يلزم على المحاسبة التحقق من البنود والحسابات وإعداد مسودة القيد.',
        'accountant', 'medium', 'purchase_receipt_accounting_draft',
        'purchase-receipt-accounting:' || r.id::text, 'purchase_receipts', r.id, NULL,
        jsonb_build_object('receipt_number', r.receipt_number, 'source_amount', r.received_cost,
          'source_currency', r.currency, 'purchase_order_id', r.purchase_order_id),
        false
      );
    ELSE
      PERFORM public.upsert_operational_task(
        v_org, 'استكمال التكلفة المصدرية لإيصال الشراء ' || r.receipt_number,
        'تكلفة الإيصال غير مثبتة أو غير موجبة في المصدر؛ لا تُنشئ قيدًا بصفر أو تقدير. طابق مستند المورد وسجّل التكلفة المصدرية المعتمدة أولًا.',
        'purchasing', 'high', 'purchase_receipt_cost_review',
        'purchase-receipt-cost-review:' || r.id::text, 'purchase_receipts', r.id, NULL,
        jsonb_build_object('receipt_number', r.receipt_number, 'source_amount', r.received_cost,
          'source_currency', r.currency, 'purchase_order_id', r.purchase_order_id,
          'requires_source_cost_reconciliation', true),
        false
      );
    END IF;
    v_count := v_count + 1;
  END LOOP;

  UPDATE public.ai_tasks t
     SET status = 'completed', completed_at = coalesce(t.completed_at, now()),
         completed_by = NULL,
         resolution_note = 'أُغلقت مهمة استلام أمر الشراء بعد اكتمال الاستلام أو إلغاء الأمر.',
         updated_at = now()
   WHERE t.organization_id = v_org AND t.source_entity_type = 'purchase_orders'
     AND t.source_event_key LIKE 'purchase-order-receiving:%'
     AND t.status IN ('pending', 'in_progress')
     AND EXISTS (
       SELECT 1 FROM public.purchase_orders po
        WHERE po.organization_id = v_org AND po.id = t.source_entity_id
          AND po.status IN ('received', 'cancelled')
     );

  UPDATE public.ai_tasks t
     SET status = 'completed', completed_at = coalesce(t.completed_at, now()),
         completed_by = NULL,
         resolution_note = 'أُغلقت مهام الإيصال بعد إنشاء مسودة القيد المرتبطة بالمصدر.',
         updated_at = now()
   WHERE t.organization_id = v_org AND t.source_entity_type = 'purchase_receipts'
     AND t.status IN ('pending', 'in_progress')
     AND EXISTS (
       SELECT 1 FROM public.purchase_receipt_accounting_postings posting
        WHERE posting.organization_id = v_org AND posting.receipt_id = t.source_entity_id
     );

  RETURN coalesce(v_existing_result, '{}'::jsonb)
    || jsonb_build_object(
      'source_records_refreshed',
      coalesce(nullif(v_existing_result ->> 'source_records_refreshed', '')::integer, 0) + v_count,
      'purchase_workflows_refreshed', v_count,
      'refreshed_at', now()
    );
END;
$function$;
REVOKE ALL ON FUNCTION public.refresh_operational_tasks() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refresh_operational_tasks() TO authenticated;
COMMENT ON FUNCTION public.operational_tasks_from_purchase_order() IS
  'Builds an idempotent purchasing follow-up task from the persisted order lifecycle.';
COMMENT ON FUNCTION public.operational_tasks_from_purchase_receipt() IS
  'Routes source-costed receipts to finance, and receipts without recorded source costs to purchasing.';

-- SOURCE: 20261022090000_operational_return_credit_memo_tasks.sql
CREATE OR REPLACE FUNCTION public.operational_tasks_from_return_credit_memo_posting()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_memo public.customer_return_credit_memos%ROWTYPE;
  v_journal public.accounting_journal_entries%ROWTYPE;
BEGIN
  SELECT m.* INTO v_memo
    FROM public.customer_return_credit_memos m
   WHERE m.organization_id = NEW.organization_id
     AND m.id = NEW.credit_memo_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='23503', MESSAGE='return credit memo source is missing for its accounting posting';
  END IF;

  SELECT e.* INTO v_journal
    FROM public.accounting_journal_entries e
   WHERE e.organization_id = NEW.organization_id
     AND e.id = NEW.journal_entry_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='23503', MESSAGE='source journal is missing for the return credit memo';
  END IF;

  IF v_memo.status = 'draft' AND v_journal.status = 'draft' THEN
    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'مراجعة وترحيل قيد الإشعار الدائن ' || v_memo.memo_number,
      'يوجد إشعار دائن محفوظ بمسودة قيد مرتبطة بمستند المرتجع والفاتورة الأصلية. راجع التوازن والحسابات ومصدر المبلغ ثم رحّل القيد وفق صلاحيتك؛ لا ينفذ النظام استردادًا نقديًا تلقائيًا.',
      'accountant', 'medium', 'return_credit_memo_accounting_review',
      'return-credit-memo-posting:' || NEW.credit_memo_id::text,
      'customer_return_credit_memos', NEW.credit_memo_id, NULL,
      jsonb_build_object(
        'credit_memo_id', NEW.credit_memo_id,
        'memo_number', v_memo.memo_number,
        'return_request_id', v_memo.return_request_id,
        'invoice_id', v_memo.invoice_id,
        'journal_entry_id', v_journal.id,
        'journal_entry_number', v_journal.entry_number::text,
        'source_amount', NEW.source_amount,
        'source_currency', NEW.source_currency,
        'memo_status', v_memo.status,
        'journal_status', v_journal.status
      ),
      false
    );
  END IF;
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS operational_tasks_return_credit_memo_posting ON public.accounting_return_credit_memo_postings;
CREATE TRIGGER operational_tasks_return_credit_memo_posting
AFTER INSERT ON public.accounting_return_credit_memo_postings
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_return_credit_memo_posting();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_return_credit_memo_journal_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_credit_memo_id uuid;
  v_memo_status text;
  v_memo_number text;
  v_key text;
BEGIN
  IF OLD.status IS NOT DISTINCT FROM NEW.status
     OR NEW.source_type IS DISTINCT FROM 'customer_return_credit_memo'
     OR NEW.status NOT IN ('posted','void') THEN
    RETURN NEW;
  END IF;

  SELECT posting.credit_memo_id, memo.status, memo.memo_number
    INTO v_credit_memo_id, v_memo_status, v_memo_number
    FROM public.accounting_return_credit_memo_postings posting
    JOIN public.customer_return_credit_memos memo
      ON memo.organization_id = posting.organization_id
     AND memo.id = posting.credit_memo_id
   WHERE posting.organization_id = NEW.organization_id
     AND posting.journal_entry_id = NEW.id;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;
  v_key := 'return-credit-memo-posting:' || v_credit_memo_id::text;

  UPDATE public.ai_tasks
     SET status = 'completed',
         completed_at = coalesce(completed_at, now()),
         completed_by = public.current_profile_id(),
         resolution_note = CASE
           WHEN NEW.status = 'posted' THEN 'أُغلقت بعد ترحيل القيد المحاسبي المرتبط بالإشعار الدائن ' || v_memo_number || '.'
           ELSE 'أُغلقت بعد إلغاء مسودة القيد المرتبط بالإشعار الدائن ' || v_memo_number || '.'
         END,
         updated_at = now()
   WHERE organization_id = NEW.organization_id
     AND source_event_key = v_key
     AND source_entity_type = 'customer_return_credit_memos'
     AND source_entity_id = v_credit_memo_id
     AND status IN ('pending','in_progress');
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS operational_tasks_return_credit_memo_journal_status ON public.accounting_journal_entries;
CREATE TRIGGER operational_tasks_return_credit_memo_journal_status
AFTER UPDATE OF status ON public.accounting_journal_entries
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_return_credit_memo_journal_status();
DO $block$
BEGIN
  IF to_regprocedure('public.refresh_operational_tasks_pre_credit_memo_v1()') IS NULL THEN
    ALTER FUNCTION public.refresh_operational_tasks() RENAME TO refresh_operational_tasks_pre_credit_memo_v1;
  END IF;
END
$block$;
REVOKE ALL ON FUNCTION public.refresh_operational_tasks_pre_credit_memo_v1() FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.refresh_operational_tasks()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.current_organization_id();
  v_existing_result jsonb;
  v_count integer := 0;
  r record;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to refresh tasks';
  END IF;
  v_existing_result := public.refresh_operational_tasks_pre_credit_memo_v1();

  FOR r IN
    SELECT memo.id, memo.memo_number, memo.return_request_id, memo.invoice_id,
           memo.total_amount, memo.currency, posting.journal_entry_id,
           entry.entry_number::text AS journal_entry_number
      FROM public.customer_return_credit_memos memo
      JOIN public.accounting_return_credit_memo_postings posting
        ON posting.organization_id = memo.organization_id
       AND posting.credit_memo_id = memo.id
      JOIN public.accounting_journal_entries entry
        ON entry.organization_id = posting.organization_id
       AND entry.id = posting.journal_entry_id
     WHERE memo.organization_id = v_org
       AND memo.status = 'draft'
       AND entry.status = 'draft'
  LOOP
    PERFORM public.upsert_operational_task(
      v_org,
      'مراجعة وترحيل قيد الإشعار الدائن ' || r.memo_number,
      'يوجد إشعار دائن محفوظ بمسودة قيد مرتبطة بمستند المرتجع والفاتورة الأصلية. راجع التوازن والحسابات ومصدر المبلغ ثم رحّل القيد وفق صلاحيتك؛ لا ينفذ النظام استردادًا نقديًا تلقائيًا.',
      'accountant', 'medium', 'return_credit_memo_accounting_review',
      'return-credit-memo-posting:' || r.id::text,
      'customer_return_credit_memos', r.id, NULL,
      jsonb_build_object(
        'credit_memo_id', r.id,
        'memo_number', r.memo_number,
        'return_request_id', r.return_request_id,
        'invoice_id', r.invoice_id,
        'journal_entry_id', r.journal_entry_id,
        'journal_entry_number', r.journal_entry_number,
        'source_amount', r.total_amount,
        'source_currency', r.currency,
        'memo_status', 'draft',
        'journal_status', 'draft'
      ),
      false
    );
    v_count := v_count + 1;
  END LOOP;

  UPDATE public.ai_tasks task
     SET status = 'completed',
         completed_at = coalesce(task.completed_at, now()),
         completed_by = NULL,
         resolution_note = CASE WHEN entry.status = 'posted'
           THEN 'أُغلقت بعد ترحيل القيد المحاسبي المرتبط بالإشعار الدائن ' || memo.memo_number || '.'
           ELSE 'أُغلقت بعد إلغاء مسودة القيد المرتبط بالإشعار الدائن ' || memo.memo_number || '.'
         END,
         updated_at = now()
    FROM public.customer_return_credit_memos memo
    JOIN public.accounting_return_credit_memo_postings posting
      ON posting.organization_id = memo.organization_id AND posting.credit_memo_id = memo.id
    JOIN public.accounting_journal_entries entry
      ON entry.organization_id = posting.organization_id AND entry.id = posting.journal_entry_id
   WHERE task.organization_id = v_org
     AND task.source_event_key = 'return-credit-memo-posting:' || memo.id::text
     AND task.source_entity_type = 'customer_return_credit_memos'
     AND task.source_entity_id = memo.id
     AND task.status IN ('pending','in_progress')
     AND (memo.status IN ('posted','void','reversed') OR entry.status IN ('posted','void'));

  RETURN coalesce(v_existing_result, '{}'::jsonb)
    || jsonb_build_object(
      'source_records_refreshed',
      coalesce(nullif(v_existing_result ->> 'source_records_refreshed', '')::integer, 0) + v_count,
      'return_credit_memo_tasks_refreshed', v_count,
      'refreshed_at', now()
    );
END;
$function$;
REVOKE ALL ON FUNCTION public.refresh_operational_tasks() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refresh_operational_tasks() TO authenticated;
COMMENT ON FUNCTION public.operational_tasks_from_return_credit_memo_posting() IS
  'Creates one accountant-owned operational task from a persisted draft return-credit-memo journal link.';
COMMENT ON FUNCTION public.operational_tasks_from_return_credit_memo_journal_status() IS
  'Closes the source-linked accountant task only when the credit-memo journal is posted or its draft is voided.';
COMMENT ON FUNCTION public.refresh_operational_tasks() IS
  'Rebuilds open source-linked tasks across native commerce, receiving, and return credit-memo workflows without duplicate tasks.';

-- SOURCE: 20261022100000_operational_stock_count_variance_tasks.sql
CREATE OR REPLACE FUNCTION public.operational_tasks_from_stock_count_completion()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_adjusted_lines integer := 0;
  v_positive numeric(20,3) := 0;
  v_negative numeric(20,3) := 0;
BEGIN
  IF OLD.status IS NOT DISTINCT FROM NEW.status OR NEW.status IS DISTINCT FROM 'completed' THEN
    RETURN NEW;
  END IF;

  SELECT
    count(*) FILTER (WHERE coalesce(line.variance, 0) <> 0)::integer,
    coalesce(sum(line.variance) FILTER (WHERE line.variance > 0), 0)::numeric(20,3),
    coalesce(sum(-line.variance) FILTER (WHERE line.variance < 0), 0)::numeric(20,3)
  INTO v_adjusted_lines, v_positive, v_negative
  FROM public.stock_count_lines line
  WHERE line.organization_id = NEW.organization_id
    AND line.session_id = NEW.id;

  IF v_adjusted_lines > 0 THEN
    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'مراجعة فروقات الجرد #' || pg_catalog.left(NEW.id::text, 8),
      'اكتمل الجرد مع فروقات كمية مطبقة من مصدر الجلسة. راجع حركة المخزون وسجل أسباب الفروقات والإجراء المتخذ؛ لا تُستنتج قيمة مالية أو قيد محاسبي من الكميات وحدها.',
      'warehouse', 'medium', 'stock_count_variance_review',
      'stock-count-variance:' || NEW.id::text,
      'stock_count_sessions', NEW.id, NULL,
      pg_catalog.jsonb_build_object(
        'session_id', NEW.id,
        'warehouse_id', NEW.warehouse_id,
        'adjusted_lines', v_adjusted_lines,
        'positive_adjustment_quantity', v_positive,
        'negative_adjustment_quantity', v_negative,
        'total_lines', NEW.total_lines,
        'completed_at', NEW.completed_at
      ),
      false
    );
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.operational_tasks_from_stock_count_completion() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS operational_tasks_stock_count_completed ON public.stock_count_sessions;
CREATE TRIGGER operational_tasks_stock_count_completed
AFTER UPDATE OF status ON public.stock_count_sessions
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_stock_count_completion();
DO $block$
BEGIN
  IF to_regprocedure('public.refresh_operational_tasks_pre_stock_count_v1()') IS NULL THEN
    ALTER FUNCTION public.refresh_operational_tasks() RENAME TO refresh_operational_tasks_pre_stock_count_v1;
  END IF;
END
$block$;
REVOKE ALL ON FUNCTION public.refresh_operational_tasks_pre_stock_count_v1() FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.refresh_operational_tasks()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.current_organization_id();
  v_existing_result jsonb;
  v_count integer := 0;
  r record;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to refresh tasks';
  END IF;

  v_existing_result := public.refresh_operational_tasks_pre_stock_count_v1();

  FOR r IN
    SELECT session.id, session.warehouse_id, session.total_lines, session.completed_at,
           count(*) FILTER (WHERE coalesce(line.variance, 0) <> 0)::integer AS adjusted_lines,
           coalesce(sum(line.variance) FILTER (WHERE line.variance > 0), 0)::numeric(20,3) AS positive_adjustment_quantity,
           coalesce(sum(-line.variance) FILTER (WHERE line.variance < 0), 0)::numeric(20,3) AS negative_adjustment_quantity
      FROM public.stock_count_sessions session
      JOIN public.stock_count_lines line
        ON line.organization_id = session.organization_id
       AND line.session_id = session.id
     WHERE session.organization_id = v_org
       AND session.status = 'completed'
     GROUP BY session.id, session.warehouse_id, session.total_lines, session.completed_at
    HAVING count(*) FILTER (WHERE coalesce(line.variance, 0) <> 0) > 0
  LOOP
    PERFORM public.upsert_operational_task(
      v_org,
      'مراجعة فروقات الجرد #' || pg_catalog.left(r.id::text, 8),
      'اكتمل الجرد مع فروقات كمية مطبقة من مصدر الجلسة. راجع حركة المخزون وسجل أسباب الفروقات والإجراء المتخذ؛ لا تُستنتج قيمة مالية أو قيد محاسبي من الكميات وحدها.',
      'warehouse', 'medium', 'stock_count_variance_review',
      'stock-count-variance:' || r.id::text,
      'stock_count_sessions', r.id, NULL,
      pg_catalog.jsonb_build_object(
        'session_id', r.id,
        'warehouse_id', r.warehouse_id,
        'adjusted_lines', r.adjusted_lines,
        'positive_adjustment_quantity', r.positive_adjustment_quantity,
        'negative_adjustment_quantity', r.negative_adjustment_quantity,
        'total_lines', r.total_lines,
        'completed_at', r.completed_at
      ),
      false
    );
    v_count := v_count + 1;
  END LOOP;

  RETURN coalesce(v_existing_result, '{}'::jsonb)
    || pg_catalog.jsonb_build_object(
      'source_records_refreshed',
      coalesce(nullif(v_existing_result ->> 'source_records_refreshed', '')::integer, 0) + v_count,
      'stock_count_variance_tasks_refreshed', v_count,
      'refreshed_at', pg_catalog.now()
    );
END;
$function$;
REVOKE ALL ON FUNCTION public.refresh_operational_tasks() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.refresh_operational_tasks() TO authenticated;
COMMENT ON FUNCTION public.operational_tasks_from_stock_count_completion() IS
  'Creates one source-linked warehouse follow-up task when a completed stock count has non-zero quantity variance.';
COMMENT ON FUNCTION public.refresh_operational_tasks() IS
  'Rebuilds source-linked tasks from saved commerce, receiving, return-credit and completed stock-count records.';

-- SOURCE: 20261022110000_onyx_source_trace_sync_evidence.sql
CREATE TABLE IF NOT EXISTS public.onyx_live_sync_attempts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  operation text NOT NULL CHECK (operation IN ('inventory_pull','order_push')),
  status text NOT NULL CHECK (status IN ('started','succeeded','failed')),
  snapshot_id uuid REFERENCES public.onyx_snapshots(id) ON DELETE SET NULL,
  order_id uuid REFERENCES public.orders(id) ON DELETE SET NULL,
  request_sha256 text NOT NULL CHECK (request_sha256 ~ '^[0-9a-f]{64}$'),
  response_sha256 text CHECK (response_sha256 IS NULL OR response_sha256 ~ '^[0-9a-f]{64}$'),
  http_status integer CHECK (http_status IS NULL OR http_status BETWEEN 100 AND 599),
  external_request_id text,
  error_code text,
  error_summary text,
  started_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  completed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  CONSTRAINT onyx_sync_attempt_scope_check CHECK (
    (operation='inventory_pull' AND order_id IS NULL) OR
    (operation='order_push' AND order_id IS NOT NULL)
  ),
  CONSTRAINT onyx_sync_attempt_result_check CHECK (
    (status='started' AND completed_at IS NULL AND http_status IS NULL AND response_sha256 IS NULL AND error_code IS NULL AND error_summary IS NULL)
    OR
    (status='succeeded' AND completed_at IS NOT NULL AND http_status BETWEEN 200 AND 299 AND response_sha256 ~ '^[0-9a-f]{64}$' AND error_code IS NULL)
    OR
    (status='failed' AND completed_at IS NOT NULL AND error_code IS NOT NULL AND pg_catalog.btrim(error_code) <> '')
  )
);
GRANT ALL ON TABLE public."onyx_live_sync_attempts" TO service_role;
ALTER TABLE public.onyx_live_sync_attempts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.onyx_live_sync_attempts FROM PUBLIC, anon, authenticated, service_role;
CREATE INDEX IF NOT EXISTS onyx_live_sync_attempt_org_time_idx
  ON public.onyx_live_sync_attempts(organization_id, started_at DESC);
CREATE INDEX IF NOT EXISTS onyx_live_sync_attempt_snapshot_time_idx
  ON public.onyx_live_sync_attempts(organization_id, snapshot_id, started_at DESC);
CREATE INDEX IF NOT EXISTS onyx_live_sync_attempt_order_time_idx
  ON public.onyx_live_sync_attempts(organization_id, order_id, started_at DESC);
CREATE OR REPLACE FUNCTION public.record_onyx_live_sync_attempt(
  p_operation text,
  p_status text,
  p_organization_id uuid,
  p_snapshot_id uuid,
  p_order_id uuid,
  p_attempt_id uuid,
  p_request_sha256 text,
  p_http_status integer,
  p_external_request_id text,
  p_response_sha256 text,
  p_error_code text,
  p_error_summary text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org public.organizations%ROWTYPE;
  v_attempt public.onyx_live_sync_attempts%ROWTYPE;
  v_id uuid;
BEGIN
  -- Avoid auth.role(): isolated PostgreSQL acceptance environments may not install that helper.
  -- The active PostgREST role must be service_role, and this RPC is not executable by browser roles.
  IF pg_catalog.current_setting('role', true) IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Onyx provider worker role required';
  END IF;
  IF p_operation NOT IN ('inventory_pull','order_push') OR p_status NOT IN ('started','succeeded','failed') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid Onyx operation or attempt status';
  END IF;
  IF p_organization_id IS NULL OR p_request_sha256 IS NULL OR p_request_sha256 !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='organization and SHA-256 request fingerprint are required';
  END IF;
  IF (p_operation='inventory_pull' AND p_order_id IS NOT NULL)
     OR (p_operation='order_push' AND p_order_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Onyx operation scope is invalid';
  END IF;
  SELECT o.* INTO v_org FROM public.organizations o WHERE o.id=p_organization_id AND o.is_active FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active Onyx organization is unavailable';
  END IF;
  IF p_snapshot_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.onyx_snapshots s
    WHERE s.id=p_snapshot_id AND s.organization_id=p_organization_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Onyx snapshot is unavailable in the requested organization';
  END IF;
  IF p_order_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.orders o
    WHERE o.id=p_order_id AND o.organization_id=p_organization_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Onyx order is unavailable in the requested organization';
  END IF;
  IF p_http_status IS NOT NULL AND p_http_status NOT BETWEEN 100 AND 599 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid provider HTTP status';
  END IF;
  IF p_external_request_id IS NOT NULL AND pg_catalog.char_length(p_external_request_id)>256 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='provider request identifier is too long';
  END IF;
  IF p_error_code IS NOT NULL AND pg_catalog.char_length(p_error_code)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='provider error code is too long';
  END IF;
  IF p_error_summary IS NOT NULL AND pg_catalog.char_length(p_error_summary)>512 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='provider error summary is too long';
  END IF;

  IF p_status='started' THEN
    IF p_attempt_id IS NOT NULL OR p_http_status IS NOT NULL OR p_response_sha256 IS NOT NULL
       OR p_error_code IS NOT NULL OR p_error_summary IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a new Onyx attempt must start without a result';
    END IF;
    INSERT INTO public.onyx_live_sync_attempts(
      organization_id,operation,status,snapshot_id,order_id,request_sha256,external_request_id
    ) VALUES (
      p_organization_id,p_operation,'started',p_snapshot_id,p_order_id,p_request_sha256,p_external_request_id
    ) RETURNING id INTO v_id;
    RETURN v_id;
  END IF;

  IF p_attempt_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='attempt id is required to finalize an Onyx attempt';
  END IF;
  SELECT a.* INTO v_attempt FROM public.onyx_live_sync_attempts a
  WHERE a.id=p_attempt_id AND a.organization_id=p_organization_id
  FOR UPDATE;
  IF NOT FOUND OR v_attempt.operation<>p_operation THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Onyx attempt is unavailable in the requested organization';
  END IF;
  -- The request fingerprint is immutable provenance, not a caller-controlled finalization field.
  IF v_attempt.request_sha256 IS DISTINCT FROM p_request_sha256 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Onyx request fingerprint does not match the persisted attempt';
  END IF;
  -- A selected snapshot can never be silently reassigned. Inventory pulls may bind their
  -- resulting snapshot exactly once when the attempt began without one; order pushes may not.
  IF v_attempt.snapshot_id IS NOT NULL
     AND p_snapshot_id IS NOT NULL
     AND v_attempt.snapshot_id IS DISTINCT FROM p_snapshot_id THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Onyx attempt snapshot is already bound to a different snapshot';
  END IF;
  IF v_attempt.snapshot_id IS NULL
     AND p_snapshot_id IS NOT NULL
     AND p_operation <> 'inventory_pull' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only an inventory pull may bind its resulting snapshot during finalization';
  END IF;
  IF p_status='succeeded' AND (
    p_http_status IS NULL OR p_http_status NOT BETWEEN 200 AND 299
    OR p_response_sha256 IS NULL OR p_response_sha256 !~ '^[0-9a-f]{64}$'
    OR p_error_code IS NOT NULL
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a successful attempt requires a 2xx response and a response SHA-256';
  END IF;
  IF p_status='failed' AND (p_error_code IS NULL OR pg_catalog.btrim(p_error_code)='') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a failed attempt requires a stable error code';
  END IF;

  -- Idempotent finalization: an identical retry returns the same record; a changed result is rejected.
  IF v_attempt.status<>'started' THEN
    IF v_attempt.status=p_status
       AND v_attempt.snapshot_id IS NOT DISTINCT FROM coalesce(p_snapshot_id,v_attempt.snapshot_id)
       AND v_attempt.http_status IS NOT DISTINCT FROM p_http_status
       AND v_attempt.external_request_id IS NOT DISTINCT FROM coalesce(p_external_request_id,v_attempt.external_request_id)
       AND v_attempt.response_sha256 IS NOT DISTINCT FROM p_response_sha256
       AND v_attempt.error_code IS NOT DISTINCT FROM p_error_code
       AND v_attempt.error_summary IS NOT DISTINCT FROM p_error_summary THEN
      RETURN v_attempt.id;
    END IF;
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='Onyx attempt is already finalized with a different result';
  END IF;

  UPDATE public.onyx_live_sync_attempts
  SET status=p_status,
      snapshot_id=coalesce(p_snapshot_id,snapshot_id),
      http_status=p_http_status,
      external_request_id=coalesce(p_external_request_id,external_request_id),
      response_sha256=p_response_sha256,
      error_code=p_error_code,
      error_summary=CASE WHEN p_error_summary IS NULL THEN NULL ELSE pg_catalog.left(p_error_summary,512) END,
      completed_at=pg_catalog.clock_timestamp()
  WHERE id=v_attempt.id AND organization_id=p_organization_id AND status='started';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='Onyx attempt finalization lost its state lock';
  END IF;
  RETURN v_attempt.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.record_onyx_live_sync_attempt(text,text,uuid,uuid,uuid,uuid,text,integer,text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.record_onyx_live_sync_attempt(text,text,uuid,uuid,uuid,uuid,text,integer,text,text,text,text) TO service_role;
CREATE OR REPLACE FUNCTION public.get_onyx_live_sync_attempt_evidence(p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_snapshot public.onyx_snapshots%ROWTYPE;
  v_last jsonb;
  v_latest_success jsonb;
  v_snapshot_success jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization required to read Onyx sync evidence';
  END IF;
  SELECT s.* INTO v_snapshot
  FROM public.onyx_snapshots s
  WHERE s.id=p_snapshot_id AND s.organization_id=v_org AND s.status='ready';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='ready Onyx snapshot is unavailable in the current organization';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id',a.id,'organization_id',a.organization_id,'operation',a.operation,'status',a.status,
    'snapshot_id',a.snapshot_id,'order_id',a.order_id,'request_sha256',a.request_sha256,
    'response_sha256',a.response_sha256,'http_status',a.http_status,
    'external_request_id',a.external_request_id,'error_code',a.error_code,'error_summary',a.error_summary,
    'started_at',a.started_at,'completed_at',a.completed_at
  ) INTO v_last
  FROM public.onyx_live_sync_attempts a
  WHERE a.organization_id=v_org AND a.operation='inventory_pull'
    AND a.snapshot_id=p_snapshot_id
  ORDER BY a.started_at DESC,a.id DESC LIMIT 1;

  SELECT pg_catalog.jsonb_build_object(
    'id',a.id,'organization_id',a.organization_id,'operation',a.operation,'status',a.status,
    'snapshot_id',a.snapshot_id,'order_id',a.order_id,'request_sha256',a.request_sha256,
    'response_sha256',a.response_sha256,'http_status',a.http_status,
    'external_request_id',a.external_request_id,'started_at',a.started_at,'completed_at',a.completed_at
  ) INTO v_latest_success
  FROM public.onyx_live_sync_attempts a
  WHERE a.organization_id=v_org AND a.status='succeeded'
  ORDER BY a.completed_at DESC,a.id DESC LIMIT 1;

  SELECT pg_catalog.jsonb_build_object(
    'id',a.id,'operation',a.operation,'status',a.status,'snapshot_id',a.snapshot_id,'order_id',a.order_id,
    'http_status',a.http_status,'request_sha256',a.request_sha256,'response_sha256',a.response_sha256,
    'external_request_id',a.external_request_id,'error_code',a.error_code,'error_summary',a.error_summary,
    'started_at',a.started_at,'completed_at',a.completed_at
  ) INTO v_snapshot_success
  FROM public.onyx_live_sync_attempts a
  WHERE a.organization_id=v_org AND a.operation='inventory_pull'
    AND a.status='succeeded' AND a.snapshot_id=p_snapshot_id
  ORDER BY a.completed_at DESC,a.id DESC LIMIT 1;

  RETURN pg_catalog.jsonb_build_object(
    'organization_id',v_org,'snapshot_id',v_snapshot.id,
    'last_sync_attempt',v_last,
    'latest_successful_connection',v_latest_success,
    'snapshot_sync_proven',v_snapshot_success IS NOT NULL,
    'snapshot_sync_success',v_snapshot_success,
    'live_connection_proven',v_latest_success IS NOT NULL,
    'live_connection_message',CASE WHEN v_latest_success IS NULL
      THEN 'No successful server-recorded Onyx provider response is available; snapshot metadata is not live-sync proof.'
      ELSE 'A server-recorded Onyx provider response succeeded at the recorded timestamp; this is historical evidence, not a real-time health guarantee.' END
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_onyx_live_sync_attempt_evidence(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_onyx_live_sync_attempt_evidence(uuid) TO authenticated;
CREATE TABLE IF NOT EXISTS public.onyx_order_export_requests (
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  request_key uuid NOT NULL,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  source_snapshot_id uuid,
  item_count integer NOT NULL CHECK (item_count BETWEEN 1 AND 500),
  audit_id uuid REFERENCES public.audit_logs(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  PRIMARY KEY (organization_id,actor_profile_id,request_key),
  UNIQUE (audit_id)
);
GRANT ALL ON TABLE public."onyx_order_export_requests" TO service_role;
ALTER TABLE public.onyx_order_export_requests ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.onyx_order_export_requests FROM PUBLIC, anon, authenticated, service_role;
DROP FUNCTION IF EXISTS public.record_onyx_order_export(uuid,integer);
CREATE OR REPLACE FUNCTION public.record_onyx_order_export(
  p_order_id uuid,
  p_item_count integer,
  p_source_snapshot_id uuid DEFAULT NULL,
  p_request_key uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_order public.orders%ROWTYPE;
  v_snapshot public.onyx_snapshots%ROWTYPE;
  v_job public.import_jobs%ROWTYPE;
  v_job_found boolean := false;
  v_item record;
  v_match_count integer;
  v_row_number integer;
  v_row_hash text;
  v_row_status text;
  v_external_ids jsonb;
  v_external_ids_truncated boolean;
  v_item_mappings jsonb := '[]'::jsonb;
  v_total integer := 0;
  v_matched integer := 0;
  v_unmatched integer := 0;
  v_ambiguous integer := 0;
  v_non_valid integer := 0;
  v_snapshot_not_selected integer := 0;
  v_trace_status text;
  v_trace jsonb;
  v_last_attempt jsonb;
  v_latest_success jsonb;
  v_snapshot_success jsonb;
  v_request_key uuid := coalesce(p_request_key,gen_random_uuid());
  v_existing public.onyx_order_export_requests%ROWTYPE;
  v_claimed uuid;
  v_audit_id uuid;
  v_org_name text;
  v_live_connection_proven boolean := false;
  v_snapshot_sync_proven boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff permission required to prepare an Onyx export';
  END IF;
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization is required';
  END IF;
  SELECT o.* INTO v_order FROM public.orders o
  WHERE o.id=p_order_id AND o.organization_id=v_org FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='order not found in the active organization';
  END IF;
  IF p_item_count IS NULL OR p_item_count NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='export requires between 1 and 500 order items';
  END IF;
  IF v_order.status NOT IN ('confirmed','processing','shipped','delivered')
     OR coalesce(v_order.quantity_review_required,false) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only approved orders may be prepared for Onyx export';
  END IF;
  SELECT count(*)::integer INTO v_total FROM public.order_items oi WHERE oi.order_id=v_order.id;
  IF v_total<1 OR p_item_count<>v_total THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='export item count does not match the persisted order';
  END IF;
  IF p_source_snapshot_id IS NOT NULL THEN
    SELECT s.* INTO v_snapshot
    FROM public.onyx_snapshots s
    WHERE s.id=p_source_snapshot_id AND s.organization_id=v_org
      AND s.status='ready' AND s.report_type IN ('inventory','inventory_stock');
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='ready Onyx inventory snapshot is unavailable in the current organization';
    END IF;
    IF v_snapshot.source_import_job_id IS NOT NULL THEN
      SELECT j.* INTO v_job
      FROM public.import_jobs j
      WHERE j.id=v_snapshot.source_import_job_id AND j.organization_id=v_org;
      v_job_found := FOUND;
    END IF;
  END IF;

  -- Claim an organization/actor-scoped request key before writing audit. A replay cannot
  -- create a second audit event, and reusing the key for a different payload is rejected.
  INSERT INTO public.onyx_order_export_requests(
    organization_id,actor_profile_id,request_key,order_id,source_snapshot_id,item_count
  ) VALUES (v_org,v_actor,v_request_key,v_order.id,p_source_snapshot_id,p_item_count)
  ON CONFLICT (organization_id,actor_profile_id,request_key) DO NOTHING
  RETURNING request_key INTO v_claimed;
  IF v_claimed IS NULL THEN
    SELECT r.* INTO v_existing FROM public.onyx_order_export_requests r
    WHERE r.organization_id=v_org AND r.actor_profile_id=v_actor AND r.request_key=v_request_key
    FOR UPDATE;
    IF NOT FOUND OR v_existing.order_id<>v_order.id
       OR v_existing.source_snapshot_id IS DISTINCT FROM p_source_snapshot_id
       OR v_existing.item_count<>p_item_count THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='export request key is already bound to a different order or source snapshot';
    END IF;
    IF v_existing.audit_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='export audit is incomplete; retry with the same request key';
    END IF;
    RETURN v_existing.audit_id;
  END IF;

  IF p_source_snapshot_id IS NULL THEN
    v_snapshot_not_selected:=v_total;
    v_trace_status:='snapshot_not_selected';
  ELSE
    FOR v_item IN
      SELECT oi.id,oi.product_id,
        coalesce(nullif(pg_catalog.btrim(oi.item_code),''),nullif(pg_catalog.btrim(p.item_code),'')) AS resolved_item_code
      FROM public.order_items oi
      LEFT JOIN public.products p ON p.id=oi.product_id AND p.organization_id=v_org
      WHERE oi.order_id=v_order.id
      ORDER BY oi.id
    LOOP
      v_match_count:=0;
      v_row_number:=NULL; v_row_hash:=NULL; v_row_status:=NULL;
      v_external_ids:='{}'::jsonb; v_external_ids_truncated:=false;
      IF v_item.resolved_item_code IS NOT NULL THEN
        SELECT count(*)::integer INTO v_match_count
        FROM public.onyx_snapshot_rows r
        WHERE r.organization_id=v_org AND r.snapshot_id=v_snapshot.id
          AND coalesce(nullif(r.data->>'item_code',''),r.canonical_key)=v_item.resolved_item_code;
      END IF;
      IF v_match_count=1 THEN
        SELECT r.row_number,r.row_hash,r.status,
          (SELECT coalesce(pg_catalog.jsonb_object_agg(candidate.key,pg_catalog.left(pg_catalog.btrim(r.data->>candidate.key),256) ORDER BY candidate.key),'{}'::jsonb)
           FROM (VALUES ('external_id'),('externalId'),('source_id'),('sourceId'),('onyx_id'),('onyx_code'),('external_code')) AS candidate(key)
           WHERE r.data ? candidate.key AND nullif(pg_catalog.btrim(r.data->>candidate.key),'') IS NOT NULL),
          EXISTS (
            SELECT 1 FROM (VALUES ('external_id'),('externalId'),('source_id'),('sourceId'),('onyx_id'),('onyx_code'),('external_code')) AS candidate(key)
            WHERE r.data ? candidate.key AND nullif(pg_catalog.btrim(r.data->>candidate.key),'') IS NOT NULL
              AND pg_catalog.char_length(pg_catalog.btrim(r.data->>candidate.key))>256
          )
        INTO v_row_number,v_row_hash,v_row_status,v_external_ids,v_external_ids_truncated
        FROM public.onyx_snapshot_rows r
        WHERE r.organization_id=v_org AND r.snapshot_id=v_snapshot.id
          AND coalesce(nullif(r.data->>'item_code',''),r.canonical_key)=v_item.resolved_item_code;
      END IF;

      IF v_match_count=0 THEN
        v_unmatched:=v_unmatched+1;
      ELSIF v_match_count>1 THEN
        v_ambiguous:=v_ambiguous+1;
      ELSIF v_row_status IS DISTINCT FROM 'valid' THEN
        v_non_valid:=v_non_valid+1;
      ELSE
        v_matched:=v_matched+1;
      END IF;

      v_item_mappings:=v_item_mappings || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
        'order_item_id',v_item.id,
        'product_id',CASE WHEN EXISTS(SELECT 1 FROM public.products p WHERE p.id=v_item.product_id AND p.organization_id=v_org) THEN v_item.product_id ELSE NULL END,
        'item_code',v_item.resolved_item_code,
        'source_mapping_status',CASE
          WHEN v_match_count=0 THEN 'unmatched'
          WHEN v_match_count>1 THEN 'ambiguous'
          WHEN v_row_status IS DISTINCT FROM 'valid' THEN 'matched_non_valid_row'
          ELSE 'matched' END,
        'source_row_count',v_match_count,
        'source_row_number',CASE WHEN v_match_count=1 THEN v_row_number ELSE NULL END,
        'source_row_status',CASE WHEN v_match_count=1 THEN v_row_status ELSE NULL END,
        'source_row_hash',CASE WHEN v_match_count=1 THEN v_row_hash ELSE NULL END,
        'external_ids',CASE WHEN v_match_count=1 THEN v_external_ids ELSE '{}'::jsonb END,
        'external_ids_truncated',CASE WHEN v_match_count=1 THEN v_external_ids_truncated ELSE false END
      ));
    END LOOP;

    IF v_snapshot.source_import_job_id IS NULL THEN
      v_trace_status:='snapshot_without_import_job';
    ELSIF NOT v_job_found THEN
      v_trace_status:='linked_import_job_unavailable';
    ELSIF v_job.file_hash IS DISTINCT FROM v_snapshot.source_file_hash THEN
      v_trace_status:='linked_hash_mismatch';
    ELSIF v_matched=v_total THEN
      v_trace_status:='linked_complete';
    ELSIF v_matched=0 AND v_unmatched+v_ambiguous+v_non_valid=v_total THEN
      v_trace_status:='no_item_matches';
    ELSE
      v_trace_status:='linked_partial';
    END IF;
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id',a.id,'operation',a.operation,'status',a.status,'snapshot_id',a.snapshot_id,'order_id',a.order_id,
    'request_sha256',a.request_sha256,'response_sha256',a.response_sha256,'http_status',a.http_status,
    'external_request_id',a.external_request_id,'error_code',a.error_code,'error_summary',a.error_summary,
    'started_at',a.started_at,'completed_at',a.completed_at
  ) INTO v_last_attempt
  FROM public.onyx_live_sync_attempts a
  WHERE a.organization_id=v_org AND (
    (a.operation='inventory_pull' AND (
      (p_source_snapshot_id IS NULL AND a.snapshot_id IS NULL)
      OR a.snapshot_id=p_source_snapshot_id
    ))
    OR (a.operation='order_push' AND a.order_id=v_order.id)
  )
  ORDER BY a.started_at DESC,a.id DESC LIMIT 1;

  SELECT pg_catalog.jsonb_build_object(
    'id',a.id,'operation',a.operation,'status',a.status,'snapshot_id',a.snapshot_id,'order_id',a.order_id,
    'http_status',a.http_status,'request_sha256',a.request_sha256,'response_sha256',a.response_sha256,
    'external_request_id',a.external_request_id,'error_code',a.error_code,'error_summary',a.error_summary,
    'started_at',a.started_at,'completed_at',a.completed_at
  ) INTO v_latest_success
  FROM public.onyx_live_sync_attempts a
  WHERE a.organization_id=v_org AND a.status='succeeded'
  ORDER BY a.completed_at DESC,a.id DESC LIMIT 1;

  IF p_source_snapshot_id IS NOT NULL THEN
    SELECT pg_catalog.jsonb_build_object(
      'id',a.id,'snapshot_id',a.snapshot_id,'http_status',a.http_status,
      'request_sha256',a.request_sha256,'response_sha256',a.response_sha256,
      'external_request_id',a.external_request_id,'started_at',a.started_at,'completed_at',a.completed_at
    ) INTO v_snapshot_success
    FROM public.onyx_live_sync_attempts a
    WHERE a.organization_id=v_org AND a.operation='inventory_pull'
      AND a.status='succeeded' AND a.snapshot_id=p_source_snapshot_id
    ORDER BY a.completed_at DESC,a.id DESC LIMIT 1;
  END IF;
  v_live_connection_proven:=v_latest_success IS NOT NULL;
  v_snapshot_sync_proven:=v_snapshot_success IS NOT NULL;

  SELECT o.name INTO v_org_name FROM public.organizations o WHERE o.id=v_org AND o.is_active;
  v_trace:=pg_catalog.jsonb_build_object(
    'organization_id',v_org,
    'snapshot_id',p_source_snapshot_id,
    'source_trace_status',v_trace_status,
    'snapshot',CASE WHEN p_source_snapshot_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'id',v_snapshot.id,'source_import_job_id',v_snapshot.source_import_job_id,
      'source_file_hash',v_snapshot.source_file_hash,'source_file_name',v_snapshot.source_file_name,
      'report_type',v_snapshot.report_type,'period_key',v_snapshot.period_key,
      'snapshot_version',v_snapshot.snapshot_version,'created_at',v_snapshot.created_at
    ) END,
    'import_job',CASE WHEN p_source_snapshot_id IS NULL OR NOT v_job_found THEN NULL ELSE pg_catalog.jsonb_build_object(
      'id',v_job.id,'source_system',v_job.source_system,'job_type',v_job.job_type,'status',v_job.status,
      'file_hash',v_job.file_hash,'error_code',CASE WHEN pg_catalog.jsonb_typeof(to_jsonb(v_job.error_summary))='object' THEN v_job.error_summary->>'code' ELSE NULL END,
      'file_hash_matches_snapshot',v_job.file_hash IS NOT DISTINCT FROM v_snapshot.source_file_hash
    ) END,
    'item_counts',pg_catalog.jsonb_build_object(
      'total',v_total,'matched',v_matched,'unmatched',v_unmatched,'ambiguous',v_ambiguous,
      'non_valid',v_non_valid,'snapshot_not_selected',v_snapshot_not_selected
    ),
    'item_mappings',v_item_mappings,
    'last_sync_attempt',v_last_attempt,
    'live_sync_evidence',pg_catalog.jsonb_build_object(
      'status',CASE WHEN v_live_connection_proven THEN 'proven' ELSE 'not_proven' END,
      'live_connection_proven',v_live_connection_proven,
      'latest_successful_attempt_id',coalesce(v_latest_success->>'id',NULL),
      'latest_successful_at',coalesce(v_latest_success->>'completed_at',NULL),
      'snapshot_sync_proven',v_snapshot_sync_proven,
      'snapshot_sync_success',v_snapshot_success,
      'message',CASE WHEN v_live_connection_proven
        THEN 'A server-recorded provider response succeeded at the recorded timestamp; it does not prove current real-time availability.'
        ELSE 'No server-recorded successful Onyx provider response is available. A saved snapshot or prepared XLSX is not live-sync proof.' END
    )
  );

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES (
    v_org,v_actor,'onyx_export.prepared','order',v_order.id,NULL,
    pg_catalog.jsonb_build_object(
      'format','xlsx','profile','onyx-order-27/v1','column_count',27,'item_count',v_total,
      'order_number',v_order.order_number,'order_status',v_order.status,
      'compatibility_verified',false,'download_completion_verified',false,'target_import_verified',false,
      'live_sync_triggered',false,'request_key',v_request_key,'generated_at',pg_catalog.clock_timestamp(),
      'organization_id',v_org,'source_trace',v_trace
    ),pg_catalog.clock_timestamp()
  ) RETURNING id INTO v_audit_id;

  UPDATE public.onyx_order_export_requests
  SET audit_id=v_audit_id
  WHERE organization_id=v_org AND actor_profile_id=v_actor AND request_key=v_request_key AND audit_id IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='could not bind export request to the audit event';
  END IF;
  RETURN v_audit_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.record_onyx_order_export(uuid,integer,uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_onyx_order_export(uuid,integer,uuid,uuid) TO authenticated;
COMMENT ON TABLE public.onyx_live_sync_attempts IS
  'Service-role-only, append/result-locked evidence of an actual provider request; no browser role may create a successful connection record.';
COMMENT ON FUNCTION public.record_onyx_live_sync_attempt(text,text,uuid,uuid,uuid,uuid,text,integer,text,text,text,text) IS
  'Service-role-only state machine for redacted Onyx live request evidence. A success requires a 2xx response plus request and response SHA-256 fingerprints.';
COMMENT ON FUNCTION public.record_onyx_order_export(uuid,integer,uuid,uuid) IS
  'Tenant-scoped, idempotent Onyx XLSX preparation audit with source snapshot and external-ID line mapping. It never asserts download completion, target import acceptance, or live sync.';

-- SOURCE: 20261022130000_customer_company_invitation_sha256_auth_confirmation.sql
ALTER TABLE public.customer_company_invitations
  DROP CONSTRAINT IF EXISTS customer_company_invitations_token_hash_check;
ALTER TABLE public.customer_company_invitations
  ADD CONSTRAINT customer_company_invitations_token_hash_check
  CHECK (token_hash ~ '^([0-9a-f]{32}|[0-9a-f]{64})$');
CREATE OR REPLACE FUNCTION public.customer_company_invitation_sha256(p_token text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_crypto_schema text;
  v_hash text;
BEGIN
  IF p_token IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invitation token is required';
  END IF;
  SELECT n.nspname INTO v_crypto_schema
  FROM pg_catalog.pg_extension e
  JOIN pg_catalog.pg_namespace n ON n.oid=e.extnamespace
  WHERE e.extname='pgcrypto';
  IF v_crypto_schema IS NULL
     OR pg_catalog.to_regprocedure(pg_catalog.format('%I.digest(text,text)',v_crypto_schema)) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='pgcrypto SHA-256 digest function is unavailable';
  END IF;
  EXECUTE pg_catalog.format(
    'SELECT pg_catalog.encode(%I.digest($1::text, ''sha256''), ''hex'')',
    v_crypto_schema
  ) INTO v_hash USING p_token;
  RETURN v_hash;
END;
$function$;
REVOKE ALL ON FUNCTION public.customer_company_invitation_sha256(text) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_company_invitation(p_email text,p_member_role text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer public.customers%ROWTYPE;
  v_email text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_email,'')));
  v_role text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_member_role,'')));
  v_token text;
  v_id uuid;
  v_expires timestamptz := pg_catalog.now() + interval '7 days';
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required';
  END IF;
  IF v_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' OR pg_catalog.length(v_email)>254 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='أدخل بريدًا إلكترونيًا صحيحًا للدعوة';
  END IF;
  IF v_role NOT IN('buyer','finance','viewer') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='دور عضو الشركة غير مسموح';
  END IF;

  SELECT c.* INTO v_customer
  FROM public.customers c
  JOIN public.profiles p ON p.id=c.profile_id
  WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
    AND p.organization_id=c.organization_id
    AND c.organization_id=public.current_organization_id()
  ORDER BY c.created_at,c.id
  LIMIT 1 FOR UPDATE OF c;

  IF NOT FOUND OR v_customer.status<>'approved' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يجب أن يكون حساب مالك الشركة نشطًا ومعتمدًا لإرسال الدعوات';
  END IF;
  IF v_email=pg_catalog.lower(coalesce(auth.jwt()->>'email','')) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن دعوة بريد حساب المالك نفسه';
  END IF;

  UPDATE public.customer_company_invitations
  SET status='revoked', updated_at=pg_catalog.now()
  WHERE customer_id=v_customer.id AND invited_email=v_email AND status='pending';

  v_token := pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-','')
          || pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-','');

  INSERT INTO public.customer_company_invitations(
    organization_id,customer_id,invited_email,member_role,token_hash,status,invited_by,expires_at
  )
  VALUES(
    v_customer.organization_id,v_customer.id,v_email,v_role,
    public.customer_company_invitation_sha256(v_token),
    'pending',v_profile,v_expires
  )
  RETURNING id INTO v_id;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value,created_at)
  VALUES(
    v_customer.organization_id,v_profile,'customer_company_invitation.created',
    'customer_company_invitation',v_id,
    pg_catalog.jsonb_build_object('member_role',v_role,'expires_at',v_expires),pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'invitation_id',v_id,'invited_email',v_email,'member_role',v_role,
    'invitation_token',v_token,'expires_at',v_expires
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_company_invitation(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_company_invitation(text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.accept_customer_company_invitation(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_email text := pg_catalog.lower(pg_catalog.btrim(coalesce(auth.jwt()->>'email','')));
  v_confirmed_email text;
  v_invitation public.customer_company_invitations%ROWTYPE;
  v_org uuid;
  v_roles text[];
  v_membership uuid;
  v_company text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.profiles p
    WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يجب تسجيل الدخول بحساب نشط لقبول الدعوة';
  END IF;
  IF coalesce(p_token,'') !~ '^[0-9a-fA-F]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='رابط الدعوة غير صالح';
  END IF;

  -- Match new SHA-256 digests first; retain MD5 lookup only for pre-migration pending invitations.
  SELECT i.* INTO v_invitation
  FROM public.customer_company_invitations i
  WHERE i.token_hash IN (
    public.customer_company_invitation_sha256(pg_catalog.lower(p_token)),
    pg_catalog.md5(pg_catalog.lower(p_token))
  )
  FOR UPDATE;

  IF NOT FOUND OR v_invitation.status<>'pending' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الدعوة غير موجودة أو استُخدمت أو أُلغيت';
  END IF;
  IF v_invitation.expires_at<=pg_catalog.now() THEN
    UPDATE public.customer_company_invitations SET status='expired',updated_at=pg_catalog.now() WHERE id=v_invitation.id;
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='انتهت صلاحية الدعوة؛ اطلب رابطًا جديدًا';
  END IF;

  -- Supabase Auth's persistent user record is authoritative, not a JWT confirmation claim.
  SELECT pg_catalog.lower(pg_catalog.btrim(coalesce(u.email,'')))
    INTO v_confirmed_email
  FROM auth.users u
  WHERE u.id=auth.uid() AND u.email_confirmed_at IS NOT NULL;

  IF NOT FOUND OR v_confirmed_email='' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='أكّد بريدك الإلكتروني قبل قبول الدعوة';
  END IF;
  IF v_email='' OR v_email<>v_invitation.invited_email OR v_confirmed_email<>v_invitation.invited_email THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='سجّل الدخول بالبريد الإلكتروني الذي استلم الدعوة';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS DISTINCT FROM v_invitation.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='حسابك لا ينتمي إلى نطاق المؤسسة المدعوة';
  END IF;

  SELECT pg_catalog.array_agg(r.role ORDER BY r.role)
    INTO v_roles FROM public.user_roles r WHERE r.profile_id=v_profile;
  IF NOT coalesce('customer'=ANY(v_roles),false)
      OR coalesce(v_roles,ARRAY[]::text[]) && ARRAY['admin','manager','staff','accountant']::text[] THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الدعوة مخصصة لحساب عميل وليست حساب فريق تشغيل';
  END IF;
  IF EXISTS(SELECT 1 FROM public.customers c WHERE c.profile_id=v_profile) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='هذا الحساب مرتبط بالفعل بسجل عميل مستقل؛ يلزم ربطه يدويًا دون نقل تاريخه';
  END IF;
  IF EXISTS(SELECT 1 FROM public.customer_company_memberships m WHERE m.profile_id=v_profile AND m.status='active') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='هذا الحساب مرتبط بالفعل بشركة أخرى';
  END IF;

  INSERT INTO public.customer_company_memberships(
    organization_id,customer_id,profile_id,member_role,status,invited_by,accepted_at,created_at,updated_at
  )
  VALUES(
    v_invitation.organization_id,v_invitation.customer_id,v_profile,v_invitation.member_role,
    'active',v_invitation.invited_by,pg_catalog.now(),pg_catalog.now(),pg_catalog.now()
  )
  ON CONFLICT(customer_id,profile_id) DO UPDATE
    SET member_role=EXCLUDED.member_role,status='active',invited_by=EXCLUDED.invited_by,
        accepted_at=pg_catalog.now(),updated_at=pg_catalog.now()
    WHERE public.customer_company_memberships.status='revoked'
  RETURNING id INTO v_membership;

  IF v_membership IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='تعذر تفعيل عضوية الشركة؛ تحقق من العضويات السابقة';
  END IF;

  UPDATE public.customer_company_invitations
  SET status='accepted',accepted_by=v_profile,accepted_at=pg_catalog.now(),updated_at=pg_catalog.now()
  WHERE id=v_invitation.id AND status='pending';

  SELECT c.business_name INTO v_company
  FROM public.customers c
  WHERE c.id=v_invitation.customer_id AND c.organization_id=v_invitation.organization_id;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value,created_at)
  VALUES(
    v_invitation.organization_id,v_profile,'customer_company_invitation.accepted',
    'customer_company_membership',v_membership,
    pg_catalog.jsonb_build_object('member_role',v_invitation.member_role),pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'membership_id',v_membership,'customer_id',v_invitation.customer_id,
    'company_name',v_company,'member_role',v_invitation.member_role,'status','active'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.accept_customer_company_invitation(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.accept_customer_company_invitation(text) TO authenticated;

-- SOURCE: 20261022200000_admin_catalog_category_rename.sql
CREATE OR REPLACE FUNCTION public.rename_admin_catalog_category(
  p_category_id uuid,
  p_name text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_name text := pg_catalog.btrim(coalesce(p_name, ''));
  v_old public.categories%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN('admin','manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  IF p_category_id IS NULL OR pg_catalog.length(v_name) < 1 OR pg_catalog.length(v_name) > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'category id or name is invalid';
  END IF;

  SELECT c.* INTO v_old
  FROM public.categories AS c
  WHERE c.id = p_category_id AND c.organization_id = o
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'category not found in organization';
  END IF;

  IF v_old.is_active IS DISTINCT FROM true THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'archived category cannot be renamed';
  END IF;

  -- Serialize creates and renames that target the same normalized tenant/parent/name.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      o::text || ':cat:' || coalesce(v_old.parent_id::text, 'root') || ':' ||
      pg_catalog.lower(v_name),
      0
    )
  );

  IF EXISTS (
    SELECT 1
    FROM public.categories AS c
    WHERE c.organization_id = o
      AND c.parent_id IS NOT DISTINCT FROM v_old.parent_id
      AND c.is_active = true
      AND c.id <> p_category_id
      AND pg_catalog.lower(pg_catalog.btrim(c.name)) = pg_catalog.lower(v_name)
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '23505',
      MESSAGE = 'active category with the same name already exists under this parent';
  END IF;

  IF v_old.name IS DISTINCT FROM v_name THEN
    UPDATE public.categories
       SET name = v_name
     WHERE id = p_category_id AND organization_id = o;

    INSERT INTO public.audit_logs(
      organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
    ) VALUES (
      o, v_actor, 'catalog.category_renamed', 'category', p_category_id,
      pg_catalog.jsonb_build_object(
        'name', v_old.name,
        'parent_id', v_old.parent_id,
        'code', v_old.code,
        'sort_order', v_old.sort_order,
        'is_active', v_old.is_active
      ),
      pg_catalog.jsonb_build_object(
        'name', v_name,
        'parent_id', v_old.parent_id,
        'code', v_old.code,
        'sort_order', v_old.sort_order,
        'is_active', v_old.is_active
      )
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', p_category_id,
    'name', v_name,
    'renamed', v_old.name IS DISTINCT FROM v_name
  );
END
$function$;
REVOKE ALL ON FUNCTION public.rename_admin_catalog_category(uuid,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.rename_admin_catalog_category(uuid,text) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.rename_admin_catalog_category(uuid,text) TO authenticated;

-- SOURCE: 20261022210000_staff_finance_print_reversed_credit_memos.sql
CREATE OR REPLACE FUNCTION public.get_finance_document_print_options(p_limit integer, p_offset integer)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid;
  v_cc bigint; v_ic bigint; v_mc bigint;
  v_customers jsonb; v_invoices jsonb; v_memos jsonb; v_organization_name text;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance()
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to list printable customer documents';
  END IF;

  SELECT NULLIF(pg_catalog.btrim(o.name),'') INTO v_organization_name
    FROM public.organizations o WHERE o.id=v_org AND o.is_active;
  IF v_organization_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='active organization identity is unavailable for financial printing';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='finance print option limit must be between 1 and 500';
  END IF;
  IF p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='finance print option offset must be between 0 and 10000000';
  END IF;

  SELECT count(*) INTO v_cc FROM public.customers c WHERE c.organization_id=v_org;
  SELECT count(*) INTO v_ic FROM public.customer_invoices i WHERE i.organization_id=v_org;
  SELECT count(*) INTO v_mc FROM public.customer_return_credit_memos m
    WHERE m.organization_id=v_org AND m.status IN ('draft','posted','reversed');

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',c.id,'customer_code',c.customer_code,
    'business_name',c.business_name,'contact_name',c.contact_name)
    ORDER BY c.business_name,c.customer_code,c.id),'[]'::jsonb) INTO v_customers
  FROM (
    SELECT c.id,c.customer_code,c.business_name,c.contact_name FROM public.customers c
    WHERE c.organization_id=v_org ORDER BY c.business_name,c.customer_code,c.id
    LIMIT p_limit OFFSET p_offset
  ) c;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',i.id,'invoice_number',i.invoice_number,'customer_id',i.customer_id,
    'customer_name',COALESCE(NULLIF(btrim(c.business_name),''),NULLIF(btrim(c.contact_name),''),i.customer_id::text),
    'status',i.status,'issued_at',i.issued_at,'currency',i.currency)
    ORDER BY i.issued_at DESC,i.id),'[]'::jsonb) INTO v_invoices
  FROM (
    SELECT i.id,i.invoice_number,i.customer_id,i.status,i.issued_at,i.currency
    FROM public.customer_invoices i WHERE i.organization_id=v_org
    ORDER BY i.issued_at DESC,i.id LIMIT p_limit OFFSET p_offset
  ) i
  JOIN public.customers c ON c.id=i.customer_id AND c.organization_id=v_org;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',m.id,'memo_number',m.memo_number,'customer_id',m.customer_id,
    'customer_name',COALESCE(NULLIF(btrim(c.business_name),''),NULLIF(btrim(c.contact_name),''),m.customer_id::text),
    'invoice_number',i.invoice_number,'status',m.status,'created_at',m.created_at,'currency',m.currency,
    'total_amount',m.total_amount::text) ORDER BY m.created_at DESC,m.id),'[]'::jsonb) INTO v_memos
  FROM (
    SELECT m.id,m.memo_number,m.customer_id,m.invoice_id,m.status,m.created_at,m.currency,m.total_amount
    FROM public.customer_return_credit_memos m
    WHERE m.organization_id=v_org AND m.status IN ('draft','posted','reversed')
    ORDER BY m.created_at DESC,m.id LIMIT p_limit OFFSET p_offset
  ) m
  JOIN public.customers c ON c.id=m.customer_id AND c.organization_id=v_org
  JOIN public.customer_invoices i ON i.id=m.invoice_id AND i.organization_id=v_org;

  RETURN jsonb_build_object(
    'organization_name',v_organization_name,
    'customers',v_customers,'customers_has_more',v_cc>(p_offset::bigint+p_limit::bigint),
    'invoices',v_invoices,'invoices_has_more',v_ic>(p_offset::bigint+p_limit::bigint),
    'credit_memos',v_memos,'credit_memos_has_more',v_mc>(p_offset::bigint+p_limit::bigint),
    'limit',p_limit,'offset',p_offset
  );
END;$function$;
REVOKE ALL ON FUNCTION public.get_finance_document_print_options(integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_finance_document_print_options(integer,integer) TO authenticated;
COMMENT ON FUNCTION public.get_finance_document_print_options(integer,integer) IS
  'Tenant-scoped paginated finance print selectors for active admin, manager and accountant profiles; rows are ordered deterministically and offsets are bounded.';
CREATE OR REPLACE FUNCTION public.get_finance_document_print_options(p_limit integer DEFAULT 500)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
  SELECT public.get_finance_document_print_options(p_limit,0);
$function$;
REVOKE ALL ON FUNCTION public.get_finance_document_print_options(integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_finance_document_print_options(integer) TO authenticated;
COMMENT ON FUNCTION public.get_finance_document_print_options(integer) IS
  'Tenant-scoped finance print selectors for active admin, manager and accountant profiles; first page delegates to the bounded paginated function.';
CREATE OR REPLACE FUNCTION public.get_customer_return_credit_memo_pdf(p_credit_memo_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_memo public.customer_return_credit_memos%ROWTYPE;
  v_result jsonb;
  v_line_count integer;
  v_line_subtotal numeric(15,2);
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to print a customer return credit memo';
  END IF;
  IF p_credit_memo_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo id is required';
  END IF;
  SELECT m.* INTO v_memo FROM public.customer_return_credit_memos m
   WHERE m.id=p_credit_memo_id AND m.organization_id=v_org AND m.status IN ('draft','posted','reversed');
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='credit memo was not found in the active organization or is not printable';
  END IF;
  IF v_memo.status='reversed' AND NOT EXISTS (
    SELECT 1
      FROM public.accounting_return_credit_memo_reversals rv
      JOIN public.accounting_return_credit_memo_postings sp
        ON sp.organization_id=rv.organization_id AND sp.credit_memo_id=rv.credit_memo_id
       AND sp.journal_entry_id=rv.original_journal_entry_id
      JOIN public.accounting_journal_entries original_journal
        ON original_journal.organization_id=sp.organization_id AND original_journal.id=sp.journal_entry_id
      JOIN public.accounting_journal_entries reversal_journal
        ON reversal_journal.organization_id=rv.organization_id AND reversal_journal.id=rv.reversal_journal_entry_id
     WHERE rv.organization_id=v_org AND rv.credit_memo_id=v_memo.id
       AND rv.reversal_journal_entry_id=v_memo.reversal_journal_entry_id
       AND rv.reason=v_memo.reversal_reason
       AND rv.source_amount=v_memo.total_amount AND rv.source_currency=v_memo.currency
       AND original_journal.status='posted' AND reversal_journal.status='posted'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reversed credit memo is missing its posted, reconciled reversal evidence; printing was denied';
  END IF;
  SELECT count(*)::integer,COALESCE(pg_catalog.sum(mi.credited_subtotal),0)::numeric(15,2)
    INTO v_line_count,v_line_subtotal FROM public.customer_return_credit_memo_items mi
   WHERE mi.organization_id=v_org AND mi.credit_memo_id=v_memo.id;
  IF v_line_count<1 OR v_line_subtotal IS DISTINCT FROM v_memo.subtotal_amount
     OR v_memo.total_amount IS DISTINCT FROM (v_memo.subtotal_amount+v_memo.tax_amount)::numeric(15,2) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo source lines and financial totals do not reconcile; printing was denied';
  END IF;
  SELECT pg_catalog.jsonb_build_object(
    'memo',pg_catalog.jsonb_build_object('id',m.id,'memo_number',m.memo_number,'status',m.status,
      'currency',m.currency,'subtotal_amount',m.subtotal_amount,'tax_amount',m.tax_amount,
      'total_amount',m.total_amount,'created_at',m.created_at,'posted_at',m.posted_at,
      'reversed_at',m.reversed_at,'reversal_reason',m.reversal_reason,
      'reversal_journal_entry_number',rj.entry_number::text,'reversal_journal_status',rj.status),
    'customer',pg_catalog.jsonb_build_object('id',c.id,
      'name',COALESCE(NULLIF(pg_catalog.btrim(c.business_name),''),NULLIF(pg_catalog.btrim(c.contact_name),''),c.id::text),
      'contact_name',NULLIF(pg_catalog.btrim(c.contact_name),'')),
    'invoice',pg_catalog.jsonb_build_object('id',i.id,'invoice_number',i.invoice_number,'currency',i.currency,
      'issued_at',i.issued_at,'subtotal',i.subtotal,'tax_amount',i.tax_amount,'total_amount',i.total_amount,
      'order_number',o.order_number),
    'return_request',pg_catalog.jsonb_build_object('id',rr.id,'request_number',rr.request_number,
      'status',rr.status,'created_at',rr.created_at),
    'journal',pg_catalog.jsonb_build_object('id',je.id,'entry_number',je.entry_number::text,
      'status',je.status,'entry_date',je.entry_date),
    'lines',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',mi.id,'item_code',mi.item_code_snapshot,'description',mi.description_snapshot,'unit',mi.unit_snapshot,
        'returned_quantity',mi.returned_quantity,'credited_subtotal',mi.credited_subtotal,
        'invoice_quantity',cii.quantity,'invoice_unit_price',cii.unit_price,'invoice_line_total',cii.line_total
      ) ORDER BY mi.created_at,mi.id)
      FROM public.customer_return_credit_memo_items mi
      JOIN public.customer_invoice_items cii ON cii.id=mi.invoice_item_id
       AND cii.organization_id=mi.organization_id AND cii.invoice_id=i.id
      WHERE mi.organization_id=v_org AND mi.credit_memo_id=m.id
    ),'[]'::jsonb)
  ) INTO v_result
  FROM public.customer_return_credit_memos m
  JOIN public.customers c ON c.id=m.customer_id AND c.organization_id=m.organization_id
  JOIN public.customer_invoices i ON i.id=m.invoice_id AND i.organization_id=m.organization_id
  JOIN public.orders o ON o.id=i.order_id AND o.organization_id=i.organization_id
  JOIN public.customer_return_requests rr ON rr.id=m.return_request_id AND rr.organization_id=m.organization_id
  JOIN public.accounting_return_credit_memo_postings sp ON sp.credit_memo_id=m.id AND sp.organization_id=m.organization_id
  JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
  LEFT JOIN public.accounting_return_credit_memo_reversals rv
    ON rv.organization_id=m.organization_id AND rv.credit_memo_id=m.id
  LEFT JOIN public.accounting_journal_entries rj
    ON rj.id=rv.reversal_journal_entry_id AND rj.organization_id=rv.organization_id
  WHERE m.id=v_memo.id AND m.organization_id=v_org AND m.status IN ('draft','posted','reversed');
  IF v_result IS NULL OR pg_catalog.jsonb_array_length(COALESCE(v_result->'lines','[]'::jsonb))<>v_line_count THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo source line details are incomplete; printing was denied';
  END IF;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_return_credit_memo_pdf(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_return_credit_memo_pdf(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_customer_return_credit_memo_pdf(uuid) IS
  'Finance-only tenant-scoped read model for printing the source invoice, return and linked journal details of a credit memo.';
NOTIFY pgrst, 'reload schema';
