-- SOURCE: 20261019130000_product_price_grid_actual_price_tables.sql
CREATE OR REPLACE FUNCTION public.get_admin_product_price_grid()
RETURNS TABLE (
  id uuid, name text, item_code text, unit text, is_active boolean, base_price numeric,
  price_wholesale_of_wholesale numeric, price_wholesale numeric, price_retail numeric
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid := public.current_organization_id();
  v_profile_id uuid := public.current_profile_id();
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p
    JOIN public.user_roles AS r ON r.profile_id=p.id
    WHERE p.id=v_profile_id AND p.organization_id=v_organization_id
      AND p.auth_user_id=auth.uid() AND p.is_active=true AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='Price grid reads require an active admin or manager in this organization';
  END IF;
  RETURN QUERY
  SELECT p.id,p.name,p.item_code,p.unit,(p.status='active'),p.base_price,
    coalesce((SELECT pp.price FROM public.product_prices AS pp WHERE pp.product_id=p.id AND pp.tier='vip' AND pp.is_active ORDER BY pp.min_quantity ASC LIMIT 1),p.base_price),
    coalesce((SELECT pp.price FROM public.product_prices AS pp WHERE pp.product_id=p.id AND pp.tier='wholesale' AND pp.is_active ORDER BY pp.min_quantity ASC LIMIT 1),p.wholesale_price),
    coalesce((SELECT pp.price FROM public.product_prices AS pp WHERE pp.product_id=p.id AND pp.tier='retail' AND pp.is_active ORDER BY pp.min_quantity ASC LIMIT 1),p.retail_price)
  FROM public.products AS p
  WHERE p.organization_id=v_organization_id
  ORDER BY p.name,p.item_code,p.id;
END
$function$;
CREATE OR REPLACE FUNCTION public.save_product_price_grid(p_changes jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid:=public.current_organization_id();
  v_profile_id uuid:=public.current_profile_id();
  v_item jsonb;
  v_product_id uuid;
  v_product public.products%ROWTYPE;
  v_old_base numeric; v_old_vip numeric; v_old_wholesale numeric; v_old_retail numeric;
  v_expected_base numeric; v_expected_vip numeric; v_expected_wholesale numeric; v_expected_retail numeric;
  v_new_base numeric; v_new_vip numeric; v_new_wholesale numeric; v_new_retail numeric;
  v_vip_min integer; v_wholesale_min integer; v_retail_min integer;
  v_vip_found boolean; v_wholesale_found boolean; v_retail_found boolean;
  v_old jsonb; v_new jsonb;
  v_count integer:=0;
  v_ids uuid[]:=ARRAY[]::uuid[];
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p JOIN public.user_roles AS r ON r.profile_id=p.id
    WHERE p.id=v_profile_id AND p.organization_id=v_organization_id AND p.auth_user_id=auth.uid()
      AND p.is_active=true AND r.role IN ('admin','manager')
  ) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Price grid updates require an active admin or manager in this organization'; END IF;

  IF p_changes IS NULL OR jsonb_typeof(p_changes)<>'array' OR jsonb_array_length(p_changes)<1 OR jsonb_array_length(p_changes)>200 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Price grid batch must contain between 1 and 200 products';
  END IF;
  IF (SELECT count(DISTINCT (value->>'id')::uuid) FROM jsonb_array_elements(p_changes))<>jsonb_array_length(p_changes) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Price grid batch contains duplicate product ids';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_changes)
  LOOP
    IF jsonb_typeof(v_item)<>'object' OR (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_object_keys(v_item))<>9
      OR NOT (v_item ?& ARRAY['id','expected_base_price','expected_price_wholesale_of_wholesale','expected_price_wholesale','expected_price_retail','base_price','price_wholesale_of_wholesale','price_wholesale','price_retail'])
      OR jsonb_typeof(v_item->'id')<>'string'
      OR jsonb_typeof(v_item->'expected_base_price')<>'number'
      OR jsonb_typeof(v_item->'expected_price_wholesale_of_wholesale')<>'number'
      OR jsonb_typeof(v_item->'expected_price_wholesale')<>'number'
      OR jsonb_typeof(v_item->'expected_price_retail')<>'number'
      OR jsonb_typeof(v_item->'base_price')<>'number'
      OR jsonb_typeof(v_item->'price_wholesale_of_wholesale')<>'number'
      OR jsonb_typeof(v_item->'price_wholesale')<>'number'
      OR jsonb_typeof(v_item->'price_retail')<>'number' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Price row has an invalid JSON schema';
    END IF;

    v_product_id:=(v_item->>'id')::uuid;
    v_expected_base:=(v_item->>'expected_base_price')::numeric;
    v_expected_vip:=(v_item->>'expected_price_wholesale_of_wholesale')::numeric;
    v_expected_wholesale:=(v_item->>'expected_price_wholesale')::numeric;
    v_expected_retail:=(v_item->>'expected_price_retail')::numeric;
    v_new_base:=(v_item->>'base_price')::numeric;
    v_new_vip:=(v_item->>'price_wholesale_of_wholesale')::numeric;
    v_new_wholesale:=(v_item->>'price_wholesale')::numeric;
    v_new_retail:=(v_item->>'price_retail')::numeric;

    IF least(v_expected_base,v_expected_vip,v_expected_wholesale,v_expected_retail,v_new_base,v_new_vip,v_new_wholesale,v_new_retail)<0
      OR greatest(v_new_base,v_new_vip,v_new_wholesale,v_new_retail)>999999999999
      OR round(v_new_base,2)<>v_new_base OR round(v_new_vip,2)<>v_new_vip
      OR round(v_new_wholesale,2)<>v_new_wholesale OR round(v_new_retail,2)<>v_new_retail THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Prices must be non-negative and have no more than two decimal places';
    END IF;

    SELECT p.* INTO v_product FROM public.products AS p
    WHERE p.id=v_product_id AND p.organization_id=v_organization_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='Product not found in current organization'; END IF;

    v_old_base:=v_product.base_price;
    SELECT pp.price,pp.min_quantity INTO v_old_vip,v_vip_min FROM public.product_prices AS pp
      WHERE pp.product_id=v_product_id AND pp.tier='vip' AND pp.is_active ORDER BY pp.min_quantity ASC LIMIT 1 FOR UPDATE;
    v_vip_found:=FOUND;
    IF NOT v_vip_found THEN v_old_vip:=v_product.base_price; END IF;
    SELECT pp.price,pp.min_quantity INTO v_old_wholesale,v_wholesale_min FROM public.product_prices AS pp
      WHERE pp.product_id=v_product_id AND pp.tier='wholesale' AND pp.is_active ORDER BY pp.min_quantity ASC LIMIT 1 FOR UPDATE;
    v_wholesale_found:=FOUND;
    IF NOT v_wholesale_found THEN v_old_wholesale:=v_product.wholesale_price; END IF;
    SELECT pp.price,pp.min_quantity INTO v_old_retail,v_retail_min FROM public.product_prices AS pp
      WHERE pp.product_id=v_product_id AND pp.tier='retail' AND pp.is_active ORDER BY pp.min_quantity ASC LIMIT 1 FOR UPDATE;
    v_retail_found:=FOUND;
    IF NOT v_retail_found THEN v_old_retail:=v_product.retail_price; END IF;

    IF v_old_base IS DISTINCT FROM v_expected_base OR v_old_vip IS DISTINCT FROM v_expected_vip
      OR v_old_wholesale IS DISTINCT FROM v_expected_wholesale OR v_old_retail IS DISTINCT FROM v_expected_retail THEN
      RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='A product price changed after the grid was loaded; reload and review current values';
    END IF;

    v_old:=jsonb_build_object('base_price',v_old_base,'price_wholesale_of_wholesale',v_old_vip,'price_wholesale',v_old_wholesale,'price_retail',v_old_retail);
    IF v_new_base IS DISTINCT FROM v_old_base THEN
      UPDATE public.products SET base_price=v_new_base WHERE id=v_product_id AND organization_id=v_organization_id;
    END IF;
    IF v_new_vip IS DISTINCT FROM v_old_vip THEN
      IF NOT v_vip_found THEN
        SELECT pp.min_quantity INTO v_vip_min FROM public.product_prices AS pp WHERE pp.product_id=v_product_id AND pp.tier='vip' ORDER BY pp.min_quantity ASC LIMIT 1 FOR UPDATE;
        IF FOUND THEN
          UPDATE public.product_prices SET price=v_new_vip,is_active=true WHERE product_id=v_product_id AND tier='vip' AND min_quantity=v_vip_min;
        ELSE
          INSERT INTO public.product_prices(product_id,tier,price,min_quantity,is_active) VALUES(v_product_id,'vip',v_new_vip,1,true);
        END IF;
      ELSE
        UPDATE public.product_prices SET price=v_new_vip WHERE product_id=v_product_id AND tier='vip' AND min_quantity=v_vip_min AND is_active;
      END IF;
    END IF;
    IF v_new_wholesale IS DISTINCT FROM v_old_wholesale THEN
      IF NOT v_wholesale_found THEN
        SELECT pp.min_quantity INTO v_wholesale_min FROM public.product_prices AS pp WHERE pp.product_id=v_product_id AND pp.tier='wholesale' ORDER BY pp.min_quantity ASC LIMIT 1 FOR UPDATE;
        IF FOUND THEN
          UPDATE public.product_prices SET price=v_new_wholesale,is_active=true WHERE product_id=v_product_id AND tier='wholesale' AND min_quantity=v_wholesale_min;
        ELSE
          INSERT INTO public.product_prices(product_id,tier,price,min_quantity,is_active) VALUES(v_product_id,'wholesale',v_new_wholesale,1,true);
        END IF;
      ELSE
        UPDATE public.product_prices SET price=v_new_wholesale WHERE product_id=v_product_id AND tier='wholesale' AND min_quantity=v_wholesale_min AND is_active;
      END IF;
    END IF;
    IF v_new_retail IS DISTINCT FROM v_old_retail THEN
      IF NOT v_retail_found THEN
        SELECT pp.min_quantity INTO v_retail_min FROM public.product_prices AS pp WHERE pp.product_id=v_product_id AND pp.tier='retail' ORDER BY pp.min_quantity ASC LIMIT 1 FOR UPDATE;
        IF FOUND THEN
          UPDATE public.product_prices SET price=v_new_retail,is_active=true WHERE product_id=v_product_id AND tier='retail' AND min_quantity=v_retail_min;
        ELSE
          INSERT INTO public.product_prices(product_id,tier,price,min_quantity,is_active) VALUES(v_product_id,'retail',v_new_retail,1,true);
        END IF;
      ELSE
        UPDATE public.product_prices SET price=v_new_retail WHERE product_id=v_product_id AND tier='retail' AND min_quantity=v_retail_min AND is_active;
      END IF;
    END IF;
    v_new:=jsonb_build_object('base_price',v_new_base,'price_wholesale_of_wholesale',v_new_vip,'price_wholesale',v_new_wholesale,'price_retail',v_new_retail);
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES(v_organization_id,v_profile_id,'product.price_grid_updated','product',v_product_id,v_old,v_new);
    v_count:=v_count+1;
    v_ids:=array_append(v_ids,v_product_id);
  END LOOP;
  RETURN jsonb_build_object('updated_count',v_count,'product_ids',to_jsonb(v_ids));
END
$function$;
REVOKE ALL ON FUNCTION public.get_admin_product_price_grid() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_admin_product_price_grid() TO authenticated;
REVOKE ALL ON FUNCTION public.save_product_price_grid(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_product_price_grid(jsonb) TO authenticated;

-- SOURCE: 20261019140000_promotion_management_commands.sql
DROP POLICY IF EXISTS "staff_all_promotions" ON public.promotions;
DROP POLICY IF EXISTS "public_read_promotions" ON public.promotions;
REVOKE ALL ON TABLE public.promotions FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.promotions TO service_role;
ALTER TABLE public.promotions ENABLE ROW LEVEL SECURITY;
CREATE OR REPLACE FUNCTION public.get_storefront_promotions()
RETURNS TABLE (
  id uuid, title text, description text, discount_type text, discount_value numeric,
  start_date date, end_date date, is_active boolean, created_at timestamptz
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
  SELECT p.id, p.title, p.description, p.discount_type, p.discount_value,
         p.start_date, p.end_date, p.is_active, p.created_at
  FROM public.promotions AS p
  WHERE p.organization_id = public.public_storefront_organization_id()
    AND p.is_active = true
    AND p.start_date <= CURRENT_DATE
    AND p.end_date >= CURRENT_DATE
  ORDER BY p.created_at DESC, p.id
  LIMIT 50
$function$;
CREATE OR REPLACE FUNCTION public.get_admin_promotions()
RETURNS SETOF public.promotions
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid := public.current_organization_id();
  v_profile_id uuid := public.current_profile_id();
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p
    JOIN public.user_roles AS r ON r.profile_id = p.id
    WHERE p.id = v_profile_id AND p.auth_user_id = auth.uid()
      AND p.organization_id = v_organization_id AND p.is_active = true
      AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Promotion administration requires an active admin or manager in this organization';
  END IF;
  RETURN QUERY
    SELECT p.* FROM public.promotions AS p
    WHERE p.organization_id = v_organization_id
    ORDER BY p.created_at DESC, p.id;
END
$function$;
CREATE OR REPLACE FUNCTION public.save_promotion(
  p_promotion_id uuid,
  p_title text,
  p_description text,
  p_discount_type text,
  p_discount_value numeric,
  p_product_ids uuid[],
  p_category_ids uuid[],
  p_start_date date,
  p_end_date date,
  p_is_active boolean
)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid := public.current_organization_id();
  v_profile_id uuid := public.current_profile_id();
  v_title text := pg_catalog.btrim(coalesce(p_title, ''));
  v_description text := nullif(pg_catalog.btrim(coalesce(p_description, '')), '');
  v_row public.promotions%ROWTYPE;
  v_old jsonb;
  v_action text;
  v_id uuid := p_promotion_id;
  v_products uuid[] := coalesce(p_product_ids, ARRAY[]::uuid[]);
  v_categories uuid[] := coalesce(p_category_ids, ARRAY[]::uuid[]);
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p
    JOIN public.user_roles AS r ON r.profile_id = p.id
    WHERE p.id = v_profile_id AND p.auth_user_id = auth.uid()
      AND p.organization_id = v_organization_id AND p.is_active = true
      AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Promotion writes require an active admin or manager in this organization';
  END IF;
  IF pg_catalog.char_length(v_title) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion title must contain 1 to 120 characters';
  END IF;
  IF v_description IS NOT NULL AND pg_catalog.char_length(v_description) > 600 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion description must not exceed 600 characters';
  END IF;
  IF p_discount_type IS NULL OR p_discount_type NOT IN ('percentage', 'fixed') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion discount type is unsupported';
  END IF;
  IF p_discount_value IS NULL OR p_discount_value <= 0
     OR p_discount_value > 99999999.99 OR p_discount_value <> pg_catalog.round(p_discount_value, 2)
     OR (p_discount_type = 'percentage' AND p_discount_value > 100) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion discount value must be positive, have at most two decimals, and percentage cannot exceed 100';
  END IF;
  IF p_start_date IS NULL OR p_end_date IS NULL OR p_end_date < p_start_date THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion end date must be on or after its start date';
  END IF;
  IF pg_catalog.cardinality(v_products) > 500 OR pg_catalog.cardinality(v_categories) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion selection is limited to 500 products and 500 categories';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.unnest(v_products) AS requested(id)
    LEFT JOIN public.products AS p ON p.id = requested.id AND p.organization_id = v_organization_id
    WHERE p.id IS NULL
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion product not found in current organization';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.unnest(v_categories) AS requested(id)
    LEFT JOIN public.categories AS c ON c.id = requested.id AND c.organization_id = v_organization_id
    WHERE c.id IS NULL
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion category not found in current organization';
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO public.promotions(
      organization_id, title, description, discount_type, discount_value,
      product_ids, category_ids, start_date, end_date, is_active
    )
    VALUES (
      v_organization_id, v_title, v_description, p_discount_type, p_discount_value,
      v_products, v_categories, p_start_date, p_end_date, coalesce(p_is_active, false)
    )
    RETURNING * INTO v_row;
    v_id := v_row.id;
    v_action := 'promotion.created';
  ELSE
    SELECT p.* INTO v_row FROM public.promotions AS p
    WHERE p.id = v_id AND p.organization_id = v_organization_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Promotion not found in current organization';
    END IF;
    v_old := pg_catalog.to_jsonb(v_row);
    UPDATE public.promotions AS p
    SET title = v_title, description = v_description, discount_type = p_discount_type,
        discount_value = p_discount_value, product_ids = v_products, category_ids = v_categories,
        start_date = p_start_date, end_date = p_end_date,
        is_active = coalesce(p_is_active, false)
    WHERE p.id = v_id AND p.organization_id = v_organization_id
    RETURNING p.* INTO v_row;
    v_action := 'promotion.updated';
  END IF;

  INSERT INTO public.audit_logs(organization_id, actor_id, action, entity_type, entity_id, old_value, new_value)
  VALUES (v_organization_id, v_profile_id, v_action, 'promotion', v_id, v_old, pg_catalog.to_jsonb(v_row));
  RETURN v_id;
END
$function$;
CREATE OR REPLACE FUNCTION public.set_promotion_active(p_promotion_id uuid, p_is_active boolean)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid := public.current_organization_id();
  v_profile_id uuid := public.current_profile_id();
  v_row public.promotions%ROWTYPE;
  v_old jsonb;
  v_active boolean := coalesce(p_is_active, false);
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p
    JOIN public.user_roles AS r ON r.profile_id = p.id
    WHERE p.id = v_profile_id AND p.auth_user_id = auth.uid()
      AND p.organization_id = v_organization_id AND p.is_active = true
      AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Promotion status changes require an active admin or manager in this organization';
  END IF;
  SELECT p.* INTO v_row FROM public.promotions AS p
  WHERE p.id = p_promotion_id AND p.organization_id = v_organization_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Promotion not found in current organization';
  END IF;
  IF v_row.is_active = v_active THEN
    RETURN v_row.id;
  END IF;
  v_old := pg_catalog.to_jsonb(v_row);
  UPDATE public.promotions AS p SET is_active = v_active
  WHERE p.id = v_row.id AND p.organization_id = v_organization_id
  RETURNING p.* INTO v_row;
  INSERT INTO public.audit_logs(organization_id, actor_id, action, entity_type, entity_id, old_value, new_value)
  VALUES (
    v_organization_id, v_profile_id,
    CASE WHEN v_active THEN 'promotion.activated' ELSE 'promotion.deactivated' END,
    'promotion', v_row.id, v_old, pg_catalog.to_jsonb(v_row)
  );
  RETURN v_row.id;
END
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_promotions() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.get_admin_promotions() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.save_promotion(uuid, text, text, text, numeric, uuid[], uuid[], date, date, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.set_promotion_active(uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_storefront_promotions() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_admin_promotions() TO authenticated;
GRANT EXECUTE ON FUNCTION public.save_promotion(uuid, text, text, text, numeric, uuid[], uuid[], date, date, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_promotion_active(uuid, boolean) TO authenticated;

-- SOURCE: 20261019150000_checkout_promotion_pricing_snapshots.sql
ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS promotion_discount_per_unit_snapshot numeric(15,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS promotion_id_snapshot uuid,
  ADD COLUMN IF NOT EXISTS promotion_title_snapshot text,
  ADD COLUMN IF NOT EXISTS promotion_discount_type_snapshot text,
  ADD COLUMN IF NOT EXISTS promotion_discount_value_snapshot numeric(15,2);
ALTER TABLE public.customer_invoice_items
  ADD COLUMN IF NOT EXISTS discount_snapshot numeric(15,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS promotion_discount_per_unit_snapshot numeric(15,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS promotion_id_snapshot uuid,
  ADD COLUMN IF NOT EXISTS promotion_title_snapshot text,
  ADD COLUMN IF NOT EXISTS promotion_discount_type_snapshot text,
  ADD COLUMN IF NOT EXISTS promotion_discount_value_snapshot numeric(15,2);
CREATE OR REPLACE FUNCTION public.resolve_active_promotion_price(
  p_product_id uuid,
  p_organization_id uuid,
  p_gross_unit_price numeric
)
RETURNS TABLE(
  net_unit_price numeric(15,2),
  discount_per_unit numeric(15,2),
  promotion_id uuid,
  promotion_title text,
  discount_type text,
  discount_value numeric(15,2)
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_product public.products%ROWTYPE;
  v_gross numeric(15,2) := pg_catalog.round(p_gross_unit_price,2);
  v_floor numeric(15,2);
BEGIN
  IF p_product_id IS NULL OR p_organization_id IS NULL OR p_gross_unit_price IS NULL
     OR p_gross_unit_price < 0 OR p_gross_unit_price::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Invalid promotion price context';
  END IF;
  SELECT p.* INTO v_product
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=p_organization_id AND p.status='active';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Product is unavailable in the current organization';
  END IF;
  v_floor := GREATEST(coalesce(v_product.cost_price,0),0);
  IF v_gross <= v_floor THEN
    RETURN QUERY SELECT v_gross,0::numeric(15,2),NULL::uuid,NULL::text,NULL::text,NULL::numeric(15,2);
    RETURN;
  END IF;

  RETURN QUERY
  WITH candidates AS (
    SELECT pr.id AS candidate_id,pr.title AS candidate_title,pr.discount_type AS candidate_type,
           pr.discount_value AS candidate_value,pr.created_at AS candidate_created_at,
           CASE WHEN pr.discount_type='percentage'
             THEN pg_catalog.round(v_gross*pr.discount_value/100,2)
             ELSE pg_catalog.round(pr.discount_value,2)
           END::numeric(15,2) AS requested_discount
      FROM public.promotions pr
     WHERE pr.organization_id=p_organization_id
       AND pr.is_active=true
       AND pr.start_date<=CURRENT_DATE
       AND pr.end_date>=CURRENT_DATE
       AND (
         (coalesce(pg_catalog.cardinality(pr.product_ids),0)=0
          AND coalesce(pg_catalog.cardinality(pr.category_ids),0)=0)
         OR p_product_id=ANY(coalesce(pr.product_ids,ARRAY[]::uuid[]))
         OR (v_product.category_id IS NOT NULL
             AND v_product.category_id=ANY(coalesce(pr.category_ids,ARRAY[]::uuid[])))
       )
  ), allowed AS (
    SELECT c.*,
           LEAST(c.requested_discount,GREATEST(v_gross-v_floor,0))::numeric(15,2) AS actual_discount
      FROM candidates c
     WHERE c.requested_discount>0
  )
  SELECT pg_catalog.round(v_gross-a.actual_discount,2),a.actual_discount,
         a.candidate_id,a.candidate_title,a.candidate_type,a.candidate_value
    FROM allowed a
   WHERE a.actual_discount>0
   ORDER BY a.actual_discount DESC,a.candidate_created_at DESC,a.candidate_id
   LIMIT 1;

  IF NOT FOUND THEN
    RETURN QUERY SELECT v_gross,0::numeric(15,2),NULL::uuid,NULL::text,NULL::text,NULL::numeric(15,2);
  END IF;
END
$function$;
CREATE OR REPLACE FUNCTION public.resolve_promotion_snapshot_discount(
  p_product_id uuid,
  p_gross_unit_price numeric,
  p_discount_type text,
  p_discount_value numeric
)
RETURNS numeric(15,2)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_cost numeric(15,2);
  v_requested numeric(15,2);
  v_gross numeric(15,2) := pg_catalog.round(p_gross_unit_price,2);
BEGIN
  IF p_product_id IS NULL OR p_gross_unit_price IS NULL OR v_gross<0
     OR v_gross::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='Invalid promotion snapshot price';
  END IF;
  IF p_discount_type IS NULL OR p_discount_value IS NULL OR p_discount_value<=0
     OR p_discount_type NOT IN ('percentage','fixed') THEN RETURN 0; END IF;
  SELECT GREATEST(coalesce(p.cost_price,0),0)::numeric(15,2)
    INTO v_cost FROM public.products p WHERE p.id=p_product_id AND p.status='active';
  IF NOT FOUND OR v_gross<=v_cost THEN RETURN 0; END IF;
  IF p_discount_type='percentage' THEN
    v_requested:=pg_catalog.round(v_gross*p_discount_value/100,2);
  ELSE
    v_requested:=pg_catalog.round(p_discount_value,2);
  END IF;
  RETURN LEAST(GREATEST(v_requested,0),GREATEST(v_gross-v_cost,0))::numeric(15,2);
END
$function$;
REVOKE ALL ON FUNCTION public.resolve_active_promotion_price(uuid,uuid,numeric) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.resolve_promotion_snapshot_discount(uuid,numeric,text,numeric) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.place_order(
  _items jsonb,
  _notes text,
  _business_name text,
  _contact_name text,
  _phone text,
  _payment_terms text DEFAULT 'cash_on_delivery',
  _idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer uuid;
  v_tier text := 'retail';
  v_customer_status text := 'pending';
  v_credit_limit numeric(15,2) := 0;
  v_current_balance numeric(15,2) := 0;
  v_order uuid;
  v_order_no text;
  v_total numeric(15,2) := 0;
  v_total_items integer := 0;
  v_line jsonb;
  v_aggregated record;
  v_payload_hash text;
  v_existing_hash text;
  v_existing_terms text;
  v_existing_order uuid;
  v_existing_order_no text;
  v_existing_total numeric(15,2);
  v_product_id uuid;
  v_quantity numeric(15,3);
  v_product public.products%ROWTYPE;
  v_unit_price numeric(15,2);
  v_line_total numeric(15,2);
  v_discount_per_unit numeric(15,2) := 0;
  v_discount_total numeric(15,2) := 0;
  v_promotion record;
  v_key text := nullif(pg_catalog.btrim(coalesce(_idempotency_key,'')),'');
  v_terms text := pg_catalog.lower(pg_catalog.btrim(coalesce(_payment_terms,'cash_on_delivery')));
BEGIN
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يجب تسجيل الدخول'; END IF;
  IF v_key IS NULL OR pg_catalog.length(v_key)<16 OR pg_catalog.length(v_key)>128
     OR v_key !~ '^[A-Za-z0-9_-]+$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح محاولة الطلب غير صالح؛ حدّث الصفحة وحاول مرة أخرى';
  END IF;
  IF v_terms NOT IN ('cash_on_delivery','credit') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='شروط الدفع غير صالحة';
  END IF;
  IF _items IS NULL OR pg_catalog.jsonb_typeof(_items)<>'array'
     OR pg_catalog.jsonb_array_length(_items)<1 OR pg_catalog.jsonb_array_length(_items)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب أن تحتوي السلة على صنف واحد إلى 100 صنف';
  END IF;
  IF pg_catalog.length(pg_catalog.btrim(coalesce(_contact_name,'')))<2
     OR pg_catalog.length(pg_catalog.btrim(coalesce(_phone,'')))<6 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الاسم ورقم الهاتف مطلوبان';
  END IF;

  -- Validate all lines before computing a stable payload fingerprint or looking up a replay.
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(_items) LOOP
    BEGIN
      v_product_id := (v_line->>'product_id')::uuid;
      v_quantity := (v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='رمز المنتج أو الكمية غير صالح';
    END;
    IF v_product_id IS NULL OR v_quantity IS NULL OR v_quantity<>pg_catalog.trunc(v_quantity)
       OR v_quantity<1 OR v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الكمية يجب أن تكون عددًا صحيحًا بين 1 و10000';
    END IF;
  END LOOP;

  SELECT pg_catalog.md5(pg_catalog.jsonb_build_object(
    'items',coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('product_id',item.product_id::text,'quantity',item.quantity) ORDER BY item.product_id),'[]'::jsonb),
    'notes',pg_catalog.left(coalesce(_notes,''),1000),
    'business_name',pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
    'contact_name',pg_catalog.left(pg_catalog.btrim(_contact_name),120),
    'phone',pg_catalog.left(pg_catalog.btrim(_phone),40),
    'payment_terms',v_terms
  )::text) INTO v_payload_hash
  FROM (
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
  ) AS item;

  -- Serialize submissions from the same authenticated profile using the same retry key.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_profile::text || ':' || v_key,0));

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
   FOR UPDATE;
  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='حسابك غير مرتبط بمؤسسة نشطة';
  END IF;

  -- If the same submission already committed, return the original server result.
  SELECT o.id,o.order_number,o.total_amount,o.idempotency_payload_hash,o.payment_terms
    INTO v_existing_order,v_existing_order_no,v_existing_total,v_existing_hash,v_existing_terms
    FROM public.orders o
   WHERE o.organization_id=v_org AND o.created_by=v_profile AND o.idempotency_key=v_key
   LIMIT 1;
  IF FOUND THEN
    IF v_existing_hash IS DISTINCT FROM v_payload_hash THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح منع التكرار استُخدم سابقًا لبيانات طلب مختلفة؛ راجع طلباتك قبل إنشاء طلب جديد';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing_order,'order_number',v_existing_order_no,'total_amount',v_existing_total,
      'payment_terms',v_existing_terms,'idempotent_replay',true
    );
  END IF;

  SELECT c.id,c.tier,c.status,coalesce(c.credit_limit,0),coalesce(c.current_balance,0)
    INTO v_customer,v_tier,v_customer_status,v_credit_limit,v_current_balance
    FROM public.customers c
   WHERE c.profile_id=v_profile AND c.organization_id=v_org
   ORDER BY c.created_at
   LIMIT 1
   FOR UPDATE;

  IF v_customer IS NULL THEN
    INSERT INTO public.customers(
      organization_id,profile_id,customer_code,business_name,contact_name,phone,email,tier,status
    )
    VALUES(
      v_org,v_profile,
      'CUST-'||pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
      pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
      pg_catalog.left(pg_catalog.btrim(_contact_name),120),
      pg_catalog.left(pg_catalog.btrim(_phone),40),
      (SELECT p.email FROM public.profiles p WHERE p.id=v_profile),
      'retail','pending'
    )
    RETURNING id,tier,status,coalesce(credit_limit,0),coalesce(current_balance,0)
      INTO v_customer,v_tier,v_customer_status,v_credit_limit,v_current_balance;
  END IF;

  v_tier := coalesce(nullif(v_tier,''),'retail');
  IF v_customer_status<>'approved' THEN v_tier:='retail'; END IF;
  v_order_no := 'ORD-'||pg_catalog.to_char(pg_catalog.now(),'YYMMDD')||'-'||
    pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8));

  INSERT INTO public.orders(
    organization_id,customer_id,order_number,status,notes,created_by,idempotency_key,payment_terms,
    business_name_snapshot,contact_name_snapshot,phone_snapshot,idempotency_payload_hash
  )
  VALUES(
    v_org,v_customer,v_order_no,'pending',
    pg_catalog.left(coalesce(_notes,''),1000),v_profile,v_key,v_terms,
    pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
    pg_catalog.left(pg_catalog.btrim(_contact_name),120),pg_catalog.left(pg_catalog.btrim(_phone),40),v_payload_hash
  )
  RETURNING id INTO v_order;

  -- Consolidate duplicate product rows and price each aggregate using the customer's tier.
  FOR v_aggregated IN
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
     ORDER BY (entry.value->>'product_id')::uuid
  LOOP
    v_product_id := v_aggregated.product_id;
    v_quantity := v_aggregated.quantity;
    IF v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='إجمالي كمية الصنف الواحد لا يمكن أن يتجاوز 10000';
    END IF;

    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active'
     FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='أحد المنتجات غير متاح في مؤسستك'; END IF;

    v_unit_price:=public.customer_product_unit_price(v_product.id,v_org,v_tier,v_quantity);
    SELECT * INTO v_promotion
      FROM public.resolve_active_promotion_price(v_product.id,v_org,v_unit_price);
    v_discount_per_unit := v_promotion.discount_per_unit;
    v_discount_total := pg_catalog.round(v_discount_per_unit*v_quantity,2);
    v_line_total := pg_catalog.round((v_unit_price-v_discount_per_unit)*v_quantity,2);
    INSERT INTO public.order_items(
      order_id,product_id,item_code,product_name_snapshot,unit_snapshot,quantity,
      unit_price_snapshot,discount_snapshot,promotion_discount_per_unit_snapshot,
      promotion_id_snapshot,promotion_title_snapshot,promotion_discount_type_snapshot,
      promotion_discount_value_snapshot,line_total
    )
    VALUES(
      v_order,v_product.id,v_product.item_code,v_product.name,v_product.unit,v_quantity,
      v_unit_price,v_discount_total,v_discount_per_unit,
      v_promotion.promotion_id,v_promotion.promotion_title,v_promotion.discount_type,
      v_promotion.discount_value,v_line_total
    );
    v_total := v_total+v_line_total;
    v_total_items := v_total_items+1;
  END LOOP;

  IF v_terms='credit' THEN
    IF v_customer_status<>'approved' THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الدفع الآجل متاح للحسابات التجارية المعتمدة فقط';
    END IF;
    IF v_credit_limit<=0 OR v_current_balance+v_total>v_credit_limit THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تجاوز الطلب حد الائتمان المتاح؛ اختر الدفع عند الاستلام أو تواصل مع إدارة الحساب';
    END IF;
  END IF;

  UPDATE public.orders SET total_amount=v_total,total_items=v_total_items,updated_at=pg_catalog.now() WHERE id=v_order;
  INSERT INTO public.order_status_history(order_id,to_status,changed_by,notes)
  VALUES(v_order,'pending',v_profile,'طلب من متجر العميل');

  RETURN pg_catalog.jsonb_build_object(
    'id',v_order,'order_number',v_order_no,'total_amount',v_total,
    'payment_terms',v_terms,'idempotent_replay',false
  );
END;
$$;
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
CREATE OR REPLACE FUNCTION public.get_storefront_product_prices(
  p_product_ids uuid[],
  p_quantity numeric DEFAULT 1
)
RETURNS TABLE(product_id uuid, unit_price numeric(15,2))
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
  v_customer_id uuid;
  v_tier text := 'retail';
  v_customer_status text;
  v_is_staff boolean := false;
BEGIN
  IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids) = 0 THEN
    RETURN;
  END IF;

  IF pg_catalog.cardinality(p_product_ids) > 500
     OR pg_catalog.array_position(p_product_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product batch must contain at most 500 non-null ids';
  END IF;

  IF p_quantity IS NULL
     OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity <> pg_catalog.trunc(p_quantity)
     OR p_quantity < 1
     OR p_quantity > 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='price quantity must be an integer between 1 and 10000';
  END IF;

  IF auth.uid() IS NULL THEN
    v_organization_id := public.public_storefront_organization_id();
  ELSE
    SELECT p.id, p.organization_id,
           EXISTS (
             SELECT 1
               FROM public.user_roles r
              WHERE r.profile_id = p.id
                AND r.role IN ('admin','manager','staff','accountant')
           )
      INTO v_profile_id, v_organization_id, v_is_staff
      FROM public.profiles p
     WHERE p.auth_user_id = auth.uid()
       AND p.is_active = true
     ORDER BY p.created_at, p.id
     LIMIT 1;

    IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active profile and organization required to resolve catalog prices';
    END IF;

    IF NOT v_is_staff THEN
      v_customer_id := public.current_customer_id();
      IF v_customer_id IS NOT NULL THEN
        SELECT c.status, c.tier
          INTO v_customer_status, v_tier
          FROM public.customers c
         WHERE c.id = v_customer_id
           AND c.organization_id = v_organization_id;
        IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
          v_tier := 'retail';
        ELSE
          v_tier := coalesce(nullif(v_tier,''),'retail');
        END IF;
      ELSE
        v_tier := 'retail';
      END IF;
    END IF;
  END IF;

  IF v_organization_id IS NULL
     OR NOT EXISTS (
       SELECT 1
         FROM public.organizations o
        WHERE o.id = v_organization_id
          AND o.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active storefront organization is required';
  END IF;

  RETURN QUERY
    SELECT p.id,
           CASE WHEN v_is_staff THEN pg_catalog.round(p.base_price,2)
                ELSE (
                  SELECT resolved.net_unit_price
                    FROM public.resolve_active_promotion_price(
                      p.id,
                      v_organization_id,
                      public.customer_product_unit_price(p.id, v_organization_id, v_tier, p_quantity)
                    ) AS resolved
                )
           END::numeric(15,2)
      FROM public.products p
     WHERE p.id = ANY(p_product_ids)
       AND p.organization_id = v_organization_id
       AND p.status = 'active'
     ORDER BY p.id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.review_order_lines(
  p_order_id uuid,
  p_lines jsonb,
  p_action text,
  p_customer_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_order public.orders%ROWTYPE;
  v_item public.order_items%ROWTYPE;
  v_line jsonb;
  v_line_id uuid;
  v_quantity numeric(15,3);
  v_price numeric(15,2);
  v_discount_per_unit numeric(15,2) := 0;
  v_reason text;
  v_changed boolean;
  v_adjusted boolean := false;
  v_changed_lines integer := 0;
  v_total numeric(15,2);
  v_total_items integer;
  v_submitted integer := 0;
  v_existing integer := 0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='إذن مراجعة الطلب مطلوب';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='المؤسسة المرتبطة بالحساب غير صالحة';
  END IF;
  IF p_action NOT IN ('stage','approve','discard') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='إجراء مراجعة الطلب غير صالح';
  END IF;
  IF p_lines IS NULL OR jsonb_typeof(p_lines)<>'array' OR jsonb_array_length(p_lines)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='قائمة بنود المراجعة غير صالحة';
  END IF;
  IF coalesce(p_customer_note,'')<>'' AND length(p_customer_note)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='ملاحظة العميل تتجاوز الحد المسموح';
  END IF;

  SELECT o.* INTO v_order
    FROM public.orders o
   WHERE o.id=p_order_id AND o.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='الطلب غير موجود في المؤسسة الحالية'; END IF;
  IF v_order.status NOT IN ('pending','draft') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مراجعة الكميات مسموحة قبل تأكيد الطلب فقط';
  END IF;
  IF p_action='discard' THEN
    UPDATE public.order_items
       SET proposed_quantity=NULL,proposed_unit_price=NULL,proposed_price_reason=NULL
     WHERE order_id=v_order.id;
    UPDATE public.orders SET quantity_review_required=false,updated_at=pg_catalog.now() WHERE id=v_order.id;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
    VALUES(v_org,v_actor,'order.review.discarded','order',v_order.id,jsonb_build_object('order_id',v_order.id));
    RETURN jsonb_build_object('order_id',v_order.id,'action','discard','quantity_review_required',false);
  END IF;

  SELECT count(*)::integer INTO v_existing FROM public.order_items oi WHERE oi.order_id=v_order.id;
  SELECT count(*)::integer INTO v_submitted
    FROM (
      SELECT value->>'item_id' AS item_id
        FROM jsonb_array_elements(p_lines)
    ) lines
   WHERE item_id IS NOT NULL;
  IF v_existing=0 OR v_submitted<>v_existing OR EXISTS (
    SELECT 1 FROM (
      SELECT value->>'item_id' AS item_id,count(*) AS duplicates
        FROM jsonb_array_elements(p_lines)
       GROUP BY value->>'item_id'
    ) lines
     WHERE item_id IS NULL OR duplicates<>1
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب إرسال كل بند من بنود الطلب مرة واحدة دون تكرار';
  END IF;

  FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
  LOOP
    IF coalesce(v_line->>'quantity','') !~ '^[0-9]+([.][0-9]{1,3})?$'
       OR coalesce(v_line->>'unit_price','') !~ '^[0-9]+([.][0-9]{1,2})?$' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الكمية أو السعر المقترح غير صالح';
    END IF;
    v_line_id:=(v_line->>'item_id')::uuid;
    v_quantity:=(v_line->>'quantity')::numeric;
    v_price:=(v_line->>'unit_price')::numeric;
    v_reason:=nullif(left(btrim(coalesce(v_line->>'price_reason','')),500),'');
    IF v_quantity<=0 OR v_quantity>10000 OR v_price<0 OR v_price>=1000000000000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الكمية أو السعر خارج الحدود المسموحة';
    END IF;
    SELECT oi.* INTO v_item FROM public.order_items oi
     WHERE oi.id=v_line_id AND oi.order_id=v_order.id
     FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بند لا يتبع هذا الطلب'; END IF;
    IF round(v_price,2) IS DISTINCT FROM round(coalesce(v_item.unit_price_snapshot,0),2) AND v_reason IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='سبب تعديل السعر مطلوب عند تغييره';
    END IF;
  END LOOP;

  IF p_action='stage' THEN
    FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
    LOOP
      v_line_id:=(v_line->>'item_id')::uuid;
      v_quantity:=(v_line->>'quantity')::numeric;
      v_price:=(v_line->>'unit_price')::numeric;
      v_reason:=nullif(left(btrim(coalesce(v_line->>'price_reason','')),500),'');
      UPDATE public.order_items
         SET proposed_quantity=v_quantity,
             proposed_unit_price=round(v_price,2),
             proposed_price_reason=CASE WHEN round(v_price,2) IS DISTINCT FROM (SELECT oi.unit_price_snapshot FROM public.order_items oi WHERE oi.id=v_line_id) THEN v_reason ELSE NULL END
       WHERE id=v_line_id AND order_id=v_order.id;
    END LOOP;
    SELECT EXISTS (
      SELECT 1 FROM public.order_items oi
       WHERE oi.order_id=v_order.id
         AND (
           oi.proposed_quantity IS DISTINCT FROM coalesce(oi.approved_quantity,oi.quantity)
           OR oi.proposed_unit_price IS DISTINCT FROM coalesce(oi.approved_unit_price,oi.unit_price_snapshot)
         )
    ) INTO v_changed;
    UPDATE public.orders SET quantity_review_required=v_changed,updated_at=pg_catalog.now() WHERE id=v_order.id;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
    VALUES(v_org,v_actor,'order.review.staged','order',v_order.id,
      jsonb_build_object('line_count',v_submitted,'quantity_review_required',v_changed));
    RETURN jsonb_build_object('order_id',v_order.id,'action','stage','quantity_review_required',v_changed,'line_count',v_submitted);
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_items oi
     WHERE oi.order_id=v_order.id
       AND (oi.proposed_quantity IS NULL OR oi.proposed_unit_price IS NULL)
  ) THEN
    -- The final command must carry the complete, current review grid; staging is an explicit step.
    FOR v_line IN SELECT value FROM jsonb_array_elements(p_lines)
    LOOP
      v_line_id:=(v_line->>'item_id')::uuid;
      v_quantity:=(v_line->>'quantity')::numeric;
      v_price:=(v_line->>'unit_price')::numeric;
      v_reason:=nullif(left(btrim(coalesce(v_line->>'price_reason','')),500),'');
      UPDATE public.order_items
         SET proposed_quantity=v_quantity,
             proposed_unit_price=round(v_price,2),
             proposed_price_reason=CASE WHEN round(v_price,2) IS DISTINCT FROM (SELECT oi.unit_price_snapshot FROM public.order_items oi WHERE oi.id=v_line_id) THEN v_reason ELSE NULL END
       WHERE id=v_line_id AND order_id=v_order.id;
    END LOOP;
  ELSE
    -- Use the exact submitted grid to prevent approving stale or partial edits.
    IF EXISTS (
      SELECT 1 FROM jsonb_array_elements(p_lines) l
      JOIN public.order_items oi ON oi.id=(l.value->>'item_id')::uuid AND oi.order_id=v_order.id
      WHERE (l.value->>'quantity')::numeric IS DISTINCT FROM oi.proposed_quantity
         OR (l.value->>'unit_price')::numeric IS DISTINCT FROM oi.proposed_unit_price
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تغيرت مسودة الكميات؛ احفظ المسودة الحالية ثم أعد الاعتماد';
    END IF;
  END IF;

  FOR v_item IN SELECT oi.* FROM public.order_items oi WHERE oi.order_id=v_order.id ORDER BY oi.id FOR UPDATE
  LOOP
    IF v_item.proposed_quantity IS NULL OR v_item.proposed_unit_price IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='كل الكميات والأسعار يجب أن تكون محددة قبل الاعتماد';
    END IF;
    v_changed := v_item.proposed_quantity IS DISTINCT FROM coalesce(v_item.requested_quantity,v_item.quantity)
      OR v_item.proposed_unit_price IS DISTINCT FROM coalesce(v_item.unit_price_snapshot,v_item.proposed_unit_price);
    IF v_changed THEN
      v_adjusted:=true;
      v_changed_lines:=v_changed_lines+1;
    END IF;
    v_discount_per_unit := public.resolve_promotion_snapshot_discount(
      v_item.product_id,
      v_item.proposed_unit_price,
      v_item.promotion_discount_type_snapshot,
      v_item.promotion_discount_value_snapshot
    );
    UPDATE public.order_items
       SET quantity=v_item.proposed_quantity,
           approved_quantity=v_item.proposed_quantity,
           approved_unit_price=v_item.proposed_unit_price,
           unit_price_snapshot=v_item.proposed_unit_price,
           promotion_discount_per_unit_snapshot=v_discount_per_unit,
           discount_snapshot=round(v_discount_per_unit*v_item.proposed_quantity,2),
           line_total=round((v_item.proposed_unit_price-v_discount_per_unit)*v_item.proposed_quantity,2),
           price_override_reason=v_item.proposed_price_reason,
           adjusted_by=CASE WHEN v_changed THEN v_actor ELSE adjusted_by END,
           adjusted_at=CASE WHEN v_changed THEN pg_catalog.now() ELSE adjusted_at END,
           proposed_quantity=NULL,proposed_unit_price=NULL,proposed_price_reason=NULL
     WHERE id=v_item.id;
  END LOOP;

  SELECT coalesce(sum(oi.line_total),0)::numeric(15,2),count(*)::integer
    INTO v_total,v_total_items FROM public.order_items oi WHERE oi.order_id=v_order.id;

  UPDATE public.orders
     SET total_amount=v_total,
         total_items=v_total_items,
         quantity_review_required=false,
         customer_adjustment_note=CASE WHEN v_adjusted THEN
           coalesce(nullif(btrim(p_customer_note),''),'تنبيه: تم تعديل الأصناف/الكميات بحسب الكميات المتوفرة.')
           ELSE NULL END,
         admin_adjusted_at=CASE WHEN v_adjusted THEN pg_catalog.now() ELSE admin_adjusted_at END,
         updated_at=pg_catalog.now()
   WHERE id=v_order.id;

  -- Existing status trigger checks the customer, credit and available inventory. It then reserves stock,
  -- while the existing invoice trigger creates accounting documents in the same transaction.
  UPDATE public.orders SET status='confirmed',updated_at=pg_catalog.now() WHERE id=v_order.id;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'order.review.approved','order',v_order.id,
    jsonb_build_object('previous_status',v_order.status,'previous_total',v_order.total_amount),
    jsonb_build_object('status','confirmed','total_amount',v_total,'changed_lines',v_changed_lines,'adjusted',v_adjusted,
      'payment_request_status','requested'));

  RETURN jsonb_build_object(
    'order_id',v_order.id,'status','confirmed','total_amount',v_total,'total_items',v_total_items,
    'quantity_review_required',false,'adjusted',v_adjusted,'changed_lines',v_changed_lines,
    'payment_request_status','requested'
  );
END;
$$;
CREATE OR REPLACE FUNCTION public.issue_invoice_for_confirmed_order()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_invoice uuid;
  v_subtotal numeric(15,2);
BEGIN
  IF NEW.status <> 'confirmed' OR OLD.status IS NOT DISTINCT FROM NEW.status THEN RETURN NEW; END IF;
  IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff confirmation required to issue invoice'; END IF;
  SELECT coalesce(sum(oi.line_total),0)::numeric(15,2) INTO v_subtotal
    FROM public.order_items oi WHERE oi.order_id=NEW.id;
  INSERT INTO public.customer_invoices(organization_id,customer_id,order_id,invoice_number,status,issued_at,currency,subtotal,tax_amount,total_amount)
  VALUES (NEW.organization_id, NEW.customer_id, NEW.id,
    'INV-' || pg_catalog.to_char(pg_catalog.now(),'YYMMDD') || '-' || pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
    'issued', pg_catalog.now(), 'YER', v_subtotal, 0, v_subtotal)
  ON CONFLICT (order_id) DO NOTHING
  RETURNING id INTO v_invoice;
  IF v_invoice IS NOT NULL THEN
    INSERT INTO public.customer_invoice_items(
      organization_id,invoice_id,product_id,item_code,description,unit,quantity,unit_price,
      discount_snapshot,promotion_discount_per_unit_snapshot,promotion_id_snapshot,
      promotion_title_snapshot,promotion_discount_type_snapshot,promotion_discount_value_snapshot,line_total
    )
    SELECT NEW.organization_id, v_invoice, oi.product_id, oi.item_code, oi.product_name_snapshot,
           oi.unit_snapshot, oi.quantity, oi.unit_price_snapshot,oi.discount_snapshot,
           oi.promotion_discount_per_unit_snapshot,oi.promotion_id_snapshot,oi.promotion_title_snapshot,
           oi.promotion_discount_type_snapshot,oi.promotion_discount_value_snapshot,oi.line_total
      FROM public.order_items oi WHERE oi.order_id=NEW.id;
  END IF;
  RETURN NEW;
END;
$$;
CREATE OR REPLACE FUNCTION public.get_customer_invoice_pdf(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid := public.current_customer_id();
  v_org uuid := public.current_organization_id();
  v_invoice jsonb;
  v_lines jsonb;
  v_customer_document jsonb;
  v_line_count integer;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_customer IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id = v_profile
          AND p.auth_user_id = auth.uid()
          AND p.is_active
          AND p.organization_id = v_org
     )
     OR NOT public.current_customer_can('invoices.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='authenticated active customer with invoice-read permission required';
  END IF;

  IF p_invoice_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invoice id required';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id', i.id,
    'invoice_number', i.invoice_number,
    'customer_id', i.customer_id,
    'status', i.status,
    'issued_at', i.issued_at,
    'due_at', i.due_at,
    'currency', i.currency,
    'subtotal', i.subtotal,
    'tax_amount', i.tax_amount,
    'total_amount', i.total_amount
  )
    INTO v_invoice
    FROM public.customer_invoices i
   WHERE i.id = p_invoice_id
     AND i.customer_id = v_customer
     AND i.organization_id = v_org;

  IF v_invoice IS NULL THEN
    -- Do not disclose whether another customer's invoice exists.
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='الفاتورة غير موجودة أو غير متاحة لهذا الحساب';
  END IF;

  SELECT count(*)::integer
    INTO v_line_count
    FROM public.customer_invoice_items i
   WHERE i.invoice_id = p_invoice_id
     AND i.organization_id = v_org;

  IF v_line_count > 500 THEN
    RAISE EXCEPTION USING ERRCODE='54000',
      MESSAGE='invoice contains too many lines for a complete PDF';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', i.id,
        'item_code', i.item_code,
        'description', i.description,
        'unit', i.unit,
        'quantity', i.quantity,
        'unit_price', i.unit_price,
        'discount_snapshot', i.discount_snapshot,
        'promotion_discount_per_unit_snapshot', i.promotion_discount_per_unit_snapshot,
        'promotion_title_snapshot', i.promotion_title_snapshot,
        'line_total', i.line_total
      ) ORDER BY i.created_at, i.id
    ),
    '[]'::jsonb
  )
    INTO v_lines
    FROM public.customer_invoice_items i
   WHERE i.invoice_id = p_invoice_id
     AND i.organization_id = v_org;

  SELECT pg_catalog.jsonb_build_object(
    'customer_code', c.customer_code,
    'business_name', c.business_name,
    'contact_name', c.contact_name
  )
    INTO v_customer_document
    FROM public.customers c
   WHERE c.id = v_customer
     AND c.organization_id = v_org;

  IF v_customer_document IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='customer account is not linked to the active profile';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'invoice', v_invoice,
    'lines', v_lines,
    'customer', v_customer_document
  );
END;
$function$;

-- SOURCE: 20261019160000_restore_customer_balance_on_invoice.sql
CREATE OR REPLACE FUNCTION public.issue_invoice_for_confirmed_order()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice uuid;
  v_subtotal numeric(15,2);
BEGIN
  IF NEW.status <> 'confirmed' OR OLD.status IS NOT DISTINCT FROM NEW.status THEN
    RETURN NEW;
  END IF;

  IF NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff confirmation required to issue invoice';
  END IF;

  SELECT COALESCE(SUM(oi.line_total),0)::numeric(15,2)
    INTO v_subtotal
    FROM public.order_items oi
   WHERE oi.order_id=NEW.id;

  INSERT INTO public.customer_invoices(
    organization_id,customer_id,order_id,invoice_number,status,issued_at,currency,
    subtotal,tax_amount,total_amount
  )
  VALUES (
    NEW.organization_id,NEW.customer_id,NEW.id,
    'INV-' || pg_catalog.to_char(pg_catalog.now(),'YYMMDD') || '-' ||
      pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
    'issued',pg_catalog.now(),'YER',v_subtotal,0,v_subtotal
  )
  ON CONFLICT (order_id) DO NOTHING
  RETURNING id INTO v_invoice;

  IF v_invoice IS NOT NULL THEN
    INSERT INTO public.customer_invoice_items(
      organization_id,invoice_id,product_id,item_code,description,unit,quantity,unit_price,
      discount_snapshot,promotion_discount_per_unit_snapshot,promotion_id_snapshot,
      promotion_title_snapshot,promotion_discount_type_snapshot,promotion_discount_value_snapshot,line_total
    )
    SELECT NEW.organization_id,v_invoice,oi.product_id,oi.item_code,oi.product_name_snapshot,
           oi.unit_snapshot,oi.quantity,oi.unit_price_snapshot,oi.discount_snapshot,
           oi.promotion_discount_per_unit_snapshot,oi.promotion_id_snapshot,oi.promotion_title_snapshot,
           oi.promotion_discount_type_snapshot,oi.promotion_discount_value_snapshot,oi.line_total
      FROM public.order_items oi
     WHERE oi.order_id=NEW.id;

    UPDATE public.customers
       SET current_balance=COALESCE(current_balance,0)+v_subtotal,
           updated_at=pg_catalog.now()
     WHERE id=NEW.customer_id
       AND organization_id=NEW.organization_id;
  END IF;

  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.issue_invoice_for_confirmed_order() FROM PUBLIC, anon, authenticated;

-- SOURCE: 20261019170000_accountant_catalog_price_boundary.sql
CREATE OR REPLACE FUNCTION public.get_storefront_product_prices(
  p_product_ids uuid[],
  p_quantity numeric DEFAULT 1
)
RETURNS TABLE(product_id uuid, unit_price numeric(15,2))
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
  v_customer_id uuid;
  v_tier text := 'retail';
  v_customer_status text;
  v_is_staff boolean := false;
BEGIN
  IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids) = 0 THEN
    RETURN;
  END IF;

  IF pg_catalog.cardinality(p_product_ids) > 500
     OR pg_catalog.array_position(p_product_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product batch must contain at most 500 non-null ids';
  END IF;

  IF p_quantity IS NULL
     OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity <> pg_catalog.trunc(p_quantity)
     OR p_quantity < 1
     OR p_quantity > 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='price quantity must be an integer between 1 and 10000';
  END IF;

  IF auth.uid() IS NULL THEN
    v_organization_id := public.public_storefront_organization_id();
  ELSE
    SELECT p.id, p.organization_id,
           (
             EXISTS (
               SELECT 1
                 FROM public.user_roles r
                WHERE r.profile_id = p.id
                  AND r.role IN ('admin','manager','staff')
             )
             AND NOT EXISTS (
               SELECT 1
                 FROM public.user_roles r
                WHERE r.profile_id = p.id
                  AND r.role = 'accountant'
             )
           )
      INTO v_profile_id, v_organization_id, v_is_staff
      FROM public.profiles p
     WHERE p.auth_user_id = auth.uid()
       AND p.is_active = true
     ORDER BY p.created_at, p.id
     LIMIT 1;

    IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active profile and organization required to resolve catalog prices';
    END IF;

    IF NOT v_is_staff THEN
      v_customer_id := public.current_customer_id();
      IF v_customer_id IS NOT NULL THEN
        SELECT c.status, c.tier
          INTO v_customer_status, v_tier
          FROM public.customers c
         WHERE c.id = v_customer_id
           AND c.organization_id = v_organization_id;
        IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
          v_tier := 'retail';
        ELSE
          v_tier := coalesce(nullif(v_tier,''),'retail');
        END IF;
      ELSE
        v_tier := 'retail';
      END IF;
    END IF;
  END IF;

  IF v_organization_id IS NULL
     OR NOT EXISTS (
       SELECT 1
         FROM public.organizations o
        WHERE o.id = v_organization_id
          AND o.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active storefront organization is required';
  END IF;

  RETURN QUERY
    SELECT p.id,
           CASE WHEN v_is_staff THEN pg_catalog.round(p.base_price,2)
                ELSE (
                  SELECT resolved.net_unit_price
                    FROM public.resolve_active_promotion_price(
                      p.id,
                      v_organization_id,
                      public.customer_product_unit_price(p.id, v_organization_id, v_tier, p_quantity)
                    ) AS resolved
                )
           END::numeric(15,2)
      FROM public.products p
     WHERE p.id = ANY(p_product_ids)
       AND p.organization_id = v_organization_id
       AND p.status = 'active'
     ORDER BY p.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) IS
  'Returns only caller-specific display prices. Admin/manager/operational staff may read base list price; finance-only accountants resolve the safe retail/customer tier and active promotion price.';

-- SOURCE: 20261019180000_company_member_promotion_checkout.sql
CREATE OR REPLACE FUNCTION public.place_order(
  _items jsonb,
  _notes text,
  _business_name text,
  _contact_name text,
  _phone text,
  _payment_terms text DEFAULT 'cash_on_delivery',
  _idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer uuid;
  v_tier text := 'retail';
  v_customer_status text := 'pending';
  v_credit_limit numeric(15,2) := 0;
  v_current_balance numeric(15,2) := 0;
  v_order uuid;
  v_order_no text;
  v_total numeric(15,2) := 0;
  v_total_items integer := 0;
  v_line jsonb;
  v_aggregated record;
  v_payload_hash text;
  v_existing_hash text;
  v_existing_terms text;
  v_existing_order uuid;
  v_existing_order_no text;
  v_existing_total numeric(15,2);
  v_product_id uuid;
  v_quantity numeric(15,3);
  v_product public.products%ROWTYPE;
  v_unit_price numeric(15,2);
  v_line_total numeric(15,2);
  v_discount_per_unit numeric(15,2) := 0;
  v_discount_total numeric(15,2) := 0;
  v_promotion record;
  v_key text := nullif(pg_catalog.btrim(coalesce(_idempotency_key,'')),'');
  v_terms text := pg_catalog.lower(pg_catalog.btrim(coalesce(_payment_terms,'cash_on_delivery')));
BEGIN
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يجب تسجيل الدخول'; END IF;
  IF NOT public.current_customer_can('orders.create') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='company member is not allowed to place orders';
  END IF;
  IF v_key IS NULL OR pg_catalog.length(v_key)<16 OR pg_catalog.length(v_key)>128
     OR v_key !~ '^[A-Za-z0-9_-]+$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح محاولة الطلب غير صالح؛ حدّث الصفحة وحاول مرة أخرى';
  END IF;
  IF v_terms NOT IN ('cash_on_delivery','credit') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='شروط الدفع غير صالحة';
  END IF;
  IF _items IS NULL OR pg_catalog.jsonb_typeof(_items)<>'array'
     OR pg_catalog.jsonb_array_length(_items)<1 OR pg_catalog.jsonb_array_length(_items)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب أن تحتوي السلة على صنف واحد إلى 100 صنف';
  END IF;
  IF pg_catalog.length(pg_catalog.btrim(coalesce(_contact_name,'')))<2
     OR pg_catalog.length(pg_catalog.btrim(coalesce(_phone,'')))<6 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الاسم ورقم الهاتف مطلوبان';
  END IF;

  -- Validate all lines before computing a stable payload fingerprint or looking up a replay.
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(_items) LOOP
    BEGIN
      v_product_id := (v_line->>'product_id')::uuid;
      v_quantity := (v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='رمز المنتج أو الكمية غير صالح';
    END;
    IF v_product_id IS NULL OR v_quantity IS NULL OR v_quantity<>pg_catalog.trunc(v_quantity)
       OR v_quantity<1 OR v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الكمية يجب أن تكون عددًا صحيحًا بين 1 و10000';
    END IF;
  END LOOP;

  SELECT pg_catalog.md5(pg_catalog.jsonb_build_object(
    'items',coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('product_id',item.product_id::text,'quantity',item.quantity) ORDER BY item.product_id),'[]'::jsonb),
    'notes',pg_catalog.left(coalesce(_notes,''),1000),
    'business_name',pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
    'contact_name',pg_catalog.left(pg_catalog.btrim(_contact_name),120),
    'phone',pg_catalog.left(pg_catalog.btrim(_phone),40),
    'payment_terms',v_terms
  )::text) INTO v_payload_hash
  FROM (
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
  ) AS item;

  -- Serialize submissions from the same authenticated profile using the same retry key.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_profile::text || ':' || v_key,0));

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
   FOR UPDATE;
  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='حسابك غير مرتبط بمؤسسة نشطة';
  END IF;

  -- If the same submission already committed, return the original server result.
  SELECT o.id,o.order_number,o.total_amount,o.idempotency_payload_hash,o.payment_terms
    INTO v_existing_order,v_existing_order_no,v_existing_total,v_existing_hash,v_existing_terms
    FROM public.orders o
   WHERE o.organization_id=v_org AND o.created_by=v_profile AND o.idempotency_key=v_key
   LIMIT 1;
  IF FOUND THEN
    IF v_existing_hash IS DISTINCT FROM v_payload_hash THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح منع التكرار استُخدم سابقًا لبيانات طلب مختلفة؛ راجع طلباتك قبل إنشاء طلب جديد';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing_order,'order_number',v_existing_order_no,'total_amount',v_existing_total,
      'payment_terms',v_existing_terms,'idempotent_replay',true
    );
  END IF;

  SELECT c.id,c.tier,c.status,coalesce(c.credit_limit,0),coalesce(c.current_balance,0)
    INTO v_customer,v_tier,v_customer_status,v_credit_limit,v_current_balance
    FROM public.customers c
   WHERE c.id=public.current_customer_id() AND c.organization_id=v_org
   ORDER BY c.created_at
   LIMIT 1
   FOR UPDATE;

  IF v_customer IS NULL THEN
    INSERT INTO public.customers(
      organization_id,profile_id,customer_code,business_name,contact_name,phone,email,tier,status
    )
    VALUES(
      v_org,v_profile,
      'CUST-'||pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
      pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
      pg_catalog.left(pg_catalog.btrim(_contact_name),120),
      pg_catalog.left(pg_catalog.btrim(_phone),40),
      (SELECT p.email FROM public.profiles p WHERE p.id=v_profile),
      'retail','pending'
    )
    RETURNING id,tier,status,coalesce(credit_limit,0),coalesce(current_balance,0)
      INTO v_customer,v_tier,v_customer_status,v_credit_limit,v_current_balance;
  END IF;

  v_tier := coalesce(nullif(v_tier,''),'retail');
  IF v_customer_status<>'approved' THEN v_tier:='retail'; END IF;
  v_order_no := 'ORD-'||pg_catalog.to_char(pg_catalog.now(),'YYMMDD')||'-'||
    pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8));

  INSERT INTO public.orders(
    organization_id,customer_id,order_number,status,notes,created_by,idempotency_key,payment_terms,
    business_name_snapshot,contact_name_snapshot,phone_snapshot,idempotency_payload_hash
  )
  VALUES(
    v_org,v_customer,v_order_no,'pending',
    pg_catalog.left(coalesce(_notes,''),1000),v_profile,v_key,v_terms,
    pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
    pg_catalog.left(pg_catalog.btrim(_contact_name),120),pg_catalog.left(pg_catalog.btrim(_phone),40),v_payload_hash
  )
  RETURNING id INTO v_order;

  -- Consolidate duplicate product rows and price each aggregate using the customer's tier.
  FOR v_aggregated IN
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
     ORDER BY (entry.value->>'product_id')::uuid
  LOOP
    v_product_id := v_aggregated.product_id;
    v_quantity := v_aggregated.quantity;
    IF v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='إجمالي كمية الصنف الواحد لا يمكن أن يتجاوز 10000';
    END IF;

    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active'
     FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='أحد المنتجات غير متاح في مؤسستك'; END IF;

    v_unit_price:=public.customer_product_unit_price(v_product.id,v_org,v_tier,v_quantity);
    SELECT * INTO v_promotion
      FROM public.resolve_active_promotion_price(v_product.id,v_org,v_unit_price);
    v_discount_per_unit := v_promotion.discount_per_unit;
    v_discount_total := pg_catalog.round(v_discount_per_unit*v_quantity,2);
    v_line_total := pg_catalog.round((v_unit_price-v_discount_per_unit)*v_quantity,2);
    INSERT INTO public.order_items(
      order_id,product_id,item_code,product_name_snapshot,unit_snapshot,quantity,
      unit_price_snapshot,discount_snapshot,promotion_discount_per_unit_snapshot,
      promotion_id_snapshot,promotion_title_snapshot,promotion_discount_type_snapshot,
      promotion_discount_value_snapshot,line_total
    )
    VALUES(
      v_order,v_product.id,v_product.item_code,v_product.name,v_product.unit,v_quantity,
      v_unit_price,v_discount_total,v_discount_per_unit,
      v_promotion.promotion_id,v_promotion.promotion_title,v_promotion.discount_type,
      v_promotion.discount_value,v_line_total
    );
    v_total := v_total+v_line_total;
    v_total_items := v_total_items+1;
  END LOOP;

  IF v_terms='credit' THEN
    IF v_customer_status<>'approved' THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الدفع الآجل متاح للحسابات التجارية المعتمدة فقط';
    END IF;
    IF v_credit_limit<=0 OR v_current_balance+v_total>v_credit_limit THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تجاوز الطلب حد الائتمان المتاح؛ اختر الدفع عند الاستلام أو تواصل مع إدارة الحساب';
    END IF;
  END IF;

  UPDATE public.orders SET total_amount=v_total,total_items=v_total_items,updated_at=pg_catalog.now() WHERE id=v_order;
  INSERT INTO public.order_status_history(order_id,to_status,changed_by,notes)
  VALUES(v_order,'pending',v_profile,'طلب من متجر العميل');

  RETURN pg_catalog.jsonb_build_object(
    'id',v_order,'order_number',v_order_no,'total_amount',v_total,
    'payment_terms',v_terms,'idempotent_replay',false
  );
END;
$$;
REVOKE ALL ON FUNCTION public.place_order(jsonb,text,text,text,text,text,text) FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.place_order(jsonb,text,text,text,text,text,text) IS
  'Internal order command with server-derived company identity, capability checks, idempotency, server-side tier and promotion pricing, and immutable order-line pricing snapshots. The customer-facing submit_customer_order command is the authenticated entry point.';

-- SOURCE: 20261019190000_accountant_safe_promotion_prices.sql
CREATE OR REPLACE FUNCTION public.get_storefront_product_prices(
  p_product_ids uuid[],
  p_quantity numeric DEFAULT 1
)
RETURNS TABLE(product_id uuid, unit_price numeric(15,2))
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
  v_customer_id uuid;
  v_tier text := 'retail';
  v_customer_status text;
  v_is_staff boolean := false;
BEGIN
  IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids) = 0 THEN
    RETURN;
  END IF;

  IF pg_catalog.cardinality(p_product_ids) > 500
     OR pg_catalog.array_position(p_product_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product batch must contain at most 500 non-null ids';
  END IF;

  IF p_quantity IS NULL
     OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity <> pg_catalog.trunc(p_quantity)
     OR p_quantity < 1
     OR p_quantity > 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='price quantity must be an integer between 1 and 10000';
  END IF;

  IF auth.uid() IS NULL THEN
    v_organization_id := public.public_storefront_organization_id();
  ELSE
    SELECT p.id, p.organization_id,
           (
             EXISTS (
               SELECT 1
                 FROM public.user_roles r
                WHERE r.profile_id = p.id
                  AND r.role IN ('admin','manager','staff')
             )
             AND NOT EXISTS (
               SELECT 1
                 FROM public.user_roles r
                WHERE r.profile_id = p.id
                  AND r.role = 'accountant'
             )
           )
      INTO v_profile_id, v_organization_id, v_is_staff
      FROM public.profiles p
     WHERE p.auth_user_id = auth.uid()
       AND p.is_active = true
     ORDER BY p.created_at, p.id
     LIMIT 1;

    IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active profile and organization required to resolve catalog prices';
    END IF;

    IF NOT v_is_staff THEN
      v_customer_id := public.current_customer_id();
      IF v_customer_id IS NOT NULL THEN
        SELECT c.status, c.tier
          INTO v_customer_status, v_tier
          FROM public.customers c
         WHERE c.id = v_customer_id
           AND c.organization_id = v_organization_id;
        IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
          v_tier := 'retail';
        ELSE
          v_tier := coalesce(nullif(v_tier,''),'retail');
        END IF;
      ELSE
        v_tier := 'retail';
      END IF;
    END IF;
  END IF;

  IF v_organization_id IS NULL
     OR NOT EXISTS (
       SELECT 1
         FROM public.organizations o
        WHERE o.id = v_organization_id
          AND o.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active storefront organization is required';
  END IF;

  RETURN QUERY
    SELECT p.id,
           CASE WHEN v_is_staff THEN pg_catalog.round(p.base_price,2)
                ELSE (
                  SELECT resolved.net_unit_price
                    FROM public.resolve_active_promotion_price(
                      p.id,
                      v_organization_id,
                      public.customer_product_unit_price(p.id, v_organization_id, v_tier, p_quantity)
                    ) AS resolved
                )
           END::numeric(15,2)
      FROM public.products p
     WHERE p.id = ANY(p_product_ids)
       AND p.organization_id = v_organization_id
       AND p.status = 'active'
     ORDER BY p.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) IS
  'Returns caller-specific display prices with active campaign discounts. Any profile carrying the accountant role is not eligible for raw base-price output; finance-only accountants resolve the safe customer tier price.';

-- SOURCE: 20261019200000_admin_price_grid_inventory_summary.sql
CREATE OR REPLACE FUNCTION public.get_admin_product_price_grid_with_inventory()
RETURNS TABLE (
  id uuid,
  name text,
  item_code text,
  unit text,
  is_active boolean,
  base_price numeric,
  price_wholesale_of_wholesale numeric,
  price_wholesale numeric,
  price_retail numeric,
  quantity_on_hand_total numeric(15,3),
  quantity_reserved_total numeric(15,3),
  quantity_available_total numeric(15,3),
  reorder_point_total numeric(15,3),
  inventory_warehouse_count integer
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid := public.current_organization_id();
  v_profile_id uuid := public.current_profile_id();
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1
      FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id = p.id
     WHERE p.id = v_profile_id
       AND p.organization_id = v_organization_id
       AND p.auth_user_id = auth.uid()
       AND p.is_active = true
       AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='Price grid inventory summary requires an active admin or manager in this organization';
  END IF;

  RETURN QUERY
  SELECT
    p.id,
    p.name,
    p.item_code,
    p.unit,
    (p.status = 'active'),
    p.base_price,
    coalesce((
      SELECT pp.price FROM public.product_prices pp
       WHERE pp.product_id = p.id AND pp.tier = 'vip' AND pp.is_active
       ORDER BY pp.min_quantity ASC LIMIT 1
    ), p.base_price),
    coalesce((
      SELECT pp.price FROM public.product_prices pp
       WHERE pp.product_id = p.id AND pp.tier = 'wholesale' AND pp.is_active
       ORDER BY pp.min_quantity ASC LIMIT 1
    ), p.wholesale_price),
    coalesce((
      SELECT pp.price FROM public.product_prices pp
       WHERE pp.product_id = p.id AND pp.tier = 'retail' AND pp.is_active
       ORDER BY pp.min_quantity ASC LIMIT 1
    ), p.retail_price),
    inv.quantity_on_hand_total,
    inv.quantity_reserved_total,
    inv.quantity_available_total,
    inv.reorder_point_total,
    inv.inventory_warehouse_count
  FROM public.products p
  LEFT JOIN LATERAL (
    SELECT
      count(*)::integer AS balance_rows,
      count(DISTINCT w.id)::integer AS inventory_warehouse_count,
      sum(ib.quantity_on_hand)::numeric(15,3) AS quantity_on_hand_total,
      sum(ib.quantity_reserved)::numeric(15,3) AS quantity_reserved_total,
      sum(ib.quantity_available)::numeric(15,3) AS quantity_available_total,
      sum(coalesce(ib.reorder_point,0))::numeric(15,3) AS reorder_point_total
    FROM public.inventory_balances ib
    JOIN public.warehouses w
      ON w.id = ib.warehouse_id
     AND w.organization_id = v_organization_id
     AND w.is_active = true
    WHERE ib.product_id = p.id
  ) inv ON true
  WHERE p.organization_id = v_organization_id
  ORDER BY p.name, p.item_code, p.id;

  -- This function is an aggregate read model only. No browser path can write stock
  -- through the price grid or read cross-tenant warehouse rows via this result.
END;
$function$;
REVOKE ALL ON FUNCTION public.get_admin_product_price_grid_with_inventory() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_admin_product_price_grid_with_inventory() TO authenticated;
COMMENT ON FUNCTION public.get_admin_product_price_grid_with_inventory() IS
  'Active admin/manager only: returns saved price-grid values plus an aggregate over active warehouses in the current organization. NULL stock summaries mean no stock-balance rows exist; pricing import/save remains price-only.';

-- SOURCE: 20261019210000_store_executive_analytics.sql
CREATE OR REPLACE FUNCTION public.get_store_executive_analytics()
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

  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'لا تملك صلاحية قراءة التحليلات التنفيذية للمؤسسة الحالية.';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'generated_at', pg_catalog.now(),
    'kpis', pg_catalog.jsonb_build_object(
      'total_orders', (
        SELECT count(*)::bigint FROM public.orders o
         WHERE o.organization_id = v_org
      ),
      'eligible_sales', (
        SELECT COALESCE(sum(o.total_amount), 0)::numeric
          FROM public.orders o
         WHERE o.organization_id = v_org
           AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
      ),
      'pending_orders', (
        SELECT count(*)::bigint FROM public.orders o
         WHERE o.organization_id = v_org
           AND o.status IN ('new', 'received', 'reviewing', 'returned', 'approved',
                            'preparing', 'prepared', 'dispatched', 'pending', 'processing')
      ),
      'orders_last_30_days', (
        SELECT count(*)::bigint FROM public.orders o
         WHERE o.organization_id = v_org
           AND o.created_at >= (CURRENT_DATE - 29)::timestamp
           AND o.created_at < (CURRENT_DATE + 1)::timestamp
           AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
      ),
      'sales_last_30_days', (
        SELECT COALESCE(sum(o.total_amount), 0)::numeric FROM public.orders o
         WHERE o.organization_id = v_org
           AND o.created_at >= (CURRENT_DATE - 29)::timestamp
           AND o.created_at < (CURRENT_DATE + 1)::timestamp
           AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
      ),
      'customers_last_30_days', (
        SELECT count(DISTINCT o.customer_id)::bigint FROM public.orders o
         WHERE o.organization_id = v_org
           AND o.created_at >= (CURRENT_DATE - 29)::timestamp
           AND o.created_at < (CURRENT_DATE + 1)::timestamp
           AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
      ),
      'active_products', (
        SELECT count(*)::bigint FROM public.products p
         WHERE p.organization_id = v_org AND p.status = 'active'
      )
    ),
    'sales_trend', COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'day', days.day::date::text,
          'orders', COALESCE(rollup.order_count, 0),
          'sales', COALESCE(rollup.sales, 0)::numeric
        ) ORDER BY days.day
      )
      FROM pg_catalog.generate_series(
        (CURRENT_DATE - 29)::timestamp,
        CURRENT_DATE::timestamp,
        interval '1 day'
      ) AS days(day)
      LEFT JOIN (
        SELECT o.created_at::date AS day,
               count(*)::bigint AS order_count,
               COALESCE(sum(o.total_amount), 0)::numeric AS sales
          FROM public.orders o
         WHERE o.organization_id = v_org
           AND o.created_at >= (CURRENT_DATE - 29)::timestamp
           AND o.created_at < (CURRENT_DATE + 1)::timestamp
           AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
         GROUP BY o.created_at::date
      ) AS rollup ON rollup.day = days.day::date
    ), '[]'::jsonb),
    'top_products', COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'item_code', ranked.item_code,
          'product_name', ranked.product_name,
          'quantity', ranked.quantity,
          'sales', ranked.sales
        ) ORDER BY ranked.sales DESC, ranked.quantity DESC, ranked.product_name
      )
      FROM (
        SELECT COALESCE(NULLIF(pg_catalog.btrim(i.item_code), ''), '') AS item_code,
               COALESCE(NULLIF(pg_catalog.btrim(i.product_name_snapshot), ''),
                        NULLIF(pg_catalog.btrim(i.item_code), ''), 'صنف غير محدد') AS product_name,
               COALESCE(sum(i.quantity), 0)::numeric AS quantity,
               COALESCE(sum(i.line_total), 0)::numeric AS sales
          FROM public.order_items i
          JOIN public.orders o ON o.id = i.order_id
         WHERE o.organization_id = v_org
           AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
         GROUP BY COALESCE(NULLIF(pg_catalog.btrim(i.item_code), ''), ''),
                  COALESCE(NULLIF(pg_catalog.btrim(i.product_name_snapshot), ''),
                           NULLIF(pg_catalog.btrim(i.item_code), ''), 'صنف غير محدد')
         ORDER BY COALESCE(sum(i.line_total), 0) DESC,
                  COALESCE(sum(i.quantity), 0) DESC,
                  COALESCE(NULLIF(pg_catalog.btrim(i.product_name_snapshot), ''),
                           NULLIF(pg_catalog.btrim(i.item_code), ''), 'صنف غير محدد')
         LIMIT 5
      ) AS ranked
    ), '[]'::jsonb),
    'top_customers', COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'customer_id', ranked.customer_id,
          'customer_name', ranked.customer_name,
          'order_count', ranked.order_count,
          'sales', ranked.sales
        ) ORDER BY ranked.sales DESC, ranked.order_count DESC, ranked.customer_name
      )
      FROM (
        SELECT c.id AS customer_id,
               COALESCE(NULLIF(pg_catalog.btrim(c.company_name), ''),
                        NULLIF(pg_catalog.btrim(c.full_name), ''), 'عميل غير محدد') AS customer_name,
               count(*)::bigint AS order_count,
               COALESCE(sum(o.total_amount), 0)::numeric AS sales
          FROM public.orders o
          JOIN public.customers c
            ON c.id = o.customer_id AND c.organization_id = o.organization_id
         WHERE o.organization_id = v_org
           AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
         GROUP BY c.id, c.company_name, c.full_name
         ORDER BY COALESCE(sum(o.total_amount), 0) DESC, count(*) DESC,
                  COALESCE(NULLIF(pg_catalog.btrim(c.company_name), ''),
                           NULLIF(pg_catalog.btrim(c.full_name), ''), 'عميل غير محدد')
         LIMIT 5
      ) AS ranked
    ), '[]'::jsonb)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_store_executive_analytics() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_store_executive_analytics() TO authenticated;
COMMENT ON FUNCTION public.get_store_executive_analytics() IS
  'Tenant-scoped aggregate analytics for current store orders; excludes cancelled/rejected orders from sales and ranks products/customers from order snapshots.';
DO $block$
BEGIN
  IF has_function_privilege('anon', 'public.get_store_executive_analytics()', 'EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute store executive analytics';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.get_store_executive_analytics()', 'EXECUTE') THEN
    RAISE EXCEPTION 'authenticated must execute store executive analytics';
  END IF;
END;
$block$;

-- SOURCE: 20261019220000_staff_customer_360_summary.sql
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
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() OR NOT EXISTS (
    SELECT 1
      FROM public.profiles p
     WHERE p.id = v_actor
       AND p.auth_user_id = auth.uid()
       AND p.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'صلاحية موظف نشط مطلوبة لفتح ملف العميل 360.';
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
  'Staff-only, tenant-scoped customer 360 with full-ledger order/finance aggregates, bounded detail lists, frequently purchased products and deterministic follow-up signals.';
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

-- SOURCE: 20261019230000_purchase_orders_and_receiving.sql
CREATE SEQUENCE IF NOT EXISTS public.purchase_order_number_seq;
CREATE SEQUENCE IF NOT EXISTS public.purchase_receipt_number_seq;
CREATE TABLE IF NOT EXISTS public.purchase_orders (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  purchase_order_number text NOT NULL,
  supplier_id uuid NOT NULL REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','submitted','partially_received','received','cancelled')),
  notes text,
  total_cost numeric(15,2),
  idempotency_key text NOT NULL,
  payload_fingerprint text NOT NULL,
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  submitted_by uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  submitted_at timestamptz,
  cancelled_by uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  cancelled_at timestamptz,
  cancellation_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(organization_id,purchase_order_number),
  UNIQUE(organization_id,idempotency_key)
);
GRANT ALL ON TABLE public."purchase_orders" TO service_role;
CREATE TABLE IF NOT EXISTS public.purchase_order_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  purchase_order_id uuid NOT NULL REFERENCES public.purchase_orders(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  item_code_snapshot text NOT NULL,
  product_name_snapshot text NOT NULL,
  unit_snapshot text,
  quantity_ordered numeric(15,3) NOT NULL CHECK (quantity_ordered > 0),
  quantity_received numeric(15,3) NOT NULL DEFAULT 0 CHECK (quantity_received >= 0),
  unit_cost numeric(15,2),
  line_total numeric(15,2),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(purchase_order_id,product_id),
  CHECK (quantity_received <= quantity_ordered)
);
GRANT ALL ON TABLE public."purchase_order_items" TO service_role;
CREATE TABLE IF NOT EXISTS public.purchase_receipts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  purchase_order_id uuid NOT NULL REFERENCES public.purchase_orders(id) ON DELETE RESTRICT,
  receipt_number text NOT NULL,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  notes text,
  received_cost numeric(15,2),
  idempotency_key text NOT NULL,
  payload_fingerprint text NOT NULL,
  received_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  received_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(organization_id,receipt_number),
  UNIQUE(organization_id,idempotency_key)
);
GRANT ALL ON TABLE public."purchase_receipts" TO service_role;
CREATE TABLE IF NOT EXISTS public.purchase_receipt_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  receipt_id uuid NOT NULL REFERENCES public.purchase_receipts(id) ON DELETE RESTRICT,
  purchase_order_item_id uuid NOT NULL REFERENCES public.purchase_order_items(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  quantity_received numeric(15,3) NOT NULL CHECK (quantity_received > 0),
  unit_cost numeric(15,2),
  line_total numeric(15,2),
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."purchase_receipt_items" TO service_role;
CREATE INDEX IF NOT EXISTS purchase_orders_inbox_idx
  ON public.purchase_orders(organization_id,status,created_at DESC);
CREATE INDEX IF NOT EXISTS purchase_order_items_parent_idx
  ON public.purchase_order_items(organization_id,purchase_order_id);
CREATE INDEX IF NOT EXISTS purchase_receipts_parent_idx
  ON public.purchase_receipts(organization_id,purchase_order_id,received_at DESC);
CREATE INDEX IF NOT EXISTS purchase_receipt_items_parent_idx
  ON public.purchase_receipt_items(organization_id,receipt_id);
ALTER TABLE public.purchase_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_order_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_receipt_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.purchase_orders,public.purchase_order_items,public.purchase_receipts,public.purchase_receipt_items FROM PUBLIC,anon,authenticated;
GRANT ALL ON TABLE public.purchase_orders,public.purchase_order_items,public.purchase_receipts,public.purchase_receipt_items TO service_role;
REVOKE ALL ON SEQUENCE public.purchase_order_number_seq,public.purchase_receipt_number_seq FROM PUBLIC,anon,authenticated;
GRANT USAGE,SELECT,UPDATE ON SEQUENCE public.purchase_order_number_seq,public.purchase_receipt_number_seq TO service_role;
CREATE OR REPLACE FUNCTION public.purchase_orders_can_manage()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1
      FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id=p.id
     WHERE p.id=public.current_profile_id()
       AND p.auth_user_id=auth.uid()
       AND p.is_active
       AND p.organization_id=public.current_organization_id()
       AND r.role IN ('admin','manager')
  );
$function$;
REVOKE ALL ON FUNCTION public.purchase_orders_can_manage() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.purchase_orders_can_manage() TO authenticated;
CREATE OR REPLACE FUNCTION public.purchase_order_detail(p_purchase_order_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'id',po.id,
    'organization_id',po.organization_id,
    'purchase_order_number',po.purchase_order_number,
    'supplier_id',po.supplier_id,
    'supplier_name',s.name,
    'supplier_code',s.supplier_code,
    'warehouse_id',po.warehouse_id,
    'warehouse_name',w.name,
    'status',po.status,
    'notes',po.notes,
    'total_cost',po.total_cost,
    'created_by',po.created_by,
    'submitted_by',po.submitted_by,
    'submitted_at',po.submitted_at,
    'cancelled_by',po.cancelled_by,
    'cancelled_at',po.cancelled_at,
    'cancellation_reason',po.cancellation_reason,
    'created_at',po.created_at,
    'updated_at',po.updated_at,
    'items',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',poi.id,
        'product_id',poi.product_id,
        'item_code',poi.item_code_snapshot,
        'product_name',poi.product_name_snapshot,
        'unit',poi.unit_snapshot,
        'quantity_ordered',poi.quantity_ordered,
        'quantity_received',poi.quantity_received,
        'remaining_quantity',poi.quantity_ordered-poi.quantity_received,
        'unit_cost',poi.unit_cost,
        'line_total',poi.line_total
      ) ORDER BY poi.product_name_snapshot,poi.item_code_snapshot,poi.id)
      FROM public.purchase_order_items poi
      WHERE poi.purchase_order_id=po.id AND poi.organization_id=po.organization_id
    ),'[]'::jsonb)
  )
  FROM public.purchase_orders po
  JOIN public.suppliers s ON s.id=po.supplier_id AND s.organization_id=po.organization_id
  JOIN public.warehouses w ON w.id=po.warehouse_id AND w.organization_id=po.organization_id
  WHERE po.id=p_purchase_order_id;
$function$;
REVOKE ALL ON FUNCTION public.purchase_order_detail(uuid) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.fetch_purchase_orders()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_org uuid; v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required for purchase orders';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization required for purchase orders';
  END IF;
  SELECT COALESCE(pg_catalog.jsonb_agg(public.purchase_order_detail(listed.id)
    ORDER BY listed.created_at DESC,listed.id DESC),'[]'::jsonb)
    INTO v_result
    FROM (
      SELECT po.id,po.created_at
        FROM public.purchase_orders po
       WHERE po.organization_id=v_org
       ORDER BY po.created_at DESC,po.id DESC
       LIMIT 500
    ) listed;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_orders() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_orders() TO authenticated;
CREATE OR REPLACE FUNCTION public.create_purchase_order(
  p_supplier_id uuid,p_warehouse_id uuid,p_lines jsonb,p_notes text,p_idempotency_key text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_line jsonb;
  v_product public.products%ROWTYPE;
  v_product_id uuid;
  v_quantity numeric(15,3);
  v_unit_cost numeric(15,2);
  v_line_total numeric(15,2);
  v_total numeric(15,2):=0;
  v_costs_complete boolean:=true;
  v_count integer:=0;
  v_po_id uuid;
  v_fingerprint text;
  v_existing public.purchase_orders%ROWTYPE;
  v_po_number text;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to create purchase orders';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization required'; END IF;
  IF p_supplier_id IS NULL OR p_warehouse_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier and warehouse are required';
  END IF;
  IF p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid purchase order idempotency key';
  END IF;
  IF p_notes IS NOT NULL AND pg_catalog.char_length(p_notes)>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='purchase order notes exceed 2000 characters';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array'
     OR pg_catalog.jsonb_array_length(p_lines)<1 OR pg_catalog.jsonb_array_length(p_lines)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='purchase order must contain between 1 and 100 items';
  END IF;
  PERFORM 1 FROM public.suppliers s
   WHERE s.id=p_supplier_id AND s.organization_id=v_org AND s.status='active'
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active supplier is not available in this organization'; END IF;
  PERFORM 1 FROM public.warehouses w
   WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active warehouse is not available in this organization'; END IF;

  v_fingerprint:=pg_catalog.md5(p_supplier_id::text||'|'||p_warehouse_id::text||'|'||COALESCE(p_notes,'')||'|'||p_lines::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':purchase-order:'||p_idempotency_key,0));
  SELECT po.* INTO v_existing FROM public.purchase_orders po
   WHERE po.organization_id=v_org AND po.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='purchase order idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object('purchase_order',public.purchase_order_detail(v_existing.id),'idempotent_replay',true);
  END IF;

  INSERT INTO public.purchase_orders(
    organization_id,purchase_order_number,supplier_id,warehouse_id,status,notes,idempotency_key,
    payload_fingerprint,created_by
  ) VALUES(
    v_org,'PO-'||pg_catalog.to_char(pg_catalog.now(),'YYYYMMDD')||'-'||
      pg_catalog.lpad(pg_catalog.nextval('public.purchase_order_number_seq'::regclass)::text,6,'0'),
    p_supplier_id,p_warehouse_id,'draft',NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),''),p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING id,purchase_order_number INTO v_po_id,v_po_number;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    IF pg_catalog.jsonb_typeof(v_line)<>'object'
       OR pg_catalog.jsonb_typeof(v_line->'product_id')<>'string'
       OR pg_catalog.jsonb_typeof(v_line->'quantity')<>'number' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each purchase order item requires product_id and numeric quantity';
    END IF;
    v_product_id:=(v_line->>'product_id')::uuid;
    v_quantity:=(v_line->>'quantity')::numeric;
    IF v_quantity<=0 OR v_quantity>999999999999.999 OR pg_catalog.round(v_quantity,3)<>v_quantity THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ordered quantity must be positive with at most three decimals';
    END IF;
    IF EXISTS (SELECT 1 FROM public.purchase_order_items poi WHERE poi.purchase_order_id=v_po_id AND poi.product_id=v_product_id) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='duplicate product line in purchase order';
    END IF;
    SELECT p.* INTO v_product FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active' FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='product is unavailable in the active organization'; END IF;
    v_unit_cost:=NULL;
    IF v_line ? 'unit_cost' AND v_line->'unit_cost'<>'null'::jsonb THEN
      IF pg_catalog.jsonb_typeof(v_line->'unit_cost')<>'number' THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unit cost must be numeric or null';
      END IF;
      v_unit_cost:=(v_line->>'unit_cost')::numeric;
      IF v_unit_cost<0 OR v_unit_cost>9999999999999.99 OR pg_catalog.round(v_unit_cost,2)<>v_unit_cost THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unit cost must be non-negative with at most two decimals';
      END IF;
    END IF;
    v_line_total:=CASE WHEN v_unit_cost IS NULL THEN NULL ELSE (v_quantity*v_unit_cost)::numeric(15,2) END;
    IF v_line_total IS NULL THEN v_costs_complete:=false; ELSE v_total:=v_total+v_line_total; END IF;
    INSERT INTO public.purchase_order_items(
      organization_id,purchase_order_id,product_id,item_code_snapshot,product_name_snapshot,unit_snapshot,
      quantity_ordered,unit_cost,line_total
    ) VALUES(v_org,v_po_id,v_product.id,v_product.item_code,v_product.name,v_product.unit,v_quantity,v_unit_cost,v_line_total);
    v_count:=v_count+1;
  END LOOP;
  UPDATE public.purchase_orders SET total_cost=CASE WHEN v_costs_complete THEN v_total ELSE NULL END,updated_at=now()
   WHERE id=v_po_id;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'purchase_order.created','purchase_order',v_po_id,
    pg_catalog.jsonb_build_object('purchase_order_number',v_po_number,'supplier_id',p_supplier_id,
      'warehouse_id',p_warehouse_id,'line_count',v_count,'total_cost',CASE WHEN v_costs_complete THEN v_total ELSE NULL END));
  RETURN pg_catalog.jsonb_build_object('purchase_order',public.purchase_order_detail(v_po_id),'idempotent_replay',false);
END;
$function$;
CREATE OR REPLACE FUNCTION public.submit_purchase_order(p_purchase_order_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid; v_po public.purchase_orders%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to submit purchase orders';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT po.* INTO v_po FROM public.purchase_orders po WHERE po.id=p_purchase_order_id AND po.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='purchase order is not available in this organization'; END IF;
  IF v_po.status='draft' THEN
    UPDATE public.purchase_orders SET status='submitted',submitted_by=v_actor,submitted_at=now(),updated_at=now() WHERE id=v_po.id;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES(v_org,v_actor,'purchase_order.submitted','purchase_order',v_po.id,
      pg_catalog.jsonb_build_object('status','draft'),pg_catalog.jsonb_build_object('status','submitted'));
  ELSIF v_po.status NOT IN ('submitted','partially_received') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only draft purchase orders can be submitted';
  END IF;
  RETURN pg_catalog.jsonb_build_object('purchase_order',public.purchase_order_detail(v_po.id),'idempotent_replay',v_po.status<>'draft');
END;
$function$;
CREATE OR REPLACE FUNCTION public.cancel_purchase_order(p_purchase_order_id uuid,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid; v_po public.purchase_orders%ROWTYPE; v_reason text:=pg_catalog.btrim(COALESCE(p_reason,''));
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to cancel purchase orders';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT po.* INTO v_po FROM public.purchase_orders po WHERE po.id=p_purchase_order_id AND po.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='purchase order is not available in this organization'; END IF;
  IF v_po.status='cancelled' THEN RETURN pg_catalog.jsonb_build_object('purchase_order',public.purchase_order_detail(v_po.id),'idempotent_replay',true); END IF;
  IF v_po.status NOT IN ('draft','submitted') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='purchase order cannot be cancelled after receiving has begun';
  END IF;
  IF v_reason='' OR pg_catalog.char_length(v_reason)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a cancellation reason between 1 and 1000 characters is required';
  END IF;
  UPDATE public.purchase_orders SET status='cancelled',cancelled_by=v_actor,cancelled_at=now(),cancellation_reason=v_reason,updated_at=now()
   WHERE id=v_po.id;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'purchase_order.cancelled','purchase_order',v_po.id,
    pg_catalog.jsonb_build_object('status',v_po.status),pg_catalog.jsonb_build_object('status','cancelled','reason',v_reason));
  RETURN pg_catalog.jsonb_build_object('purchase_order',public.purchase_order_detail(v_po.id),'idempotent_replay',false);
END;
$function$;
CREATE OR REPLACE FUNCTION public.receive_purchase_order(
  p_purchase_order_id uuid,p_lines jsonb,p_notes text,p_idempotency_key text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_po public.purchase_orders%ROWTYPE;
  v_line jsonb; v_item public.purchase_order_items%ROWTYPE;
  v_item_id uuid; v_qty numeric(15,3); v_seen uuid[]:=ARRAY[]::uuid[];
  v_receipt_id uuid; v_receipt_number text; v_existing public.purchase_receipts%ROWTYPE;
  v_fingerprint text; v_total numeric(15,2):=0; v_line_total numeric(15,2); v_costs_complete boolean:=true;
  v_balance public.inventory_balances%ROWTYPE; v_new_available numeric(15,3);
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to receive purchase orders';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT po.* INTO v_po FROM public.purchase_orders po WHERE po.id=p_purchase_order_id AND po.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='purchase order is not available in this organization'; END IF;
  IF p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid receipt idempotency key';
  END IF;
  IF p_notes IS NOT NULL AND pg_catalog.char_length(p_notes)>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt notes exceed 2000 characters';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array'
     OR pg_catalog.jsonb_array_length(p_lines)<1 OR pg_catalog.jsonb_array_length(p_lines)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt must contain between 1 and 100 item quantities';
  END IF;
  v_fingerprint:=pg_catalog.md5(v_po.id::text||'|'||COALESCE(p_notes,'')||'|'||p_lines::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':purchase-receipt:'||p_idempotency_key,0));
  SELECT r.* INTO v_existing FROM public.purchase_receipts r
   WHERE r.organization_id=v_org AND r.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='purchase receipt idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'purchase_order',public.purchase_order_detail(v_existing.purchase_order_id),
      'receipt',pg_catalog.jsonb_build_object('id',v_existing.id,'receipt_number',v_existing.receipt_number,'purchase_order_id',v_existing.purchase_order_id,'received_at',v_existing.received_at),
      'idempotent_replay',true
    );
  END IF;
  IF v_po.status NOT IN ('submitted','partially_received') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only submitted purchase orders with outstanding items can be received';
  END IF;
  -- Serialize stock intake to a warehouse, then lock ordered lines. This prevents concurrent
  -- receipts from racing the same available balance while preserving atomic ledger posting.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':purchase-receiving-warehouse:'||v_po.warehouse_id::text,0));

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    IF pg_catalog.jsonb_typeof(v_line)<>'object'
       OR pg_catalog.jsonb_typeof(v_line->'item_id')<>'string'
       OR pg_catalog.jsonb_typeof(v_line->'quantity')<>'number' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each receipt line requires item_id and numeric quantity';
    END IF;
    v_item_id:=(v_line->>'item_id')::uuid; v_qty:=(v_line->>'quantity')::numeric;
    IF v_item_id=ANY(v_seen) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='duplicate purchase order line in one receipt'; END IF;
    v_seen:=pg_catalog.array_append(v_seen,v_item_id);
    IF v_qty<=0 OR v_qty>999999999999.999 OR pg_catalog.round(v_qty,3)<>v_qty THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt quantity must be positive with at most three decimals';
    END IF;
    SELECT poi.* INTO v_item FROM public.purchase_order_items poi
     WHERE poi.id=v_item_id AND poi.purchase_order_id=v_po.id AND poi.organization_id=v_org FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='receipt line does not belong to this purchase order'; END IF;
    IF v_item.quantity_received+v_qty>v_item.quantity_ordered THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receipt quantity exceeds outstanding ordered quantity';
    END IF;
  END LOOP;

  INSERT INTO public.purchase_receipts(
    organization_id,purchase_order_id,receipt_number,warehouse_id,notes,idempotency_key,payload_fingerprint,received_by
  ) VALUES(
    v_org,v_po.id,'PR-'||pg_catalog.to_char(pg_catalog.now(),'YYYYMMDD')||'-'||
      pg_catalog.lpad(pg_catalog.nextval('public.purchase_receipt_number_seq'::regclass)::text,6,'0'),
    v_po.warehouse_id,NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),''),p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING id,receipt_number INTO v_receipt_id,v_receipt_number;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    v_item_id:=(v_line->>'item_id')::uuid; v_qty:=(v_line->>'quantity')::numeric;
    SELECT poi.* INTO v_item FROM public.purchase_order_items poi
     WHERE poi.id=v_item_id AND poi.purchase_order_id=v_po.id AND poi.organization_id=v_org FOR UPDATE;
    UPDATE public.purchase_order_items SET quantity_received=quantity_received+v_qty
     WHERE id=v_item.id;
    v_seen:=ARRAY[]::uuid[];

    INSERT INTO public.inventory_balances(product_id,warehouse_id,quantity_on_hand,quantity_reserved,reorder_point)
    SELECT p.id,v_po.warehouse_id,0,0,COALESCE(p.min_stock,0)
      FROM public.products p WHERE p.id=v_item.product_id AND p.organization_id=v_org
    ON CONFLICT(product_id,warehouse_id) DO NOTHING;
    SELECT ib.* INTO v_balance FROM public.inventory_balances ib
     WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_po.warehouse_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='could not initialize inventory balance for receipt'; END IF;
    UPDATE public.inventory_balances SET quantity_on_hand=quantity_on_hand+v_qty,last_movement_at=now(),updated_at=now()
     WHERE id=v_balance.id RETURNING quantity_available INTO v_new_available;

    v_item_id:=v_item.id;
    v_line_total:=CASE WHEN v_item.unit_cost IS NULL THEN NULL ELSE (v_qty*v_item.unit_cost)::numeric(15,2) END;
    IF v_line_total IS NULL THEN v_costs_complete:=false; ELSE v_total:=v_total+v_line_total; END IF;
    INSERT INTO public.purchase_receipt_items(
      organization_id,receipt_id,purchase_order_item_id,product_id,quantity_received,unit_cost,line_total
    ) VALUES(v_org,v_receipt_id,v_item.id,v_item.product_id,v_qty,v_item.unit_cost,v_line_total);
    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
    ) VALUES(v_item.product_id,v_po.warehouse_id,'purchase_receipt',v_qty,v_new_available,'purchase_receipt',v_receipt_id,
      COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),''),'استلام أمر شراء '||v_po.purchase_order_number),v_actor);
  END LOOP;

  UPDATE public.purchase_receipts SET received_cost=CASE WHEN v_costs_complete THEN v_total ELSE NULL END WHERE id=v_receipt_id;
  UPDATE public.purchase_orders po SET
    status=CASE WHEN NOT EXISTS(
      SELECT 1 FROM public.purchase_order_items poi WHERE poi.purchase_order_id=po.id AND poi.quantity_received<poi.quantity_ordered
    ) THEN 'received' ELSE 'partially_received' END,
    updated_at=now()
   WHERE po.id=v_po.id;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'purchase_order.received','purchase_receipt',v_receipt_id,
    pg_catalog.jsonb_build_object('purchase_order_id',v_po.id,'prior_status',v_po.status),
    pg_catalog.jsonb_build_object('receipt_number',v_receipt_number,'purchase_order_number',v_po.purchase_order_number,
      'received_lines',pg_catalog.jsonb_array_length(p_lines),'received_cost',CASE WHEN v_costs_complete THEN v_total ELSE NULL END));

  RETURN pg_catalog.jsonb_build_object(
    'purchase_order',public.purchase_order_detail(v_po.id),
    'receipt',pg_catalog.jsonb_build_object('id',v_receipt_id,'receipt_number',v_receipt_number,'purchase_order_id',v_po.id,'received_at',now()),
    'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.operational_tasks_from_purchase_order()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_label text:=NEW.purchase_order_number;
BEGIN
  IF TG_OP='UPDATE' AND OLD.status IS NOT DISTINCT FROM NEW.status THEN RETURN NEW; END IF;
  IF NEW.status IN ('submitted','partially_received') THEN
    PERFORM public.upsert_operational_task(NEW.organization_id,'استلام أمر الشراء '||v_label,
      'أمر شراء معتمد للتوريد وبانتظار الاستلام؛ لم يُرسل بريد أو رسالة للمورد تلقائيًا. راجع الكميات المستلمة والمتبقية في وحدة أوامر الشراء.',
      'warehouse','high','purchase_order_receiving','purchase-order-receiving:'||NEW.id::text,'purchase_orders',NEW.id,NULL,
      pg_catalog.jsonb_build_object('purchase_order_number',v_label,'status',NEW.status,'warehouse_id',NEW.warehouse_id),true);
  ELSIF NEW.status IN ('received','cancelled') THEN
    UPDATE public.ai_tasks SET status='completed',completed_at=COALESCE(completed_at,now()),completed_by=NULL,
      resolution_note=CASE WHEN NEW.status='received' THEN 'أُغلق تلقائيًا بعد استلام كامل أمر الشراء.' ELSE 'أُغلق تلقائيًا بعد إلغاء أمر الشراء.' END,
      updated_at=now()
    WHERE organization_id=NEW.organization_id AND source_entity_type='purchase_orders' AND source_entity_id=NEW.id
      AND task_role='warehouse' AND status IN ('pending','in_progress');
  END IF;
  RETURN NEW;
END;
$function$;
DROP TRIGGER IF EXISTS operational_tasks_purchase_order_event ON public.purchase_orders;
CREATE TRIGGER operational_tasks_purchase_order_event AFTER INSERT OR UPDATE ON public.purchase_orders
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_purchase_order();
REVOKE ALL ON FUNCTION public.create_purchase_order(uuid,uuid,jsonb,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.submit_purchase_order(uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.cancel_purchase_order(uuid,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.receive_purchase_order(uuid,jsonb,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_order(uuid,uuid,jsonb,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.submit_purchase_order(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.cancel_purchase_order(uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.receive_purchase_order(uuid,jsonb,text,text) TO authenticated;
COMMENT ON TABLE public.purchase_orders IS 'Tenant-scoped supplier purchase orders with server-derived identity, price snapshots, and idempotent status transitions.';
COMMENT ON TABLE public.purchase_receipts IS 'Posted physical receipts with unique idempotency keys and transactional stock ledger writes.';
COMMENT ON FUNCTION public.receive_purchase_order(uuid,jsonb,text,text) IS 'Atomic partial/full receiving; reconciles ordered quantities, locks stock state, writes inventory movements, audits the action, and replays identical requests safely.';
DO $block$
BEGIN
  IF has_table_privilege('anon','public.purchase_orders','SELECT')
     OR has_table_privilege('authenticated','public.purchase_orders','SELECT')
     OR has_table_privilege('anon','public.purchase_receipts','SELECT')
     OR has_table_privilege('authenticated','public.purchase_receipts','SELECT') THEN
    RAISE EXCEPTION 'purchase order/receipt table privileges must remain RPC-only';
  END IF;
  IF has_function_privilege('anon','public.create_purchase_order(uuid,uuid,jsonb,text,text)','EXECUTE')
     OR has_function_privilege('anon','public.receive_purchase_order(uuid,jsonb,text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'anon must not execute purchasing commands';
  END IF;
END;
$block$;

-- SOURCE: 20261019240000_inventory_transfer_batches.sql
CREATE TABLE IF NOT EXISTS public.inventory_transfer_batches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  source_warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  destination_warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  reason text NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 1000),
  idempotency_key text NOT NULL CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  payload jsonb NOT NULL CHECK (jsonb_typeof(payload) = 'array'),
  line_count integer NOT NULL CHECK (line_count BETWEEN 1 AND 200),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  CHECK (source_warehouse_id <> destination_warehouse_id),
  UNIQUE (organization_id, idempotency_key)
);
GRANT ALL ON TABLE public."inventory_transfer_batches" TO service_role;
CREATE INDEX IF NOT EXISTS inventory_transfer_batches_org_created_idx
  ON public.inventory_transfer_batches(organization_id, created_at DESC);
ALTER TABLE public.inventory_transfers
  ADD COLUMN IF NOT EXISTS batch_id uuid REFERENCES public.inventory_transfer_batches(id) ON DELETE RESTRICT;
CREATE INDEX IF NOT EXISTS inventory_transfers_batch_idx
  ON public.inventory_transfers(organization_id, batch_id, created_at DESC)
  WHERE batch_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS inventory_transfers_batch_product_unique
  ON public.inventory_transfers(batch_id, product_id)
  WHERE batch_id IS NOT NULL;
ALTER TABLE public.inventory_transfer_batches ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_transfer_batches FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.inventory_transfer_batches TO service_role;
CREATE OR REPLACE FUNCTION public.transfer_inventory_batch(
  p_source_warehouse_id uuid,
  p_destination_warehouse_id uuid,
  p_idempotency_key text,
  p_lines jsonb,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key, ''));
  v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason, '')), '');
  v_line jsonb;
  v_product_text text;
  v_product_id uuid;
  v_quantity numeric;
  v_product_ids uuid[] := ARRAY[]::uuid[];
  v_quantities numeric[] := ARRAY[]::numeric[];
  v_canonical_lines jsonb := '[]'::jsonb;
  v_line_count integer;
  v_index integer;
  v_warehouse record;
  v_warehouse_count integer := 0;
  v_product public.products%ROWTYPE;
  v_existing public.inventory_transfer_batches%ROWTYPE;
  v_batch public.inventory_transfer_batches%ROWTYPE;
  v_source_on_hand numeric(15,3);
  v_source_reserved numeric(15,3);
  v_source_available_after numeric(15,3);
  v_destination_available_after numeric(15,3);
  v_transfer_id uuid;
  v_transfer_ids jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active staff organization required for batch inventory transfer';
  END IF;
  IF p_source_warehouse_id IS NULL OR p_destination_warehouse_id IS NULL
     OR p_source_warehouse_id = p_destination_warehouse_id THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'two different warehouses are required';
  END IF;
  IF v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid batch-transfer idempotency key';
  END IF;
  IF v_reason IS NULL OR pg_catalog.char_length(v_reason) > 1000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'a transfer reason between 1 and 1000 characters is required';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines) <> 'array' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'transfer lines must be a JSON array';
  END IF;
  v_line_count := pg_catalog.jsonb_array_length(p_lines);
  IF v_line_count < 1 OR v_line_count > 200 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'a batch must contain between 1 and 200 product lines';
  END IF;

  -- Sorted product ids give all batches a stable lock order and stable retry payload.
  FOR v_line IN
    SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) AS j(value)
    ORDER BY value ->> 'product_id'
  LOOP
    IF pg_catalog.jsonb_typeof(v_line) <> 'object'
       OR v_line - 'product_id' - 'quantity' <> '{}'::jsonb
       OR pg_catalog.jsonb_typeof(v_line -> 'product_id') <> 'string'
       OR pg_catalog.jsonb_typeof(v_line -> 'quantity') <> 'number' THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'each transfer line must contain only product_id and numeric quantity';
    END IF;
    v_product_text := v_line ->> 'product_id';
    IF v_product_text !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid product UUID in batch transfer';
    END IF;
    v_product_id := v_product_text::uuid;
    IF v_product_id = ANY(v_product_ids) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'a product may appear only once in a batch transfer';
    END IF;
    v_quantity := (v_line ->> 'quantity')::numeric;
    IF v_quantity::text IN ('NaN', 'Infinity', '-Infinity')
       OR v_quantity <= 0 OR v_quantity > 999999999999.999
       OR pg_catalog.round(v_quantity, 3) <> v_quantity THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'transfer quantity must be positive with at most three decimals';
    END IF;
    v_product_ids := pg_catalog.array_append(v_product_ids, v_product_id);
    v_quantities := pg_catalog.array_append(v_quantities, v_quantity);
    v_canonical_lines := v_canonical_lines || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('product_id', v_product_id, 'quantity', v_quantity)
    );
  END LOOP;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':inventory-transfer-batch:' || v_key, 0)
  );
  SELECT b.* INTO v_existing
    FROM public.inventory_transfer_batches b
   WHERE b.organization_id = v_org AND b.idempotency_key = v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.source_warehouse_id IS DISTINCT FROM p_source_warehouse_id
       OR v_existing.destination_warehouse_id IS DISTINCT FROM p_destination_warehouse_id
       OR v_existing.reason IS DISTINCT FROM v_reason
       OR v_existing.payload IS DISTINCT FROM v_canonical_lines THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'batch-transfer idempotency key payload conflict';
    END IF;
    SELECT coalesce(pg_catalog.jsonb_agg(t.id ORDER BY t.product_id), '[]'::jsonb)
      INTO v_transfer_ids
      FROM public.inventory_transfers t
     WHERE t.organization_id = v_org AND t.batch_id = v_existing.id;
    RETURN pg_catalog.jsonb_build_object(
      'batch_id', v_existing.id, 'line_count', v_existing.line_count,
      'idempotent_replay', true, 'transfer_ids', v_transfer_ids
    );
  END IF;

  FOR v_warehouse IN
    SELECT w.id FROM public.warehouses w
     WHERE w.id IN (p_source_warehouse_id, p_destination_warehouse_id)
       AND w.organization_id = v_org AND w.is_active
     ORDER BY w.id
     FOR SHARE
  LOOP
    v_warehouse_count := v_warehouse_count + 1;
  END LOOP;
  IF v_warehouse_count <> 2 THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'source and destination warehouses must be active in the current organization';
  END IF;

  -- Product locks precede the same pair lock used by transfer_inventory, preventing
  -- overselling when a single-line transfer and a batch race for the same stock.
  FOR v_index IN 1..v_line_count LOOP
    v_product_id := v_product_ids[v_index];
    v_quantity := v_quantities[v_index];
    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id = v_product_id AND p.organization_id = v_org AND p.status = 'active'
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'a batch product is unavailable in this organization';
    END IF;
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        v_org::text || ':inventory-transfer-balance:' || v_product_id::text || ':' ||
        LEAST(p_source_warehouse_id::text, p_destination_warehouse_id::text) || ':' ||
        GREATEST(p_source_warehouse_id::text, p_destination_warehouse_id::text), 1
      )
    );
    SELECT ib.quantity_on_hand, ib.quantity_reserved
      INTO v_source_on_hand, v_source_reserved
      FROM public.inventory_balances ib
     WHERE ib.product_id = v_product_id AND ib.warehouse_id = p_source_warehouse_id
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'source warehouse has no verified stock balance for a batch product';
    END IF;
    IF v_source_reserved < 0 OR v_source_on_hand < v_source_reserved
       OR v_source_on_hand - v_source_reserved < v_quantity THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'insufficient available stock for a batch product';
    END IF;
    INSERT INTO public.inventory_balances(product_id, warehouse_id, quantity_on_hand, quantity_reserved, reorder_point)
    VALUES (v_product_id, p_destination_warehouse_id, 0, 0, coalesce(v_product.min_stock, 0))
    ON CONFLICT (product_id, warehouse_id) DO NOTHING;
    PERFORM 1 FROM public.inventory_balances ib
     WHERE ib.product_id = v_product_id AND ib.warehouse_id = p_destination_warehouse_id
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'destination stock balance could not be locked';
    END IF;
  END LOOP;

  INSERT INTO public.inventory_transfer_batches(
    organization_id, source_warehouse_id, destination_warehouse_id,
    reason, idempotency_key, payload, line_count, created_by
  ) VALUES (v_org, p_source_warehouse_id, p_destination_warehouse_id, v_reason, v_key, v_canonical_lines, v_line_count, v_actor)
  RETURNING * INTO v_batch;

  FOR v_index IN 1..v_line_count LOOP
    v_product_id := v_product_ids[v_index];
    v_quantity := v_quantities[v_index];
    INSERT INTO public.inventory_transfers(
      organization_id, product_id, source_warehouse_id, destination_warehouse_id,
      quantity, reason, idempotency_key, created_by, batch_id
    ) VALUES (
      v_org, v_product_id, p_source_warehouse_id, p_destination_warehouse_id,
      v_quantity, v_reason,
      'batch-line-' || pg_catalog.replace(v_batch.id::text, '-', '') || '-' ||
        pg_catalog.replace(v_product_id::text, '-', ''),
      v_actor, v_batch.id
    ) RETURNING id INTO v_transfer_id;

    UPDATE public.inventory_balances
       SET quantity_on_hand = quantity_on_hand - v_quantity,
           last_movement_at = pg_catalog.now(), updated_at = pg_catalog.now()
     WHERE product_id = v_product_id AND warehouse_id = p_source_warehouse_id
     RETURNING quantity_available INTO v_source_available_after;
    UPDATE public.inventory_balances
       SET quantity_on_hand = quantity_on_hand + v_quantity,
           last_movement_at = pg_catalog.now(), updated_at = pg_catalog.now()
     WHERE product_id = v_product_id AND warehouse_id = p_destination_warehouse_id
     RETURNING quantity_available INTO v_destination_available_after;

    INSERT INTO public.inventory_movements(
      product_id, warehouse_id, movement_type, quantity, balance_after,
      reference_type, reference_id, reason, created_by
    ) VALUES
      (v_product_id, p_source_warehouse_id, 'transfer_out', -v_quantity, v_source_available_after,
       'inventory_transfer', v_transfer_id, v_reason, v_actor),
      (v_product_id, p_destination_warehouse_id, 'transfer_in', v_quantity, v_destination_available_after,
       'inventory_transfer', v_transfer_id, v_reason, v_actor);
  END LOOP;

  INSERT INTO public.audit_logs(organization_id, actor_id, action, entity_type, entity_id, old_value, new_value)
  VALUES (
    v_org, v_actor, 'inventory.transfer.batch', 'inventory_transfer_batch', v_batch.id,
    pg_catalog.jsonb_build_object('source_warehouse_id', p_source_warehouse_id, 'destination_warehouse_id', p_destination_warehouse_id),
    pg_catalog.jsonb_build_object('line_count', v_line_count, 'reason', v_reason, 'idempotency_key', v_key, 'lines', v_canonical_lines)
  );
  SELECT coalesce(pg_catalog.jsonb_agg(t.id ORDER BY t.product_id), '[]'::jsonb)
    INTO v_transfer_ids
    FROM public.inventory_transfers t
   WHERE t.organization_id = v_org AND t.batch_id = v_batch.id;
  RETURN pg_catalog.jsonb_build_object(
    'batch_id', v_batch.id, 'line_count', v_line_count,
    'idempotent_replay', false, 'transfer_ids', v_transfer_ids
  );
END;
$$;
REVOKE ALL ON FUNCTION public.transfer_inventory_batch(uuid, uuid, text, jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.transfer_inventory_batch(uuid, uuid, text, jsonb, text) TO authenticated;
COMMENT ON FUNCTION public.transfer_inventory_batch(uuid, uuid, text, jsonb, text) IS
  'Atomic multi-product stock transfer with target-tenant authorization, sorted locking, reserved-stock protection, idempotent replay, per-product movements and one batch audit event.';
COMMENT ON TABLE public.inventory_transfer_batches IS
  'Audited multi-product transfer envelopes; each product transfer remains in inventory_transfers and its paired movement ledger.';
CREATE OR REPLACE FUNCTION public.list_inventory_transfer_history(p_limit integer DEFAULT 500)
RETURNS TABLE (
  id uuid,
  organization_id uuid,
  product_id uuid,
  source_warehouse_id uuid,
  destination_warehouse_id uuid,
  quantity numeric,
  reason text,
  created_by uuid,
  created_at timestamptz,
  batch_id uuid,
  product_name text,
  item_code text,
  unit text,
  source_warehouse_name text,
  destination_warehouse_name text,
  batch_line_count integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active staff organization required to read inventory transfer history';
  END IF;

  RETURN QUERY
  SELECT t.id, t.organization_id, t.product_id, t.source_warehouse_id, t.destination_warehouse_id,
         t.quantity::numeric, t.reason, t.created_by, t.created_at, t.batch_id,
         p.name::text, p.item_code::text, p.unit::text,
         sw.name::text, dw.name::text, b.line_count
    FROM public.inventory_transfers t
    LEFT JOIN public.products p
      ON p.id = t.product_id AND p.organization_id = t.organization_id
    LEFT JOIN public.warehouses sw
      ON sw.id = t.source_warehouse_id AND sw.organization_id = t.organization_id
    LEFT JOIN public.warehouses dw
      ON dw.id = t.destination_warehouse_id AND dw.organization_id = t.organization_id
    LEFT JOIN public.inventory_transfer_batches b
      ON b.id = t.batch_id AND b.organization_id = t.organization_id
   WHERE t.organization_id = v_org
   ORDER BY t.created_at DESC, t.id DESC
   LIMIT least(greatest(coalesce(p_limit, 500), 1), 500);
END;
$$;
REVOKE ALL ON FUNCTION public.list_inventory_transfer_history(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_inventory_transfer_history(integer) TO authenticated;
COMMENT ON FUNCTION public.list_inventory_transfer_history(integer) IS
  'Bounded read-only inventory transfer history for the authenticated active staff member and current organization; no client table SELECT is required.';

-- SOURCE: 20261020010000_accounting_general_ledger.sql
CREATE TABLE public.accounting_accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  code text NOT NULL,
  name text NOT NULL,
  account_type text NOT NULL CHECK (account_type IN ('asset','liability','equity','revenue','expense')),
  parent_account_id uuid,
  is_active boolean NOT NULL DEFAULT true,
  description text,
  created_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, code),
  UNIQUE (organization_id, id),
  CHECK (code ~ '^[A-Z0-9][A-Z0-9._-]{1,31}$'),
  CHECK (char_length(btrim(name)) BETWEEN 2 AND 160),
  CHECK (description IS NULL OR char_length(description) <= 500),
  CHECK (parent_account_id IS NULL OR parent_account_id <> id),
  CONSTRAINT accounting_accounts_parent_same_org_fk
    FOREIGN KEY (organization_id, parent_account_id)
    REFERENCES public.accounting_accounts(organization_id, id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."accounting_accounts" TO service_role;
CREATE INDEX accounting_accounts_org_type_code_idx
  ON public.accounting_accounts(organization_id, account_type, code);
CREATE TABLE public.accounting_journal_entries (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  entry_number bigint GENERATED ALWAYS AS IDENTITY,
  entry_date date NOT NULL,
  description text NOT NULL CHECK (char_length(btrim(description)) BETWEEN 3 AND 240),
  source_type text NOT NULL DEFAULT 'manual' CHECK (source_type IN ('manual','adjustment','invoice','payment','cash_expense','purchase_receipt','onyx_import')),
  source_reference text CHECK (source_reference IS NULL OR char_length(source_reference) <= 200),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','posted','void')),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  posted_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  posted_at timestamptz,
  voided_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  voided_at timestamptz,
  void_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, entry_number),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (organization_id, id),
  CHECK (
    (status = 'draft' AND posted_by_profile_id IS NULL AND posted_at IS NULL AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL)
    OR (status = 'posted' AND posted_by_profile_id IS NOT NULL AND posted_at IS NOT NULL AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL)
    OR (status = 'void' AND posted_by_profile_id IS NULL AND posted_at IS NULL AND voided_by_profile_id IS NOT NULL AND voided_at IS NOT NULL AND char_length(btrim(coalesce(void_reason,''))) BETWEEN 5 AND 500)
  )
);
GRANT ALL ON TABLE public."accounting_journal_entries" TO service_role;
CREATE INDEX accounting_journal_entries_org_date_idx
  ON public.accounting_journal_entries(organization_id, entry_date DESC, entry_number DESC);
CREATE INDEX accounting_journal_entries_org_status_date_idx
  ON public.accounting_journal_entries(organization_id, status, entry_date DESC);
CREATE TABLE public.accounting_journal_lines (
  organization_id uuid NOT NULL,
  journal_entry_id uuid NOT NULL,
  line_number integer NOT NULL CHECK (line_number BETWEEN 1 AND 100),
  account_id uuid NOT NULL,
  debit numeric(18,2) NOT NULL DEFAULT 0 CHECK (debit >= 0 AND debit < 10000000000000000),
  credit numeric(18,2) NOT NULL DEFAULT 0 CHECK (credit >= 0 AND credit < 10000000000000000),
  memo text CHECK (memo IS NULL OR char_length(memo) <= 300),
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (journal_entry_id, line_number),
  FOREIGN KEY (organization_id, journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, account_id)
    REFERENCES public.accounting_accounts(organization_id, id) ON DELETE RESTRICT,
  CHECK ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0))
);
GRANT ALL ON TABLE public."accounting_journal_lines" TO service_role;
CREATE INDEX accounting_journal_lines_org_account_entry_idx
  ON public.accounting_journal_lines(organization_id, account_id, journal_entry_id);
ALTER TABLE public.accounting_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.accounting_journal_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.accounting_journal_lines ENABLE ROW LEVEL SECURITY;
CREATE POLICY accounting_accounts_finance_read_same_org
  ON public.accounting_accounts FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id = public.current_profile_id()
         AND p.auth_user_id = auth.uid()
         AND p.is_active = true
    )
  );
CREATE POLICY accounting_journal_entries_finance_read_same_org
  ON public.accounting_journal_entries FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id = public.current_profile_id()
         AND p.auth_user_id = auth.uid()
         AND p.is_active = true
    )
  );
CREATE POLICY accounting_journal_lines_finance_read_same_org
  ON public.accounting_journal_lines FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id = public.current_profile_id()
         AND p.auth_user_id = auth.uid()
         AND p.is_active = true
    )
  );
GRANT SELECT ON public.accounting_accounts, public.accounting_journal_entries, public.accounting_journal_lines TO authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON public.accounting_accounts, public.accounting_journal_entries, public.accounting_journal_lines
  FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.create_accounting_account(
  p_code text,
  p_name text,
  p_account_type text,
  p_parent_account_id uuid DEFAULT NULL,
  p_description text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_code text := pg_catalog.upper(pg_catalog.btrim(coalesce(p_code,'')));
  v_name text := pg_catalog.btrim(coalesce(p_name,''));
  v_type text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_account_type,'')));
  v_description text := nullif(pg_catalog.btrim(coalesce(p_description,'')),'');
  v_account public.accounting_accounts%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to manage the chart of accounts';
  END IF;
  IF v_code !~ '^[A-Z0-9][A-Z0-9._-]{1,31}$'
     OR pg_catalog.char_length(v_name) NOT BETWEEN 2 AND 160
     OR (v_description IS NOT NULL AND pg_catalog.char_length(v_description)>500)
     OR v_type NOT IN ('asset','liability','equity','revenue','expense') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid account code, name, type or description';
  END IF;
  IF p_parent_account_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounting_accounts a
     WHERE a.id=p_parent_account_id AND a.organization_id=v_org AND a.is_active=true
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='parent account is not active in this organization';
  END IF;

  INSERT INTO public.accounting_accounts(organization_id,code,name,account_type,parent_account_id,description,created_by_profile_id)
  VALUES (v_org,v_code,v_name,v_type,p_parent_account_id,v_description,v_actor)
  ON CONFLICT (organization_id,code) DO NOTHING
  RETURNING * INTO v_account;

  IF NOT FOUND THEN
    SELECT a.* INTO v_account FROM public.accounting_accounts a
     WHERE a.organization_id=v_org AND a.code=v_code;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='account creation outcome could not be resolved; retry the same request';
    END IF;
    IF v_account.name IS DISTINCT FROM v_name
       OR v_account.account_type IS DISTINCT FROM v_type
       OR v_account.parent_account_id IS DISTINCT FROM p_parent_account_id
       OR v_account.description IS DISTINCT FROM v_description THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='account code payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_account.id,'code',v_account.code,'name',v_account.name,
      'account_type',v_account.account_type,'is_active',v_account.is_active,'replayed',true
    );
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'accounting.account_created','accounting_account',v_account.id,'{}'::jsonb,
    pg_catalog.jsonb_build_object('code',v_account.code,'name',v_account.name,'account_type',v_account.account_type));
  RETURN pg_catalog.jsonb_build_object(
    'id',v_account.id,'code',v_account.code,'name',v_account.name,
    'account_type',v_account.account_type,'is_active',v_account.is_active,'replayed',false
  );
END;
$$;
REVOKE ALL ON FUNCTION public.create_accounting_account(text,text,text,uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_accounting_account(text,text,text,uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_general_journal_draft(
  p_idempotency_key uuid,
  p_entry_date date,
  p_description text,
  p_lines jsonb,
  p_source_reference text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_date date := p_entry_date;
  v_description text := pg_catalog.btrim(coalesce(p_description,''));
  v_reference text := nullif(pg_catalog.btrim(coalesce(p_source_reference,'')),'');
  v_line_count integer := 0;
  v_line record;
  v_account_id uuid;
  v_debit numeric;
  v_credit numeric;
  v_memo text;
  v_debit_total numeric := 0;
  v_credit_total numeric := 0;
  v_normalized_lines jsonb := '[]'::jsonb;
  v_fingerprint text;
  v_entry public.accounting_journal_entries%ROWTYPE;
  v_existing public.accounting_journal_entries%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to create a journal entry';
  END IF;
  IF p_idempotency_key IS NULL OR v_date IS NULL
     OR pg_catalog.char_length(v_description) NOT BETWEEN 3 AND 240
     OR (v_reference IS NOT NULL AND pg_catalog.char_length(v_reference)>200) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal idempotency key, date, description and reference are invalid';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines) IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_lines) NOT BETWEEN 2 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal entry requires between 2 and 100 lines';
  END IF;

  FOR v_line IN SELECT item.value FROM pg_catalog.jsonb_array_elements(p_lines) AS item(value) LOOP
    v_line_count := v_line_count + 1;
    IF pg_catalog.jsonb_typeof(v_line.value) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='each journal line must be an object';
    END IF;
    IF nullif(v_line.value->>'account_id','') IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal line account is required';
    END IF;
    v_account_id := (v_line.value->>'account_id')::uuid;
    v_debit := coalesce(nullif(v_line.value->>'debit','')::numeric,0);
    v_credit := coalesce(nullif(v_line.value->>'credit','')::numeric,0);
    v_memo := nullif(pg_catalog.btrim(coalesce(v_line.value->>'memo','')),'');
    IF v_debit::text IN ('NaN','Infinity','-Infinity')
       OR v_credit::text IN ('NaN','Infinity','-Infinity')
       OR v_debit < 0 OR v_credit < 0
       OR v_debit >= 10000000000000000 OR v_credit >= 10000000000000000
       OR v_debit <> pg_catalog.round(v_debit,2)
       OR v_credit <> pg_catalog.round(v_credit,2) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal money must be finite, nonnegative and have at most two decimal places';
    END IF;
    IF NOT ((v_debit > 0 AND v_credit = 0) OR (v_credit > 0 AND v_debit = 0)) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='each journal line must contain either a positive debit or a positive credit';
    END IF;
    IF v_memo IS NOT NULL AND pg_catalog.char_length(v_memo)>300 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal line memo is too long';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.accounting_accounts a
       WHERE a.id=v_account_id AND a.organization_id=v_org AND a.is_active=true
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal line account is not active in this organization';
    END IF;

    v_debit_total := v_debit_total + v_debit;
    v_credit_total := v_credit_total + v_credit;
    v_normalized_lines := v_normalized_lines || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'line_number',v_line_count,'account_id',v_account_id,
        'debit',v_debit,'credit',v_credit,'memo',v_memo
      )
    );
  END LOOP;
  IF v_debit_total <= 0 OR v_debit_total <> v_credit_total THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal lines must balance and total must be greater than zero';
  END IF;

  v_fingerprint := pg_catalog.md5(pg_catalog.jsonb_build_object(
    'entry_date',v_date::text,'description',v_description,'source_reference',v_reference,'lines',v_normalized_lines
  )::text);

  INSERT INTO public.accounting_journal_entries(
    organization_id,entry_date,description,source_type,source_reference,status,
    idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (v_org,v_date,v_description,'manual',v_reference,'draft',p_idempotency_key,v_fingerprint,v_actor)
  ON CONFLICT (organization_id,idempotency_key) DO NOTHING
  RETURNING * INTO v_entry;

  IF NOT FOUND THEN
    SELECT e.* INTO v_existing
      FROM public.accounting_journal_entries e
     WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='journal idempotency record could not be resolved; safely retry the same request';
    END IF;
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing.id,'entry_number',v_existing.entry_number::text,
      'status',v_existing.status,'replayed',true
    );
  END IF;

  INSERT INTO public.accounting_journal_lines(
    organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
  )
  SELECT v_org,v_entry.id,l.line_number,l.account_id,l.debit,l.credit,l.memo
    FROM pg_catalog.jsonb_to_recordset(v_normalized_lines)
      AS l(line_number integer,account_id uuid,debit numeric,credit numeric,memo text);

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'accounting.journal_draft_created','accounting_journal_entry',v_entry.id,'{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'entry_number',v_entry.entry_number::text,'entry_date',v_entry.entry_date::text,
      'description',v_entry.description,'line_count',v_line_count,
      'debit_total',v_debit_total::text,'credit_total',v_credit_total::text
    ));
  RETURN pg_catalog.jsonb_build_object(
    'id',v_entry.id,'entry_number',v_entry.entry_number::text,'status',v_entry.status,'replayed',false
  );
END;
$$;
REVOKE ALL ON FUNCTION public.create_general_journal_draft(uuid,date,text,jsonb,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_general_journal_draft(uuid,date,text,jsonb,text) TO authenticated;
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
CREATE OR REPLACE FUNCTION public.void_general_journal_draft(p_entry_id uuid,p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_reason text := pg_catalog.btrim(coalesce(p_reason,''));
  v_entry public.accounting_journal_entries%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to void a journal draft';
  END IF;
  IF p_entry_id IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 5 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='journal identifier and a reason between 5 and 500 characters are required';
  END IF;
  SELECT e.* INTO v_entry FROM public.accounting_journal_entries e
   WHERE e.id=p_entry_id AND e.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='journal entry not found in this organization';
  END IF;
  IF v_entry.status='void' THEN
    IF v_entry.void_reason IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='voided journal draft keeps its original reason';
    END IF;
    RETURN pg_catalog.jsonb_build_object('id',v_entry.id,'status',v_entry.status,'replayed',true);
  END IF;
  IF v_entry.status<>'draft' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='posted journal entries cannot be voided through the draft cancellation operation';
  END IF;
  UPDATE public.accounting_journal_entries
     SET status='void',voided_by_profile_id=v_actor,voided_at=pg_catalog.now(),
         void_reason=v_reason,updated_at=pg_catalog.now()
   WHERE id=v_entry.id AND organization_id=v_org
   RETURNING * INTO v_entry;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'accounting.journal_draft_voided','accounting_journal_entry',v_entry.id,
    pg_catalog.jsonb_build_object('status','draft'),
    pg_catalog.jsonb_build_object('status','void','entry_number',v_entry.entry_number::text,'reason',v_reason));
  RETURN pg_catalog.jsonb_build_object('id',v_entry.id,'status',v_entry.status,'replayed',false);
END;
$$;
REVOKE ALL ON FUNCTION public.void_general_journal_draft(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_general_journal_draft(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_general_ledger(
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL,
  p_account_id uuid DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_entries jsonb;
  v_accounts jsonb;
  v_entry_count integer;
  v_posted_count integer;
  v_debit_total numeric;
  v_credit_total numeric;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to read the general ledger';
  END IF;
  IF (p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to)
     OR p_limit NOT BETWEEN 1 AND 100 OR p_offset NOT BETWEEN 0 AND 100000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid general-ledger date range or page bounds';
  END IF;
  IF p_account_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.accounting_accounts a
     WHERE a.id=p_account_id AND a.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='ledger account is not in this organization';
  END IF;

  SELECT pg_catalog.count(*)::integer
    INTO v_entry_count
    FROM public.accounting_journal_entries e
   WHERE e.organization_id=v_org
     AND (p_from IS NULL OR e.entry_date>=p_from)
     AND (p_to IS NULL OR e.entry_date<=p_to)
     AND (p_account_id IS NULL OR EXISTS (
       SELECT 1 FROM public.accounting_journal_lines fl
        WHERE fl.organization_id=v_org AND fl.journal_entry_id=e.id AND fl.account_id=p_account_id
     ));

  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',q.id,'entry_number',q.entry_number::text,'entry_date',q.entry_date::text,
    'description',q.description,'source_type',q.source_type,'source_reference',q.source_reference,
    'status',q.status,'created_at',q.created_at,'posted_at',q.posted_at,
    'voided_at',q.voided_at,'void_reason',q.void_reason,
    'debit_total',q.debit_total::text,'credit_total',q.credit_total::text,'lines',q.lines
  ) ORDER BY q.entry_date DESC,q.entry_number DESC),'[]'::jsonb)
    INTO v_entries
    FROM (
      SELECT e.id,e.entry_number,e.entry_date,e.description,e.source_type,e.source_reference,
             e.status,e.created_at,e.posted_at,e.voided_at,e.void_reason,
             coalesce((SELECT pg_catalog.sum(l.debit) FROM public.accounting_journal_lines l
                WHERE l.organization_id=v_org AND l.journal_entry_id=e.id),0)::numeric(18,2) AS debit_total,
             coalesce((SELECT pg_catalog.sum(l.credit) FROM public.accounting_journal_lines l
                WHERE l.organization_id=v_org AND l.journal_entry_id=e.id),0)::numeric(18,2) AS credit_total,
             coalesce((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                'line_number',l.line_number,'account_id',a.id,'account_code',a.code,'account_name',a.name,
                'debit',l.debit::text,'credit',l.credit::text,'memo',l.memo
              ) ORDER BY l.line_number)
              FROM public.accounting_journal_lines l
              JOIN public.accounting_accounts a
                ON a.id=l.account_id AND a.organization_id=l.organization_id
              WHERE l.organization_id=v_org AND l.journal_entry_id=e.id),'[]'::jsonb) AS lines
        FROM public.accounting_journal_entries e
       WHERE e.organization_id=v_org
         AND (p_from IS NULL OR e.entry_date>=p_from)
         AND (p_to IS NULL OR e.entry_date<=p_to)
         AND (p_account_id IS NULL OR EXISTS (
           SELECT 1 FROM public.accounting_journal_lines fl
            WHERE fl.organization_id=v_org AND fl.journal_entry_id=e.id AND fl.account_id=p_account_id
         ))
       ORDER BY e.entry_date DESC,e.entry_number DESC
       LIMIT p_limit OFFSET p_offset
    ) q;

  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',a.id,'code',a.code,'name',a.name,'account_type',a.account_type,'is_active',a.is_active,
    'debit_total',coalesce(b.debit_total,0)::numeric(18,2)::text,
    'credit_total',coalesce(b.credit_total,0)::numeric(18,2)::text
  ) ORDER BY a.code),'[]'::jsonb)
    INTO v_accounts
    FROM public.accounting_accounts a
    LEFT JOIN LATERAL (
      SELECT pg_catalog.sum(l.debit) AS debit_total,pg_catalog.sum(l.credit) AS credit_total
        FROM public.accounting_journal_lines l
        JOIN public.accounting_journal_entries e
          ON e.id=l.journal_entry_id AND e.organization_id=l.organization_id
       WHERE l.organization_id=v_org AND l.account_id=a.id AND e.status='posted'
         AND (p_from IS NULL OR e.entry_date>=p_from)
         AND (p_to IS NULL OR e.entry_date<=p_to)
    ) b ON true
   WHERE a.organization_id=v_org;

  SELECT pg_catalog.count(DISTINCT e.id)::integer,
         coalesce(pg_catalog.sum(l.debit),0),
         coalesce(pg_catalog.sum(l.credit),0)
    INTO v_posted_count,v_debit_total,v_credit_total
    FROM public.accounting_journal_entries e
    JOIN public.accounting_journal_lines l
      ON l.journal_entry_id=e.id AND l.organization_id=e.organization_id
   WHERE e.organization_id=v_org AND e.status='posted'
     AND (p_from IS NULL OR e.entry_date>=p_from)
     AND (p_to IS NULL OR e.entry_date<=p_to);

  RETURN pg_catalog.jsonb_build_object(
    'entries',v_entries,'accounts',v_accounts,'entry_count',v_entry_count,
    'has_more',(p_offset + pg_catalog.jsonb_array_length(v_entries)) < v_entry_count,
    'summary',pg_catalog.jsonb_build_object(
      'posted_entry_count',v_posted_count,'debit_total',v_debit_total::numeric(18,2)::text,
      'credit_total',v_credit_total::numeric(18,2)::text
    ),
    'period_from',p_from,'period_to',p_to,'generated_at',pg_catalog.now()
  );
END;
$$;
REVOKE ALL ON FUNCTION public.fetch_general_ledger(date,date,uuid,integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_general_ledger(date,date,uuid,integer,integer) TO authenticated;

-- SOURCE: 20261020020000_accounting_source_posting.sql
CREATE TABLE public.accounting_source_postings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  source_type text NOT NULL CHECK (source_type = 'cash_expense'),
  source_id uuid NOT NULL REFERENCES public.cash_expenses(id) ON DELETE RESTRICT,
  posting_kind text NOT NULL CHECK (posting_kind IN ('original','reversal')),
  journal_entry_id uuid NOT NULL,
  source_amount numeric(18,2) NOT NULL CHECK (source_amount > 0 AND source_amount < 10000000000000000),
  source_currency text NOT NULL CHECK (source_currency ~ '^[A-Z]{3}$'),
  expense_account_id uuid NOT NULL,
  settlement_account_id uuid NOT NULL,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  reversal_reason text,
  created_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,expense_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,settlement_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  UNIQUE (organization_id,journal_entry_id),
  UNIQUE (organization_id,idempotency_key),
  CHECK (expense_account_id <> settlement_account_id),
  CHECK ((posting_kind='original' AND reversal_reason IS NULL)
      OR (posting_kind='reversal' AND char_length(btrim(coalesce(reversal_reason,''))) BETWEEN 5 AND 500))
);
GRANT ALL ON TABLE public."accounting_source_postings" TO service_role;
CREATE INDEX accounting_source_postings_source_idx
  ON public.accounting_source_postings(organization_id,source_type,source_id,posting_kind,created_at DESC);
ALTER TABLE public.accounting_source_postings ENABLE ROW LEVEL SECURITY;
CREATE POLICY accounting_source_postings_finance_read_same_org
  ON public.accounting_source_postings FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id=public.current_profile_id()
         AND p.auth_user_id=auth.uid()
         AND p.is_active=true
    )
  );
GRANT SELECT ON public.accounting_source_postings TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.accounting_source_postings FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.fetch_cash_expense_accounting_inbox(
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0,
  p_status text DEFAULT 'unposted'
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_limit integer:=coalesce(p_limit,50);
  v_offset integer:=coalesce(p_offset,0);
  v_status text:=lower(btrim(coalesce(p_status,'unposted')));
  v_items jsonb;
  v_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read cash expense accounting inbox';
  END IF;
  IF v_limit NOT BETWEEN 1 AND 100 OR v_offset NOT BETWEEN 0 AND 100000
     OR v_status NOT IN ('all','unposted','draft','posted','void','source_void') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid accounting inbox filter or page bounds';
  END IF;

  WITH latest_original AS (
    SELECT DISTINCT ON (sp.source_id)
      sp.organization_id,sp.source_id,sp.journal_entry_id,sp.expense_account_id,sp.settlement_account_id,
      je.status AS journal_status,je.entry_number
    FROM public.accounting_source_postings sp
    JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='cash_expense' AND sp.posting_kind='original'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  ), latest_reversal AS (
    SELECT DISTINCT ON (sp.source_id)
      sp.organization_id,sp.source_id,sp.journal_entry_id,je.status AS reversal_status,je.entry_number AS reversal_entry_number
    FROM public.accounting_source_postings sp
    JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='cash_expense' AND sp.posting_kind='reversal'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  ), filtered AS (
    SELECT e.id,e.expense_number,e.category,e.description,e.amount,e.currency,e.payment_method,e.reference,
           e.expense_date,e.status AS source_status,e.created_at,
           o.journal_entry_id,o.journal_status,o.entry_number AS journal_entry_number,
           o.expense_account_id,o.settlement_account_id,
           r.reversal_status,r.reversal_entry_number
      FROM public.cash_expenses e
      LEFT JOIN latest_original o ON o.organization_id=e.organization_id AND o.source_id=e.id
      LEFT JOIN latest_reversal r ON r.organization_id=e.organization_id AND r.source_id=e.id
     WHERE e.organization_id=v_org
       AND (
         v_status='all'
         OR (v_status='unposted' AND e.status='posted' AND (o.journal_status IS NULL OR o.journal_status='void'))
         OR (v_status IN ('draft','posted','void') AND e.status='posted' AND o.journal_status=v_status)
         OR (v_status='source_void' AND e.status='void')
       )
  )
  SELECT count(*)::integer INTO v_count FROM filtered;

  WITH latest_original AS (
    SELECT DISTINCT ON (sp.source_id)
      sp.organization_id,sp.source_id,sp.journal_entry_id,sp.expense_account_id,sp.settlement_account_id,
      je.status AS journal_status,je.entry_number
    FROM public.accounting_source_postings sp
    JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='cash_expense' AND sp.posting_kind='original'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  ), latest_reversal AS (
    SELECT DISTINCT ON (sp.source_id)
      sp.organization_id,sp.source_id,sp.journal_entry_id,je.status AS reversal_status,je.entry_number AS reversal_entry_number
    FROM public.accounting_source_postings sp
    JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='cash_expense' AND sp.posting_kind='reversal'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  ), filtered AS (
    SELECT e.id,e.expense_number,e.category,e.description,e.amount,e.currency,e.payment_method,e.reference,
           e.expense_date,e.status AS source_status,e.created_at,
           o.journal_entry_id,o.journal_status,o.entry_number AS journal_entry_number,
           o.expense_account_id,o.settlement_account_id,r.reversal_status,r.reversal_entry_number
      FROM public.cash_expenses e
      LEFT JOIN latest_original o ON o.organization_id=e.organization_id AND o.source_id=e.id
      LEFT JOIN latest_reversal r ON r.organization_id=e.organization_id AND r.source_id=e.id
     WHERE e.organization_id=v_org
       AND (
         v_status='all'
         OR (v_status='unposted' AND e.status='posted' AND (o.journal_status IS NULL OR o.journal_status='void'))
         OR (v_status IN ('draft','posted','void') AND e.status='posted' AND o.journal_status=v_status)
         OR (v_status='source_void' AND e.status='void')
       )
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',q.id::text,'expense_number',q.expense_number::text,'category',q.category,'description',q.description,
    'amount',q.amount::text,'currency',q.currency,'payment_method',q.payment_method,'reference',q.reference,
    'expense_date',q.expense_date::text,'source_status',q.source_status,'created_at',q.created_at,
    'journal_entry_id',q.journal_entry_id::text,'journal_status',q.journal_status,
    'journal_entry_number',q.journal_entry_number::text,'expense_account_id',q.expense_account_id::text,
    'settlement_account_id',q.settlement_account_id::text,
    'reversal_status',q.reversal_status,'reversal_entry_number',q.reversal_entry_number::text
  ) ORDER BY q.expense_date DESC,q.created_at DESC,q.id DESC),'[]'::jsonb)
    INTO v_items
    FROM (
      SELECT f.* FROM filtered f
       ORDER BY f.expense_date DESC,f.created_at DESC,f.id DESC
       LIMIT v_limit OFFSET v_offset
    ) q;
  RETURN jsonb_build_object('items',v_items,'total_count',v_count,'has_more',(v_offset+jsonb_array_length(v_items))<v_count,'limit',v_limit,'offset',v_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_cash_expense_accounting_inbox(integer,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_cash_expense_accounting_inbox(integer,integer,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_cash_expense_journal_draft(
  p_expense_id uuid,p_expense_account_id uuid,p_settlement_account_id uuid,p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_expense public.cash_expenses%ROWTYPE;
  v_entry public.accounting_journal_entries%ROWTYPE;
  v_existing record;
  v_fingerprint text;
  v_description text;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to prepare a cash expense journal';
  END IF;
  IF p_expense_id IS NULL OR p_expense_account_id IS NULL OR p_settlement_account_id IS NULL OR p_idempotency_key IS NULL
     OR p_expense_account_id=p_settlement_account_id THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expense, distinct accounts and idempotency key are required';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':cash-expense-journal:'||p_expense_id::text,0));
  SELECT e.* INTO v_expense FROM public.cash_expenses e
   WHERE e.id=p_expense_id AND e.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='cash expense not found in this organization';
  END IF;
  IF v_expense.status<>'posted' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only active cash expenses can be journaled';
  END IF;
  IF v_expense.currency<>'YER' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only YER expenses can be journaled until an explicit foreign-exchange policy exists';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.accounting_accounts a
    WHERE a.id=p_expense_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='expense') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='debit account must be an active expense account in this organization';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.accounting_accounts a
    WHERE a.id=p_settlement_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='asset') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='settlement account must be an active asset account in this organization';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'source_type','cash_expense','source_id',v_expense.id,'amount',v_expense.amount::text,
    'currency',v_expense.currency,'expense_date',v_expense.expense_date::text,
    'category',v_expense.category,'description',v_expense.description,
    'expense_account_id',p_expense_account_id,'settlement_account_id',p_settlement_account_id
  )::text);
  SELECT sp.payload_fingerprint,je.id,je.entry_number,je.status INTO v_existing
    FROM public.accounting_source_postings sp
    JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
   WHERE sp.organization_id=v_org AND sp.source_type='cash_expense' AND sp.source_id=v_expense.id
     AND sp.posting_kind='original' AND je.status IN ('draft','posted')
   ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1 FOR UPDATE OF je;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash expense already has an active journal with a different account mapping; void the draft before remapping';
    END IF;
    RETURN pg_catalog.jsonb_build_object('journal_entry_id',v_existing.id,'journal_entry_number',v_existing.entry_number::text,
      'status',v_existing.status,'source_id',v_expense.id::text,'amount',v_expense.amount::text,'currency',v_expense.currency,'replayed',true);
  END IF;
  IF EXISTS (SELECT 1 FROM public.accounting_journal_entries e WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used for a different entry';
  END IF;
  v_description:='مصروف نقدي #'||v_expense.expense_number::text||' - '||pg_catalog.left(v_expense.category,100);
  INSERT INTO public.accounting_journal_entries(
    organization_id,entry_date,description,source_type,source_reference,status,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,v_expense.expense_date,v_description,'cash_expense',v_expense.id::text,'draft',p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_entry;
  INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
  VALUES
    (v_org,v_entry.id,1,p_expense_account_id,v_expense.amount,0,pg_catalog.left(v_expense.description,300)),
    (v_org,v_entry.id,2,p_settlement_account_id,0,v_expense.amount,'سداد من حساب النقدية/البنك');
  INSERT INTO public.accounting_source_postings(
    organization_id,source_type,source_id,posting_kind,journal_entry_id,source_amount,source_currency,
    expense_account_id,settlement_account_id,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,'cash_expense',v_expense.id,'original',v_entry.id,v_expense.amount,v_expense.currency,
    p_expense_account_id,p_settlement_account_id,p_idempotency_key,v_fingerprint,v_actor
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'accounting.cash_expense_journal_draft_created','cash_expense',v_expense.id,'{}'::jsonb,
    pg_catalog.jsonb_build_object('journal_entry_id',v_entry.id,'entry_number',v_entry.entry_number::text,
      'amount',v_expense.amount::text,'currency',v_expense.currency,'expense_account_id',p_expense_account_id,
      'settlement_account_id',p_settlement_account_id,'status','draft'));
  RETURN pg_catalog.jsonb_build_object('journal_entry_id',v_entry.id,'journal_entry_number',v_entry.entry_number::text,
    'status',v_entry.status,'source_id',v_expense.id::text,'amount',v_expense.amount::text,'currency',v_expense.currency,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_cash_expense_journal_draft(uuid,uuid,uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_cash_expense_journal_draft(uuid,uuid,uuid,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.accounting_validate_cash_expense_journal_post()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_posting public.accounting_source_postings%ROWTYPE;
  v_expense public.cash_expenses%ROWTYPE;
  v_line_count integer;
BEGIN
  IF NEW.status='posted' AND OLD.status IS DISTINCT FROM 'posted' AND NEW.source_type='cash_expense' THEN
    SELECT sp.* INTO v_posting FROM public.accounting_source_postings sp
     WHERE sp.organization_id=NEW.organization_id AND sp.journal_entry_id=NEW.id
       AND sp.source_type='cash_expense' AND sp.posting_kind='original' FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash expense journal cannot post without its source link';
    END IF;
    SELECT ce.* INTO v_expense FROM public.cash_expenses ce
     WHERE ce.id=v_posting.source_id AND ce.organization_id=v_posting.organization_id;
    IF NOT FOUND OR v_expense.status<>'posted' OR v_expense.currency<>'YER'
       OR v_expense.amount IS DISTINCT FROM v_posting.source_amount
       OR v_expense.currency IS DISTINCT FROM v_posting.source_currency
       OR NEW.entry_date IS DISTINCT FROM v_expense.expense_date
       OR NEW.source_reference IS DISTINCT FROM v_expense.id::text THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash expense changed or was voided; journal posting rejected';
    END IF;
    SELECT count(*)::integer INTO v_line_count FROM public.accounting_journal_lines l
     WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id;
    IF v_line_count<>2
       OR NOT EXISTS (SELECT 1 FROM public.accounting_journal_lines l
         WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id
           AND l.account_id=v_posting.expense_account_id AND l.debit=v_expense.amount AND l.credit=0)
       OR NOT EXISTS (SELECT 1 FROM public.accounting_journal_lines l
         WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id
           AND l.account_id=v_posting.settlement_account_id AND l.debit=0 AND l.credit=v_expense.amount) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash expense journal lines no longer match the linked source amount and account mapping';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.accounting_validate_cash_expense_journal_post() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER accounting_cash_expense_journal_post_guard
  BEFORE UPDATE OF status ON public.accounting_journal_entries
  FOR EACH ROW EXECUTE FUNCTION public.accounting_validate_cash_expense_journal_post();
CREATE OR REPLACE FUNCTION public.accounting_handle_cash_expense_void()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_original record;
  v_expense public.cash_expenses%ROWTYPE;
  v_reversal public.accounting_journal_entries%ROWTYPE;
  v_reversal_key uuid:=gen_random_uuid();
  v_reversal_fingerprint text;
  v_reversal_description text;
  v_reason text;
BEGIN
  IF OLD.status<>'posted' OR NEW.status<>'void' THEN RETURN NEW; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS DISTINCT FROM OLD.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active same-organization actor required to void a cash expense';
  END IF;

  SELECT sp.*,je.status AS linked_status INTO v_original
    FROM public.accounting_source_postings sp
    JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
   WHERE sp.organization_id=OLD.organization_id AND sp.source_type='cash_expense' AND sp.source_id=OLD.id
     AND sp.posting_kind='original'
   ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1 FOR UPDATE OF je;
  IF NOT FOUND THEN RETURN NEW; END IF;

  IF v_original.linked_status='draft' THEN
    v_reason:=pg_catalog.left('إلغاء مسودة قيد مصدرها المصروف رقم '||OLD.expense_number::text||': '||coalesce(NEW.void_reason,'إلغاء المصروف'),495);
    UPDATE public.accounting_journal_entries
       SET status='void',voided_by_profile_id=v_actor,voided_at=pg_catalog.now(),void_reason=v_reason,updated_at=pg_catalog.now()
     WHERE id=v_original.journal_entry_id AND organization_id=OLD.organization_id AND status='draft';
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES (OLD.organization_id,v_actor,'accounting.cash_expense_journal_draft_voided','accounting_journal_entry',v_original.journal_entry_id,
      pg_catalog.jsonb_build_object('source_id',OLD.id,'status','draft'),
      pg_catalog.jsonb_build_object('status','void','reason',v_reason));
    RETURN NEW;
  END IF;

  IF v_original.linked_status='posted' THEN
    SELECT ce.* INTO v_expense FROM public.cash_expenses ce
     WHERE ce.id=OLD.id AND ce.organization_id=OLD.organization_id FOR UPDATE;
    IF NOT FOUND OR v_expense.amount IS DISTINCT FROM v_original.source_amount
       OR v_expense.currency IS DISTINCT FROM v_original.source_currency THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source amount differs from posted cash expense journal; manual reconciliation required';
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.accounting_source_postings rp
      JOIN public.accounting_journal_entries re ON re.id=rp.journal_entry_id AND re.organization_id=rp.organization_id
      WHERE rp.organization_id=OLD.organization_id AND rp.source_id=OLD.id AND rp.posting_kind='reversal' AND re.status='posted'
    ) THEN
      RETURN NEW;
    END IF;
    v_reason:=pg_catalog.left(pg_catalog.btrim(coalesce(NEW.void_reason,'إلغاء المصروف')),500);
    v_reversal_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
      'source_id',OLD.id,'original_entry_id',v_original.journal_entry_id,
      'amount',v_expense.amount::text,'currency',v_expense.currency,'reason',v_reason,
      'expense_account_id',v_original.expense_account_id,'settlement_account_id',v_original.settlement_account_id
    )::text);
    v_reversal_description:='عكس مصروف نقدي #'||OLD.expense_number::text;
    INSERT INTO public.accounting_journal_entries(
      organization_id,entry_date,description,source_type,source_reference,status,idempotency_key,
      payload_fingerprint,created_by_profile_id,posted_by_profile_id,posted_at
    ) VALUES (
      OLD.organization_id,coalesce(NEW.voided_at::date,current_date),v_reversal_description,'adjustment',
      'cash-expense-reversal:'||OLD.id::text,'posted',v_reversal_key,v_reversal_fingerprint,v_actor,v_actor,pg_catalog.now()
    ) RETURNING * INTO v_reversal;
    INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
    VALUES
      (OLD.organization_id,v_reversal.id,1,v_original.settlement_account_id,v_expense.amount,0,'عكس دائن القيد الأصلي'),
      (OLD.organization_id,v_reversal.id,2,v_original.expense_account_id,0,v_expense.amount,'عكس مدين القيد الأصلي');
    INSERT INTO public.accounting_source_postings(
      organization_id,source_type,source_id,posting_kind,journal_entry_id,source_amount,source_currency,
      expense_account_id,settlement_account_id,idempotency_key,payload_fingerprint,reversal_reason,created_by_profile_id
    ) VALUES (
      OLD.organization_id,'cash_expense',OLD.id,'reversal',v_reversal.id,v_expense.amount,v_expense.currency,
      v_original.expense_account_id,v_original.settlement_account_id,v_reversal_key,v_reversal_fingerprint,v_reason,v_actor
    );
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES (OLD.organization_id,v_actor,'accounting.cash_expense_journal_reversed','cash_expense',OLD.id,
      pg_catalog.jsonb_build_object('journal_entry_id',v_original.journal_entry_id,'status','posted','amount',v_expense.amount::text),
      pg_catalog.jsonb_build_object('reversal_entry_id',v_reversal.id,'reversal_entry_number',v_reversal.entry_number::text,
        'status','posted','reason',v_reason));
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.accounting_handle_cash_expense_void() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER accounting_cash_expense_void_journal_guard
  BEFORE UPDATE OF status ON public.cash_expenses
  FOR EACH ROW EXECUTE FUNCTION public.accounting_handle_cash_expense_void();
COMMENT ON TABLE public.accounting_source_postings IS
  'Immutable tenant-scoped links between a real cash expense and its original/reversal journals; direct client writes are denied.';
COMMENT ON FUNCTION public.create_cash_expense_journal_draft(uuid,uuid,uuid,uuid) IS
  'Creates one balanced draft from the live source amount using explicitly selected active same-organization expense and asset accounts. Non-YER source records are rejected.';
COMMENT ON FUNCTION public.accounting_handle_cash_expense_void() IS
  'Voiding a source expense atomically voids its linked draft or posts a counter-entry for an already posted source journal.';

-- SOURCE: 20261020030000_accounting_customer_source_posting.sql
CREATE TABLE public.accounting_customer_source_postings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  source_type text NOT NULL CHECK (source_type IN ('customer_invoice','customer_payment')),
  source_id uuid NOT NULL,
  posting_kind text NOT NULL DEFAULT 'original' CHECK (posting_kind IN ('original','reversal')),
  journal_entry_id uuid NOT NULL,
  source_amount numeric(18,2) NOT NULL CHECK (source_amount > 0 AND source_amount < 10000000000000000),
  source_currency text NOT NULL CHECK (source_currency ~ '^[A-Z]{3}$'),
  receivable_account_id uuid NOT NULL,
  revenue_account_id uuid,
  tax_account_id uuid,
  settlement_account_id uuid,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  reversal_reason text,
  created_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,receivable_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,revenue_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,tax_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,settlement_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  UNIQUE (organization_id,journal_entry_id),
  UNIQUE (organization_id,idempotency_key),
  CHECK ((posting_kind='original' AND reversal_reason IS NULL) OR (posting_kind='reversal' AND char_length(btrim(coalesce(reversal_reason,''))) BETWEEN 5 AND 500)),
  CHECK (
    (source_type='customer_invoice' AND revenue_account_id IS NOT NULL AND settlement_account_id IS NULL)
    OR
    (source_type='customer_payment' AND revenue_account_id IS NULL AND tax_account_id IS NULL AND settlement_account_id IS NOT NULL)
  )
);
GRANT ALL ON TABLE public."accounting_customer_source_postings" TO service_role;
CREATE INDEX accounting_customer_source_postings_source_idx
  ON public.accounting_customer_source_postings(organization_id,source_type,source_id,created_at DESC);
ALTER TABLE public.accounting_customer_source_postings ENABLE ROW LEVEL SECURITY;
CREATE POLICY accounting_customer_source_postings_finance_read_same_org
  ON public.accounting_customer_source_postings FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
GRANT SELECT ON public.accounting_customer_source_postings TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.accounting_customer_source_postings FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.fetch_customer_invoice_accounting_inbox(
  p_limit integer DEFAULT 50,p_offset integer DEFAULT 0,p_status text DEFAULT 'unposted'
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_limit integer:=coalesce(p_limit,50);
  v_offset integer:=coalesce(p_offset,0); v_status text:=lower(btrim(coalesce(p_status,'unposted')));
  v_items jsonb; v_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read customer invoice accounting inbox';
  END IF;
  IF v_limit NOT BETWEEN 1 AND 100 OR v_offset NOT BETWEEN 0 AND 100000
     OR v_status NOT IN ('all','unposted','draft','posted','void') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid invoice accounting inbox filter or page bounds';
  END IF;
  WITH latest AS (
    SELECT DISTINCT ON (sp.source_id) sp.source_id,sp.journal_entry_id,sp.receivable_account_id,sp.revenue_account_id,sp.tax_account_id,
      je.status AS journal_status,je.entry_number
    FROM public.accounting_customer_source_postings sp
    JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='customer_invoice' AND sp.posting_kind='original'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  )
  SELECT count(*)::integer INTO v_count
  FROM public.customer_invoices i LEFT JOIN latest l ON l.source_id=i.id
  WHERE i.organization_id=v_org AND (
    v_status='all'
    OR (v_status='unposted' AND i.status<>'void' AND (l.journal_status IS NULL OR l.journal_status='void'))
    OR (v_status IN ('draft','posted','void') AND l.journal_status=v_status)
  );
  WITH latest AS (
    SELECT DISTINCT ON (sp.source_id) sp.source_id,sp.journal_entry_id,sp.receivable_account_id,sp.revenue_account_id,sp.tax_account_id,
      je.status AS journal_status,je.entry_number
    FROM public.accounting_customer_source_postings sp
    JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='customer_invoice' AND sp.posting_kind='original'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',q.id::text,'invoice_number',q.invoice_number,'customer_name',q.customer_name,
    'source_status',q.source_status,'currency',q.currency,'subtotal',q.subtotal::text,
    'tax_amount',q.tax_amount::text,'total_amount',q.total_amount::text,'source_date',q.issued_at::date::text,
    'journal_entry_id',q.journal_entry_id::text,'journal_entry_number',q.entry_number::text,'journal_status',q.journal_status,
    'receivable_account_id',q.receivable_account_id::text,'revenue_account_id',q.revenue_account_id::text,'tax_account_id',q.tax_account_id::text,
    'journal_reversal_entry_id',(SELECT rsp.journal_entry_id::text FROM public.accounting_customer_source_postings rsp JOIN public.accounting_journal_entries rje ON rje.id=rsp.journal_entry_id AND rje.organization_id=rsp.organization_id WHERE rsp.organization_id=v_org AND rsp.source_type='customer_invoice' AND rsp.source_id=q.id AND rsp.posting_kind='reversal' ORDER BY rsp.created_at DESC,rsp.id DESC LIMIT 1),
    'journal_reversal_status',(SELECT rje.status FROM public.accounting_customer_source_postings rsp JOIN public.accounting_journal_entries rje ON rje.id=rsp.journal_entry_id AND rje.organization_id=rsp.organization_id WHERE rsp.organization_id=v_org AND rsp.source_type='customer_invoice' AND rsp.source_id=q.id AND rsp.posting_kind='reversal' ORDER BY rsp.created_at DESC,rsp.id DESC LIMIT 1),
    'journal_reversal_entry_number',(SELECT rje.entry_number::text FROM public.accounting_customer_source_postings rsp JOIN public.accounting_journal_entries rje ON rje.id=rsp.journal_entry_id AND rje.organization_id=rsp.organization_id WHERE rsp.organization_id=v_org AND rsp.source_type='customer_invoice' AND rsp.source_id=q.id AND rsp.posting_kind='reversal' ORDER BY rsp.created_at DESC,rsp.id DESC LIMIT 1),
    'journal_reversal_reason',(SELECT rsp.reversal_reason FROM public.accounting_customer_source_postings rsp WHERE rsp.organization_id=v_org AND rsp.source_type='customer_invoice' AND rsp.source_id=q.id AND rsp.posting_kind='reversal' ORDER BY rsp.created_at DESC,rsp.id DESC LIMIT 1)
  ) ORDER BY q.issued_at DESC,q.id DESC),'[]'::jsonb) INTO v_items
  FROM (
    SELECT i.id,i.invoice_number,i.status AS source_status,i.currency,i.subtotal,i.tax_amount,i.total_amount,i.issued_at,
      c.business_name AS customer_name,l.journal_entry_id,l.entry_number,l.journal_status,l.receivable_account_id,l.revenue_account_id,l.tax_account_id
    FROM public.customer_invoices i
    JOIN public.customers c ON c.id=i.customer_id AND c.organization_id=i.organization_id
    LEFT JOIN latest l ON l.source_id=i.id
    WHERE i.organization_id=v_org AND (
      v_status='all'
      OR (v_status='unposted' AND i.status<>'void' AND (l.journal_status IS NULL OR l.journal_status='void'))
      OR (v_status IN ('draft','posted','void') AND l.journal_status=v_status)
    )
    ORDER BY i.issued_at DESC,i.id DESC LIMIT v_limit OFFSET v_offset
  ) q;
  RETURN jsonb_build_object('items',v_items,'total_count',v_count,'has_more',(v_offset+jsonb_array_length(v_items))<v_count,'limit',v_limit,'offset',v_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_customer_invoice_accounting_inbox(integer,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_customer_invoice_accounting_inbox(integer,integer,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_customer_payment_accounting_inbox(
  p_limit integer DEFAULT 50,p_offset integer DEFAULT 0,p_status text DEFAULT 'unposted'
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_limit integer:=coalesce(p_limit,50);
  v_offset integer:=coalesce(p_offset,0); v_status text:=lower(btrim(coalesce(p_status,'unposted')));
  v_items jsonb; v_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read customer payment accounting inbox';
  END IF;
  IF v_limit NOT BETWEEN 1 AND 100 OR v_offset NOT BETWEEN 0 AND 100000
     OR v_status NOT IN ('all','unposted','draft','posted','void') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid payment accounting inbox filter or page bounds';
  END IF;
  WITH last_payment AS (
    SELECT DISTINCT ON (sp.source_id) sp.source_id,sp.journal_entry_id,sp.receivable_account_id,sp.settlement_account_id,
      je.status AS journal_status,je.entry_number
    FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='customer_payment' AND sp.posting_kind='original'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  )
  SELECT count(*)::integer INTO v_count
  FROM public.customer_payments p JOIN public.customer_invoices i ON i.id=p.invoice_id AND i.organization_id=p.organization_id
  LEFT JOIN last_payment lp ON lp.source_id=p.id
  WHERE p.organization_id=v_org AND (
    v_status='all'
    OR (v_status='unposted' AND (lp.journal_status IS NULL OR lp.journal_status='void'))
    OR (v_status IN ('draft','posted','void') AND lp.journal_status=v_status)
  );
  WITH last_payment AS (
    SELECT DISTINCT ON (sp.source_id) sp.source_id,sp.journal_entry_id,sp.receivable_account_id,sp.settlement_account_id,
      je.status AS journal_status,je.entry_number
    FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='customer_payment' AND sp.posting_kind='original'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  ), last_invoice AS (
    SELECT DISTINCT ON (sp.source_id) sp.source_id,sp.journal_entry_id,sp.receivable_account_id,je.status AS journal_status
    FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='customer_invoice' AND sp.posting_kind='original'
    ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',q.id::text,'invoice_id',q.invoice_id::text,'invoice_number',q.invoice_number,'customer_name',q.customer_name,
    'source_status','active','currency',q.currency,'amount',q.amount::text,'source_date',q.paid_at::date::text,
    'payment_method',q.payment_method,'reference',q.reference,'invoice_status',q.invoice_status,
    'invoice_journal_status',q.invoice_journal_status,'invoice_receivable_account_id',q.invoice_receivable_account_id::text,
    'journal_entry_id',q.journal_entry_id::text,'journal_entry_number',q.entry_number::text,'journal_status',q.journal_status,
    'receivable_account_id',q.receivable_account_id::text,'settlement_account_id',q.settlement_account_id::text,
    'journal_reversal_entry_id',(SELECT rsp.journal_entry_id::text FROM public.accounting_customer_source_postings rsp JOIN public.accounting_journal_entries rje ON rje.id=rsp.journal_entry_id AND rje.organization_id=rsp.organization_id WHERE rsp.organization_id=v_org AND rsp.source_type='customer_payment' AND rsp.source_id=q.id AND rsp.posting_kind='reversal' ORDER BY rsp.created_at DESC,rsp.id DESC LIMIT 1),
    'journal_reversal_status',(SELECT rje.status FROM public.accounting_customer_source_postings rsp JOIN public.accounting_journal_entries rje ON rje.id=rsp.journal_entry_id AND rje.organization_id=rsp.organization_id WHERE rsp.organization_id=v_org AND rsp.source_type='customer_payment' AND rsp.source_id=q.id AND rsp.posting_kind='reversal' ORDER BY rsp.created_at DESC,rsp.id DESC LIMIT 1),
    'journal_reversal_entry_number',(SELECT rje.entry_number::text FROM public.accounting_customer_source_postings rsp JOIN public.accounting_journal_entries rje ON rje.id=rsp.journal_entry_id AND rje.organization_id=rsp.organization_id WHERE rsp.organization_id=v_org AND rsp.source_type='customer_payment' AND rsp.source_id=q.id AND rsp.posting_kind='reversal' ORDER BY rsp.created_at DESC,rsp.id DESC LIMIT 1),
    'journal_reversal_reason',(SELECT rsp.reversal_reason FROM public.accounting_customer_source_postings rsp WHERE rsp.organization_id=v_org AND rsp.source_type='customer_payment' AND rsp.source_id=q.id AND rsp.posting_kind='reversal' ORDER BY rsp.created_at DESC,rsp.id DESC LIMIT 1)
  ) ORDER BY q.paid_at DESC,q.id DESC),'[]'::jsonb) INTO v_items
  FROM (
    SELECT p.id,p.invoice_id,p.amount,p.payment_method,p.reference,p.paid_at,i.invoice_number,i.currency,i.status AS invoice_status,
      c.business_name AS customer_name,lp.journal_entry_id,lp.entry_number,lp.journal_status,lp.receivable_account_id,lp.settlement_account_id,
      li.journal_status AS invoice_journal_status,li.receivable_account_id AS invoice_receivable_account_id
    FROM public.customer_payments p
    JOIN public.customer_invoices i ON i.id=p.invoice_id AND i.organization_id=p.organization_id
    JOIN public.customers c ON c.id=p.customer_id AND c.organization_id=p.organization_id
    LEFT JOIN last_payment lp ON lp.source_id=p.id
    LEFT JOIN last_invoice li ON li.source_id=i.id
    WHERE p.organization_id=v_org AND (
      v_status='all'
      OR (v_status='unposted' AND (lp.journal_status IS NULL OR lp.journal_status='void'))
      OR (v_status IN ('draft','posted','void') AND lp.journal_status=v_status)
    )
    ORDER BY p.paid_at DESC,p.id DESC LIMIT v_limit OFFSET v_offset
  ) q;
  RETURN jsonb_build_object('items',v_items,'total_count',v_count,'has_more',(v_offset+jsonb_array_length(v_items))<v_count,'limit',v_limit,'offset',v_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_customer_payment_accounting_inbox(integer,integer,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_customer_payment_accounting_inbox(integer,integer,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_invoice_journal_draft(
  p_invoice_id uuid,p_receivable_account_id uuid,p_revenue_account_id uuid,p_tax_account_id uuid,p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_invoice public.customer_invoices%ROWTYPE;
  v_entry public.accounting_journal_entries%ROWTYPE; v_existing record; v_fingerprint text; v_lines integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to prepare an invoice journal';
  END IF;
  IF p_invoice_id IS NULL OR p_receivable_account_id IS NULL OR p_revenue_account_id IS NULL OR p_idempotency_key IS NULL
    OR p_receivable_account_id=p_revenue_account_id OR p_receivable_account_id=p_tax_account_id OR p_revenue_account_id=p_tax_account_id THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice id, distinct accounts and idempotency key are required';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':customer-invoice-journal:'||p_invoice_id::text,0));
  SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=p_invoice_id AND i.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='customer invoice not found in this organization'; END IF;
  IF v_invoice.status='void' OR v_invoice.currency<>'YER' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only active YER invoices can be journaled until a documented FX policy exists';
  END IF;
  IF v_invoice.total_amount<=0 OR v_invoice.subtotal<0 OR v_invoice.tax_amount<0
    OR round(v_invoice.subtotal+v_invoice.tax_amount,2) IS DISTINCT FROM v_invoice.total_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice subtotal, stored tax and total do not reconcile; manual source review required';
  END IF;
  IF (v_invoice.tax_amount>0 AND p_tax_account_id IS NULL) OR (v_invoice.tax_amount=0 AND p_tax_account_id IS NOT NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='provide an explicit tax liability account only when the invoice source contains a tax amount';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=p_receivable_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='asset') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='receivable account must be an active asset account in this organization';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=p_revenue_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='revenue') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='revenue account must be an active revenue account in this organization';
  END IF;
  IF v_invoice.tax_amount>0 AND NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=p_tax_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='liability') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='tax account must be an active liability account in this organization';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'source_type','customer_invoice','source_id',v_invoice.id,'currency',v_invoice.currency,
    'issued_at',v_invoice.issued_at,'subtotal',v_invoice.subtotal::text,'tax_amount',v_invoice.tax_amount::text,
    'total_amount',v_invoice.total_amount::text,'receivable_account_id',p_receivable_account_id,
    'revenue_account_id',p_revenue_account_id,'tax_account_id',p_tax_account_id
  )::text);
  SELECT sp.payload_fingerprint,je.id,je.entry_number,je.status INTO v_existing
    FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
   WHERE sp.organization_id=v_org AND sp.source_type='customer_invoice' AND sp.source_id=v_invoice.id AND sp.posting_kind='original'
     AND je.status IN ('draft','posted') ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1 FOR UPDATE OF je;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice already has an active journal with different mapping or source values';
    END IF;
    RETURN pg_catalog.jsonb_build_object('journal_entry_id',v_existing.id,'journal_entry_number',v_existing.entry_number::text,'status',v_existing.status,'source_id',v_invoice.id::text,'amount',v_invoice.total_amount::text,'currency',v_invoice.currency,'replayed',true);
  END IF;
  IF EXISTS(SELECT 1 FROM public.accounting_journal_entries je WHERE je.organization_id=v_org AND je.idempotency_key=p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used for another entry';
  END IF;
  INSERT INTO public.accounting_journal_entries(organization_id,entry_date,description,source_type,source_reference,status,idempotency_key,payload_fingerprint,created_by_profile_id)
  VALUES(v_org,v_invoice.issued_at::date,'فاتورة عميل #'||v_invoice.invoice_number,'invoice',v_invoice.id::text,'draft',p_idempotency_key,v_fingerprint,v_actor)
  RETURNING * INTO v_entry;
  INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo) VALUES
   (v_org,v_entry.id,1,p_receivable_account_id,v_invoice.total_amount,0,'ذمم العميل: '||v_invoice.invoice_number),
   (v_org,v_entry.id,2,p_revenue_account_id,0,v_invoice.subtotal,'إيراد الفاتورة');
  IF v_invoice.tax_amount>0 THEN
    INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
    VALUES(v_org,v_entry.id,3,p_tax_account_id,0,v_invoice.tax_amount,'الضريبة المسجلة في مصدر الفاتورة');
  END IF;
  INSERT INTO public.accounting_customer_source_postings(organization_id,source_type,source_id,journal_entry_id,source_amount,source_currency,receivable_account_id,revenue_account_id,tax_account_id,idempotency_key,payload_fingerprint,created_by_profile_id)
  VALUES(v_org,'customer_invoice',v_invoice.id,v_entry.id,v_invoice.total_amount,v_invoice.currency,p_receivable_account_id,p_revenue_account_id,p_tax_account_id,p_idempotency_key,v_fingerprint,v_actor);
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value) VALUES
    (v_org,v_actor,'accounting.customer_invoice_journal_draft_created','customer_invoice',v_invoice.id,'{}'::jsonb,
     pg_catalog.jsonb_build_object('journal_entry_id',v_entry.id,'entry_number',v_entry.entry_number::text,'total_amount',v_invoice.total_amount::text,'currency',v_invoice.currency,'receivable_account_id',p_receivable_account_id,'revenue_account_id',p_revenue_account_id,'tax_account_id',p_tax_account_id));
  RETURN pg_catalog.jsonb_build_object('journal_entry_id',v_entry.id,'journal_entry_number',v_entry.entry_number::text,'status',v_entry.status,'source_id',v_invoice.id::text,'amount',v_invoice.total_amount::text,'currency',v_invoice.currency,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_invoice_journal_draft(uuid,uuid,uuid,uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_invoice_journal_draft(uuid,uuid,uuid,uuid,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_payment_journal_draft(
  p_payment_id uuid,p_settlement_account_id uuid,p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_payment public.customer_payments%ROWTYPE;
  v_invoice public.customer_invoices%ROWTYPE; v_invoice_post record; v_entry public.accounting_journal_entries%ROWTYPE;
  v_existing record; v_fingerprint text; v_paid numeric(15,2);
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to prepare a payment journal';
  END IF;
  IF p_payment_id IS NULL OR p_settlement_account_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment id, settlement account and idempotency key are required';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':customer-payment-journal:'||p_payment_id::text,0));
  SELECT p.* INTO v_payment FROM public.customer_payments p WHERE p.id=p_payment_id AND p.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='customer payment not found in this organization'; END IF;
  SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=v_payment.invoice_id AND i.organization_id=v_org;
  IF NOT FOUND OR v_invoice.status='void' OR v_invoice.currency<>'YER' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment requires an active YER invoice in this organization';
  END IF;
  SELECT sp.receivable_account_id,je.id AS invoice_journal_id,je.status AS invoice_journal_status
    INTO v_invoice_post
    FROM public.accounting_customer_source_postings sp
    JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
   WHERE sp.organization_id=v_org AND sp.source_type='customer_invoice' AND sp.source_id=v_invoice.id AND sp.posting_kind='original' AND je.status='posted'
   ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer invoice must have a posted journal before allocating a payment to the ledger'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=p_settlement_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='asset') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='settlement account must be an active asset account in this organization';
  END IF;
  SELECT coalesce(sum(p.amount),0)::numeric(15,2) INTO v_paid FROM public.customer_payments p
   WHERE p.organization_id=v_org AND p.invoice_id=v_invoice.id;
  IF v_paid>v_invoice.total_amount THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='recorded payments exceed the invoice total; reconcile source records before posting'; END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'source_type','customer_payment','source_id',v_payment.id,'invoice_id',v_invoice.id,'amount',v_payment.amount::text,
    'currency',v_invoice.currency,'paid_at',v_payment.paid_at,'receivable_account_id',v_invoice_post.receivable_account_id,
    'settlement_account_id',p_settlement_account_id
  )::text);
  SELECT sp.payload_fingerprint,je.id,je.entry_number,je.status INTO v_existing
    FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
   WHERE sp.organization_id=v_org AND sp.source_type='customer_payment' AND sp.source_id=v_payment.id AND sp.posting_kind='original'
     AND je.status IN ('draft','posted') ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1 FOR UPDATE OF je;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment already has an active journal with a different mapping or source values';
    END IF;
    RETURN pg_catalog.jsonb_build_object('journal_entry_id',v_existing.id,'journal_entry_number',v_existing.entry_number::text,'status',v_existing.status,'source_id',v_payment.id::text,'amount',v_payment.amount::text,'currency',v_invoice.currency,'replayed',true);
  END IF;
  IF EXISTS(SELECT 1 FROM public.accounting_journal_entries je WHERE je.organization_id=v_org AND je.idempotency_key=p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used for another entry';
  END IF;
  INSERT INTO public.accounting_journal_entries(organization_id,entry_date,description,source_type,source_reference,status,idempotency_key,payload_fingerprint,created_by_profile_id)
  VALUES(v_org,v_payment.paid_at::date,'تحصيل فاتورة #'||v_invoice.invoice_number,'payment',v_payment.id::text,'draft',p_idempotency_key,v_fingerprint,v_actor)
  RETURNING * INTO v_entry;
  INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo) VALUES
   (v_org,v_entry.id,1,p_settlement_account_id,v_payment.amount,0,'تحصيل: '||v_invoice.invoice_number),
   (v_org,v_entry.id,2,v_invoice_post.receivable_account_id,0,v_payment.amount,'تخفيض ذمم العميل');
  INSERT INTO public.accounting_customer_source_postings(organization_id,source_type,source_id,journal_entry_id,source_amount,source_currency,receivable_account_id,settlement_account_id,idempotency_key,payload_fingerprint,created_by_profile_id)
  VALUES(v_org,'customer_payment',v_payment.id,v_entry.id,v_payment.amount,v_invoice.currency,v_invoice_post.receivable_account_id,p_settlement_account_id,p_idempotency_key,v_fingerprint,v_actor);
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value) VALUES
    (v_org,v_actor,'accounting.customer_payment_journal_draft_created','customer_payment',v_payment.id,'{}'::jsonb,
     pg_catalog.jsonb_build_object('journal_entry_id',v_entry.id,'entry_number',v_entry.entry_number::text,'amount',v_payment.amount::text,'currency',v_invoice.currency,'invoice_id',v_invoice.id,'receivable_account_id',v_invoice_post.receivable_account_id,'settlement_account_id',p_settlement_account_id));
  RETURN pg_catalog.jsonb_build_object('journal_entry_id',v_entry.id,'journal_entry_number',v_entry.entry_number::text,'status',v_entry.status,'source_id',v_payment.id::text,'amount',v_payment.amount::text,'currency',v_invoice.currency,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_payment_journal_draft(uuid,uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_payment_journal_draft(uuid,uuid,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_source_reversal_draft(
  p_source_type text,p_source_id uuid,p_reason text,p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_source_type text:=lower(btrim(coalesce(p_source_type,'')));
  v_reason text:=btrim(coalesce(p_reason,'')); v_original record; v_existing record;
  v_invoice public.customer_invoices%ROWTYPE; v_payment public.customer_payments%ROWTYPE;
  v_invoice_for_payment public.customer_invoices%ROWTYPE; v_entry public.accounting_journal_entries%ROWTYPE;
  v_fingerprint text; v_source_amount numeric(18,2); v_source_currency text; v_source_label text;
  v_original_line_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='administrator or manager permission required to prepare a source reversal';
  END IF;
  IF v_source_type NOT IN ('customer_invoice','customer_payment') OR p_source_id IS NULL OR p_idempotency_key IS NULL
     OR char_length(v_reason) NOT BETWEEN 5 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source type, identifier, idempotency key and a reason between 5 and 500 characters are required';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':customer-source-reversal:'||v_source_type||':'||p_source_id::text,0));
  SELECT sp.*,je.id AS original_entry_id,je.entry_number AS original_entry_number,je.status AS original_entry_status,je.source_type AS original_journal_type
    INTO v_original FROM public.accounting_customer_source_postings sp
    JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
   WHERE sp.organization_id=v_org AND sp.source_type=v_source_type AND sp.source_id=p_source_id
     AND sp.posting_kind='original' AND je.status='posted'
   ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1 FOR UPDATE OF je;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a posted original source journal is required before a reversal can be prepared'; END IF;
  IF (v_source_type='customer_invoice' AND v_original.original_journal_type<>'invoice')
     OR (v_source_type='customer_payment' AND v_original.original_journal_type<>'payment') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source journal type does not match the original financial source';
  END IF;
  IF v_source_type='customer_invoice' THEN
    SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=p_source_id AND i.organization_id=v_org FOR UPDATE;
    IF NOT FOUND OR v_invoice.status='void' OR v_invoice.currency<>'YER'
      OR v_invoice.total_amount IS DISTINCT FROM v_original.source_amount OR v_invoice.currency IS DISTINCT FROM v_original.source_currency
      OR round(v_invoice.subtotal+v_invoice.tax_amount,2) IS DISTINCT FROM v_invoice.total_amount THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice source is missing, void, non-YER or differs from its original posted journal';
    END IF;
    v_source_amount:=v_invoice.total_amount; v_source_currency:=v_invoice.currency; v_source_label:='فاتورة عميل #'||v_invoice.invoice_number;
  ELSE
    SELECT p.* INTO v_payment FROM public.customer_payments p WHERE p.id=p_source_id AND p.organization_id=v_org FOR UPDATE;
    IF NOT FOUND OR v_payment.amount IS DISTINCT FROM v_original.source_amount THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment source is missing or its amount differs from the original posted journal';
    END IF;
    SELECT i.* INTO v_invoice_for_payment FROM public.customer_invoices i WHERE i.id=v_payment.invoice_id AND i.organization_id=v_org;
    IF NOT FOUND OR v_invoice_for_payment.currency<>'YER' OR v_invoice_for_payment.currency IS DISTINCT FROM v_original.source_currency THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment source has no matching YER invoice; manual reconciliation required';
    END IF;
    v_source_amount:=v_payment.amount; v_source_currency:=v_invoice_for_payment.currency; v_source_label:='تحصيل فاتورة #'||v_invoice_for_payment.invoice_number;
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object('source_type',v_source_type,'source_id',p_source_id,
    'original_entry_id',v_original.original_entry_id,'source_amount',v_source_amount::text,'source_currency',v_source_currency,
    'reason',v_reason,'receivable_account_id',v_original.receivable_account_id,'revenue_account_id',v_original.revenue_account_id,
    'tax_account_id',v_original.tax_account_id,'settlement_account_id',v_original.settlement_account_id)::text);
  SELECT sp.payload_fingerprint,je.id,je.entry_number,je.status INTO v_existing
    FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
   WHERE sp.organization_id=v_org AND sp.source_type=v_source_type AND sp.source_id=p_source_id
     AND sp.posting_kind='reversal' AND je.status IN ('draft','posted')
   ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1 FOR UPDATE OF je;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source already has an active or posted reversal with a different reason or source snapshot';
    END IF;
    RETURN pg_catalog.jsonb_build_object('journal_entry_id',v_existing.id,'journal_entry_number',v_existing.entry_number::text,
      'status',v_existing.status,'source_id',p_source_id::text,'amount',v_source_amount::text,'currency',v_source_currency,'replayed',true);
  END IF;
  IF EXISTS(SELECT 1 FROM public.accounting_journal_entries je WHERE je.organization_id=v_org AND je.idempotency_key=p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used for another entry';
  END IF;
  SELECT count(*)::integer INTO v_original_line_count FROM public.accounting_journal_lines l
   WHERE l.organization_id=v_org AND l.journal_entry_id=v_original.original_entry_id;
  IF v_original_line_count<2 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original posted source journal has no complete line set to reverse'; END IF;
  INSERT INTO public.accounting_journal_entries(organization_id,entry_date,description,source_type,source_reference,status,idempotency_key,payload_fingerprint,created_by_profile_id)
  VALUES(v_org,current_date,'عكس محاسبي: '||v_source_label,CASE WHEN v_source_type='customer_invoice' THEN 'invoice' ELSE 'payment' END,
    p_source_id::text,'draft',p_idempotency_key,v_fingerprint,v_actor) RETURNING * INTO v_entry;
  INSERT INTO public.accounting_journal_lines(organization_id,journal_entry_id,line_number,account_id,debit,credit,memo)
    SELECT l.organization_id,v_entry.id,l.line_number,l.account_id,l.credit,l.debit,pg_catalog.left('عكس: '||coalesce(l.memo,''),300)
      FROM public.accounting_journal_lines l WHERE l.organization_id=v_org AND l.journal_entry_id=v_original.original_entry_id ORDER BY l.line_number;
  INSERT INTO public.accounting_customer_source_postings(organization_id,source_type,source_id,posting_kind,journal_entry_id,source_amount,source_currency,
    receivable_account_id,revenue_account_id,tax_account_id,settlement_account_id,idempotency_key,payload_fingerprint,reversal_reason,created_by_profile_id)
  VALUES(v_org,v_source_type,p_source_id,'reversal',v_entry.id,v_source_amount,v_source_currency,
    v_original.receivable_account_id,v_original.revenue_account_id,v_original.tax_account_id,v_original.settlement_account_id,
    p_idempotency_key,v_fingerprint,v_reason,v_actor);
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'accounting.customer_source_reversal_draft_created',v_source_type,p_source_id,
    pg_catalog.jsonb_build_object('original_journal_entry_id',v_original.original_entry_id,'original_status','posted','amount',v_source_amount::text,'currency',v_source_currency),
    pg_catalog.jsonb_build_object('reversal_journal_entry_id',v_entry.id,'entry_number',v_entry.entry_number::text,'status','draft','reason',v_reason));
  RETURN pg_catalog.jsonb_build_object('journal_entry_id',v_entry.id,'journal_entry_number',v_entry.entry_number::text,'status',v_entry.status,
    'source_id',p_source_id::text,'amount',v_source_amount::text,'currency',v_source_currency,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_source_reversal_draft(text,uuid,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_source_reversal_draft(text,uuid,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.accounting_validate_customer_source_journal_post()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_post record; v_invoice public.customer_invoices%ROWTYPE; v_payment public.customer_payments%ROWTYPE;
  v_invoice_post record; v_count integer; v_expected_source_date date; v_original_entry_id uuid; v_original_line_count integer;
BEGIN
  IF NEW.status<>'posted' OR OLD.status IS NOT DISTINCT FROM 'posted' OR NEW.source_type NOT IN ('invoice','payment') THEN RETURN NEW; END IF;
  SELECT sp.* INTO v_post FROM public.accounting_customer_source_postings sp
   WHERE sp.organization_id=NEW.organization_id AND sp.journal_entry_id=NEW.id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer invoice/payment journal cannot post without an immutable source link'; END IF;
  IF (v_post.source_type='customer_invoice' AND NEW.source_type<>'invoice')
     OR (v_post.source_type='customer_payment' AND NEW.source_type<>'payment')
     OR NEW.source_reference IS DISTINCT FROM v_post.source_id::text THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal source reference/type no longer matches the immutable source link';
  END IF;
  IF v_post.posting_kind='reversal' THEN
    IF v_post.source_type='customer_invoice' THEN
      SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=v_post.source_id AND i.organization_id=v_post.organization_id;
      IF NOT FOUND OR v_invoice.status='void' OR v_invoice.currency IS DISTINCT FROM v_post.source_currency
        OR v_invoice.total_amount IS DISTINCT FROM v_post.source_amount
        OR round(v_invoice.subtotal+v_invoice.tax_amount,2) IS DISTINCT FROM v_invoice.total_amount THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice source changed or was void before its reversal could post';
      END IF;
    ELSE
      SELECT p.* INTO v_payment FROM public.customer_payments p WHERE p.id=v_post.source_id AND p.organization_id=v_post.organization_id;
      IF NOT FOUND OR v_payment.amount IS DISTINCT FROM v_post.source_amount THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment source changed before its reversal could post';
      END IF;
      SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=v_payment.invoice_id AND i.organization_id=v_post.organization_id;
      IF NOT FOUND OR v_invoice.currency IS DISTINCT FROM v_post.source_currency THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment source currency no longer matches its invoice';
      END IF;
    END IF;
    SELECT sp.journal_entry_id INTO v_original_entry_id
      FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
        ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
     WHERE sp.organization_id=v_post.organization_id AND sp.source_type=v_post.source_type AND sp.source_id=v_post.source_id
       AND sp.posting_kind='original' AND je.status='posted'
     ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reversal requires a still-posted original source journal'; END IF;
    SELECT count(*)::integer INTO v_original_line_count FROM public.accounting_journal_lines l
     WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=v_original_entry_id;
    SELECT count(*)::integer INTO v_count FROM public.accounting_journal_lines l
     WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id;
    IF v_original_line_count<2 OR v_count<>v_original_line_count OR EXISTS (
      SELECT 1 FROM public.accounting_journal_lines original_line
       WHERE original_line.organization_id=NEW.organization_id AND original_line.journal_entry_id=v_original_entry_id
         AND NOT EXISTS (SELECT 1 FROM public.accounting_journal_lines reverse_line
           WHERE reverse_line.organization_id=NEW.organization_id AND reverse_line.journal_entry_id=NEW.id
             AND reverse_line.line_number=original_line.line_number AND reverse_line.account_id=original_line.account_id
             AND reverse_line.debit=original_line.credit AND reverse_line.credit=original_line.debit)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reversal journal lines must be the exact debit/credit mirror of the posted original';
    END IF;
    RETURN NEW;
  END IF;
  IF v_post.source_type='customer_invoice' THEN
    SELECT i.issued_at::date INTO v_expected_source_date FROM public.customer_invoices i WHERE i.id=v_post.source_id AND i.organization_id=v_post.organization_id;
  ELSE
    SELECT p.paid_at::date INTO v_expected_source_date FROM public.customer_payments p WHERE p.id=v_post.source_id AND p.organization_id=v_post.organization_id;
  END IF;
  IF NEW.entry_date IS DISTINCT FROM v_expected_source_date THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal date no longer matches the original source record';
  END IF;
  IF v_post.source_type='customer_invoice' THEN
    SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=v_post.source_id AND i.organization_id=v_post.organization_id;
    IF NOT FOUND OR v_invoice.status='void' OR v_invoice.currency<>v_post.source_currency
      OR v_invoice.total_amount IS DISTINCT FROM v_post.source_amount
      OR v_invoice.total_amount<=0 OR round(v_invoice.subtotal+v_invoice.tax_amount,2) IS DISTINCT FROM v_invoice.total_amount THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice source changed or is void; journal posting rejected';
    END IF;
    SELECT count(*)::integer INTO v_count FROM public.accounting_journal_lines l WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id;
    IF v_count<>(CASE WHEN v_invoice.tax_amount>0 THEN 3 ELSE 2 END)
      OR NOT EXISTS(SELECT 1 FROM public.accounting_journal_lines l WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id AND l.account_id=v_post.receivable_account_id AND l.debit=v_invoice.total_amount AND l.credit=0)
      OR NOT EXISTS(SELECT 1 FROM public.accounting_journal_lines l WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id AND l.account_id=v_post.revenue_account_id AND l.debit=0 AND l.credit=v_invoice.subtotal)
      OR (v_invoice.tax_amount>0 AND NOT EXISTS(SELECT 1 FROM public.accounting_journal_lines l WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id AND l.account_id=v_post.tax_account_id AND l.debit=0 AND l.credit=v_invoice.tax_amount)) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice journal lines no longer match source totals and account mapping';
    END IF;
  ELSE
    SELECT p.* INTO v_payment FROM public.customer_payments p WHERE p.id=v_post.source_id AND p.organization_id=v_post.organization_id;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment source no longer exists; journal posting rejected'; END IF;
    SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=v_payment.invoice_id AND i.organization_id=v_post.organization_id;
    IF NOT FOUND OR v_invoice.status='void' OR v_invoice.currency<>v_post.source_currency OR v_payment.amount IS DISTINCT FROM v_post.source_amount THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment or linked invoice changed or is void; journal posting rejected';
    END IF;
    SELECT sp.receivable_account_id,je.id AS journal_id,je.status AS journal_status INTO v_invoice_post
      FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
     WHERE sp.organization_id=v_post.organization_id AND sp.source_type='customer_invoice' AND sp.source_id=v_invoice.id
       AND je.status='posted' ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1;
    IF NOT FOUND OR v_invoice_post.receivable_account_id IS DISTINCT FROM v_post.receivable_account_id THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment journal requires a posted source invoice with the same receivable account';
    END IF;
    SELECT count(*)::integer INTO v_count FROM public.accounting_journal_lines l WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id;
    IF v_count<>2
      OR NOT EXISTS(SELECT 1 FROM public.accounting_journal_lines l WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id AND l.account_id=v_post.settlement_account_id AND l.debit=v_payment.amount AND l.credit=0)
      OR NOT EXISTS(SELECT 1 FROM public.accounting_journal_lines l WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id AND l.account_id=v_post.receivable_account_id AND l.debit=0 AND l.credit=v_payment.amount) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment journal lines no longer match source amount and account mapping';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.accounting_validate_customer_source_journal_post() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER accounting_customer_source_journal_post_guard
  BEFORE UPDATE OF status ON public.accounting_journal_entries
  FOR EACH ROW EXECUTE FUNCTION public.accounting_validate_customer_source_journal_post();
CREATE OR REPLACE FUNCTION public.accounting_guard_customer_invoice_source_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
BEGIN
  IF TG_OP='DELETE' THEN
    IF EXISTS(SELECT 1 FROM public.accounting_customer_source_postings sp WHERE sp.organization_id=OLD.organization_id AND sp.source_type='customer_invoice' AND sp.source_id=OLD.id) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice has accounting history; reverse or reconcile its linked journals before deleting the source';
    END IF;
    RETURN OLD;
  END IF;
  IF (NEW.organization_id IS DISTINCT FROM OLD.organization_id OR NEW.currency IS DISTINCT FROM OLD.currency OR NEW.issued_at IS DISTINCT FROM OLD.issued_at
      OR NEW.subtotal IS DISTINCT FROM OLD.subtotal OR NEW.tax_amount IS DISTINCT FROM OLD.tax_amount OR NEW.total_amount IS DISTINCT FROM OLD.total_amount
      OR NEW.customer_id IS DISTINCT FROM OLD.customer_id OR NEW.order_id IS DISTINCT FROM OLD.order_id)
    AND EXISTS(SELECT 1 FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
      WHERE sp.organization_id=OLD.organization_id AND sp.source_type='customer_invoice' AND sp.source_id=OLD.id
        AND sp.posting_kind='original' AND je.status IN ('draft','posted')) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice has accounting history; source amounts and identity cannot be changed';
  END IF;
  IF NEW.status='void' AND OLD.status IS DISTINCT FROM 'void' AND EXISTS(
    SELECT 1 FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
      WHERE sp.organization_id=OLD.organization_id AND sp.source_type='customer_invoice' AND sp.source_id=OLD.id
        AND sp.posting_kind='original' AND je.status IN ('draft','posted')) THEN
    IF EXISTS(SELECT 1 FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
      WHERE sp.organization_id=OLD.organization_id AND sp.source_type='customer_invoice' AND sp.source_id=OLD.id
        AND sp.posting_kind='original' AND je.status='draft') THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice has a draft accounting journal; cancel the draft before voiding the invoice';
    END IF;
    IF NOT EXISTS(SELECT 1 FROM public.accounting_customer_source_postings reversal JOIN public.accounting_journal_entries rje
      ON rje.id=reversal.journal_entry_id AND rje.organization_id=reversal.organization_id
      WHERE reversal.organization_id=OLD.organization_id AND reversal.source_type='customer_invoice'
        AND reversal.source_id=OLD.id AND reversal.posting_kind='reversal' AND rje.status='posted') THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice has a posted accounting journal; post its approved reversal before voiding the invoice';
    END IF;
    IF EXISTS(SELECT 1 FROM public.customer_payments payment
      JOIN public.accounting_customer_source_postings original_payment ON original_payment.organization_id=payment.organization_id
        AND original_payment.source_type='customer_payment' AND original_payment.source_id=payment.id AND original_payment.posting_kind='original'
      JOIN public.accounting_journal_entries original_payment_entry ON original_payment_entry.id=original_payment.journal_entry_id
        AND original_payment_entry.organization_id=original_payment.organization_id
      WHERE payment.organization_id=OLD.organization_id AND payment.invoice_id=OLD.id AND original_payment_entry.status='posted'
        AND NOT EXISTS(SELECT 1 FROM public.accounting_customer_source_postings reversal_payment
          JOIN public.accounting_journal_entries reversal_payment_entry ON reversal_payment_entry.id=reversal_payment.journal_entry_id
            AND reversal_payment_entry.organization_id=reversal_payment.organization_id
          WHERE reversal_payment.organization_id=payment.organization_id AND reversal_payment.source_type='customer_payment'
            AND reversal_payment.source_id=payment.id AND reversal_payment.posting_kind='reversal' AND reversal_payment_entry.status='posted')) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice has posted customer payments; post each payment reversal before voiding the invoice';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.accounting_guard_customer_invoice_source_change() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER accounting_customer_invoice_source_guard
  BEFORE UPDATE OF status,organization_id,currency,issued_at,subtotal,tax_amount,total_amount,customer_id,order_id
  ON public.customer_invoices FOR EACH ROW EXECUTE FUNCTION public.accounting_guard_customer_invoice_source_change();
CREATE TRIGGER accounting_customer_invoice_source_delete_guard
  BEFORE DELETE ON public.customer_invoices FOR EACH ROW EXECUTE FUNCTION public.accounting_guard_customer_invoice_source_change();
CREATE OR REPLACE FUNCTION public.accounting_guard_customer_payment_source_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_id uuid; v_org uuid;
BEGIN
  v_id:=CASE WHEN TG_OP='DELETE' THEN OLD.id ELSE NEW.id END;
  v_org:=CASE WHEN TG_OP='DELETE' THEN OLD.organization_id ELSE NEW.organization_id END;
  IF TG_OP='DELETE' AND EXISTS (
    SELECT 1 FROM public.accounting_customer_source_postings sp
    WHERE sp.organization_id=v_org AND sp.source_type='customer_payment' AND sp.source_id=v_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment has accounting history; reverse or reconcile its linked journal before deleting the source';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.accounting_customer_source_postings sp JOIN public.accounting_journal_entries je
      ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
    WHERE sp.organization_id=v_org AND sp.source_type='customer_payment' AND sp.source_id=v_id AND je.status IN ('draft','posted')
  ) THEN
    IF TG_OP='DELETE' OR NEW.organization_id IS DISTINCT FROM OLD.organization_id OR NEW.invoice_id IS DISTINCT FROM OLD.invoice_id
      OR NEW.customer_id IS DISTINCT FROM OLD.customer_id OR NEW.amount IS DISTINCT FROM OLD.amount OR NEW.paid_at IS DISTINCT FROM OLD.paid_at THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment is linked to an active accounting journal; cancel a draft or complete an approved reversal before changing it';
    END IF;
  END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.accounting_guard_customer_payment_source_change() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER accounting_customer_payment_source_guard
  BEFORE UPDATE OR DELETE ON public.customer_payments FOR EACH ROW EXECUTE FUNCTION public.accounting_guard_customer_payment_source_change();
COMMENT ON TABLE public.accounting_customer_source_postings IS
  'Immutable tenant-scoped links from issued customer invoices and recorded customer payments to their original balanced ledger entries; no direct client writes.';
COMMENT ON FUNCTION public.create_customer_invoice_journal_draft(uuid,uuid,uuid,uuid,uuid) IS
  'Creates a draft from source invoice amounts and explicit receivable/revenue/tax accounts; rejects non-YER and unbalanced source totals.';
COMMENT ON FUNCTION public.create_customer_payment_journal_draft(uuid,uuid,uuid) IS
  'Creates a payment draft only after the invoice journal is posted and derives receivables account from that posted invoice mapping.';

-- SOURCE: 20261020040000_customer_price_visibility_controls.sql
INSERT INTO public.admin_settings (organization_id, key, value, category, updated_at)
SELECT o.id, d.key, pg_catalog.to_jsonb(d.default_value), 'storefront', pg_catalog.now()
FROM public.organizations AS o
CROSS JOIN (VALUES
  ('show_price_on_cards', true),
  ('show_price_in_cart', false),
  ('show_price_in_orders', false),
  ('show_price_in_invoice', false),
  ('show_customer_tier_in_customer_views', false)
) AS d(key, default_value)
ON CONFLICT (organization_id, key) DO NOTHING;
CREATE OR REPLACE FUNCTION public.get_public_storefront_settings()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_settings jsonb;
BEGIN
  IF public.public_storefront_organization_id() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Public storefront tenant is not configured';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_object_agg(s.key, s.value), '{}'::jsonb)
    INTO v_settings
  FROM public.admin_settings AS s
  WHERE s.organization_id = public.public_storefront_organization_id()
    AND s.key IN (
      'theme_primary', 'theme_accent', 'hero_title', 'hero_subtitle',
      'store_name', 'store_tagline', 'store_phone', 'store_email', 'store_address',
      'ticker_enabled', 'ticker_messages',
      'show_price_on_cards', 'show_price_in_cart', 'show_price_in_orders',
      'show_price_in_invoice', 'show_customer_tier_in_customer_views'
    );

  RETURN v_settings;
END
$function$;
REVOKE ALL ON FUNCTION public.get_public_storefront_settings() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_storefront_settings() TO anon, authenticated;
CREATE OR REPLACE FUNCTION public.enforce_customer_price_visibility_setting_authority()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid;
  v_key text;
  v_value jsonb;
  v_jwt_role text;
BEGIN
  -- Resolve the caller role from request claims without relying on optional auth.role() in PostgreSQL test databases.
  v_jwt_role := NULLIF(current_setting('request.jwt.claim.role', true), '');
  IF v_jwt_role IS NULL THEN
    BEGIN
      v_jwt_role := NULLIF(
        NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role',
        ''
      );
    EXCEPTION WHEN invalid_text_representation THEN
      v_jwt_role := NULL;
    END;
  END IF;
  IF TG_OP = 'DELETE' THEN
    v_org := OLD.organization_id;
    v_key := OLD.key;
    v_value := OLD.value;
  ELSE
    v_org := NEW.organization_id;
    v_key := NEW.key;
    v_value := NEW.value;
  END IF;

  IF v_key IN (
    'show_price_on_cards', 'show_price_in_cart', 'show_price_in_orders',
    'show_price_in_invoice', 'show_customer_tier_in_customer_views'
  ) THEN
    IF pg_catalog.jsonb_typeof(v_value) IS DISTINCT FROM 'boolean' THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'customer price visibility settings must be boolean';
    END IF;

    IF COALESCE(v_jwt_role, '') <> 'service_role' AND NOT EXISTS (
      SELECT 1
      FROM public.profiles AS p
      JOIN public.user_roles AS ur ON ur.profile_id = p.id
      WHERE p.auth_user_id = auth.uid()
        AND p.is_active
        AND p.organization_id = v_org
        AND ur.role IN ('admin', 'manager')
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'administrator or manager permission required to change customer price visibility';
    END IF;
  END IF;

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END
$function$;
DROP TRIGGER IF EXISTS enforce_customer_price_visibility_setting_authority
  ON public.admin_settings;
CREATE TRIGGER enforce_customer_price_visibility_setting_authority
BEFORE INSERT OR UPDATE OR DELETE ON public.admin_settings
FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_price_visibility_setting_authority();
COMMENT ON FUNCTION public.enforce_customer_price_visibility_setting_authority() IS
  'Restricts customer price-display settings to active admins/managers within the same organization and enforces boolean values even through direct table writes.';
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

  SELECT p.id, p.organization_id
    INTO v_profile, v_org
  FROM public.profiles AS p
  WHERE p.auth_user_id = auth.uid()
    AND p.is_active
  ORDER BY p.created_at, p.id
  LIMIT 1;
  IF v_profile IS NULL OR v_org IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.organizations o WHERE o.id = v_org AND o.is_active) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active profile and organization required';
  END IF;

  SELECT c.id, c.tier, c.status
    INTO v_customer, v_tier, v_customer_status
  FROM public.customers AS c
  WHERE c.profile_id = v_profile
    AND c.organization_id = v_org
  ORDER BY c.created_at, c.id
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
CREATE OR REPLACE FUNCTION public.get_customer_invoice_pdf(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid := public.current_customer_id();
  v_org uuid := public.current_organization_id();
  v_invoice jsonb;
  v_lines jsonb;
  v_customer_document jsonb;
  v_line_count integer;
  v_show_financial boolean := false;
  v_show_tier boolean := false;
  v_customer_tier text := 'retail';
  v_customer_status text;
  v_tier_label text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_customer IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id = v_profile AND p.auth_user_id = auth.uid()
          AND p.is_active AND p.organization_id = v_org
     )
     OR NOT public.current_customer_can('invoices.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='authenticated active customer with invoice-read permission required';
  END IF;
  IF p_invoice_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invoice id required';
  END IF;

  SELECT CASE WHEN pg_catalog.jsonb_typeof(s.value) = 'boolean'
              THEN (s.value #>> '{}')::boolean ELSE false END
    INTO v_show_financial
  FROM public.admin_settings AS s
  WHERE s.organization_id = v_org AND s.key = 'show_price_in_invoice';
  v_show_financial := COALESCE(v_show_financial, false);

  SELECT CASE WHEN pg_catalog.jsonb_typeof(s.value) = 'boolean'
              THEN (s.value #>> '{}')::boolean ELSE false END
    INTO v_show_tier
  FROM public.admin_settings AS s
  WHERE s.organization_id = v_org AND s.key = 'show_customer_tier_in_customer_views';
  v_show_tier := COALESCE(v_show_tier, false);

  SELECT pg_catalog.jsonb_build_object(
    'id', i.id,
    'invoice_number', i.invoice_number,
    'customer_id', i.customer_id,
    'status', i.status,
    'issued_at', i.issued_at,
    'due_at', i.due_at,
    'currency', i.currency
  ) || CASE WHEN v_show_financial THEN pg_catalog.jsonb_build_object(
    'subtotal', i.subtotal,
    'tax_amount', i.tax_amount,
    'total_amount', i.total_amount
  ) ELSE '{}'::jsonb END
    INTO v_invoice
    FROM public.customer_invoices i
   WHERE i.id = p_invoice_id
     AND i.customer_id = v_customer
     AND i.organization_id = v_org;

  IF v_invoice IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='الفاتورة غير موجودة أو غير متاحة لهذا الحساب';
  END IF;

  SELECT count(*)::integer INTO v_line_count
    FROM public.customer_invoice_items i
   WHERE i.invoice_id = p_invoice_id AND i.organization_id = v_org;
  IF v_line_count > 500 THEN
    RAISE EXCEPTION USING ERRCODE='54000', MESSAGE='invoice contains too many lines for a complete PDF';
  END IF;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', i.id,
        'item_code', i.item_code,
        'description', i.description,
        'unit', i.unit,
        'quantity', i.quantity
      ) || CASE WHEN v_show_financial THEN pg_catalog.jsonb_build_object(
        'unit_price', i.unit_price,
        'line_total', i.line_total
      ) ELSE '{}'::jsonb END
      ORDER BY i.created_at, i.id
    ),
    '[]'::jsonb
  ) INTO v_lines
    FROM public.customer_invoice_items i
   WHERE i.invoice_id = p_invoice_id AND i.organization_id = v_org;

  SELECT c.tier, c.status
    INTO v_customer_tier, v_customer_status
  FROM public.customers c
  WHERE c.id = v_customer AND c.organization_id = v_org;

  IF v_customer_status IS DISTINCT FROM 'approved' THEN v_customer_tier := 'retail'; END IF;
  v_tier_label := CASE COALESCE(NULLIF(v_customer_tier, ''), 'retail')
    WHEN 'super_wholesale' THEN 'جملة الجملة'
    WHEN 'wholesale' THEN 'الجملة'
    ELSE 'التجزئة'
  END;

  SELECT pg_catalog.jsonb_build_object(
    'customer_code', c.customer_code,
    'business_name', c.business_name,
    'contact_name', c.contact_name
  ) || CASE WHEN v_show_tier THEN pg_catalog.jsonb_build_object('tier_label', v_tier_label) ELSE '{}'::jsonb END
    INTO v_customer_document
    FROM public.customers c
   WHERE c.id = v_customer AND c.organization_id = v_org;
  IF v_customer_document IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='customer account is not linked to the active profile';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'invoice', v_invoice,
    'lines', v_lines,
    'customer', v_customer_document,
    'financial_details_visible', v_show_financial,
    'customer_tier_visible', v_show_tier
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_invoice_pdf(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_invoice_pdf(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_customer_invoice_pdf(uuid) IS
  'Returns only the active customer''s own invoice. Financial amounts are omitted from the RPC JSON whenever show_price_in_invoice=false; raw invoice monetary column grants remain revoked.';
CREATE OR REPLACE FUNCTION public.get_storefront_product_prices(
  p_product_ids uuid[],
  p_quantity numeric DEFAULT 1
)
RETURNS TABLE(product_id uuid, unit_price numeric(15,2))
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
  v_customer_id uuid;
  v_tier text := 'retail';
  v_customer_status text;
  v_is_staff boolean := false;
  v_show_price boolean := true;
BEGIN
  IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids) = 0 THEN RETURN; END IF;
  IF pg_catalog.cardinality(p_product_ids) > 500
     OR pg_catalog.array_position(p_product_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product batch must contain at most 500 non-null ids';
  END IF;
  IF p_quantity IS NULL OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity <> pg_catalog.trunc(p_quantity) OR p_quantity < 1 OR p_quantity > 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='price quantity must be an integer between 1 and 10000';
  END IF;

  IF auth.uid() IS NULL THEN
    v_organization_id := public.public_storefront_organization_id();
  ELSE
    SELECT p.id, p.organization_id,
           (
             EXISTS (
               SELECT 1 FROM public.user_roles r
                WHERE r.profile_id = p.id
                  AND r.role IN ('admin','manager','staff')
             )
             AND NOT EXISTS (
               SELECT 1 FROM public.user_roles r
                WHERE r.profile_id = p.id
                  AND r.role = 'accountant'
             )
           )
      INTO v_profile_id, v_organization_id, v_is_staff
      FROM public.profiles p
     WHERE p.auth_user_id = auth.uid() AND p.is_active = true
     ORDER BY p.created_at, p.id
     LIMIT 1;
    IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active profile and organization required to resolve catalog prices';
    END IF;
    IF NOT v_is_staff THEN
      v_customer_id := public.current_customer_id();
      IF v_customer_id IS NOT NULL THEN
        SELECT c.status, c.tier INTO v_customer_status, v_tier
          FROM public.customers c WHERE c.id = v_customer_id AND c.organization_id = v_organization_id;
        IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
          v_tier := 'retail';
        ELSE
          v_tier := COALESCE(NULLIF(v_tier,''),'retail');
        END IF;
      ELSE
        v_tier := 'retail';
      END IF;
    END IF;
  END IF;

  IF v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id = v_organization_id AND o.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active storefront organization is required';
  END IF;

  SELECT CASE WHEN pg_catalog.jsonb_typeof(s.value) = 'boolean'
              THEN (s.value #>> '{}')::boolean ELSE true END
    INTO v_show_price
    FROM public.admin_settings s
   WHERE s.organization_id = v_organization_id AND s.key = 'show_price_on_cards';
  v_show_price := COALESCE(v_show_price, true);

  IF NOT v_is_staff AND NOT v_show_price THEN
    RETURN QUERY
      SELECT p.id, 0::numeric(15,2)
        FROM public.products p
       WHERE p.id = ANY(p_product_ids)
         AND p.organization_id = v_organization_id
         AND p.status = 'active'
       ORDER BY p.id;
    RETURN;
  END IF;

  RETURN QUERY
    SELECT p.id,
           CASE WHEN v_is_staff THEN pg_catalog.round(p.base_price,2)
                ELSE (
                  SELECT resolved.net_unit_price
                    FROM public.resolve_active_promotion_price(
                      p.id,
                      v_organization_id,
                      public.customer_product_unit_price(p.id, v_organization_id, v_tier, p_quantity)
                    ) AS resolved
                )
           END::numeric(15,2)
      FROM public.products p
     WHERE p.id = ANY(p_product_ids)
       AND p.organization_id = v_organization_id
       AND p.status = 'active'
     ORDER BY p.id;
END
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) IS
  'Returns only caller-specific prices from the current customer tier. When show_price_on_cards is disabled, customer RPC calls return a zero sentinel instead of actual prices; raw tier-price rows remain inaccessible to browser roles.';

-- SOURCE: 20261020050000_customer_return_requests.sql
CREATE TABLE IF NOT EXISTS public.customer_return_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  request_number text NOT NULL,
  status text NOT NULL DEFAULT 'submitted'
    CHECK (status IN ('submitted','under_review','approved','rejected','received','closed','cancelled')),
  reason text NOT NULL
    CHECK (reason IN ('damaged','wrong_item','missing_item','quality','other')),
  notes text,
  requested_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  reviewed_by uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  reviewed_at timestamptz,
  review_note text,
  idempotency_key text NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT customer_return_requests_org_number_unique UNIQUE (organization_id, request_number),
  CONSTRAINT customer_return_requests_org_customer_key_unique UNIQUE (organization_id, customer_id, idempotency_key),
  CONSTRAINT customer_return_requests_org_id_unique UNIQUE (organization_id, id)
);
GRANT ALL ON TABLE public."customer_return_requests" TO service_role;
CREATE TABLE IF NOT EXISTS public.customer_return_request_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  return_request_id uuid NOT NULL,
  order_item_id uuid NOT NULL REFERENCES public.order_items(id) ON DELETE RESTRICT,
  product_id uuid REFERENCES public.products(id) ON DELETE RESTRICT,
  item_code_snapshot text,
  product_name_snapshot text NOT NULL,
  unit_snapshot text,
  requested_quantity numeric(15,3) NOT NULL CHECK (requested_quantity > 0),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT customer_return_request_items_request_order_item_unique UNIQUE (return_request_id, order_item_id),
  CONSTRAINT customer_return_request_items_org_request_fk
    FOREIGN KEY (organization_id, return_request_id)
    REFERENCES public.customer_return_requests(organization_id, id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."customer_return_request_items" TO service_role;
CREATE INDEX IF NOT EXISTS customer_return_requests_org_status_created_idx
  ON public.customer_return_requests(organization_id, status, created_at DESC);
CREATE INDEX IF NOT EXISTS customer_return_requests_customer_order_idx
  ON public.customer_return_requests(customer_id, order_id, created_at DESC);
CREATE INDEX IF NOT EXISTS customer_return_request_items_order_item_idx
  ON public.customer_return_request_items(order_item_id, created_at DESC);
ALTER TABLE public.customer_return_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_return_request_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_return_requests FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.customer_return_request_items FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.customer_return_requests TO authenticated;
GRANT SELECT ON TABLE public.customer_return_request_items TO authenticated;
GRANT ALL ON TABLE public.customer_return_requests TO service_role;
GRANT ALL ON TABLE public.customer_return_request_items TO service_role;
DROP POLICY IF EXISTS customer_return_requests_scoped_read ON public.customer_return_requests;
CREATE POLICY customer_return_requests_scoped_read
  ON public.customer_return_requests FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND (
      public.operational_tasks_can_manage()
      OR EXISTS (
        SELECT 1 FROM public.customers c
         WHERE c.id = customer_return_requests.customer_id
           AND c.organization_id = customer_return_requests.organization_id
           AND c.profile_id = public.current_profile_id()
      )
    )
  );
DROP POLICY IF EXISTS customer_return_request_items_scoped_read ON public.customer_return_request_items;
CREATE POLICY customer_return_request_items_scoped_read
  ON public.customer_return_request_items FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND EXISTS (
      SELECT 1 FROM public.customer_return_requests r
       WHERE r.id = customer_return_request_items.return_request_id
         AND r.organization_id = customer_return_request_items.organization_id
         AND (
           public.operational_tasks_can_manage()
           OR EXISTS (
             SELECT 1 FROM public.customers c
              WHERE c.id = r.customer_id
                AND c.organization_id = r.organization_id
                AND c.profile_id = public.current_profile_id()
           )
         )
    )
  );
CREATE OR REPLACE FUNCTION public.request_customer_return(
  p_order_id uuid,
  p_lines jsonb,
  p_reason text,
  p_notes text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_existing public.customer_return_requests%ROWTYPE;
  v_request public.customer_return_requests%ROWTYPE;
  v_line jsonb;
  v_item public.order_items%ROWTYPE;
  v_item_id uuid;
  v_qty numeric(15,3);
  v_ordered_qty numeric(15,3);
  v_already_requested numeric(15,3);
  v_seen_ids uuid[] := ARRAY[]::uuid[];
  v_normalized jsonb := '[]'::jsonb;
  v_line_count integer;
  v_notes text := nullif(pg_catalog.btrim(coalesce(p_notes,'')),'');
  v_reason text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_reason,'')));
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
  v_fingerprint text;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer profile required to request a return';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.profile_id = v_actor AND c.organization_id = v_org AND c.status = 'approved'
   ORDER BY c.created_at, c.id LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='approved customer account required to request a return';
  END IF;

  IF p_order_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order id is required';
  END IF;
  SELECT o.* INTO v_order
    FROM public.orders o
   WHERE o.id = p_order_id AND o.organization_id = v_org AND o.customer_id = v_customer.id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='order not found for the authenticated customer and organization';
  END IF;

  IF v_reason NOT IN ('damaged','wrong_item','missing_item','quality','other') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a supported return reason is required';
  END IF;
  IF v_notes IS NOT NULL AND pg_catalog.char_length(v_notes) > 1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return notes must be 1000 characters or fewer';
  END IF;
  IF v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a valid 16 to 128 character idempotency key is required';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return lines must be a JSON array';
  END IF;
  v_line_count := pg_catalog.jsonb_array_length(p_lines);
  IF v_line_count < 1 OR v_line_count > 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a return request must contain between 1 and 100 lines';
  END IF;

  v_fingerprint := pg_catalog.md5(
    p_order_id::text || '|' || v_reason || '|' || coalesce(v_notes,'') || '|' || p_lines::text
  );
  SELECT r.* INTO v_existing
    FROM public.customer_return_requests r
   WHERE r.organization_id = v_org
     AND r.customer_id = v_customer.id
     AND r.idempotency_key = v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.order_id IS DISTINCT FROM p_order_id
       OR v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return request idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'request_id',v_existing.id,'request_number',v_existing.request_number,
      'status',v_existing.status,'idempotent_replay',true
    );
  END IF;

  IF v_order.status <> 'delivered' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only delivered orders can be submitted for return';
  END IF;

  -- Serialize all requests for one order and reject duplicate/missing line ids or excess quantities.
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) AS entry(value)
  LOOP
    IF pg_catalog.jsonb_typeof(v_line) IS DISTINCT FROM 'object'
       OR pg_catalog.jsonb_typeof(v_line->'order_item_id') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(v_line->'quantity') IS DISTINCT FROM 'number'
       OR coalesce(v_line->>'order_item_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='each return line needs an order item UUID and numeric quantity';
    END IF;
    v_item_id := (v_line->>'order_item_id')::uuid;
    IF v_item_id = ANY(v_seen_ids) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='duplicate order item in return request';
    END IF;
    v_seen_ids := pg_catalog.array_append(v_seen_ids, v_item_id);

    BEGIN
      v_qty := (v_line->>'quantity')::numeric(15,3);
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return quantity is outside the supported range';
    END;
    IF v_qty IS NULL OR v_qty <= 0 OR v_qty > 1000000000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return quantity must be positive and within the supported range';
    END IF;
    IF v_qty <> (v_line->>'quantity')::numeric OR pg_catalog.round(v_qty,3) <> v_qty THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return quantity supports at most three decimal places';
    END IF;

    SELECT oi.* INTO v_item
      FROM public.order_items oi
     WHERE oi.id = v_item_id AND oi.order_id = v_order.id
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='return item does not belong to the authenticated order';
    END IF;
    v_ordered_qty := coalesce(v_item.approved_quantity,v_item.quantity);
    SELECT coalesce(sum(ri.requested_quantity),0)::numeric(15,3) INTO v_already_requested
      FROM public.customer_return_request_items ri
      JOIN public.customer_return_requests rr ON rr.id = ri.return_request_id
     WHERE ri.order_item_id = v_item.id
       AND rr.organization_id = v_org
       AND rr.status IN ('submitted','under_review','approved','received','closed');
    IF v_qty + v_already_requested > v_ordered_qty THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return quantity exceeds the remaining returnable quantity';
    END IF;
    v_normalized := v_normalized || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('order_item_id',v_item.id,'quantity',v_qty)
    );
  END LOOP;

  INSERT INTO public.customer_return_requests(
    organization_id,customer_id,order_id,request_number,status,reason,notes,
    requested_by,idempotency_key,payload_fingerprint
  ) VALUES (
    v_org,v_customer.id,v_order.id,
    'RET-' || pg_catalog.to_char(pg_catalog.now(),'YYYYMMDD') || '-' ||
      pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
    'submitted',v_reason,v_notes,v_actor,v_key,v_fingerprint
  ) RETURNING * INTO v_request;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(v_normalized) AS entry(value)
  LOOP
    INSERT INTO public.customer_return_request_items(
      organization_id,return_request_id,order_item_id,product_id,
      item_code_snapshot,product_name_snapshot,unit_snapshot,requested_quantity
    )
    SELECT v_org,v_request.id,oi.id,oi.product_id,oi.item_code,oi.product_name_snapshot,
           oi.unit_snapshot,(v_line->>'quantity')::numeric
      FROM public.order_items oi
     WHERE oi.id = (v_line->>'order_item_id')::uuid
       AND oi.order_id = v_order.id;
  END LOOP;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (
    v_org,v_actor,'customer_return.requested','customer_return_request',v_request.id,NULL,
    pg_catalog.jsonb_build_object(
      'request_number',v_request.request_number,'order_id',v_order.id,
      'reason',v_reason,'status',v_request.status,'line_count',v_line_count
    )
  );

  PERFORM public.upsert_operational_task(
    v_org,
    'مراجعة طلب مرتجع ' || v_request.request_number,
    'مراجعة سبب وكمية المرتجع وقرار القبول. الطلب الأصلي: ' || v_order.order_number,
    'management','high','customer_return_request',
    'customer-return-review:' || v_request.id::text,
    'customer_return_requests',v_request.id,
    pg_catalog.now() + interval '2 days',
    pg_catalog.jsonb_build_object(
      'return_request_id',v_request.id,'request_number',v_request.request_number,
      'order_id',v_order.id,'order_number',v_order.order_number
    ),false
  );

  RETURN pg_catalog.jsonb_build_object(
    'request_id',v_request.id,'request_number',v_request.request_number,
    'status',v_request.status,'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.list_my_customer_return_requests(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_requests jsonb;
  v_returnable_items jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer profile required to read return requests';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.profile_id = v_actor AND c.organization_id = v_org AND c.status = 'approved'
   ORDER BY c.created_at,c.id LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='approved customer account required to read return requests';
  END IF;

  SELECT o.* INTO v_order
    FROM public.orders o
   WHERE o.id = p_order_id AND o.organization_id = v_org AND o.customer_id = v_customer.id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='order not found for the authenticated customer and organization';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id',r.id,'request_number',r.request_number,'status',r.status,'reason',r.reason,
        'notes',r.notes,'review_note',r.review_note,'created_at',r.created_at,
        'items',coalesce((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
            'order_item_id',ri.order_item_id,'item_code',ri.item_code_snapshot,
            'product_name',ri.product_name_snapshot,'unit',ri.unit_snapshot,
            'requested_quantity',ri.requested_quantity
          ) ORDER BY ri.created_at,ri.id)
          FROM public.customer_return_request_items ri
          WHERE ri.return_request_id = r.id AND ri.organization_id = v_org
        ),'[]'::jsonb)
      ) ORDER BY r.created_at DESC,r.id DESC
    ),'[]'::jsonb
  ) INTO v_requests
  FROM public.customer_return_requests r
  WHERE r.organization_id = v_org AND r.customer_id = v_customer.id AND r.order_id = v_order.id;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'order_item_id',oi.id,
        'item_code',oi.item_code,
        'product_name',oi.product_name_snapshot,
        'unit',oi.unit_snapshot,
        'ordered_quantity',coalesce(oi.approved_quantity,oi.quantity),
        'already_requested_quantity',coalesce(requested.total_quantity,0),
        'remaining_quantity',CASE WHEN v_order.status='delivered'
          THEN greatest(coalesce(oi.approved_quantity,oi.quantity)-coalesce(requested.total_quantity,0),0)
          ELSE 0 END
      ) ORDER BY oi.created_at,oi.id
    ),'[]'::jsonb
  ) INTO v_returnable_items
  FROM public.order_items oi
  LEFT JOIN LATERAL (
    SELECT coalesce(sum(ri.requested_quantity),0)::numeric(15,3) AS total_quantity
      FROM public.customer_return_request_items ri
      JOIN public.customer_return_requests rr ON rr.id = ri.return_request_id
     WHERE ri.order_item_id = oi.id AND rr.organization_id = v_org
       AND rr.status IN ('submitted','under_review','approved','received','closed')
  ) requested ON true
  WHERE oi.order_id = v_order.id;

  RETURN pg_catalog.jsonb_build_object(
    'order_status',v_order.status,
    'requests',v_requests,
    'returnable_items',v_returnable_items
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.list_customer_return_review_queue(p_limit integer DEFAULT 50)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.current_organization_id();
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to review customer returns';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return review page limit must be between 1 and 100';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id',queued.id,'request_number',queued.request_number,'status',queued.status,
        'reason',queued.reason,'notes',queued.notes,'created_at',queued.created_at,
        'order_id',queued.order_id,'order_number',queued.order_number,
        'customer_name',queued.customer_name,'customer_code',queued.customer_code,
        'items',queued.items
      ) ORDER BY queued.created_at,queued.id
    ),'[]'::jsonb
  ) INTO v_result
  FROM (
    SELECT r.id,r.request_number,r.status,r.reason,r.notes,r.created_at,r.order_id,
           o.order_number,c.business_name AS customer_name,c.customer_code,
           coalesce((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_code',ri.item_code_snapshot,'product_name',ri.product_name_snapshot,
               'unit',ri.unit_snapshot,'requested_quantity',ri.requested_quantity
             ) ORDER BY ri.created_at,ri.id)
             FROM public.customer_return_request_items ri
             WHERE ri.return_request_id = r.id AND ri.organization_id = v_org
           ),'[]'::jsonb) AS items
      FROM public.customer_return_requests r
      JOIN public.orders o ON o.id = r.order_id AND o.organization_id = r.organization_id
      JOIN public.customers c ON c.id = r.customer_id AND c.organization_id = r.organization_id
     WHERE r.organization_id = v_org AND r.status IN ('submitted','under_review')
     ORDER BY r.created_at,r.id
     LIMIT p_limit
  ) queued;
  RETURN coalesce(v_result,'[]'::jsonb);
END;
$function$;
CREATE OR REPLACE FUNCTION public.review_customer_return_request(
  p_return_request_id uuid,
  p_decision text,
  p_review_note text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_request public.customer_return_requests%ROWTYPE;
  v_decision text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_decision,'')));
  v_note text := nullif(pg_catalog.btrim(coalesce(p_review_note,'')),'');
  v_previous_status text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to decide a return request';
  END IF;
  IF p_return_request_id IS NULL OR v_decision NOT IN ('approved','rejected') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return decision must be approved or rejected';
  END IF;
  IF v_note IS NULL OR pg_catalog.char_length(v_note) < 5 OR pg_catalog.char_length(v_note) > 1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='review note must contain between 5 and 1000 characters';
  END IF;

  SELECT r.* INTO v_request
    FROM public.customer_return_requests r
   WHERE r.id = p_return_request_id AND r.organization_id = v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='return request not found in the current organization';
  END IF;

  IF v_request.status IN ('approved','rejected') THEN
    IF v_request.status = v_decision AND v_request.review_note = v_note THEN
      RETURN pg_catalog.jsonb_build_object(
        'request_id',v_request.id,'request_number',v_request.request_number,
        'status',v_request.status,'idempotent_replay',true
      );
    END IF;
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return request has already been reviewed';
  END IF;
  IF v_request.status NOT IN ('submitted','under_review') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return request is not open for review';
  END IF;
  v_previous_status := v_request.status;

  UPDATE public.customer_return_requests
     SET status = v_decision, reviewed_by = v_actor, reviewed_at = pg_catalog.now(),
         review_note = v_note, updated_at = pg_catalog.now()
   WHERE id = v_request.id
   RETURNING * INTO v_request;

  UPDATE public.ai_tasks t
     SET status = 'completed', completed_at = pg_catalog.now(), completed_by = v_actor,
         resolution_note = 'تم اتخاذ قرار بشأن المرتجع: ' || v_decision || '. ' || v_note,
         updated_at = pg_catalog.now()
   WHERE t.organization_id = v_org
     AND t.source_event_key = 'customer-return-review:' || v_request.id::text
     AND t.status NOT IN ('completed','cancelled');

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (
    v_org,v_actor,'customer_return.reviewed','customer_return_request',v_request.id,
    pg_catalog.jsonb_build_object('status',v_previous_status),
    pg_catalog.jsonb_build_object(
      'request_number',v_request.request_number,'status',v_request.status,
      'review_note',v_note,'order_id',v_request.order_id
    )
  );

  IF v_decision = 'approved' THEN
    PERFORM public.upsert_operational_task(
      v_org,
      'استلام وفحص مرتجع ' || v_request.request_number,
      'تمت الموافقة على طلب المرتجع. افحص الكميات والحالة الفعلية قبل أي حركة مخزون أو قيد مالي.',
      'warehouse','high','customer_return_receipt',
      'customer-return-receipt:' || v_request.id::text,
      'customer_return_requests',v_request.id,
      pg_catalog.now() + interval '2 days',
      pg_catalog.jsonb_build_object('return_request_id',v_request.id,'request_number',v_request.request_number),
      false
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'request_id',v_request.id,'request_number',v_request.request_number,
    'status',v_request.status,'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.request_customer_return(uuid,jsonb,text,text,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_my_customer_return_requests(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.list_customer_return_review_queue(integer) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.review_customer_return_request(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.request_customer_return(uuid,jsonb,text,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_my_customer_return_requests(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.list_customer_return_review_queue(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_customer_return_request(uuid,text,text) TO authenticated;
COMMENT ON TABLE public.customer_return_requests IS
  'Tenant-scoped customer return/RMA requests. Approval authorizes physical inspection only; it does not adjust stock or accounting.';
COMMENT ON FUNCTION public.request_customer_return(uuid,jsonb,text,text,text) IS
  'Customer-owned delivered-order return intake with line ownership, remaining quantity, idempotency, tenant and audit guards.';
COMMENT ON FUNCTION public.review_customer_return_request(uuid,text,text) IS
  'Admin/manager-only return-request approval/rejection with mandatory audited rationale and a warehouse inspection task on approval.';

-- SOURCE: 20261020060000_customer_return_receipts.sql
CREATE TABLE IF NOT EXISTS public.customer_return_receipts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  return_request_id uuid NOT NULL REFERENCES public.customer_return_requests(id) ON DELETE RESTRICT,
  receipt_number text NOT NULL,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  notes text,
  idempotency_key text NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  received_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  received_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT customer_return_receipts_org_number_unique UNIQUE (organization_id, receipt_number),
  CONSTRAINT customer_return_receipts_org_key_unique UNIQUE (organization_id, idempotency_key),
  CONSTRAINT customer_return_receipts_org_id_unique UNIQUE (organization_id, id),
  CONSTRAINT customer_return_receipts_org_request_fk
    FOREIGN KEY (organization_id, return_request_id)
    REFERENCES public.customer_return_requests(organization_id, id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."customer_return_receipts" TO service_role;
CREATE TABLE IF NOT EXISTS public.customer_return_receipt_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  receipt_id uuid NOT NULL,
  return_request_id uuid NOT NULL REFERENCES public.customer_return_requests(id) ON DELETE RESTRICT,
  request_item_id uuid NOT NULL REFERENCES public.customer_return_request_items(id) ON DELETE RESTRICT,
  product_id uuid REFERENCES public.products(id) ON DELETE RESTRICT,
  item_code_snapshot text,
  product_name_snapshot text NOT NULL,
  unit_snapshot text,
  received_quantity numeric(15,3) NOT NULL CHECK (received_quantity > 0),
  restockable_quantity numeric(15,3) NOT NULL CHECK (restockable_quantity >= 0),
  defective_quantity numeric(15,3) NOT NULL CHECK (defective_quantity >= 0),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT customer_return_receipt_items_quantity_partition_check
    CHECK (restockable_quantity + defective_quantity = received_quantity),
  CONSTRAINT customer_return_receipt_items_receipt_line_unique UNIQUE (receipt_id, request_item_id),
  CONSTRAINT customer_return_receipt_items_org_receipt_fk
    FOREIGN KEY (organization_id, receipt_id)
    REFERENCES public.customer_return_receipts(organization_id, id) ON DELETE RESTRICT,
  CONSTRAINT customer_return_receipt_items_org_request_fk
    FOREIGN KEY (organization_id, return_request_id)
    REFERENCES public.customer_return_requests(organization_id, id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."customer_return_receipt_items" TO service_role;
CREATE INDEX IF NOT EXISTS customer_return_receipts_request_received_idx
  ON public.customer_return_receipts(organization_id, return_request_id, received_at DESC);
CREATE INDEX IF NOT EXISTS customer_return_receipt_items_request_line_idx
  ON public.customer_return_receipt_items(organization_id, request_item_id, created_at DESC);
ALTER TABLE public.customer_return_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_return_receipt_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_return_receipts FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.customer_return_receipt_items FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.customer_return_receipts TO service_role;
GRANT ALL ON TABLE public.customer_return_receipt_items TO service_role;
CREATE OR REPLACE FUNCTION public.list_customer_return_receipt_queue(p_limit integer DEFAULT 50)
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
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to receive customer returns';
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
         WHERE rr.organization_id=v_org AND rr.status='approved'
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
CREATE OR REPLACE FUNCTION public.receive_customer_return(
  p_return_request_id uuid,
  p_warehouse_id uuid,
  p_lines jsonb,
  p_notes text,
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
  v_request public.customer_return_requests%ROWTYPE;
  v_existing public.customer_return_receipts%ROWTYPE;
  v_request_item public.customer_return_request_items%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_line jsonb;
  v_request_item_id uuid;
  v_received numeric;
  v_restockable numeric;
  v_defective numeric;
  v_seen_ids uuid[] := ARRAY[]::uuid[];
  v_normalized jsonb := '[]'::jsonb;
  v_line_count integer := 0;
  v_key text := pg_catalog.btrim(COALESCE(p_idempotency_key,''));
  v_notes text := nullif(pg_catalog.btrim(COALESCE(p_notes,'')),'');
  v_fingerprint text;
  v_receipt_id uuid;
  v_receipt_number text;
  v_receipt_status text;
  v_new_available numeric(15,3);
  v_received_total numeric(15,3) := 0;
  v_restockable_total numeric(15,3) := 0;
  v_defective_total numeric(15,3) := 0;
  v_prior_received numeric(15,3);
  v_result_line_count integer;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to receive customer returns';
  END IF;
  IF p_return_request_id IS NULL OR p_warehouse_id IS NULL
     OR v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='return request, warehouse and a valid idempotency key are required';
  END IF;
  IF v_notes IS NOT NULL AND pg_catalog.char_length(v_notes)>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='receipt notes must be 2000 characters or fewer';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines) IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_lines)<1 OR pg_catalog.jsonb_array_length(p_lines)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='receipt must contain between 1 and 100 return-item lines';
  END IF;

  FOR v_line IN
    SELECT value
      FROM pg_catalog.jsonb_array_elements(p_lines) AS entry(value)
     ORDER BY value->>'request_item_id'
  LOOP
    IF pg_catalog.jsonb_typeof(v_line) IS DISTINCT FROM 'object'
       OR v_line - 'request_item_id' - 'received_quantity' - 'restockable_quantity' <> '{}'::jsonb
       OR pg_catalog.jsonb_typeof(v_line->'request_item_id') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(v_line->'received_quantity') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(v_line->'restockable_quantity') IS DISTINCT FROM 'number'
       OR COALESCE(v_line->>'request_item_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='each receipt line must contain only request_item_id, received_quantity and restockable_quantity';
    END IF;
    v_request_item_id := (v_line->>'request_item_id')::uuid;
    IF v_request_item_id = ANY(v_seen_ids) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='duplicate return item in one receipt';
    END IF;
    v_seen_ids := pg_catalog.array_append(v_seen_ids,v_request_item_id);
    BEGIN
      v_received := (v_line->>'received_quantity')::numeric;
      v_restockable := (v_line->>'restockable_quantity')::numeric;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='receipt quantities must be numeric';
    END;
    IF v_received::text IN ('NaN','Infinity','-Infinity')
       OR v_restockable::text IN ('NaN','Infinity','-Infinity')
       OR v_received<=0 OR v_received>999999999999.999
       OR v_restockable<0 OR v_restockable>v_received
       OR pg_catalog.round(v_received,3)<>v_received
       OR pg_catalog.round(v_restockable,3)<>v_restockable THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='received and restockable quantities must be finite, within range and use at most three decimal places';
    END IF;
    v_defective := v_received-v_restockable;
    v_normalized := v_normalized || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'request_item_id',v_request_item_id,
      'received_quantity',v_received,
      'restockable_quantity',v_restockable,
      'defective_quantity',v_defective
    ));
    v_line_count := v_line_count+1;
  END LOOP;

  v_fingerprint := pg_catalog.md5(pg_catalog.jsonb_build_object(
    'return_request_id',p_return_request_id,'warehouse_id',p_warehouse_id,
    'notes',v_notes,'lines',v_normalized
  )::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':customer-return-receipt:'||v_key,0)
  );
  SELECT r.* INTO v_existing
    FROM public.customer_return_receipts r
   WHERE r.organization_id=v_org AND r.idempotency_key=v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='customer return receipt idempotency key payload conflict';
    END IF;
    SELECT rr.status INTO v_receipt_status
      FROM public.customer_return_requests rr
     WHERE rr.id=v_existing.return_request_id AND rr.organization_id=v_org;
    SELECT count(*)::integer,
           COALESCE(sum(i.received_quantity),0)::numeric(15,3),
           COALESCE(sum(i.restockable_quantity),0)::numeric(15,3),
           COALESCE(sum(i.defective_quantity),0)::numeric(15,3)
      INTO v_result_line_count,v_received_total,v_restockable_total,v_defective_total
      FROM public.customer_return_receipt_items i
     WHERE i.organization_id=v_org AND i.receipt_id=v_existing.id;
    RETURN pg_catalog.jsonb_build_object(
      'receipt_id',v_existing.id,'receipt_number',v_existing.receipt_number,
      'request_id',v_existing.return_request_id,'request_status',v_receipt_status,
      'received_line_count',v_result_line_count,'received_quantity',v_received_total,
      'restockable_quantity',v_restockable_total,'defective_quantity',v_defective_total,
      'idempotent_replay',true
    );
  END IF;

  SELECT rr.* INTO v_request
    FROM public.customer_return_requests rr
   WHERE rr.id=p_return_request_id AND rr.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND OR v_request.status<>'approved' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='only an approved return request in the current organization can be received';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.warehouses w
     WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='warehouse is not active in the current organization';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':customer-return-receiving-warehouse:'||p_warehouse_id::text,0)
  );

  v_receipt_id := gen_random_uuid();
  v_receipt_number := 'RETREC-'||pg_catalog.to_char(pg_catalog.now(),'YYYYMMDD')||'-'||
    pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(v_receipt_id::text,'-',''),1,8));
  INSERT INTO public.customer_return_receipts(
    id,organization_id,return_request_id,receipt_number,warehouse_id,notes,
    idempotency_key,payload_fingerprint,received_by
  ) VALUES (
    v_receipt_id,v_org,v_request.id,v_receipt_number,p_warehouse_id,v_notes,
    v_key,v_fingerprint,v_actor
  );

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(v_normalized) AS entry(value)
  LOOP
    v_request_item_id := (v_line->>'request_item_id')::uuid;
    v_received := (v_line->>'received_quantity')::numeric;
    v_restockable := (v_line->>'restockable_quantity')::numeric;
    v_defective := (v_line->>'defective_quantity')::numeric;
    SELECT ri.* INTO v_request_item
      FROM public.customer_return_request_items ri
     WHERE ri.id=v_request_item_id
       AND ri.organization_id=v_org
       AND ri.return_request_id=v_request.id
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='return item does not belong to this approved request and organization';
    END IF;
    SELECT COALESCE(sum(i.received_quantity),0)::numeric(15,3)
      INTO v_prior_received
      FROM public.customer_return_receipt_items i
     WHERE i.organization_id=v_org AND i.request_item_id=v_request_item.id;
    IF v_prior_received+v_received>v_request_item.requested_quantity THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='received quantity exceeds the approved remaining return quantity';
    END IF;
    IF v_restockable>0 AND v_request_item.product_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='an unlinked product cannot be restocked; record the received quantity as defective or resolve the product mapping first';
    END IF;

    INSERT INTO public.customer_return_receipt_items(
      organization_id,receipt_id,return_request_id,request_item_id,product_id,
      item_code_snapshot,product_name_snapshot,unit_snapshot,
      received_quantity,restockable_quantity,defective_quantity
    ) VALUES (
      v_org,v_receipt_id,v_request.id,v_request_item.id,v_request_item.product_id,
      v_request_item.item_code_snapshot,v_request_item.product_name_snapshot,v_request_item.unit_snapshot,
      v_received,v_restockable,v_defective
    );
    v_received_total:=v_received_total+v_received;
    v_restockable_total:=v_restockable_total+v_restockable;
    v_defective_total:=v_defective_total+v_defective;

    IF v_restockable>0 THEN
      INSERT INTO public.inventory_balances(product_id,warehouse_id,quantity_on_hand,quantity_reserved,reorder_point)
      SELECT p.id,p_warehouse_id,0,0,COALESCE(p.min_stock,0)
        FROM public.products p
       WHERE p.id=v_request_item.product_id AND p.organization_id=v_org
      ON CONFLICT(product_id,warehouse_id) DO NOTHING;
      SELECT ib.* INTO v_balance
        FROM public.inventory_balances ib
       WHERE ib.product_id=v_request_item.product_id AND ib.warehouse_id=p_warehouse_id
       FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='could not initialize inventory balance for customer return receipt';
      END IF;
      UPDATE public.inventory_balances
         SET quantity_on_hand=quantity_on_hand+v_restockable,
             last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
       WHERE id=v_balance.id
       RETURNING quantity_available INTO v_new_available;
      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,
        reference_type,reference_id,reason,created_by
      ) VALUES (
        v_request_item.product_id,p_warehouse_id,'customer_return_receipt',
        v_restockable,v_new_available,'customer_return_receipt',v_receipt_id,
        'كمية صالحة للبيع بعد فحص المرتجع '||v_request.request_number,v_actor
      );
    END IF;
  END LOOP;

  UPDATE public.customer_return_requests rr
     SET status=CASE WHEN NOT EXISTS (
       SELECT 1
         FROM public.customer_return_request_items ri
        WHERE ri.organization_id=v_org AND ri.return_request_id=v_request.id
          AND ri.requested_quantity>COALESCE((
            SELECT pg_catalog.sum(ci.received_quantity)
              FROM public.customer_return_receipt_items ci
             WHERE ci.organization_id=v_org AND ci.request_item_id=ri.id
          ),0)
     ) THEN 'received' ELSE 'approved' END,
         updated_at=pg_catalog.now()
   WHERE rr.id=v_request.id AND rr.organization_id=v_org
   RETURNING rr.status INTO v_receipt_status;

  IF v_receipt_status='received' THEN
    UPDATE public.ai_tasks t
       SET status='completed',completed_at=pg_catalog.now(),completed_by=v_actor,
           resolution_note='اكتمل الاستلام الفعلي وفحص المرتجع '||v_request.request_number,
           updated_at=pg_catalog.now()
     WHERE t.organization_id=v_org
       AND t.source_event_key='customer-return-receipt:'||v_request.id::text
       AND t.status NOT IN ('completed','cancelled');
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (
    v_org,v_actor,'customer_return.received','customer_return_receipt',v_receipt_id,
    pg_catalog.jsonb_build_object('request_id',v_request.id,'request_status','approved'),
    pg_catalog.jsonb_build_object(
      'receipt_number',v_receipt_number,'request_number',v_request.request_number,
      'request_status',v_receipt_status,'warehouse_id',p_warehouse_id,
      'received_line_count',v_line_count,'received_quantity',v_received_total,
      'restockable_quantity',v_restockable_total,'defective_quantity',v_defective_total
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'receipt_id',v_receipt_id,'receipt_number',v_receipt_number,
    'request_id',v_request.id,'request_number',v_request.request_number,
    'request_status',v_receipt_status,'received_line_count',v_line_count,
    'received_quantity',v_received_total,'restockable_quantity',v_restockable_total,
    'defective_quantity',v_defective_total,'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_customer_return_receipt_queue(integer) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.receive_customer_return(uuid,uuid,jsonb,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_customer_return_receipt_queue(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.receive_customer_return(uuid,uuid,jsonb,text,text) TO authenticated;
COMMENT ON TABLE public.customer_return_receipts IS
  'Tenant-scoped physical return receipts. No credit memo or journal is created by receiving stock.';
COMMENT ON TABLE public.customer_return_receipt_items IS
  'Line-level inspected quantity split between saleable restock and defective quarantine; only restockable quantity moves into saleable inventory.';
COMMENT ON FUNCTION public.receive_customer_return(uuid,uuid,jsonb,text,text) IS
  'Admin/manager-only, tenant-scoped idempotent physical receipt with remaining-quantity guards, audited stock movement, and no implicit accounting posting.';

-- SOURCE: 20261020070000_customer_return_credit_memos.sql
ALTER TABLE public.customer_invoice_items
  ADD COLUMN IF NOT EXISTS order_item_id uuid;
DO $link_fk$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
     WHERE conrelid='public.customer_invoice_items'::regclass
       AND conname='customer_invoice_items_order_item_fk'
  ) THEN
    ALTER TABLE public.customer_invoice_items
      ADD CONSTRAINT customer_invoice_items_order_item_fk
      FOREIGN KEY (order_item_id) REFERENCES public.order_items(id) ON DELETE RESTRICT;
  END IF;
END;
$link_fk$;
WITH candidates AS (
  SELECT cii.id AS invoice_item_id, oi.id AS order_item_id,
         pg_catalog.count(*) OVER (PARTITION BY cii.id) AS invoice_item_match_count,
         pg_catalog.count(*) OVER (PARTITION BY oi.id) AS order_item_match_count
    FROM public.customer_invoice_items cii
    JOIN public.customer_invoices ci
      ON ci.id=cii.invoice_id AND ci.organization_id=cii.organization_id
    JOIN public.order_items oi
      ON oi.order_id=ci.order_id
     AND oi.product_id IS NOT DISTINCT FROM cii.product_id
     AND oi.item_code IS NOT DISTINCT FROM cii.item_code
     AND oi.product_name_snapshot=cii.description
     AND oi.unit_snapshot IS NOT DISTINCT FROM cii.unit
     AND oi.quantity=cii.quantity
     AND oi.line_total=cii.line_total
   WHERE cii.order_item_id IS NULL
), unique_matches AS (
  SELECT invoice_item_id,order_item_id
    FROM candidates
   WHERE invoice_item_match_count=1 AND order_item_match_count=1
)
UPDATE public.customer_invoice_items cii
   SET order_item_id=u.order_item_id
  FROM unique_matches u
 WHERE cii.id=u.invoice_item_id AND cii.order_item_id IS NULL;
CREATE UNIQUE INDEX IF NOT EXISTS customer_invoice_items_org_invoice_order_line_uq
  ON public.customer_invoice_items(organization_id,invoice_id,order_item_id)
  WHERE order_item_id IS NOT NULL;
CREATE OR REPLACE FUNCTION public.guard_customer_invoice_item_order_link()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_invoice public.customer_invoices%ROWTYPE;
  v_order_item public.order_items%ROWTYPE;
BEGIN
  IF NEW.order_item_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT ci.* INTO v_invoice
    FROM public.customer_invoices ci
   WHERE ci.id=NEW.invoice_id AND ci.organization_id=NEW.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='invoice line must reference an invoice in the same organization';
  END IF;

  SELECT oi.* INTO v_order_item
    FROM public.order_items oi
    JOIN public.orders o ON o.id=oi.order_id
   WHERE oi.id=NEW.order_item_id AND o.organization_id=NEW.organization_id;
  IF NOT FOUND OR v_order_item.order_id IS DISTINCT FROM v_invoice.order_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='invoice item order-line mapping does not match the invoice source';
  END IF;

  IF NEW.product_id IS DISTINCT FROM v_order_item.product_id
     OR NEW.item_code IS DISTINCT FROM v_order_item.item_code
     OR NEW.description IS DISTINCT FROM v_order_item.product_name_snapshot
     OR NEW.unit IS DISTINCT FROM v_order_item.unit_snapshot
     OR NEW.quantity IS DISTINCT FROM v_order_item.quantity
     OR NEW.unit_price IS DISTINCT FROM v_order_item.unit_price_snapshot
     OR NEW.line_total IS DISTINCT FROM v_order_item.line_total THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invoice line snapshot differs from the linked source order line';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_customer_invoice_item_order_link() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_invoice_item_order_link_guard ON public.customer_invoice_items;
CREATE TRIGGER customer_invoice_item_order_link_guard
  BEFORE INSERT OR UPDATE OF organization_id,invoice_id,order_item_id,product_id,item_code,description,unit,quantity,unit_price,line_total
  ON public.customer_invoice_items
  FOR EACH ROW EXECUTE FUNCTION public.guard_customer_invoice_item_order_link();
CREATE OR REPLACE FUNCTION public.issue_invoice_for_confirmed_order()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_invoice uuid;
  v_subtotal numeric(15,2);
BEGIN
  IF NEW.status <> 'confirmed' OR OLD.status IS NOT DISTINCT FROM NEW.status THEN
    RETURN NEW;
  END IF;
  IF NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff confirmation required to issue invoice';
  END IF;

  SELECT COALESCE(SUM(oi.line_total),0)::numeric(15,2)
    INTO v_subtotal
    FROM public.order_items oi
   WHERE oi.order_id=NEW.id;

  INSERT INTO public.customer_invoices(
    organization_id,customer_id,order_id,invoice_number,status,issued_at,currency,
    subtotal,tax_amount,total_amount
  )
  VALUES (
    NEW.organization_id,NEW.customer_id,NEW.id,
    'INV-' || pg_catalog.to_char(pg_catalog.now(),'YYMMDD') || '-' ||
      pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
    'issued',pg_catalog.now(),'YER',v_subtotal,0,v_subtotal
  )
  ON CONFLICT (order_id) DO NOTHING
  RETURNING id INTO v_invoice;

  IF v_invoice IS NOT NULL THEN
    INSERT INTO public.customer_invoice_items(
      organization_id,invoice_id,order_item_id,product_id,item_code,description,unit,quantity,unit_price,
      discount_snapshot,promotion_discount_per_unit_snapshot,promotion_id_snapshot,
      promotion_title_snapshot,promotion_discount_type_snapshot,promotion_discount_value_snapshot,line_total
    )
    SELECT NEW.organization_id,v_invoice,oi.id,oi.product_id,oi.item_code,oi.product_name_snapshot,
           oi.unit_snapshot,oi.quantity,oi.unit_price_snapshot,oi.discount_snapshot,
           oi.promotion_discount_per_unit_snapshot,oi.promotion_id_snapshot,oi.promotion_title_snapshot,
           oi.promotion_discount_type_snapshot,oi.promotion_discount_value_snapshot,oi.line_total
      FROM public.order_items oi
     WHERE oi.order_id=NEW.id;

    UPDATE public.customers
       SET current_balance=COALESCE(current_balance,0)+v_subtotal,
           updated_at=pg_catalog.now()
     WHERE id=NEW.customer_id AND organization_id=NEW.organization_id;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.issue_invoice_for_confirmed_order() FROM PUBLIC,anon,authenticated;
CREATE UNIQUE INDEX IF NOT EXISTS customer_invoices_org_id_uq
  ON public.customer_invoices(organization_id,id);
CREATE UNIQUE INDEX IF NOT EXISTS customers_org_id_uq
  ON public.customers(organization_id,id);
CREATE TABLE IF NOT EXISTS public.customer_return_credit_memos (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  return_request_id uuid NOT NULL REFERENCES public.customer_return_requests(id) ON DELETE RESTRICT,
  invoice_id uuid NOT NULL REFERENCES public.customer_invoices(id) ON DELETE RESTRICT,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  memo_number text NOT NULL,
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','posted','void')),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  subtotal_amount numeric(15,2) NOT NULL CHECK (subtotal_amount > 0),
  tax_amount numeric(15,2) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
  total_amount numeric(15,2) NOT NULL CHECK (total_amount > 0),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  posted_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  posted_at timestamptz,
  voided_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  voided_at timestamptz,
  void_reason text,
  CONSTRAINT customer_return_credit_memos_org_id_unique UNIQUE (organization_id,id),
  CONSTRAINT customer_return_credit_memos_org_number_unique UNIQUE (organization_id,memo_number),
  CONSTRAINT customer_return_credit_memos_org_key_unique UNIQUE (organization_id,idempotency_key),
  CONSTRAINT customer_return_credit_memos_org_request_fk
    FOREIGN KEY (organization_id,return_request_id)
    REFERENCES public.customer_return_requests(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT customer_return_credit_memos_org_invoice_fk
    FOREIGN KEY (organization_id,invoice_id)
    REFERENCES public.customer_invoices(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT customer_return_credit_memos_org_customer_fk
    FOREIGN KEY (organization_id,customer_id)
    REFERENCES public.customers(organization_id,id) ON DELETE RESTRICT,
  CHECK (
    (status='draft' AND posted_by_profile_id IS NULL AND posted_at IS NULL
      AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL)
    OR
    (status='posted' AND posted_by_profile_id IS NOT NULL AND posted_at IS NOT NULL
      AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL)
    OR
    (status='void' AND posted_by_profile_id IS NULL AND posted_at IS NULL
      AND voided_by_profile_id IS NOT NULL AND voided_at IS NOT NULL
      AND pg_catalog.char_length(pg_catalog.btrim(COALESCE(void_reason,''))) BETWEEN 5 AND 500)
  )
);
GRANT ALL ON TABLE public."customer_return_credit_memos" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS customer_return_credit_memos_one_active_per_request_uq
  ON public.customer_return_credit_memos(organization_id,return_request_id)
  WHERE status IN ('draft','posted');
CREATE INDEX IF NOT EXISTS customer_return_credit_memos_invoice_status_idx
  ON public.customer_return_credit_memos(organization_id,invoice_id,status,created_at DESC);
CREATE TABLE IF NOT EXISTS public.customer_return_credit_memo_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  credit_memo_id uuid NOT NULL,
  return_request_item_id uuid NOT NULL REFERENCES public.customer_return_request_items(id) ON DELETE RESTRICT,
  invoice_item_id uuid NOT NULL REFERENCES public.customer_invoice_items(id) ON DELETE RESTRICT,
  order_item_id uuid NOT NULL REFERENCES public.order_items(id) ON DELETE RESTRICT,
  product_id uuid REFERENCES public.products(id) ON DELETE RESTRICT,
  item_code_snapshot text,
  description_snapshot text NOT NULL,
  unit_snapshot text,
  returned_quantity numeric(15,3) NOT NULL CHECK (returned_quantity > 0),
  credited_subtotal numeric(15,2) NOT NULL CHECK (credited_subtotal >= 0),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT customer_return_credit_memo_items_org_memo_fk
    FOREIGN KEY (organization_id,credit_memo_id)
    REFERENCES public.customer_return_credit_memos(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT customer_return_credit_memo_items_memo_request_line_uq
    UNIQUE (organization_id,credit_memo_id,return_request_item_id),
  CONSTRAINT customer_return_credit_memo_items_memo_invoice_line_uq
    UNIQUE (organization_id,credit_memo_id,invoice_item_id)
);
GRANT ALL ON TABLE public."customer_return_credit_memo_items" TO service_role;
CREATE INDEX IF NOT EXISTS customer_return_credit_memo_items_invoice_line_idx
  ON public.customer_return_credit_memo_items(organization_id,invoice_item_id,created_at DESC);
CREATE TABLE IF NOT EXISTS public.accounting_return_credit_memo_postings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  credit_memo_id uuid NOT NULL,
  journal_entry_id uuid NOT NULL,
  source_amount numeric(15,2) NOT NULL CHECK (source_amount > 0),
  source_currency text NOT NULL CHECK (source_currency ~ '^[A-Z]{3}$'),
  receivable_account_id uuid NOT NULL,
  revenue_account_id uuid NOT NULL,
  tax_account_id uuid,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT accounting_return_credit_memo_postings_org_memo_fk
    FOREIGN KEY (organization_id,credit_memo_id)
    REFERENCES public.customer_return_credit_memos(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT accounting_return_credit_memo_postings_org_entry_fk
    FOREIGN KEY (organization_id,journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT accounting_return_credit_memo_postings_org_receivable_fk
    FOREIGN KEY (organization_id,receivable_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT accounting_return_credit_memo_postings_org_revenue_fk
    FOREIGN KEY (organization_id,revenue_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  CONSTRAINT accounting_return_credit_memo_postings_org_tax_fk
    FOREIGN KEY (organization_id,tax_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  UNIQUE (organization_id,credit_memo_id),
  UNIQUE (organization_id,journal_entry_id),
  UNIQUE (organization_id,idempotency_key)
);
GRANT ALL ON TABLE public."accounting_return_credit_memo_postings" TO service_role;
CREATE INDEX IF NOT EXISTS accounting_return_credit_memo_postings_created_idx
  ON public.accounting_return_credit_memo_postings(organization_id,created_at DESC);
ALTER TABLE public.customer_return_credit_memos ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_return_credit_memo_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.accounting_return_credit_memo_postings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_return_credit_memos FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.customer_return_credit_memo_items FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.accounting_return_credit_memo_postings FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.customer_return_credit_memos TO authenticated;
GRANT SELECT ON TABLE public.customer_return_credit_memo_items TO authenticated;
GRANT SELECT ON TABLE public.accounting_return_credit_memo_postings TO authenticated;
GRANT ALL ON TABLE public.customer_return_credit_memos TO service_role;
GRANT ALL ON TABLE public.customer_return_credit_memo_items TO service_role;
GRANT ALL ON TABLE public.accounting_return_credit_memo_postings TO service_role;
DROP POLICY IF EXISTS customer_return_credit_memos_finance_read ON public.customer_return_credit_memos;
CREATE POLICY customer_return_credit_memos_finance_read ON public.customer_return_credit_memos
  FOR SELECT TO authenticated USING (
    public.can_manage_finance() AND organization_id=public.current_organization_id()
  );
DROP POLICY IF EXISTS customer_return_credit_memo_items_finance_read ON public.customer_return_credit_memo_items;
CREATE POLICY customer_return_credit_memo_items_finance_read ON public.customer_return_credit_memo_items
  FOR SELECT TO authenticated USING (
    public.can_manage_finance() AND organization_id=public.current_organization_id()
  );
DROP POLICY IF EXISTS accounting_return_credit_memo_postings_finance_read ON public.accounting_return_credit_memo_postings;
CREATE POLICY accounting_return_credit_memo_postings_finance_read ON public.accounting_return_credit_memo_postings
  FOR SELECT TO authenticated USING (
    public.can_manage_finance() AND organization_id=public.current_organization_id()
  );
ALTER TABLE public.accounting_journal_entries
  DROP CONSTRAINT IF EXISTS accounting_journal_entries_source_type_check;
ALTER TABLE public.accounting_journal_entries
  ADD CONSTRAINT accounting_journal_entries_source_type_check
  CHECK (source_type IN ('manual','adjustment','invoice','payment','cash_expense','purchase_receipt','onyx_import','customer_return_credit_memo'));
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
           WHERE mi.organization_id=v_org AND mi.invoice_item_id=ciitem.id AND m.status IN ('draft','posted')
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
          'created_at',m.created_at,'posted_at',m.posted_at
        ) AS data
        FROM public.customer_return_credit_memos m
        JOIN public.accounting_return_credit_memo_postings sp
          ON sp.organization_id=m.organization_id AND sp.credit_memo_id=m.id
        JOIN public.accounting_journal_entries je
          ON je.organization_id=sp.organization_id AND je.id=sp.journal_entry_id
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

    SELECT COALESCE(pg_catalog.sum(mi.returned_quantity),0)::numeric(15,3),
           COALESCE(pg_catalog.sum(mi.credited_subtotal),0)::numeric(15,2)
      INTO v_prior_quantity,v_prior_subtotal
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
CREATE OR REPLACE FUNCTION public.void_customer_return_credit_memo_draft(p_credit_memo_id uuid,p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_reason text:=pg_catalog.btrim(COALESCE(p_reason,''));
  v_memo public.customer_return_credit_memos%ROWTYPE;
  v_post public.accounting_return_credit_memo_postings%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to void a return credit memo draft';
  END IF;
  IF p_credit_memo_id IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 5 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo id and a 5-500 character void reason are required';
  END IF;
  SELECT m.* INTO v_memo FROM public.customer_return_credit_memos m
   WHERE m.id=p_credit_memo_id AND m.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_memo.status<>'draft' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a draft customer return credit memo can be voided';
  END IF;
  SELECT sp.* INTO v_post FROM public.accounting_return_credit_memo_postings sp
   WHERE sp.organization_id=v_org AND sp.credit_memo_id=v_memo.id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='linked journal source posting not found'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_journal_entries je WHERE je.id=v_post.journal_entry_id AND je.organization_id=v_org AND je.status='draft') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='linked journal is not an unposted draft; use an approved reversal for posted accounting';
  END IF;
  UPDATE public.accounting_journal_entries
     SET status='void',voided_by_profile_id=v_actor,voided_at=pg_catalog.now(),void_reason=v_reason,updated_at=pg_catalog.now()
   WHERE id=v_post.journal_entry_id AND organization_id=v_org AND status='draft';
  UPDATE public.customer_return_credit_memos
     SET status='void',voided_by_profile_id=v_actor,voided_at=pg_catalog.now(),void_reason=v_reason
   WHERE id=v_memo.id AND organization_id=v_org AND status='draft';
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'accounting.customer_return_credit_memo_draft_voided','customer_return_credit_memo',v_memo.id,
    pg_catalog.jsonb_build_object('status','draft'),pg_catalog.jsonb_build_object('status','void','reason',v_reason,'journal_entry_id',v_post.journal_entry_id));
  RETURN pg_catalog.jsonb_build_object('credit_memo_id',v_memo.id,'status','void','journal_entry_id',v_post.journal_entry_id);
END;
$function$;
CREATE OR REPLACE FUNCTION public.accounting_validate_return_credit_memo_journal_post()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_post public.accounting_return_credit_memo_postings%ROWTYPE;
  v_memo public.customer_return_credit_memos%ROWTYPE;
  v_invoice public.customer_invoices%ROWTYPE;
  v_line_count integer;
  v_invoice_line_subtotal numeric(15,2);
BEGIN
  IF NEW.status<>'posted' OR OLD.status IS NOT DISTINCT FROM 'posted'
     OR NEW.source_type<>'customer_return_credit_memo' THEN
    RETURN NEW;
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR v_org<>NEW.organization_id OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to post this credit memo journal';
  END IF;

  SELECT sp.* INTO v_post FROM public.accounting_return_credit_memo_postings sp
   WHERE sp.organization_id=NEW.organization_id AND sp.journal_entry_id=NEW.id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo journal has no authoritative source link'; END IF;
  SELECT m.* INTO v_memo FROM public.customer_return_credit_memos m
   WHERE m.organization_id=NEW.organization_id AND m.id=v_post.credit_memo_id FOR UPDATE;
  IF NOT FOUND OR v_memo.status<>'draft' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo is not an active draft'; END IF;
  SELECT ci.* INTO v_invoice FROM public.customer_invoices ci
   WHERE ci.organization_id=v_memo.organization_id AND ci.id=v_memo.invoice_id;
  IF NOT FOUND OR v_invoice.status='void' OR v_invoice.currency<>v_memo.currency
     OR v_invoice.total_amount<>v_invoice.subtotal+v_invoice.tax_amount
     OR NEW.source_reference IS DISTINCT FROM v_memo.id::text
     OR v_post.source_amount IS DISTINCT FROM v_memo.total_amount
     OR v_post.source_currency IS DISTINCT FROM v_memo.currency
     OR v_post.payload_fingerprint IS DISTINCT FROM v_memo.payload_fingerprint
     OR NEW.idempotency_key IS DISTINCT FROM v_post.idempotency_key THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo, invoice or source posting no longer reconciles';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.customer_return_requests rr
    WHERE rr.id=v_memo.return_request_id AND rr.organization_id=v_memo.organization_id
      AND rr.customer_id=v_memo.customer_id AND rr.order_id=v_invoice.order_id AND rr.status='received') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo return request is no longer fully received';
  END IF;
  SELECT COALESCE(pg_catalog.sum(ci.line_total),0)::numeric(15,2)
    INTO v_invoice_line_subtotal
    FROM public.customer_invoice_items ci
   WHERE ci.organization_id=v_memo.organization_id AND ci.invoice_id=v_invoice.id;
  IF v_invoice_line_subtotal IS DISTINCT FROM v_invoice.subtotal THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source invoice line totals changed after credit memo preparation';
  END IF;

  SELECT pg_catalog.count(*)::integer INTO v_line_count
    FROM public.accounting_journal_lines jl
   WHERE jl.organization_id=NEW.organization_id AND jl.journal_entry_id=NEW.id;
  IF v_line_count<>(CASE WHEN v_memo.tax_amount>0 THEN 3 ELSE 2 END) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo journal must contain exactly its source-linked revenue, tax and receivable lines';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_journal_lines jl
    WHERE jl.organization_id=NEW.organization_id AND jl.journal_entry_id=NEW.id AND jl.line_number=1
      AND jl.account_id=v_post.revenue_account_id AND jl.debit=v_memo.subtotal_amount AND jl.credit=0) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo revenue line does not match its source amount and account';
  END IF;
  IF v_memo.tax_amount>0 AND NOT EXISTS(SELECT 1 FROM public.accounting_journal_lines jl
    WHERE jl.organization_id=NEW.organization_id AND jl.journal_entry_id=NEW.id AND jl.line_number=2
      AND jl.account_id=v_post.tax_account_id AND jl.debit=v_memo.tax_amount AND jl.credit=0) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo tax line does not match its source amount and liability account';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_journal_lines jl
    WHERE jl.organization_id=NEW.organization_id AND jl.journal_entry_id=NEW.id
      AND jl.line_number=CASE WHEN v_memo.tax_amount>0 THEN 3 ELSE 2 END
      AND jl.account_id=v_post.receivable_account_id AND jl.debit=0 AND jl.credit=v_memo.total_amount) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo receivable line does not match its source total and account';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=v_post.revenue_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='revenue')
     OR NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=v_post.receivable_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='asset')
     OR (v_memo.tax_amount>0 AND NOT EXISTS(SELECT 1 FROM public.accounting_accounts a WHERE a.id=v_post.tax_account_id AND a.organization_id=v_org AND a.is_active AND a.account_type='liability')) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo journal accounts are inactive or do not match the required account types';
  END IF;

  UPDATE public.customer_return_credit_memos
     SET status='posted',posted_by_profile_id=v_actor,posted_at=pg_catalog.now()
   WHERE id=v_memo.id AND organization_id=v_org AND status='draft';
  UPDATE public.customers
     SET current_balance=COALESCE(current_balance,0)-v_memo.total_amount,updated_at=pg_catalog.now()
   WHERE id=v_memo.customer_id AND organization_id=v_org;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'accounting.customer_return_credit_memo_posted','customer_return_credit_memo',v_memo.id,
    pg_catalog.jsonb_build_object('status','draft','total_amount',v_memo.total_amount::text),
    pg_catalog.jsonb_build_object('status','posted','journal_entry_id',NEW.id,'entry_number',NEW.entry_number::text,
      'total_amount',v_memo.total_amount::text,'currency',v_memo.currency));
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.accounting_validate_return_credit_memo_journal_post() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS accounting_return_credit_memo_journal_post_guard ON public.accounting_journal_entries;
CREATE TRIGGER accounting_return_credit_memo_journal_post_guard
  BEFORE UPDATE OF status ON public.accounting_journal_entries
  FOR EACH ROW EXECUTE FUNCTION public.accounting_validate_return_credit_memo_journal_post();
REVOKE ALL ON FUNCTION public.fetch_customer_return_credit_memo_queue(integer) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.prepare_customer_return_credit_memo(uuid,uuid,uuid,uuid,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.void_customer_return_credit_memo_draft(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_customer_return_credit_memo_queue(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.prepare_customer_return_credit_memo(uuid,uuid,uuid,uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.void_customer_return_credit_memo_draft(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_account_statement()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_customer uuid;
  v_org uuid;
  v_invoices jsonb;
  v_payments jsonb;
  v_credits jsonb;
  v_summary jsonb;
  v_summary_as_of_utc timestamptz:=pg_catalog.clock_timestamp();
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.profiles p WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='authenticated active customer required for account statement';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active customer organization is required for account statement';
  END IF;
  SELECT c.id INTO v_customer
    FROM public.customers c
   WHERE c.profile_id=v_profile AND c.organization_id=v_org AND c.status='approved'
   ORDER BY c.created_at,c.id LIMIT 1;
  IF v_customer IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer account is not linked to the active profile';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',i.id,'invoice_number',i.invoice_number,'order_id',i.order_id,'customer_id',i.customer_id,
    'status',i.status,'issued_at',i.issued_at,'due_at',i.due_at,'currency',i.currency,
    'subtotal',i.subtotal,'tax_amount',i.tax_amount,'total_amount',i.total_amount,
    'paid_amount',i.paid_amount::text,'credit_memo_amount',i.credit_memo_amount::text,
    'outstanding_amount',(CASE WHEN i.status='void' THEN 0 ELSE GREATEST(i.total_amount-i.paid_amount-i.credit_memo_amount,0) END)::text
  ) ORDER BY i.issued_at DESC),'[]'::jsonb)
  INTO v_invoices
  FROM (
    SELECT ci.*,
      COALESCE(payments_by_invoice.paid_amount,0)::numeric(15,2) AS paid_amount,
      COALESCE(credits_by_invoice.credited_amount,0)::numeric(15,2) AS credit_memo_amount
    FROM public.customer_invoices ci
    LEFT JOIN (
      SELECT cp.invoice_id,SUM(cp.amount)::numeric(15,2) AS paid_amount
      FROM public.customer_payments cp WHERE cp.organization_id=v_org AND cp.customer_id=v_customer
      GROUP BY cp.invoice_id
    ) payments_by_invoice ON payments_by_invoice.invoice_id=ci.id
    LEFT JOIN (
      SELECT cm.invoice_id,SUM(cm.total_amount)::numeric(15,2) AS credited_amount
      FROM public.customer_return_credit_memos cm
      WHERE cm.organization_id=v_org AND cm.customer_id=v_customer AND cm.status='posted'
      GROUP BY cm.invoice_id
    ) credits_by_invoice ON credits_by_invoice.invoice_id=ci.id
    WHERE ci.organization_id=v_org AND ci.customer_id=v_customer
    ORDER BY ci.issued_at DESC,ci.id
    LIMIT 200
  ) i;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',p.id,'invoice_id',p.invoice_id,'amount',p.amount,'paid_at',p.paid_at
  ) ORDER BY p.paid_at DESC),'[]'::jsonb)
  INTO v_payments
  FROM (
    SELECT cp.* FROM public.customer_payments cp
     WHERE cp.organization_id=v_org AND cp.customer_id=v_customer
     ORDER BY cp.paid_at DESC,cp.id LIMIT 500
  ) p;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',p.id,'memo_number',p.memo_number,'invoice_id',p.invoice_id,'invoice_number',ci.invoice_number,
    'currency',p.currency,'subtotal_amount',p.subtotal_amount,'tax_amount',p.tax_amount,
    'total_amount',p.total_amount,'created_at',p.created_at,'posted_at',p.posted_at
  ) ORDER BY p.posted_at DESC,p.id),'[]'::jsonb)
  INTO v_credits
  FROM (
    SELECT cm.* FROM public.customer_return_credit_memos cm
     WHERE cm.organization_id=v_org AND cm.customer_id=v_customer AND cm.status='posted'
     ORDER BY cm.posted_at DESC,cm.id LIMIT 500
  ) p
  JOIN public.customer_invoices ci ON ci.id=p.invoice_id AND ci.organization_id=p.organization_id;

  WITH payments_by_invoice AS (
    SELECT cp.invoice_id,SUM(cp.amount)::numeric(15,2) AS paid_amount
      FROM public.customer_payments cp WHERE cp.organization_id=v_org AND cp.customer_id=v_customer GROUP BY cp.invoice_id
  ), credits_by_invoice AS (
    SELECT cm.invoice_id,SUM(cm.total_amount)::numeric(15,2) AS credited_amount
      FROM public.customer_return_credit_memos cm
     WHERE cm.organization_id=v_org AND cm.customer_id=v_customer AND cm.status='posted' GROUP BY cm.invoice_id
  ), invoice_balances AS (
    SELECT ci.currency,ci.due_at,ci.total_amount AS invoiced_amount,
      COALESCE(pbi.paid_amount,0) AS paid_amount,COALESCE(cbi.credited_amount,0) AS credited_amount,
      GREATEST(ci.total_amount-COALESCE(pbi.paid_amount,0)-COALESCE(cbi.credited_amount,0),0) AS outstanding_amount
    FROM public.customer_invoices ci
    LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id=ci.id
    LEFT JOIN credits_by_invoice cbi ON cbi.invoice_id=ci.id
    WHERE ci.organization_id=v_org AND ci.customer_id=v_customer AND ci.status<>'void'
  ), summary_by_currency AS (
    SELECT ib.currency,
      COALESCE(SUM(ib.invoiced_amount),0) AS invoiced,
      COALESCE(SUM(ib.paid_amount),0) AS paid,
      COALESCE(SUM(ib.credited_amount),0) AS credited,
      COALESCE(SUM(ib.outstanding_amount),0) AS outstanding,
      COUNT(*) FILTER(WHERE ib.outstanding_amount>0 AND ib.due_at IS NOT NULL AND (ib.due_at AT TIME ZONE 'UTC')::date < (v_summary_as_of_utc AT TIME ZONE 'UTC')::date)::integer AS overdue_invoice_count,
      COALESCE(SUM(ib.outstanding_amount) FILTER(WHERE ib.outstanding_amount>0 AND ib.due_at IS NOT NULL AND (ib.due_at AT TIME ZONE 'UTC')::date < (v_summary_as_of_utc AT TIME ZONE 'UTC')::date),0) AS overdue_outstanding,
      COUNT(*) FILTER(WHERE ib.outstanding_amount>0 AND ib.due_at IS NULL)::integer AS unknown_due_date_invoice_count,
      COALESCE(SUM(ib.outstanding_amount) FILTER(WHERE ib.outstanding_amount>0 AND ib.due_at IS NULL),0) AS unknown_due_date_outstanding
    FROM invoice_balances ib GROUP BY ib.currency
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'currency',s.currency,'invoiced',s.invoiced::text,'paid',s.paid::text,'credited',s.credited::text,
    'outstanding',s.outstanding::text,'overdue_invoice_count',s.overdue_invoice_count,
    'overdue_outstanding',s.overdue_outstanding::text,
    'unknown_due_date_invoice_count',s.unknown_due_date_invoice_count,
    'unknown_due_date_outstanding',s.unknown_due_date_outstanding::text
  ) ORDER BY s.currency),'[]'::jsonb)
  INTO v_summary FROM summary_by_currency s;

  RETURN pg_catalog.jsonb_build_object(
    'invoices',v_invoices,'payments',v_payments,'credits',v_credits,
    'summary_as_of_utc',v_summary_as_of_utc,'summary',v_summary
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_account_statement() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_account_statement() TO authenticated;
COMMENT ON FUNCTION public.get_customer_account_statement() IS
  'Customer statement with posted credit memos included in invoice receivables; draft credit memos have no balance effect.';
CREATE OR REPLACE FUNCTION public.fetch_staff_receivables_aging(p_limit integer DEFAULT 200,p_offset integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_as_of_utc date:=(pg_catalog.now() AT TIME ZONE 'UTC')::date;
  v_total_open bigint:=0;
  v_summary jsonb:='[]'::jsonb;
  v_items jsonb:='[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff organization is required'; END IF;
  IF p_limit IS NULL OR p_limit<1 OR p_limit>500 OR p_offset IS NULL OR p_offset<0 OR p_offset>10000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='limit must be 1-500 and offset must be between 0 and 10000000';
  END IF;

  WITH payments_by_invoice AS (
    SELECT cp.invoice_id,pg_catalog.sum(cp.amount)::numeric(15,2) AS paid_amount
      FROM public.customer_payments cp WHERE cp.organization_id=v_org GROUP BY cp.invoice_id
  ), credits_by_invoice AS (
    SELECT cm.invoice_id,pg_catalog.sum(cm.total_amount)::numeric(15,2) AS credited_amount
      FROM public.customer_return_credit_memos cm
     WHERE cm.organization_id=v_org AND cm.status='posted' GROUP BY cm.invoice_id
  ), invoice_balances AS (
    SELECT ci.id,ci.invoice_number,ci.customer_id,
      COALESCE(NULLIF(pg_catalog.btrim(c.business_name),''),NULLIF(pg_catalog.btrim(c.contact_name),''),ci.customer_id::text) AS customer_name,
      ci.issued_at,ci.due_at,COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(ci.currency)),''),'UNSPECIFIED') AS currency,
      ci.total_amount::numeric(15,2) AS total_amount,
      COALESCE(pbi.paid_amount,0)::numeric(15,2) AS paid_amount,
      COALESCE(cbi.credited_amount,0)::numeric(15,2) AS credit_memo_amount,
      GREATEST(ci.total_amount-COALESCE(pbi.paid_amount,0)-COALESCE(cbi.credited_amount,0),0)::numeric(15,2) AS outstanding_amount,
      CASE WHEN ci.due_at IS NULL THEN NULL ELSE (ci.due_at AT TIME ZONE 'UTC')::date END AS due_date_utc
    FROM public.customer_invoices ci
    LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id=ci.id
    LEFT JOIN credits_by_invoice cbi ON cbi.invoice_id=ci.id
    LEFT JOIN public.customers c ON c.id=ci.customer_id AND c.organization_id=ci.organization_id
    WHERE ci.organization_id=v_org AND ci.status<>'void'
  ), aged AS (
    SELECT ib.*,
      CASE WHEN ib.due_date_utc IS NULL THEN NULL WHEN ib.due_date_utc<v_as_of_utc THEN v_as_of_utc-ib.due_date_utc ELSE 0 END AS days_overdue
    FROM invoice_balances ib
  ), bucketed AS (
    SELECT a.*,
      CASE WHEN a.due_date_utc IS NULL THEN 'unknown_due_date'
           WHEN a.days_overdue=0 THEN 'current'
           WHEN a.days_overdue<=30 THEN 'days_1_30'
           WHEN a.days_overdue<=60 THEN 'days_31_60'
           WHEN a.days_overdue<=90 THEN 'days_61_90'
           ELSE 'over_90' END AS aging_bucket
    FROM aged a WHERE a.outstanding_amount>0
  ), summary_by_currency AS (
    SELECT b.currency,
      pg_catalog.count(*)::integer AS open_invoice_count,
      pg_catalog.count(*) FILTER(WHERE b.aging_bucket NOT IN ('current','unknown_due_date'))::integer AS overdue_invoice_count,
      pg_catalog.count(*) FILTER(WHERE b.aging_bucket='unknown_due_date')::integer AS unknown_due_date_count,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER(WHERE b.aging_bucket='current'),0)::numeric(15,2) AS current_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER(WHERE b.aging_bucket='days_1_30'),0)::numeric(15,2) AS days_1_30_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER(WHERE b.aging_bucket='days_31_60'),0)::numeric(15,2) AS days_31_60_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER(WHERE b.aging_bucket='days_61_90'),0)::numeric(15,2) AS days_61_90_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER(WHERE b.aging_bucket='over_90'),0)::numeric(15,2) AS over_90_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER(WHERE b.aging_bucket='unknown_due_date'),0)::numeric(15,2) AS unknown_due_date_amount,
      pg_catalog.sum(b.outstanding_amount)::numeric(15,2) AS total_outstanding_amount
    FROM bucketed b GROUP BY b.currency
  ), page_items AS (
    SELECT * FROM bucketed
     ORDER BY days_overdue DESC NULLS LAST,due_at ASC NULLS LAST,issued_at ASC,id
     LIMIT p_limit OFFSET p_offset
  )
  SELECT
    (SELECT pg_catalog.count(*) FROM bucketed),
    (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'currency',s.currency,'open_invoice_count',s.open_invoice_count,'overdue_invoice_count',s.overdue_invoice_count,
      'unknown_due_date_count',s.unknown_due_date_count,'current_amount',s.current_amount,
      'days_1_30_amount',s.days_1_30_amount,'days_31_60_amount',s.days_31_60_amount,
      'days_61_90_amount',s.days_61_90_amount,'over_90_amount',s.over_90_amount,
      'unknown_due_date_amount',s.unknown_due_date_amount,'total_outstanding_amount',s.total_outstanding_amount
    ) ORDER BY s.currency),'[]'::jsonb) FROM summary_by_currency s),
    (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'id',p.id,'invoice_number',p.invoice_number,'customer_id',p.customer_id,'customer_name',p.customer_name,
      'issued_at',p.issued_at,'due_at',p.due_at,'currency',p.currency,'total_amount',p.total_amount,
      'paid_amount',p.paid_amount,'credit_memo_amount',p.credit_memo_amount,'outstanding_amount',p.outstanding_amount,
      'days_overdue',p.days_overdue,'aging_bucket',p.aging_bucket
    ) ORDER BY p.days_overdue DESC NULLS LAST,p.due_at ASC NULLS LAST,p.issued_at ASC,p.id),'[]'::jsonb) FROM page_items p)
  INTO v_total_open,v_summary,v_items;

  RETURN pg_catalog.jsonb_build_object(
    'as_of_utc',v_as_of_utc,'limit',p_limit,'offset',p_offset,'total_open_invoices',v_total_open,
    'has_more',p_offset+pg_catalog.jsonb_array_length(v_items)<v_total_open,'summary',v_summary,'items',v_items
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_staff_receivables_aging(integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_receivables_aging(integer,integer) TO authenticated;
COMMENT ON TABLE public.customer_return_credit_memos IS
  'Source-linked customer credit memos; only the guarded posting of their balanced journal changes the receivables ledger.';
COMMENT ON TABLE public.accounting_return_credit_memo_postings IS
  'Immutable tenant-scoped link from an inspected customer return and original invoice to a balanced credit memo journal draft/posting.';
COMMENT ON FUNCTION public.prepare_customer_return_credit_memo(uuid,uuid,uuid,uuid,uuid) IS
  'Creates an idempotent YER credit memo and balanced journal draft from a fully received return and unambiguous original invoice lines; posting requires the accounting source guard.';

-- SOURCE: 20261020080000_customer_return_credit_memo_pdf.sql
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
   WHERE m.id=p_credit_memo_id AND m.organization_id=v_org AND m.status IN ('draft','posted');
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='credit memo was not found in the active organization or is not printable';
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
      'total_amount',m.total_amount,'created_at',m.created_at,'posted_at',m.posted_at),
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
  WHERE m.id=v_memo.id AND m.organization_id=v_org AND m.status IN ('draft','posted');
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

-- SOURCE: 20261020100000_staff_finance_document_print.sql
CREATE OR REPLACE FUNCTION public.get_finance_document_print_options(p_limit integer DEFAULT 500)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid;
  v_cc bigint; v_ic bigint; v_mc bigint;
  v_customers jsonb; v_invoices jsonb; v_memos jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance()
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to list printable customer documents';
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
  RETURN jsonb_build_object('customers',v_customers,'customers_has_more',v_cc>p_limit,
    'invoices',v_invoices,'invoices_has_more',v_ic>p_limit,'credit_memos',v_memos,'credit_memos_has_more',v_mc>p_limit,'limit',p_limit);
END;$function$;
CREATE OR REPLACE FUNCTION public.get_staff_customer_invoice_print_data(p_invoice_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_invoice public.customer_invoices%ROWTYPE;
  v_customer jsonb; v_lines jsonb; v_count integer; v_subtotal numeric(15,2);
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance()
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to print a customer invoice';
  END IF;
  IF p_invoice_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice id is required'; END IF;
  SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=p_invoice_id AND i.organization_id=v_org;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='invoice was not found in the active organization'; END IF;
  IF v_invoice.subtotal IS NULL OR v_invoice.tax_amount IS NULL OR v_invoice.total_amount IS NULL
     OR v_invoice.subtotal<0 OR v_invoice.tax_amount<0
     OR round(v_invoice.subtotal+v_invoice.tax_amount,2) IS DISTINCT FROM v_invoice.total_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice subtotal, tax and total do not reconcile; printing was denied';
  END IF;
  SELECT count(*)::integer,COALESCE(sum(li.line_total),0)::numeric(15,2) INTO v_count,v_subtotal
    FROM public.customer_invoice_items li WHERE li.invoice_id=v_invoice.id AND li.organization_id=v_org;
  IF v_count<1 OR v_count>500 OR v_subtotal IS DISTINCT FROM v_invoice.subtotal THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice lines are incomplete or do not reconcile with the stored subtotal';
  END IF;
  SELECT jsonb_build_object('id',c.id,'customer_code',c.customer_code,'business_name',c.business_name,'contact_name',c.contact_name)
    INTO v_customer FROM public.customers c WHERE c.id=v_invoice.customer_id AND c.organization_id=v_org;
  IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='invoice customer was not found in the active organization'; END IF;
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',li.id,'item_code',li.item_code,'description',li.description,'unit',li.unit,
    'quantity',li.quantity::text,'unit_price',li.unit_price::text,'line_total',li.line_total::text) ORDER BY li.created_at,li.id),'[]'::jsonb)
    INTO v_lines FROM public.customer_invoice_items li WHERE li.invoice_id=v_invoice.id AND li.organization_id=v_org;
  RETURN jsonb_build_object('invoice',jsonb_build_object('id',v_invoice.id,'invoice_number',v_invoice.invoice_number,'status',v_invoice.status,
    'issued_at',v_invoice.issued_at,'due_at',v_invoice.due_at,'currency',v_invoice.currency,'subtotal',v_invoice.subtotal::text,
    'tax_amount',v_invoice.tax_amount::text,'total_amount',v_invoice.total_amount::text),'customer',v_customer,'lines',v_lines);
END;$function$;
CREATE OR REPLACE FUNCTION public.get_staff_customer_account_statement(p_customer_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path='' AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_customer public.customers%ROWTYPE;
  v_invoices jsonb; v_payments jsonb; v_credits jsonb; v_summary jsonb;
  v_asof timestamptz:=pg_catalog.clock_timestamp(); v_ic bigint; v_pc bigint; v_mc bigint;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance()
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','accountant')) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to print a customer account statement';
  END IF;
  IF p_customer_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer id is required'; END IF;
  SELECT c.* INTO v_customer FROM public.customers c WHERE c.id=p_customer_id AND c.organization_id=v_org;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='customer was not found in the active organization'; END IF;
  SELECT count(*) INTO v_ic FROM public.customer_invoices i WHERE i.organization_id=v_org AND i.customer_id=v_customer.id;
  SELECT count(*) INTO v_pc FROM public.customer_payments p WHERE p.organization_id=v_org AND p.customer_id=v_customer.id;
  SELECT count(*) INTO v_mc FROM public.customer_return_credit_memos m WHERE m.organization_id=v_org AND m.customer_id=v_customer.id AND m.status='posted';

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',i.id,'invoice_number',i.invoice_number,'status',i.status,'issued_at',i.issued_at,
    'due_at',i.due_at,'currency',i.currency,'subtotal',i.subtotal::text,'tax_amount',i.tax_amount::text,'total_amount',i.total_amount::text,
    'paid_amount',i.paid_amount::text,'credit_memo_amount',i.credit_memo_amount::text,
    'outstanding_amount',(CASE WHEN i.status='void' THEN 0 ELSE GREATEST(i.total_amount-i.paid_amount-i.credit_memo_amount,0) END)::numeric(15,2)::text)
    ORDER BY i.issued_at DESC,i.id),'[]'::jsonb) INTO v_invoices
    FROM (SELECT ci.*,COALESCE(pb.paid,0)::numeric(15,2) AS paid_amount,COALESCE(cb.credited,0)::numeric(15,2) AS credit_memo_amount
      FROM public.customer_invoices ci
      LEFT JOIN (SELECT cp.invoice_id,sum(cp.amount)::numeric(15,2) AS paid FROM public.customer_payments cp
        WHERE cp.organization_id=v_org AND cp.customer_id=v_customer.id GROUP BY cp.invoice_id) pb ON pb.invoice_id=ci.id
      LEFT JOIN (SELECT cm.invoice_id,sum(cm.total_amount)::numeric(15,2) AS credited FROM public.customer_return_credit_memos cm
        WHERE cm.organization_id=v_org AND cm.customer_id=v_customer.id AND cm.status='posted' GROUP BY cm.invoice_id) cb ON cb.invoice_id=ci.id
      WHERE ci.organization_id=v_org AND ci.customer_id=v_customer.id ORDER BY ci.issued_at DESC,ci.id LIMIT 200) i;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',p.id,'invoice_id',p.invoice_id,'invoice_number',ci.invoice_number,
    'currency',ci.currency,'amount',p.amount::text,'paid_at',p.paid_at,'payment_method',p.payment_method,'reference',p.reference)
    ORDER BY p.paid_at DESC,p.id),'[]'::jsonb) INTO v_payments
    FROM (SELECT cp.* FROM public.customer_payments cp WHERE cp.organization_id=v_org AND cp.customer_id=v_customer.id
      ORDER BY cp.paid_at DESC,cp.id LIMIT 500) p
    JOIN public.customer_invoices ci ON ci.id=p.invoice_id AND ci.organization_id=v_org AND ci.customer_id=v_customer.id;

  SELECT COALESCE(jsonb_agg(jsonb_build_object('id',m.id,'memo_number',m.memo_number,'invoice_id',m.invoice_id,
    'invoice_number',i.invoice_number,'currency',m.currency,'subtotal_amount',m.subtotal_amount::text,'tax_amount',m.tax_amount::text,
    'total_amount',m.total_amount::text,'created_at',m.created_at,'posted_at',m.posted_at) ORDER BY m.posted_at DESC,m.id),'[]'::jsonb)
    INTO v_credits FROM (SELECT cm.* FROM public.customer_return_credit_memos cm
      WHERE cm.organization_id=v_org AND cm.customer_id=v_customer.id AND cm.status='posted'
      ORDER BY cm.posted_at DESC,cm.id LIMIT 500) m
    JOIN public.customer_invoices i ON i.id=m.invoice_id AND i.organization_id=v_org;

  WITH pb AS (SELECT cp.invoice_id,sum(cp.amount)::numeric(15,2) AS paid FROM public.customer_payments cp
      WHERE cp.organization_id=v_org AND cp.customer_id=v_customer.id GROUP BY cp.invoice_id),
    cb AS (SELECT cm.invoice_id,sum(cm.total_amount)::numeric(15,2) AS credited FROM public.customer_return_credit_memos cm
      WHERE cm.organization_id=v_org AND cm.customer_id=v_customer.id AND cm.status='posted' GROUP BY cm.invoice_id),
    balances AS (SELECT ci.currency,ci.due_at,ci.total_amount AS invoiced,COALESCE(pb.paid,0) AS paid,
      COALESCE(cb.credited,0) AS credited,GREATEST(ci.total_amount-COALESCE(pb.paid,0)-COALESCE(cb.credited,0),0)::numeric(15,2) AS outstanding
      FROM public.customer_invoices ci LEFT JOIN pb ON pb.invoice_id=ci.id LEFT JOIN cb ON cb.invoice_id=ci.id
      WHERE ci.organization_id=v_org AND ci.customer_id=v_customer.id AND ci.status<>'void'),
    sums AS (SELECT b.currency,COALESCE(sum(b.invoiced),0)::numeric(15,2) AS invoiced,
      COALESCE(sum(b.paid),0)::numeric(15,2) AS paid,COALESCE(sum(b.credited),0)::numeric(15,2) AS credited,
      COALESCE(sum(b.outstanding),0)::numeric(15,2) AS outstanding,
      count(*) FILTER(WHERE b.outstanding>0 AND b.due_at IS NOT NULL AND (b.due_at AT TIME ZONE 'UTC')::date<(v_asof AT TIME ZONE 'UTC')::date)::integer AS overdue_count,
      COALESCE(sum(b.outstanding) FILTER(WHERE b.outstanding>0 AND b.due_at IS NOT NULL AND (b.due_at AT TIME ZONE 'UTC')::date<(v_asof AT TIME ZONE 'UTC')::date),0)::numeric(15,2) AS overdue_amount,
      count(*) FILTER(WHERE b.outstanding>0 AND b.due_at IS NULL)::integer AS unknown_due_count,
      COALESCE(sum(b.outstanding) FILTER(WHERE b.outstanding>0 AND b.due_at IS NULL),0)::numeric(15,2) AS unknown_due_amount
      FROM balances b GROUP BY b.currency)
    SELECT COALESCE(jsonb_agg(jsonb_build_object('currency',s.currency,'invoiced',s.invoiced::text,'paid',s.paid::text,
      'credited',s.credited::text,'outstanding',s.outstanding::text,'overdue_invoice_count',s.overdue_count,
      'overdue_outstanding',s.overdue_amount::text,'unknown_due_date_invoice_count',s.unknown_due_count,
      'unknown_due_date_outstanding',s.unknown_due_amount::text) ORDER BY s.currency),'[]'::jsonb) INTO v_summary FROM sums s;

  RETURN jsonb_build_object('customer',jsonb_build_object('id',v_customer.id,'customer_code',v_customer.customer_code,
      'business_name',v_customer.business_name,'contact_name',v_customer.contact_name),
    'invoices',v_invoices,'payments',v_payments,'credits',v_credits,'summary_as_of_utc',v_asof,'summary',v_summary,
    'truncated',jsonb_build_object('invoices',v_ic>200,'payments',v_pc>500,'credits',v_mc>500));
END;$function$;
REVOKE ALL ON FUNCTION public.get_finance_document_print_options(integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_finance_document_print_options(integer) TO authenticated;
REVOKE ALL ON FUNCTION public.get_staff_customer_invoice_print_data(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_staff_customer_invoice_print_data(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.get_staff_customer_account_statement(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_staff_customer_account_statement(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_finance_document_print_options(integer) IS 'Tenant-scoped finance print selectors for active admin, manager and accountant profiles.';
COMMENT ON FUNCTION public.get_staff_customer_invoice_print_data(uuid) IS 'Finance-only tenant-scoped invoice print source; validates all line totals against the stored invoice subtotal.';
COMMENT ON FUNCTION public.get_staff_customer_account_statement(uuid) IS 'Finance-only tenant-scoped full-ledger account statement; posted credit memos reduce receivables and detail arrays expose truncation flags.';

-- SOURCE: 20261020120000_stock_count_start_audit.sql
CREATE OR REPLACE FUNCTION public.audit_stock_count_session_start()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF NEW.status <> 'open' THEN
    RETURN NEW;
  END IF;

  IF auth.uid() IS NULL OR NOT EXISTS (
    SELECT 1
      FROM public.profiles AS p
     WHERE p.id = NEW.started_by
       AND p.auth_user_id = auth.uid()
       AND p.organization_id = NEW.organization_id
       AND p.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'invalid actor for stock-count audit';
  END IF;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, new_value
  ) VALUES (
    NEW.organization_id,
    NEW.started_by,
    'inventory.stock_count.started',
    'stock_count_session',
    NEW.id,
    pg_catalog.jsonb_build_object(
      'warehouse_id', NEW.warehouse_id,
      'status', NEW.status,
      'started_at', NEW.started_at
    )
  );

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.audit_stock_count_session_start() FROM PUBLIC, anon, authenticated;
DO $block$
BEGIN
  IF has_function_privilege('anon', 'public.audit_stock_count_session_start()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.audit_stock_count_session_start()', 'EXECUTE') THEN
    RAISE EXCEPTION 'client roles must not execute stock-count audit trigger function directly';
  END IF;
END;
$block$;
DROP TRIGGER IF EXISTS inventory_stock_count_start_audit ON public.stock_count_sessions;
CREATE TRIGGER inventory_stock_count_start_audit
AFTER INSERT ON public.stock_count_sessions
FOR EACH ROW EXECUTE FUNCTION public.audit_stock_count_session_start();
COMMENT ON FUNCTION public.audit_stock_count_session_start() IS
  'Writes one tenant-verified metadata-only audit event for each newly created open stock-count session; idempotent replays do not fire the INSERT trigger.';

-- SOURCE: 20261020130000_ai_gateway_usage_measurement_basis.sql
ALTER TABLE public.ai_usage_ledger
 ADD COLUMN IF NOT EXISTS actor_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
 ADD COLUMN IF NOT EXISTS usage_measurement_status text NOT NULL DEFAULT 'legacy_unknown',
 ADD COLUMN IF NOT EXISTS observed_input_tokens bigint,
 ADD COLUMN IF NOT EXISTS observed_output_tokens bigint,
 ADD COLUMN IF NOT EXISTS provider_attempt_count smallint NOT NULL DEFAULT 0,
 ADD COLUMN IF NOT EXISTS provider_attempts jsonb NOT NULL DEFAULT '[]'::jsonb,
 ADD COLUMN IF NOT EXISTS outcome_reason text;
DO $constraints$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_ledger'::regclass AND conname='ai_usage_ledger_measurement_status_check') THEN
  ALTER TABLE public.ai_usage_ledger ADD CONSTRAINT ai_usage_ledger_measurement_status_check CHECK(usage_measurement_status IN('measured','partial','unknown','not_attempted','legacy_unknown'));
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_ledger'::regclass AND conname='ai_usage_ledger_observed_input_check') THEN
  ALTER TABLE public.ai_usage_ledger ADD CONSTRAINT ai_usage_ledger_observed_input_check CHECK(observed_input_tokens IS NULL OR observed_input_tokens BETWEEN 0 AND 2000000);
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_ledger'::regclass AND conname='ai_usage_ledger_observed_output_check') THEN
  ALTER TABLE public.ai_usage_ledger ADD CONSTRAINT ai_usage_ledger_observed_output_check CHECK(observed_output_tokens IS NULL OR observed_output_tokens BETWEEN 0 AND 100000);
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_ledger'::regclass AND conname='ai_usage_ledger_attempt_count_check') THEN
  ALTER TABLE public.ai_usage_ledger ADD CONSTRAINT ai_usage_ledger_attempt_count_check CHECK(provider_attempt_count BETWEEN 0 AND 2);
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_ledger'::regclass AND conname='ai_usage_ledger_attempts_array_check') THEN
  ALTER TABLE public.ai_usage_ledger ADD CONSTRAINT ai_usage_ledger_attempts_array_check CHECK(jsonb_typeof(provider_attempts)='array' AND jsonb_array_length(provider_attempts)<=2);
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_ledger'::regclass AND conname='ai_usage_ledger_attempt_count_matches_check') THEN
  ALTER TABLE public.ai_usage_ledger ADD CONSTRAINT ai_usage_ledger_attempt_count_matches_check CHECK(provider_attempt_count=jsonb_array_length(provider_attempts));
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_ledger'::regclass AND conname='ai_usage_ledger_outcome_reason_check') THEN
  ALTER TABLE public.ai_usage_ledger ADD CONSTRAINT ai_usage_ledger_outcome_reason_check CHECK(outcome_reason IS NULL OR outcome_reason IN('ai_disabled','provider_not_configured','gateway_configuration_failed','quota_reservation_disabled','quota_exceeded'));
 END IF;
END $constraints$;
UPDATE public.ai_usage_ledger l SET actor_profile_id=r.actor_profile_id
 FROM public.ai_usage_reservations r WHERE r.organization_id=l.organization_id AND r.request_id=l.request_id AND l.actor_profile_id IS NULL;
CREATE OR REPLACE FUNCTION public.reserve_ai_gateway_usage(p_user_id uuid,p_request_id text,p_estimated_input_tokens bigint,p_estimated_output_tokens bigint,p_estimated_cost numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid; v_org uuid; v_budget public.ai_usage_budgets%ROWTYPE;
 v_daily_cost numeric(15,6):=0; v_month_cost numeric(15,6):=0; v_daily_tokens bigint:=0; v_month_tokens bigint:=0;
 v_res_cost numeric(15,6):=0; v_res_daily_tokens bigint:=0; v_res_month_tokens bigint:=0; v_reservation public.ai_usage_reservations%ROWTYPE;
BEGIN
 IF coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role' AND session_user NOT IN('postgres','supabase_admin') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='trusted AI gateway required'; END IF;
 IF p_user_id IS NULL OR coalesce(length(btrim(p_request_id)),0)<1 OR length(p_request_id)>120
  OR p_estimated_input_tokens IS NULL OR p_estimated_input_tokens NOT BETWEEN 0 AND 2000000
  OR p_estimated_output_tokens IS NULL OR p_estimated_output_tokens NOT BETWEEN 0 AND 100000
  OR p_estimated_cost IS NULL OR p_estimated_cost NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='AI quota reservation input is invalid'; END IF;
 SELECT p.id,p.organization_id INTO v_profile,v_org FROM public.profiles p WHERE p.auth_user_id=p_user_id AND p.is_active=true ORDER BY p.created_at,p.id LIMIT 1;
 IF v_profile IS NULL OR v_org IS NULL THEN RETURN jsonb_build_object('status','unauthorized'); END IF;
 SELECT b.* INTO v_budget FROM public.ai_usage_budgets b WHERE b.organization_id=v_org FOR UPDATE;
 IF NOT FOUND OR NOT v_budget.ai_enabled THEN RETURN jsonb_build_object('status','disabled'); END IF;
 IF EXISTS(SELECT 1 FROM public.ai_usage_reservations r WHERE r.organization_id=v_org AND r.request_id=p_request_id)
  OR EXISTS(SELECT 1 FROM public.ai_usage_ledger l WHERE l.organization_id=v_org AND l.request_id=p_request_id) THEN RETURN jsonb_build_object('status','duplicate_request'); END IF;
 UPDATE public.ai_usage_reservations SET status='expired' WHERE organization_id=v_org AND status='reserved' AND expires_at<=now();
 SELECT coalesce(sum(l.estimated_cost),0),coalesce(sum(l.input_tokens+l.output_tokens),0) INTO v_daily_cost,v_daily_tokens
 FROM public.ai_usage_ledger l WHERE l.organization_id=v_org AND l.created_at>=date_trunc('day',now()) AND l.result_status<>'rejected_quota';
 SELECT coalesce(sum(l.estimated_cost),0),coalesce(sum(l.input_tokens+l.output_tokens),0) INTO v_month_cost,v_month_tokens
 FROM public.ai_usage_ledger l WHERE l.organization_id=v_org AND l.created_at>=date_trunc('month',now()) AND l.result_status<>'rejected_quota';
 SELECT coalesce(sum(r.reserved_cost),0),coalesce(sum(r.reserved_input_tokens+r.reserved_output_tokens) FILTER(WHERE r.created_at>=date_trunc('day',now())),0),coalesce(sum(r.reserved_input_tokens+r.reserved_output_tokens),0)
 INTO v_res_cost,v_res_daily_tokens,v_res_month_tokens FROM public.ai_usage_reservations r WHERE r.organization_id=v_org AND r.status='reserved' AND r.expires_at>now();
 IF p_estimated_cost>v_budget.per_request_cost_limit OR v_daily_cost+v_res_cost+p_estimated_cost>v_budget.daily_cost_limit
  OR v_month_cost+v_res_cost+p_estimated_cost>v_budget.monthly_cost_limit
  OR v_daily_tokens+v_res_daily_tokens+p_estimated_input_tokens+p_estimated_output_tokens>v_budget.daily_token_limit
  OR v_month_tokens+v_res_month_tokens+p_estimated_input_tokens+p_estimated_output_tokens>v_budget.monthly_token_limit THEN
  INSERT INTO public.ai_usage_ledger(organization_id,actor_profile_id,request_id,model_name,input_tokens,output_tokens,estimated_cost,execution_time_ms,fallback_used,result_status,usage_measurement_status,provider_attempt_count,provider_attempts,outcome_reason)
  VALUES(v_org,v_profile,p_request_id,'quota_gate',0,0,0,0,false,'rejected_quota','not_attempted',0,'[]'::jsonb,'quota_exceeded')
  ON CONFLICT(organization_id,request_id) DO NOTHING;
  RETURN jsonb_build_object('status','quota_exceeded');
 END IF;
 INSERT INTO public.ai_usage_reservations(organization_id,actor_profile_id,request_id,provider,model_name,reserved_input_tokens,reserved_output_tokens,reserved_cost,status)
 VALUES(v_org,v_profile,p_request_id,v_budget.primary_provider,v_budget.primary_model,p_estimated_input_tokens,p_estimated_output_tokens,p_estimated_cost,'reserved')
 RETURNING * INTO v_reservation;
 RETURN jsonb_build_object('status','reserved','reservation_id',v_reservation.id,'request_id',v_reservation.request_id);
END;
$function$;
REVOKE ALL ON FUNCTION public.reserve_ai_gateway_usage(uuid,text,bigint,bigint,numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_ai_gateway_usage(uuid,text,bigint,bigint,numeric) TO service_role;
CREATE OR REPLACE FUNCTION public.complete_ai_gateway_usage_v2(
 p_reservation_id uuid,p_input_tokens bigint,p_output_tokens bigint,p_estimated_cost numeric,p_execution_time_ms bigint,p_provider text,p_model_name text,p_result_status text,p_fallback_used boolean,
 p_observed_input_tokens bigint,p_observed_output_tokens bigint,p_usage_measurement_status text,p_provider_attempts jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_res public.ai_usage_reservations%ROWTYPE; v_attempt jsonb; v_completion jsonb; v_rows integer:=0; v_success integer:=0; v_failed integer:=0; v_in bigint:=0; v_out bigint:=0;
BEGIN
 IF coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role' AND session_user NOT IN('postgres','supabase_admin') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='trusted AI gateway required'; END IF;
 IF p_reservation_id IS NULL OR p_input_tokens IS NULL OR p_input_tokens NOT BETWEEN 0 AND 2000000 OR p_output_tokens IS NULL OR p_output_tokens NOT BETWEEN 0 AND 100000
  OR p_estimated_cost IS NULL OR p_estimated_cost NOT BETWEEN 0 AND 10000 OR p_execution_time_ms IS NULL OR p_execution_time_ms NOT BETWEEN 0 AND 600000
  OR coalesce(p_provider,'') NOT IN('openai_compatible','gemini','quota_gate') OR length(coalesce(p_model_name,''))>180
  OR coalesce(p_result_status,'') NOT IN('completed','failed','fallback') OR coalesce(p_usage_measurement_status,'') NOT IN('measured','partial','unknown')
  OR jsonb_typeof(p_provider_attempts) IS DISTINCT FROM 'array' OR jsonb_array_length(p_provider_attempts) NOT BETWEEN 1 AND 2 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='AI usage telemetry input is invalid'; END IF;
 FOR v_attempt IN SELECT value FROM jsonb_array_elements(p_provider_attempts) AS attempts(value) LOOP
  IF jsonb_typeof(v_attempt)<>'object' OR coalesce(v_attempt->>'provider','') NOT IN('openai_compatible','gemini') OR length(coalesce(v_attempt->>'model','')) NOT BETWEEN 1 AND 160
   OR jsonb_typeof(v_attempt->'fallback') IS DISTINCT FROM 'boolean' OR coalesce(v_attempt->>'status','') NOT IN('succeeded','failed')
   OR coalesce(v_attempt->>'elapsed_ms','') !~ '^(0|[1-9][0-9]{0,5})$' OR (v_attempt->>'elapsed_ms')::integer>600000 THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='AI provider attempt metadata is invalid'; END IF;
  IF v_attempt->>'status'='succeeded' THEN
   IF coalesce(v_attempt->>'observed_input_tokens','') !~ '^(0|[1-9][0-9]{0,6})$' OR (v_attempt->>'observed_input_tokens')::bigint>2000000
    OR coalesce(v_attempt->>'observed_output_tokens','') !~ '^(0|[1-9][0-9]{0,5})$' OR (v_attempt->>'observed_output_tokens')::bigint>100000
    OR coalesce(v_attempt->>'estimated_cost','') !~ '^(0|[1-9][0-9]{0,4})([.][0-9]{1,6})?$'
    OR (v_attempt->>'estimated_cost')::numeric NOT BETWEEN 0 AND 10000 OR coalesce(v_attempt->>'error_code','')<>'' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='successful provider telemetry invalid'; END IF;
   v_success:=v_success+1;v_in:=v_in+(v_attempt->>'observed_input_tokens')::bigint;v_out:=v_out+(v_attempt->>'observed_output_tokens')::bigint;
  ELSE
   IF v_attempt->>'observed_input_tokens' IS NOT NULL OR v_attempt->>'observed_output_tokens' IS NOT NULL OR v_attempt->>'estimated_cost' IS NOT NULL
    OR coalesce(v_attempt->>'error_code','') !~ '^[a-z0-9_]{1,80}$' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='failed provider use must remain unknown'; END IF;
   v_failed:=v_failed+1;
  END IF;
 END LOOP;
 IF p_usage_measurement_status='measured' THEN
  IF v_success<>1 OR v_failed<>0 OR p_observed_input_tokens IS DISTINCT FROM v_in OR p_observed_output_tokens IS DISTINCT FROM v_out
   OR p_observed_input_tokens IS NULL OR p_observed_output_tokens IS NULL OR p_fallback_used IS DISTINCT FROM
   (SELECT (value->>'fallback')::boolean FROM jsonb_array_elements(p_provider_attempts) attempts(value) WHERE value->>'status'='succeeded' LIMIT 1) THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='measured usage mismatch'; END IF;
 ELSIF p_usage_measurement_status='partial' THEN
  IF v_success<>1 OR v_failed<1 OR jsonb_array_length(p_provider_attempts)<>2 OR p_fallback_used IS DISTINCT FROM true
   OR p_observed_input_tokens IS DISTINCT FROM v_in OR p_observed_output_tokens IS DISTINCT FROM v_out THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='partial usage mismatch'; END IF;
 ELSE
  IF v_success<>0 OR v_failed<1 OR p_observed_input_tokens IS NOT NULL OR p_observed_output_tokens IS NOT NULL THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unknown usage cannot claim measured tokens'; END IF;
 END IF;
 SELECT r.* INTO v_res FROM public.ai_usage_reservations r WHERE r.id=p_reservation_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='AI reservation not found'; END IF;
 IF v_res.status='completed' THEN RETURN jsonb_build_object('status','already_completed','request_id',v_res.request_id); END IF;
 IF v_res.status<>'reserved' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='AI reservation inactive'; END IF;
 v_completion:=public.complete_ai_gateway_usage(p_reservation_id,p_input_tokens,p_output_tokens,p_estimated_cost,p_execution_time_ms,p_provider,p_model_name,p_result_status,p_fallback_used);
 IF v_completion->>'status' IS DISTINCT FROM 'completed' THEN RETURN v_completion; END IF;
 UPDATE public.ai_usage_ledger SET actor_profile_id=v_res.actor_profile_id,usage_measurement_status=p_usage_measurement_status,
  observed_input_tokens=p_observed_input_tokens,observed_output_tokens=p_observed_output_tokens,provider_attempt_count=jsonb_array_length(p_provider_attempts),provider_attempts=p_provider_attempts,outcome_reason=NULL
 WHERE organization_id=v_res.organization_id AND request_id=v_res.request_id;
 GET DIAGNOSTICS v_rows=ROW_COUNT;IF v_rows<>1 THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='AI ledger row not finalized';END IF;
 RETURN v_completion;
END;
$function$;
REVOKE ALL ON FUNCTION public.complete_ai_gateway_usage_v2(uuid,bigint,bigint,numeric,bigint,text,text,text,boolean,bigint,bigint,text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.complete_ai_gateway_usage_v2(uuid,bigint,bigint,numeric,bigint,text,text,text,boolean,bigint,bigint,text,jsonb) TO service_role;
CREATE OR REPLACE FUNCTION public.record_ai_gateway_no_provider_attempt(p_user_id uuid,p_request_id text,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid;v_org uuid;v_rows integer:=0;v_actor uuid;v_reason text;
BEGIN
 IF coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role' AND session_user NOT IN('postgres','supabase_admin') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='trusted AI gateway required';END IF;
 IF p_user_id IS NULL OR coalesce(length(btrim(p_request_id)),0)<1 OR length(p_request_id)>120
  OR coalesce(p_reason,'') NOT IN('ai_disabled','provider_not_configured','gateway_configuration_failed','quota_reservation_disabled') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='AI no-provider outcome invalid';END IF;
 SELECT p.id,p.organization_id INTO v_profile,v_org FROM public.profiles p WHERE p.auth_user_id=p_user_id AND p.is_active=true ORDER BY p.created_at,p.id LIMIT 1;
 IF v_profile IS NULL OR v_org IS NULL THEN RETURN jsonb_build_object('status','unauthorized');END IF;
 INSERT INTO public.ai_usage_ledger(organization_id,actor_profile_id,request_id,model_name,input_tokens,output_tokens,estimated_cost,execution_time_ms,fallback_used,result_status,usage_measurement_status,provider_attempt_count,provider_attempts,outcome_reason)
 VALUES(v_org,v_profile,p_request_id,'gateway_unavailable',0,0,0,0,false,'fallback','not_attempted',0,'[]'::jsonb,p_reason) ON CONFLICT(organization_id,request_id) DO NOTHING;
 GET DIAGNOSTICS v_rows=ROW_COUNT;
 IF v_rows=0 THEN
  SELECT actor_profile_id,outcome_reason INTO v_actor,v_reason FROM public.ai_usage_ledger WHERE organization_id=v_org AND request_id=p_request_id;
  IF v_actor IS DISTINCT FROM v_profile OR v_reason IS DISTINCT FROM p_reason THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='AI idempotency key reused with different payload';END IF;
  RETURN jsonb_build_object('status','already_recorded','request_id',p_request_id);
 END IF;
 RETURN jsonb_build_object('status','recorded','request_id',p_request_id);
END;
$function$;
REVOKE ALL ON FUNCTION public.record_ai_gateway_no_provider_attempt(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_ai_gateway_no_provider_attempt(uuid,text,text) TO service_role;
COMMENT ON FUNCTION public.complete_ai_gateway_usage_v2(uuid,bigint,bigint,numeric,bigint,text,text,text,boolean,bigint,bigint,text,jsonb) IS 'Stores observed provider tokens separately from conservative quota estimates; no prompts or credentials.';
COMMENT ON FUNCTION public.record_ai_gateway_no_provider_attempt(uuid,text,text) IS 'Records a tenant-scoped AI outcome when no provider was called.';

-- SOURCE: 20261020140000_customer_activation_invitations.sql
CREATE TABLE IF NOT EXISTS public.customer_activation_invitations (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  invited_email text NOT NULL CHECK (
    invited_email = pg_catalog.lower(pg_catalog.btrim(invited_email))
    AND pg_catalog.length(invited_email) BETWEEN 5 AND 254
    AND invited_email ~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
  ),
  token_hash text NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','accepted','revoked')),
  invited_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  accepted_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  expires_at timestamptz NOT NULL,
  accepted_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CHECK (NOT (accepted_at IS NOT NULL AND revoked_at IS NOT NULL)),
  CHECK ((status <> 'accepted') OR accepted_at IS NOT NULL),
  CHECK ((status <> 'revoked') OR revoked_at IS NOT NULL)
);
GRANT ALL ON TABLE public."customer_activation_invitations" TO service_role;
CREATE INDEX IF NOT EXISTS customer_activation_invitations_customer_created_idx
  ON public.customer_activation_invitations(organization_id, customer_id, created_at DESC);
CREATE INDEX IF NOT EXISTS customer_activation_invitations_expiry_idx
  ON public.customer_activation_invitations(expires_at) WHERE status='pending';
CREATE UNIQUE INDEX IF NOT EXISTS customer_activation_invitations_one_pending_customer_idx
  ON public.customer_activation_invitations(customer_id) WHERE status='pending';
ALTER TABLE public.customer_activation_invitations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_activation_invitations FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.customer_activation_invitations TO service_role;
CREATE OR REPLACE FUNCTION public.create_customer_activation_invitation(
  p_customer_id uuid,
  p_email text,
  p_expires_hours integer DEFAULT 72
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_org_id uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_email text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_email, '')));
  v_token text;
  v_invitation_id uuid;
  v_expires_at timestamptz;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL OR v_org_id IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='صلاحية إدارة العملاء مطلوبة لإنشاء دعوة تفعيل.';
  END IF;
  IF p_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='سجل العميل مطلوب.';
  END IF;
  IF v_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
     OR pg_catalog.length(v_email) > 254 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='البريد الإلكتروني للدعوة غير صالح.';
  END IF;
  IF p_expires_hours IS NULL OR p_expires_hours < 1 OR p_expires_hours > 168 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مدة الدعوة يجب أن تكون من ساعة إلى 168 ساعة.';
  END IF;

  SELECT c.* INTO v_customer
  FROM public.customers AS c
  WHERE c.id=p_customer_id AND c.organization_id=v_org_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='سجل العميل غير موجود ضمن المؤسسة الحالية.';
  END IF;
  IF v_customer.status <> 'approved' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يجب اعتماد العميل قبل إنشاء رابط تفعيل الحساب.';
  END IF;
  IF v_customer.profile_id IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='سجل العميل مرتبط بحساب بالفعل.';
  END IF;
  IF v_customer.email IS NOT NULL AND pg_catalog.lower(pg_catalog.btrim(v_customer.email)) <> v_email THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب أن يطابق البريد المدعو البريد المسجل في ملف العميل.';
  END IF;

  -- Supersede prior pending links; their raw tokens are never stored.
  UPDATE public.customer_activation_invitations
  SET status='revoked', revoked_at=pg_catalog.now(), updated_at=pg_catalog.now()
  WHERE customer_id=v_customer.id AND organization_id=v_org_id AND status='pending';

  v_token := pg_catalog.encode(public.gen_random_bytes(32), 'hex');
  v_expires_at := pg_catalog.now() + pg_catalog.make_interval(hours => p_expires_hours);
  INSERT INTO public.customer_activation_invitations(
    organization_id, customer_id, invited_email, token_hash,
    invited_by_profile_id, expires_at
  )
  VALUES(
    v_org_id, v_customer.id, v_email,
    pg_catalog.encode(public.digest(v_token, 'sha256'), 'hex'),
    v_profile_id, v_expires_at
  )
  RETURNING id INTO v_invitation_id;

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, new_value, created_at
  ) VALUES (
    v_org_id, v_profile_id, 'customer_activation_invitation.created',
    'customer_activation_invitation', v_invitation_id,
    pg_catalog.jsonb_build_object(
      'customer_id', v_customer.id, 'email', v_email, 'expires_at', v_expires_at
    ),
    pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'invitation_id', v_invitation_id,
    'customer_id', v_customer.id,
    'invited_email', v_email,
    'token', v_token,
    'expires_at', v_expires_at
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.list_customer_activation_invitations(p_customer_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_org_id uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_invitations jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL OR v_org_id IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='صلاحية إدارة العملاء مطلوبة لعرض سجل الدعوات.';
  END IF;
  SELECT c.* INTO v_customer
  FROM public.customers AS c
  WHERE c.id=p_customer_id AND c.organization_id=v_org_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='سجل العميل غير موجود ضمن المؤسسة الحالية.';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'invitation_id', i.id,
        'invited_email', i.invited_email,
        'status', CASE WHEN i.status='pending' AND i.expires_at<=pg_catalog.now()
                       THEN 'expired' ELSE i.status END,
        'expires_at', i.expires_at,
        'created_at', i.created_at
      ) ORDER BY i.created_at DESC
    ),
    '[]'::jsonb
  )
  INTO v_invitations
  FROM (
    SELECT * FROM public.customer_activation_invitations
    WHERE customer_id=v_customer.id AND organization_id=v_org_id
    ORDER BY created_at DESC
    LIMIT 20
  ) AS i;

  RETURN pg_catalog.jsonb_build_object(
    'customer_id', v_customer.id,
    'customer_email', v_customer.email,
    'customer_status', v_customer.status,
    'is_linked', v_customer.profile_id IS NOT NULL,
    'invitations', v_invitations
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.revoke_customer_activation_invitation(p_invitation_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_org_id uuid := public.current_organization_id();
  v_invitation public.customer_activation_invitations%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL OR v_org_id IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='صلاحية إدارة العملاء مطلوبة لإلغاء الدعوة.';
  END IF;
  SELECT i.* INTO v_invitation
  FROM public.customer_activation_invitations AS i
  WHERE i.id=p_invitation_id AND i.organization_id=v_org_id
  FOR UPDATE;
  IF NOT FOUND OR v_invitation.status <> 'pending' OR v_invitation.expires_at <= pg_catalog.now() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الدعوة غير معلقة أو منتهية أو لا تتبع المؤسسة الحالية.';
  END IF;

  UPDATE public.customer_activation_invitations
  SET status='revoked', revoked_at=pg_catalog.now(), updated_at=pg_catalog.now()
  WHERE id=v_invitation.id AND organization_id=v_org_id AND status='pending';

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
  ) VALUES (
    v_org_id, v_profile_id, 'customer_activation_invitation.revoked',
    'customer_activation_invitation', v_invitation.id,
    pg_catalog.jsonb_build_object('status','pending'),
    pg_catalog.jsonb_build_object('status','revoked','customer_id',v_invitation.customer_id),
    pg_catalog.now()
  );
  RETURN true;
END;
$function$;
CREATE OR REPLACE FUNCTION public.accept_customer_activation_invitation(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_auth_email text;
  v_profile public.profiles%ROWTYPE;
  v_org_id uuid;
  v_invitation public.customer_activation_invitations%ROWTYPE;
  v_customer public.customers%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='سجّل الدخول إلى الحساب الذي استلم الدعوة أولاً.';
  END IF;
  IF coalesce(p_token,'') !~ '^[0-9a-fA-F]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='رابط تفعيل الحساب غير صالح.';
  END IF;
  -- Derive email and confirmation from auth.users, never from the JWT email/confirmation claims.
  SELECT pg_catalog.lower(pg_catalog.btrim(coalesce(u.email,'')))
    INTO v_auth_email
  FROM auth.users AS u
  WHERE u.id=auth.uid()
    AND u.email_confirmed_at IS NOT NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='أكّد البريد الإلكتروني قبل قبول دعوة التفعيل.';
  END IF;
  IF v_auth_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='لم يثبت الخادم بريدًا إلكترونيًا صالحًا للجلسة.';
  END IF;

  -- Lock the identity row to serialize attempts to link one profile to multiple customer records.
  SELECT p.* INTO v_profile
  FROM public.profiles AS p
  WHERE p.id=v_profile_id AND p.auth_user_id=auth.uid() AND p.is_active
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='ملف المستخدم غير نشط أو غير مرتبط بجلسة الدخول.';
  END IF;
  IF pg_catalog.lower(pg_catalog.btrim(coalesce(v_profile.email,''))) <> v_auth_email THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='بريد الجلسة لا يطابق البريد المثبت في ملف المستخدم.';
  END IF;
  v_org_id := v_profile.organization_id;

  SELECT i.* INTO v_invitation
  FROM public.customer_activation_invitations AS i
  WHERE i.token_hash=pg_catalog.encode(public.digest(pg_catalog.lower(pg_catalog.btrim(p_token)), 'sha256'), 'hex')
  FOR UPDATE;
  IF NOT FOUND OR v_invitation.status <> 'pending' OR v_invitation.expires_at <= pg_catalog.now() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='رابط التفعيل غير موجود أو منتهي أو مستخدم أو ملغى.';
  END IF;
  IF v_auth_email <> v_invitation.invited_email THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='سجّل الدخول بالبريد الإلكتروني المسجل في الدعوة.';
  END IF;
  IF v_org_id IS DISTINCT FROM v_invitation.organization_id
     OR v_org_id IS DISTINCT FROM public.current_organization_id() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الدعوة لا تخص مؤسسة حساب الدخول الحالي.';
  END IF;
  IF NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id=v_profile_id AND r.role='customer'
     )
     OR public.is_staff()
     OR EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id=v_profile_id
         AND r.role IN ('admin','manager','staff','accountant')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='دعوة تفعيل العميل لا تمنح حسابات فريق التشغيل صلاحيات عميل.';
  END IF;

  SELECT c.* INTO v_customer
  FROM public.customers AS c
  WHERE c.id=v_invitation.customer_id AND c.organization_id=v_invitation.organization_id
  FOR UPDATE;
  IF NOT FOUND OR v_customer.status <> 'approved' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='سجل العميل غير موجود أو لم يعد معتمدًا.';
  END IF;
  IF v_customer.profile_id IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='سجل العميل مرتبط بحساب آخر بالفعل.';
  END IF;
  IF v_customer.email IS NOT NULL
     AND pg_catalog.lower(pg_catalog.btrim(v_customer.email)) <> v_auth_email THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='بريد الدعوة لا يطابق البريد الحالي في ملف العميل.';
  END IF;
  IF EXISTS (
       SELECT 1 FROM public.customers AS c
       WHERE c.profile_id=v_profile_id
     ) OR EXISTS (
       SELECT 1 FROM public.customer_company_memberships AS m
       WHERE m.profile_id=v_profile_id AND m.status='active'
     ) THEN
    RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='هذا الحساب مرتبط بسجل عميل أو بشركة بالفعل؛ لا يمكن ربطه مرة أخرى.';
  END IF;

  UPDATE public.customers
  SET profile_id=v_profile_id,
      email=coalesce(email, v_auth_email),
      updated_at=pg_catalog.now()
  WHERE id=v_customer.id
    AND organization_id=v_invitation.organization_id
    AND profile_id IS NULL
    AND status='approved'
  RETURNING * INTO v_customer;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='تغير ارتباط سجل العميل أثناء التفعيل؛ أعد تحميل الصفحة.';
  END IF;

  UPDATE public.customer_activation_invitations
  SET status='accepted', accepted_by_profile_id=v_profile_id,
      accepted_at=pg_catalog.now(), updated_at=pg_catalog.now()
  WHERE id=v_invitation.id AND status='pending';

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
  ) VALUES (
    v_invitation.organization_id, v_profile_id, 'customer_activation_invitation.accepted',
    'customer_activation_invitation', v_invitation.id,
    pg_catalog.jsonb_build_object('status','pending','customer_id',v_customer.id),
    pg_catalog.jsonb_build_object('status','accepted','customer_id',v_customer.id,'profile_id',v_profile_id,'email',v_auth_email),
    pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'invitation_id', v_invitation.id,
    'customer_id', v_customer.id,
    'business_name', v_customer.business_name,
    'email', v_auth_email,
    'status', 'active'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_activation_invitation(uuid,text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_activation_invitation(uuid,text,integer) TO authenticated;
REVOKE ALL ON FUNCTION public.list_customer_activation_invitations(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_customer_activation_invitations(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.revoke_customer_activation_invitation(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.revoke_customer_activation_invitation(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.accept_customer_activation_invitation(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.accept_customer_activation_invitation(text) TO authenticated;

-- SOURCE: 20261020150000_onyx_snapshot_source_evidence.sql
CREATE OR REPLACE FUNCTION public.get_onyx_snapshot_source_evidence(p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_org_name text;
  v_snapshot public.onyx_snapshots%ROWTYPE;
  v_job public.import_jobs%ROWTYPE;
  v_job_found boolean := false;
  v_source_row_count bigint := 0;
  v_external_id_rows bigint := 0;
  v_external_fields jsonb := '[]'::jsonb;
  v_external_id_examples jsonb := '[]'::jsonb;
  v_job_error jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization required to read Onyx source evidence';
  END IF;

  SELECT o.name INTO v_org_name
  FROM public.organizations o
  WHERE o.id=v_org AND o.is_active;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active organization identity is unavailable';
  END IF;

  SELECT s.* INTO v_snapshot
  FROM public.onyx_snapshots s
  WHERE s.id=p_snapshot_id AND s.organization_id=v_org AND s.status='ready';

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='ready Onyx snapshot is unavailable in the current organization';
  END IF;

  IF v_snapshot.source_import_job_id IS NOT NULL THEN
    SELECT j.* INTO v_job
    FROM public.import_jobs j
    WHERE j.id=v_snapshot.source_import_job_id AND j.organization_id=v_org;
    v_job_found := FOUND;
  END IF;

  SELECT
    count(*)::bigint,
    count(*) FILTER (WHERE
      NULLIF(pg_catalog.btrim(coalesce(r.data->>'external_id','')),'') IS NOT NULL OR
      NULLIF(pg_catalog.btrim(coalesce(r.data->>'externalId','')),'') IS NOT NULL OR
      NULLIF(pg_catalog.btrim(coalesce(r.data->>'source_id','')),'') IS NOT NULL OR
      NULLIF(pg_catalog.btrim(coalesce(r.data->>'sourceId','')),'') IS NOT NULL OR
      NULLIF(pg_catalog.btrim(coalesce(r.data->>'onyx_id','')),'') IS NOT NULL OR
      NULLIF(pg_catalog.btrim(coalesce(r.data->>'onyx_code','')),'') IS NOT NULL OR
      NULLIF(pg_catalog.btrim(coalesce(r.data->>'external_code','')),'') IS NOT NULL
    )::bigint
  INTO v_source_row_count, v_external_id_rows
  FROM public.onyx_snapshot_rows r
  WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org;

  SELECT coalesce(pg_catalog.jsonb_agg(candidate.key ORDER BY candidate.key),'[]'::jsonb)
  INTO v_external_fields
  FROM (VALUES
    ('external_id'),('externalId'),('source_id'),('sourceId'),
    ('onyx_id'),('onyx_code'),('external_code')
  ) AS candidate(key)
  WHERE EXISTS (
    SELECT 1 FROM public.onyx_snapshot_rows r
    WHERE r.snapshot_id=v_snapshot.id
      AND r.organization_id=v_org
      AND r.data ? candidate.key
      AND NULLIF(pg_catalog.btrim(coalesce(r.data->>candidate.key,'')),'') IS NOT NULL
  );

  SELECT coalesce(pg_catalog.jsonb_agg(example_row.payload ORDER BY example_row.row_number),'[]'::jsonb)
  INTO v_external_id_examples
  FROM (
    SELECT r.row_number,
      pg_catalog.jsonb_build_object(
        'row_number',r.row_number,
        'canonical_key',pg_catalog.left(r.canonical_key,256),
        'canonical_key_truncated',pg_catalog.char_length(r.canonical_key)>256,
        'external_ids',(
          SELECT coalesce(pg_catalog.jsonb_object_agg(candidate.key,pg_catalog.left(pg_catalog.btrim(r.data->>candidate.key),256) ORDER BY candidate.key),'{}'::jsonb)
          FROM (VALUES
            ('external_id'),('externalId'),('source_id'),('sourceId'),
            ('onyx_id'),('onyx_code'),('external_code')
          ) AS candidate(key)
          WHERE r.data ? candidate.key
            AND NULLIF(pg_catalog.btrim(coalesce(r.data->>candidate.key,'')),'') IS NOT NULL
        ),
        'value_truncated',EXISTS (
          SELECT 1
          FROM (VALUES
            ('external_id'),('externalId'),('source_id'),('sourceId'),
            ('onyx_id'),('onyx_code'),('external_code')
          ) AS candidate(key)
          WHERE r.data ? candidate.key
            AND NULLIF(pg_catalog.btrim(coalesce(r.data->>candidate.key,'')),'') IS NOT NULL
            AND pg_catalog.char_length(pg_catalog.btrim(r.data->>candidate.key))>256
        )
      ) AS payload
    FROM public.onyx_snapshot_rows r
    WHERE r.snapshot_id=v_snapshot.id
      AND r.organization_id=v_org
      AND (
        NULLIF(pg_catalog.btrim(coalesce(r.data->>'external_id','')),'') IS NOT NULL OR
        NULLIF(pg_catalog.btrim(coalesce(r.data->>'externalId','')),'') IS NOT NULL OR
        NULLIF(pg_catalog.btrim(coalesce(r.data->>'source_id','')),'') IS NOT NULL OR
        NULLIF(pg_catalog.btrim(coalesce(r.data->>'sourceId','')),'') IS NOT NULL OR
        NULLIF(pg_catalog.btrim(coalesce(r.data->>'onyx_id','')),'') IS NOT NULL OR
        NULLIF(pg_catalog.btrim(coalesce(r.data->>'onyx_code','')),'') IS NOT NULL OR
        NULLIF(pg_catalog.btrim(coalesce(r.data->>'external_code','')),'') IS NOT NULL
      )
    ORDER BY r.row_number
    LIMIT 20
  ) AS example_row;

  IF v_job_found THEN
    v_job_error := to_jsonb(v_job.error_summary);
  ELSE
    v_job_error := NULL;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'organization', pg_catalog.jsonb_build_object('id',v_org,'name',v_org_name),
    'snapshot', pg_catalog.jsonb_build_object(
      'id',v_snapshot.id,
      'source_import_job_id',v_snapshot.source_import_job_id,
      'source_file_name',v_snapshot.source_file_name,
      'source_file_hash',v_snapshot.source_file_hash,
      'report_type',v_snapshot.report_type,
      'period_key',v_snapshot.period_key,
      'snapshot_version',v_snapshot.snapshot_version,
      'created_at',v_snapshot.created_at,
      'row_count',v_snapshot.row_count
    ),
    'import_job', CASE WHEN v_job_found THEN pg_catalog.jsonb_build_object(
      'id',v_job.id,
      'source_system',v_job.source_system,
      'job_type',v_job.job_type,
      'status',v_job.status,
      'file_name',v_job.file_name,
      'file_hash',v_job.file_hash,
      'period_key',v_job.period_key,
      'created_at',v_job.created_at,
      -- import_jobs has no updated_at column; do not infer a synchronization timestamp.
      'updated_at',NULL,
      'error_code',CASE WHEN pg_catalog.jsonb_typeof(v_job_error)='object' THEN v_job_error->>'code' ELSE NULL END,
      'file_hash_matches_snapshot',v_job.file_hash IS NOT DISTINCT FROM v_snapshot.source_file_hash
    ) ELSE NULL END,
    'source_identity',pg_catalog.jsonb_build_object(
      'provenance_status',CASE
        WHEN v_snapshot.source_import_job_id IS NULL THEN 'snapshot_without_import_job'
        WHEN NOT v_job_found THEN 'linked_import_job_unavailable'
        WHEN v_job.file_hash IS DISTINCT FROM v_snapshot.source_file_hash THEN 'linked_hash_mismatch'
        ELSE 'linked_import_job_hash_match'
      END,
      'source_system',CASE WHEN v_job_found THEN v_job.source_system ELSE NULL END,
      -- The import-job UUID is provenance, not an external source-record identifier.
      'source_record_id',NULL,
      'source_row_count',v_source_row_count,
      'external_id_fields_found',v_external_fields,
      'external_id_examples',v_external_id_examples,
      'external_id_examples_truncated',v_external_id_rows>20,
      'rows_with_external_id',v_external_id_rows
    ),
    'live_sync_evidence',pg_catalog.jsonb_build_object(
      'status','not_proven',
      'live_connection_proven',false,
      'message','Snapshot/import provenance alone is not evidence of a live Onyx API connection or completed synchronization.'
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_onyx_snapshot_source_evidence(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_onyx_snapshot_source_evidence(uuid) TO authenticated;
NOTIFY pgrst, 'reload schema';
