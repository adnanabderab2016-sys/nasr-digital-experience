-- SOURCE: 20261027290000_customer_order_pricing_preview_member_revocation_guard.sql
CREATE OR REPLACE FUNCTION public.preview_customer_order_pricing(
  p_items jsonb,
  p_surface text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
  v_org uuid;
  v_customer uuid;
  v_locked_customer uuid;
  v_required_capability text;
  v_tier text := 'retail';
  v_customer_status text := 'pending';
  v_tier_label text := 'التجزئة';
  v_show_price boolean := false;
  v_show_tier boolean := false;
  v_setting_key text;
  v_line jsonb;
  v_item record;
  v_product_id uuid;
  v_quantity numeric(15,3);
  v_product record;
  v_unit_price numeric(15,2);
  v_line_total numeric(15,2);
  v_total numeric(15,2) := 0;
  v_items jsonb := '[]'::jsonb;
  v_input_items jsonb;
  v_count integer := 0;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;
  IF p_surface IS NULL OR p_surface NOT IN ('cart', 'orders') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'pricing preview surface must be cart or orders';
  END IF;
  -- A few SQL clients send a JSON array wrapped as a JSON string. Parse that layer once,
  -- then apply the same strict array type and line-count limit before touching catalog data.
  v_input_items := p_items;
  IF pg_catalog.jsonb_typeof(v_input_items) = 'string' THEN
    BEGIN
      v_input_items := (v_input_items #>> '{}')::jsonb;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'pricing preview requires a valid JSON array';
    END;
  END IF;
  IF v_input_items IS NULL OR pg_catalog.jsonb_typeof(v_input_items) <> 'array'
     OR pg_catalog.jsonb_array_length(v_input_items) > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'pricing preview accepts at most 100 order lines';
  END IF;

  -- Resolve identity and tenant through the central live-session helpers.
  -- A cryptographically valid but revoked JWT must not retain access to customer pricing.
  v_profile := public.current_profile_id();
  v_org := public.current_organization_id();
  IF v_profile IS NULL OR v_org IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.organizations o WHERE o.id = v_org AND o.is_active) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active profile and organization required';
  END IF;

  -- Membership permissions differ by surface: viewers may review catalog/cart prices,
  -- while order-review pricing requires explicit orders.create.
  IF (p_surface = 'cart' AND NOT public.current_customer_can('catalog.read'))
     OR (p_surface = 'orders' AND NOT public.current_customer_can('orders.create')) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer membership lacks permission for requested price preview';
  END IF;

  -- Serialize this monetary read with owner-initiated company-member revocation.
  -- The early capability check prevents unauthorized queries from taking unnecessary locks;
  -- the second check below observes revocation after any FOR SHARE wait.
  v_required_capability := CASE p_surface WHEN 'cart' THEN 'catalog.read' ELSE 'orders.create' END;
  v_customer := public.current_customer_id();
  IF v_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer membership lacks permission for requested price preview';
  END IF;

  SELECT c.id
    INTO v_locked_customer
    FROM public.customers AS c
   WHERE c.id = v_customer
     AND c.organization_id = v_org
   FOR SHARE;

  IF v_locked_customer IS NULL OR NOT public.current_customer_can(v_required_capability) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer membership lacks permission for requested price preview';
  END IF;

  -- Resolve direct customers and accepted company members through one authority.
  SELECT c.id, c.tier, c.status
    INTO v_customer, v_tier, v_customer_status
  FROM public.customers AS c
  WHERE c.id = v_customer
    AND c.organization_id = v_org
  LIMIT 1;

  IF v_customer IS NULL OR v_customer_status IS DISTINCT FROM 'approved' THEN
    v_tier := 'retail';
  ELSE
    v_tier := COALESCE(NULLIF(v_tier, ''), 'retail');
  END IF;
  v_tier_label := CASE v_tier
    WHEN 'super_wholesale' THEN 'جملة الجملة'
    WHEN 'wholesale' THEN 'الجملة'
    ELSE 'التجزئة'
  END;

  v_setting_key := CASE p_surface WHEN 'cart' THEN 'show_price_in_cart' ELSE 'show_price_in_orders' END;
  SELECT CASE WHEN pg_catalog.jsonb_typeof(s.value) = 'boolean'
              THEN (s.value #>> '{}')::boolean ELSE false END
    INTO v_show_price
  FROM public.admin_settings AS s
  WHERE s.organization_id = v_org AND s.key = v_setting_key;
  v_show_price := COALESCE(v_show_price, false);

  SELECT CASE WHEN pg_catalog.jsonb_typeof(s.value) = 'boolean'
              THEN (s.value #>> '{}')::boolean ELSE false END
    INTO v_show_tier
  FROM public.admin_settings AS s
  WHERE s.organization_id = v_org AND s.key = 'show_customer_tier_in_customer_views';
  v_show_tier := COALESCE(v_show_tier, false);

  IF NOT v_show_price THEN
    RETURN pg_catalog.jsonb_build_object(
      'visible', false,
      'surface', p_surface,
      'customer_tier_visible', v_show_tier,
      'customer_tier_label', CASE WHEN v_show_tier THEN v_tier_label ELSE NULL END
    );
  END IF;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(v_input_items) LOOP
    BEGIN
      v_product_id := (v_line->>'product_id')::uuid;
      v_quantity := (v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid product id or quantity in price preview';
    END;
    IF v_product_id IS NULL OR v_quantity IS NULL
       OR v_quantity <> pg_catalog.trunc(v_quantity)
       OR v_quantity < 1 OR v_quantity > 10000
       OR v_quantity::text IN ('NaN', 'Infinity', '-Infinity') THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'price preview quantity must be an integer between 1 and 10000';
    END IF;
  END LOOP;

  FOR v_item IN
    SELECT (e.value->>'product_id')::uuid AS product_id,
           pg_catalog.sum((e.value->>'quantity')::numeric)::numeric(15,3) AS quantity
    FROM pg_catalog.jsonb_array_elements(v_input_items) AS e(value)
    GROUP BY (e.value->>'product_id')::uuid
    ORDER BY (e.value->>'product_id')::uuid
  LOOP
    IF v_count >= 100 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'price preview contains too many unique products';
    END IF;
    SELECT p.id, p.name, p.item_code, p.unit
      INTO v_product
    FROM public.products AS p
    WHERE p.id = v_item.product_id
      AND p.organization_id = v_org
      AND p.status = 'active';
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'product unavailable in this organization';
    END IF;

    v_unit_price := public.customer_product_unit_price(v_item.product_id, v_org, v_tier, v_item.quantity);
    v_line_total := pg_catalog.round(v_unit_price * v_item.quantity, 2);
    v_items := v_items || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'product_id', v_item.product_id,
      'name', v_product.name,
      'item_code', v_product.item_code,
      'unit', v_product.unit,
      'quantity', v_item.quantity,
      'unit_price', v_unit_price,
      'line_total', v_line_total
    ));
    v_total := v_total + v_line_total;
    v_count := v_count + 1;
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'visible', true,
    'surface', p_surface,
    'items', v_items,
    'item_count', v_count,
    'currency', 'YER',
    'total_amount', v_total,
    'customer_tier_visible', v_show_tier,
    'customer_tier_label', CASE WHEN v_show_tier THEN v_tier_label ELSE NULL END
  );
END
$function$;
REVOKE ALL ON FUNCTION public.preview_customer_order_pricing(jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.preview_customer_order_pricing(jsonb, text) TO authenticated;
COMMENT ON FUNCTION public.preview_customer_order_pricing(jsonb, text) IS
  'Server-authoritative cart/order pricing preview; serializes customer-member reads with revocation and rechecks catalog.read/orders.create after lock waits.';

-- SOURCE: 20261027300000_revoke_direct_legacy_order_pricing_rpc.sql
REVOKE ALL ON FUNCTION public.preview_order_pricing(jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.preview_order_pricing(jsonb) TO service_role;
COMMENT ON FUNCTION public.preview_order_pricing(jsonb) IS
  'Internal server-only pricing implementation. Browser roles cannot call it directly; customer-facing checkout validation uses validate_checkout_cart, which returns only safe item metadata.';

-- SOURCE: 20261027310000_import_failure_metadata_integrity.sql
CREATE OR REPLACE FUNCTION public.fail_import_job_safely(
  p_job_id uuid,
  p_error_summary jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_job public.import_jobs%ROWTYPE;
  v_total integer := 0;
  v_failed integer := 0;
  v_snapshot uuid;
  v_safe_error_summary jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='غير مصرح بتحديث حالة دفعة الاستيراد';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='المؤسسة النشطة غير صالحة';
  END IF;
  IF p_error_summary IS NULL
     OR pg_catalog.jsonb_typeof(p_error_summary) <> 'object'
     OR pg_catalog.octet_length(p_error_summary::text) > 20000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='ملخص فشل الاستيراد غير صالح أو كبير جدًا';
  END IF;

  -- The client may describe the failure, but cannot replace the server-owned
  -- processing fingerprint, source identity, profile, period, or full-dataset decision.
  -- Only the two user-facing diagnostic fields are accepted from this payload.
  v_safe_error_summary := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'code', CASE
      WHEN pg_catalog.jsonb_typeof(p_error_summary->'code') = 'string'
      THEN pg_catalog.left(p_error_summary->>'code',120)
      ELSE NULL
    END,
    'message', CASE
      WHEN pg_catalog.jsonb_typeof(p_error_summary->'message') = 'string'
      THEN pg_catalog.left(p_error_summary->>'message',2000)
      ELSE NULL
    END
  ));

  SELECT j.* INTO v_job
    FROM public.import_jobs j
   WHERE j.id=p_job_id AND j.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='دفعة الاستيراد غير موجودة في المؤسسة النشطة';
  END IF;

  SELECT count(*)::integer,
         count(*) FILTER (WHERE r.status='rejected')::integer
    INTO v_total,v_failed
    FROM public.import_job_rows r
   WHERE r.import_job_id=v_job.id;

  IF v_job.status IN ('completed','completed_with_warnings','rejected','manual_review','ignored_duplicate','cancelled','rolled_back') THEN
    SELECT s.id INTO v_snapshot
      FROM public.onyx_snapshots s
     WHERE s.source_import_job_id=v_job.id AND s.organization_id=v_org AND s.status='ready'
     ORDER BY s.snapshot_version DESC LIMIT 1;
    RETURN pg_catalog.jsonb_build_object(
      'job_id',v_job.id,'status',v_job.status,'changed',false,'terminal',true,
      'total_rows',v_job.total_rows,'processed_rows',v_job.processed_rows,
      'failed_rows',v_job.failed_rows,'snapshot_id',v_snapshot
    );
  END IF;

  UPDATE public.import_jobs
     SET status='failed',
         total_rows=v_total,
         processed_rows=v_total,
         success_rows=greatest(v_total-v_failed,0),
         failed_rows=v_failed,
         error_summary=coalesce(v_job.error_summary,'{}'::jsonb)
           || v_safe_error_summary
           || pg_catalog.jsonb_build_object('resumable',true,'no_raw_file_retained',true)
   WHERE id=v_job.id AND organization_id=v_org;

  RETURN pg_catalog.jsonb_build_object(
    'job_id',v_job.id,'status','failed','changed',true,'terminal',false,
    'total_rows',v_total,'processed_rows',v_total,'failed_rows',v_failed,'snapshot_id',NULL
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fail_import_job_safely(uuid,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fail_import_job_safely(uuid,jsonb) TO authenticated;
COMMENT ON FUNCTION public.fail_import_job_safely(uuid,jsonb) IS
  'Atomically records bounded diagnostic code/message and reconciles staging counts. Client failure payloads cannot overwrite server-owned source identity, profile, processing fingerprint, period, or full-dataset metadata.';

-- SOURCE: 20261028100000_storefront_product_search_identifiers.sql
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS sku text,
  ADD COLUMN IF NOT EXISTS name_en text;
CREATE OR REPLACE FUNCTION public.normalize_product_search_identifiers()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  NEW.sku := NULLIF(pg_catalog.btrim(NEW.sku), '');
  NEW.name_en := NULLIF(pg_catalog.btrim(NEW.name_en), '');
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.normalize_product_search_identifiers() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS products_normalize_search_identifiers ON public.products;
CREATE TRIGGER products_normalize_search_identifiers
  BEFORE INSERT OR UPDATE OF sku, name_en ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.normalize_product_search_identifiers();
DO $constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid = 'public.products'::regclass
      AND conname = 'products_sku_length_check'
  ) THEN
    ALTER TABLE public.products
      ADD CONSTRAINT products_sku_length_check
      CHECK (sku IS NULL OR pg_catalog.char_length(sku) BETWEEN 1 AND 80);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid = 'public.products'::regclass
      AND conname = 'products_name_en_length_check'
  ) THEN
    ALTER TABLE public.products
      ADD CONSTRAINT products_name_en_length_check
      CHECK (name_en IS NULL OR pg_catalog.char_length(name_en) BETWEEN 1 AND 240);
  END IF;
END
$constraints$;
CREATE UNIQUE INDEX IF NOT EXISTS products_organization_sku_unique
  ON public.products (organization_id, pg_catalog.lower(pg_catalog.btrim(sku)))
  WHERE sku IS NOT NULL;
GRANT SELECT (sku, name_en) ON TABLE public.products TO anon, authenticated;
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
      p.id, p.organization_id, p.category_id, p.name, p.name_en, p.item_code, p.sku,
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
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.sku,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.barcode,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR NOT EXISTS (
          SELECT 1
          FROM pg_catalog.regexp_split_to_table(v_search, '[[:space:]]+') AS q(token)
          WHERE q.token <> ''
            AND NOT (
              EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(p.name),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.name_en,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.description,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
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
          (
            pg_catalog.jsonb_build_object(
            'id', r.id,
            'organization_id', r.organization_id,
            'category_id', r.category_id,
            'name', r.name,
            'name_en', r.name_en,
            'item_code', r.item_code,
            'sku', r.sku,
            'barcode', r.barcode,
            'brand_id', NULL,
            'unit', r.unit,
            'description', r.description,
            'image_url', r.image_url,
            'is_active', true,
            'is_featured', false,
            'sort_order', 0,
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
            ) || CASE WHEN v_is_staff
                 THEN pg_catalog.jsonb_build_object('base_price', prices.unit_price)
                 ELSE '{}'::jsonb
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
REVOKE ALL ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) IS
  'Tenant-scoped catalog search and pagination over item code, SKU, barcode, Arabic and English names, and description. Returns one caller-authorized display price only; never exposes tier-price columns.';

-- SOURCE: 20261028140000_product_order_quantity_policy.sql
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS min_order_quantity integer NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS order_quantity_multiple integer NOT NULL DEFAULT 1;
DO $constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid = 'public.products'::regclass
      AND conname = 'products_min_order_quantity_check'
  ) THEN
    ALTER TABLE public.products
      ADD CONSTRAINT products_min_order_quantity_check
      CHECK (min_order_quantity BETWEEN 1 AND 10000);
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid = 'public.products'::regclass
      AND conname = 'products_order_quantity_multiple_check'
  ) THEN
    ALTER TABLE public.products
      ADD CONSTRAINT products_order_quantity_multiple_check
      CHECK (order_quantity_multiple BETWEEN 1 AND 10000);
  END IF;
END
$constraints$;
GRANT SELECT (min_order_quantity, order_quantity_multiple)
  ON TABLE public.products TO anon, authenticated;
CREATE OR REPLACE FUNCTION public.assert_product_order_quantity(
  p_product_id uuid,
  p_organization_id uuid,
  p_quantity numeric
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_min_order_quantity integer;
  v_order_quantity_multiple integer;
BEGIN
  IF p_quantity IS NULL OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity <> pg_catalog.trunc(p_quantity)
     OR p_quantity < 1 OR p_quantity > 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الكمية يجب أن تكون عددًا صحيحًا بين 1 و10000';
  END IF;

  SELECT p.min_order_quantity, p.order_quantity_multiple
    INTO v_min_order_quantity, v_order_quantity_multiple
    FROM public.products AS p
   WHERE p.id = p_product_id
     AND p.organization_id = p_organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا توجد سياسة كمية موثوقة لهذا الصنف ضمن المؤسسة الحالية';
  END IF;

  IF p_quantity < v_min_order_quantity
     OR pg_catalog.mod(p_quantity - v_min_order_quantity, v_order_quantity_multiple) <> 0 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE = 'الكمية لا تطابق الحد الأدنى أو مضاعف الطلب للصنف',
      DETAIL = pg_catalog.format('min_order_quantity=%s; order_quantity_multiple=%s', v_min_order_quantity, v_order_quantity_multiple);
  END IF;
END
$function$;
REVOKE ALL ON FUNCTION public.assert_product_order_quantity(uuid,uuid,numeric) FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.guard_product_order_quantity()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid;
BEGIN
  IF NEW.product_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT o.organization_id
    INTO v_organization_id
    FROM public.orders AS o
   WHERE o.id = NEW.order_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='23503', MESSAGE='order quantity policy requires a valid order';
  END IF;

  PERFORM public.assert_product_order_quantity(NEW.product_id, v_organization_id, NEW.quantity);
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.guard_product_order_quantity() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS order_items_product_quantity_policy ON public.order_items;
CREATE TRIGGER order_items_product_quantity_policy
  BEFORE INSERT OR UPDATE OF order_id, product_id, quantity
  ON public.order_items
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_product_order_quantity();
CREATE OR REPLACE FUNCTION public.preview_order_pricing(_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_tier text := 'retail';
  v_customer_status text := 'pending';
  v_currency text := 'YER';
  v_line jsonb;
  v_aggregated record;
  v_product public.products%ROWTYPE;
  v_product_id uuid;
  v_quantity numeric(15,3);
  v_unit_price numeric(15,2);
  v_line_total numeric(15,2);
  v_discount_per_unit numeric(15,2) := 0;
  v_promotion record;
  v_total numeric(15,2):=0;
  v_items jsonb:='[]'::jsonb;
  v_count integer:=0;
BEGIN
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  IF _items IS NULL OR pg_catalog.jsonb_typeof(_items)<>'array' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='items must be an array';
  END IF;
  IF pg_catalog.jsonb_array_length(_items)<1 OR pg_catalog.jsonb_array_length(_items)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='cart must contain between 1 and 100 items';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active organization context required';
  END IF;

  SELECT c.tier,c.status INTO v_tier,v_customer_status
    FROM public.customers c
   WHERE c.profile_id=v_profile AND c.organization_id=v_org
   ORDER BY c.created_at LIMIT 1;
  IF NOT FOUND THEN
    v_tier:='retail';
    v_customer_status:='pending';
  END IF;
  v_tier:=coalesce(nullif(v_tier,''),'retail');
  IF v_customer_status<>'approved' THEN v_tier:='retail'; END IF;
  SELECT o.currency INTO v_currency FROM public.organizations o WHERE o.id=v_org;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(_items) LOOP
    BEGIN
      v_product_id:=(v_line->>'product_id')::uuid;
      v_quantity:=(v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid product id or quantity';
    END;
    IF v_product_id IS NULL OR v_quantity IS NULL OR v_quantity<>pg_catalog.trunc(v_quantity)
       OR v_quantity<1 OR v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quantity must be a positive integer not exceeding 10000';
    END IF;
  END LOOP;

  FOR v_aggregated IN
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
     ORDER BY (entry.value->>'product_id')::uuid
  LOOP
    v_product_id:=v_aggregated.product_id;
    v_quantity:=v_aggregated.quantity;
    IF v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='aggregate quantity exceeds 10000 for one product';
    END IF;
    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active'
     FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product is unavailable in this organization'; END IF;

    PERFORM public.assert_product_order_quantity(v_product.id, v_org, v_quantity);
    v_unit_price:=public.customer_product_unit_price(v_product.id,v_org,v_tier,v_quantity);
    SELECT * INTO v_promotion
      FROM public.resolve_active_promotion_price(v_product.id,v_org,v_unit_price);
    v_discount_per_unit:=v_promotion.discount_per_unit;
    v_line_total:=pg_catalog.round((v_unit_price-v_discount_per_unit)*v_quantity,2);
    v_total:=v_total+v_line_total;
    v_count:=v_count+1;
    v_items:=v_items||pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'product_id',v_product.id,
      'name',v_product.name,
      'item_code',v_product.item_code,
      'unit',v_product.unit,
      'quantity',v_quantity,
      'unit_price',pg_catalog.round(v_unit_price-v_discount_per_unit,2),
      'original_unit_price',v_unit_price,
      'discount_per_unit',v_discount_per_unit,
      'discount_amount',pg_catalog.round(v_discount_per_unit*v_quantity,2),
      'promotion_title',v_promotion.promotion_title,
      'line_total',v_line_total
    ));
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'items',v_items,
    'total_amount',v_total,
    'currency',coalesce(v_currency,'YER'),
    'customer_tier',v_tier,
    'price_basis','server'
  );
END;
$$;
REVOKE ALL ON FUNCTION public.preview_order_pricing(jsonb) FROM PUBLIC, anon, authenticated;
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
      p.id, p.organization_id, p.category_id, p.name, p.name_en, p.item_code, p.sku,
      p.barcode, p.description, p.unit, p.image_url, p.status, p.created_at,
      p.min_order_quantity, p.order_quantity_multiple,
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
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.sku,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.barcode,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR NOT EXISTS (
          SELECT 1
          FROM pg_catalog.regexp_split_to_table(v_search, '[[:space:]]+') AS q(token)
          WHERE q.token <> ''
            AND NOT (
              EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(p.name),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.name_en,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.description,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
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
          (
            pg_catalog.jsonb_build_object(
            'id', r.id,
            'organization_id', r.organization_id,
            'category_id', r.category_id,
            'name', r.name,
            'name_en', r.name_en,
            'item_code', r.item_code,
            'sku', r.sku,
            'barcode', r.barcode,
            'brand_id', NULL,
            'unit', r.unit,
            'description', r.description,
            'image_url', r.image_url,
            'is_active', true,
            'is_featured', false,
            'sort_order', 0,
            'stock_quantity', coalesce(r.inventory_quantity_on_hand,0),
            'reserved_quantity', 0,
            'min_stock_level', 0,
            'min_order_quantity', r.min_order_quantity,
            'order_quantity_multiple', r.order_quantity_multiple,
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
            ) || CASE WHEN v_is_staff
                 THEN pg_catalog.jsonb_build_object('base_price', prices.unit_price)
                 ELSE '{}'::jsonb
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
REVOKE ALL ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) IS
  'Tenant-scoped catalog search and pagination over item code, SKU, barcode, Arabic and English names, and description. Returns one caller-authorized display price only; never exposes tier-price columns.';

-- SOURCE: 20261028150000_storefront_catalog_privacy_projection.sql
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
      p.id, p.organization_id, p.category_id, p.name, p.name_en, p.item_code, p.sku,
      p.barcode, p.description, p.unit, p.image_url, p.status, p.created_at,
      p.min_order_quantity, p.order_quantity_multiple,
      coalesce(inv.quantity_available, 0)::numeric AS quantity_available
    FROM public.products p
    LEFT JOIN LATERAL (
      SELECT ib.quantity_available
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
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.sku,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.barcode,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR NOT EXISTS (
          SELECT 1
          FROM pg_catalog.regexp_split_to_table(v_search, '[[:space:]]+') AS q(token)
          WHERE q.token <> ''
            AND NOT (
              EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(p.name),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.name_en,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.description,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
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
          (
            pg_catalog.jsonb_build_object(
            'id', r.id,
            'category_id', r.category_id,
            'name', r.name,
            'name_en', r.name_en,
            'item_code', r.item_code,
            'sku', r.sku,
            'barcode', r.barcode,
            'brand_id', NULL,
            'unit', r.unit,
            'description', r.description,
            'image_url', r.image_url,
            'is_active', true,
            'is_featured', false,
            'sort_order', 0,
            'reserved_quantity', 0,
            'min_stock_level', 0,
            'min_order_quantity', r.min_order_quantity,
            'order_quantity_multiple', r.order_quantity_multiple,
            'status', r.status,
            'created_at', r.created_at,
            'display_price', prices.unit_price,
            'inventory', pg_catalog.jsonb_build_object(
              'product_id', r.id,
              'quantity_available', r.quantity_available
            )
            ) || CASE WHEN v_is_staff
                 THEN pg_catalog.jsonb_build_object('base_price', prices.unit_price)
                 ELSE '{}'::jsonb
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
REVOKE ALL ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) IS
  'Tenant-scoped catalog search and pagination over item code, SKU, barcode, Arabic and English names, and description. Returns one caller-authorized display price only; never exposes tier-price columns.';

-- SOURCE: 20261028183000_storefront_featured_projection.sql
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS is_featured boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS sort_order integer NOT NULL DEFAULT 0;
CREATE INDEX IF NOT EXISTS products_storefront_featured_order_idx
  ON public.products (organization_id, is_featured DESC, sort_order ASC, name ASC, id ASC)
  WHERE status = 'active';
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
      p.id, p.organization_id, p.category_id, p.name, p.name_en, p.item_code, p.sku,
      p.barcode, p.description, p.unit, p.image_url, p.status, p.created_at,
      p.min_order_quantity, p.order_quantity_multiple, p.is_featured, p.sort_order,
      coalesce(inv.quantity_available, 0)::numeric AS quantity_available
    FROM public.products p
    LEFT JOIN LATERAL (
      SELECT ib.quantity_available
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
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.sku,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.barcode,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR NOT EXISTS (
          SELECT 1
          FROM pg_catalog.regexp_split_to_table(v_search, '[[:space:]]+') AS q(token)
          WHERE q.token <> ''
            AND NOT (
              EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(p.name),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.name_en,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(coalesce(p.description,'')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
            )
        )
      )
  ),
  page_rows AS MATERIALIZED (
    SELECT *
    FROM matched
    ORDER BY is_featured DESC, sort_order ASC, name, id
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
          (
            pg_catalog.jsonb_build_object(
            'id', r.id,
            'category_id', r.category_id,
            'name', r.name,
            'name_en', r.name_en,
            'item_code', r.item_code,
            'sku', r.sku,
            'barcode', r.barcode,
            'unit', r.unit,
            'description', r.description,
            'image_url', r.image_url,
            'is_active', true,
            'is_featured', r.is_featured,
            'sort_order', r.sort_order,
            'reserved_quantity', 0,
            'min_stock_level', 0,
            'min_order_quantity', r.min_order_quantity,
            'order_quantity_multiple', r.order_quantity_multiple,
            'status', r.status,
            'created_at', r.created_at,
            'display_price', prices.unit_price,
            'inventory', pg_catalog.jsonb_build_object(
              'product_id', r.id,
              'quantity_available', r.quantity_available
            )
            ) || CASE WHEN v_is_staff
                 THEN pg_catalog.jsonb_build_object('base_price', prices.unit_price)
                 ELSE '{}'::jsonb
               END
          )
          ORDER BY r.is_featured DESC, r.sort_order ASC, r.name, r.id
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
REVOKE ALL ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean) IS
  'Tenant-scoped catalog search and pagination over item code, SKU, barcode, Arabic and English names, and description. Returns one caller-authorized display price only; never exposes tier-price columns.';

-- SOURCE: 20261029152500_product_required_fields_guard.sql
CREATE OR REPLACE FUNCTION public.enforce_product_required_fields()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  IF NEW.name IS NULL OR pg_catalog.regexp_replace(NEW.name, '[[:space:]]', '', 'g') = '' THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'product name is required';
  END IF;

  IF NEW.item_code IS NULL OR pg_catalog.regexp_replace(NEW.item_code, '[[:space:]]', '', 'g') = '' THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'product code is required';
  END IF;

  -- Keep persisted identifiers canonical after rejecting whitespace-only input.
  NEW.name := pg_catalog.regexp_replace(NEW.name, '^[[:space:]]+|[[:space:]]+$', '', 'g');
  NEW.item_code := pg_catalog.regexp_replace(NEW.item_code, '^[[:space:]]+|[[:space:]]+$', '', 'g');
  RETURN NEW;
END
$function$;
DROP TRIGGER IF EXISTS products_required_fields_guard ON public.products;
CREATE TRIGGER products_required_fields_guard
BEFORE INSERT OR UPDATE OF name, item_code ON public.products
FOR EACH ROW
EXECUTE FUNCTION public.enforce_product_required_fields();

-- SOURCE: 20261029153500_admin_product_metadata_atomic_save.sql
CREATE OR REPLACE FUNCTION public.save_admin_product_with_metadata(
  p_product_id uuid,
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_allowed_fields text[] := ARRAY[
    'name', 'item_code', 'barcode', 'unit', 'description', 'category_id',
    'base_price', 'price_wholesale_of_wholesale', 'price_wholesale', 'price_retail',
    'status', 'expected_base_price', 'expected_price_wholesale_of_wholesale',
    'expected_price_wholesale', 'expected_price_retail',
    'name_en', 'sku', 'is_featured', 'sort_order',
    'min_order_quantity', 'order_quantity_multiple'
  ]::text[];
  v_metadata_fields text[] := ARRAY[
    'name_en', 'sku', 'is_featured', 'sort_order',
    'min_order_quantity', 'order_quantity_multiple'
  ]::text[];
  v_unsupported_fields text;
  v_name_en text;
  v_sku text;
  v_is_featured boolean;
  v_sort_order_numeric numeric;
  v_min_order_quantity_numeric numeric;
  v_order_quantity_multiple_numeric numeric;
  v_sort_order integer;
  v_min_order_quantity integer;
  v_order_quantity_multiple integer;
  v_before jsonb;
  v_after jsonb;
  v_core_payload jsonb;
  v_core_result jsonb;
  v_metadata_changed boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN ('admin', 'manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id = auth.uid()
         AND p.organization_id = o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  IF p_product_id IS NULL
     OR p_payload IS NULL
     OR pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product id and payload object are required';
  END IF;

  SELECT pg_catalog.string_agg(k.key_name, ', ' ORDER BY k.key_name)
    INTO v_unsupported_fields
  FROM pg_catalog.jsonb_object_keys(p_payload) AS k(key_name)
  WHERE NOT (k.key_name = ANY (v_allowed_fields));

  IF v_unsupported_fields IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product save payload contains unsupported fields',
      DETAIL = 'unsupported fields: ' || v_unsupported_fields;
  END IF;

  IF NOT (
       p_payload ? 'name_en'
       AND p_payload ? 'sku'
       AND p_payload ? 'is_featured'
       AND p_payload ? 'sort_order'
       AND p_payload ? 'min_order_quantity'
       AND p_payload ? 'order_quantity_multiple'
     )
     OR (
       pg_catalog.jsonb_typeof(p_payload->'name_en') IS DISTINCT FROM 'string'
       AND pg_catalog.jsonb_typeof(p_payload->'name_en') IS DISTINCT FROM 'null'
     )
     OR (
       pg_catalog.jsonb_typeof(p_payload->'sku') IS DISTINCT FROM 'string'
       AND pg_catalog.jsonb_typeof(p_payload->'sku') IS DISTINCT FROM 'null'
     )
     OR pg_catalog.jsonb_typeof(p_payload->'is_featured') IS DISTINCT FROM 'boolean'
     OR pg_catalog.jsonb_typeof(p_payload->'sort_order') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'min_order_quantity') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'order_quantity_multiple') IS DISTINCT FROM 'number' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product metadata fields are invalid';
  END IF;

  v_name_en := NULLIF(pg_catalog.regexp_replace(p_payload->>'name_en', '^[[:space:]]+|[[:space:]]+$', '', 'g'), '');
  v_sku := NULLIF(pg_catalog.regexp_replace(p_payload->>'sku', '^[[:space:]]+|[[:space:]]+$', '', 'g'), '');
  v_is_featured := (p_payload->>'is_featured')::boolean;

  IF (v_name_en IS NOT NULL AND pg_catalog.length(v_name_en) > 240)
     OR (v_sku IS NOT NULL AND pg_catalog.length(v_sku) > 80) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product metadata field length is invalid';
  END IF;

  BEGIN
    v_sort_order_numeric := (p_payload->>'sort_order')::numeric;
    v_min_order_quantity_numeric := (p_payload->>'min_order_quantity')::numeric;
    v_order_quantity_multiple_numeric := (p_payload->>'order_quantity_multiple')::numeric;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product metadata numeric fields are invalid';
  END;

  IF v_sort_order_numeric IS NULL
     OR v_sort_order_numeric <> pg_catalog.trunc(v_sort_order_numeric)
     OR v_sort_order_numeric < 0 OR v_sort_order_numeric > 1000000000
     OR v_min_order_quantity_numeric IS NULL
     OR v_min_order_quantity_numeric <> pg_catalog.trunc(v_min_order_quantity_numeric)
     OR v_min_order_quantity_numeric < 1 OR v_min_order_quantity_numeric > 10000
     OR v_order_quantity_multiple_numeric IS NULL
     OR v_order_quantity_multiple_numeric <> pg_catalog.trunc(v_order_quantity_multiple_numeric)
     OR v_order_quantity_multiple_numeric < 1 OR v_order_quantity_multiple_numeric > 10000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product metadata numeric fields are outside the supported range';
  END IF;

  v_sort_order := v_sort_order_numeric::integer;
  v_min_order_quantity := v_min_order_quantity_numeric::integer;
  v_order_quantity_multiple := v_order_quantity_multiple_numeric::integer;

  SELECT pg_catalog.jsonb_build_object(
      'name_en', p.name_en,
      'sku', p.sku,
      'is_featured', p.is_featured,
      'sort_order', p.sort_order,
      'min_order_quantity', p.min_order_quantity,
      'order_quantity_multiple', p.order_quantity_multiple
    )
    INTO v_before
  FROM public.products AS p
  WHERE p.id = p_product_id AND p.organization_id = o
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'product not found in organization';
  END IF;

  -- Reuse the canonical product/price command so expected price values, active
  -- category validation, tenant role checks and core before/after audit stay authoritative.
  v_core_payload := p_payload - v_metadata_fields;
  v_core_result := public.save_admin_catalog_product(p_product_id, v_core_payload);

  UPDATE public.products
     SET name_en = v_name_en,
         sku = v_sku,
         is_featured = v_is_featured,
         sort_order = v_sort_order,
         min_order_quantity = v_min_order_quantity,
         order_quantity_multiple = v_order_quantity_multiple
   WHERE id = p_product_id AND organization_id = o
  RETURNING pg_catalog.jsonb_build_object(
      'name_en', name_en,
      'sku', sku,
      'is_featured', is_featured,
      'sort_order', sort_order,
      'min_order_quantity', min_order_quantity,
      'order_quantity_multiple', order_quantity_multiple
    ) INTO v_after;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'product not found in organization';
  END IF;

  v_metadata_changed := v_before IS DISTINCT FROM v_after;
  IF v_metadata_changed THEN
    INSERT INTO public.audit_logs(
      organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
    ) VALUES (
      o, v_actor, 'catalog.product_metadata_updated', 'product', p_product_id,
      v_before, v_after
    );
  END IF;

  RETURN coalesce(v_core_result, '{}'::jsonb)
    || pg_catalog.jsonb_build_object('metadata_updated', v_metadata_changed);
END
$function$;
REVOKE ALL ON FUNCTION public.save_admin_product_with_metadata(uuid,jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.save_admin_product_with_metadata(uuid,jsonb)
  TO authenticated;

-- SOURCE: 20261029170000_store_product_activity_report.sql
CREATE OR REPLACE FUNCTION public.get_store_product_activity_report()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT COALESCE(public.can_manage_finance(), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'لا تملك صلاحية قراءة تقرير حركة الأصناف للمؤسسة الحالية.';
  END IF;

  WITH product_activity AS (
    SELECT
      i.product_id,
      max(o.created_at) AS last_sold_at,
      COALESCE(sum(i.quantity) FILTER (
        WHERE o.created_at >= (CURRENT_DATE - 29)::timestamp
          AND o.created_at < (CURRENT_DATE + 1)::timestamp
      ), 0)::numeric AS sold_quantity_last_30_days,
      COALESCE(sum(i.quantity) FILTER (
        WHERE o.created_at >= (CURRENT_DATE - 89)::timestamp
          AND o.created_at < (CURRENT_DATE + 1)::timestamp
      ), 0)::numeric AS sold_quantity_last_90_days
    FROM public.orders o
    JOIN public.order_items i ON i.order_id = o.id
    WHERE o.organization_id = v_org
      AND i.product_id IS NOT NULL
      AND o.created_at < (CURRENT_DATE + 1)::timestamp
      AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
    GROUP BY i.product_id
  ),
  stock_by_product AS (
    SELECT ib.product_id, sum(ib.quantity_available)::numeric AS available_quantity
      FROM public.inventory_balances ib
      JOIN public.warehouses w ON w.id = ib.warehouse_id
     WHERE w.organization_id = v_org
       AND w.is_active
     GROUP BY ib.product_id
  ),
  product_rows AS (
    SELECT
      p.id AS product_id,
      COALESCE(NULLIF(pg_catalog.btrim(p.item_code), ''), '') AS item_code,
      COALESCE(NULLIF(pg_catalog.btrim(p.name), ''), 'صنف غير مسمى') AS product_name,
      COALESCE(p.unit, '') AS unit,
      COALESCE(p.status, 'unknown') AS catalog_status,
      COALESCE(a.sold_quantity_last_30_days, 0)::numeric AS sold_quantity_last_30_days,
      COALESCE(a.sold_quantity_last_90_days, 0)::numeric AS sold_quantity_last_90_days,
      a.last_sold_at,
      CASE WHEN a.last_sold_at IS NULL THEN NULL
           ELSE (CURRENT_DATE - a.last_sold_at::date)::integer
      END AS days_since_last_sale,
      s.available_quantity,
      CASE
        WHEN a.last_sold_at IS NULL THEN 'never_sold'
        WHEN a.last_sold_at >= (CURRENT_DATE - 29)::timestamp THEN 'active_last_30_days'
        WHEN a.last_sold_at >= (CURRENT_DATE - 89)::timestamp THEN 'slow_moving_90_days'
        ELSE 'stagnant_over_90_days'
      END AS activity_status,
      CASE
        WHEN a.last_sold_at IS NOT NULL AND a.last_sold_at < (CURRENT_DATE - 89)::timestamp THEN 0
        WHEN a.last_sold_at IS NULL THEN 1
        WHEN a.last_sold_at < (CURRENT_DATE - 29)::timestamp THEN 2
        ELSE 3
      END AS activity_priority
    FROM public.products p
    LEFT JOIN product_activity a ON a.product_id = p.id
    LEFT JOIN stock_by_product s ON s.product_id = p.id
    WHERE p.organization_id = v_org
  )
  SELECT pg_catalog.jsonb_build_object(
    'generated_at', pg_catalog.statement_timestamp(),
    'recent_days', 30,
    'slow_days', 90,
    'total_products', count(*)::bigint,
    'returned_products', LEAST(count(*), 5000)::integer,
    'truncated', count(*) > 5000,
    'summary', pg_catalog.jsonb_build_object(
      'active_last_30_days', count(*) FILTER (WHERE activity_status = 'active_last_30_days'),
      'slow_moving_90_days', count(*) FILTER (WHERE activity_status = 'slow_moving_90_days'),
      'stagnant_over_90_days', count(*) FILTER (WHERE activity_status = 'stagnant_over_90_days'),
      'never_sold', count(*) FILTER (WHERE activity_status = 'never_sold'),
      'stock_unknown_count', count(*) FILTER (WHERE available_quantity IS NULL)
    ),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'product_id', limited.product_id,
          'item_code', limited.item_code,
          'product_name', limited.product_name,
          'unit', limited.unit,
          'catalog_status', limited.catalog_status,
          'activity_status', limited.activity_status,
          'sold_quantity_last_30_days', limited.sold_quantity_last_30_days,
          'sold_quantity_last_90_days', limited.sold_quantity_last_90_days,
          'last_sold_at', limited.last_sold_at,
          'days_since_last_sale', limited.days_since_last_sale,
          'available_quantity', limited.available_quantity
        ) ORDER BY limited.activity_priority, limited.available_quantity DESC NULLS LAST,
          limited.product_name, limited.item_code
      )
      FROM (
        SELECT * FROM product_rows
        ORDER BY activity_priority, available_quantity DESC NULLS LAST, product_name, item_code
        LIMIT 5000
      ) AS limited
    ), '[]'::jsonb)
  )
    INTO v_result
    FROM product_rows;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_store_product_activity_report() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_store_product_activity_report() TO authenticated;
COMMENT ON FUNCTION public.get_store_product_activity_report() IS
  'Tenant-scoped product activity analytics for admin/manager reports; product_id-linked order history, active-warehouse availability, no costs/margins, 5000-row cap explicitly returned.';
DO $block$
BEGIN
  IF has_function_privilege('anon', 'public.get_store_product_activity_report()', 'EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute product activity reports';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.get_store_product_activity_report()', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must execute guarded product activity reports';
  END IF;
END;
$block$;

-- SOURCE: 20261029173000_staff_customer_360_finance_role_guard.sql
CREATE OR REPLACE FUNCTION public.get_staff_customer_360(p_customer_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_customer jsonb;
  v_order_summary jsonb;
  v_finance_by_currency jsonb;
  v_recent_orders jsonb;
  v_recent_order_items jsonb;
  v_recent_invoices jsonb;
  v_recent_payments jsonb;
  v_top_products jsonb;
  v_recommendations jsonb := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT COALESCE(public.can_manage_finance(), false) OR NOT EXISTS (
    SELECT 1
      FROM public.profiles p
     WHERE p.id = v_actor
       AND p.auth_user_id = auth.uid()
       AND p.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'صلاحية موظف مخول ماليًا مطلوبة لفتح ملف العميل 360.';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'المؤسسة النشطة غير متاحة لملف العميل.';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id', c.id,
    'customer_code', c.customer_code,
    'business_name', c.business_name,
    'contact_name', c.contact_name,
    'phone', c.phone,
    'email', c.email,
    'tier', c.tier,
    'status', c.status,
    'current_balance', c.current_balance,
    'credit_limit', c.credit_limit
  )
    INTO v_customer
    FROM public.customers c
   WHERE c.id = p_customer_id
     AND c.organization_id = v_org;

  IF v_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'العميل غير موجود ضمن المؤسسة الحالية.';
  END IF;

  -- Full-history order metrics; if any eligible order amount is NULL, totals are unavailable,
  -- not silently reduced or reported as zero.
  SELECT pg_catalog.jsonb_build_object(
    'order_count', pg_catalog.count(*)::integer,
    'pending_order_count', pg_catalog.count(*) FILTER (
      WHERE o.status IN ('new','received','reviewing','pending','processing','confirmed','approved','preparing','prepared','dispatched')
    )::integer,
    'fulfilled_order_count', pg_catalog.count(*) FILTER (WHERE o.status IN ('delivered','completed'))::integer,
    'cancelled_order_count', pg_catalog.count(*) FILTER (WHERE o.status IN ('cancelled','canceled','rejected'))::integer,
    'non_cancelled_order_value', CASE
      WHEN pg_catalog.count(*) FILTER (
        WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void') AND o.total_amount IS NULL
      ) > 0 THEN NULL
      ELSE COALESCE(pg_catalog.sum(o.total_amount) FILTER (
        WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void')
      ), 0)::numeric
    END,
    'average_order_value', CASE
      WHEN pg_catalog.count(*) FILTER (
        WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void') AND o.total_amount IS NULL
      ) > 0 THEN NULL
      ELSE pg_catalog.avg(o.total_amount) FILTER (
        WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void')
      )::numeric
    END,
    'invalid_order_amount_count', pg_catalog.count(*) FILTER (
      WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void') AND o.total_amount IS NULL
    )::integer,
    'last_order_at', pg_catalog.max(o.created_at),
    'days_since_last_order', CASE
      WHEN pg_catalog.max(o.created_at) IS NULL THEN NULL
      ELSE GREATEST(pg_catalog.floor(EXTRACT(epoch FROM (v_now - pg_catalog.max(o.created_at))) / 86400)::integer, 0)
    END,
    'average_days_between_orders', (
      SELECT pg_catalog.round(pg_catalog.avg(EXTRACT(epoch FROM (ordered.created_at - ordered.previous_at)) / 86400)::numeric, 1)
        FROM (
          SELECT o2.created_at,
                 pg_catalog.lag(o2.created_at) OVER (ORDER BY o2.created_at, o2.id) AS previous_at
            FROM public.orders o2
           WHERE o2.organization_id = v_org
             AND o2.customer_id = p_customer_id
             AND COALESCE(o2.status,'') NOT IN ('cancelled','canceled','rejected','void')
        ) ordered
       WHERE ordered.previous_at IS NOT NULL
    ),
    'status_distribution', (
      SELECT COALESCE(pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object('status', status_rows.status, 'count', status_rows.status_count)
        ORDER BY status_rows.status_count DESC, status_rows.status
      ), '[]'::jsonb)
      FROM (
        SELECT o3.status, pg_catalog.count(*)::integer AS status_count
          FROM public.orders o3
         WHERE o3.organization_id = v_org AND o3.customer_id = p_customer_id
         GROUP BY o3.status
      ) status_rows
    )
  )
    INTO v_order_summary
    FROM public.orders o
   WHERE o.organization_id = v_org
     AND o.customer_id = p_customer_id;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', recent.id,
    'order_number', recent.order_number,
    'status', recent.status,
    'total_amount', recent.total_amount,
    'total_items', recent.total_items,
    'created_at', recent.created_at
  ) ORDER BY recent.created_at DESC, recent.id), '[]'::jsonb)
    INTO v_recent_orders
    FROM (
      SELECT o.id, o.order_number, o.status, o.total_amount, o.total_items, o.created_at
        FROM public.orders o
       WHERE o.organization_id = v_org AND o.customer_id = p_customer_id
       ORDER BY o.created_at DESC, o.id
       LIMIT 20
    ) recent;

  -- The 100 newest order lines are details only; aggregate amounts below always use the full ledger.
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'order_id', recent_lines.order_id,
    'order_number', recent_lines.order_number,
    'item_code', recent_lines.item_code,
    'product_name', recent_lines.product_name,
    'quantity', recent_lines.quantity,
    'line_total', recent_lines.line_total,
    'created_at', recent_lines.created_at
  ) ORDER BY recent_lines.created_at DESC, recent_lines.order_id, recent_lines.item_code), '[]'::jsonb)
    INTO v_recent_order_items
    FROM (
      SELECT o.id AS order_id, o.order_number, o.created_at,
             COALESCE(NULLIF(pg_catalog.btrim(oi.item_code),''),'') AS item_code,
             COALESCE(NULLIF(pg_catalog.btrim(oi.product_name_snapshot),''),NULLIF(pg_catalog.btrim(oi.item_code),''),'صنف غير محدد') AS product_name,
             oi.quantity, oi.line_total
        FROM public.order_items oi
        JOIN public.orders o ON o.id = oi.order_id
       WHERE o.organization_id = v_org
         AND o.customer_id = p_customer_id
       ORDER BY o.created_at DESC, o.id, oi.id
       LIMIT 100
    ) recent_lines;

  -- Full-ledger, currency-separated invoice/payments summary. Recent detail arrays are capped separately.
  WITH payments_by_invoice AS (
    SELECT cp.invoice_id, COALESCE(pg_catalog.sum(cp.amount),0)::numeric AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id = v_org AND cp.customer_id = p_customer_id
     GROUP BY cp.invoice_id
  ),
  balances AS (
    SELECT ci.currency, ci.status, ci.due_at, ci.total_amount,
           COALESCE(pbi.paid_amount,0)::numeric AS paid_amount,
           CASE WHEN ci.status = 'void' THEN 0::numeric
                WHEN ci.total_amount IS NULL THEN NULL
                ELSE GREATEST(ci.total_amount - COALESCE(pbi.paid_amount,0),0)::numeric
           END AS outstanding_amount
      FROM public.customer_invoices ci
      LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id = ci.id
     WHERE ci.organization_id = v_org AND ci.customer_id = p_customer_id
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'currency', summary.currency,
    'invoice_count', summary.invoice_count,
    'invoiced_total', summary.invoiced_total,
    'paid_total', summary.paid_total,
    'outstanding_total', summary.outstanding_total,
    'overdue_invoice_count', summary.overdue_invoice_count,
    'overdue_outstanding', summary.overdue_outstanding,
    'unknown_due_date_invoice_count', summary.unknown_due_date_invoice_count,
    'unknown_due_date_outstanding', summary.unknown_due_date_outstanding,
    'invalid_total_amount_count', summary.invalid_total_amount_count
  ) ORDER BY summary.currency), '[]'::jsonb)
    INTO v_finance_by_currency
    FROM (
      SELECT b.currency,
             pg_catalog.count(*) FILTER (WHERE b.status <> 'void')::integer AS invoice_count,
             CASE WHEN pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.total_amount IS NULL) > 0 THEN NULL
                  ELSE COALESCE(pg_catalog.sum(b.total_amount) FILTER (WHERE b.status <> 'void'),0)::numeric END AS invoiced_total,
             COALESCE(pg_catalog.sum(b.paid_amount) FILTER (WHERE b.status <> 'void'),0)::numeric AS paid_total,
             CASE WHEN pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.outstanding_amount IS NULL) > 0 THEN NULL
                  ELSE COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.status <> 'void'),0)::numeric END AS outstanding_total,
             pg_catalog.count(*) FILTER (
               WHERE b.status NOT IN ('paid','void') AND b.outstanding_amount > 0 AND b.due_at IS NOT NULL
                 AND (b.due_at AT TIME ZONE 'UTC')::date < (v_now AT TIME ZONE 'UTC')::date
             )::integer AS overdue_invoice_count,
             CASE WHEN pg_catalog.count(*) FILTER (
               WHERE b.status NOT IN ('paid','void') AND b.outstanding_amount IS NULL AND b.due_at IS NOT NULL
                 AND (b.due_at AT TIME ZONE 'UTC')::date < (v_now AT TIME ZONE 'UTC')::date
             ) > 0 THEN NULL ELSE COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (
               WHERE b.status NOT IN ('paid','void') AND b.outstanding_amount > 0 AND b.due_at IS NOT NULL
                 AND (b.due_at AT TIME ZONE 'UTC')::date < (v_now AT TIME ZONE 'UTC')::date
             ),0)::numeric END AS overdue_outstanding,
             pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.outstanding_amount > 0 AND b.due_at IS NULL)::integer AS unknown_due_date_invoice_count,
             CASE WHEN pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.outstanding_amount IS NULL AND b.due_at IS NULL) > 0 THEN NULL
                  ELSE COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.status <> 'void' AND b.due_at IS NULL),0)::numeric END AS unknown_due_date_outstanding,
             pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.total_amount IS NULL)::integer AS invalid_total_amount_count
        FROM balances b
       GROUP BY b.currency
    ) summary;

  WITH payments_by_invoice AS (
    SELECT cp.invoice_id, COALESCE(pg_catalog.sum(cp.amount),0)::numeric AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id = v_org AND cp.customer_id = p_customer_id
     GROUP BY cp.invoice_id
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', inv.id,
    'invoice_number', inv.invoice_number,
    'status', inv.status,
    'issued_at', inv.issued_at,
    'due_at', inv.due_at,
    'currency', inv.currency,
    'total_amount', inv.total_amount,
    'paid_amount', inv.paid_amount,
    'outstanding_amount', inv.outstanding_amount
  ) ORDER BY inv.issued_at DESC, inv.id), '[]'::jsonb)
    INTO v_recent_invoices
    FROM (
      SELECT ci.id, ci.invoice_number, ci.status, ci.issued_at, ci.due_at, ci.currency, ci.total_amount,
             COALESCE(pbi.paid_amount,0)::numeric AS paid_amount,
             CASE WHEN ci.status = 'void' THEN 0::numeric
                  WHEN ci.total_amount IS NULL THEN NULL
                  ELSE GREATEST(ci.total_amount - COALESCE(pbi.paid_amount,0),0)::numeric
             END AS outstanding_amount
        FROM public.customer_invoices ci
        LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id = ci.id
       WHERE ci.organization_id = v_org AND ci.customer_id = p_customer_id
       ORDER BY ci.issued_at DESC, ci.id
       LIMIT 20
    ) inv;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', recent.id, 'invoice_id', recent.invoice_id, 'amount', recent.amount,
    'paid_at', recent.paid_at, 'payment_method', recent.payment_method
  ) ORDER BY recent.paid_at DESC, recent.id), '[]'::jsonb)
    INTO v_recent_payments
    FROM (
      SELECT cp.id, cp.invoice_id, cp.amount, cp.paid_at, cp.payment_method
        FROM public.customer_payments cp
       WHERE cp.organization_id = v_org AND cp.customer_id = p_customer_id
       ORDER BY cp.paid_at DESC, cp.id
       LIMIT 20
    ) recent;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'item_code', top_products.item_code,
    'product_name', top_products.product_name,
    'quantity', top_products.quantity,
    'sales', top_products.sales,
    'last_purchased_at', top_products.last_purchased_at
  ) ORDER BY top_products.sales DESC, top_products.quantity DESC, top_products.product_name), '[]'::jsonb)
    INTO v_top_products
    FROM (
      SELECT COALESCE(NULLIF(pg_catalog.btrim(oi.item_code),''),'') AS item_code,
             COALESCE(NULLIF(pg_catalog.btrim(oi.product_name_snapshot),''),NULLIF(pg_catalog.btrim(oi.item_code),''),'صنف غير محدد') AS product_name,
             COALESCE(pg_catalog.sum(oi.quantity),0)::numeric AS quantity,
             CASE WHEN pg_catalog.count(*) FILTER (WHERE oi.line_total IS NULL) > 0 THEN NULL
                  ELSE COALESCE(pg_catalog.sum(oi.line_total),0)::numeric END AS sales,
             pg_catalog.max(o.created_at) AS last_purchased_at
        FROM public.order_items oi
        JOIN public.orders o ON o.id = oi.order_id
       WHERE o.organization_id = v_org
         AND o.customer_id = p_customer_id
         AND COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void')
       GROUP BY COALESCE(NULLIF(pg_catalog.btrim(oi.item_code),''),''),
                COALESCE(NULLIF(pg_catalog.btrim(oi.product_name_snapshot),''),NULLIF(pg_catalog.btrim(oi.item_code),''),'صنف غير محدد')
       ORDER BY COALESCE(pg_catalog.sum(oi.line_total),0) DESC, COALESCE(pg_catalog.sum(oi.quantity),0) DESC
       LIMIT 5
    ) top_products;

  -- These are deterministic prompts driven by ledger facts, not AI-generated claims.
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'type', 'overdue_follow_up',
    'priority', 'high',
    'title', 'متابعة تحصيل فواتير متأخرة',
    'description', 'توجد فواتير متأخرة بحسب تاريخ الاستحقاق والسجل المالي الكامل.',
    'action', 'مراجعة كشف حساب العميل',
    'currency', s.currency,
    'overdue_invoice_count', s.overdue_invoice_count,
    'overdue_outstanding', s.overdue_outstanding
  ) ORDER BY s.overdue_outstanding DESC NULLS LAST), '[]'::jsonb)
    INTO v_recommendations
    FROM pg_catalog.jsonb_to_recordset(v_finance_by_currency) AS s(
      currency text, overdue_invoice_count integer, overdue_outstanding numeric
    )
   WHERE s.overdue_invoice_count > 0
     AND s.overdue_outstanding IS NOT NULL
     AND s.overdue_outstanding > 0;

  IF COALESCE((v_order_summary->>'pending_order_count')::integer, 0) > 0 THEN
    v_recommendations := v_recommendations || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'type', 'pending_orders',
      'priority', 'medium',
      'title', 'مراجعة طلبات العميل المعلقة',
      'description', 'توجد طلبات ضمن حالات المعالجة المسجلة في النظام.',
      'action', 'فتح سجل الطلبات',
      'pending_order_count', (v_order_summary->>'pending_order_count')::integer
    ));
  END IF;

  IF COALESCE((v_order_summary->>'order_count')::integer, 0) > 0
     AND COALESCE((v_order_summary->>'days_since_last_order')::integer, 0) >= 30 THEN
    v_recommendations := v_recommendations || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'type', 'customer_follow_up',
      'priority', 'low',
      'title', 'مراجعة نشاط العميل',
      'description', 'مضت 30 يومًا على الأقل منذ آخر طلب مسجل للعميل.',
      'action', 'التواصل مع العميل ومراجعة احتياجه',
      'days_since_last_order', (v_order_summary->>'days_since_last_order')::integer,
      'last_order_at', v_order_summary->'last_order_at'
    ));
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'generated_at', v_now,
    'customer', v_customer,
    'order_summary', v_order_summary,
    'finance_by_currency', v_finance_by_currency,
    'recent_orders', v_recent_orders,
    'recent_order_items', v_recent_order_items,
    'recent_invoices', v_recent_invoices,
    'recent_payments', v_recent_payments,
    'top_products', v_top_products,
    'recommendations', v_recommendations
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_staff_customer_360(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_staff_customer_360(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_staff_customer_360(uuid) IS
  'Finance-authorized, tenant-scoped customer 360 with full-ledger order/finance aggregates, bounded detail lists, frequently purchased products and deterministic follow-up signals.';
DO $block$
BEGIN
  IF has_function_privilege('anon', 'public.get_staff_customer_360(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute staff customer 360';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.get_staff_customer_360(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated staff customer 360 RPC must be executable';
  END IF;
END;
$block$;

-- SOURCE: 20261029174000_staff_customer_360_finance_role_guard.sql
CREATE OR REPLACE FUNCTION public.get_staff_customer_360(p_customer_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_customer jsonb;
  v_order_summary jsonb;
  v_finance_by_currency jsonb;
  v_recent_orders jsonb;
  v_recent_order_items jsonb;
  v_recent_invoices jsonb;
  v_recent_payments jsonb;
  v_top_products jsonb;
  v_recommendations jsonb := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT COALESCE(public.can_manage_finance(), false) OR NOT EXISTS (
    SELECT 1
      FROM public.profiles p
     WHERE p.id = v_actor
       AND p.auth_user_id = auth.uid()
       AND p.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'صلاحية موظف مخول ماليًا مطلوبة لفتح ملف العميل 360.';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'المؤسسة النشطة غير متاحة لملف العميل.';
  END IF;

  -- Fail closed if a posted credit source cannot be reconciled to this customer's invoice and currency.
  IF EXISTS (
    SELECT 1
      FROM public.customer_return_credit_memos cm
      LEFT JOIN public.customer_invoices ci
        ON ci.id = cm.invoice_id
       AND ci.organization_id = cm.organization_id
       AND ci.customer_id = cm.customer_id
     WHERE cm.organization_id = v_org
       AND cm.customer_id = p_customer_id
       AND cm.status = 'posted'
       AND (
         ci.id IS NULL
         OR cm.currency IS DISTINCT FROM ci.currency
       )
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'posted credit memo source or currency does not reconcile to the customer 360 invoice';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id', c.id,
    'customer_code', c.customer_code,
    'business_name', c.business_name,
    'contact_name', c.contact_name,
    'phone', c.phone,
    'email', c.email,
    'tier', c.tier,
    'status', c.status,
    'current_balance', c.current_balance,
    'credit_limit', c.credit_limit
  )
    INTO v_customer
    FROM public.customers c
   WHERE c.id = p_customer_id
     AND c.organization_id = v_org;

  IF v_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'العميل غير موجود ضمن المؤسسة الحالية.';
  END IF;

  -- Full-history order metrics; if any eligible order amount is NULL, totals are unavailable,
  -- not silently reduced or reported as zero.
  SELECT pg_catalog.jsonb_build_object(
    'order_count', pg_catalog.count(*)::integer,
    'pending_order_count', pg_catalog.count(*) FILTER (
      WHERE o.status IN ('new','received','reviewing','pending','processing','confirmed','approved','preparing','prepared','dispatched')
    )::integer,
    'fulfilled_order_count', pg_catalog.count(*) FILTER (WHERE o.status IN ('delivered','completed'))::integer,
    'cancelled_order_count', pg_catalog.count(*) FILTER (WHERE o.status IN ('cancelled','canceled','rejected'))::integer,
    'non_cancelled_order_value', CASE
      WHEN pg_catalog.count(*) FILTER (
        WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void') AND o.total_amount IS NULL
      ) > 0 THEN NULL
      ELSE COALESCE(pg_catalog.sum(o.total_amount) FILTER (
        WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void')
      ), 0)::numeric
    END,
    'average_order_value', CASE
      WHEN pg_catalog.count(*) FILTER (
        WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void') AND o.total_amount IS NULL
      ) > 0 THEN NULL
      ELSE pg_catalog.avg(o.total_amount) FILTER (
        WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void')
      )::numeric
    END,
    'invalid_order_amount_count', pg_catalog.count(*) FILTER (
      WHERE COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void') AND o.total_amount IS NULL
    )::integer,
    'last_order_at', pg_catalog.max(o.created_at),
    'days_since_last_order', CASE
      WHEN pg_catalog.max(o.created_at) IS NULL THEN NULL
      ELSE GREATEST(pg_catalog.floor(EXTRACT(epoch FROM (v_now - pg_catalog.max(o.created_at))) / 86400)::integer, 0)
    END,
    'average_days_between_orders', (
      SELECT pg_catalog.round(pg_catalog.avg(EXTRACT(epoch FROM (ordered.created_at - ordered.previous_at)) / 86400)::numeric, 1)
        FROM (
          SELECT o2.created_at,
                 pg_catalog.lag(o2.created_at) OVER (ORDER BY o2.created_at, o2.id) AS previous_at
            FROM public.orders o2
           WHERE o2.organization_id = v_org
             AND o2.customer_id = p_customer_id
             AND COALESCE(o2.status,'') NOT IN ('cancelled','canceled','rejected','void')
        ) ordered
       WHERE ordered.previous_at IS NOT NULL
    ),
    'status_distribution', (
      SELECT COALESCE(pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object('status', status_rows.status, 'count', status_rows.status_count)
        ORDER BY status_rows.status_count DESC, status_rows.status
      ), '[]'::jsonb)
      FROM (
        SELECT o3.status, pg_catalog.count(*)::integer AS status_count
          FROM public.orders o3
         WHERE o3.organization_id = v_org AND o3.customer_id = p_customer_id
         GROUP BY o3.status
      ) status_rows
    )
  )
    INTO v_order_summary
    FROM public.orders o
   WHERE o.organization_id = v_org
     AND o.customer_id = p_customer_id;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', recent.id,
    'order_number', recent.order_number,
    'status', recent.status,
    'total_amount', recent.total_amount,
    'total_items', recent.total_items,
    'created_at', recent.created_at
  ) ORDER BY recent.created_at DESC, recent.id), '[]'::jsonb)
    INTO v_recent_orders
    FROM (
      SELECT o.id, o.order_number, o.status, o.total_amount, o.total_items, o.created_at
        FROM public.orders o
       WHERE o.organization_id = v_org AND o.customer_id = p_customer_id
       ORDER BY o.created_at DESC, o.id
       LIMIT 20
    ) recent;

  -- The 100 newest order lines are details only; aggregate amounts below always use the full ledger.
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'order_id', recent_lines.order_id,
    'order_number', recent_lines.order_number,
    'item_code', recent_lines.item_code,
    'product_name', recent_lines.product_name,
    'quantity', recent_lines.quantity,
    'line_total', recent_lines.line_total,
    'created_at', recent_lines.created_at
  ) ORDER BY recent_lines.created_at DESC, recent_lines.order_id, recent_lines.item_code), '[]'::jsonb)
    INTO v_recent_order_items
    FROM (
      SELECT o.id AS order_id, o.order_number, o.created_at,
             COALESCE(NULLIF(pg_catalog.btrim(oi.item_code),''),'') AS item_code,
             COALESCE(NULLIF(pg_catalog.btrim(oi.product_name_snapshot),''),NULLIF(pg_catalog.btrim(oi.item_code),''),'صنف غير محدد') AS product_name,
             oi.quantity, oi.line_total
        FROM public.order_items oi
        JOIN public.orders o ON o.id = oi.order_id
       WHERE o.organization_id = v_org
         AND o.customer_id = p_customer_id
       ORDER BY o.created_at DESC, o.id, oi.id
       LIMIT 100
    ) recent_lines;

  -- Full-ledger invoice, payment and posted credit-memo balances by currency.
  -- Draft/reversed memos do not reduce receivables; unknown invoice totals remain NULL.
  WITH payments_by_invoice AS (
    SELECT cp.invoice_id, COALESCE(pg_catalog.sum(cp.amount),0)::numeric AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id = v_org AND cp.customer_id = p_customer_id
     GROUP BY cp.invoice_id
  ),
  credits_by_invoice AS (
    SELECT cm.invoice_id, COALESCE(pg_catalog.sum(cm.total_amount),0)::numeric AS credited_amount
      FROM public.customer_return_credit_memos cm
      JOIN public.customer_invoices ci
        ON ci.id = cm.invoice_id
       AND ci.organization_id = cm.organization_id
       AND ci.customer_id = cm.customer_id
     WHERE cm.organization_id = v_org
       AND cm.customer_id = p_customer_id
       AND cm.status = 'posted'
       AND cm.currency = ci.currency
     GROUP BY cm.invoice_id
  ),
  balances AS (
    SELECT ci.id AS invoice_id, ci.currency, ci.status, ci.due_at, ci.total_amount,
           COALESCE(pbi.paid_amount,0)::numeric AS paid_amount,
           COALESCE(cbi.credited_amount,0)::numeric AS credited_amount,
           CASE WHEN ci.status = 'void' THEN 0::numeric
                WHEN ci.total_amount IS NULL THEN NULL
                ELSE GREATEST(
                  ci.total_amount - COALESCE(pbi.paid_amount,0) - COALESCE(cbi.credited_amount,0),
                  0
                )::numeric
           END AS outstanding_amount
      FROM public.customer_invoices ci
      LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id = ci.id
      LEFT JOIN credits_by_invoice cbi ON cbi.invoice_id = ci.id
     WHERE ci.organization_id = v_org AND ci.customer_id = p_customer_id
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'currency', summary.currency,
    'invoice_count', summary.invoice_count,
    'invoiced_total', summary.invoiced_total,
    'paid_total', summary.paid_total,
    'credit_memo_total', summary.credit_memo_total,
    'outstanding_total', summary.outstanding_total,
    'overdue_invoice_count', summary.overdue_invoice_count,
    'overdue_outstanding', summary.overdue_outstanding,
    'unknown_due_date_invoice_count', summary.unknown_due_date_invoice_count,
    'unknown_due_date_outstanding', summary.unknown_due_date_outstanding,
    'invalid_total_amount_count', summary.invalid_total_amount_count
  ) ORDER BY summary.currency), '[]'::jsonb)
    INTO v_finance_by_currency
    FROM (
      SELECT b.currency,
             pg_catalog.count(*) FILTER (WHERE b.status <> 'void')::integer AS invoice_count,
             CASE WHEN pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.total_amount IS NULL) > 0 THEN NULL
                  ELSE COALESCE(pg_catalog.sum(b.total_amount) FILTER (WHERE b.status <> 'void'),0)::numeric END AS invoiced_total,
             COALESCE(pg_catalog.sum(b.paid_amount) FILTER (WHERE b.status <> 'void'),0)::numeric AS paid_total,
             COALESCE(pg_catalog.sum(b.credited_amount) FILTER (WHERE b.status <> 'void'),0)::numeric AS credit_memo_total,
             CASE WHEN pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.outstanding_amount IS NULL) > 0 THEN NULL
                  ELSE COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.status <> 'void'),0)::numeric END AS outstanding_total,
             pg_catalog.count(*) FILTER (
               WHERE b.status NOT IN ('paid','void') AND b.outstanding_amount > 0 AND b.due_at IS NOT NULL
                 AND (b.due_at AT TIME ZONE 'UTC')::date < (v_now AT TIME ZONE 'UTC')::date
             )::integer AS overdue_invoice_count,
             CASE WHEN pg_catalog.count(*) FILTER (
               WHERE b.status NOT IN ('paid','void') AND b.outstanding_amount IS NULL AND b.due_at IS NOT NULL
                 AND (b.due_at AT TIME ZONE 'UTC')::date < (v_now AT TIME ZONE 'UTC')::date
             ) > 0 THEN NULL ELSE COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (
               WHERE b.status NOT IN ('paid','void') AND b.outstanding_amount > 0 AND b.due_at IS NOT NULL
                 AND (b.due_at AT TIME ZONE 'UTC')::date < (v_now AT TIME ZONE 'UTC')::date
             ),0)::numeric END AS overdue_outstanding,
             pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.outstanding_amount > 0 AND b.due_at IS NULL)::integer AS unknown_due_date_invoice_count,
             CASE WHEN pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.outstanding_amount IS NULL AND b.due_at IS NULL) > 0 THEN NULL
                  ELSE COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.status <> 'void' AND b.due_at IS NULL),0)::numeric END AS unknown_due_date_outstanding,
             pg_catalog.count(*) FILTER (WHERE b.status <> 'void' AND b.total_amount IS NULL)::integer AS invalid_total_amount_count
        FROM balances b
       GROUP BY b.currency
    ) summary;

  WITH payments_by_invoice AS (
    SELECT cp.invoice_id, COALESCE(pg_catalog.sum(cp.amount),0)::numeric AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id = v_org AND cp.customer_id = p_customer_id
     GROUP BY cp.invoice_id
  ),
  credits_by_invoice AS (
    SELECT cm.invoice_id, COALESCE(pg_catalog.sum(cm.total_amount),0)::numeric AS credited_amount
      FROM public.customer_return_credit_memos cm
      JOIN public.customer_invoices ci
        ON ci.id = cm.invoice_id
       AND ci.organization_id = cm.organization_id
       AND ci.customer_id = cm.customer_id
     WHERE cm.organization_id = v_org
       AND cm.customer_id = p_customer_id
       AND cm.status = 'posted'
       AND cm.currency = ci.currency
     GROUP BY cm.invoice_id
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', inv.id,
    'invoice_number', inv.invoice_number,
    'status', inv.status,
    'issued_at', inv.issued_at,
    'due_at', inv.due_at,
    'currency', inv.currency,
    'total_amount', inv.total_amount,
    'paid_amount', inv.paid_amount,
    'credit_memo_amount', inv.credit_memo_amount,
    'outstanding_amount', inv.outstanding_amount
  ) ORDER BY inv.issued_at DESC, inv.id), '[]'::jsonb)
    INTO v_recent_invoices
    FROM (
      SELECT ci.id, ci.invoice_number, ci.status, ci.issued_at, ci.due_at, ci.currency, ci.total_amount,
             COALESCE(pbi.paid_amount,0)::numeric AS paid_amount,
             COALESCE(cbi.credited_amount,0)::numeric AS credit_memo_amount,
             CASE WHEN ci.status = 'void' THEN 0::numeric
                  WHEN ci.total_amount IS NULL THEN NULL
                  ELSE GREATEST(
                    ci.total_amount - COALESCE(pbi.paid_amount,0) - COALESCE(cbi.credited_amount,0),
                    0
                  )::numeric
             END AS outstanding_amount
        FROM public.customer_invoices ci
        LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id = ci.id
        LEFT JOIN credits_by_invoice cbi ON cbi.invoice_id = ci.id
       WHERE ci.organization_id = v_org AND ci.customer_id = p_customer_id
       ORDER BY ci.issued_at DESC, ci.id
       LIMIT 20
    ) inv;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id', recent.id, 'invoice_id', recent.invoice_id, 'amount', recent.amount,
    'paid_at', recent.paid_at, 'payment_method', recent.payment_method
  ) ORDER BY recent.paid_at DESC, recent.id), '[]'::jsonb)
    INTO v_recent_payments
    FROM (
      SELECT cp.id, cp.invoice_id, cp.amount, cp.paid_at, cp.payment_method
        FROM public.customer_payments cp
       WHERE cp.organization_id = v_org AND cp.customer_id = p_customer_id
       ORDER BY cp.paid_at DESC, cp.id
       LIMIT 20
    ) recent;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'item_code', top_products.item_code,
    'product_name', top_products.product_name,
    'quantity', top_products.quantity,
    'sales', top_products.sales,
    'last_purchased_at', top_products.last_purchased_at
  ) ORDER BY top_products.sales DESC, top_products.quantity DESC, top_products.product_name), '[]'::jsonb)
    INTO v_top_products
    FROM (
      SELECT COALESCE(NULLIF(pg_catalog.btrim(oi.item_code),''),'') AS item_code,
             COALESCE(NULLIF(pg_catalog.btrim(oi.product_name_snapshot),''),NULLIF(pg_catalog.btrim(oi.item_code),''),'صنف غير محدد') AS product_name,
             COALESCE(pg_catalog.sum(oi.quantity),0)::numeric AS quantity,
             CASE WHEN pg_catalog.count(*) FILTER (WHERE oi.line_total IS NULL) > 0 THEN NULL
                  ELSE COALESCE(pg_catalog.sum(oi.line_total),0)::numeric END AS sales,
             pg_catalog.max(o.created_at) AS last_purchased_at
        FROM public.order_items oi
        JOIN public.orders o ON o.id = oi.order_id
       WHERE o.organization_id = v_org
         AND o.customer_id = p_customer_id
         AND COALESCE(o.status,'') NOT IN ('cancelled','canceled','rejected','void')
       GROUP BY COALESCE(NULLIF(pg_catalog.btrim(oi.item_code),''),''),
                COALESCE(NULLIF(pg_catalog.btrim(oi.product_name_snapshot),''),NULLIF(pg_catalog.btrim(oi.item_code),''),'صنف غير محدد')
       ORDER BY COALESCE(pg_catalog.sum(oi.line_total),0) DESC, COALESCE(pg_catalog.sum(oi.quantity),0) DESC
       LIMIT 5
    ) top_products;

  -- These are deterministic prompts driven by ledger facts, not AI-generated claims.
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'type', 'overdue_follow_up',
    'priority', 'high',
    'title', 'متابعة تحصيل فواتير متأخرة',
    'description', 'توجد فواتير متأخرة بحسب تاريخ الاستحقاق والسجل المالي الكامل.',
    'action', 'مراجعة كشف حساب العميل',
    'currency', s.currency,
    'overdue_invoice_count', s.overdue_invoice_count,
    'overdue_outstanding', s.overdue_outstanding
  ) ORDER BY s.overdue_outstanding DESC NULLS LAST), '[]'::jsonb)
    INTO v_recommendations
    FROM pg_catalog.jsonb_to_recordset(v_finance_by_currency) AS s(
      currency text, overdue_invoice_count integer, overdue_outstanding numeric
    )
   WHERE s.overdue_invoice_count > 0
     AND s.overdue_outstanding IS NOT NULL
     AND s.overdue_outstanding > 0;

  IF COALESCE((v_order_summary->>'pending_order_count')::integer, 0) > 0 THEN
    v_recommendations := v_recommendations || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'type', 'pending_orders',
      'priority', 'medium',
      'title', 'مراجعة طلبات العميل المعلقة',
      'description', 'توجد طلبات ضمن حالات المعالجة المسجلة في النظام.',
      'action', 'فتح سجل الطلبات',
      'pending_order_count', (v_order_summary->>'pending_order_count')::integer
    ));
  END IF;

  IF COALESCE((v_order_summary->>'order_count')::integer, 0) > 0
     AND COALESCE((v_order_summary->>'days_since_last_order')::integer, 0) >= 30 THEN
    v_recommendations := v_recommendations || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'type', 'customer_follow_up',
      'priority', 'low',
      'title', 'مراجعة نشاط العميل',
      'description', 'مضت 30 يومًا على الأقل منذ آخر طلب مسجل للعميل.',
      'action', 'التواصل مع العميل ومراجعة احتياجه',
      'days_since_last_order', (v_order_summary->>'days_since_last_order')::integer,
      'last_order_at', v_order_summary->'last_order_at'
    ));
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'generated_at', v_now,
    'customer', v_customer,
    'order_summary', v_order_summary,
    'finance_by_currency', v_finance_by_currency,
    'recent_orders', v_recent_orders,
    'recent_order_items', v_recent_order_items,
    'recent_invoices', v_recent_invoices,
    'recent_payments', v_recent_payments,
    'top_products', v_top_products,
    'recommendations', v_recommendations
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_staff_customer_360(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_staff_customer_360(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_staff_customer_360(uuid) IS
  'Finance-authorized, tenant-scoped customer 360 with full-ledger order/finance aggregates, posted source credit memo parity, bounded detail lists and deterministic follow-up signals.';
DO $block$
BEGIN
  IF has_function_privilege('anon', 'public.get_staff_customer_360(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute staff customer 360';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.get_staff_customer_360(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated staff customer 360 RPC must be executable';
  END IF;
END;
$block$;

-- SOURCE: 20261029190000_customer_return_receipt_print_snapshot.sql
CREATE OR REPLACE FUNCTION public.get_customer_return_receipt_print_data(p_receipt_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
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
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'administrator or manager permission required to read a return receipt';
  END IF;

  IF p_receipt_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'receipt id is required';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'receipt_number', r.receipt_number,
    'request_number', rr.request_number,
    'order_number', o.order_number,
    'customer_name', c.business_name,
    'warehouse_name', w.name,
    'received_at', r.received_at,
    'notes', r.notes,
    'received_line_count', pg_catalog.count(ri.id)::integer,
    'received_quantity', COALESCE(pg_catalog.sum(ri.received_quantity), 0)::numeric(15,3),
    'restockable_quantity', COALESCE(pg_catalog.sum(ri.restockable_quantity), 0)::numeric(15,3),
    'defective_quantity', COALESCE(pg_catalog.sum(ri.defective_quantity), 0)::numeric(15,3),
    'lines', COALESCE(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'item_code', ri.item_code_snapshot,
          'product_name', ri.product_name_snapshot,
          'unit', ri.unit_snapshot,
          'received_quantity', ri.received_quantity,
          'restockable_quantity', ri.restockable_quantity,
          'defective_quantity', ri.defective_quantity
        ) ORDER BY ri.created_at, ri.id
      ) FILTER (WHERE ri.id IS NOT NULL),
      '[]'::jsonb
    )
  )
    INTO v_result
    FROM public.customer_return_receipts r
    JOIN public.customer_return_requests rr
      ON rr.id = r.return_request_id AND rr.organization_id = r.organization_id
    JOIN public.orders o
      ON o.id = rr.order_id AND o.organization_id = rr.organization_id
    JOIN public.customers c
      ON c.id = rr.customer_id AND c.organization_id = rr.organization_id
    JOIN public.warehouses w
      ON w.id = r.warehouse_id AND w.organization_id = r.organization_id
    LEFT JOIN public.customer_return_receipt_items ri
      ON ri.receipt_id = r.id AND ri.organization_id = r.organization_id
   WHERE r.id = p_receipt_id
     AND r.organization_id = v_org
   GROUP BY r.id, rr.request_number, o.order_number, c.business_name, w.name;

  IF v_result IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'receipt was not found in the active organization';
  END IF;

  RETURN v_result;
END
$function$;
REVOKE ALL ON FUNCTION public.get_customer_return_receipt_print_data(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_return_receipt_print_data(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_customer_return_receipt_print_data(uuid) IS
  'Returns a tenant-scoped allowlist of persisted receipt header and item snapshots for printing; excludes internal UUIDs, costs, margins and financial posting fields.';

-- SOURCE: 20261029200000_customer_return_receipt_document_snapshots.sql
ALTER TABLE public.customer_return_receipts
  ADD COLUMN IF NOT EXISTS request_number_snapshot text,
  ADD COLUMN IF NOT EXISTS order_number_snapshot text,
  ADD COLUMN IF NOT EXISTS customer_name_snapshot text,
  ADD COLUMN IF NOT EXISTS warehouse_name_snapshot text;
UPDATE public.customer_return_receipts r
   SET request_number_snapshot = COALESCE(r.request_number_snapshot, rr.request_number),
       order_number_snapshot = COALESCE(r.order_number_snapshot, o.order_number),
       customer_name_snapshot = COALESCE(
         r.customer_name_snapshot,
         NULLIF(pg_catalog.btrim(c.business_name), ''),
         NULLIF(pg_catalog.btrim(c.contact_name), ''),
         NULLIF(pg_catalog.btrim(c.customer_code), ''),
         'عميل غير مسمى'
       ),
       warehouse_name_snapshot = COALESCE(r.warehouse_name_snapshot, w.name)
  FROM public.customer_return_requests rr
  JOIN public.orders o ON o.id = rr.order_id AND o.organization_id = rr.organization_id
  JOIN public.customers c ON c.id = rr.customer_id AND c.organization_id = rr.organization_id
  JOIN public.warehouses w ON w.organization_id = rr.organization_id
 WHERE r.return_request_id = rr.id
   AND r.organization_id = rr.organization_id
   AND w.id = r.warehouse_id
   AND (
     r.request_number_snapshot IS NULL OR
     r.order_number_snapshot IS NULL OR
     r.customer_name_snapshot IS NULL OR
     r.warehouse_name_snapshot IS NULL
   );
ALTER TABLE public.customer_return_receipts
  ALTER COLUMN request_number_snapshot SET NOT NULL,
  ALTER COLUMN order_number_snapshot SET NOT NULL,
  ALTER COLUMN customer_name_snapshot SET NOT NULL,
  ALTER COLUMN warehouse_name_snapshot SET NOT NULL;
CREATE OR REPLACE FUNCTION public.capture_customer_return_receipt_document_snapshots()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_request_number text;
  v_order_number text;
  v_customer_name text;
  v_warehouse_name text;
BEGIN
  SELECT rr.request_number,
         o.order_number,
         COALESCE(
           NULLIF(pg_catalog.btrim(c.business_name), ''),
           NULLIF(pg_catalog.btrim(c.contact_name), ''),
           NULLIF(pg_catalog.btrim(c.customer_code), ''),
           'عميل غير مسمى'
         ),
         w.name
    INTO v_request_number, v_order_number, v_customer_name, v_warehouse_name
    FROM public.customer_return_requests rr
    JOIN public.orders o
      ON o.id = rr.order_id AND o.organization_id = rr.organization_id
    JOIN public.customers c
      ON c.id = rr.customer_id AND c.organization_id = rr.organization_id
    JOIN public.warehouses w
      ON w.id = NEW.warehouse_id AND w.organization_id = NEW.organization_id
   WHERE rr.id = NEW.return_request_id
     AND rr.organization_id = NEW.organization_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '23503',
      MESSAGE = 'receipt source and receiving warehouse must belong to the same organization';
  END IF;

  NEW.request_number_snapshot := v_request_number;
  NEW.order_number_snapshot := v_order_number;
  NEW.customer_name_snapshot := v_customer_name;
  NEW.warehouse_name_snapshot := v_warehouse_name;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.capture_customer_return_receipt_document_snapshots() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS customer_return_receipt_document_snapshots_before_insert
  ON public.customer_return_receipts;
CREATE TRIGGER customer_return_receipt_document_snapshots_before_insert
  BEFORE INSERT ON public.customer_return_receipts
  FOR EACH ROW EXECUTE FUNCTION public.capture_customer_return_receipt_document_snapshots();
CREATE OR REPLACE FUNCTION public.get_customer_return_receipt_print_data(p_receipt_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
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
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'administrator or manager permission required to read a return receipt';
  END IF;

  IF p_receipt_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'receipt id is required';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'receipt_number', r.receipt_number,
    'request_number', r.request_number_snapshot,
    'order_number', r.order_number_snapshot,
    'customer_name', r.customer_name_snapshot,
    'warehouse_name', r.warehouse_name_snapshot,
    'received_at', r.received_at,
    'notes', r.notes,
    'received_line_count', pg_catalog.count(ri.id)::integer,
    'received_quantity', COALESCE(pg_catalog.sum(ri.received_quantity), 0)::numeric(15,3),
    'restockable_quantity', COALESCE(pg_catalog.sum(ri.restockable_quantity), 0)::numeric(15,3),
    'defective_quantity', COALESCE(pg_catalog.sum(ri.defective_quantity), 0)::numeric(15,3),
    'lines', COALESCE(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'item_code', ri.item_code_snapshot,
          'product_name', ri.product_name_snapshot,
          'unit', ri.unit_snapshot,
          'received_quantity', ri.received_quantity,
          'restockable_quantity', ri.restockable_quantity,
          'defective_quantity', ri.defective_quantity
        ) ORDER BY ri.created_at, ri.id
      ) FILTER (WHERE ri.id IS NOT NULL),
      '[]'::jsonb
    )
  )
    INTO v_result
    FROM public.customer_return_receipts r
    JOIN public.customer_return_requests rr
      ON rr.id = r.return_request_id AND rr.organization_id = r.organization_id
    JOIN public.orders o
      ON o.id = rr.order_id AND o.organization_id = rr.organization_id
    JOIN public.customers c
      ON c.id = rr.customer_id AND c.organization_id = rr.organization_id
    JOIN public.warehouses w
      ON w.id = r.warehouse_id AND w.organization_id = r.organization_id
    LEFT JOIN public.customer_return_receipt_items ri
      ON ri.receipt_id = r.id AND ri.organization_id = r.organization_id
   WHERE r.id = p_receipt_id
     AND r.organization_id = v_org
   GROUP BY r.id, rr.request_number, o.order_number, c.business_name, w.name;

  IF v_result IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'receipt was not found in the active organization';
  END IF;

  RETURN v_result;
END
$function$;
COMMENT ON COLUMN public.customer_return_receipts.request_number_snapshot IS
  'Request number as displayed when the physical receipt was created.';
COMMENT ON COLUMN public.customer_return_receipts.order_number_snapshot IS
  'Original order number as displayed when the physical receipt was created.';
COMMENT ON COLUMN public.customer_return_receipts.customer_name_snapshot IS
  'Customer display name as displayed when the physical receipt was created.';
COMMENT ON COLUMN public.customer_return_receipts.warehouse_name_snapshot IS
  'Receiving warehouse display name as displayed when the physical receipt was created.';
COMMENT ON FUNCTION public.get_customer_return_receipt_print_data(uuid) IS
  'Returns the persisted and immutable-label receipt header and item snapshots under live tenant/staff authorization; omits internal IDs, costs, margins and financial posting fields.';

-- SOURCE: 20261029210000_customer_return_receipt_print_snapshot_decoupled.sql
CREATE OR REPLACE FUNCTION public.get_customer_return_receipt_print_data(p_receipt_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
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
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'administrator or manager permission required to read a return receipt';
  END IF;

  IF p_receipt_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'receipt id is required';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'receipt_number', r.receipt_number,
    'request_number', r.request_number_snapshot,
    'order_number', r.order_number_snapshot,
    'customer_name', r.customer_name_snapshot,
    'warehouse_name', r.warehouse_name_snapshot,
    'received_at', r.received_at,
    'notes', r.notes,
    'received_line_count', pg_catalog.count(ri.id)::integer,
    'received_quantity', COALESCE(pg_catalog.sum(ri.received_quantity), 0)::numeric(15,3),
    'restockable_quantity', COALESCE(pg_catalog.sum(ri.restockable_quantity), 0)::numeric(15,3),
    'defective_quantity', COALESCE(pg_catalog.sum(ri.defective_quantity), 0)::numeric(15,3),
    'lines', COALESCE(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'item_code', ri.item_code_snapshot,
          'product_name', ri.product_name_snapshot,
          'unit', ri.unit_snapshot,
          'received_quantity', ri.received_quantity,
          'restockable_quantity', ri.restockable_quantity,
          'defective_quantity', ri.defective_quantity
        ) ORDER BY ri.created_at, ri.id
      ) FILTER (WHERE ri.id IS NOT NULL),
      '[]'::jsonb
    )
  )
    INTO v_result
    FROM public.customer_return_receipts r
    LEFT JOIN public.customer_return_receipt_items ri
      ON ri.receipt_id = r.id AND ri.organization_id = r.organization_id
   WHERE r.id = p_receipt_id
     AND r.organization_id = v_org
   GROUP BY r.id;

  IF v_result IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'receipt was not found in the active organization';
  END IF;

  RETURN v_result;
END
$function$;
COMMENT ON FUNCTION public.get_customer_return_receipt_print_data(uuid) IS
  'Returns the immutable tenant-scoped receipt header and item snapshots only; existing receipt print evidence survives subsequent edits to customer, order, or warehouse master labels.';

-- SOURCE: 20261029220000_customer_return_receipt_snapshot_immutability.sql
CREATE OR REPLACE FUNCTION public.prevent_customer_return_receipt_snapshot_rewrite()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF NEW.request_number_snapshot IS DISTINCT FROM OLD.request_number_snapshot
     OR NEW.order_number_snapshot IS DISTINCT FROM OLD.order_number_snapshot
     OR NEW.customer_name_snapshot IS DISTINCT FROM OLD.customer_name_snapshot
     OR NEW.warehouse_name_snapshot IS DISTINCT FROM OLD.warehouse_name_snapshot THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'receipt document label snapshots are immutable';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.prevent_customer_return_receipt_snapshot_rewrite() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS customer_return_receipt_snapshot_labels_immutable
  ON public.customer_return_receipts;
CREATE TRIGGER customer_return_receipt_snapshot_labels_immutable
  BEFORE UPDATE OF request_number_snapshot, order_number_snapshot, customer_name_snapshot, warehouse_name_snapshot
  ON public.customer_return_receipts
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_customer_return_receipt_snapshot_rewrite();
COMMENT ON TRIGGER customer_return_receipt_snapshot_labels_immutable ON public.customer_return_receipts IS
  'Receipt-time request/order/customer/warehouse labels are immutable historical print evidence.';

-- SOURCE: 20261029230000_customer_return_receipt_print_history.sql
CREATE OR REPLACE FUNCTION public.list_customer_return_receipt_print_history(p_limit integer DEFAULT 50)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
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
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'administrator or manager permission required to list warehouse return receipt history';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'return receipt history limit must be between 1 and 100';
  END IF;

  WITH receipt_rows AS (
    SELECT
      r.id AS receipt_id,
      r.receipt_number,
      r.request_number_snapshot AS request_number,
      r.order_number_snapshot AS order_number,
      r.customer_name_snapshot AS customer_name,
      r.warehouse_name_snapshot AS warehouse_name,
      r.received_at,
      pg_catalog.count(ri.id)::integer AS received_line_count,
      COALESCE(pg_catalog.sum(ri.received_quantity), 0)::numeric(15,3) AS received_quantity,
      COALESCE(pg_catalog.sum(ri.restockable_quantity), 0)::numeric(15,3) AS restockable_quantity,
      COALESCE(pg_catalog.sum(ri.defective_quantity), 0)::numeric(15,3) AS defective_quantity
    FROM public.customer_return_receipts r
    LEFT JOIN public.customer_return_receipt_items ri
      ON ri.receipt_id = r.id AND ri.organization_id = r.organization_id
    WHERE r.organization_id = v_org
    GROUP BY r.id
    ORDER BY r.received_at DESC, r.id DESC
    LIMIT p_limit + 1
  ),
  ranked AS (
    SELECT receipt_rows.*,
      pg_catalog.row_number() OVER (ORDER BY received_at DESC, receipt_id DESC) AS ordinal
    FROM receipt_rows
  )
  SELECT pg_catalog.jsonb_build_object(
    'receipts',
      COALESCE(
        pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'receipt_id', receipt_id,
            'receipt_number', receipt_number,
            'request_number', request_number,
            'order_number', order_number,
            'customer_name', customer_name,
            'warehouse_name', warehouse_name,
            'received_at', received_at,
            'received_line_count', received_line_count,
            'received_quantity', received_quantity,
            'restockable_quantity', restockable_quantity,
            'defective_quantity', defective_quantity
          ) ORDER BY ordinal
        ) FILTER (WHERE ordinal <= p_limit),
        '[]'::jsonb
      ),
    'has_more', COALESCE(pg_catalog.bool_or(ordinal > p_limit), false),
    'limit', p_limit
  )
  INTO v_result
  FROM ranked;

  RETURN v_result;
END
$function$;
REVOKE ALL ON FUNCTION public.list_customer_return_receipt_print_history(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_customer_return_receipt_print_history(integer) TO authenticated;
COMMENT ON FUNCTION public.list_customer_return_receipt_print_history(integer) IS
  'Returns at most 100 receipt-time history headers for the active organization and operational manager/admin; receipt UUID is used only as a server lookup key and never included in the printable artifact.';

-- SOURCE: 20261029240000_customer_return_receipt_print_history_pagination.sql
DROP FUNCTION IF EXISTS public.list_customer_return_receipt_print_history(integer);
CREATE OR REPLACE FUNCTION public.list_customer_return_receipt_print_history(
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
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
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'administrator or manager permission required to list warehouse return receipt history';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'return receipt history limit must be between 1 and 100';
  END IF;
  IF p_offset IS NULL OR p_offset < 0 OR p_offset > 1000000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'return receipt history offset must be between 0 and 1000000';
  END IF;

  WITH receipt_rows AS (
    SELECT
      r.id AS receipt_id,
      r.receipt_number,
      r.request_number_snapshot AS request_number,
      r.order_number_snapshot AS order_number,
      r.customer_name_snapshot AS customer_name,
      r.warehouse_name_snapshot AS warehouse_name,
      r.received_at,
      pg_catalog.count(ri.id)::integer AS received_line_count,
      COALESCE(pg_catalog.sum(ri.received_quantity), 0)::numeric(15,3) AS received_quantity,
      COALESCE(pg_catalog.sum(ri.restockable_quantity), 0)::numeric(15,3) AS restockable_quantity,
      COALESCE(pg_catalog.sum(ri.defective_quantity), 0)::numeric(15,3) AS defective_quantity
    FROM public.customer_return_receipts r
    LEFT JOIN public.customer_return_receipt_items ri
      ON ri.receipt_id = r.id AND ri.organization_id = r.organization_id
    WHERE r.organization_id = v_org
    GROUP BY r.id
    ORDER BY r.received_at DESC, r.id DESC
    LIMIT p_limit + 1 OFFSET p_offset
  ),
  ranked AS (
    SELECT receipt_rows.*,
      pg_catalog.row_number() OVER (ORDER BY received_at DESC, receipt_id DESC) AS ordinal
    FROM receipt_rows
  )
  SELECT pg_catalog.jsonb_build_object(
    'receipts',
      COALESCE(
        pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'receipt_id', receipt_id,
            'receipt_number', receipt_number,
            'request_number', request_number,
            'order_number', order_number,
            'customer_name', customer_name,
            'warehouse_name', warehouse_name,
            'received_at', received_at,
            'received_line_count', received_line_count,
            'received_quantity', received_quantity,
            'restockable_quantity', restockable_quantity,
            'defective_quantity', defective_quantity
          ) ORDER BY ordinal
        ) FILTER (WHERE ordinal <= p_limit),
        '[]'::jsonb
      ),
    'has_more', COALESCE(pg_catalog.bool_or(ordinal > p_limit), false),
    'limit', p_limit,
    'offset', p_offset
  )
  INTO v_result
  FROM ranked;

  RETURN v_result;
END
$function$;
REVOKE ALL ON FUNCTION public.list_customer_return_receipt_print_history(integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_customer_return_receipt_print_history(integer,integer) TO authenticated;
COMMENT ON FUNCTION public.list_customer_return_receipt_print_history(integer,integer) IS
  'Returns a bounded, offset-paginated list of immutable receipt-time header snapshots for the active organization and authorized operational manager/admin.';

-- SOURCE: 20261029250000_customer_return_receipt_assigned_warehouse_access.sql
CREATE OR REPLACE FUNCTION public.can_view_assigned_customer_return_receipt_queue()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT auth.uid() IS NOT NULL
     AND public.current_profile_id() IS NOT NULL
     AND public.current_organization_id() IS NOT NULL
     AND (
       public.operational_tasks_can_manage()
       OR (
         public.is_staff()
         AND EXISTS (
           SELECT 1
             FROM public.ai_tasks t
            WHERE t.organization_id = public.current_organization_id()
              AND t.assigned_to = public.current_profile_id()
              AND t.task_role = 'warehouse'
              AND t.status IN ('pending','in_progress')
              AND t.source_entity_type = 'customer_return_requests'
              AND t.source_event_key LIKE 'customer-return-receipt:%'
         )
       )
     )
$function$;
CREATE OR REPLACE FUNCTION public.can_receive_customer_return_request(p_return_request_id uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR p_return_request_id IS NULL THEN
    RETURN false;
  END IF;
  IF public.operational_tasks_can_manage() THEN
    RETURN true;
  END IF;
  IF NOT public.is_staff() THEN
    RETURN false;
  END IF;

  RETURN EXISTS (
    SELECT 1
      FROM public.ai_tasks t
     WHERE t.organization_id = v_org
       AND t.assigned_to = v_actor
       AND t.task_role = 'warehouse'
       AND t.status IN ('pending','in_progress')
       AND t.source_entity_type = 'customer_return_requests'
       AND t.source_entity_id = p_return_request_id
       AND t.source_event_key = 'customer-return-receipt:' || p_return_request_id::text
  ) OR EXISTS (
    -- Allow the original physical receiver to safely retry their own idempotent request.
    SELECT 1
      FROM public.customer_return_receipts r
     WHERE r.organization_id = v_org
       AND r.return_request_id = p_return_request_id
       AND r.received_by = v_actor
  );
END
$function$;
CREATE OR REPLACE FUNCTION public.can_access_customer_return_receipt_print_snapshot(p_receipt_id uuid)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR p_receipt_id IS NULL THEN
    RETURN false;
  END IF;

  IF public.operational_tasks_can_manage() THEN
    RETURN EXISTS (
      SELECT 1 FROM public.customer_return_receipts r
       WHERE r.id = p_receipt_id AND r.organization_id = v_org
    );
  END IF;
  IF NOT public.is_staff() THEN
    RETURN false;
  END IF;

  RETURN EXISTS (
    SELECT 1
      FROM public.customer_return_receipts r
     WHERE r.id = p_receipt_id
       AND r.organization_id = v_org
       AND (
         r.received_by = v_actor
         OR EXISTS (
           SELECT 1 FROM public.ai_tasks t
            WHERE t.organization_id = v_org
              AND t.assigned_to = v_actor
              AND t.task_role = 'warehouse'
              AND t.status IN ('pending','in_progress','completed')
              AND t.source_entity_type = 'customer_return_requests'
              AND t.source_entity_id = r.return_request_id
              AND t.source_event_key = 'customer-return-receipt:' || r.return_request_id::text
         )
       )
  );
END
$function$;
CREATE OR REPLACE FUNCTION public.can_list_customer_return_receipt_print_history()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT auth.uid() IS NOT NULL
     AND public.current_profile_id() IS NOT NULL
     AND public.current_organization_id() IS NOT NULL
     AND (public.operational_tasks_can_manage() OR public.is_staff())
$function$;
REVOKE ALL ON FUNCTION public.can_view_assigned_customer_return_receipt_queue() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.can_receive_customer_return_request(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.can_access_customer_return_receipt_print_snapshot(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.can_list_customer_return_receipt_print_history() FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.list_customer_return_receipt_queue(p_limit integer DEFAULT 50)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.can_view_assigned_customer_return_receipt_queue() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='manager or assigned warehouse task permission required to view customer receipt queue';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return receipt queue limit must be between 1 and 100';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'warehouses', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',w.id,'name',w.name,'code',w.code
      ) ORDER BY w.name,w.id)
        FROM public.warehouses w
       WHERE w.organization_id = v_org AND w.is_active
    ),'[]'::jsonb),
    'requests', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',r.id,
        'request_number',r.request_number,
        'order_number',o.order_number,
        'customer_name',c.business_name,
        'created_at',r.created_at,
        'items',COALESCE((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'request_item_id',pending.id,
            'product_id',pending.product_id,
            'item_code',pending.item_code_snapshot,
            'product_name',pending.product_name_snapshot,
            'unit',pending.unit_snapshot,
            'requested_quantity',pending.requested_quantity,
            'received_quantity',pending.received_quantity,
            'remaining_quantity',(pending.requested_quantity-pending.received_quantity)
          ) ORDER BY pending.created_at,pending.id)
          FROM (
            SELECT ri.*,
              COALESCE((
                SELECT pg_catalog.sum(ci.received_quantity)
                  FROM public.customer_return_receipt_items ci
                 WHERE ci.organization_id=v_org AND ci.request_item_id=ri.id
              ),0)::numeric(15,3) AS received_quantity
              FROM public.customer_return_request_items ri
             WHERE ri.organization_id=v_org AND ri.return_request_id=r.id
          ) pending
          WHERE pending.requested_quantity > pending.received_quantity
        ),'[]'::jsonb)
      ) ORDER BY r.created_at,r.id)
      FROM (
        SELECT rr.*
          FROM public.customer_return_requests rr
         WHERE rr.organization_id=v_org
           AND rr.status='approved'
           AND (
             public.operational_tasks_can_manage()
             OR EXISTS (
               SELECT 1
                 FROM public.ai_tasks t
                WHERE t.organization_id=v_org
                  AND t.assigned_to=v_actor
                  AND t.task_role='warehouse'
                  AND t.status IN ('pending','in_progress')
                  AND t.source_entity_type='customer_return_requests'
                  AND t.source_entity_id=rr.id
                  AND t.source_event_key='customer-return-receipt:' || rr.id::text
             )
           )
           AND EXISTS (
             SELECT 1
               FROM public.customer_return_request_items ri
              WHERE ri.organization_id=v_org AND ri.return_request_id=rr.id
                AND ri.requested_quantity > COALESCE((
                  SELECT pg_catalog.sum(ci.received_quantity)
                    FROM public.customer_return_receipt_items ci
                   WHERE ci.organization_id=v_org AND ci.request_item_id=ri.id
                ),0)
           )
         ORDER BY rr.created_at,rr.id
         LIMIT p_limit
      ) r
      JOIN public.orders o ON o.id=r.order_id AND o.organization_id=r.organization_id
      JOIN public.customers c ON c.id=r.customer_id AND c.organization_id=r.organization_id
    ),'[]'::jsonb)
  ) INTO v_result;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.list_customer_return_receipt_queue(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_customer_return_receipt_queue(integer) TO authenticated;
DO $patch$
DECLARE
  v_definition text;
  v_old text := 'OR NOT public.operational_tasks_can_manage() THEN';
  v_new text;
  v_filter text := 'WHERE r.organization_id = v_org';
  v_filter_new text := 'WHERE r.organization_id = v_org
      AND (
        public.operational_tasks_can_manage()
        OR r.received_by = v_actor
        OR EXISTS (
          SELECT 1 FROM public.ai_tasks t
           WHERE t.organization_id = v_org
             AND t.assigned_to = v_actor
             AND t.task_role = ''warehouse''
             AND t.status IN (''pending'',''in_progress'',''completed'')
             AND t.source_entity_type = ''customer_return_requests''
             AND t.source_entity_id = r.return_request_id
             AND t.source_event_key = ''customer-return-receipt:'' || r.return_request_id::text
        )
      )';
  v_proc regprocedure;
BEGIN
  v_proc := 'public.receive_customer_return(uuid,uuid,jsonb,text,text)'::regprocedure;
  v_definition := pg_catalog.pg_get_functiondef(v_proc);
  IF (pg_catalog.length(v_definition)-pg_catalog.length(pg_catalog.replace(v_definition,v_old,'')))/pg_catalog.length(v_old) <> 1 THEN
    RAISE EXCEPTION 'Expected one manager-only permission guard in receive_customer_return';
  END IF;
  v_new := 'OR NOT public.can_receive_customer_return_request(p_return_request_id) THEN';
  v_definition := pg_catalog.replace(v_definition,v_old,v_new);
  v_definition := pg_catalog.replace(v_definition,
    'administrator or manager permission required to receive customer returns',
    'administrator, manager, or assigned warehouse task permission required to receive customer returns');
  EXECUTE v_definition;

  v_proc := 'public.get_customer_return_receipt_print_data(uuid)'::regprocedure;
  v_definition := pg_catalog.pg_get_functiondef(v_proc);
  IF (pg_catalog.length(v_definition)-pg_catalog.length(pg_catalog.replace(v_definition,v_old,'')))/pg_catalog.length(v_old) <> 1 THEN
    RAISE EXCEPTION 'Expected one manager-only permission guard in get_customer_return_receipt_print_data';
  END IF;
  v_definition := pg_catalog.replace(v_definition,
    'OR NOT public.operational_tasks_can_manage() THEN',
    'OR NOT public.can_access_customer_return_receipt_print_snapshot(p_receipt_id) THEN');
  v_definition := pg_catalog.replace(v_definition,
    'administrator or manager permission required to read a return receipt',
    'manager or assigned warehouse task permission required to read this return receipt');
  EXECUTE v_definition;

  v_proc := 'public.list_customer_return_receipt_print_history(integer,integer)'::regprocedure;
  v_definition := pg_catalog.pg_get_functiondef(v_proc);
  IF (pg_catalog.length(v_definition)-pg_catalog.length(pg_catalog.replace(v_definition,v_old,'')))/pg_catalog.length(v_old) <> 1 THEN
    RAISE EXCEPTION 'Expected one manager-only permission guard in list_customer_return_receipt_print_history';
  END IF;
  v_definition := pg_catalog.replace(v_definition,v_old,
    'OR NOT public.can_list_customer_return_receipt_print_history() THEN');
  v_definition := pg_catalog.replace(v_definition,
    'administrator or manager permission required to list warehouse return receipt history',
    'active operational staff permission required to list return receipt history');
  IF (pg_catalog.length(v_definition)-pg_catalog.length(pg_catalog.replace(v_definition,v_filter,'')))/pg_catalog.length(v_filter) <> 1 THEN
    RAISE EXCEPTION 'Expected one organization filter in receipt history query';
  END IF;
  v_definition := pg_catalog.replace(v_definition,v_filter,v_filter_new);
  EXECUTE v_definition;
END
$patch$;
COMMENT ON FUNCTION public.list_customer_return_receipt_queue(integer) IS
  'Managers see approved return requests in their organization; warehouse staff see only requests tied to their own active assigned warehouse receipt task.';
COMMENT ON FUNCTION public.receive_customer_return(uuid,uuid,jsonb,text,text) IS
  'Physical return receiving is available to managers and to staff with the assigned warehouse task for that request. Staff may safely replay a receipt they created; tenant isolation, idempotency and stock invariants remain enforced.';
COMMENT ON FUNCTION public.get_customer_return_receipt_print_data(uuid) IS
  'Returns a tenant-scoped persisted receipt snapshot to managers, its original receiver, or the assigned warehouse task worker; no internal IDs or financial fields are returned.';
COMMENT ON FUNCTION public.list_customer_return_receipt_print_history(integer,integer) IS
  'Managers see tenant receipt history; staff see only receipts they issued or receipts for a warehouse task assigned to their profile.';

-- SOURCE: 20261029260000_customer_return_receipt_queue_completed_assignment_access.sql
CREATE OR REPLACE FUNCTION public.can_view_assigned_customer_return_receipt_queue()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT auth.uid() IS NOT NULL
     AND public.current_profile_id() IS NOT NULL
     AND public.current_organization_id() IS NOT NULL
     AND (
       public.operational_tasks_can_manage()
       OR (
         public.is_staff()
         AND EXISTS (
           SELECT 1
             FROM public.ai_tasks t
            WHERE t.organization_id = public.current_organization_id()
              AND t.assigned_to = public.current_profile_id()
              AND t.task_role = 'warehouse'
              AND t.status IN ('pending','in_progress','completed')
              AND t.source_entity_type = 'customer_return_requests'
              AND t.source_event_key LIKE 'customer-return-receipt:%'
         )
       )
     )
$function$;
COMMENT ON FUNCTION public.can_view_assigned_customer_return_receipt_queue() IS
  'Managers can load the organization receipt queue. Staff can load it when they have an assigned warehouse receipt task, including completed tasks; list_customer_return_receipt_queue itself continues to disclose only pending requests assigned to them.';

-- SOURCE: 20261029270000_staff_finance_print_customer_uuid_label_guard.sql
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
    'customer_name',COALESCE(NULLIF(btrim(c.business_name),''),NULLIF(btrim(c.contact_name),''),'عميل غير مسمى'),
    'status',i.status,'issued_at',i.issued_at,'currency',i.currency)
    ORDER BY i.issued_at DESC,i.id),'[]'::jsonb) INTO v_invoices
  FROM (
    SELECT i.id,i.invoice_number,i.customer_id,i.status,i.issued_at,i.currency
    FROM public.customer_invoices i WHERE i.organization_id=v_org
    ORDER BY i.issued_at DESC,i.id LIMIT p_limit OFFSET p_offset
  ) i
  JOIN public.customers c ON c.id=i.customer_id AND c.organization_id=v_org;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',m.id,'memo_number',m.memo_number,'customer_id',m.customer_id,
    'customer_name',COALESCE(NULLIF(btrim(c.business_name),''),NULLIF(btrim(c.contact_name),''),'عميل غير مسمى'),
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
      'name',COALESCE(NULLIF(pg_catalog.btrim(c.business_name),''),NULLIF(pg_catalog.btrim(c.contact_name),''),'عميل غير مسمى'),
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

-- SOURCE: 20261030010000_general_journal_post_draft_only.sql
CREATE OR REPLACE FUNCTION public.post_general_journal_entry(p_entry_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_entry public.accounting_journal_entries%ROWTYPE;
  v_line_count integer;
  v_debit_total numeric(18,2);
  v_credit_total numeric(18,2);
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to post a journal entry';
  END IF;
  SELECT e.* INTO v_entry
    FROM public.accounting_journal_entries e
   WHERE e.id=p_entry_id AND e.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='journal entry not found in this organization';
  END IF;
  IF v_entry.status='posted' THEN
    RETURN pg_catalog.jsonb_build_object('id',v_entry.id,'status',v_entry.status,'replayed',true);
  END IF;
  IF v_entry.status <> 'draft' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only draft journal entries can be posted';
  END IF;
  SELECT pg_catalog.count(*)::integer,
         coalesce(pg_catalog.sum(l.debit),0)::numeric(18,2),
         coalesce(pg_catalog.sum(l.credit),0)::numeric(18,2)
    INTO v_line_count,v_debit_total,v_credit_total
    FROM public.accounting_journal_lines l
   WHERE l.organization_id=v_org AND l.journal_entry_id=v_entry.id;
  IF v_line_count < 2 OR v_debit_total <= 0 OR v_debit_total <> v_credit_total THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal cannot be posted until its lines are balanced';
  END IF;
  UPDATE public.accounting_journal_entries
     SET status='posted',posted_by_profile_id=v_actor,posted_at=pg_catalog.now(),updated_at=pg_catalog.now()
   WHERE id=v_entry.id AND organization_id=v_org
   RETURNING * INTO v_entry;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'accounting.journal_posted','accounting_journal_entry',v_entry.id,
    pg_catalog.jsonb_build_object('status','draft'),
    pg_catalog.jsonb_build_object(
      'status','posted','entry_number',v_entry.entry_number::text,
      'debit_total',v_debit_total::text,'credit_total',v_credit_total::text
    ));
  RETURN pg_catalog.jsonb_build_object('id',v_entry.id,'status',v_entry.status,'replayed',false);
END;
$$;
REVOKE ALL ON FUNCTION public.post_general_journal_entry(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.post_general_journal_entry(uuid) TO authenticated;
COMMENT ON FUNCTION public.post_general_journal_entry(uuid) IS
  'Posts only balanced draft journals. Posted replay is idempotent; void/non-draft states are rejected before accounting writes.';

-- SOURCE: 20261030010100_import_finalizer_manager_approval_guard.sql
CREATE OR REPLACE FUNCTION public.finalize_import_job(p_job_id uuid, p_duplicate_action text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_job public.import_jobs%ROWTYPE;
  v_session public.import_upload_sessions%ROWTYPE;
  v_profile public.import_profiles%ROWTYPE;
  v_result jsonb;
  v_new_snapshot uuid;
  v_prior_snapshot public.onyx_snapshots%ROWTYPE;
  v_chunk_count integer;
  v_min_chunk integer;
  v_max_chunk integer;
  v_total_bytes bigint;
  v_bad_chunk boolean;
  v_expected_chunks integer;
  v_remaining_prior_count integer := 0;
BEGIN
  -- Resolve tenant and role before looking up the caller-supplied job/session IDs.
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT EXISTS (
     SELECT 1
       FROM public.user_roles r
      WHERE r.profile_id = v_actor
        AND r.role IN ('admin','manager')
   ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='غير مصرح بإنهاء الاستيراد';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='المؤسسة النشطة غير صالحة';
  END IF;

  SELECT j.* INTO v_job
    FROM public.import_jobs j
   WHERE j.id=p_job_id AND j.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='دفعة الاستيراد غير موجودة في المؤسسة النشطة';
  END IF;

  -- Cancelled/terminal jobs cannot be finalized even if partially staged rows remain.
  IF v_job.status NOT IN ('staging','failed','uploading') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='حالة الدفعة لا تسمح بالاعتماد؛ لم يتم إنشاء لقطة';
  END IF;
  IF v_job.upload_session_id IS NULL OR v_job.file_hash IS NULL OR v_job.file_size IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='دفعة الاستيراد تفتقر إلى جلسة رفع وهوية ملف موثقتين';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      v_org::text || ':' || COALESCE(v_job.profile_id::text,'<null>') || ':' || COALESCE(v_job.period_key,'<null>'),
      0
    )
  );

  SELECT s.* INTO v_session
    FROM public.import_upload_sessions s
   WHERE s.id=v_job.upload_session_id
     AND s.organization_id=v_org
     AND s.import_job_id=v_job.id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='جلسة الرفع لا تتبع دفعة الاستيراد والمؤسسة النشطتين';
  END IF;

  IF v_session.file_hash IS DISTINCT FROM v_job.file_hash
     OR v_session.file_size IS DISTINCT FROM v_job.file_size
     OR v_session.file_name IS DISTINCT FROM v_job.file_name
     OR v_session.profile_id IS DISTINCT FROM v_job.profile_id
     OR v_session.profile_version IS DISTINCT FROM v_job.profile_version
     OR v_session.period_key IS DISTINCT FROM v_job.period_key
     OR v_session.external_source_reference IS DISTINCT FROM v_job.external_source_reference
     OR v_session.raw_file_retained IS DISTINCT FROM false THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='هوية الملف أو الدفعة أو إعداداتها لا تطابق جلسة الرفع';
  END IF;

  IF v_session.status <> 'uploaded' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لم يكتمل رفع الملف والتحقق من شرائحه؛ لم يتم اعتماد الاستيراد';
  END IF;

  v_expected_chunks := ceil(v_session.file_size::numeric / v_session.chunk_size_bytes)::integer;
  IF v_session.total_chunks <> v_expected_chunks
     OR v_session.total_chunks < 1
     OR v_session.verified_chunks <> v_session.total_chunks THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='عدد شرائح الملف غير مكتمل أو لا يطابق الحجم المسجل';
  END IF;

  SELECT count(*)::integer, min(c.chunk_number), max(c.chunk_number), coalesce(sum(c.byte_size),0),
         coalesce(bool_or(
           c.organization_id IS DISTINCT FROM v_org
           OR c.chunk_number < 0
           OR c.chunk_number >= v_session.total_chunks
           OR c.byte_offset <> c.chunk_number::bigint * v_session.chunk_size_bytes
           OR c.byte_size <> least(
                v_session.chunk_size_bytes,
                (v_session.file_size - c.chunk_number::bigint * v_session.chunk_size_bytes)::integer
              )
           OR c.chunk_hash !~ '^[0-9a-f]{64}$'
         ),true)
    INTO v_chunk_count, v_min_chunk, v_max_chunk, v_total_bytes, v_bad_chunk
    FROM public.import_upload_chunks c
   WHERE c.session_id=v_session.id;

  IF v_chunk_count <> v_session.total_chunks
     OR v_min_chunk <> 0
     OR v_max_chunk <> v_session.total_chunks - 1
     OR v_total_bytes <> v_session.file_size
     OR v_bad_chunk THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='سجل شرائح الرفع غير متصل أو لا يطابق الملف؛ لم يتم اعتماد الاستيراد';
  END IF;

  -- Processing config is part of the resume identity: a complete manifest is not enough
  -- if column mapping or validation rules changed between attempts.
  IF coalesce(v_job.error_summary->>'processing_config_fingerprint','') !~ '^[0-9a-f]{64}$'
     OR v_job.error_summary->>'source_file_hash' IS DISTINCT FROM v_job.file_hash
     OR v_job.error_summary->>'period_key' IS DISTINCT FROM v_job.period_key
     OR v_job.error_summary->>'source_system' IS DISTINCT FROM v_job.source_system
     OR v_job.error_summary->>'external_source_reference' IS DISTINCT FROM v_job.external_source_reference THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بصمة إعدادات المعالجة أو الفترة غير مثبتة على الدفعة؛ أعد المعالجة من الملف الأصلي';
  END IF;

  -- Replacing a published snapshot means treating the incoming file as a complete dataset.
  -- Do not let a partial upload silently make previously live keys disappear from the newest snapshot.
  IF p_duplicate_action = 'replace' THEN
    IF v_job.profile_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='الاستبدال الكامل مرفوض: لا توجد هوية ملف تعريفي موثقة تثبت اكتمال المصدر؛ استخدم الدمج أو نسخة جديدة';
    END IF;

    SELECT ip.* INTO v_profile
      FROM public.import_profiles ip
     WHERE ip.id=v_job.profile_id
       AND ip.organization_id=v_org
       AND ip.status='active'
     FOR SHARE;
    IF NOT FOUND
       OR v_profile.version IS DISTINCT FROM v_job.profile_version
       OR v_profile.is_full_dataset IS DISTINCT FROM true
       OR v_job.error_summary->>'is_full_dataset' IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='الاستبدال الكامل مرفوض: الملف التعريفي والدفعة لا يثبتان أن الملف يحتوي على مجموعة بيانات كاملة؛ لم تتغير اللقطة السابقة. استخدم الدمج أو نسخة جديدة';
    END IF;
  END IF;

  -- All writes made by the snapshot builder run in this RPC transaction. If it raises,
  -- job status and snapshot changes roll back together; intentional manual_review/rejected
  -- returns remain explicit terminal decisions with no ready snapshot.
  v_result := public.finalize_import_job_without_manifest_guard(p_job_id, p_duplicate_action);

  -- Only after the replacement has produced a completed ready snapshot do we retire
  -- prior snapshots in the same tenant/profile/period. A rejected/manual-review result
  -- never archives the previously live snapshot.
  IF p_duplicate_action = 'replace' AND v_result->>'status' = 'completed' THEN
    v_new_snapshot := NULLIF(v_result->>'snapshot_id','')::uuid;
    IF v_new_snapshot IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='اعتمد الاستبدال دون إعادة معرّف اللقطة؛ تم إلغاء المعاملة لحماية اللقطة السابقة';
    END IF;

    FOR v_prior_snapshot IN
      SELECT s.*
        FROM public.onyx_snapshots s
       WHERE s.organization_id=v_org
         AND s.profile_id=v_job.profile_id
         AND s.period_key IS NOT DISTINCT FROM v_job.period_key
         AND s.status='ready'
         AND s.id IS DISTINCT FROM v_new_snapshot
       ORDER BY s.snapshot_version
       FOR UPDATE
    LOOP
      UPDATE public.onyx_snapshots
         SET status='archived'
       WHERE id=v_prior_snapshot.id
         AND organization_id=v_org
         AND status='ready';

      INSERT INTO public.audit_logs(
        organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
      )
      VALUES(
        v_org,v_actor,'import.snapshot_replaced','onyx_snapshot',v_prior_snapshot.id,
        pg_catalog.jsonb_build_object(
          'status','ready','source_import_job_id',v_prior_snapshot.source_import_job_id,
          'source_file_hash',v_prior_snapshot.source_file_hash,
          'snapshot_version',v_prior_snapshot.snapshot_version,'row_count',v_prior_snapshot.row_count
        ),
        pg_catalog.jsonb_build_object(
          'status','archived','replacement_snapshot_id',v_new_snapshot,
          'replacement_import_job_id',v_job.id,'reason','explicit replace of a verified full dataset'
        ),
        pg_catalog.now()
      );
    END LOOP;

    -- Never report a successful replacement while an older snapshot for this exact
    -- tenant/profile/period is still live. Fail closed so all writes above roll back
    -- if an unexpected database invariant prevents retiring the prior snapshot.
    SELECT count(*)::integer
      INTO v_remaining_prior_count
      FROM public.onyx_snapshots s
     WHERE s.organization_id=v_org
       AND s.profile_id=v_job.profile_id
       AND s.period_key IS NOT DISTINCT FROM v_job.period_key
       AND s.status='ready'
       AND s.id IS DISTINCT FROM v_new_snapshot;
    IF v_remaining_prior_count > 0 THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='استبدال اللقطة لم يتم: بقيت لقطة سابقة جاهزة للفترة والملف التعريفي؛ ألغيت المعاملة لحماية البيانات الحالية';
    END IF;
  END IF;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.finalize_import_job(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalize_import_job(uuid, text) TO authenticated;
COMMENT ON FUNCTION public.finalize_import_job(uuid, text) IS
  'Finalizes only a tenant-owned import job with a verified upload manifest; snapshot approval is restricted to an active organization admin or manager.';

-- SOURCE: 20261031010000_intelligence_cashflow_aggregate.sql
CREATE OR REPLACE FUNCTION public.get_intelligence_aggregate(p_request jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_role text;
  v_request_id text;
  v_metric_keys text[];
  v_period_from date;
  v_period_to date;
  v_as_of timestamptz;
  v_as_of_date date;
  v_currency text;
  v_wants_schedule boolean;
  v_unknown_keys integer := 0;
  v_unresolved_rows integer := 0;
  v_status text := 'OK';
  v_completeness text := 'COMPLETE';
  v_quality text := 'ACCEPTABLE';
  v_warnings jsonb := '[]'::jsonb;
  v_metrics jsonb := '[]'::jsonb;
  v_evidence jsonb := '[]'::jsonb;
  v_entries jsonb := '[]'::jsonb;
  v_schedule jsonb;
  v_period jsonb;
  v_now timestamptz := now();
BEGIN
  -- Authenticate and resolve tenant/role exclusively from the active server identity.
  SELECT p.organization_id, r.role
    INTO v_org, v_role
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active
     AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required for intelligence aggregates';
  END IF;

  IF p_request IS NULL OR pg_catalog.jsonb_typeof(p_request) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='intelligence aggregate request must be an object';
  END IF;

  -- Tenant, actor, role, tables and formulas are deliberately not accepted from the client.
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_object_keys(p_request) AS k(key)
     WHERE k.key NOT IN ('requestId','metricKeys','period','asOf','currency')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='unsupported intelligence aggregate request field';
  END IF;

  v_request_id := nullif(pg_catalog.btrim(coalesce(p_request->>'requestId','')),'');
  IF v_request_id IS NULL OR pg_catalog.char_length(v_request_id)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='valid intelligence requestId is required';
  END IF;

  IF pg_catalog.jsonb_typeof(p_request->'metricKeys') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_request->'metricKeys') NOT BETWEEN 1 AND 20
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(p_request->'metricKeys') AS k(value)
        WHERE pg_catalog.jsonb_typeof(k.value) IS DISTINCT FROM 'string'
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='metricKeys must be an array of 1 to 20 strings';
  END IF;

  SELECT pg_catalog.array_agg(k.key ORDER BY k.key)
    INTO v_metric_keys
    FROM (
      SELECT DISTINCT value AS key
        FROM pg_catalog.jsonb_array_elements_text(p_request->'metricKeys')
    ) k;
  IF pg_catalog.cardinality(v_metric_keys) <>
     (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_array_elements(p_request->'metricKeys')) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='duplicate metric keys are not allowed';
  END IF;

  SELECT pg_catalog.count(*)::integer
    INTO v_unknown_keys
    FROM pg_catalog.unnest(v_metric_keys) AS k(key)
   WHERE k.key <> 'cashflow.schedule';

  v_wants_schedule := 'cashflow.schedule' = ANY(v_metric_keys);

  IF pg_catalog.jsonb_typeof(p_request->'period') IS DISTINCT FROM 'object'
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_object_keys(p_request->'period') AS k(key)
        WHERE k.key NOT IN ('from','to')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='period must contain only from and to dates';
  END IF;

  BEGIN
    v_period_from := (p_request->'period'->>'from')::date;
    v_period_to := (p_request->'period'->>'to')::date;
    v_as_of := (p_request->>'asOf')::timestamptz;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='period and asOf must be valid ISO date/time values';
  END;

  IF v_period_from IS NULL OR v_period_to IS NULL OR v_as_of IS NULL
     OR v_period_from > v_period_to THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid intelligence aggregate period';
  END IF;
  v_as_of_date := (v_as_of AT TIME ZONE 'UTC')::date;
  IF v_as_of > v_now + interval '1 minute'
     OR v_period_from < v_as_of_date
     OR v_period_to > v_as_of_date + 90 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='cashflow period must begin on/after asOf and end within 90 days';
  END IF;

  v_currency := nullif(pg_catalog.upper(pg_catalog.btrim(coalesce(p_request->>'currency',''))),'');
  IF v_currency IS NOT NULL AND v_currency !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='currency must be a three-letter ISO code';
  END IF;
  v_period := pg_catalog.jsonb_build_object('from',v_period_from::text,'to',v_period_to::text);

  IF v_unknown_keys > 0 THEN
    v_status := 'PARTIAL';
    v_warnings := v_warnings || pg_catalog.jsonb_build_array(
      'One or more requested metric keys are not implemented by this aggregate slice.'
    );
  END IF;

  IF v_wants_schedule THEN
    -- Any outstanding invoice with no due date or an invalid currency makes the
    -- projection incomplete. Never silently omit it and publish a partial forecast.
    WITH paid AS (
      SELECT p.invoice_id, pg_catalog.sum(p.amount)::numeric(15,2) AS paid_amount
        FROM public.customer_payments p
       WHERE p.organization_id=v_org
         AND p.paid_at<=v_as_of
       GROUP BY p.invoice_id
    )
    SELECT pg_catalog.count(*)::integer
      INTO v_unresolved_rows
      FROM public.customer_invoices i
      LEFT JOIN paid p ON p.invoice_id=i.id
     WHERE i.organization_id=v_org
       AND i.status IN ('issued','partially_paid')
       AND i.issued_at<=v_as_of
       AND i.total_amount > coalesce(p.paid_amount,0)
       AND (v_currency IS NULL OR pg_catalog.upper(i.currency)=v_currency)
       AND (
         i.due_at IS NULL
         OR pg_catalog.upper(coalesce(i.currency,'')) !~ '^[A-Z]{3}$'
       );

    IF v_unresolved_rows > 0 THEN
      v_completeness := 'PARTIAL';
      v_quality := 'WARNINGS';
      v_status := 'PARTIAL';
      v_warnings := v_warnings || pg_catalog.jsonb_build_array(
        'Cashflow schedule withheld: at least one outstanding invoice has no valid due date or currency.'
      );
    ELSE
      WITH paid AS (
        SELECT p.invoice_id,
               pg_catalog.sum(p.amount)::numeric(15,2) AS paid_amount,
               pg_catalog.array_agg('payment:'||p.id::text ORDER BY p.paid_at,p.id) AS evidence_ids
          FROM public.customer_payments p
         WHERE p.organization_id=v_org
           AND p.paid_at<=v_as_of
         GROUP BY p.invoice_id
      ),
      scheduled AS (
        SELECT i.id,i.created_at,i.due_at,i.currency,
               greatest(i.total_amount-coalesce(p.paid_amount,0),0)::numeric(15,2) AS outstanding,
               coalesce(p.evidence_ids,ARRAY[]::text[]) AS payment_evidence_ids
          FROM public.customer_invoices i
          LEFT JOIN paid p ON p.invoice_id=i.id
         WHERE i.organization_id=v_org
           AND i.status IN ('issued','partially_paid')
           AND i.issued_at<=v_as_of
           AND i.total_amount > coalesce(p.paid_amount,0)
           AND (v_currency IS NULL OR pg_catalog.upper(i.currency)=v_currency)
           AND (i.due_at AT TIME ZONE 'UTC')::date BETWEEN v_period_from AND v_period_to
      )
      SELECT coalesce(
        pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'id',s.id::text,
            'direction','INFLOW',
            'dueDate',(s.due_at AT TIME ZONE 'UTC')::date::text,
            'amount',pg_catalog.jsonb_build_object(
              'id','metric:'||s.id::text,
              'key','receivables.outstanding',
              'value',s.outstanding,
              'unit','CURRENCY',
              'currency',s.currency,
              'status','VERIFIED',
              'completeness','COMPLETE',
              'quality','ACCEPTABLE',
              'period',v_period,
              'asOf',v_as_of,
              'lineage',pg_catalog.jsonb_build_object(
                'evidenceIds',pg_catalog.array_prepend('invoice:'||s.id::text,s.payment_evidence_ids),
                'calculatedAt',v_now,
                'formulaId','nasr1.receivables-outstanding',
                'formulaVersion','1',
                'transformations',pg_catalog.jsonb_build_array('invoice total minus recorded same-tenant payments')
              ),
              'warnings','[]'::jsonb
            )
          ) ORDER BY s.due_at,s.id
        ),
        '[]'::jsonb
      )
        INTO v_entries
        FROM scheduled s;

      WITH paid AS (
        SELECT p.invoice_id,
               pg_catalog.sum(p.amount)::numeric(15,2) AS paid_amount,
               pg_catalog.array_agg('payment:'||p.id::text ORDER BY p.paid_at,p.id) AS evidence_ids
          FROM public.customer_payments p
         WHERE p.organization_id=v_org
           AND p.paid_at<=v_as_of
         GROUP BY p.invoice_id
      ),
      scheduled AS (
        SELECT i.id,i.created_at,i.due_at,i.currency,
               greatest(i.total_amount-coalesce(p.paid_amount,0),0)::numeric(15,2) AS outstanding,
               coalesce(p.evidence_ids,ARRAY[]::text[]) AS payment_evidence_ids
          FROM public.customer_invoices i
          LEFT JOIN paid p ON p.invoice_id=i.id
         WHERE i.organization_id=v_org
           AND i.status IN ('issued','partially_paid')
           AND i.issued_at<=v_as_of
           AND i.total_amount > coalesce(p.paid_amount,0)
           AND (v_currency IS NULL OR pg_catalog.upper(i.currency)=v_currency)
           AND (i.due_at AT TIME ZONE 'UTC')::date BETWEEN v_period_from AND v_period_to
      )
      SELECT coalesce(
        pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'id','metric:cashflow.expected_collections:'||g.currency,
            'key','cashflow.expected_collections',
            'value',g.total_outstanding,
            'unit','CURRENCY',
            'currency',g.currency,
            'status','VERIFIED',
            'completeness','COMPLETE',
            'quality','ACCEPTABLE',
            'period',v_period,
            'asOf',v_as_of,
            'lineage',pg_catalog.jsonb_build_object(
              'evidenceIds',g.evidence_ids,
              'calculatedAt',v_now,
              'formulaId','nasr1.receivables-outstanding',
              'formulaVersion','1',
              'transformations',pg_catalog.jsonb_build_array('sum of scheduled invoice balances after recorded payments')
            ),
            'warnings','[]'::jsonb
          ) ORDER BY g.currency
        ),
        '[]'::jsonb
      )
        INTO v_metrics
        FROM (
          SELECT s.currency,
                 pg_catalog.sum(s.outstanding)::numeric(15,2) AS total_outstanding,
                 (
                   SELECT pg_catalog.array_agg(DISTINCT evidence_id ORDER BY evidence_id)
                     FROM scheduled evidence_schedule
                     CROSS JOIN LATERAL pg_catalog.unnest(
                       pg_catalog.array_prepend(
                         'invoice:'||evidence_schedule.id::text,
                         evidence_schedule.payment_evidence_ids
                       )
                     ) AS evidence_id
                    WHERE evidence_schedule.currency=s.currency
                 ) AS evidence_ids
            FROM scheduled s
           GROUP BY s.currency
        ) g;

      WITH paid AS (
        SELECT p.invoice_id
          FROM public.customer_payments p
         WHERE p.organization_id=v_org
      ),
      scheduled_ids AS (
        SELECT i.id
          FROM public.customer_invoices i
         WHERE i.organization_id=v_org
           AND i.status IN ('issued','partially_paid')
           AND i.issued_at<=v_as_of
           AND i.total_amount > coalesce((
             SELECT pg_catalog.sum(p2.amount)
               FROM public.customer_payments p2
              WHERE p2.organization_id=v_org AND p2.invoice_id=i.id AND p2.paid_at<=v_as_of
           ),0)
           AND (v_currency IS NULL OR pg_catalog.upper(i.currency)=v_currency)
           AND (i.due_at AT TIME ZONE 'UTC')::date BETWEEN v_period_from AND v_period_to
      ),
      evidence AS (
        SELECT 'invoice:'||i.id::text AS id,
               pg_catalog.jsonb_build_object(
                 'id','invoice:'||i.id::text,
                 'source',pg_catalog.jsonb_build_object('kind','TABLE','name','customer_invoices','recordId',i.id::text),
                 'sourceTimestamp',i.issued_at,
                 'asOf',v_as_of,
                 'period',v_period,
                 'currency',i.currency,
                 'status','VERIFIED',
                 'completeness','COMPLETE',
                 'quality','ACCEPTABLE',
                 'warnings','[]'::jsonb
               ) AS payload
          FROM public.customer_invoices i
          JOIN scheduled_ids s ON s.id=i.id
        UNION ALL
        SELECT 'payment:'||p.id::text AS id,
               pg_catalog.jsonb_build_object(
                 'id','payment:'||p.id::text,
                 'source',pg_catalog.jsonb_build_object('kind','TABLE','name','customer_payments','recordId',p.id::text),
                 'sourceTimestamp',p.paid_at,
                 'asOf',v_as_of,
                 'period',v_period,
                 'currency',i.currency,
                 'status','VERIFIED',
                 'completeness','COMPLETE',
                 'quality','ACCEPTABLE',
                 'warnings','[]'::jsonb
               ) AS payload
          FROM public.customer_payments p
          JOIN public.customer_invoices i ON i.id=p.invoice_id AND i.organization_id=p.organization_id
          JOIN scheduled_ids s ON s.id=i.id
         WHERE p.organization_id=v_org AND p.paid_at<=v_as_of
      )
      SELECT coalesce(pg_catalog.jsonb_agg(e.payload ORDER BY e.id),'[]'::jsonb)
        INTO v_evidence
        FROM evidence e;
    END IF;

    v_schedule := pg_catalog.jsonb_build_object(
      'status',CASE WHEN v_unresolved_rows>0 THEN 'NEEDS_REVIEW' ELSE 'VERIFIED' END,
      'completeness',CASE WHEN v_unresolved_rows>0 THEN 'PARTIAL' ELSE 'COMPLETE' END,
      'quality',CASE WHEN v_unresolved_rows>0 THEN 'WARNINGS' ELSE 'ACCEPTABLE' END,
      'entries',CASE WHEN v_unresolved_rows>0 THEN '[]'::jsonb ELSE v_entries END,
      'warnings',CASE WHEN v_unresolved_rows>0
        THEN pg_catalog.jsonb_build_array('At least one outstanding invoice could not be placed on a verified due-date schedule.')
        ELSE '[]'::jsonb END
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'status',v_status,
    'requestId',v_request_id,
    'asOf',v_as_of,
    'period',v_period,
    'currency',v_currency,
    'authorization',pg_catalog.jsonb_build_object(
      'tenantScope','SERVER_RESOLVED_AUTHENTICATED_TENANT',
      'effectiveRole',v_role,
      'capabilities',pg_catalog.jsonb_build_array('can_manage_finance')
    ),
    'sourceTables',pg_catalog.jsonb_build_array('customer_invoices','customer_payments'),
    'evidenceRecords',v_evidence,
    'metrics',v_metrics,
    'formulaVersions',pg_catalog.jsonb_build_array('nasr1.receivables-outstanding:1'),
    'completeness',v_completeness,
    'quality',v_quality,
    'warnings',v_warnings,
    'errors','[]'::jsonb,
    'sqlState',NULL,
    'sideEffects','NONE',
    'cashflowSchedule',v_schedule
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_intelligence_aggregate(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_intelligence_aggregate(jsonb) TO authenticated;
COMMENT ON FUNCTION public.get_intelligence_aggregate(jsonb) IS
  'Read-only finance-role, server-tenant-derived cashflow aggregate. Returns only scheduled receivables backed by same-tenant invoice/payment rows; withholds the whole schedule if any open invoice lacks a due date or valid currency. Unsupported requested metrics are explicitly PARTIAL.';

-- SOURCE: 20261031020000_decision_outcome_persistence.sql
CREATE TABLE IF NOT EXISTS public.decision_outcomes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  candidate_id text NOT NULL CHECK (char_length(btrim(candidate_id)) BETWEEN 1 AND 150),
  rule_id text NOT NULL CHECK (char_length(btrim(rule_id)) BETWEEN 1 AND 150),
  rule_version text NOT NULL CHECK (char_length(btrim(rule_version)) BETWEEN 1 AND 80),
  state text NOT NULL CHECK (state IN ('PROPOSED','IN_REVIEW','APPROVED','REJECTED','ASSIGNED','EXECUTING','EXECUTED','MEASURED')),
  version integer NOT NULL DEFAULT 1 CHECK (version > 0),
  proposed_by_profile_id uuid NOT NULL REFERENCES public.profiles(id),
  owner_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  expected_outcome text NOT NULL CHECK (char_length(btrim(expected_outcome)) BETWEEN 1 AND 2000),
  reason text,
  approved_at timestamptz,
  approved_by_profile_id uuid REFERENCES public.profiles(id),
  assigned_at timestamptz,
  executed_at timestamptz,
  measured_outcome jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,candidate_id)
);
GRANT ALL ON TABLE public."decision_outcomes" TO service_role;
CREATE TABLE IF NOT EXISTS public.decision_outcome_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  outcome_id uuid NOT NULL REFERENCES public.decision_outcomes(id) ON DELETE CASCADE,
  event_id text NOT NULL CHECK (char_length(btrim(event_id)) BETWEEN 1 AND 100),
  event_type text NOT NULL CHECK (event_type IN ('CREATE','SUBMIT_FOR_REVIEW','APPROVE','REJECT','ASSIGN','START_EXECUTION','COMPLETE_EXECUTION','MEASURE')),
  version_after integer NOT NULL CHECK (version_after > 0),
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id),
  actor_role text NOT NULL,
  idempotency_key text NOT NULL CHECK (char_length(btrim(idempotency_key)) BETWEEN 1 AND 100),
  command_payload jsonb NOT NULL CHECK (jsonb_typeof(command_payload)='object'),
  result_snapshot jsonb NOT NULL CHECK (jsonb_typeof(result_snapshot)='object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,event_id),
  UNIQUE (outcome_id,version_after)
);
GRANT ALL ON TABLE public."decision_outcome_events" TO service_role;
CREATE INDEX IF NOT EXISTS decision_outcomes_org_updated_idx
  ON public.decision_outcomes(organization_id,updated_at DESC,id DESC);
CREATE INDEX IF NOT EXISTS decision_outcome_events_history_idx
  ON public.decision_outcome_events(organization_id,outcome_id,version_after);
ALTER TABLE public.decision_outcomes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.decision_outcome_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.decision_outcomes,public.decision_outcome_events FROM PUBLIC,anon,authenticated;
GRANT ALL ON TABLE public.decision_outcomes,public.decision_outcome_events TO service_role;
CREATE OR REPLACE FUNCTION public._decision_outcome_snapshot(p_organization_id uuid,p_outcome_id uuid)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'id',o.id::text,
    'candidateId',o.candidate_id,
    'ruleId',o.rule_id,
    'ruleVersion',o.rule_version,
    'state',o.state,
    'version',o.version,
    'proposedBy',pg_catalog.jsonb_build_object('id',o.proposed_by_profile_id::text),
    'owner',pg_catalog.jsonb_build_object(
      'id',o.owner_profile_id::text,
      'label',coalesce(owner.full_name,'غير معيّن')
    ),
    'expectedOutcome',o.expected_outcome,
    'reason',o.reason,
    'createdAt',o.created_at,
    'updatedAt',o.updated_at,
    'approvedAt',o.approved_at,
    'approvedBy',o.approved_by_profile_id::text,
    'assignedAt',o.assigned_at,
    'executedAt',o.executed_at,
    'measuredOutcome',o.measured_outcome,
    'eventCount',(SELECT pg_catalog.count(*)::integer FROM public.decision_outcome_events e WHERE e.organization_id=o.organization_id AND e.outcome_id=o.id),
    'history',coalesce((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',e.event_id,
          'type',e.event_type,
          'version',e.version_after,
          'actor',pg_catalog.jsonb_build_object('id',e.actor_profile_id::text,'role',e.actor_role),
          'at',e.created_at,
          'reason',e.command_payload->>'reason',
          'owner',e.command_payload->>'ownerProfileId',
          'idempotencyKey',e.idempotency_key
        ) ORDER BY e.version_after
      )
      FROM public.decision_outcome_events e
      WHERE e.organization_id=o.organization_id AND e.outcome_id=o.id
    ),'[]'::jsonb)
  )
  FROM public.decision_outcomes o
  LEFT JOIN public.profiles owner ON owner.id=o.owner_profile_id AND owner.organization_id=o.organization_id
  WHERE o.organization_id=p_organization_id AND o.id=p_outcome_id;
$function$;
REVOKE ALL ON FUNCTION public._decision_outcome_snapshot(uuid,uuid) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.create_decision_outcome_proposal(
  p_candidate_id text,
  p_rule_id text,
  p_rule_version text,
  p_owner_profile_id uuid,
  p_expected_outcome text,
  p_reason text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_role text;
  v_outcome_id uuid;
  v_payload jsonb;
  v_existing_actor uuid;
  v_existing_payload jsonb;
  v_existing_snapshot jsonb;
  v_snapshot jsonb;
  v_result jsonb;
BEGIN
  IF NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to propose a decision outcome';
  END IF;

  SELECT p.id,p.organization_id,r.role
    INTO v_actor,v_org,v_role
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active
     AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;

  IF v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required';
  END IF;
  IF p_candidate_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_candidate_id)) NOT BETWEEN 1 AND 150
     OR p_rule_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_rule_id)) NOT BETWEEN 1 AND 150
     OR p_rule_version IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_rule_version)) NOT BETWEEN 1 AND 80
     OR p_expected_outcome IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_expected_outcome)) NOT BETWEEN 1 AND 2000
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid decision proposal payload';
  END IF;
  IF p_reason IS NOT NULL AND pg_catalog.char_length(pg_catalog.btrim(p_reason))>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='decision proposal reason is too long';
  END IF;

  v_payload:=pg_catalog.jsonb_build_object(
    'command','CREATE','candidateId',pg_catalog.btrim(p_candidate_id),
    'ruleId',pg_catalog.btrim(p_rule_id),'ruleVersion',pg_catalog.btrim(p_rule_version),
    'ownerProfileId',p_owner_profile_id::text,'expectedOutcome',pg_catalog.btrim(p_expected_outcome),
    'reason',nullif(pg_catalog.btrim(coalesce(p_reason,'')),'')
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':'||p_idempotency_key,0));

  SELECT e.actor_profile_id,e.command_payload,e.result_snapshot
    INTO v_existing_actor,v_existing_payload,v_existing_snapshot
    FROM public.decision_outcome_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key;
  IF FOUND THEN
    IF v_existing_actor<>v_actor OR v_existing_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='decision outcome idempotency key payload conflict';
    END IF;
    RETURN v_existing_snapshot||pg_catalog.jsonb_build_object('duplicate',true);
  END IF;

  IF EXISTS (SELECT 1 FROM public.decision_outcomes o WHERE o.organization_id=v_org AND o.candidate_id=pg_catalog.btrim(p_candidate_id)) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='decision candidate already has an outcome';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
     WHERE p.id=p_owner_profile_id AND p.organization_id=v_org AND p.is_active
       AND r.role IN ('admin','manager','staff','accountant','warehouse','purchasing','sales')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision owner must be an active same-organization staff profile';
  END IF;

  INSERT INTO public.decision_outcomes(
    organization_id,candidate_id,rule_id,rule_version,state,version,
    proposed_by_profile_id,owner_profile_id,expected_outcome,reason
  ) VALUES (
    v_org,pg_catalog.btrim(p_candidate_id),pg_catalog.btrim(p_rule_id),pg_catalog.btrim(p_rule_version),
    'PROPOSED',1,v_actor,p_owner_profile_id,pg_catalog.btrim(p_expected_outcome),
    nullif(pg_catalog.btrim(coalesce(p_reason,'')),'')
  ) RETURNING id INTO v_outcome_id;

  v_snapshot:=public._decision_outcome_snapshot(v_org,v_outcome_id);
  v_result:=pg_catalog.jsonb_build_object('ok',true,'duplicate',false,'outcome',v_snapshot);
  INSERT INTO public.decision_outcome_events(
    organization_id,outcome_id,event_id,event_type,version_after,actor_profile_id,actor_role,
    idempotency_key,command_payload,result_snapshot
  ) VALUES (
    v_org,v_outcome_id,pg_catalog.gen_random_uuid()::text,'CREATE',1,v_actor,v_role,
    p_idempotency_key,v_payload,v_result
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'decision_outcome.proposed','decision_outcome',v_outcome_id,NULL,v_snapshot);
  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.command_decision_outcome(
  p_outcome_id uuid,
  p_event_id text,
  p_idempotency_key text,
  p_expected_version integer,
  p_event_type text,
  p_reason text DEFAULT NULL,
  p_owner_profile_id uuid DEFAULT NULL,
  p_measured_outcome jsonb DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_role text;
  v_state text;
  v_version integer;
  v_old_snapshot jsonb;
  v_new_snapshot jsonb;
  v_result jsonb;
  v_payload jsonb;
  v_existing_actor uuid;
  v_existing_payload jsonb;
  v_existing_snapshot jsonb;
  v_next_state text;
  v_owner uuid;
  v_approved_at timestamptz;
  v_approved_by uuid;
  v_assigned_at timestamptz;
  v_executed_at timestamptz;
  v_measured jsonb;
  v_as_of timestamptz;
  v_measured_at timestamptz;
  v_period_from date;
  v_period_to date;
  v_currency text;
  v_metric_key text;
  v_value numeric(18,2);
  v_evidence_ids text[];
  v_expected_evidence_ids text[];
  v_expected_total numeric(18,2);
  v_unresolved integer;
  v_invoice_count integer;
  v_event_count integer;
BEGIN
  IF NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to update a decision outcome';
  END IF;
  SELECT p.id,p.organization_id,r.role
    INTO v_actor,v_org,v_role
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active
     AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;
  IF v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required';
  END IF;
  IF p_outcome_id IS NULL OR p_event_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_event_id)) NOT BETWEEN 1 AND 100
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100
     OR p_expected_version IS NULL OR p_expected_version<1
     OR p_event_type NOT IN ('SUBMIT_FOR_REVIEW','APPROVE','REJECT','ASSIGN','START_EXECUTION','COMPLETE_EXECUTION','MEASURE') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid decision outcome command';
  END IF;
  v_payload:=pg_catalog.jsonb_build_object(
    'outcomeId',p_outcome_id::text,'eventType',p_event_type,'expectedVersion',p_expected_version,
    'reason',nullif(pg_catalog.btrim(coalesce(p_reason,'')),''),
    'ownerProfileId',p_owner_profile_id::text,'measuredOutcome',p_measured_outcome
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':'||p_idempotency_key,0));

  SELECT e.actor_profile_id,e.command_payload,e.result_snapshot
    INTO v_existing_actor,v_existing_payload,v_existing_snapshot
    FROM public.decision_outcome_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key;
  IF FOUND THEN
    IF v_existing_actor<>v_actor OR v_existing_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='decision outcome idempotency key payload conflict';
    END IF;
    RETURN v_existing_snapshot||pg_catalog.jsonb_build_object('duplicate',true);
  END IF;
  IF EXISTS (SELECT 1 FROM public.decision_outcome_events e WHERE e.organization_id=v_org AND e.event_id=p_event_id) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='decision outcome event id already exists';
  END IF;

  SELECT o.state,o.version,o.owner_profile_id,o.approved_at,o.approved_by_profile_id,o.assigned_at,o.executed_at,o.measured_outcome
    INTO v_state,v_version,v_owner,v_approved_at,v_approved_by,v_assigned_at,v_executed_at,v_measured
    FROM public.decision_outcomes o
   WHERE o.organization_id=v_org AND o.id=p_outcome_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision outcome is unavailable in the active organization';
  END IF;
  IF v_version<>p_expected_version THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='decision outcome version conflict; reload before retrying';
  END IF;

  v_next_state:=CASE
    WHEN v_state='PROPOSED' AND p_event_type='SUBMIT_FOR_REVIEW' THEN 'IN_REVIEW'
    WHEN v_state='IN_REVIEW' AND p_event_type='APPROVE' THEN 'APPROVED'
    WHEN v_state='IN_REVIEW' AND p_event_type='REJECT' THEN 'REJECTED'
    WHEN v_state='APPROVED' AND p_event_type='ASSIGN' THEN 'ASSIGNED'
    WHEN v_state='ASSIGNED' AND p_event_type='START_EXECUTION' THEN 'EXECUTING'
    WHEN v_state='EXECUTING' AND p_event_type='COMPLETE_EXECUTION' THEN 'EXECUTED'
    WHEN v_state='EXECUTED' AND p_event_type='MEASURE' THEN 'MEASURED'
    ELSE NULL
  END;
  IF v_next_state IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid decision outcome state transition';
  END IF;
  IF p_event_type IN ('APPROVE','REJECT') AND nullif(pg_catalog.btrim(coalesce(p_reason,'')),'') IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='approval or rejection reason is required';
  END IF;
  IF p_reason IS NOT NULL AND pg_catalog.char_length(pg_catalog.btrim(p_reason))>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='decision outcome reason is too long';
  END IF;

  IF p_event_type='ASSIGN' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id=p.id
       WHERE p.id=p_owner_profile_id AND p.organization_id=v_org AND p.is_active
         AND r.role IN ('admin','manager','staff','accountant','warehouse','purchasing','sales')
    ) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision owner must be an active same-organization staff profile';
    END IF;
    v_owner:=p_owner_profile_id;
    v_assigned_at:=pg_catalog.now();
  ELSIF p_owner_profile_id IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='owner can only change during assignment';
  END IF;

  IF p_event_type='APPROVE' THEN
    v_approved_at:=pg_catalog.now();
    v_approved_by:=v_actor;
  END IF;
  IF p_event_type='COMPLETE_EXECUTION' THEN
    v_executed_at:=pg_catalog.now();
  END IF;

  IF p_event_type='MEASURE' THEN
    IF p_measured_outcome IS NULL OR pg_catalog.jsonb_typeof(p_measured_outcome) IS DISTINCT FROM 'object'
       OR EXISTS (
         SELECT 1 FROM pg_catalog.jsonb_object_keys(p_measured_outcome) k(key)
          WHERE k.key NOT IN ('metricKey','value','unit','currency','status','completeness','quality','period','asOf','formulaId','formulaVersion','measuredAt','evidenceIds')
       ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measured outcome payload is invalid';
    END IF;
    IF pg_catalog.jsonb_typeof(p_measured_outcome->'value') IS DISTINCT FROM 'number'
       OR p_measured_outcome->>'unit'<>'CURRENCY'
       OR p_measured_outcome->>'status'<>'VERIFIED'
       OR p_measured_outcome->>'completeness'<>'COMPLETE'
       OR p_measured_outcome->>'quality'<>'ACCEPTABLE'
       OR p_measured_outcome->>'formulaId'<>'nasr1.receivables-outstanding'
       OR p_measured_outcome->>'formulaVersion'<>'1'
       OR p_measured_outcome->>'metricKey' NOT IN ('receivables.outstanding','cashflow.expected_collections')
       OR coalesce(p_measured_outcome->>'currency','') !~ '^[A-Z]{3}$'
       OR pg_catalog.jsonb_typeof(p_measured_outcome->'period') IS DISTINCT FROM 'object'
       OR pg_catalog.jsonb_typeof(p_measured_outcome->'evidenceIds') IS DISTINCT FROM 'array'
       OR pg_catalog.jsonb_array_length(p_measured_outcome->'evidenceIds') NOT BETWEEN 1 AND 500
       OR EXISTS (
         SELECT 1 FROM pg_catalog.jsonb_array_elements(p_measured_outcome->'evidenceIds') e(value)
          WHERE pg_catalog.jsonb_typeof(e.value) IS DISTINCT FROM 'string'
             OR pg_catalog.btrim(e.value#>>'{}')=''
       ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measured outcome must be verified, complete, formula-scoped currency evidence';
    END IF;
    BEGIN
      v_as_of:=(p_measured_outcome->>'asOf')::timestamptz;
      v_measured_at:=(p_measured_outcome->>'measuredAt')::timestamptz;
      v_period_from:=(p_measured_outcome->'period'->>'from')::date;
      v_period_to:=(p_measured_outcome->'period'->>'to')::date;
      v_value:=(p_measured_outcome->>'value')::numeric;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measured outcome has invalid dates or value';
    END;
    v_currency:=p_measured_outcome->>'currency';
    v_metric_key:=p_measured_outcome->>'metricKey';
    IF v_as_of IS NULL OR v_measured_at IS NULL OR v_period_from IS NULL OR v_period_to IS NULL
       OR v_period_from>v_period_to OR v_as_of>pg_catalog.now()+interval '1 minute'
       OR v_measured_at<v_as_of OR v_measured_at>pg_catalog.now()+interval '1 minute'
       OR v_value<0 OR v_value::text IN ('NaN','Infinity','-Infinity') THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measured outcome time, period or amount is outside the valid scope';
    END IF;
    SELECT pg_catalog.array_agg(e.value#>>'{}' ORDER BY e.value#>>'{}')
      INTO v_evidence_ids
      FROM pg_catalog.jsonb_array_elements(p_measured_outcome->'evidenceIds') e(value);
    IF pg_catalog.cardinality(v_evidence_ids)<>(SELECT pg_catalog.count(DISTINCT x) FROM pg_catalog.unnest(v_evidence_ids) x) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measured outcome evidence IDs must be unique';
    END IF;

    SELECT pg_catalog.count(*)::integer INTO v_unresolved
      FROM public.customer_invoices i
     WHERE i.organization_id=v_org
       AND i.status IN ('issued','partially_paid')
       AND i.issued_at<=v_as_of
       AND pg_catalog.upper(i.currency)=v_currency
       AND i.total_amount>coalesce((
         SELECT pg_catalog.sum(p.amount) FROM public.customer_payments p
          WHERE p.organization_id=v_org AND p.invoice_id=i.id AND p.paid_at<=v_as_of
       ),0)
       AND (i.due_at IS NULL OR pg_catalog.upper(coalesce(i.currency,'')) !~ '^[A-Z]{3}$');
    IF v_unresolved>0 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measurement blocked by incomplete same-currency receivable coverage';
    END IF;

    WITH scoped AS (
      SELECT i.id,i.total_amount,
             coalesce((
               SELECT pg_catalog.sum(p.amount) FROM public.customer_payments p
                WHERE p.organization_id=v_org AND p.invoice_id=i.id AND p.paid_at<=v_as_of
             ),0) AS paid_amount
        FROM public.customer_invoices i
       WHERE i.organization_id=v_org
         AND i.status IN ('issued','partially_paid')
         AND i.issued_at<=v_as_of
         AND pg_catalog.upper(i.currency)=v_currency
         AND (i.due_at AT TIME ZONE 'UTC')::date BETWEEN v_period_from AND v_period_to
         AND i.total_amount>coalesce((
           SELECT pg_catalog.sum(p.amount) FROM public.customer_payments p
            WHERE p.organization_id=v_org AND p.invoice_id=i.id AND p.paid_at<=v_as_of
         ),0)
    ), expected_ids AS (
      SELECT 'invoice:'||s.id::text AS evidence_id FROM scoped s
      UNION ALL
      SELECT 'payment:'||p.id::text
        FROM public.customer_payments p
        JOIN scoped s ON s.id=p.invoice_id
       WHERE p.organization_id=v_org AND p.paid_at<=v_as_of
    )
    SELECT
      (SELECT pg_catalog.array_agg(evidence_id ORDER BY evidence_id) FROM expected_ids),
      (SELECT pg_catalog.sum(greatest(total_amount-paid_amount,0))::numeric(18,2) FROM scoped),
      (SELECT pg_catalog.count(*)::integer FROM scoped)
      INTO v_expected_evidence_ids,v_expected_total,v_invoice_count;
    IF v_invoice_count=0 OR v_expected_evidence_ids IS DISTINCT FROM v_evidence_ids THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measurement evidence does not cover the complete same-tenant invoice/payment source set';
    END IF;
    IF v_expected_total IS DISTINCT FROM v_value THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measured amount does not match the source-derived receivables total';
    END IF;
    v_measured:=p_measured_outcome;
  ELSIF p_measured_outcome IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measured outcome is only accepted by the MEASURE command';
  END IF;

  v_old_snapshot:=public._decision_outcome_snapshot(v_org,p_outcome_id);
  UPDATE public.decision_outcomes
     SET state=v_next_state,
         version=v_version+1,
         owner_profile_id=v_owner,
         reason=coalesce(nullif(pg_catalog.btrim(coalesce(p_reason,'')),''),reason),
         approved_at=v_approved_at,
         approved_by_profile_id=v_approved_by,
         assigned_at=v_assigned_at,
         executed_at=v_executed_at,
         measured_outcome=v_measured,
         updated_at=pg_catalog.now()
   WHERE organization_id=v_org AND id=p_outcome_id;

  v_new_snapshot:=public._decision_outcome_snapshot(v_org,p_outcome_id);
  v_result:=pg_catalog.jsonb_build_object('ok',true,'duplicate',false,'outcome',v_new_snapshot);
  INSERT INTO public.decision_outcome_events(
    organization_id,outcome_id,event_id,event_type,version_after,actor_profile_id,actor_role,
    idempotency_key,command_payload,result_snapshot
  ) VALUES (
    v_org,p_outcome_id,p_event_id,p_event_type,v_version+1,v_actor,v_role,
    p_idempotency_key,v_payload,v_result
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'decision_outcome.'||pg_catalog.lower(p_event_type),'decision_outcome',p_outcome_id,v_old_snapshot,v_new_snapshot);
  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_decision_outcomes(p_limit integer DEFAULT 50,p_offset integer DEFAULT 0)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_items jsonb;
  v_total integer;
BEGIN
  IF NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read decision outcomes';
  END IF;
  SELECT p.id,p.organization_id INTO v_actor,v_org
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.auth_user_id=auth.uid() AND p.is_active AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 5000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='decision outcome pagination is invalid';
  END IF;
  SELECT pg_catalog.count(*)::integer INTO v_total
    FROM public.decision_outcomes o WHERE o.organization_id=v_org;
  SELECT coalesce(pg_catalog.jsonb_agg(page.snapshot ORDER BY page.updated_at DESC,page.id DESC),'[]'::jsonb)
    INTO v_items
    FROM (
      SELECT o.id,o.updated_at,public._decision_outcome_snapshot(v_org,o.id) AS snapshot
        FROM public.decision_outcomes o
       WHERE o.organization_id=v_org
       ORDER BY o.updated_at DESC,o.id DESC
       LIMIT p_limit OFFSET p_offset
    ) page;
  RETURN pg_catalog.jsonb_build_object('items',v_items,'total',v_total,'limit',p_limit,'offset',p_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_decision_outcome_proposal(text,text,text,uuid,text,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.command_decision_outcome(uuid,text,text,integer,text,text,uuid,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_decision_outcomes(integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_decision_outcome_proposal(text,text,text,uuid,text,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.command_decision_outcome(uuid,text,text,integer,text,text,uuid,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_decision_outcomes(integer,integer) TO authenticated;
COMMENT ON FUNCTION public.create_decision_outcome_proposal(text,text,text,uuid,text,text,text) IS
  'Creates a tenant-scoped decision proposal with atomic idempotency, owner validation and immutable event/audit snapshots.';
COMMENT ON FUNCTION public.command_decision_outcome(uuid,text,text,integer,text,text,uuid,jsonb) IS
  'Executes versioned decision state transitions atomically; MEASURE is limited to full, verified, same-tenant receivables evidence.';
COMMENT ON FUNCTION public.fetch_decision_outcomes(integer,integer) IS
  'Reads only authenticated finance-organization decision outcomes; direct table access is revoked.';
NOTIFY pgrst, 'reload schema';
