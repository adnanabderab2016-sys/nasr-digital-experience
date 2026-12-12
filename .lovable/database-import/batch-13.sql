-- SOURCE: 20261116114000_owner_approved_opening_inventory_baseline.sql
INSERT INTO public.authorization_capabilities (
  capability_key,domain,resource,action,sensitivity,scope_kind,approval_mode,
  separation_of_duties,state_requirements,legacy_operation_id
) VALUES (
  'inventory.opening_balance.approve','inventory','opening_inventory_baseline','approve',
  'inventory','organization','none',false,
  '{"requires_exact_opening_source":true,"expected_products":114,"expected_opening_quantity":3235,"pending_physical_count":true,"snapshot_only":true}',
  NULL
)
ON CONFLICT (capability_key) DO UPDATE SET
  domain=EXCLUDED.domain,resource=EXCLUDED.resource,action=EXCLUDED.action,
  sensitivity=EXCLUDED.sensitivity,scope_kind=EXCLUDED.scope_kind,
  approval_mode=EXCLUDED.approval_mode,separation_of_duties=EXCLUDED.separation_of_duties,
  state_requirements=EXCLUDED.state_requirements,legacy_operation_id=EXCLUDED.legacy_operation_id,
  is_active=true,updated_at=statement_timestamp();
INSERT INTO public.authorization_role_capabilities(role,capability_key,grant_source)
VALUES ('admin','inventory.opening_balance.approve','owner-approved-opening-baseline')
ON CONFLICT(role,capability_key) DO NOTHING;
CREATE TABLE public.inventory_opening_balance_approvals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  source_batch_id uuid NOT NULL,
  source_marker text NOT NULL CHECK (source_marker='OWNER_AUTHORIZED_OPENING_ESTIMATE_PENDING_PHYSICAL_COUNT'),
  status text NOT NULL CHECK (status='approved_pending_physical_count'),
  product_count integer NOT NULL CHECK (product_count=114),
  total_opening_quantity numeric(15,3) NOT NULL CHECK (total_opening_quantity=3235),
  approved_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  approved_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  CONSTRAINT inventory_opening_balance_approval_once
    UNIQUE (organization_id,warehouse_id,source_batch_id)
);
GRANT ALL ON TABLE public."inventory_opening_balance_approvals" TO service_role;
CREATE INDEX inventory_opening_balance_approvals_org_created_idx
  ON public.inventory_opening_balance_approvals(organization_id,approved_at DESC);
CREATE TABLE public.inventory_opening_balance_approval_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  approval_id uuid NOT NULL REFERENCES public.inventory_opening_balance_approvals(id) ON DELETE RESTRICT,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  opening_movement_id uuid NOT NULL REFERENCES public.inventory_movements(id) ON DELETE RESTRICT,
  item_code_snapshot text NOT NULL,
  product_name_snapshot text NOT NULL,
  unit_snapshot text,
  opening_quantity numeric(15,3) NOT NULL CHECK (opening_quantity>=0),
  quantity_on_hand_at_approval numeric(15,3) NOT NULL CHECK (quantity_on_hand_at_approval>=0),
  quantity_reserved_at_approval numeric(15,3) NOT NULL CHECK (quantity_reserved_at_approval>=0),
  quantity_available_at_approval numeric(15,3) NOT NULL CHECK (quantity_available_at_approval>=0),
  opening_movement_created_at timestamptz NOT NULL,
  opening_movement_reason text NOT NULL,
  CONSTRAINT inventory_opening_balance_line_available_check CHECK (
    quantity_available_at_approval=quantity_on_hand_at_approval-quantity_reserved_at_approval
  ),
  CONSTRAINT inventory_opening_balance_line_product_once UNIQUE (approval_id,product_id),
  CONSTRAINT inventory_opening_balance_line_movement_once UNIQUE (opening_movement_id)
);
GRANT ALL ON TABLE public."inventory_opening_balance_approval_lines" TO service_role;
CREATE INDEX inventory_opening_balance_lines_approval_idx
  ON public.inventory_opening_balance_approval_lines(approval_id,item_code_snapshot);
ALTER TABLE public.inventory_opening_balance_approvals ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_opening_balance_approval_lines ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_opening_balance_approvals FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.inventory_opening_balance_approval_lines FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.inventory_opening_balance_approvals TO authenticated;
GRANT SELECT ON TABLE public.inventory_opening_balance_approval_lines TO authenticated;
GRANT ALL ON TABLE public.inventory_opening_balance_approvals TO service_role;
GRANT ALL ON TABLE public.inventory_opening_balance_approval_lines TO service_role;
CREATE POLICY inventory_opening_balance_approvals_capability_read
  ON public.inventory_opening_balance_approvals FOR SELECT TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND public.current_actor_has_capability('inventory.opening_balance.approve')
  );
CREATE POLICY inventory_opening_balance_lines_capability_read
  ON public.inventory_opening_balance_approval_lines FOR SELECT TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND public.current_actor_has_capability('inventory.opening_balance.approve')
  );
CREATE OR REPLACE FUNCTION public.reject_opening_inventory_snapshot_mutation()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',
    MESSAGE='approved opening inventory snapshots are append-only';
END;
$function$;
REVOKE ALL ON FUNCTION public.reject_opening_inventory_snapshot_mutation() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER inventory_opening_balance_approvals_append_only
  BEFORE UPDATE OR DELETE ON public.inventory_opening_balance_approvals
  FOR EACH ROW EXECUTE FUNCTION public.reject_opening_inventory_snapshot_mutation();
CREATE TRIGGER inventory_opening_balance_lines_append_only
  BEFORE UPDATE OR DELETE ON public.inventory_opening_balance_approval_lines
  FOR EACH ROW EXECUTE FUNCTION public.reject_opening_inventory_snapshot_mutation();
CREATE OR REPLACE FUNCTION public.get_opening_inventory_baseline_preview(p_warehouse_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_active_count integer:=0;
  v_source_count integer:=0;
  v_distinct_source_products integer:=0;
  v_total numeric(15,3):=0;
  v_duplicate_count integer:=0;
  v_missing_source_count integer:=0;
  v_balance_count integer:=0;
  v_missing_balance_count integer:=0;
  v_invalid_quantity_count integer:=0;
  v_ready boolean:=false;
  v_items jsonb:='[]'::jsonb;
  v_existing public.inventory_opening_balance_approvals%ROWTYPE;
  v_marker constant text:='OWNER_AUTHORIZED_OPENING_ESTIMATE_PENDING_PHYSICAL_COUNT';
  v_batch constant uuid:='98dbfb5e-cc46-457e-b532-7efde84a914a';
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.opening_balance.approve') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='inventory.opening_balance.approve capability is required';
  END IF;
  IF p_warehouse_id IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.warehouses w
     WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active=true
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse is unavailable in the active organization';
  END IF;

  SELECT a.* INTO v_existing
    FROM public.inventory_opening_balance_approvals a
   WHERE a.organization_id=v_org AND a.warehouse_id=p_warehouse_id AND a.source_batch_id=v_batch;

  WITH active_products AS (
    SELECT p.id,p.item_code,p.name,p.unit
      FROM public.products p
     WHERE p.organization_id=v_org AND p.status='active'
  ),
  opening_sources AS (
    SELECT im.id,im.product_id,im.warehouse_id,im.quantity,im.created_at,im.reason,
           pg_catalog.count(*) OVER(PARTITION BY im.product_id) AS source_count
      FROM public.inventory_movements im
      JOIN active_products p ON p.id=im.product_id
     WHERE im.warehouse_id=p_warehouse_id
       AND im.movement_type='opening_balance'
       AND pg_catalog.strpos(coalesce(im.reason,''),v_marker)>0
  )
  SELECT
    (SELECT pg_catalog.count(*)::integer FROM active_products),
    (SELECT pg_catalog.count(*)::integer FROM opening_sources),
    (SELECT pg_catalog.count(DISTINCT product_id)::integer FROM opening_sources),
    (SELECT coalesce(pg_catalog.sum(quantity),0)::numeric(15,3) FROM opening_sources),
    (SELECT pg_catalog.count(*)::integer FROM opening_sources WHERE source_count<>1),
    (SELECT pg_catalog.count(*)::integer FROM active_products p
      WHERE NOT EXISTS(SELECT 1 FROM opening_sources s WHERE s.product_id=p.id)),
    (SELECT pg_catalog.count(*)::integer FROM active_products p
      JOIN opening_sources s ON s.product_id=p.id
      JOIN public.inventory_balances ib ON ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id),
    (SELECT pg_catalog.count(*)::integer FROM active_products p
      WHERE EXISTS(SELECT 1 FROM opening_sources s WHERE s.product_id=p.id)
        AND NOT EXISTS(SELECT 1 FROM public.inventory_balances ib WHERE ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id)),
    (SELECT pg_catalog.count(*)::integer FROM opening_sources s
      LEFT JOIN public.inventory_balances ib ON ib.product_id=s.product_id AND ib.warehouse_id=p_warehouse_id
     WHERE s.quantity<0 OR (ib.id IS NOT NULL AND
       (ib.quantity_on_hand<0 OR ib.quantity_reserved<0 OR ib.quantity_available<0)))
  INTO v_active_count,v_source_count,v_distinct_source_products,v_total,
       v_duplicate_count,v_missing_source_count,v_balance_count,v_missing_balance_count,
       v_invalid_quantity_count;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'product_id',p.id,'item_code',p.item_code,'product_name',p.name,'unit',p.unit,
        'opening_movement_id',s.id,'opening_quantity',s.quantity,
        'source_movement_count',coalesce(s.source_count,0),
        'quantity_on_hand',ib.quantity_on_hand,
        'quantity_reserved',ib.quantity_reserved,
        'quantity_available',ib.quantity_available,
        'movement_created_at',s.created_at,
        'source_marker_present',s.id IS NOT NULL
      ) ORDER BY p.item_code,p.id
    ),'[]'::jsonb
  ) INTO v_items
  FROM public.products p
  LEFT JOIN LATERAL (
    SELECT im.id,im.quantity,im.created_at,
           pg_catalog.count(*) OVER(PARTITION BY im.product_id) AS source_count
      FROM public.inventory_movements im
     WHERE im.product_id=p.id AND im.warehouse_id=p_warehouse_id
       AND im.movement_type='opening_balance'
       AND pg_catalog.strpos(coalesce(im.reason,''),v_marker)>0
     ORDER BY im.created_at,im.id
     LIMIT 1
  ) s ON true
  LEFT JOIN public.inventory_balances ib
    ON ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id
  WHERE p.organization_id=v_org AND p.status='active';

  v_ready := v_active_count=114 AND v_source_count=114
    AND v_distinct_source_products=114 AND v_total=3235
    AND v_duplicate_count=0 AND v_missing_source_count=0
    AND v_balance_count=114 AND v_missing_balance_count=0
    AND v_invalid_quantity_count=0 AND v_existing.id IS NULL;

  RETURN pg_catalog.jsonb_build_object(
    'organization_id',v_org,'warehouse_id',p_warehouse_id,
    'source_batch_id',v_batch,'source_marker',v_marker,
    'active_product_count',v_active_count,'opening_movement_count',v_source_count,
    'distinct_opening_products',v_distinct_source_products,
    'opening_total_quantity',v_total,'matching_balance_count',v_balance_count,
    'missing_opening_product_count',v_missing_source_count,
    'duplicate_opening_product_count',v_duplicate_count,
    'missing_balance_count',v_missing_balance_count,
    'invalid_quantity_count',v_invalid_quantity_count,
    'ready_to_approve',v_ready,
    'approval_id',v_existing.id,'approved_at',v_existing.approved_at,
    'approved_by',v_existing.approved_by,'approval_status',v_existing.status,
    'items',v_items
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_opening_inventory_baseline_preview(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_opening_inventory_baseline_preview(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.approve_opening_inventory_baseline(p_warehouse_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_existing public.inventory_opening_balance_approvals%ROWTYPE;
  v_preview jsonb;
  v_snapshot_id uuid;
  v_inserted integer:=0;
  v_total numeric(15,3):=0;
  v_lock_id uuid;
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_marker constant text:='OWNER_AUTHORIZED_OPENING_ESTIMATE_PENDING_PHYSICAL_COUNT';
  v_batch constant uuid:='98dbfb5e-cc46-457e-b532-7efde84a914a';
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.opening_balance.approve') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='inventory.opening_balance.approve capability is required';
  END IF;
  IF p_warehouse_id IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.warehouses w
     WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active=true
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse is unavailable in the active organization';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':opening-baseline:' || p_warehouse_id::text || ':' || v_batch::text,0)
  );
  SELECT a.* INTO v_existing
    FROM public.inventory_opening_balance_approvals a
   WHERE a.organization_id=v_org AND a.warehouse_id=p_warehouse_id AND a.source_batch_id=v_batch
   FOR UPDATE;
  IF FOUND THEN
    SELECT coalesce(pg_catalog.sum(l.opening_quantity),0)::numeric(15,3)
      INTO v_total
      FROM public.inventory_opening_balance_approval_lines l WHERE l.approval_id=v_existing.id;
    RETURN pg_catalog.jsonb_build_object(
      'approval_id',v_existing.id,'status',v_existing.status,'approved_at',v_existing.approved_at,
      'approved_by',v_existing.approved_by,'product_count',v_existing.product_count,
      'total_opening_quantity',v_total,'idempotent_replay',true
    );
  END IF;

  -- Lock every existing stock balance and its source opening movement in stable
  -- product order so stock commands cannot move quantities during snapshot capture.
  FOR v_lock_id IN
    SELECT ib.id
      FROM public.inventory_balances ib
      JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
      JOIN public.inventory_movements im ON im.product_id=p.id AND im.warehouse_id=p_warehouse_id
        AND im.movement_type='opening_balance'
        AND pg_catalog.strpos(coalesce(im.reason,''),v_marker)>0
     WHERE ib.warehouse_id=p_warehouse_id
     ORDER BY p.id,im.created_at,im.id
     FOR UPDATE OF ib,im,p
  LOOP
    NULL;
  END LOOP;

  v_preview:=public.get_opening_inventory_baseline_preview(p_warehouse_id);
  IF coalesce((v_preview->>'ready_to_approve')::boolean,false)=false THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='opening inventory baseline does not match the exact owner-authorized source set; review preview metrics before approval';
  END IF;

  INSERT INTO public.inventory_opening_balance_approvals(
    organization_id,warehouse_id,source_batch_id,source_marker,status,
    product_count,total_opening_quantity,approved_by,approved_at
  ) VALUES (
    v_org,p_warehouse_id,v_batch,v_marker,
    'approved_pending_physical_count',114,3235,v_actor,v_now
  ) RETURNING id INTO v_snapshot_id;

  INSERT INTO public.inventory_opening_balance_approval_lines(
    approval_id,organization_id,product_id,warehouse_id,opening_movement_id,
    item_code_snapshot,product_name_snapshot,unit_snapshot,opening_quantity,
    quantity_on_hand_at_approval,quantity_reserved_at_approval,quantity_available_at_approval,
    opening_movement_created_at,opening_movement_reason
  )
  SELECT
    v_snapshot_id,v_org,p.id,p_warehouse_id,im.id,
    p.item_code,p.name,p.unit,im.quantity,
    ib.quantity_on_hand,ib.quantity_reserved,ib.quantity_available,
    im.created_at,im.reason
  FROM public.products p
  JOIN public.inventory_movements im
    ON im.product_id=p.id AND im.warehouse_id=p_warehouse_id
   AND im.movement_type='opening_balance'
   AND pg_catalog.strpos(coalesce(im.reason,''),v_marker)>0
  JOIN public.inventory_balances ib
    ON ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id
  WHERE p.organization_id=v_org AND p.status='active'
  ORDER BY p.item_code,p.id;

  GET DIAGNOSTICS v_inserted=ROW_COUNT;
  SELECT coalesce(pg_catalog.sum(l.opening_quantity),0)::numeric(15,3)
    INTO v_total
    FROM public.inventory_opening_balance_approval_lines l
   WHERE l.approval_id=v_snapshot_id;
  IF v_inserted<>114 OR v_total<>3235 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='opening baseline snapshot row count or aggregate changed during approval';
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES (
    v_org,v_actor,'inventory.opening_balance.approved','inventory_opening_balance_approval',
    v_snapshot_id,NULL,
    pg_catalog.jsonb_build_object(
      'status','approved_pending_physical_count',
      'source_marker',v_marker,'source_batch_id',v_batch,
      'warehouse_id',p_warehouse_id,'product_count',v_inserted,
      'total_opening_quantity',v_total,
      'inventory_balances_changed',false,'inventory_movements_created',0,
      'note','Owner-approved operational baseline; physical stocktake remains pending.'
    ),v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'approval_id',v_snapshot_id,'status','approved_pending_physical_count',
    'approved_at',v_now,'approved_by',v_actor,
    'product_count',v_inserted,'total_opening_quantity',v_total,
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.approve_opening_inventory_baseline(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.approve_opening_inventory_baseline(uuid) TO authenticated;
COMMENT ON TABLE public.inventory_opening_balance_approvals IS
  'Immutable owner-approved opening stock baseline snapshot. Approval preserves existing quantities and is explicitly pending physical stocktake.';
COMMENT ON TABLE public.inventory_opening_balance_approval_lines IS
  'Per-product opening movement and live balance snapshot captured at owner approval time; no stock movement is created by approval.';
COMMENT ON FUNCTION public.approve_opening_inventory_baseline(uuid) IS
  'One-time, idempotent, admin-capability-gated approval of the exact 114-product/3,235-selling-unit owner-authorized source batch. Captures per-item snapshot and audit only; never changes stock or creates movements.';

-- SOURCE: 20261116115000_product_gallery_order_and_primary_promotion.sql
CREATE OR REPLACE FUNCTION public.reorder_staff_product_gallery_images(
  p_product_id uuid,
  p_image_urls text[]
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_organization uuid;
  v_old_order text[];
  v_new_order text[];
  v_current_count integer;
  v_requested_count integer;
BEGIN
  SELECT p.id,p.organization_id
    INTO v_actor,v_organization
    FROM public.profiles p
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active=true
     AND EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=p.id AND r.role IN ('admin','manager','staff')
     )
   ORDER BY p.created_at,p.id
   LIMIT 1;

  IF v_actor IS NULL OR v_organization IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-tenant catalog staff permission required';
  END IF;
  IF p_product_id IS NULL OR p_image_urls IS NULL
     OR cardinality(p_image_urls)>8
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(p_image_urls) u(url) WHERE url IS NULL OR pg_catalog.length(url)>2048)
     OR (SELECT pg_catalog.count(*) FROM pg_catalog.unnest(p_image_urls)) <>
        (SELECT pg_catalog.count(DISTINCT url) FROM pg_catalog.unnest(p_image_urls) u(url)) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='gallery order must contain at most eight unique valid image URLs';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_catalog.unnest(p_image_urls) u(url)
     WHERE url !~ '^https://'
        OR pg_catalog.strpos(url,
          '/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/')=0
        OR url !~ ('^https://[^/]+/storage/v1/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.]webp$')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='gallery order contains an image outside this product organization storage scope';
  END IF;

  PERFORM 1 FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_organization
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='product is unavailable in the active organization';
  END IF;

  SELECT coalesce(pg_catalog.array_agg(pm.url ORDER BY pm.sort_order,pm.id),'{}'::text[]),
         pg_catalog.count(*)::integer
    INTO v_old_order,v_current_count
    FROM public.product_media pm
   WHERE pm.product_id=p_product_id AND pm.is_primary=false;

  v_requested_count:=cardinality(p_image_urls);
  IF v_requested_count<>v_current_count
     OR EXISTS (
       SELECT 1 FROM public.product_media pm
        WHERE pm.product_id=p_product_id AND pm.is_primary=false
          AND NOT (pm.url=ANY(p_image_urls))
     )
     OR EXISTS (
       SELECT 1 FROM pg_catalog.unnest(p_image_urls) u(url)
        WHERE NOT EXISTS (
          SELECT 1 FROM public.product_media pm
           WHERE pm.product_id=p_product_id AND pm.is_primary=false AND pm.url=u.url
        )
     ) THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='gallery contents changed; refresh the product before reordering';
  END IF;

  IF v_old_order IS NOT DISTINCT FROM p_image_urls THEN
    RETURN pg_catalog.jsonb_build_object(
      'id',p_product_id,'changed',false,'image_gallery_urls',pg_catalog.to_jsonb(v_old_order)
    );
  END IF;

  -- Move current positions out of the target range first to avoid unique
  -- (product_id, sort_order) index collisions during the permutation.
  UPDATE public.product_media pm
     SET sort_order = -(pm.sort_order+1)
   WHERE pm.product_id=p_product_id AND pm.is_primary=false;

  UPDATE public.product_media pm
     SET sort_order=(desired.ordinality-1)::integer
    FROM pg_catalog.unnest(p_image_urls) WITH ORDINALITY AS desired(url,ordinality)
   WHERE pm.product_id=p_product_id AND pm.is_primary=false AND pm.url=desired.url;

  SELECT coalesce(pg_catalog.array_agg(pm.url ORDER BY pm.sort_order,pm.id),'{}'::text[])
    INTO v_new_order
    FROM public.product_media pm
   WHERE pm.product_id=p_product_id AND pm.is_primary=false;

  UPDATE public.products p
     SET updated_at=pg_catalog.now()
   WHERE p.id=p_product_id AND p.organization_id=v_organization;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    v_organization,v_actor,'catalog.product_gallery_reordered','product',p_product_id,
    pg_catalog.jsonb_build_object('image_gallery_urls',pg_catalog.to_jsonb(v_old_order)),
    pg_catalog.jsonb_build_object('image_gallery_urls',pg_catalog.to_jsonb(v_new_order))
  );

  RETURN pg_catalog.jsonb_build_object(
    'id',p_product_id,'changed',true,'image_gallery_urls',pg_catalog.to_jsonb(v_new_order)
  );
END
$function$;
REVOKE ALL ON FUNCTION public.reorder_staff_product_gallery_images(uuid,text[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.reorder_staff_product_gallery_images(uuid,text[]) TO authenticated;
CREATE OR REPLACE FUNCTION public.set_staff_product_primary_from_gallery(
  p_product_id uuid,
  p_image_url text,
  p_expected_image_url text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_organization uuid;
  v_current_image_url text;
  v_gallery_media_id uuid;
  v_old_gallery_order text[];
  v_new_gallery_order text[];
  v_next_sort_order integer;
BEGIN
  SELECT p.id,p.organization_id
    INTO v_actor,v_organization
    FROM public.profiles p
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active=true
     AND EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=p.id AND r.role IN ('admin','manager','staff')
     )
   ORDER BY p.created_at,p.id
   LIMIT 1;

  IF v_actor IS NULL OR v_organization IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-tenant catalog staff permission required';
  END IF;
  IF p_product_id IS NULL OR p_image_url IS NULL OR pg_catalog.length(p_image_url)>2048
     OR p_image_url !~ '^https://'
     OR pg_catalog.strpos(p_image_url,
       '/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/')=0
     OR p_image_url !~ ('^https://[^/]+/storage/v1/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.]webp$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='selected gallery image must be an owned same-tenant WebP object';
  END IF;
  IF p_expected_image_url IS NOT NULL AND (
     pg_catalog.length(p_expected_image_url)>2048
     OR p_expected_image_url !~ '^https://'
     OR pg_catalog.strpos(p_expected_image_url,
       '/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/')=0
     OR p_expected_image_url !~ ('^https://[^/]+/storage/v1/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}[.]webp$')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='current primary image is not a verified same-tenant WebP object; refresh product media first';
  END IF;

  SELECT p.image_url
    INTO v_current_image_url
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_organization
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='product is unavailable in the active organization';
  END IF;
  IF v_current_image_url IS DISTINCT FROM p_expected_image_url THEN
    RAISE EXCEPTION USING ERRCODE='PT409',
      MESSAGE='primary product image changed; reload before retrying';
  END IF;
  IF v_current_image_url IS NOT DISTINCT FROM p_image_url THEN
    RETURN pg_catalog.jsonb_build_object('id',p_product_id,'image_url',p_image_url,'changed',false);
  END IF;

  SELECT pm.id INTO v_gallery_media_id
    FROM public.product_media pm
   WHERE pm.product_id=p_product_id AND pm.url=p_image_url AND pm.is_primary=false
   FOR UPDATE;
  IF v_gallery_media_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='selected image is no longer in this product gallery; refresh before promoting';
  END IF;

  SELECT coalesce(pg_catalog.array_agg(pm.url ORDER BY pm.sort_order,pm.id),'{}'::text[])
    INTO v_old_gallery_order
    FROM public.product_media pm
   WHERE pm.product_id=p_product_id AND pm.is_primary=false;

  DELETE FROM public.product_media pm WHERE pm.id=v_gallery_media_id;
  UPDATE public.products p
     SET image_url=p_image_url,updated_at=pg_catalog.now()
   WHERE p.id=p_product_id AND p.organization_id=v_organization;

  -- Keep the old primary as the final gallery image instead of deleting it.
  IF v_current_image_url IS NOT NULL THEN
    SELECT coalesce(pg_catalog.max(pm.sort_order),-1)+1
      INTO v_next_sort_order
      FROM public.product_media pm
     WHERE pm.product_id=p_product_id AND pm.is_primary=false;
    INSERT INTO public.product_media(product_id,url,alt_text,sort_order,is_primary)
    VALUES(p_product_id,v_current_image_url,NULL,v_next_sort_order,false);
  END IF;

  SELECT coalesce(pg_catalog.array_agg(pm.url ORDER BY pm.sort_order,pm.id),'{}'::text[])
    INTO v_new_gallery_order
    FROM public.product_media pm
   WHERE pm.product_id=p_product_id AND pm.is_primary=false;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    v_organization,v_actor,'catalog.product_primary_promoted_from_gallery','product',p_product_id,
    pg_catalog.jsonb_build_object('image_url',v_current_image_url,'image_gallery_urls',pg_catalog.to_jsonb(v_old_gallery_order)),
    pg_catalog.jsonb_build_object('image_url',p_image_url,'image_gallery_urls',pg_catalog.to_jsonb(v_new_gallery_order))
  );

  RETURN pg_catalog.jsonb_build_object(
    'id',p_product_id,'image_url',p_image_url,'previous_image_url',v_current_image_url,
    'changed',true,'image_gallery_urls',pg_catalog.to_jsonb(v_new_gallery_order)
  );
END
$function$;
REVOKE ALL ON FUNCTION public.set_staff_product_primary_from_gallery(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.set_staff_product_primary_from_gallery(uuid,text,text) TO authenticated;
COMMENT ON FUNCTION public.reorder_staff_product_gallery_images(uuid,text[]) IS
  'Reorders the exact existing set of same-tenant WebP gallery images under product row lock. Rejects missing, duplicate or foreign image paths and appends an audit record.';
COMMENT ON FUNCTION public.set_staff_product_primary_from_gallery(uuid,text,text) IS
  'Promotes one existing same-tenant gallery WebP to product primary with optimistic old-primary comparison; preserves the previous primary as the last gallery image and appends an audit record.';

-- SOURCE: 20261116121000_authorization_profile_scopes_v2.sql
CREATE TABLE IF NOT EXISTS public.authorization_profile_scopes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
 profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 scope_kind text NOT NULL CHECK(scope_kind IN ('warehouse','assigned_customer')),
 warehouse_id uuid REFERENCES public.warehouses(id) ON DELETE RESTRICT,
 customer_id uuid REFERENCES public.customers(id) ON DELETE RESTRICT,
 reason text NOT NULL CHECK(length(btrim(reason))>=5),
 is_active boolean NOT NULL DEFAULT true,
 valid_from timestamptz NOT NULL DEFAULT statement_timestamp(),
 expires_at timestamptz,
 revision integer NOT NULL DEFAULT 1 CHECK(revision>=1),
 created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 updated_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
 updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
 CHECK(expires_at IS NULL OR expires_at>valid_from),
 CHECK((scope_kind='warehouse' AND warehouse_id IS NOT NULL AND customer_id IS NULL)
    OR (scope_kind='assigned_customer' AND customer_id IS NOT NULL AND warehouse_id IS NULL))
);
GRANT ALL ON TABLE public."authorization_profile_scopes" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS authorization_profile_scopes_warehouse_unique
 ON public.authorization_profile_scopes(organization_id,profile_id,warehouse_id) WHERE scope_kind='warehouse';
CREATE UNIQUE INDEX IF NOT EXISTS authorization_profile_scopes_customer_unique
 ON public.authorization_profile_scopes(organization_id,profile_id,customer_id) WHERE scope_kind='assigned_customer';
CREATE INDEX IF NOT EXISTS authorization_profile_scopes_active_lookup
 ON public.authorization_profile_scopes(organization_id,profile_id,scope_kind,is_active,valid_from,expires_at);
ALTER TABLE public.authorization_profile_scopes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.authorization_profile_scopes FROM PUBLIC,anon,authenticated;
UPDATE public.authorization_capabilities
 SET scope_kind='warehouse',
     state_requirements=state_requirements || '{"requires_active_warehouse_assignment":true}'::jsonb,
     updated_at=statement_timestamp()
 WHERE capability_key='inventory.balance.adjust';
CREATE OR REPLACE FUNCTION public.set_authorization_profile_scope(
 p_target_profile_id uuid,p_scope_kind text,p_scope_id uuid,p_reason text,
 p_expires_at timestamptz,p_is_active boolean,p_expected_revision integer
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_actor_profile_id uuid; v_organization_id uuid; v_target public.profiles%ROWTYPE;
 v_scope public.authorization_profile_scopes%ROWTYPE; v_previous jsonb; v_next jsonb; v_found boolean:=false;
BEGIN
 IF auth.uid() IS NULL OR NOT public.current_actor_has_capability('identity.roles.assign') THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='identity.roles.assign capability required';
 END IF;
 IF p_target_profile_id IS NULL OR p_scope_id IS NULL OR p_scope_kind IS NULL
    OR p_scope_kind NOT IN ('warehouse','assigned_customer')
    OR p_expected_revision IS NULL OR p_expected_revision<0 OR p_is_active IS NULL
    OR p_reason IS NULL OR length(btrim(p_reason))<5 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid target, supported scope, reason and expected revision are required';
 END IF;
 IF p_is_active AND p_expires_at IS NOT NULL AND p_expires_at<=statement_timestamp() THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='scope expiry must be in the future';
 END IF;
 SELECT p.id,p.organization_id INTO v_actor_profile_id,v_organization_id
 FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
 WHERE p.auth_user_id=auth.uid() AND p.is_active=true AND p.organization_id IS NOT NULL
 ORDER BY p.created_at,p.id LIMIT 1;
 IF v_actor_profile_id IS NULL OR v_organization_id IS NULL THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization administrator is required';
 END IF;
 IF p_target_profile_id=v_actor_profile_id THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='self scope assignment is not permitted';
 END IF;
 PERFORM 1 FROM public.organizations o WHERE o.id=v_organization_id FOR UPDATE;
 SELECT p.* INTO v_target FROM public.profiles p
 WHERE p.id=p_target_profile_id AND p.organization_id=v_organization_id
   AND p.is_active=true AND p.auth_user_id IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='target profile is outside the active organization or inactive';
 END IF;
 IF p_is_active AND p_scope_kind='warehouse' THEN
  PERFORM 1 FROM public.warehouses w
   WHERE w.id=p_scope_id AND w.organization_id=v_organization_id AND w.is_active=true FOR KEY SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='warehouse is unavailable in this organization'; END IF;
 ELSIF p_is_active AND p_scope_kind='assigned_customer' THEN
  PERFORM 1 FROM public.customers c
   WHERE c.id=p_scope_id AND c.organization_id=v_organization_id FOR KEY SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer is unavailable in this organization'; END IF;
 END IF;
 IF p_scope_kind='warehouse' THEN
  SELECT s.* INTO v_scope FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_organization_id AND s.profile_id=v_target.id
     AND s.scope_kind='warehouse' AND s.warehouse_id=p_scope_id FOR UPDATE;
 ELSE
  SELECT s.* INTO v_scope FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_organization_id AND s.profile_id=v_target.id
     AND s.scope_kind='assigned_customer' AND s.customer_id=p_scope_id FOR UPDATE;
 END IF;
 v_found:=FOUND;
 IF NOT v_found THEN
  IF p_expected_revision<>0 THEN
   RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='scope revision changed; reload assignments before saving';
  END IF;
  IF NOT p_is_active THEN
   RETURN jsonb_build_object('changed',false,'scope_id',NULL,'revision',0,'is_active',false);
  END IF;
  INSERT INTO public.authorization_profile_scopes(
   organization_id,profile_id,scope_kind,warehouse_id,customer_id,reason,is_active,
   valid_from,expires_at,revision,created_by,updated_by
  ) VALUES(
   v_organization_id,v_target.id,p_scope_kind,
   CASE WHEN p_scope_kind='warehouse' THEN p_scope_id ELSE NULL END,
   CASE WHEN p_scope_kind='assigned_customer' THEN p_scope_id ELSE NULL END,
   btrim(p_reason),true,statement_timestamp(),p_expires_at,1,v_actor_profile_id,v_actor_profile_id
  ) RETURNING * INTO v_scope;
  v_previous:=NULL; v_next:=to_jsonb(v_scope);
 ELSE
  IF v_scope.revision<>p_expected_revision THEN
   RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='scope revision changed; reload assignments before saving';
  END IF;
  IF v_scope.is_active=p_is_active AND v_scope.reason=btrim(p_reason)
     AND (NOT p_is_active OR v_scope.expires_at IS NOT DISTINCT FROM p_expires_at) THEN
   RETURN jsonb_build_object('changed',false,'scope_id',v_scope.id,'revision',v_scope.revision,'is_active',v_scope.is_active);
  END IF;
  v_previous:=to_jsonb(v_scope);
  UPDATE public.authorization_profile_scopes
   SET reason=btrim(p_reason),is_active=p_is_active,
       valid_from=CASE WHEN p_is_active THEN statement_timestamp() ELSE valid_from END,
       expires_at=CASE WHEN p_is_active THEN p_expires_at ELSE expires_at END,
       revision=revision+1,updated_by=v_actor_profile_id,updated_at=statement_timestamp()
   WHERE id=v_scope.id RETURNING * INTO v_scope;
  v_next:=to_jsonb(v_scope);
 END IF;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
 VALUES(v_organization_id,v_actor_profile_id,'authorization.scope.assignment.changed',
        'authorization_profile_scope',v_scope.id,v_previous,v_next);
 RETURN jsonb_build_object('changed',true,'scope_id',v_scope.id,'scope_kind',p_scope_kind,
  'scope_resource_id',p_scope_id,'revision',v_scope.revision,'is_active',v_scope.is_active);
END
$function$;
REVOKE ALL ON FUNCTION public.set_authorization_profile_scope(uuid,text,uuid,text,timestamptz,boolean,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_authorization_profile_scope(uuid,text,uuid,text,timestamptz,boolean,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.list_authorization_profile_scopes(p_target_profile_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor_profile_id uuid; v_organization_id uuid; v_target_organization_id uuid; v_result jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT public.current_actor_has_capability('identity.roles.assign') THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='identity.roles.assign capability required';
 END IF;
 SELECT p.id,p.organization_id INTO v_actor_profile_id,v_organization_id
 FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
 WHERE p.auth_user_id=auth.uid() AND p.is_active=true ORDER BY p.created_at,p.id LIMIT 1;
 IF v_actor_profile_id IS NULL OR p_target_profile_id IS NULL THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization scope required';
 END IF;
 SELECT p.organization_id INTO v_target_organization_id FROM public.profiles p
 WHERE p.id=p_target_profile_id AND p.is_active=true AND p.auth_user_id IS NOT NULL;
 IF v_target_organization_id IS DISTINCT FROM v_organization_id THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='target profile is outside the active organization';
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object(
  'scope_id',s.id,'scope_kind',s.scope_kind,
  'scope_resource_id',CASE WHEN s.scope_kind='warehouse' THEN s.warehouse_id ELSE s.customer_id END,
  'warehouse_id',s.warehouse_id,'customer_id',s.customer_id,'reason',s.reason,
  'is_active',s.is_active,'valid_from',s.valid_from,'expires_at',s.expires_at,
  'revision',s.revision,'updated_at',s.updated_at
 ) ORDER BY s.scope_kind,s.created_at,s.id),'[]'::jsonb)
 INTO v_result FROM public.authorization_profile_scopes s
 WHERE s.organization_id=v_organization_id AND s.profile_id=p_target_profile_id;
 RETURN v_result;
END
$function$;
REVOKE ALL ON FUNCTION public.list_authorization_profile_scopes(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_authorization_profile_scopes(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.current_authorization_decision(p_capability_key text,p_resource_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_actor_profile_id uuid; v_organization_id uuid; v_scope_kind text; v_approval_mode text;
 v_separation_of_duties boolean; v_grant_source text; v_resource_organization_id uuid;
 v_scope_assignment_id uuid;
BEGIN
 IF auth.uid() IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Authentication required.');
 END IF;
 IF p_capability_key IS NULL OR btrim(p_capability_key)='' OR p_resource_id IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','A resource and capability are required.');
 END IF;
 SELECT p.id,p.organization_id INTO v_actor_profile_id,v_organization_id
 FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
 WHERE p.auth_user_id=auth.uid() AND p.is_active=true AND p.organization_id IS NOT NULL
 ORDER BY p.created_at,p.id LIMIT 1;
 IF v_actor_profile_id IS NULL OR v_organization_id IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','An active organization membership is required.');
 END IF;
 SELECT c.scope_kind,c.approval_mode,c.separation_of_duties INTO v_scope_kind,v_approval_mode,v_separation_of_duties
 FROM public.authorization_capabilities c WHERE c.capability_key=p_capability_key AND c.is_active=true;
 IF NOT FOUND THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Unknown or inactive capability.');
 END IF;
 IF v_scope_kind='organization' THEN RETURN public.current_authorization_decision(p_capability_key); END IF;
 IF EXISTS(
  SELECT 1 FROM public.authorization_profile_denials d
  WHERE d.organization_id=v_organization_id AND d.profile_id=v_actor_profile_id
    AND d.capability_key=p_capability_key AND d.is_active=true
    AND (d.expires_at IS NULL OR d.expires_at>statement_timestamp())
 ) THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,
   'reason','An active explicit denial overrides all role grants.','scope_kind',v_scope_kind,'source','profile_explicit_deny');
 END IF;
 SELECT rc.grant_source,c.approval_mode,c.separation_of_duties
 INTO v_grant_source,v_approval_mode,v_separation_of_duties
 FROM public.authorization_role_capabilities rc
 JOIN public.user_roles ur ON ur.role=rc.role AND ur.profile_id=v_actor_profile_id
 JOIN public.authorization_capabilities c ON c.capability_key=rc.capability_key AND c.is_active=true
 WHERE rc.capability_key=p_capability_key AND rc.valid_from<=statement_timestamp()
   AND (rc.expires_at IS NULL OR rc.expires_at>statement_timestamp())
 ORDER BY rc.role LIMIT 1;
 IF v_grant_source IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,
   'reason','No active role grant exists for this capability.','scope_kind',v_scope_kind);
 END IF;
 IF v_scope_kind='warehouse' THEN
  SELECT w.organization_id INTO v_resource_organization_id FROM public.warehouses w
   WHERE w.id=p_resource_id AND w.is_active=true;
 ELSIF v_scope_kind='assigned_customer' THEN
  SELECT c.organization_id INTO v_resource_organization_id FROM public.customers c WHERE c.id=p_resource_id;
 ELSE
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,
   'reason','This resource relationship scope is not supported by the active server policy.','scope_kind',v_scope_kind);
 END IF;
 IF v_resource_organization_id IS DISTINCT FROM v_organization_id THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,
   'reason','The requested resource is unavailable within the active organization.','scope_kind',v_scope_kind);
 END IF;
 SELECT s.id INTO v_scope_assignment_id FROM public.authorization_profile_scopes s
 WHERE s.organization_id=v_organization_id AND s.profile_id=v_actor_profile_id
   AND s.scope_kind=v_scope_kind AND s.is_active=true AND s.valid_from<=statement_timestamp()
   AND (s.expires_at IS NULL OR s.expires_at>statement_timestamp())
   AND ((v_scope_kind='warehouse' AND s.warehouse_id=p_resource_id)
     OR (v_scope_kind='assigned_customer' AND s.customer_id=p_resource_id))
 ORDER BY s.id LIMIT 1;
 IF v_scope_assignment_id IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,
   'reason','No active assignment grants access to this resource.','scope_kind',v_scope_kind);
 END IF;
 IF v_approval_mode<>'none' THEN
  RETURN jsonb_build_object('decision','REQUIRES_APPROVAL','capability_key',p_capability_key,
   'reason','The capability requires its configured approval workflow.','scope_kind',v_scope_kind,
   'scope_assignment_id',v_scope_assignment_id,'grant_source',v_grant_source,
   'approval_mode',v_approval_mode,'separation_of_duties',v_separation_of_duties);
 END IF;
 RETURN jsonb_build_object('decision','PERMIT','capability_key',p_capability_key,
  'reason','An active role grant and resource assignment satisfy the warehouse/customer scope.',
  'scope_kind',v_scope_kind,'scope_assignment_id',v_scope_assignment_id,'scope_resource_id',p_resource_id,
  'grant_source',v_grant_source,'approval_mode',v_approval_mode,'separation_of_duties',v_separation_of_duties);
END
$function$;
REVOKE ALL ON FUNCTION public.current_authorization_decision(text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_authorization_decision(text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.current_actor_has_capability(p_capability_key text,p_resource_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT coalesce(public.current_authorization_decision(p_capability_key,p_resource_id)->>'decision'='PERMIT',false);
$function$;
REVOKE ALL ON FUNCTION public.current_actor_has_capability(text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_actor_has_capability(text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_inventory_adjustment_capability_v2()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_org uuid;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p
 WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true;
 IF auth.uid() IS NULL OR v_org IS NULL OR NEW.organization_id IS DISTINCT FROM v_org
    OR NOT public.current_actor_has_capability('inventory.balance.adjust',NEW.warehouse_id) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory.balance.adjust capability and warehouse assignment are required for this stock adjustment';
 END IF;
 RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.guard_inventory_adjustment_capability_v2() FROM PUBLIC,anon,authenticated;
DROP POLICY IF EXISTS inventory_adjustments_v2_tenant_read ON public.inventory_adjustments;
CREATE POLICY inventory_adjustments_v2_tenant_read ON public.inventory_adjustments
 FOR SELECT TO authenticated
 USING(organization_id=public.current_organization_id()
       AND public.current_actor_has_capability('inventory.balance.adjust',warehouse_id));
CREATE OR REPLACE FUNCTION public.get_inventory_adjustment_balances(p_warehouse_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid; v_items jsonb;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p
 JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
 WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
    OR NOT public.current_actor_has_capability('inventory.balance.adjust',p_warehouse_id) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory.balance.adjust capability and assigned warehouse are required to read adjustable inventory';
 END IF;
 IF p_warehouse_id IS NULL OR NOT EXISTS(
  SELECT 1 FROM public.warehouses w WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active=true
 ) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='warehouse is unavailable in this organization';
 END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object(
  'product_id',p.id,'item_code',p.item_code,'product_name',p.name,'unit',p.unit,
  'warehouse_id',ib.warehouse_id,'quantity_on_hand',ib.quantity_on_hand,
  'quantity_reserved',ib.quantity_reserved,'quantity_available',ib.quantity_available,
  'last_movement_at',ib.last_movement_at,'updated_at',ib.updated_at
 ) ORDER BY p.item_code,p.id),'[]'::jsonb)
 INTO v_items
 FROM public.inventory_balances ib JOIN public.products p
  ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
 WHERE ib.warehouse_id=p_warehouse_id;
 RETURN jsonb_build_object('warehouse_id',p_warehouse_id,'items',coalesce(v_items,'[]'::jsonb));
END
$function$;
REVOKE ALL ON FUNCTION public.get_inventory_adjustment_balances(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_inventory_adjustment_balances(uuid) TO authenticated;
COMMENT ON TABLE public.authorization_profile_scopes IS
 'Private organization membership resource assignments; access is mediated by server-side scope RPCs and decisions.';
COMMENT ON FUNCTION public.current_authorization_decision(text,uuid) IS
 'Evaluates a current role grant against an active same-tenant warehouse/customer assignment. Unsupported scopes fail closed.';

-- SOURCE: 20261116122000_scope_inventory_adjustment_authorization.sql
UPDATE public.authorization_capabilities
   SET scope_kind='warehouse',
       state_requirements=state_requirements || '{"requires_active_warehouse_assignment":true}'::jsonb,
       updated_at=statement_timestamp()
 WHERE capability_key='inventory.balance.adjust';
DO $scope_rpc$
DECLARE
  v_definition text;
  v_legacy_guard text := 'current_actor_has_capability(''inventory.balance.adjust'')';
  v_warehouse_guard text := 'current_actor_has_capability(''inventory.balance.adjust'', p_warehouse_id)';
BEGIN
  -- The preceding Authorization V2 migration already scopes the read RPC and
  -- trigger. This migration only fills the command-body gap, then verifies all
  -- three server entry points remain resource-aware.
  v_definition:=pg_catalog.pg_get_functiondef(
    'public.get_inventory_adjustment_balances(uuid)'::regprocedure
  );
  IF pg_catalog.strpos(v_definition, v_legacy_guard)>0 THEN
    v_definition:=pg_catalog.replace(v_definition,v_legacy_guard,v_warehouse_guard);
  END IF;
  IF pg_catalog.strpos(v_definition, v_legacy_guard)>0 THEN
    RAISE EXCEPTION 'inventory balance projection still contains an unscoped authorization guard';
  END IF;
  EXECUTE v_definition;

  v_definition:=pg_catalog.pg_get_functiondef(
    'public.adjust_inventory_balance(uuid,uuid,numeric,numeric,text,text,text,text)'::regprocedure
  );
  IF pg_catalog.strpos(v_definition, v_legacy_guard)>0 THEN
    v_definition:=pg_catalog.replace(v_definition,v_legacy_guard,v_warehouse_guard);
  END IF;
  IF pg_catalog.strpos(v_definition, v_legacy_guard)>0
     OR pg_catalog.strpos(v_definition, 'current_actor_has_capability(''inventory.balance.adjust'', p_warehouse_id)')=0 THEN
    RAISE EXCEPTION 'inventory adjustment command is not guarded by its submitted warehouse';
  END IF;
  EXECUTE v_definition;

  v_definition:=pg_catalog.pg_get_functiondef(
    'public.guard_inventory_adjustment_capability_v2()'::regprocedure
  );
  IF pg_catalog.strpos(v_definition, v_legacy_guard)>0 THEN
    v_definition:=pg_catalog.replace(
      v_definition,
      v_legacy_guard,
      'current_actor_has_capability(''inventory.balance.adjust'', NEW.warehouse_id)'
    );
  END IF;
  IF pg_catalog.strpos(v_definition, v_legacy_guard)>0
     OR pg_catalog.strpos(v_definition, 'NEW.warehouse_id')=0 THEN
    RAISE EXCEPTION 'inventory adjustment insert trigger is not guarded by NEW.warehouse_id';
  END IF;
  EXECUTE v_definition;
END
$scope_rpc$;
DROP POLICY IF EXISTS inventory_adjustments_capability_read ON public.inventory_adjustments;
DROP POLICY IF EXISTS inventory_adjustments_v2_tenant_read ON public.inventory_adjustments;
CREATE POLICY inventory_adjustments_v2_warehouse_read
  ON public.inventory_adjustments
  FOR SELECT TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND public.current_actor_has_capability('inventory.balance.adjust',warehouse_id)
  );
COMMENT ON FUNCTION public.get_inventory_adjustment_balances(uuid) IS
  'Returns only product and quantity fields for a warehouse explicitly assigned to the authenticated staff profile by Authorization V2.';
COMMENT ON FUNCTION public.adjust_inventory_balance(uuid,uuid,numeric,numeric,text,text,text,text) IS
  'Atomic stock adjustment. Authorization V2 requires an active profile assignment to the specified warehouse; explicit denials override role grants.';

-- SOURCE: 20261116123000_authorization_scope_account_boundary.sql
CREATE OR REPLACE FUNCTION public.guard_authorization_profile_scope_v2()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_organization_id uuid;
  v_resource_organization_id uuid;
BEGIN
  IF TG_OP = 'UPDATE' AND (
    NEW.organization_id IS DISTINCT FROM OLD.organization_id
    OR NEW.profile_id IS DISTINCT FROM OLD.profile_id
    OR NEW.scope_kind IS DISTINCT FROM OLD.scope_kind
    OR NEW.warehouse_id IS DISTINCT FROM OLD.warehouse_id
    OR NEW.customer_id IS DISTINCT FROM OLD.customer_id
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'authorization scope identity is immutable; revoke and create a new scoped assignment';
  END IF;

  SELECT p.organization_id
    INTO v_profile_organization_id
    FROM public.profiles p
   WHERE p.id = NEW.profile_id
     AND p.organization_id = NEW.organization_id
     AND p.is_active = true
     AND p.auth_user_id IS NOT NULL
   FOR KEY SHARE;

  IF v_profile_organization_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'scope target must be an active authenticated profile in the same organization';
  END IF;

  -- A customer identity is never a staff membership, even if a caller bypasses
  -- the admin UI and invokes the scope RPC or writes through a privileged API.
  IF EXISTS (
    SELECT 1
      FROM public.user_roles ur
     WHERE ur.profile_id = NEW.profile_id
       AND ur.role = 'customer'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'customer accounts cannot receive internal warehouse or assigned-customer staff scopes';
  END IF;

  IF NEW.scope_kind = 'warehouse' THEN
    SELECT w.organization_id
      INTO v_resource_organization_id
      FROM public.warehouses w
     WHERE w.id = NEW.warehouse_id
       AND w.organization_id = NEW.organization_id
       AND w.is_active = true
     FOR KEY SHARE;
  ELSIF NEW.scope_kind = 'assigned_customer' THEN
    SELECT c.organization_id
      INTO v_resource_organization_id
      FROM public.customers c
     WHERE c.id = NEW.customer_id
       AND c.organization_id = NEW.organization_id
     FOR KEY SHARE;
  ELSE
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'unsupported authorization resource scope';
  END IF;

  IF v_resource_organization_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'scope resource must belong to the target profile organization';
  END IF;

  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.guard_authorization_profile_scope_v2() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS authorization_profile_scopes_boundary_guard ON public.authorization_profile_scopes;
CREATE TRIGGER authorization_profile_scopes_boundary_guard
  BEFORE INSERT OR UPDATE ON public.authorization_profile_scopes
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_authorization_profile_scope_v2();
COMMENT ON FUNCTION public.guard_authorization_profile_scope_v2() IS
  'Database-enforced boundary keeping customer identities separate from staff scopes and preventing cross-tenant or resource-identity reassignment.';

-- SOURCE: 20261116124000_authorization_profile_denial_listing.sql
CREATE OR REPLACE FUNCTION public.list_authorization_profile_denials(p_target_profile_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor_profile_id uuid;
  v_organization_id uuid;
  v_target_organization_id uuid;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.current_actor_has_capability('identity.roles.assign') THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'identity.roles.assign capability required';
  END IF;

  IF p_target_profile_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'target profile is required';
  END IF;

  SELECT p.id, p.organization_id
    INTO v_actor_profile_id, v_organization_id
    FROM public.profiles p
    JOIN public.organizations o ON o.id = p.organization_id AND o.is_active = true
   WHERE p.auth_user_id = auth.uid()
     AND p.is_active = true
     AND p.organization_id IS NOT NULL
   ORDER BY p.created_at, p.id
   LIMIT 1;

  IF v_actor_profile_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'active organization administrator is required';
  END IF;

  SELECT p.organization_id
    INTO v_target_organization_id
    FROM public.profiles p
   WHERE p.id = p_target_profile_id
     AND p.is_active = true
     AND p.auth_user_id IS NOT NULL;

  IF v_target_organization_id IS DISTINCT FROM v_organization_id THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'target profile is outside the active organization or inactive';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'denial_id', d.id,
        'capability_key', d.capability_key,
        'reason', d.reason,
        'is_active', d.is_active,
        'expires_at', d.expires_at,
        'created_at', d.created_at,
        'updated_at', d.updated_at
      )
      ORDER BY d.capability_key, d.created_at, d.id
    ),
    '[]'::jsonb
  )
    INTO v_result
    FROM public.authorization_profile_denials d
   WHERE d.organization_id = v_organization_id
     AND d.profile_id = p_target_profile_id;

  RETURN v_result;
END
$function$;
REVOKE ALL ON FUNCTION public.list_authorization_profile_denials(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_authorization_profile_denials(uuid) TO authenticated;
COMMENT ON FUNCTION public.list_authorization_profile_denials(uuid) IS
  'Lists only one active member profile denial history for an authorized administrator in the same organization.';

-- SOURCE: 20261116125000_authorization_scope_resource_listing.sql
CREATE OR REPLACE FUNCTION public.list_authorization_scope_resources()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor_profile_id uuid;
  v_organization_id uuid;
  v_warehouses jsonb;
  v_customers jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.current_actor_has_capability('identity.roles.assign') THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'identity.roles.assign capability required';
  END IF;

  SELECT p.id, p.organization_id
    INTO v_actor_profile_id, v_organization_id
    FROM public.profiles p
    JOIN public.organizations o
      ON o.id = p.organization_id
     AND o.is_active = true
   WHERE p.auth_user_id = auth.uid()
     AND p.is_active = true
     AND p.organization_id IS NOT NULL
   ORDER BY p.created_at, p.id
   LIMIT 1;

  IF v_actor_profile_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'active organization administrator is required';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object('id', w.id, 'name', w.name, 'code', w.code)
      ORDER BY w.name, w.id
    ),
    '[]'::jsonb
  )
    INTO v_warehouses
    FROM public.warehouses w
   WHERE w.organization_id = v_organization_id
     AND w.is_active = true;

  -- This projection intentionally excludes phone, email, balances, credit limits,
  -- pricing, contact details and any account/payment data.
  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'id', c.id,
        'name', c.business_name,
        'code', c.customer_code
      )
      ORDER BY c.business_name, c.id
    ),
    '[]'::jsonb
  )
    INTO v_customers
    FROM public.customers c
   WHERE c.organization_id = v_organization_id;

  RETURN jsonb_build_object(
    'warehouses', coalesce(v_warehouses, '[]'::jsonb),
    'customers', coalesce(v_customers, '[]'::jsonb)
  );
END
$function$;
REVOKE ALL ON FUNCTION public.list_authorization_scope_resources() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_authorization_scope_resources() TO authenticated;
COMMENT ON FUNCTION public.list_authorization_scope_resources() IS
  'Lists only active same-tenant warehouses and minimal customer identity fields to an authorized role administrator; no finance or contact projection is exposed.';

-- SOURCE: 20261116126000_authorization_profile_decision_simulator.sql
CREATE OR REPLACE FUNCTION public.evaluate_authorization_profile_decision_v2(
  p_target_profile_id uuid,
  p_capability_key text,
  p_resource_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor_profile_id uuid;
  v_organization_id uuid;
  v_target_profile_id uuid;
  v_scope_kind text;
  v_approval_mode text;
  v_separation_of_duties boolean;
  v_sensitivity text;
  v_grant_source text;
  v_resource_organization_id uuid;
  v_scope_assignment_id uuid;
BEGIN
  IF auth.uid() IS NULL OR NOT public.current_actor_has_capability('identity.roles.assign') THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'identity.roles.assign capability required for authorization simulation';
  END IF;

  IF p_target_profile_id IS NULL OR p_capability_key IS NULL OR btrim(p_capability_key) = '' THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'target profile and capability are required';
  END IF;

  SELECT p.id, p.organization_id
    INTO v_actor_profile_id, v_organization_id
    FROM public.profiles p
    JOIN public.organizations o
      ON o.id = p.organization_id
     AND o.is_active = true
   WHERE p.auth_user_id = auth.uid()
     AND p.is_active = true
     AND p.organization_id IS NOT NULL
   ORDER BY p.created_at, p.id
   LIMIT 1;

  IF v_actor_profile_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'active organization administrator is required';
  END IF;

  SELECT p.id
    INTO v_target_profile_id
    FROM public.profiles p
   WHERE p.id = p_target_profile_id
     AND p.organization_id = v_organization_id
     AND p.is_active = true
     AND p.auth_user_id IS NOT NULL;
  IF v_target_profile_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'simulation target must be an active member of the current organization';
  END IF;

  SELECT c.scope_kind, c.approval_mode, c.separation_of_duties, c.sensitivity
    INTO v_scope_kind, v_approval_mode, v_separation_of_duties, v_sensitivity
    FROM public.authorization_capabilities c
   WHERE c.capability_key = p_capability_key
     AND c.is_active = true;
  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'decision', 'DENY',
      'capability_key', p_capability_key,
      'target_profile_id', v_target_profile_id,
      'reason', 'Unknown or inactive capability.',
      'source', 'capability_registry'
    );
  END IF;

  IF EXISTS (
    SELECT 1
      FROM public.authorization_profile_denials d
     WHERE d.organization_id = v_organization_id
       AND d.profile_id = v_target_profile_id
       AND d.capability_key = p_capability_key
       AND d.is_active = true
       AND (d.expires_at IS NULL OR d.expires_at > statement_timestamp())
  ) THEN
    RETURN jsonb_build_object(
      'decision', 'DENY',
      'capability_key', p_capability_key,
      'target_profile_id', v_target_profile_id,
      'scope_kind', v_scope_kind,
      'reason', 'An active explicit denial overrides all role grants.',
      'source', 'profile_explicit_deny',
      'sensitivity', v_sensitivity
    );
  END IF;

  SELECT rc.grant_source
    INTO v_grant_source
    FROM public.authorization_role_capabilities rc
    JOIN public.user_roles ur
      ON ur.role = rc.role
     AND ur.profile_id = v_target_profile_id
    JOIN public.authorization_capabilities c
      ON c.capability_key = rc.capability_key
     AND c.is_active = true
   WHERE rc.capability_key = p_capability_key
     AND rc.valid_from <= statement_timestamp()
     AND (rc.expires_at IS NULL OR rc.expires_at > statement_timestamp())
   ORDER BY rc.role
   LIMIT 1;

  IF v_grant_source IS NULL THEN
    RETURN jsonb_build_object(
      'decision', 'DENY',
      'capability_key', p_capability_key,
      'target_profile_id', v_target_profile_id,
      'scope_kind', v_scope_kind,
      'reason', 'No active role grant exists for this capability.',
      'source', 'role_capability_registry',
      'sensitivity', v_sensitivity
    );
  END IF;

  IF v_scope_kind = 'organization' THEN
    IF p_resource_id IS NOT NULL THEN
      RETURN jsonb_build_object(
        'decision', 'DENY',
        'capability_key', p_capability_key,
        'target_profile_id', v_target_profile_id,
        'scope_kind', v_scope_kind,
        'reason', 'Organization-scoped capability does not accept a resource identifier.',
        'source', v_grant_source,
        'sensitivity', v_sensitivity
      );
    END IF;
  ELSIF v_scope_kind = 'warehouse' OR v_scope_kind = 'assigned_customer' THEN
    IF p_resource_id IS NULL THEN
      RETURN jsonb_build_object(
        'decision', 'DENY',
        'capability_key', p_capability_key,
        'target_profile_id', v_target_profile_id,
        'scope_kind', v_scope_kind,
        'reason', 'A resource identifier is required for this relationship scope.',
        'source', 'scope_policy',
        'sensitivity', v_sensitivity
      );
    END IF;

    IF v_scope_kind = 'warehouse' THEN
      SELECT w.organization_id
        INTO v_resource_organization_id
        FROM public.warehouses w
       WHERE w.id = p_resource_id
         AND w.is_active = true;
    ELSE
      SELECT c.organization_id
        INTO v_resource_organization_id
        FROM public.customers c
       WHERE c.id = p_resource_id;
    END IF;

    IF v_resource_organization_id IS DISTINCT FROM v_organization_id THEN
      RETURN jsonb_build_object(
        'decision', 'DENY',
        'capability_key', p_capability_key,
        'target_profile_id', v_target_profile_id,
        'scope_kind', v_scope_kind,
        'reason', 'The requested resource is unavailable within the active organization.',
        'source', 'tenant_boundary',
        'sensitivity', v_sensitivity
      );
    END IF;

    SELECT s.id
      INTO v_scope_assignment_id
      FROM public.authorization_profile_scopes s
     WHERE s.organization_id = v_organization_id
       AND s.profile_id = v_target_profile_id
       AND s.scope_kind = v_scope_kind
       AND s.is_active = true
       AND s.valid_from <= statement_timestamp()
       AND (s.expires_at IS NULL OR s.expires_at > statement_timestamp())
       AND (
         (v_scope_kind = 'warehouse' AND s.warehouse_id = p_resource_id)
         OR
         (v_scope_kind = 'assigned_customer' AND s.customer_id = p_resource_id)
       )
     ORDER BY s.id
     LIMIT 1;

    IF v_scope_assignment_id IS NULL THEN
      RETURN jsonb_build_object(
        'decision', 'DENY',
        'capability_key', p_capability_key,
        'target_profile_id', v_target_profile_id,
        'scope_kind', v_scope_kind,
        'scope_resource_id', p_resource_id,
        'reason', 'No active assignment grants access to this resource.',
        'source', 'resource_assignment',
        'grant_source', v_grant_source,
        'sensitivity', v_sensitivity
      );
    END IF;
  ELSE
    RETURN jsonb_build_object(
      'decision', 'DENY',
      'capability_key', p_capability_key,
      'target_profile_id', v_target_profile_id,
      'scope_kind', v_scope_kind,
      'reason', 'This relationship scope is not implemented and remains denied by default.',
      'source', 'unsupported_scope',
      'sensitivity', v_sensitivity
    );
  END IF;

  IF v_approval_mode <> 'none' THEN
    RETURN jsonb_build_object(
      'decision', 'REQUIRES_APPROVAL',
      'capability_key', p_capability_key,
      'target_profile_id', v_target_profile_id,
      'scope_kind', v_scope_kind,
      'scope_resource_id', p_resource_id,
      'scope_assignment_id', v_scope_assignment_id,
      'reason', 'The capability requires its configured approval workflow.',
      'source', v_grant_source,
      'grant_source', v_grant_source,
      'approval_mode', v_approval_mode,
      'separation_of_duties', v_separation_of_duties,
      'sensitivity', v_sensitivity
    );
  END IF;

  RETURN jsonb_build_object(
    'decision', 'PERMIT',
    'capability_key', p_capability_key,
    'target_profile_id', v_target_profile_id,
    'scope_kind', v_scope_kind,
    'scope_resource_id', p_resource_id,
    'scope_assignment_id', v_scope_assignment_id,
    'reason', 'An active role grant and the requested organization/resource scope satisfy the policy.',
    'source', v_grant_source,
    'grant_source', v_grant_source,
    'approval_mode', v_approval_mode,
    'separation_of_duties', v_separation_of_duties,
    'sensitivity', v_sensitivity
  );
END
$function$;
REVOKE ALL ON FUNCTION public.evaluate_authorization_profile_decision_v2(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.evaluate_authorization_profile_decision_v2(uuid, text, uuid) TO authenticated;
COMMENT ON FUNCTION public.evaluate_authorization_profile_decision_v2(uuid, text, uuid) IS
  'Read-only administrator simulator for a same-organization member. It mirrors role grants, explicit denials, relationship scopes and approval mode without executing a business operation or changing access.';

-- SOURCE: 20261116127000_owner_opening_baseline_source_identity_guard.sql
CREATE OR REPLACE FUNCTION public.get_opening_inventory_baseline_preview(p_warehouse_id uuid)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_active_count integer:=0;
  v_source_count integer:=0;
  v_distinct_source_products integer:=0;
  v_total numeric(15,3):=0;
  v_duplicate_count integer:=0;
  v_missing_source_count integer:=0;
  v_balance_count integer:=0;
  v_missing_balance_count integer:=0;
  v_invalid_quantity_count integer:=0;
  v_ready boolean:=false;
  v_items jsonb:='[]'::jsonb;
  v_existing public.inventory_opening_balance_approvals%ROWTYPE;
  v_marker constant text:='OWNER_AUTHORIZED_OPENING_ESTIMATE_PENDING_PHYSICAL_COUNT';
  v_batch constant uuid:='98dbfb5e-cc46-457e-b532-7efde84a914a';
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.opening_balance.approve') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='inventory.opening_balance.approve capability is required';
  END IF;
  IF p_warehouse_id IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.warehouses w
     WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active=true
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse is unavailable in the active organization';
  END IF;

  SELECT a.* INTO v_existing
    FROM public.inventory_opening_balance_approvals a
   WHERE a.organization_id=v_org AND a.warehouse_id=p_warehouse_id AND a.source_batch_id=v_batch;

  WITH active_products AS (
    SELECT p.id,p.item_code,p.name,p.unit
      FROM public.products p
     WHERE p.organization_id=v_org AND p.status='active'
  ),
  opening_sources AS (
    SELECT im.id,im.product_id,im.warehouse_id,im.quantity,im.created_at,im.reason,
           pg_catalog.count(*) OVER(PARTITION BY im.product_id) AS source_count
      FROM public.inventory_movements im
      JOIN active_products p ON p.id=im.product_id
     WHERE im.warehouse_id=p_warehouse_id
       AND im.reference_id=v_batch
       AND im.movement_type='opening_balance'
       AND pg_catalog.strpos(coalesce(im.reason,''),v_marker)>0
  )
  SELECT
    (SELECT pg_catalog.count(*)::integer FROM active_products),
    (SELECT pg_catalog.count(*)::integer FROM opening_sources),
    (SELECT pg_catalog.count(DISTINCT product_id)::integer FROM opening_sources),
    (SELECT coalesce(pg_catalog.sum(quantity),0)::numeric(15,3) FROM opening_sources),
    (SELECT pg_catalog.count(*)::integer FROM opening_sources WHERE source_count<>1),
    (SELECT pg_catalog.count(*)::integer FROM active_products p
      WHERE NOT EXISTS(SELECT 1 FROM opening_sources s WHERE s.product_id=p.id)),
    (SELECT pg_catalog.count(*)::integer FROM active_products p
      JOIN opening_sources s ON s.product_id=p.id
      JOIN public.inventory_balances ib ON ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id),
    (SELECT pg_catalog.count(*)::integer FROM active_products p
      WHERE EXISTS(SELECT 1 FROM opening_sources s WHERE s.product_id=p.id)
        AND NOT EXISTS(SELECT 1 FROM public.inventory_balances ib WHERE ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id)),
    (SELECT pg_catalog.count(*)::integer FROM opening_sources s
      LEFT JOIN public.inventory_balances ib ON ib.product_id=s.product_id AND ib.warehouse_id=p_warehouse_id
     WHERE s.quantity<0 OR (ib.id IS NOT NULL AND
       (ib.quantity_on_hand<0 OR ib.quantity_reserved<0 OR ib.quantity_available<0)))
  INTO v_active_count,v_source_count,v_distinct_source_products,v_total,
       v_duplicate_count,v_missing_source_count,v_balance_count,v_missing_balance_count,
       v_invalid_quantity_count;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'product_id',p.id,'item_code',p.item_code,'product_name',p.name,'unit',p.unit,
        'opening_movement_id',s.id,'opening_quantity',s.quantity,
        'source_movement_count',coalesce(s.source_count,0),
        'quantity_on_hand',ib.quantity_on_hand,
        'quantity_reserved',ib.quantity_reserved,
        'quantity_available',ib.quantity_available,
        'movement_created_at',s.created_at,
        'source_marker_present',s.id IS NOT NULL
      ) ORDER BY p.item_code,p.id
    ),'[]'::jsonb
  ) INTO v_items
  FROM public.products p
  LEFT JOIN LATERAL (
    SELECT im.id,im.quantity,im.created_at,
           pg_catalog.count(*) OVER(PARTITION BY im.product_id) AS source_count
      FROM public.inventory_movements im
     WHERE im.product_id=p.id AND im.warehouse_id=p_warehouse_id
       AND im.reference_id=v_batch
       AND im.movement_type='opening_balance'
       AND pg_catalog.strpos(coalesce(im.reason,''),v_marker)>0
     ORDER BY im.created_at,im.id
     LIMIT 1
  ) s ON true
  LEFT JOIN public.inventory_balances ib
    ON ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id
  WHERE p.organization_id=v_org AND p.status='active';

  v_ready := v_active_count=114 AND v_source_count=114
    AND v_distinct_source_products=114 AND v_total=3235
    AND v_duplicate_count=0 AND v_missing_source_count=0
    AND v_balance_count=114 AND v_missing_balance_count=0
    AND v_invalid_quantity_count=0 AND v_existing.id IS NULL;

  RETURN pg_catalog.jsonb_build_object(
    'organization_id',v_org,'warehouse_id',p_warehouse_id,
    'source_batch_id',v_batch,'source_marker',v_marker,
    'active_product_count',v_active_count,'opening_movement_count',v_source_count,
    'distinct_opening_products',v_distinct_source_products,
    'opening_total_quantity',v_total,'matching_balance_count',v_balance_count,
    'missing_opening_product_count',v_missing_source_count,
    'duplicate_opening_product_count',v_duplicate_count,
    'missing_balance_count',v_missing_balance_count,
    'invalid_quantity_count',v_invalid_quantity_count,
    'ready_to_approve',v_ready,
    'approval_id',v_existing.id,'approved_at',v_existing.approved_at,
    'approved_by',v_existing.approved_by,'approval_status',v_existing.status,
    'items',v_items
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_opening_inventory_baseline_preview(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_opening_inventory_baseline_preview(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.approve_opening_inventory_baseline(p_warehouse_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_existing public.inventory_opening_balance_approvals%ROWTYPE;
  v_preview jsonb;
  v_snapshot_id uuid;
  v_inserted integer:=0;
  v_total numeric(15,3):=0;
  v_lock_id uuid;
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_marker constant text:='OWNER_AUTHORIZED_OPENING_ESTIMATE_PENDING_PHYSICAL_COUNT';
  v_batch constant uuid:='98dbfb5e-cc46-457e-b532-7efde84a914a';
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.opening_balance.approve') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='inventory.opening_balance.approve capability is required';
  END IF;
  IF p_warehouse_id IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.warehouses w
     WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active=true
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse is unavailable in the active organization';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':opening-baseline:' || p_warehouse_id::text || ':' || v_batch::text,0)
  );
  SELECT a.* INTO v_existing
    FROM public.inventory_opening_balance_approvals a
   WHERE a.organization_id=v_org AND a.warehouse_id=p_warehouse_id AND a.source_batch_id=v_batch
   FOR UPDATE;
  IF FOUND THEN
    SELECT coalesce(pg_catalog.sum(l.opening_quantity),0)::numeric(15,3)
      INTO v_total
      FROM public.inventory_opening_balance_approval_lines l WHERE l.approval_id=v_existing.id;
    RETURN pg_catalog.jsonb_build_object(
      'approval_id',v_existing.id,'status',v_existing.status,'approved_at',v_existing.approved_at,
      'approved_by',v_existing.approved_by,'product_count',v_existing.product_count,
      'total_opening_quantity',v_total,'idempotent_replay',true
    );
  END IF;

  -- Lock every existing stock balance and its source opening movement in stable
  -- product order so stock commands cannot move quantities during snapshot capture.
  FOR v_lock_id IN
    SELECT ib.id
      FROM public.inventory_balances ib
      JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
      JOIN public.inventory_movements im ON im.product_id=p.id AND im.warehouse_id=p_warehouse_id
        AND im.reference_id=v_batch
        AND im.movement_type='opening_balance'
        AND pg_catalog.strpos(coalesce(im.reason,''),v_marker)>0
     WHERE ib.warehouse_id=p_warehouse_id
     ORDER BY p.id,im.created_at,im.id
     FOR UPDATE OF ib,im,p
  LOOP
    NULL;
  END LOOP;

  v_preview:=public.get_opening_inventory_baseline_preview(p_warehouse_id);
  IF coalesce((v_preview->>'ready_to_approve')::boolean,false)=false THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='opening inventory baseline does not match the exact owner-authorized source set; review preview metrics before approval';
  END IF;

  INSERT INTO public.inventory_opening_balance_approvals(
    organization_id,warehouse_id,source_batch_id,source_marker,status,
    product_count,total_opening_quantity,approved_by,approved_at
  ) VALUES (
    v_org,p_warehouse_id,v_batch,v_marker,
    'approved_pending_physical_count',114,3235,v_actor,v_now
  ) RETURNING id INTO v_snapshot_id;

  INSERT INTO public.inventory_opening_balance_approval_lines(
    approval_id,organization_id,product_id,warehouse_id,opening_movement_id,
    item_code_snapshot,product_name_snapshot,unit_snapshot,opening_quantity,
    quantity_on_hand_at_approval,quantity_reserved_at_approval,quantity_available_at_approval,
    opening_movement_created_at,opening_movement_reason
  )
  SELECT
    v_snapshot_id,v_org,p.id,p_warehouse_id,im.id,
    p.item_code,p.name,p.unit,im.quantity,
    ib.quantity_on_hand,ib.quantity_reserved,ib.quantity_available,
    im.created_at,im.reason
  FROM public.products p
  JOIN public.inventory_movements im
    ON im.product_id=p.id AND im.warehouse_id=p_warehouse_id
   AND im.reference_id=v_batch
   AND im.movement_type='opening_balance'
   AND pg_catalog.strpos(coalesce(im.reason,''),v_marker)>0
  JOIN public.inventory_balances ib
    ON ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id
  WHERE p.organization_id=v_org AND p.status='active'
  ORDER BY p.item_code,p.id;

  GET DIAGNOSTICS v_inserted=ROW_COUNT;
  SELECT coalesce(pg_catalog.sum(l.opening_quantity),0)::numeric(15,3)
    INTO v_total
    FROM public.inventory_opening_balance_approval_lines l
   WHERE l.approval_id=v_snapshot_id;
  IF v_inserted<>114 OR v_total<>3235 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='opening baseline snapshot row count or aggregate changed during approval';
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES (
    v_org,v_actor,'inventory.opening_balance.approved','inventory_opening_balance_approval',
    v_snapshot_id,NULL,
    pg_catalog.jsonb_build_object(
      'status','approved_pending_physical_count',
      'source_marker',v_marker,'source_batch_id',v_batch,
      'warehouse_id',p_warehouse_id,'product_count',v_inserted,
      'total_opening_quantity',v_total,
      'inventory_balances_changed',false,'inventory_movements_created',0,
      'note','Owner-approved operational baseline; physical stocktake remains pending.'
    ),v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'approval_id',v_snapshot_id,'status','approved_pending_physical_count',
    'approved_at',v_now,'approved_by',v_actor,
    'product_count',v_inserted,'total_opening_quantity',v_total,
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.approve_opening_inventory_baseline(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.approve_opening_inventory_baseline(uuid) TO authenticated;

-- SOURCE: 20261116128000_organization_role_assignment_revision_guard.sql
REVOKE ALL ON FUNCTION public.set_organization_user_roles(uuid,text[]) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.set_organization_user_roles_v2(
  p_profile_id uuid,
  p_expected_roles text[],
  p_roles text[]
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_target uuid;
  v_expected_count integer;
  v_expected_unique_count integer;
  v_requested_count integer;
  v_requested_unique_count integer;
  v_expected_roles text[];
  v_current_roles text[];
  v_requested_roles text[];
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_user_roles() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='identity.roles.assign capability required';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active administrator organization is required';
  END IF;

  -- Serialize every role writer in this tenant before reading the expected snapshot.
  PERFORM 1 FROM public.organizations o WHERE o.id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='organization is unavailable';
  END IF;

  IF p_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='profile id is required';
  END IF;
  IF p_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='cannot change their own roles from this screen';
  END IF;

  IF p_expected_roles IS NULL
     OR pg_catalog.cardinality(p_expected_roles)>6
     OR pg_catalog.array_position(p_expected_roles,NULL::text) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='the expected role snapshot is invalid';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.unnest(p_expected_roles) AS requested(role)
    WHERE requested.role NOT IN ('admin','manager','staff','accountant','customer','customer_manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='the expected role snapshot contains an unsupported role';
  END IF;
  SELECT pg_catalog.count(*)::integer,
         pg_catalog.count(DISTINCT requested.role)::integer,
         coalesce(pg_catalog.array_agg(requested.role ORDER BY requested.role),ARRAY[]::text[])
    INTO v_expected_count,v_expected_unique_count,v_expected_roles
    FROM pg_catalog.unnest(p_expected_roles) AS requested(role);
  IF v_expected_count<>v_expected_unique_count THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='the expected role snapshot contains duplicate roles';
  END IF;

  IF p_roles IS NULL
     OR pg_catalog.cardinality(p_roles)<1
     OR pg_catalog.cardinality(p_roles)>6
     OR pg_catalog.array_position(p_roles,NULL::text) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='select at least one allowed role';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.unnest(p_roles) AS requested(role)
    WHERE requested.role NOT IN ('admin','manager','staff','accountant','customer','customer_manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported user role';
  END IF;
  SELECT pg_catalog.count(*)::integer,
         pg_catalog.count(DISTINCT requested.role)::integer,
         coalesce(pg_catalog.array_agg(requested.role ORDER BY requested.role),ARRAY[]::text[])
    INTO v_requested_count,v_requested_unique_count,v_requested_roles
    FROM pg_catalog.unnest(p_roles) AS requested(role);
  IF v_requested_count<>v_requested_unique_count THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='duplicate user roles are not allowed';
  END IF;
  IF pg_catalog.cardinality(v_requested_roles)>1 AND 'customer'=ANY(v_requested_roles) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer role cannot be combined with staff roles';
  END IF;

  SELECT p.id INTO v_target
    FROM public.profiles p
   WHERE p.id=p_profile_id
     AND p.organization_id=v_org
     AND p.is_active=true
     AND p.auth_user_id IS NOT NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='profile is outside the current organization or is inactive';
  END IF;

  SELECT coalesce(pg_catalog.array_agg(r.role ORDER BY r.role),ARRAY[]::text[])
    INTO v_current_roles
    FROM public.user_roles r
   WHERE r.profile_id=v_target;

  IF v_current_roles IS DISTINCT FROM v_expected_roles THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='role assignment changed since it was loaded; reload the member list and retry';
  END IF;

  IF v_current_roles=v_requested_roles THEN
    RETURN pg_catalog.jsonb_build_object(
      'profile_id',v_target,
      'roles',pg_catalog.to_jsonb(v_current_roles),
      'previous_roles',pg_catalog.to_jsonb(v_current_roles),
      'changed',false
    );
  END IF;

  -- Reuse the canonical tenant, last-admin, self-change and audit command.
  -- The organization and profile locks above remain held until it commits.
  v_result:=public.set_organization_user_roles(p_profile_id,p_roles);
  RETURN v_result || pg_catalog.jsonb_build_object(
    'previous_roles',pg_catalog.to_jsonb(v_current_roles),
    'changed',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.set_organization_user_roles_v2(uuid,text[],text[]) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_organization_user_roles_v2(uuid,text[],text[]) TO authenticated;
COMMENT ON FUNCTION public.set_organization_user_roles_v2(uuid,text[],text[]) IS
  'Admin-only tenant-scoped role assignment requiring the exact previously reviewed role snapshot; rejects stale requests with SQLSTATE 40001, preserves last-admin guards, and audits only real role changes.';

-- SOURCE: 20261116130000_inventory_scope_enforcement_v2.sql
DO $capability_catalog$
DECLARE
  v_mapping record;
  v_missing_capabilities integer;
BEGIN
  -- Cancellation is a separate warehouse-scoped command. It remains limited
  -- to the admin/manager parity of stock-count finalization, requires a reason,
  -- and may only cancel an open session.
  INSERT INTO public.authorization_capabilities (
    capability_key,domain,resource,action,sensitivity,scope_kind,
    approval_mode,separation_of_duties,state_requirements,legacy_operation_id,is_active
  ) VALUES (
    'inventory.count.cancel','inventory','stock_count','cancel','inventory','warehouse',
    'none',false,'{"requires_reason":true,"required_status":"open"}'::jsonb,NULL,true
  )
  ON CONFLICT (capability_key) DO UPDATE SET
    domain=EXCLUDED.domain,
    resource=EXCLUDED.resource,
    action=EXCLUDED.action,
    sensitivity=EXCLUDED.sensitivity,
    scope_kind=EXCLUDED.scope_kind,
    approval_mode=EXCLUDED.approval_mode,
    separation_of_duties=EXCLUDED.separation_of_duties,
    state_requirements=EXCLUDED.state_requirements,
    legacy_operation_id=NULL,
    is_active=true,
    updated_at=statement_timestamp();
  IF NOT EXISTS (SELECT 1 FROM public.authorization_capabilities WHERE capability_key='inventory.transfer.execute') THEN
-- This is a distinct V2 capability. The legacy operation identifier is
-- unique and remains bound to inventory.transfer.create only.
    INSERT INTO public.authorization_capabilities (
      capability_key,domain,resource,action,sensitivity,scope_kind,
      approval_mode,separation_of_duties,state_requirements,legacy_operation_id,is_active
    )
    SELECT
      'inventory.transfer.execute',c.domain,c.resource,'execute',c.sensitivity,'warehouse',
      'none',false,'{}'::jsonb,NULL::text,true
    FROM public.authorization_capabilities c
    WHERE c.capability_key='inventory.transfer.create';
  END IF;

  SELECT pg_catalog.count(*)::integer
    INTO v_missing_capabilities
    FROM public.authorization_capabilities
   WHERE capability_key IN (
     'inventory.read_balance','inventory.count.start','inventory.count.enter',
     'inventory.count.finalize','inventory.count.cancel','inventory.transfer.execute'
   );

  IF v_missing_capabilities<>6 THEN
    RAISE EXCEPTION 'required inventory V2 capability catalog entries are incomplete (found % of 6)',v_missing_capabilities;
  END IF;

  UPDATE public.authorization_capabilities
     SET scope_kind='warehouse',
         approval_mode='none',
         separation_of_duties=false,
         updated_at=statement_timestamp()
   WHERE capability_key IN (
     'inventory.read_balance','inventory.count.start','inventory.count.enter',
     'inventory.count.cancel','inventory.transfer.execute'
   );

  UPDATE public.authorization_capabilities
     SET scope_kind='warehouse',
         approval_mode='maker_checker',
         separation_of_duties=true,
         updated_at=statement_timestamp()
   WHERE capability_key='inventory.count.finalize';

  FOR v_mapping IN
    SELECT *
      FROM (VALUES
        ('inventory.read_balance','inventory.count.enter'),
        ('inventory.count.start','inventory.count.enter'),
        ('inventory.count.cancel','inventory.count.finalize'),
        ('inventory.transfer.execute','inventory.transfer.create')
      ) AS grants_to_copy(target_capability,source_capability)
  LOOP
    INSERT INTO public.authorization_role_capabilities (
      role,capability_key,grant_source,valid_from,expires_at
    )
    SELECT
      rc.role,
      v_mapping.target_capability,
      'legacy-role-parity:' || rc.grant_source,
      rc.valid_from,
      rc.expires_at
    FROM public.authorization_role_capabilities rc
    WHERE rc.capability_key=v_mapping.source_capability
    ON CONFLICT (role,capability_key) DO NOTHING;
  END LOOP;
END
$capability_catalog$;
DO $drop_inventory_policies$
DECLARE
  v_policy record;
BEGIN
  FOR v_policy IN
    SELECT schemaname,tablename,policyname
      FROM pg_catalog.pg_policies
     WHERE schemaname='public'
       AND tablename IN (
         'inventory_balances','inventory_movements','inventory_transfers',
         'stock_count_sessions','stock_count_lines'
       )
  LOOP
    EXECUTE format('DROP POLICY %I ON %I.%I',v_policy.policyname,v_policy.schemaname,v_policy.tablename);
  END LOOP;
END
$drop_inventory_policies$;
ALTER TABLE public.inventory_balances ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_movements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_transfers ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_count_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_count_lines ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_balances FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.inventory_movements FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.inventory_transfers FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.stock_count_sessions FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.stock_count_lines FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.inventory_balances TO authenticated;
GRANT SELECT ON TABLE public.inventory_movements TO authenticated;
GRANT SELECT ON TABLE public.inventory_transfers TO authenticated;
GRANT SELECT ON TABLE public.stock_count_sessions TO authenticated;
GRANT SELECT ON TABLE public.stock_count_lines TO authenticated;
CREATE POLICY inventory_balances_assigned_warehouse_read_v2
  ON public.inventory_balances
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
        FROM public.warehouses w
        JOIN public.products p
          ON p.id=inventory_balances.product_id
         AND p.organization_id=w.organization_id
       WHERE w.id=inventory_balances.warehouse_id
         AND w.is_active=true
         AND w.organization_id=public.current_organization_id()
         AND public.current_actor_has_capability('inventory.read_balance',w.id)
    )
  );
CREATE POLICY inventory_movements_assigned_warehouse_read_v2
  ON public.inventory_movements
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
        FROM public.warehouses w
        JOIN public.products p
          ON p.id=inventory_movements.product_id
         AND p.organization_id=w.organization_id
       WHERE w.id=inventory_movements.warehouse_id
         AND w.is_active=true
         AND w.organization_id=public.current_organization_id()
         AND public.current_actor_has_capability('inventory.read_balance',w.id)
    )
  );
CREATE POLICY inventory_transfers_assigned_warehouses_read_v2
  ON public.inventory_transfers
  FOR SELECT TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND public.current_actor_has_capability('inventory.read_balance',source_warehouse_id)
    AND public.current_actor_has_capability('inventory.read_balance',destination_warehouse_id)
  );
CREATE POLICY stock_count_sessions_assigned_warehouse_read_v2
  ON public.stock_count_sessions
  FOR SELECT TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND public.current_actor_has_capability('inventory.read_balance',warehouse_id)
  );
CREATE POLICY stock_count_lines_assigned_warehouse_read_v2
  ON public.stock_count_lines
  FOR SELECT TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND EXISTS (
      SELECT 1
        FROM public.stock_count_sessions s
       WHERE s.id=stock_count_lines.session_id
         AND s.organization_id=stock_count_lines.organization_id
         AND public.current_actor_has_capability('inventory.read_balance',s.warehouse_id)
    )
  );
ALTER TABLE public.stock_count_lines
  ADD COLUMN IF NOT EXISTS counted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
CREATE OR REPLACE FUNCTION public.guard_stock_count_session_authorization_v2()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor_profile_id uuid;
  v_organization_id uuid;
  v_resource_decision jsonb;
  v_other_counter boolean;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='authenticated stock-count operator required';
  END IF;

  SELECT p.id,p.organization_id
    INTO v_actor_profile_id,v_organization_id
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active=true
     AND p.organization_id IS NOT NULL
   ORDER BY p.created_at,p.id
   LIMIT 1;

  IF v_actor_profile_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization membership required for stock counts';
  END IF;

  IF TG_OP='INSERT' THEN
    IF NEW.organization_id IS DISTINCT FROM v_organization_id
       OR NEW.started_by IS DISTINCT FROM v_actor_profile_id
       OR NEW.status IS DISTINCT FROM 'open'
       OR NOT EXISTS (
         SELECT 1 FROM public.warehouses w
          WHERE w.id=NEW.warehouse_id
            AND w.organization_id=v_organization_id
            AND w.is_active=true
       )
       OR NOT public.current_actor_has_capability('inventory.count.start',NEW.warehouse_id) THEN
      RAISE EXCEPTION USING
        ERRCODE='42501',
        MESSAGE='inventory.count.start and an assigned active warehouse are required';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.warehouse_id IS DISTINCT FROM OLD.warehouse_id
     OR NEW.started_by IS DISTINCT FROM OLD.started_by THEN
    RAISE EXCEPTION USING
      ERRCODE='42501',
      MESSAGE='stock-count organization, warehouse and maker identity are immutable';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF OLD.status IS DISTINCT FROM 'open' THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only an open stock count can change state';
    END IF;

    IF NEW.status='completed' THEN
      v_resource_decision:=public.current_authorization_decision(
        'inventory.count.finalize',NEW.warehouse_id
      );
      IF v_resource_decision->>'decision' IS DISTINCT FROM 'REQUIRES_APPROVAL'
         OR (v_resource_decision->>'separation_of_duties')::boolean IS DISTINCT FROM true
         OR v_actor_profile_id=OLD.started_by THEN
        RAISE EXCEPTION USING
          ERRCODE='42501',
          MESSAGE='stock-count finalization requires an independent maker-checker reviewer';
      END IF;

      SELECT EXISTS (
        SELECT 1
          FROM public.stock_count_lines l
         WHERE l.session_id=OLD.id
           AND l.counted_quantity IS NOT NULL
           AND (l.counted_by IS NULL OR l.counted_by=v_actor_profile_id)
      ) INTO v_other_counter;

      IF v_other_counter THEN
        RAISE EXCEPTION USING
          ERRCODE='42501',
          MESSAGE='stock-count reviewer must differ from every person who entered a counted quantity';
      END IF;
    ELSIF lower(NEW.status) IN ('cancelled','canceled') THEN
      IF NOT public.current_actor_has_capability('inventory.count.cancel',NEW.warehouse_id) THEN
        RAISE EXCEPTION USING
          ERRCODE='42501',
          MESSAGE='inventory.count.cancel capability and assigned warehouse are required';
      END IF;
    ELSE
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='unsupported stock-count state transition';
    END IF;
  END IF;

  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.guard_stock_count_session_authorization_v2() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS stock_count_session_authorization_v2 ON public.stock_count_sessions;
CREATE TRIGGER stock_count_session_authorization_v2
  BEFORE INSERT OR UPDATE ON public.stock_count_sessions
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_stock_count_session_authorization_v2();
CREATE OR REPLACE FUNCTION public.guard_stock_count_line_authorization_v2()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor_profile_id uuid;
  v_organization_id uuid;
  v_session_organization_id uuid;
  v_warehouse_id uuid;
  v_session_status text;
BEGIN
  IF TG_OP='DELETE' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='stock-count line history cannot be deleted';
  END IF;

  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='authenticated stock-count operator required';
  END IF;

  SELECT p.id,p.organization_id
    INTO v_actor_profile_id,v_organization_id
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active=true
   ORDER BY p.created_at,p.id
   LIMIT 1;

  SELECT s.organization_id,s.warehouse_id,s.status
    INTO v_session_organization_id,v_warehouse_id,v_session_status
    FROM public.stock_count_sessions s
   WHERE s.id=NEW.session_id
   FOR UPDATE;

  IF v_actor_profile_id IS NULL
     OR v_organization_id IS NULL
     OR v_session_organization_id IS DISTINCT FROM v_organization_id
     OR NEW.organization_id IS DISTINCT FROM v_session_organization_id
     OR v_session_status IS DISTINCT FROM 'open' THEN
    RAISE EXCEPTION USING
      ERRCODE='42501',
      MESSAGE='stock-count line must belong to an open session in the active organization';
  END IF;

  IF TG_OP='INSERT' THEN
    IF NOT public.current_actor_has_capability('inventory.count.start',v_warehouse_id) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory.count.start capability required to create stock-count snapshot lines';
    END IF;
    IF NEW.counted_quantity IS NULL THEN
      NEW.counted_by:=NULL;
    ELSE
      IF NOT public.current_actor_has_capability('inventory.count.enter',v_warehouse_id) THEN
        RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory.count.enter capability required';
      END IF;
      NEW.counted_by:=v_actor_profile_id;
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.session_id IS DISTINCT FROM OLD.session_id
     OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.product_id IS DISTINCT FROM OLD.product_id THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='stock-count line identity is immutable';
  END IF;

  IF NOT public.current_actor_has_capability('inventory.count.enter',v_warehouse_id) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory.count.enter capability and assigned warehouse are required';
  END IF;

  IF NEW.counted_quantity IS DISTINCT FROM OLD.counted_quantity THEN
    NEW.counted_by:=v_actor_profile_id;
  ELSE
    NEW.counted_by:=OLD.counted_by;
  END IF;

  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.guard_stock_count_line_authorization_v2() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS stock_count_line_authorization_v2 ON public.stock_count_lines;
CREATE TRIGGER stock_count_line_authorization_v2
  BEFORE INSERT OR UPDATE OR DELETE ON public.stock_count_lines
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_stock_count_line_authorization_v2();
CREATE OR REPLACE FUNCTION public.assert_inventory_transfer_scope_v2(
  p_source_warehouse_id uuid,
  p_destination_warehouse_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor_profile_id uuid;
  v_organization_id uuid;
BEGIN
  IF auth.uid() IS NULL
     OR p_source_warehouse_id IS NULL
     OR p_destination_warehouse_id IS NULL
     OR p_source_warehouse_id=p_destination_warehouse_id THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='a distinct source and destination warehouse are required';
  END IF;

  SELECT p.id,p.organization_id
    INTO v_actor_profile_id,v_organization_id
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.auth_user_id=auth.uid()
     AND p.is_active=true
   ORDER BY p.created_at,p.id
   LIMIT 1;

  IF v_actor_profile_id IS NULL OR v_organization_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.warehouses w
        WHERE w.id=p_source_warehouse_id AND w.organization_id=v_organization_id AND w.is_active=true
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.warehouses w
        WHERE w.id=p_destination_warehouse_id AND w.organization_id=v_organization_id AND w.is_active=true
     )
     OR NOT public.current_actor_has_capability('inventory.transfer.execute',p_source_warehouse_id)
     OR NOT public.current_actor_has_capability('inventory.transfer.execute',p_destination_warehouse_id) THEN
    RAISE EXCEPTION USING
      ERRCODE='42501',
      MESSAGE='inventory.transfer.execute capability and assignments to both warehouses are required';
  END IF;
END
$function$;
REVOKE ALL ON FUNCTION public.assert_inventory_transfer_scope_v2(uuid,uuid) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_inventory_transfer_scope_v2()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_organization_id uuid;
BEGIN
  IF TG_OP='UPDATE'
     AND (
       NEW.organization_id IS DISTINCT FROM OLD.organization_id
       OR NEW.source_warehouse_id IS DISTINCT FROM OLD.source_warehouse_id
       OR NEW.destination_warehouse_id IS DISTINCT FROM OLD.destination_warehouse_id
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='transfer tenant and warehouse endpoints are immutable';
  END IF;

  v_organization_id:=public.current_organization_id();
  IF v_organization_id IS NULL OR NEW.organization_id IS DISTINCT FROM v_organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory transfer must belong to the active organization';
  END IF;

  PERFORM public.assert_inventory_transfer_scope_v2(
    NEW.source_warehouse_id,NEW.destination_warehouse_id
  );
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.guard_inventory_transfer_scope_v2() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS inventory_transfer_scope_v2 ON public.inventory_transfers;
CREATE TRIGGER inventory_transfer_scope_v2
  BEFORE INSERT OR UPDATE ON public.inventory_transfers
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_inventory_transfer_scope_v2();
DO $transfer_rpc_guards$
DECLARE
  v_function record;
  v_source_arg text;
  v_destination_arg text;
  v_definition text;
  v_begin_position integer;
BEGIN
  FOR v_function IN
    SELECT p.oid,p.proname,p.proargnames
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
     WHERE n.nspname='public'
       AND p.proname IN ('transfer_inventory','transfer_inventory_batch')
  LOOP
    SELECT arg_name
      INTO v_source_arg
      FROM unnest(v_function.proargnames) WITH ORDINALITY AS args(arg_name,ordinality)
     WHERE arg_name ~* '(source|from).*warehouse|warehouse.*(source|from)'
     ORDER BY ordinality
     LIMIT 1;

    SELECT arg_name
      INTO v_destination_arg
      FROM unnest(v_function.proargnames) WITH ORDINALITY AS args(arg_name,ordinality)
     WHERE arg_name ~* '(destination|dest|to).*warehouse|warehouse.*(destination|dest|to)'
     ORDER BY ordinality
     LIMIT 1;

    IF v_source_arg IS NULL OR v_destination_arg IS NULL THEN
      RAISE EXCEPTION 'cannot identify source/destination warehouse parameters for public.%',v_function.proname;
    END IF;

    v_definition:=pg_catalog.pg_get_functiondef(v_function.oid);
    v_begin_position:=pg_catalog.strpos(v_definition,E'\nBEGIN\n');
    IF v_begin_position=0 THEN
      RAISE EXCEPTION 'cannot locate executable body for public.%',v_function.proname;
    END IF;

    -- Replace the BEGIN delimiter using ordinary substr concatenation.
    -- OVERLAY's PLACING syntax is a SQL special form and cannot be invoked as
    -- pg_catalog.overlay(... PLACING ...), which fails during migration parse.
    v_definition:=
      pg_catalog.substr(v_definition,1,v_begin_position-1)
      || E'\nBEGIN\n  PERFORM public.assert_inventory_transfer_scope_v2('
         || pg_catalog.quote_ident(v_source_arg) || ','
         || pg_catalog.quote_ident(v_destination_arg) || E');\n'
      || pg_catalog.substr(
           v_definition,
           v_begin_position+pg_catalog.length(E'\nBEGIN\n')
         );
    EXECUTE v_definition;
  END LOOP;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname='transfer_inventory'
  ) OR NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname='transfer_inventory_batch'
  ) THEN
    RAISE EXCEPTION 'both single and batch inventory transfer RPCs must exist';
  END IF;
END
$transfer_rpc_guards$;
DO $transfer_history_scope$
DECLARE
  v_oid oid;
  v_definition text;
  v_legacy_predicate text:='WHERE t.organization_id = v_org';
  v_scoped_predicate text:=
    'WHERE t.organization_id = v_org'
    || ' AND public.current_actor_has_capability(''inventory.read_balance'',t.source_warehouse_id)'
    || ' AND public.current_actor_has_capability(''inventory.read_balance'',t.destination_warehouse_id)';
BEGIN
  SELECT p.oid INTO v_oid
    FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
   WHERE n.nspname='public' AND p.proname='list_inventory_transfer_history';
  IF v_oid IS NULL THEN
    RAISE EXCEPTION 'inventory transfer history RPC is missing';
  END IF;
  v_definition:=pg_catalog.pg_get_functiondef(v_oid);
  IF pg_catalog.strpos(v_definition,v_legacy_predicate)=0 THEN
    RAISE EXCEPTION 'inventory transfer history tenant predicate changed; refusing an unscoped SECURITY DEFINER reader';
  END IF;
  v_definition:=pg_catalog.replace(v_definition,v_legacy_predicate,v_scoped_predicate);
  EXECUTE v_definition;
END
$transfer_history_scope$;
COMMENT ON FUNCTION public.assert_inventory_transfer_scope_v2(uuid,uuid) IS
  'Validates current member assignments to both active warehouses before transfer execution and persisted transfer writes.';
COMMENT ON FUNCTION public.guard_stock_count_session_authorization_v2() IS
  'Enforces warehouse-scoped stock-count start/cancel and independent maker-checker finalization at the database boundary.';
COMMENT ON FUNCTION public.guard_stock_count_line_authorization_v2() IS
  'Attributes every counted quantity to the authenticated profile and prevents line mutation outside an open assigned warehouse session.';

-- SOURCE: 20261116140000_pricing_rules_authorization_v2.sql
CREATE OR REPLACE FUNCTION public.can_manage_pricing()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT auth.uid() IS NOT NULL
     AND public.current_profile_id() IS NOT NULL
     AND public.current_actor_has_capability('pricing.edit_draft');
$function$;
REVOKE ALL ON FUNCTION public.can_manage_pricing() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.can_manage_pricing() TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_pricing_rule_governance()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_can_edit boolean := coalesce(public.current_actor_has_capability('pricing.edit_draft'),false);
  v_can_propose boolean := coalesce(public.current_actor_has_capability('pricing.propose'),false);
  v_governance_rpc boolean := false;
  v_price_fields_changed boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='A live authenticated pricing identity is required';
  END IF;

  IF TG_OP='INSERT' THEN
    IF NOT (v_can_edit OR v_can_propose) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='pricing.propose or pricing.edit_draft capability required';
    END IF;
    IF NEW.approved_by IS NOT NULL OR NEW.approved_at IS NOT NULL OR NEW.approval_note IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='pricing approval state can only be changed through the governed approval RPC';
    END IF;
    NEW.submitted_by := v_actor;
    IF NOT v_can_edit THEN
      NEW.requires_approval := true;
    END IF;
    RETURN NEW;
  END IF;

  SELECT EXISTS (
    SELECT 1
      FROM public.pricing_rule_approval_context c
     WHERE c.transaction_id=pg_catalog.txid_current()
       AND c.rule_id=OLD.id
       AND c.actor_id=v_actor
  ) INTO v_governance_rpc;
  IF v_governance_rpc THEN
    RETURN NEW;
  END IF;

  IF NEW.submitted_by IS DISTINCT FROM OLD.submitted_by THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='pricing submitter is server-managed';
  END IF;
  IF NEW.approved_by IS DISTINCT FROM OLD.approved_by
     OR NEW.approved_at IS DISTINCT FROM OLD.approved_at
     OR NEW.approval_note IS DISTINCT FROM OLD.approval_note THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='pricing approval state can only be changed through the governed approval RPC';
  END IF;
  IF NEW.requires_approval IS DISTINCT FROM OLD.requires_approval THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='requires_approval can only be changed by the governed creation path';
  END IF;

  v_price_fields_changed :=
       NEW.name IS DISTINCT FROM OLD.name
    OR NEW.scope_type IS DISTINCT FROM OLD.scope_type
    OR NEW.scope_value IS DISTINCT FROM OLD.scope_value
    OR NEW.base_type IS DISTINCT FROM OLD.base_type
    OR NEW.base_source IS DISTINCT FROM OLD.base_source
    OR NEW.adjustment_type IS DISTINCT FROM OLD.adjustment_type
    OR NEW.calculation_method IS DISTINCT FROM OLD.calculation_method
    OR NEW.adjustment_value IS DISTINCT FROM OLD.adjustment_value
    OR NEW.target_tier IS DISTINCT FROM OLD.target_tier
    OR NEW.min_quantity IS DISTINCT FROM OLD.min_quantity
    OR NEW.min_price IS DISTINCT FROM OLD.min_price
    OR NEW.max_price IS DISTINCT FROM OLD.max_price
    OR NEW.priority IS DISTINCT FROM OLD.priority
    OR NEW.effective_from IS DISTINCT FROM OLD.effective_from
    OR NEW.effective_until IS DISTINCT FROM OLD.effective_until
    OR NEW.is_active IS DISTINCT FROM OLD.is_active;

  IF v_price_fields_changed THEN
    IF NOT v_can_edit THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='pricing.edit_draft capability required to edit an existing pricing rule';
    END IF;
    IF OLD.requires_approval AND NOT (
      OLD.approved_at IS NOT NULL
      AND NEW.is_active IS DISTINCT FROM OLD.is_active
      AND NEW.name IS NOT DISTINCT FROM OLD.name
      AND NEW.scope_type IS NOT DISTINCT FROM OLD.scope_type
      AND NEW.scope_value IS NOT DISTINCT FROM OLD.scope_value
      AND NEW.base_type IS NOT DISTINCT FROM OLD.base_type
      AND NEW.base_source IS NOT DISTINCT FROM OLD.base_source
      AND NEW.adjustment_type IS NOT DISTINCT FROM OLD.adjustment_type
      AND NEW.calculation_method IS NOT DISTINCT FROM OLD.calculation_method
      AND NEW.adjustment_value IS NOT DISTINCT FROM OLD.adjustment_value
      AND NEW.target_tier IS NOT DISTINCT FROM OLD.target_tier
      AND NEW.min_quantity IS NOT DISTINCT FROM OLD.min_quantity
      AND NEW.min_price IS NOT DISTINCT FROM OLD.min_price
      AND NEW.max_price IS NOT DISTINCT FROM OLD.max_price
      AND NEW.priority IS NOT DISTINCT FROM OLD.priority
      AND NEW.effective_from IS NOT DISTINCT FROM OLD.effective_from
      AND NEW.effective_until IS NOT DISTINCT FROM OLD.effective_until
    ) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='approval-governed pricing rules cannot be edited; submit a new pricing rule version';
    END IF;
    NEW.version := greatest(coalesce(NEW.version,OLD.version),OLD.version+1);
    NEW.updated_at := pg_catalog.now();
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_pricing_rule_governance() FROM PUBLIC,anon,authenticated;
DROP POLICY IF EXISTS tenant_insert_pricing_rules ON public.pricing_rules;
CREATE POLICY tenant_insert_pricing_rules
  ON public.pricing_rules
  FOR INSERT TO authenticated
  WITH CHECK (
    organization_id=(SELECT p.organization_id
      FROM public.profiles p
     WHERE p.id=public.current_profile_id()
       AND p.auth_user_id=auth.uid()
       AND p.is_active)
    AND (
      public.current_actor_has_capability('pricing.propose')
      OR public.current_actor_has_capability('pricing.edit_draft')
    )
  );
DROP POLICY IF EXISTS tenant_update_pricing_rules ON public.pricing_rules;
CREATE POLICY tenant_update_pricing_rules
  ON public.pricing_rules
  FOR UPDATE TO authenticated
  USING (
    organization_id=(SELECT p.organization_id
      FROM public.profiles p
     WHERE p.id=public.current_profile_id()
       AND p.auth_user_id=auth.uid()
       AND p.is_active)
    AND public.current_actor_has_capability('pricing.edit_draft')
  )
  WITH CHECK (
    organization_id=(SELECT p.organization_id
      FROM public.profiles p
     WHERE p.id=public.current_profile_id()
       AND p.auth_user_id=auth.uid()
       AND p.is_active)
    AND public.current_actor_has_capability('pricing.edit_draft')
  );
CREATE OR REPLACE FUNCTION public.approve_pricing_rule(p_rule_id uuid,p_approval_note text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_rule public.pricing_rules%ROWTYPE;
  v_note text := pg_catalog.left(pg_catalog.btrim(coalesce(p_approval_note,'')),1000);
  v_txid bigint := pg_catalog.txid_current();
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL
     OR NOT public.current_actor_has_capability('pricing.approve') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='pricing.approve capability and a live administrator/manager session are required';
  END IF;
  IF v_note IS NULL OR pg_catalog.length(v_note)<3 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='approval rationale is required';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active pricing approver organization required';
  END IF;
  SELECT r.* INTO v_rule
    FROM public.pricing_rules r
   WHERE r.id=p_rule_id AND r.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='pricing rule not found in active organization';
  END IF;
  IF v_rule.manually_locked THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='manually locked pricing rules cannot be approved';
  END IF;
  IF v_rule.approved_at IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'id',v_rule.id,'approved',true,'already_approved',true,
      'approved_at',v_rule.approved_at,'approval_note',v_rule.approval_note,'version',v_rule.version
    );
  END IF;
  IF NOT v_rule.requires_approval THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='pricing rule does not require approval';
  END IF;
  IF v_rule.submitted_by IS NOT DISTINCT FROM v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='pricing approval must be performed by someone other than the submitter';
  END IF;

  INSERT INTO public.pricing_rule_approval_context(transaction_id,rule_id,actor_id)
  VALUES(v_txid,v_rule.id,v_actor);
  UPDATE public.pricing_rules
     SET approved_by=v_actor,approved_at=pg_catalog.now(),approval_note=v_note
   WHERE id=v_rule.id AND organization_id=v_org
   RETURNING * INTO v_rule;
  DELETE FROM public.pricing_rule_approval_context
   WHERE transaction_id=v_txid AND rule_id=v_rule.id AND actor_id=v_actor;

  RETURN pg_catalog.jsonb_build_object(
    'id',v_rule.id,'approved',true,'already_approved',false,
    'approved_by',v_rule.approved_by,'approved_at',v_rule.approved_at,
    'approval_note',v_rule.approval_note,'version',v_rule.version
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.approve_pricing_rule(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.approve_pricing_rule(uuid,text) TO authenticated;
COMMENT ON FUNCTION public.can_manage_pricing() IS
  'Returns the active server Authorization V2 pricing.edit_draft decision; role names alone do not grant pricing management.';
COMMENT ON FUNCTION public.guard_pricing_rule_governance() IS
  'Enforces V2 pricing.propose/pricing.edit_draft decisions, server-attributed submitter identity, and protected maker-checker approval metadata.';
COMMENT ON FUNCTION public.approve_pricing_rule(uuid,text) IS
  'Requires pricing.approve, a live organization member, an independent approver, an explicit rationale, row locking and append-only audit through the pricing rule mutation trigger.';

-- SOURCE: 20261116145000_finance_journal_capability_catalog_prerequisites.sql
INSERT INTO public.authorization_capabilities (
  capability_key, domain, resource, action, sensitivity, scope_kind,
  approval_mode, separation_of_duties, state_requirements, legacy_operation_id
)
VALUES
  ('finance.journal.create_draft','finance','journal_entry','create_draft','financial','organization',
   'none',false,'{"creates_status":"draft"}'::jsonb,NULL),
  ('finance.journal.post','finance','journal_entry','post','financial','organization',
   'maker_checker',true,'{"required_status":"draft"}'::jsonb,NULL),
  ('finance.journal.reverse','finance','journal_entry','reverse','financial','organization',
   'maker_checker',true,'{"requires_posted_source_and_reason":true}'::jsonb,NULL)
ON CONFLICT (capability_key) DO NOTHING;

-- SOURCE: 20261116150000_finance_journal_maker_checker_v2.sql
DO $finance_journal_capability_contract$
DECLARE v_count integer;
BEGIN
  SELECT count(*) INTO v_count FROM public.authorization_capabilities
   WHERE capability_key IN ('finance.journal.create_draft','finance.journal.post','finance.journal.reverse')
     AND is_active=true;
  IF v_count<>3 THEN
    RAISE EXCEPTION 'required finance journal V2 capabilities are missing or inactive';
  END IF;
  UPDATE public.authorization_capabilities
     SET scope_kind='organization',approval_mode='none',separation_of_duties=false,
         state_requirements=state_requirements || '{"creates_status":"draft"}'::jsonb,
         updated_at=statement_timestamp()
   WHERE capability_key='finance.journal.create_draft';
  UPDATE public.authorization_capabilities
     SET scope_kind='organization',approval_mode='maker_checker',separation_of_duties=true,
         state_requirements=state_requirements || '{"required_status":"draft","reviewer_must_differ_from_creator":true}'::jsonb,
         updated_at=statement_timestamp()
   WHERE capability_key='finance.journal.post';
  UPDATE public.authorization_capabilities
     SET scope_kind='organization',approval_mode='maker_checker',separation_of_duties=true,
         state_requirements=state_requirements || '{"requires_posted_source_and_reason":true,"reviewer_must_differ_from_original_creator_and_poster":true}'::jsonb,
         updated_at=statement_timestamp()
   WHERE capability_key='finance.journal.reverse';
END
$finance_journal_capability_contract$;
INSERT INTO public.authorization_role_capabilities(role,capability_key,grant_source,valid_from,expires_at)
SELECT rc.role,'finance.journal.create_draft','command-parity:finance.workspace.manage',rc.valid_from,rc.expires_at
  FROM public.authorization_role_capabilities rc
 WHERE rc.capability_key='finance.workspace.manage'
   AND rc.role IN ('admin','manager','accountant')
ON CONFLICT(role,capability_key) DO NOTHING;
INSERT INTO public.authorization_role_capabilities(role,capability_key,grant_source,valid_from,expires_at)
SELECT rc.role,'finance.journal.post','command-parity:finance.workspace.manage',rc.valid_from,rc.expires_at
  FROM public.authorization_role_capabilities rc
 WHERE rc.capability_key='finance.workspace.manage'
   AND rc.role IN ('admin','manager','accountant')
ON CONFLICT(role,capability_key) DO NOTHING;
INSERT INTO public.authorization_role_capabilities(role,capability_key,grant_source,valid_from,expires_at)
SELECT rc.role,'finance.journal.reverse','command-parity:finance.workspace.manage',rc.valid_from,rc.expires_at
  FROM public.authorization_role_capabilities rc
 WHERE rc.capability_key='finance.workspace.manage'
   AND rc.role IN ('admin','manager')
ON CONFLICT(role,capability_key) DO NOTHING;
CREATE OR REPLACE FUNCTION public.guard_accounting_journal_entry_create_authorization_v2()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_organization_id uuid;
BEGIN
  -- Trusted service-role/background work has no authenticated profile identity.
  -- Authenticated user flows always prove creator, tenant and command capability.
  IF auth.uid() IS NULL THEN
    RETURN NEW;
  END IF;
  SELECT p.organization_id INTO v_organization_id
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true
   LIMIT 1;
  IF v_actor IS NULL OR v_organization_id IS NULL
     OR NEW.organization_id IS DISTINCT FROM v_organization_id
     OR NEW.created_by_profile_id IS DISTINCT FROM v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='journal creator must be the active profile in the current organization';
  END IF;
  IF NOT public.current_actor_has_capability('finance.journal.create_draft') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='finance.journal.create_draft capability required';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_accounting_journal_entry_create_authorization_v2() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS accounting_journal_entry_create_authorization_v2 ON public.accounting_journal_entries;
CREATE TRIGGER accounting_journal_entry_create_authorization_v2
BEFORE INSERT ON public.accounting_journal_entries
FOR EACH ROW EXECUTE FUNCTION public.guard_accounting_journal_entry_create_authorization_v2();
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
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_actor_has_capability('finance.journal.post') THEN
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
  IF v_entry.created_by_profile_id IS NULL
     OR v_entry.created_by_profile_id IS NOT DISTINCT FROM v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='journal posting requires an independent checker different from the journal creator';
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
REVOKE ALL ON FUNCTION public.post_general_journal_entry(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.post_general_journal_entry(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.reverse_general_journal_entry(
  p_entry_id uuid,
  p_reason text,
  p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
  v_fingerprint text;
  v_original public.accounting_journal_entries%ROWTYPE;
  v_reversal public.accounting_journal_entries%ROWTYPE;
  v_existing public.accounting_journal_reversals%ROWTYPE;
  v_link public.accounting_journal_reversals%ROWTYPE;
  v_line_count integer;
  v_debit_total numeric(18,2);
  v_credit_total numeric(18,2);
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('finance.journal.reverse') THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'administrator or manager permission required to reverse a posted journal entry';
  END IF;
  IF p_entry_id IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(v_reason) NOT BETWEEN 5 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'journal entry, idempotency key and a reversal reason between 5 and 500 characters are required';
  END IF;

  v_fingerprint := pg_catalog.md5(pg_catalog.jsonb_build_object(
    'original_journal_entry_id', p_entry_id,
    'reason', v_reason
  )::text);

  -- Serialize same-key retries even when two independent authenticated sessions race.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':' || p_idempotency_key::text, 0)
  );

  SELECT r.* INTO v_existing
    FROM public.accounting_journal_reversals r
   WHERE r.organization_id = v_org
     AND r.idempotency_key = p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.original_journal_entry_id IS DISTINCT FROM p_entry_id
       OR v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'idempotency key payload conflict';
    END IF;
    SELECT e.* INTO v_reversal
      FROM public.accounting_journal_entries e
     WHERE e.organization_id = v_org
       AND e.id = v_existing.reversal_journal_entry_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'reversal result could not be resolved; safely retry the same request';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'original_journal_entry_id', v_existing.original_journal_entry_id,
      'reversal_journal_entry_id', v_reversal.id,
      'entry_number', v_reversal.entry_number::text,
      'status', v_reversal.status,
      'replayed', true
    );
  END IF;

  SELECT e.* INTO v_original
    FROM public.accounting_journal_entries e
   WHERE e.organization_id = v_org
     AND e.id = p_entry_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'journal entry not found in this organization';
  END IF;
  IF v_original.status <> 'posted' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'only posted journal entries can be reversed';
  END IF;
  IF v_original.created_by_profile_id IS NULL
     OR v_original.created_by_profile_id IS NOT DISTINCT FROM v_actor
     OR v_original.posted_by_profile_id IS NULL
     OR v_original.posted_by_profile_id IS NOT DISTINCT FROM v_actor THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'journal reversal requires an independent reviewer different from the original creator and poster';
  END IF;
  IF v_original.source_type NOT IN ('manual', 'adjustment') THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'source-linked entries must use their source-specific reversal workflow';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.accounting_journal_reversals r
     WHERE r.organization_id = v_org
       AND r.reversal_journal_entry_id = v_original.id
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'a reversal journal cannot itself be reversed by this command';
  END IF;
  SELECT r.* INTO v_link
    FROM public.accounting_journal_reversals r
   WHERE r.organization_id = v_org
     AND r.original_journal_entry_id = v_original.id
   FOR UPDATE;
  IF FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'original journal entry already has a reversal';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.accounting_journal_entries e
     WHERE e.organization_id = v_org
       AND e.idempotency_key = p_idempotency_key
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'idempotency key is already used by another journal operation';
  END IF;

  SELECT pg_catalog.count(*)::integer,
         coalesce(pg_catalog.sum(l.debit), 0)::numeric(18,2),
         coalesce(pg_catalog.sum(l.credit), 0)::numeric(18,2)
    INTO v_line_count, v_debit_total, v_credit_total
    FROM public.accounting_journal_lines l
   WHERE l.organization_id = v_org
     AND l.journal_entry_id = v_original.id;
  IF v_line_count < 2 OR v_debit_total <= 0 OR v_debit_total <> v_credit_total THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'posted journal has no complete balanced line set to reverse';
  END IF;

  INSERT INTO public.accounting_journal_entries(
    organization_id, entry_date, description, source_type, source_reference,
    status, idempotency_key, payload_fingerprint, created_by_profile_id
  ) VALUES (
    v_org, CURRENT_DATE,
    'عكس قيد اليومية رقم ' || v_original.entry_number::text,
    'adjustment', v_original.id::text,
    'draft', p_idempotency_key, v_fingerprint, v_actor
  ) RETURNING * INTO v_reversal;

  INSERT INTO public.accounting_journal_lines(
    organization_id, journal_entry_id, line_number, account_id, debit, credit, memo
  )
  SELECT l.organization_id, v_reversal.id, l.line_number, l.account_id,
         l.credit, l.debit,
         pg_catalog.left('عكس: ' || coalesce(l.memo, ''), 300)
    FROM public.accounting_journal_lines l
   WHERE l.organization_id = v_org
     AND l.journal_entry_id = v_original.id
   ORDER BY l.line_number;

  INSERT INTO public.accounting_journal_reversals(
    organization_id, original_journal_entry_id, reversal_journal_entry_id,
    reason, idempotency_key, payload_fingerprint, created_by_profile_id
  ) VALUES (
    v_org, v_original.id, v_reversal.id, v_reason,
    p_idempotency_key, v_fingerprint, v_actor
  ) RETURNING * INTO v_link;

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_actor, 'accounting.journal_reversal_draft_created',
    'accounting_journal_reversal', v_link.id,
    pg_catalog.jsonb_build_object(
      'original_journal_entry_id', v_original.id,
      'original_entry_number', v_original.entry_number::text,
      'status', v_original.status
    ),
    pg_catalog.jsonb_build_object(
      'reversal_journal_entry_id', v_reversal.id,
      'reversal_entry_number', v_reversal.entry_number::text,
      'status', v_reversal.status,
      'reason', v_reason,
      'debit_total', v_debit_total::text,
      'credit_total', v_credit_total::text
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'original_journal_entry_id', v_original.id,
    'reversal_journal_entry_id', v_reversal.id,
    'entry_number', v_reversal.entry_number::text,
    'status', v_reversal.status,
    'replayed', false
  );
END;
$$;
REVOKE ALL ON FUNCTION public.reverse_general_journal_entry(uuid,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.reverse_general_journal_entry(uuid,text,uuid) TO authenticated;
COMMENT ON FUNCTION public.guard_accounting_journal_entry_create_authorization_v2() IS
  'Authenticated journal drafts require a same-tenant server-attributed creator and finance.journal.create_draft. Trusted no-session backend jobs remain separately bounded by their service credentials.';
COMMENT ON FUNCTION public.post_general_journal_entry(uuid) IS
  'Requires finance.journal.post, a balanced draft and a poster distinct from its server-attributed creator; successful posting remains append-only audited and replay-safe.';
COMMENT ON FUNCTION public.reverse_general_journal_entry(uuid,text,uuid) IS
  'Requires finance.journal.reverse; reversal creator must differ from the original creator and poster; the new reversal journal must then be posted by another actor.';

-- SOURCE: 20261116151000_price_grid_v2_actual_price_tables_fix.sql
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
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR v_profile_id IS NULL
     OR NOT public.current_actor_has_capability('pricing.edit_draft') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='Price grid updates require pricing.edit_draft capability in the active organization';
  END IF;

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
REVOKE ALL ON FUNCTION public.save_product_price_grid(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_product_price_grid(jsonb) TO authenticated;
COMMENT ON FUNCTION public.save_product_price_grid(jsonb) IS
  'Atomic tenant-bound price-grid write over products.base_price and product_prices tier rows. Uses optimistic snapshots, row locks, all-or-nothing rollback, active pricing.edit_draft capability and append-only audit.';

-- SOURCE: 20261116152000_cash_expense_reversal_maker_checker.sql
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
      WHERE rp.organization_id=OLD.organization_id AND rp.source_id=OLD.id AND rp.posting_kind='reversal'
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
      'cash-expense-reversal:'||OLD.id::text,'draft',v_reversal_key,v_reversal_fingerprint,v_actor,NULL,NULL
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
    VALUES (OLD.organization_id,v_actor,'accounting.cash_expense_journal_reversal_draft_created','cash_expense',OLD.id,
      pg_catalog.jsonb_build_object('journal_entry_id',v_original.journal_entry_id,'status','posted','amount',v_expense.amount::text),
      pg_catalog.jsonb_build_object('reversal_entry_id',v_reversal.id,'reversal_entry_number',v_reversal.entry_number::text,
        'status','draft','reason',v_reason));
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.accounting_handle_cash_expense_void() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS accounting_cash_expense_void_journal_guard ON public.cash_expenses;
CREATE TRIGGER accounting_cash_expense_void_journal_guard
BEFORE UPDATE OF status ON public.cash_expenses
FOR EACH ROW EXECUTE FUNCTION public.accounting_handle_cash_expense_void();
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
       sp.organization_id,sp.source_id,sp.journal_entry_id,je.status AS reversal_status,
       je.entry_number AS reversal_entry_number,
       (je.status='draft'
        AND je.created_by_profile_id IS DISTINCT FROM v_actor
        AND original.created_by_profile_id IS DISTINCT FROM v_actor
        AND original.posted_by_profile_id IS DISTINCT FROM v_actor
        AND public.current_actor_has_capability('finance.journal.post')) AS reversal_can_post
     FROM public.accounting_source_postings sp
     JOIN public.accounting_journal_entries je
       ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
     JOIN LATERAL (
       SELECT oe.created_by_profile_id,oe.posted_by_profile_id
         FROM public.accounting_source_postings original_link
         JOIN public.accounting_journal_entries oe
           ON oe.id=original_link.journal_entry_id AND oe.organization_id=original_link.organization_id
        WHERE original_link.organization_id=sp.organization_id
          AND original_link.source_type='cash_expense'
          AND original_link.source_id=sp.source_id
          AND original_link.posting_kind='original'
        ORDER BY original_link.created_at DESC,original_link.id DESC LIMIT 1
     ) original ON true
     WHERE sp.organization_id=v_org AND sp.source_type='cash_expense' AND sp.posting_kind='reversal'
     ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  ), filtered AS (
    SELECT e.id,e.expense_number,e.category,e.description,e.amount,e.currency,e.payment_method,e.reference,
           e.expense_date,e.status AS source_status,e.created_at,
           o.journal_entry_id,o.journal_status,o.entry_number AS journal_entry_number,
           o.expense_account_id,o.settlement_account_id,
           r.journal_entry_id AS reversal_entry_id,r.reversal_status,r.reversal_entry_number,r.reversal_can_post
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
       sp.organization_id,sp.source_id,sp.journal_entry_id,je.status AS reversal_status,
       je.entry_number AS reversal_entry_number,
       (je.status='draft'
        AND je.created_by_profile_id IS DISTINCT FROM v_actor
        AND original.created_by_profile_id IS DISTINCT FROM v_actor
        AND original.posted_by_profile_id IS DISTINCT FROM v_actor
        AND public.current_actor_has_capability('finance.journal.post')) AS reversal_can_post
     FROM public.accounting_source_postings sp
     JOIN public.accounting_journal_entries je
       ON je.id=sp.journal_entry_id AND je.organization_id=sp.organization_id
     JOIN LATERAL (
       SELECT oe.created_by_profile_id,oe.posted_by_profile_id
         FROM public.accounting_source_postings original_link
         JOIN public.accounting_journal_entries oe
           ON oe.id=original_link.journal_entry_id AND oe.organization_id=original_link.organization_id
        WHERE original_link.organization_id=sp.organization_id
          AND original_link.source_type='cash_expense'
          AND original_link.source_id=sp.source_id
          AND original_link.posting_kind='original'
        ORDER BY original_link.created_at DESC,original_link.id DESC LIMIT 1
     ) original ON true
     WHERE sp.organization_id=v_org AND sp.source_type='cash_expense' AND sp.posting_kind='reversal'
     ORDER BY sp.source_id,sp.created_at DESC,sp.id DESC
  ), filtered AS (
    SELECT e.id,e.expense_number,e.category,e.description,e.amount,e.currency,e.payment_method,e.reference,
           e.expense_date,e.status AS source_status,e.created_at,
           o.journal_entry_id,o.journal_status,o.entry_number AS journal_entry_number,
           o.expense_account_id,o.settlement_account_id,r.journal_entry_id AS reversal_entry_id,r.reversal_status,r.reversal_entry_number,r.reversal_can_post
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
     'reversal_entry_id',q.reversal_entry_id::text,
     'reversal_status',q.reversal_status,'reversal_entry_number',q.reversal_entry_number::text,
     'reversal_can_post',coalesce(q.reversal_can_post,false)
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
CREATE OR REPLACE FUNCTION public.guard_cash_expense_reversal_post_v2()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_link public.accounting_source_postings%ROWTYPE;
  v_original public.accounting_journal_entries%ROWTYPE;
  v_expense public.cash_expenses%ROWTYPE;
  v_line_count integer;
BEGIN
  IF OLD.status IS DISTINCT FROM 'draft' OR NEW.status IS DISTINCT FROM 'posted' THEN RETURN NEW; END IF;
  SELECT sp.* INTO v_link
    FROM public.accounting_source_postings sp
   WHERE sp.organization_id=NEW.organization_id AND sp.journal_entry_id=NEW.id
     AND sp.source_type='cash_expense' AND sp.posting_kind='reversal'
   FOR UPDATE;
  IF NOT FOUND THEN RETURN NEW; END IF;
  SELECT e.* INTO v_expense FROM public.cash_expenses e
   WHERE e.organization_id=v_link.organization_id AND e.id=v_link.source_id FOR UPDATE;
  SELECT je.* INTO v_original
    FROM public.accounting_source_postings op
    JOIN public.accounting_journal_entries je
      ON je.id=op.journal_entry_id AND je.organization_id=op.organization_id
   WHERE op.organization_id=v_link.organization_id AND op.source_type='cash_expense'
     AND op.source_id=v_link.source_id AND op.posting_kind='original'
   ORDER BY op.created_at DESC,op.id DESC LIMIT 1 FOR UPDATE OF je;
  IF v_expense.id IS NULL OR v_original.id IS NULL OR v_original.status IS DISTINCT FROM 'posted'
     OR v_expense.status IS DISTINCT FROM 'void' OR v_expense.currency IS DISTINCT FROM 'YER'
     OR v_expense.amount IS DISTINCT FROM v_link.source_amount
     OR v_expense.currency IS DISTINCT FROM v_link.source_currency
     OR NEW.source_type IS DISTINCT FROM 'adjustment'
     OR NEW.source_reference IS DISTINCT FROM ('cash-expense-reversal:'||v_expense.id::text)
     OR NEW.created_by_profile_id IS DISTINCT FROM v_link.created_by_profile_id
     OR v_original.created_by_profile_id IS NULL OR v_original.posted_by_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='cash expense reversal source, original posting or creator identity changed; posting rejected';
  END IF;
  IF auth.uid() IS NULL OR v_actor IS NULL
     OR v_actor IS NOT DISTINCT FROM v_link.created_by_profile_id
     OR v_actor IS NOT DISTINCT FROM v_original.created_by_profile_id
     OR v_actor IS NOT DISTINCT FROM v_original.posted_by_profile_id
     OR NEW.posted_by_profile_id IS DISTINCT FROM v_actor
     OR NOT public.current_actor_has_capability('finance.journal.post') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='cash expense reversal requires a finance.journal.post reviewer different from the reversal creator, original creator and original poster';
  END IF;
  SELECT count(*)::integer INTO v_line_count FROM public.accounting_journal_lines l
   WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id;
  IF v_line_count<>2
     OR NOT EXISTS (
       SELECT 1 FROM public.accounting_journal_lines l
        WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id
          AND l.line_number=1 AND l.account_id=v_link.settlement_account_id
          AND l.debit=v_expense.amount AND l.credit=0
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.accounting_journal_lines l
        WHERE l.organization_id=NEW.organization_id AND l.journal_entry_id=NEW.id
          AND l.line_number=2 AND l.account_id=v_link.expense_account_id
          AND l.debit=0 AND l.credit=v_expense.amount
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='cash expense reversal must exactly reverse the source amount and accounts';
  END IF;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(
    NEW.organization_id,v_actor,'accounting.cash_expense_journal_reversal_posted','cash_expense',v_expense.id,
    jsonb_build_object('original_journal_entry_id',v_original.id,'reversal_journal_entry_id',NEW.id,'status','draft'),
    jsonb_build_object('original_journal_entry_id',v_original.id,'reversal_journal_entry_id',NEW.id,
      'status','posted','amount',v_expense.amount::text,'currency',v_expense.currency)
  );
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_cash_expense_reversal_post_v2() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS cash_expense_reversal_independent_poster_guard_v2 ON public.accounting_journal_entries;
CREATE TRIGGER cash_expense_reversal_independent_poster_guard_v2
BEFORE UPDATE OF status ON public.accounting_journal_entries
FOR EACH ROW WHEN (OLD.status='draft' AND NEW.status='posted')
EXECUTE FUNCTION public.guard_cash_expense_reversal_post_v2();
COMMENT ON FUNCTION public.guard_cash_expense_reversal_post_v2() IS
  'Source-linked cash expense reversal requires finance.journal.post and a checker different from reversal creator, original creator and original poster.';
COMMENT ON FUNCTION public.accounting_handle_cash_expense_void() IS
  'Voids a cash expense and atomically voids any original draft or creates one balanced reversal draft. A different finance reviewer posts it separately.';
COMMENT ON FUNCTION public.fetch_cash_expense_accounting_inbox(integer,integer,text) IS
  'Tenant-scoped cash expense accounting inbox with reversal identity and reviewer eligibility.';

-- SOURCE: 20261116160000_customer_order_amendment_replay_pg17_jsonb_cardinality.sql
CREATE OR REPLACE FUNCTION public.submit_customer_order_amendment(
  p_order_id uuid,
  p_lines jsonb,
  p_note text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer_id uuid;
  v_order public.orders%ROWTYPE;
  v_amendment public.customer_order_amendments%ROWTYPE;
  v_active public.customer_order_amendments%ROWTYPE;
  v_line jsonb;
  v_item public.order_items%ROWTYPE;
  v_item_id uuid;
  v_quantity numeric(15,3);
  v_current_quantity numeric(15,3);
  v_current_price numeric(15,2);
  v_line_count integer;
  v_existing_count integer;
  v_seen_ids uuid[] := ARRAY[]::uuid[];
  v_changed boolean := false;
  v_note text := nullif(pg_catalog.btrim(coalesce(p_note,'')),'');
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
  v_replay_match_count integer := 0;
  v_replay_unique_count integer := 0;
  v_replay_snapshot_count integer := 0;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='حساب عميل نشط مطلوب لتقديم تعديل الطلب';
  END IF;
  IF v_note IS NOT NULL AND pg_catalog.char_length(v_note)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='ملاحظة التعديل تتجاوز 1000 حرف';
  END IF;
  IF v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح منع تكرار الإرسال غير صالح';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array'
     OR pg_catalog.jsonb_array_length(p_lines)<1 OR pg_catalog.jsonb_array_length(p_lines)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='قائمة كميات التعديل غير صالحة';
  END IF;

  SELECT c.id INTO v_customer_id
  FROM public.customers c
  WHERE c.profile_id=v_actor AND c.organization_id=v_org
  ORDER BY c.created_at DESC
  LIMIT 1
  FOR UPDATE;
  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الحساب غير مرتبط بملف عميل رئيسي';
  END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.id=p_order_id
    AND o.organization_id=v_org
    AND o.customer_id=v_customer_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='الطلب غير موجود ضمن حساب العميل الحالي';
  END IF;

  SELECT a.* INTO v_amendment
  FROM public.customer_order_amendments a
  WHERE a.organization_id=v_org
    AND a.submitted_by_profile=v_actor
    AND a.idempotency_key=v_key;
  IF FOUND THEN
    -- An idempotency key is bound to the complete submitted proposal, not just
    -- the order. Replays are accepted only when note + every (item,quantity)
    -- pair match the immutable snapshot created by the original transaction.
    SELECT
      count(snapshot.id)::integer,
      count(DISTINCT snapshot.order_item_id)::integer
    INTO v_replay_match_count, v_replay_unique_count
    FROM pg_catalog.jsonb_array_elements(p_lines) AS submitted(line)
    LEFT JOIN LATERAL (
      SELECT s.id, s.order_item_id
      FROM public.customer_order_amendment_line_snapshots s
      WHERE s.amendment_id = v_amendment.id
        AND s.organization_id = v_org
        AND s.order_id = v_order.id
        AND pg_catalog.jsonb_typeof(submitted.line) = 'object'
        AND (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_object_keys(submitted.line)) = 2
        AND submitted.line ? 'item_id'
        AND submitted.line ? 'quantity'
        AND s.order_item_id = CASE
          WHEN coalesce(submitted.line->>'item_id','') ~*
            '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
          THEN (submitted.line->>'item_id')::uuid
          ELSE NULL
        END
        AND s.proposed_quantity = CASE
          WHEN coalesce(submitted.line->>'quantity','') ~ '^[0-9]+([.][0-9]{1,3})?$'
          THEN (submitted.line->>'quantity')::numeric(15,3)
          ELSE NULL
        END
    ) AS snapshot ON true;
    SELECT count(*)::integer
    INTO v_replay_snapshot_count
    FROM public.customer_order_amendment_line_snapshots s
    WHERE s.amendment_id = v_amendment.id
      AND s.organization_id = v_org
      AND s.order_id = v_order.id;

    IF v_amendment.order_id IS DISTINCT FROM v_order.id
       OR v_amendment.note IS DISTINCT FROM v_note
       OR v_amendment.line_count IS DISTINCT FROM pg_catalog.jsonb_array_length(p_lines)
       OR v_replay_match_count IS DISTINCT FROM v_amendment.line_count
       OR v_replay_unique_count IS DISTINCT FROM v_amendment.line_count
       OR v_replay_snapshot_count IS DISTINCT FROM v_amendment.line_count THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='مفتاح إعادة الإرسال مرتبط بمحتوى مختلف أو بلقطة تاريخية غير مكتملة؛ استخدم محاولة جديدة بعد تحديث الطلب';
    END IF;

    RETURN pg_catalog.jsonb_build_object(
      'amendment_id',v_amendment.id,'order_id',v_order.id,
      'status',v_amendment.status,'line_count',v_amendment.line_count,
      'submitted_at',v_amendment.created_at,'replayed',true
    );
  END IF;
  IF v_order.status NOT IN ('pending','returned','needs_customer_amendment','returned_for_adjustment') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يمكن تعديل الطلب قبل مراجعة الموظف أو بعد إعادته من الإدارة فقط';
  END IF;
  IF v_order.status='pending' AND coalesce(v_order.quantity_review_required,false) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='بدأت الإدارة مراجعة الطلب بالفعل؛ لا يمكن استبدال مسودة الموظف بتعديل العميل';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.inventory_movements im
    WHERE im.reference_type='order' AND im.reference_id=v_order.id
      AND im.movement_type IN ('reserve','sale')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن تعديل طلب سبق أن حجز أو صرف مخزونه؛ استخدم مسار المرتجعات المعتمد';
  END IF;

  SELECT a.* INTO v_active
  FROM public.customer_order_amendments a
  WHERE a.order_id=v_order.id AND a.status='pending_review'
  FOR UPDATE;
  IF FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='يوجد تعديل عميل قيد المراجعة بالفعل';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_items oi
    WHERE oi.order_id=v_order.id
      AND (oi.proposed_quantity IS NOT NULL OR oi.proposed_unit_price IS NOT NULL)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='توجد مسودة مراجعة أخرى على الطلب؛ لا يمكن استبدالها من حساب العميل';
  END IF;

  SELECT count(*)::integer INTO v_existing_count
  FROM public.order_items oi WHERE oi.order_id=v_order.id;
  v_line_count := pg_catalog.jsonb_array_length(p_lines);
  IF v_existing_count<1 OR v_existing_count<>v_line_count THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب إعادة إرسال جميع بنود الطلب دون حذف أو إضافة';
  END IF;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines)
  LOOP
    IF pg_catalog.jsonb_typeof(v_line)<>'object'
       OR NOT (v_line ? 'item_id')
       OR NOT (v_line ? 'quantity') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='كل بند يجب أن يحتوي على معرف البند والكمية فقط';
    END IF;
    IF EXISTS (
      SELECT 1
      FROM pg_catalog.jsonb_object_keys(v_line) AS key_row(key)
      WHERE key_row.key NOT IN ('item_id','quantity')
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يسمح بإرسال سعر أو حالة أو قيمة مالية ضمن تعديل العميل';
    END IF;
    IF coalesce(v_line->>'item_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR coalesce(v_line->>'quantity','') !~ '^[0-9]+([.][0-9]{1,3})?$' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='معرف البند أو الكمية غير صالح';
    END IF;

    v_item_id := (v_line->>'item_id')::uuid;
    IF v_item_id = ANY(v_seen_ids) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يسمح بتكرار بند الطلب';
    END IF;
    v_seen_ids := pg_catalog.array_append(v_seen_ids,v_item_id);
    v_quantity := (v_line->>'quantity')::numeric(15,3);
    IF v_quantity<=0 OR v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب أن تكون كل كمية أكبر من صفر ولا تتجاوز 10000';
    END IF;

    SELECT oi.* INTO v_item
    FROM public.order_items oi
    WHERE oi.id=v_item_id AND oi.order_id=v_order.id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بند مرسل لا ينتمي إلى الطلب الحالي';
    END IF;

    v_current_quantity := coalesce(v_item.approved_quantity,v_item.quantity);
    v_current_price := coalesce(v_item.approved_unit_price,v_item.unit_price_snapshot);
    IF v_current_price IS NULL OR v_current_price<0 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن تثبيت السعر الحالي لهذا البند؛ اطلب مراجعة الإدارة';
    END IF;
    IF v_quantity IS DISTINCT FROM v_current_quantity THEN
      v_changed := true;
    END IF;

    UPDATE public.order_items
    SET proposed_quantity=v_quantity,
        proposed_unit_price=round(v_current_price,2),
        proposed_price_reason=NULL
    WHERE id=v_item.id AND order_id=v_order.id;
  END LOOP;

  IF NOT v_changed THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لم تتغير أي كمية؛ عدّل كمية بند واحد على الأقل قبل الإرسال';
  END IF;

  INSERT INTO public.customer_order_amendments(
    organization_id,order_id,customer_id,submitted_by_profile,idempotency_key,note,status,line_count
  ) VALUES (
    v_org,v_order.id,v_customer_id,v_actor,v_key,v_note,'pending_review',v_line_count
  )
  RETURNING * INTO v_amendment;

  UPDATE public.orders
  SET quantity_review_required=true,updated_at=pg_catalog.now()
  WHERE id=v_order.id AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(
    v_org,v_actor,'order.customer_amendment.submitted','order',v_order.id,
    pg_catalog.jsonb_build_object(
      'amendment_id',v_amendment.id,'line_count',v_line_count,'status','pending_review'
    )
  );

  INSERT INTO public.notifications(
    organization_id,profile_id,title,body,type,is_read,dedupe_key,entity_type,entity_id
  )
  SELECT
    v_org,p.id,
    'تعديل عميل على الطلب '||coalesce(v_order.order_number::text,v_order.id::text),
    'قدّم العميل تعديلًا على كميات الطلب. افتح سجل الطلب لمراجعته واعتماده.',
    'info',false,
    'order-amendment:'||v_amendment.id::text||':'||p.id::text,
    'order',v_order.id
  FROM public.profiles p
  JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL
    AND r.role IN ('admin','manager','staff')
  ON CONFLICT (organization_id,dedupe_key)
    WHERE dedupe_key IS NOT NULL
  DO NOTHING;

  RETURN pg_catalog.jsonb_build_object(
    'amendment_id',v_amendment.id,'order_id',v_order.id,
    'status','pending_review','line_count',v_line_count,
    'submitted_at',v_amendment.created_at,'replayed',false
  );
END;
$function$;
COMMENT ON FUNCTION public.submit_customer_order_amendment(uuid,jsonb,text,text) IS
  'Customer quantity-only amendment command. Idempotency replay is accepted only for the exact note and complete immutable item/quantity snapshot; prices remain server-derived and customer financial edits are rejected.';

-- SOURCE: 20261116161000_inventory_stock_count_manager_access.sql
DROP POLICY IF EXISTS stock_count_sessions_tenant_read ON public.stock_count_sessions;
CREATE POLICY stock_count_sessions_tenant_read
  ON public.stock_count_sessions FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND (public.is_staff() OR public.operational_tasks_can_manage())
  );
DROP POLICY IF EXISTS stock_count_lines_tenant_read ON public.stock_count_lines;
CREATE POLICY stock_count_lines_tenant_read
  ON public.stock_count_lines FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND (public.is_staff() OR public.operational_tasks_can_manage())
  );
CREATE OR REPLACE FUNCTION public.start_stock_count(p_warehouse_id uuid,p_idempotency_key text,p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
 v_actor uuid := public.current_profile_id(); v_org uuid; v_session public.stock_count_sessions%ROWTYPE;
 v_existing_id uuid; v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
 v_notes text := nullif(pg_catalog.btrim(coalesce(p_notes,'')),''); v_line_count integer := 0;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT (public.is_staff() OR public.operational_tasks_can_manage()) THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff, administrator or manager organization required to start a stock count';
 END IF;
 IF p_warehouse_id IS NULL OR v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
  RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='warehouse and valid stock-count idempotency key are required';
 END IF;
 IF v_notes IS NOT NULL AND pg_catalog.char_length(v_notes)>1000 THEN
  RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock-count notes cannot exceed 1000 characters';
 END IF;
 PERFORM 1 FROM public.warehouses w WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='warehouse is unavailable in this organization'; END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':stock-count-key:'||v_key,0));
 SELECT s.* INTO v_session FROM public.stock_count_sessions s WHERE s.organization_id=v_org AND s.idempotency_key=v_key FOR UPDATE;
 IF FOUND THEN
  IF v_session.warehouse_id IS DISTINCT FROM p_warehouse_id OR v_session.notes IS DISTINCT FROM v_notes THEN
   RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock-count idempotency key payload conflict';
  END IF;
  RETURN pg_catalog.to_jsonb(v_session)||pg_catalog.jsonb_build_object('replayed',true);
 END IF;
 SELECT s.id INTO v_existing_id FROM public.stock_count_sessions s
  WHERE s.organization_id=v_org AND s.warehouse_id=p_warehouse_id AND s.status='open' FOR UPDATE;
 IF FOUND THEN RAISE EXCEPTION USING ERRCODE='55006', MESSAGE='an open stock count already exists for this warehouse'; END IF;
 INSERT INTO public.stock_count_sessions(organization_id,warehouse_id,status,idempotency_key,notes,started_by)
 VALUES(v_org,p_warehouse_id,'open',v_key,v_notes,v_actor) RETURNING * INTO v_session;
 PERFORM 1 FROM public.inventory_balances ib
  JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
  WHERE ib.warehouse_id=p_warehouse_id ORDER BY ib.product_id FOR SHARE OF ib;
 INSERT INTO public.stock_count_lines(organization_id,session_id,product_id,product_code,product_name,unit,
  expected_quantity,expected_reserved_quantity,expected_last_movement_at)
 SELECT v_org,v_session.id,ib.product_id,coalesce(p.item_code,p.name),p.name,p.unit,ib.quantity_on_hand,ib.quantity_reserved,ib.last_movement_at
  FROM public.inventory_balances ib JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
  WHERE ib.warehouse_id=p_warehouse_id ORDER BY ib.product_id;
 GET DIAGNOSTICS v_line_count=ROW_COUNT;
 IF v_line_count=0 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='no verified inventory balances exist for this warehouse'; END IF;
 UPDATE public.stock_count_sessions SET total_lines=v_line_count,counted_lines=0 WHERE id=v_session.id RETURNING * INTO v_session;
 RETURN pg_catalog.to_jsonb(v_session)||pg_catalog.jsonb_build_object('replayed',false);
END;
$$;
REVOKE ALL ON FUNCTION public.start_stock_count(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.start_stock_count(uuid,text,text) TO authenticated;
COMMENT ON FUNCTION public.start_stock_count(uuid,text,text) IS
  'Idempotent source-backed stock snapshot for active staff or same-organization administrators/managers; tenant and warehouse checks remain server-enforced.';

-- SOURCE: 20261116170000_admin_products_server_pagination.sql
CREATE OR REPLACE FUNCTION public.get_admin_products_page(
  p_page integer DEFAULT 1,
  p_page_size integer DEFAULT 40,
  p_search text DEFAULT NULL,
  p_active_only boolean DEFAULT false,
  p_category_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
  v_can_view_internal_prices boolean := false;
  v_page integer := coalesce(p_page,1);
  v_page_size integer := coalesce(p_page_size,40);
  v_offset integer;
  v_search text := pg_catalog.btrim(coalesce(p_search,''));
  v_search_pattern text;
  v_items jsonb := '[]'::jsonb;
  v_has_next boolean := false;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='authenticated staff session required';
  END IF;
  IF v_page<1 OR v_page>2500 OR v_page_size<1 OR v_page_size>50
     OR p_active_only IS NULL OR pg_catalog.length(coalesce(p_search,''))>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid product administration page arguments';
  END IF;

  SELECT p.id,p.organization_id INTO v_profile_id,v_organization_id
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.auth_user_id=auth.uid() AND p.is_active=true AND p.organization_id IS NOT NULL
   ORDER BY p.created_at,p.id LIMIT 1;

  IF v_profile_id IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','staff')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization staff membership required';
  END IF;

  v_can_view_internal_prices := public.current_actor_has_capability('catalog.internal_prices.read');
  v_offset := (v_page-1)*v_page_size;
  v_search_pattern := pg_catalog.replace(
    pg_catalog.replace(pg_catalog.replace(v_search,E'\\',E'\\\\'),'%',
      E'\\%'),
    '_',E'\\_'
  );

  WITH page_rows AS MATERIALIZED (
    SELECT p.id,p.category_id,p.name,p.name_en,p.item_code,p.sku,p.barcode,p.description,
      p.unit,p.status,p.image_url,p.base_price,p.min_stock,p.created_at,
      p.min_order_quantity,p.order_quantity_multiple,p.is_featured,p.sort_order
    FROM public.products p
    WHERE p.organization_id=v_organization_id
      AND (p_category_id IS NULL OR p.category_id=p_category_id)
      AND (NOT p_active_only OR p.status='active')
      AND (
        v_search=''
        OR p.name ILIKE ('%'||v_search_pattern||'%') ESCAPE E'\\'
        OR p.item_code ILIKE ('%'||v_search_pattern||'%') ESCAPE E'\\'
        OR coalesce(p.sku,'') ILIKE ('%'||v_search_pattern||'%') ESCAPE E'\\'
        OR coalesce(p.barcode,'') ILIKE ('%'||v_search_pattern||'%') ESCAPE E'\\'
      )
    ORDER BY p.name,p.id
    OFFSET v_offset
    LIMIT (v_page_size+1)
  ),
  numbered_rows AS MATERIALIZED (
    SELECT r.*,pg_catalog.row_number() OVER(ORDER BY r.name,r.id) AS row_number
    FROM page_rows r
  )
  SELECT
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',r.id,'category_id',r.category_id,'name',r.name,'name_en',r.name_en,
          'item_code',r.item_code,'sku',r.sku,'barcode',r.barcode,'description',r.description,
          'unit',r.unit,'status',r.status,'image_url',r.image_url,'min_stock',r.min_stock,
          'created_at',r.created_at,'min_order_quantity',r.min_order_quantity,
          'order_quantity_multiple',r.order_quantity_multiple,'is_featured',r.is_featured,
          'sort_order',r.sort_order
        ) ||
        CASE WHEN v_can_view_internal_prices
          THEN pg_catalog.jsonb_build_object('base_price',r.base_price)
          ELSE '{}'::jsonb
        END
        ORDER BY r.row_number
      ) FILTER (WHERE r.row_number<=v_page_size),
      '[]'::jsonb
    ),
    coalesce(pg_catalog.bool_or(r.row_number>v_page_size),false)
    INTO v_items,v_has_next
    FROM numbered_rows r;

  RETURN pg_catalog.jsonb_build_object(
    'items',v_items,'page',v_page,'page_size',v_page_size,'has_next_page',v_has_next
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_admin_products_page(integer,integer,text,boolean,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_admin_products_page(integer,integer,text,boolean,uuid) TO authenticated;
COMMENT ON FUNCTION public.get_admin_products_page(integer,integer,text,boolean,uuid) IS
  'Tenant-derived PostgreSQL product administration pagination; applies filters and LIMIT before JSON aggregation and omits base_price unless authorized.';

-- SOURCE: 20261117050152_admin_storefront_publication_readiness.sql
CREATE OR REPLACE FUNCTION public.get_admin_storefront_publication_status()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_publication_enabled boolean := false;
  v_warehouse_id uuid;
  v_warehouse_name text;
  v_warehouse_active boolean := false;
  v_updated_at timestamptz;
  v_product_count bigint := 0;
  v_active_product_count bigint := 0;
  v_category_count bigint := 0;
  v_active_category_count bigint := 0;
  v_active_warehouse_count bigint := 0;
  v_blockers text[] := ARRAY[]::text[];
  v_ready boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       WHERE p.id = v_profile
         AND p.auth_user_id = auth.uid()
         AND p.is_active = true
         AND p.organization_id = v_org
     )
     OR NOT EXISTS (
       SELECT 1
       FROM public.user_roles r
       WHERE r.profile_id = v_profile
         AND r.role IN ('admin', 'manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'administrator or manager role required for storefront publication diagnostics';
  END IF;

  SELECT c.is_enabled, c.warehouse_id, c.updated_at
    INTO v_publication_enabled, v_warehouse_id, v_updated_at
  FROM public.storefront_publication_config c
  WHERE c.singleton = true
    AND c.organization_id = v_org
  LIMIT 1;

  SELECT count(*)::bigint,
         count(*) FILTER (WHERE p.status = 'active')::bigint
    INTO v_product_count, v_active_product_count
  FROM public.products p
  WHERE p.organization_id = v_org;

  SELECT count(*)::bigint,
         count(*) FILTER (WHERE c.is_active = true)::bigint
    INTO v_category_count, v_active_category_count
  FROM public.categories c
  WHERE c.organization_id = v_org;

  SELECT count(*)::bigint
    INTO v_active_warehouse_count
  FROM public.warehouses w
  WHERE w.organization_id = v_org
    AND w.is_active = true;

  IF v_warehouse_id IS NOT NULL THEN
    SELECT w.name, w.is_active
      INTO v_warehouse_name, v_warehouse_active
    FROM public.warehouses w
    WHERE w.id = v_warehouse_id
      AND w.organization_id = v_org
    LIMIT 1;
    v_warehouse_active := coalesce(v_warehouse_active, false);
  END IF;

  IF v_active_product_count = 0 THEN
    v_blockers := pg_catalog.array_append(v_blockers, 'لا توجد منتجات نشطة في المؤسسة؛ أضف الأصناف المعتمدة وأسعار شرائحها قبل النشر.');
  END IF;
  IF v_active_category_count = 0 THEN
    v_blockers := pg_catalog.array_append(v_blockers, 'لا توجد تصنيفات نشطة لعرض مجموعات المنتجات في المتجر.');
  END IF;
  IF v_active_warehouse_count = 0 THEN
    v_blockers := pg_catalog.array_append(v_blockers, 'لا يوجد مستودع نشط يمكن ربط توفر المنتجات به.');
  END IF;
  IF v_warehouse_id IS NULL THEN
    v_blockers := pg_catalog.array_append(v_blockers, 'لم يتم تحديد مستودع المتجر العام؛ لا يمكن عرض الكميات المتاحة دون مصدر مخزون محدد.');
  ELSIF NOT v_warehouse_active THEN
    v_blockers := pg_catalog.array_append(v_blockers, 'المستودع المحدد للمتجر العام غير نشط أو لا يتبع المؤسسة الحالية.');
  END IF;

  v_ready := v_active_product_count > 0
    AND v_active_category_count > 0
    AND v_active_warehouse_count > 0
    AND v_warehouse_id IS NOT NULL
    AND v_warehouse_active;

  RETURN pg_catalog.jsonb_build_object(
    'publication_enabled', coalesce(v_publication_enabled, false),
    'ready_to_publish', v_ready,
    'counts', pg_catalog.jsonb_build_object(
      'products', v_product_count,
      'active_products', v_active_product_count,
      'categories', v_category_count,
      'active_categories', v_active_category_count,
      'active_warehouses', v_active_warehouse_count
    ),
    'selected_warehouse_name', v_warehouse_name,
    'selected_warehouse_active', coalesce(v_warehouse_active, false),
    'blockers', to_jsonb(v_blockers),
    'updated_at', v_updated_at
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_admin_storefront_publication_status()
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_admin_storefront_publication_status()
  TO authenticated;

-- SOURCE: 20261117050156_staff_product_field_projection.sql
CREATE OR REPLACE FUNCTION public.get_current_tenant_context()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_profile_id uuid; v_organization_id uuid; v_warehouse_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION USING ERRCODE='28000', MESSAGE='Authentication required'; END IF;
  SELECT p.id,p.organization_id INTO v_profile_id,v_organization_id
  FROM public.profiles p WHERE p.auth_user_id=auth.uid() AND p.is_active=true LIMIT 1;
  IF v_profile_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='An active profile is required'; END IF;
  IF v_organization_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='The profile has no organization scope'; END IF;
  SELECT w.id INTO v_warehouse_id FROM public.warehouses w
  WHERE w.organization_id=v_organization_id AND w.is_active=true ORDER BY w.created_at,w.id LIMIT 1;
  RETURN jsonb_build_object(
    'profile_id',v_profile_id,'organization_id',v_organization_id,'warehouse_id',v_warehouse_id,
    'is_staff',EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','staff')),
    'can_manage_customers',EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','customer_manager')),
    'can_view_internal_product_prices',(
      EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager'))
      AND NOT EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role='accountant')
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_current_tenant_context() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_current_tenant_context() TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_staff_products(p_product_id uuid DEFAULT NULL)
RETURNS SETOF public.products
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff role required for product details';
  END IF;

  SELECT p.organization_id
    INTO v_organization_id
    FROM public.profiles p
   WHERE p.id=public.current_profile_id()
     AND p.auth_user_id=auth.uid()
     AND p.is_active=true
     AND EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=p.id AND r.role IN ('admin','manager')
     )
     AND NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=p.id AND r.role='accountant'
     )
   ORDER BY p.created_at, p.id
   LIMIT 1;

  IF v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff role and organization required for product details';
  END IF;

  RETURN QUERY
    SELECT p.*
      FROM public.products p
     WHERE p.organization_id=v_organization_id
       AND (p_product_id IS NULL OR p.id=p_product_id)
     ORDER BY p.name, p.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_staff_products(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_products(uuid) TO authenticated;
COMMENT ON FUNCTION public.fetch_staff_products(uuid) IS
  'Full product financial projection restricted to active admin/manager identities without accountant scope.';
CREATE OR REPLACE FUNCTION public.fetch_staff_catalog_products(p_product_id uuid DEFAULT NULL)
RETURNS TABLE(
  id uuid,category_id uuid,name text,name_en text,item_code text,sku text,barcode text,
  description text,unit text,status text,image_url text,created_at timestamptz,
  min_order_quantity integer,order_quantity_multiple integer,min_stock numeric,
  is_featured boolean,sort_order integer
)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_organization_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff role required for safe product catalog'; END IF;
  SELECT p.organization_id INTO v_organization_id
  FROM public.profiles p
  WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    AND EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=p.id AND r.role IN ('admin','manager','staff'))
  ORDER BY p.created_at,p.id LIMIT 1;
  IF v_organization_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff role and organization required for safe product catalog'; END IF;
  RETURN QUERY
    SELECT p.id,p.category_id,p.name::text,p.name_en::text,p.item_code::text,p.sku::text,
      p.barcode::text,p.description::text,p.unit::text,p.status::text,p.image_url::text,
      p.created_at,p.min_order_quantity,p.order_quantity_multiple,p.min_stock::numeric,
      p.is_featured,p.sort_order::integer
    FROM public.products p
    WHERE p.organization_id=v_organization_id AND (p_product_id IS NULL OR p.id=p_product_id)
    ORDER BY p.name,p.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_staff_catalog_products(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_catalog_products(uuid) TO authenticated;
COMMENT ON FUNCTION public.fetch_staff_catalog_products(uuid) IS
  'Returns tenant-scoped allowlisted operational fields. Omits base price, tier prices, cost and margins.';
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
    -- Resolve the canonical profile only while its server-side Auth session is live.
    v_profile_id := public.current_profile_id();
    IF v_profile_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active profile and organization required to resolve catalog prices';
    END IF;
    SELECT p.organization_id,
           (
             EXISTS (
               SELECT 1 FROM public.user_roles r
                WHERE r.profile_id = p.id
                  AND r.role IN ('admin','manager')
             )
             AND NOT EXISTS (
               SELECT 1 FROM public.user_roles r
                WHERE r.profile_id = p.id
                  AND r.role = 'accountant'
             )
           )
      INTO v_organization_id, v_is_staff
      FROM public.profiles p
     WHERE p.id = v_profile_id
       AND p.auth_user_id = auth.uid()
       AND p.is_active = true;
    IF v_organization_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active profile and organization required to resolve catalog prices';
    END IF;
    IF NOT v_is_staff THEN
      v_customer_id := public.current_customer_id();
      IF v_customer_id IS NULL OR NOT public.current_customer_can('catalog.read') THEN
        RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer membership lacks permission to resolve catalog prices';
      END IF;

      SELECT c.status, c.tier INTO v_customer_status, v_tier
        FROM public.customers c
       WHERE c.id = v_customer_id
         AND c.organization_id = v_organization_id;
      IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
        RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='approved customer required to resolve catalog prices';
      END IF;
      v_tier := COALESCE(NULLIF(v_tier,''),'retail');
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
REVOKE ALL ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) TO anon,authenticated;
COMMENT ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) IS
  'Returns customer tier prices to authorized customers; internal base price only to admin/manager without accountant scope. Staff-only sessions are denied.';

-- SOURCE: 20261117050202_authorization_capability_registry_v2.sql
CREATE TABLE IF NOT EXISTS public.authorization_capabilities (
 capability_key text PRIMARY KEY, domain text NOT NULL, resource text NOT NULL, action text NOT NULL,
 sensitivity text NOT NULL CHECK(sensitivity IN ('public','commercial','catalog','inventory','customer','financial','identity','operational','data','audit')),
 scope_kind text NOT NULL CHECK(scope_kind IN ('organization','branch','warehouse','team','assigned_customer','resource_owner')),
 approval_mode text NOT NULL DEFAULT 'none' CHECK(approval_mode IN ('none','approval_required','maker_checker')),
 separation_of_duties boolean NOT NULL DEFAULT false,
 state_requirements jsonb NOT NULL DEFAULT '{}'::jsonb CHECK(jsonb_typeof(state_requirements)='object'),
 legacy_operation_id text UNIQUE, is_active boolean NOT NULL DEFAULT true,
 created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
 updated_at timestamptz NOT NULL DEFAULT statement_timestamp()
);
GRANT ALL ON TABLE public."authorization_capabilities" TO service_role;
CREATE TABLE IF NOT EXISTS public.authorization_role_capabilities (
 role text NOT NULL CHECK(role IN ('admin','manager','staff','accountant','customer_manager','customer')),
 capability_key text NOT NULL REFERENCES public.authorization_capabilities(capability_key) ON DELETE RESTRICT,
 grant_source text NOT NULL, valid_from timestamptz NOT NULL DEFAULT statement_timestamp(),
 expires_at timestamptz, created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
 PRIMARY KEY(role,capability_key), CHECK(expires_at IS NULL OR expires_at>valid_from)
);
GRANT ALL ON TABLE public."authorization_role_capabilities" TO service_role;
CREATE TABLE IF NOT EXISTS public.authorization_profile_denials (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
 profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 capability_key text NOT NULL REFERENCES public.authorization_capabilities(capability_key) ON DELETE RESTRICT,
 reason text NOT NULL, is_active boolean NOT NULL DEFAULT true, expires_at timestamptz,
 created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 updated_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
 updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
 UNIQUE(organization_id,profile_id,capability_key),
 CHECK(expires_at IS NULL OR expires_at>created_at)
);
GRANT ALL ON TABLE public."authorization_profile_denials" TO service_role;
CREATE INDEX IF NOT EXISTS authorization_profile_denials_active_lookup
 ON public.authorization_profile_denials(organization_id,profile_id,capability_key) WHERE is_active=true;
ALTER TABLE public.authorization_capabilities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.authorization_role_capabilities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.authorization_profile_denials ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.authorization_capabilities FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.authorization_role_capabilities FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.authorization_profile_denials FROM PUBLIC,anon,authenticated;
INSERT INTO public.authorization_capabilities
(capability_key,domain,resource,action,sensitivity,scope_kind,approval_mode,separation_of_duties,state_requirements,legacy_operation_id)
VALUES
('pricing.edit_draft','pricing','pricing_rule','edit_draft','commercial','organization','none',false,'{"required_status":"draft"}','pricing_rules_write'),
('pricing.propose','pricing','pricing_rule','propose','commercial','organization','approval_required',false,'{"creates_status":"pending_approval"}','pricing_rule_submit'),
('pricing.approve','pricing','pricing_rule','approve','commercial','organization','maker_checker',true,'{"required_status":"pending_approval"}','pricing_rules_approve'),
('catalog.product.lifecycle','catalog','product','archive_or_restore','catalog','organization','none',false,'{"preserve_history":true}','product_lifecycle'),
('inventory.reorder_point.write','inventory','inventory_policy','change_reorder_point','inventory','organization','none',false,'{"requires_reason":true}','inventory_reorder_point'),
('inventory.transfer.create','inventory','inventory_transfer','create','inventory','organization','approval_required',false,'{"requires_available_quantity":true}','inventory_transfer'),
('inventory.count.enter','inventory','stock_count','enter_count','inventory','organization','approval_required',false,'{"writes_draft_only":true}','stock_count_edit'),
('inventory.count.finalize','inventory','stock_count','finalize','inventory','organization','maker_checker',true,'{"requires_review":true}','stock_count_finalize'),
('customers.lifecycle.write','customers','customer','change_lifecycle','customer','organization','none',false,'{"requires_reason":true}','customer_lifecycle'),
('customers.account.activate','customers','customer_account','activate_or_invite','identity','organization','approval_required',false,'{"requires_approved_customer":true}','customer_activation'),
('customers.read_financial','customers','customer_financial_profile','read','financial','organization','none',false,'{}','customer_360'),
('imports.batch.stage','imports','import_batch','stage','data','organization','none',false,'{"does_not_publish":true}','imports_stage'),
('imports.batch.publish','imports','import_batch','publish','data','organization','maker_checker',true,'{"requires_complete_manifest":true}','imports_finalize'),
('purchasing.orders.manage','purchasing','purchase_order','manage_and_receive','financial','organization','approval_required',false,'{"receipt_is_separate":true}','purchase_orders_manage'),
('operations.task.status.write','operations','operational_task','update_status','operational','organization','none',false,'{"requires_assignment_or_route":true}','operational_task_status'),
('finance.workspace.manage','finance','finance_workspace','manage_invoice_and_collection','financial','organization','none',false,'{}','finance_manage'),
('identity.roles.assign','identity','organization_membership','assign_role','identity','organization','maker_checker',true,'{"cannot_change_self":true,"protect_last_admin":true}','role_assignment'),
('audit.intelligence.read','audit','audit_and_intelligence','read','audit','organization','none',false,'{"read_only":true}','audit_intelligence'),
('catalog.internal_prices.read','catalog','product_financial_fields','read','financial','organization','none',false,'{"deny_if_accountant_role_present":true}',NULL),
('customers.read_basic','customers','customer','read_basic','customer','assigned_customer','none',false,'{"requires_assignment":true}',NULL),
('customers.approve','customers','customer','approve','identity','organization','maker_checker',true,'{"required_status":"pending_approval"}',NULL),
('customers.assign','customers','customer_assignment','assign','customer','team','none',false,'{"requires_active_team":true}',NULL),
('orders.read','orders','sales_order','read','commercial','assigned_customer','none',false,'{"requires_customer_relation":true}',NULL),
('orders.create_draft','orders','sales_order','create_draft','commercial','branch','none',false,'{"creates_status":"draft"}',NULL),
('orders.submit','orders','sales_order','submit','commercial','branch','approval_required',false,'{"required_status":"draft"}',NULL),
('orders.approve','orders','sales_order','approve','financial','branch','maker_checker',true,'{"required_status":"pending_approval"}',NULL),
('orders.cancel','orders','sales_order','cancel','financial','branch','maker_checker',true,'{"requires_reason":true}',NULL),
('pricing.read_list','pricing','price_list','read','commercial','organization','none',false,'{}',NULL),
('pricing.publish','pricing','price_list','publish','financial','organization','maker_checker',true,'{"requires_approved_version":true}',NULL),
('inventory.read_balance','inventory','stock_balance','read','inventory','warehouse','none',false,'{"requires_warehouse_assignment":true}',NULL),
('inventory.count.start','inventory','stock_count','start','inventory','warehouse','none',false,'{"requires_warehouse_assignment":true}',NULL),
('inventory.count.review','inventory','stock_count','review','inventory','warehouse','maker_checker',true,'{"reviewer_must_differ_from_counter":true}',NULL),
('inventory.transfer.receive','inventory','inventory_transfer','receive','inventory','warehouse','maker_checker',true,'{"receiver_must_be_destination_warehouse_member":true}',NULL),
('finance.invoice.read','finance','invoice','read','financial','organization','none',false,'{}',NULL),
('finance.payment.record','finance','payment','record','financial','organization','approval_required',false,'{"requires_source_document":true}',NULL),
('finance.journal.create_draft','finance','journal_entry','create_draft','financial','organization','none',false,'{"creates_status":"draft"}',NULL),
('finance.journal.post','finance','journal_entry','post','financial','organization','maker_checker',true,'{"required_status":"draft"}',NULL),
('finance.journal.reverse','finance','journal_entry','reverse','financial','organization','maker_checker',true,'{"requires_posted_source_and_reason":true}',NULL)
-- Preserve warehouse/resource scope, deliberate disablement and metadata on upgrades.
ON CONFLICT(capability_key) DO NOTHING;
CREATE OR REPLACE FUNCTION public.current_authorization_decision(p_capability_key text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_auth_user_id uuid:=auth.uid(); v_profile_id uuid; v_organization_id uuid; v_scope_kind text;
 v_grant_source text; v_approval_mode text; v_separation_of_duties boolean;
BEGIN
 IF v_auth_user_id IS NULL THEN RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Authentication required.'); END IF;
 IF p_capability_key IS NULL OR pg_catalog.length(pg_catalog.btrim(p_capability_key))=0 THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Capability key is required.');
 END IF;
 SELECT p.id,p.organization_id INTO v_profile_id,v_organization_id
 FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
 WHERE p.auth_user_id=v_auth_user_id AND p.is_active=true AND p.organization_id IS NOT NULL
 ORDER BY p.created_at,p.id LIMIT 1;
 IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','An active organization membership is required.');
 END IF;
 SELECT c.scope_kind INTO v_scope_kind FROM public.authorization_capabilities c
 WHERE c.capability_key=p_capability_key AND c.is_active=true;
 IF NOT FOUND THEN RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Unknown or inactive capability.'); END IF;
 IF EXISTS (
  SELECT 1 FROM public.authorization_profile_denials d
  WHERE d.organization_id=v_organization_id AND d.profile_id=v_profile_id AND d.capability_key=p_capability_key
    AND d.is_active=true AND (d.expires_at IS NULL OR d.expires_at>statement_timestamp())
 ) THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','An active explicit denial overrides all role grants.','scope_kind',v_scope_kind,'source','profile_explicit_deny');
 END IF;
 IF v_scope_kind<>'organization' THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','The required branch, warehouse, team, or resource relationship scope is not resolved for this operation.','scope_kind',v_scope_kind);
 END IF;
 IF p_capability_key='catalog.internal_prices.read' AND EXISTS (
  SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role='accountant'
 ) THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Financial separation policy denies internal product pricing to identities with accountant scope.','scope_kind',v_scope_kind,'source','explicit_role_boundary');
 END IF;
 SELECT rc.grant_source,c.approval_mode,c.separation_of_duties
 INTO v_grant_source,v_approval_mode,v_separation_of_duties
 FROM public.authorization_role_capabilities rc
 JOIN public.user_roles ur ON ur.role=rc.role AND ur.profile_id=v_profile_id
 JOIN public.authorization_capabilities c ON c.capability_key=rc.capability_key AND c.is_active=true
 WHERE rc.capability_key=p_capability_key AND rc.valid_from<=statement_timestamp()
   AND (rc.expires_at IS NULL OR rc.expires_at>statement_timestamp())
 ORDER BY rc.role LIMIT 1;
 IF v_grant_source IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','No active role grant exists for this capability.','scope_kind',v_scope_kind);
 END IF;
 RETURN jsonb_build_object('decision','PERMIT','capability_key',p_capability_key,'reason','An active server-side role grant satisfies the organization scope.',
   'scope_kind',v_scope_kind,'grant_source',v_grant_source,'approval_mode',v_approval_mode,'separation_of_duties',v_separation_of_duties);
END
$function$;
REVOKE ALL ON FUNCTION public.current_authorization_decision(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_authorization_decision(text) TO authenticated;
CREATE OR REPLACE FUNCTION public.current_actor_has_capability(p_capability_key text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT COALESCE(public.current_authorization_decision(p_capability_key)->>'decision'='PERMIT',false);
$function$;
REVOKE ALL ON FUNCTION public.current_actor_has_capability(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_actor_has_capability(text) TO authenticated;
CREATE OR REPLACE FUNCTION public.can_manage_user_roles()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT public.current_actor_has_capability('identity.roles.assign');
$function$;
REVOKE ALL ON FUNCTION public.can_manage_user_roles() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.can_manage_user_roles() TO authenticated;
CREATE OR REPLACE FUNCTION public.list_authorization_capability_registry()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF auth.uid() IS NULL OR NOT public.current_actor_has_capability('identity.roles.assign') THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='identity.roles.assign capability required';
 END IF;
 SELECT COALESCE(jsonb_agg(entry ORDER BY entry->>'capability_key'),'[]'::jsonb) INTO v_result
 FROM (
  SELECT jsonb_build_object('capability_key',c.capability_key,'domain',c.domain,'resource',c.resource,'action',c.action,
   'sensitivity',c.sensitivity,'scope_kind',c.scope_kind,'approval_mode',c.approval_mode,
   'separation_of_duties',c.separation_of_duties,'state_requirements',c.state_requirements,
   'legacy_operation_id',c.legacy_operation_id,'is_active',c.is_active,
   'role_grants',COALESCE((SELECT jsonb_agg(jsonb_build_object('role',rc.role,'grant_source',rc.grant_source,
    'valid_from',rc.valid_from,'expires_at',rc.expires_at) ORDER BY rc.role)
    FROM public.authorization_role_capabilities rc WHERE rc.capability_key=c.capability_key),'[]'::jsonb)) AS entry
  FROM public.authorization_capabilities c
 ) catalog;
 RETURN v_result;
END
$function$;
REVOKE ALL ON FUNCTION public.list_authorization_capability_registry() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_authorization_capability_registry() TO authenticated;
CREATE OR REPLACE FUNCTION public.set_authorization_profile_denial(
 p_target_profile_id uuid,p_capability_key text,p_reason text,p_expires_at timestamptz,p_is_active boolean
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_actor_profile_id uuid; v_organization_id uuid; v_target public.profiles%ROWTYPE;
 v_existing public.authorization_profile_denials%ROWTYPE; v_previous jsonb; v_next jsonb;
 v_had_existing boolean:=false; v_changed boolean:=false;
BEGIN
 IF auth.uid() IS NULL OR NOT public.current_actor_has_capability('identity.roles.assign') THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='identity.roles.assign capability required';
 END IF;
 IF p_target_profile_id IS NULL OR p_capability_key IS NULL OR pg_catalog.btrim(p_capability_key)='' THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='target profile and capability are required';
 END IF;
 IF p_is_active AND (p_reason IS NULL OR pg_catalog.length(pg_catalog.btrim(p_reason))<5) THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='an explicit denial reason of at least five characters is required';
 END IF;
 IF p_expires_at IS NOT NULL AND p_expires_at<=statement_timestamp() THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='denial expiry must be in the future';
 END IF;
 SELECT p.id,p.organization_id INTO v_actor_profile_id,v_organization_id
 FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
 WHERE p.auth_user_id=auth.uid() AND p.is_active=true LIMIT 1;
 IF v_actor_profile_id IS NULL OR v_organization_id IS NULL THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization administrator is required';
 END IF;
 PERFORM 1 FROM public.organizations o WHERE o.id=v_organization_id FOR UPDATE;
 SELECT p.* INTO v_target FROM public.profiles p
 WHERE p.id=p_target_profile_id AND p.organization_id=v_organization_id AND p.is_active=true AND p.auth_user_id IS NOT NULL
 FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='target profile is outside the active organization or inactive'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.authorization_capabilities c WHERE c.capability_key=p_capability_key AND c.is_active=true) THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unknown or inactive capability';
 END IF;
 SELECT d.* INTO v_existing FROM public.authorization_profile_denials d
 WHERE d.organization_id=v_organization_id AND d.profile_id=v_target.id AND d.capability_key=p_capability_key FOR UPDATE;
 v_had_existing:=FOUND;
 IF p_is_active AND p_capability_key='identity.roles.assign'
    AND EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_target.id AND r.role='admin')
    AND NOT EXISTS(
     SELECT 1 FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id AND r.role='admin'
     WHERE p.organization_id=v_organization_id AND p.is_active=true AND p.auth_user_id IS NOT NULL AND p.id<>v_target.id
    ) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='cannot deny role assignment to the last active organization administrator';
 END IF;
 IF p_is_active THEN
  IF v_had_existing AND v_existing.is_active AND v_existing.reason=pg_catalog.btrim(p_reason)
     AND v_existing.expires_at IS NOT DISTINCT FROM p_expires_at THEN
   RETURN jsonb_build_object('changed',false,'denial_id',v_existing.id,'is_active',true);
  END IF;
  IF v_had_existing THEN
   UPDATE public.authorization_profile_denials SET reason=pg_catalog.btrim(p_reason),is_active=true,
    expires_at=p_expires_at,updated_by=v_actor_profile_id,updated_at=statement_timestamp() WHERE id=v_existing.id;
  ELSE
   INSERT INTO public.authorization_profile_denials(organization_id,profile_id,capability_key,reason,is_active,expires_at,created_by,updated_by)
   VALUES(v_organization_id,v_target.id,p_capability_key,pg_catalog.btrim(p_reason),true,p_expires_at,v_actor_profile_id,v_actor_profile_id)
   RETURNING * INTO v_existing;
  END IF;
  v_changed:=true;
 ELSE
  IF NOT v_had_existing OR NOT v_existing.is_active THEN
   RETURN jsonb_build_object('changed',false,'denial_id',CASE WHEN v_had_existing THEN v_existing.id ELSE NULL END,'is_active',false);
  END IF;
  UPDATE public.authorization_profile_denials SET is_active=false,updated_by=v_actor_profile_id,
   updated_at=statement_timestamp() WHERE id=v_existing.id;
  v_changed:=true;
 END IF;
 v_previous:=CASE WHEN v_had_existing THEN jsonb_build_object('is_active',v_existing.is_active,'reason',v_existing.reason,'expires_at',v_existing.expires_at) ELSE NULL END;
 v_next:=jsonb_build_object('is_active',p_is_active,'reason',CASE WHEN p_is_active THEN pg_catalog.btrim(p_reason) ELSE v_existing.reason END,
  'expires_at',CASE WHEN p_is_active THEN p_expires_at ELSE v_existing.expires_at END);
 IF v_changed THEN
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_organization_id,v_actor_profile_id,'authorization.capability.explicit_deny.changed','profile_capability_denial',v_existing.id,v_previous,v_next);
 END IF;
 RETURN jsonb_build_object('changed',v_changed,'denial_id',v_existing.id,'is_active',p_is_active);
END
$function$;
REVOKE ALL ON FUNCTION public.set_authorization_profile_denial(uuid,text,text,timestamptz,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_authorization_profile_denial(uuid,text,text,timestamptz,boolean) TO authenticated;
CREATE OR REPLACE FUNCTION public.get_current_tenant_context()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile_id uuid; v_organization_id uuid; v_warehouse_id uuid;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION USING ERRCODE='28000',MESSAGE='Authentication required'; END IF;
 SELECT p.id,p.organization_id INTO v_profile_id,v_organization_id
 FROM public.profiles p WHERE p.auth_user_id=auth.uid() AND p.is_active=true LIMIT 1;
 IF v_profile_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='An active profile is required'; END IF;
 IF v_organization_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='The profile has no organization scope'; END IF;
 SELECT w.id INTO v_warehouse_id FROM public.warehouses w WHERE w.organization_id=v_organization_id AND w.is_active=true
 ORDER BY w.created_at ASC,w.id ASC LIMIT 1;
 RETURN jsonb_build_object('profile_id',v_profile_id,'organization_id',v_organization_id,'warehouse_id',v_warehouse_id,
  'is_staff',EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','staff')),
  'can_manage_customers',EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','customer_manager')),
  'can_view_internal_product_prices',public.current_actor_has_capability('catalog.internal_prices.read'));
END
$function$;
REVOKE ALL ON FUNCTION public.get_current_tenant_context() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_current_tenant_context() TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_staff_products(p_product_id uuid DEFAULT NULL)
RETURNS SETOF public.products LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_organization_id uuid;
BEGIN
 IF auth.uid() IS NULL OR NOT public.current_actor_has_capability('catalog.internal_prices.read') THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='catalog.internal_prices.read capability required';
 END IF;
 SELECT p.organization_id INTO v_organization_id FROM public.profiles p
 WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true AND p.organization_id IS NOT NULL LIMIT 1;
 IF v_organization_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization membership required for product details'; END IF;
 RETURN QUERY SELECT p.* FROM public.products p WHERE p.organization_id=v_organization_id
  AND (p_product_id IS NULL OR p.id=p_product_id) ORDER BY p.name,p.id;
END
$function$;
REVOKE ALL ON FUNCTION public.fetch_staff_products(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_products(uuid) TO authenticated;
COMMENT ON FUNCTION public.fetch_staff_products(uuid) IS
 'Full product financial projection requires the server-authoritative catalog.internal_prices.read capability.';
CREATE OR REPLACE FUNCTION public.get_storefront_product_prices(p_product_ids uuid[],p_quantity numeric DEFAULT 1)
RETURNS TABLE(product_id uuid,unit_price numeric(15,2))
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile_id uuid; v_organization_id uuid; v_customer_id uuid;
 v_tier text:='retail'; v_customer_status text; v_is_staff boolean:=false; v_show_price boolean:=true;
BEGIN
 IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids)=0 THEN RETURN; END IF;
 IF pg_catalog.cardinality(p_product_ids)>500 OR pg_catalog.array_position(p_product_ids,NULL::uuid) IS NOT NULL THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='product batch must contain at most 500 non-null ids';
 END IF;
 IF p_quantity IS NULL OR p_quantity::text IN ('NaN','Infinity','-Infinity') OR p_quantity<>pg_catalog.trunc(p_quantity) OR p_quantity<1 OR p_quantity>10000 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='price quantity must be an integer between 1 and 10000';
 END IF;
 IF auth.uid() IS NULL THEN v_organization_id:=public.public_storefront_organization_id();
 ELSE
  v_profile_id:=public.current_profile_id();
  IF v_profile_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active profile and organization required to resolve catalog prices'; END IF;
  SELECT p.organization_id INTO v_organization_id FROM public.profiles p
  WHERE p.id=v_profile_id AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_organization_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active profile and organization required to resolve catalog prices'; END IF;
  v_is_staff:=public.current_actor_has_capability('catalog.internal_prices.read');
  IF NOT v_is_staff THEN
   v_customer_id:=public.current_customer_id();
   IF v_customer_id IS NULL OR NOT public.current_customer_can('catalog.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer membership lacks permission to resolve catalog prices';
   END IF;
   SELECT c.status,c.tier INTO v_customer_status,v_tier FROM public.customers c
   WHERE c.id=v_customer_id AND c.organization_id=v_organization_id;
   IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='approved customer required to resolve catalog prices';
   END IF;
   v_tier:=COALESCE(NULLIF(v_tier,''),'retail');
  END IF;
 END IF;
 IF v_organization_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=v_organization_id AND o.is_active=true) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active storefront organization is required';
 END IF;
 SELECT CASE WHEN pg_catalog.jsonb_typeof(s.value)='boolean' THEN (s.value #>> '{}')::boolean ELSE true END
 INTO v_show_price FROM public.admin_settings s WHERE s.organization_id=v_organization_id AND s.key='show_price_on_cards';
 v_show_price:=COALESCE(v_show_price,true);
 IF NOT v_is_staff AND NOT v_show_price THEN
  RETURN QUERY SELECT p.id,0::numeric(15,2) FROM public.products p
  WHERE p.id=ANY(p_product_ids) AND p.organization_id=v_organization_id AND p.status='active' ORDER BY p.id;
  RETURN;
 END IF;
 RETURN QUERY SELECT p.id,
  CASE WHEN v_is_staff THEN pg_catalog.round(p.base_price,2)
   ELSE (SELECT resolved.net_unit_price FROM public.resolve_active_promotion_price(
     p.id,v_organization_id,public.customer_product_unit_price(p.id,v_organization_id,v_tier,p_quantity)
   ) AS resolved)
  END::numeric(15,2)
 FROM public.products p WHERE p.id=ANY(p_product_ids) AND p.organization_id=v_organization_id AND p.status='active' ORDER BY p.id;
END
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) TO anon,authenticated;
COMMENT ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) IS
 'Returns approved customer tier prices; internal base price requires catalog.internal_prices.read.';

-- SOURCE: 20261117050204_inventory_count_entry_draft_permission.sql
UPDATE public.authorization_capabilities
   SET scope_kind='warehouse',
       approval_mode='none',
       separation_of_duties=false,
       state_requirements=state_requirements ||
         '{"requires_active_warehouse_assignment":true,"writes_draft_only":true}'::jsonb,
       updated_at=statement_timestamp()
 WHERE capability_key='inventory.count.enter'
   AND is_active=true;
UPDATE public.authorization_capabilities
   SET scope_kind='warehouse',
       approval_mode='maker_checker',
       separation_of_duties=true,
       state_requirements=state_requirements ||
         '{"requires_active_warehouse_assignment":true,"reviewer_must_differ_from_counter":true}'::jsonb,
       updated_at=statement_timestamp()
 WHERE capability_key='inventory.count.finalize'
   AND is_active=true;
DO $assert_count_entry_policy$
DECLARE
  v_capability public.authorization_capabilities%ROWTYPE;
  v_missing_roles integer;
BEGIN
  SELECT * INTO v_capability
    FROM public.authorization_capabilities
   WHERE capability_key='inventory.count.enter'
     AND is_active=true;

  IF NOT FOUND
     OR v_capability.scope_kind IS DISTINCT FROM 'warehouse'
     OR v_capability.approval_mode IS DISTINCT FROM 'none'
     OR v_capability.separation_of_duties IS DISTINCT FROM false
     OR coalesce((v_capability.state_requirements->>'writes_draft_only')::boolean,false) IS DISTINCT FROM true
     OR coalesce((v_capability.state_requirements->>'requires_active_warehouse_assignment')::boolean,false) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'inventory.count.enter must remain warehouse-scoped, draft-only and immediately executable';
  END IF;

  SELECT count(*)::integer INTO v_missing_roles
    FROM (VALUES ('admin'),('manager'),('staff')) required(role)
   WHERE NOT EXISTS (
     SELECT 1
       FROM public.authorization_role_capabilities rc
      WHERE rc.role=required.role
        AND rc.capability_key='inventory.count.enter'
        AND rc.valid_from<=statement_timestamp()
        AND (rc.expires_at IS NULL OR rc.expires_at>statement_timestamp())
   );

  IF v_missing_roles<>0 THEN
    RAISE EXCEPTION 'inventory.count.enter is missing one or more canonical role grants (% missing)',v_missing_roles;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.authorization_capabilities
     WHERE capability_key='inventory.count.finalize'
       AND is_active=true
       AND approval_mode='maker_checker'
       AND separation_of_duties=true
       AND scope_kind='warehouse'
       AND coalesce((state_requirements->>'reviewer_must_differ_from_counter')::boolean,false)=true
       AND coalesce((state_requirements->>'requires_active_warehouse_assignment')::boolean,false)=true
  ) THEN
    RAISE EXCEPTION 'inventory.count.finalize must remain a separate warehouse-scoped maker-checker command';
  END IF;
END
$assert_count_entry_policy$;

-- SOURCE: 20261117050206_staff_storefront_catalog_price_redaction.sql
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
  v_can_view_internal_price boolean := false;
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
  v_can_view_internal_price := coalesce(nullif(v_context->>'can_view_internal_product_prices','')::boolean, false);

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
    -- Staff identities may browse operational products, but must not invoke the
    -- privileged price resolver. An empty UUID batch returns no price rows before
    -- the resolver checks any price privilege. The UNION preserves product rows
    -- with an explicit NULL display_price for the client-side hidden-price contract.
    SELECT prices.product_id, prices.unit_price
    FROM public.get_storefront_product_prices(
      CASE
        WHEN v_is_staff AND NOT v_can_view_internal_price THEN ARRAY[]::uuid[]
        ELSE (SELECT pg_catalog.array_agg(id) FROM page_rows)
      END,
      1
    ) AS prices
    UNION ALL
    SELECT r.id AS product_id, NULL::numeric(15,2) AS unit_price
    FROM page_rows r
    WHERE v_is_staff AND NOT v_can_view_internal_price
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
            ) || CASE WHEN v_can_view_internal_price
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
REVOKE ALL ON FUNCTION public.get_storefront_catalog_page(text,uuid,integer,integer,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_storefront_catalog_page(text,uuid,integer,integer,boolean) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_catalog_page(text,uuid,integer,integer,boolean) IS
  'Tenant-scoped catalogue page. Public/customers resolve their applicable price; authorized admin/manager identities may see base_price; staff receive operational product and stock rows with display_price NULL and no internal-price fields.';

-- SOURCE: 20261117050210_authorization_v2_live_session_guard.sql
CREATE OR REPLACE FUNCTION public.current_authorization_decision(p_capability_key text)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_auth_user_id uuid:=auth.uid(); v_profile_id uuid:=public.current_profile_id();
 v_organization_id uuid; v_scope_kind text; v_grant_source text; v_approval_mode text; v_separation_of_duties boolean;
BEGIN
 IF v_auth_user_id IS NULL OR v_profile_id IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','A live authenticated session and active profile are required.');
 END IF;
 IF p_capability_key IS NULL OR pg_catalog.length(pg_catalog.btrim(p_capability_key))=0 THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Capability key is required.');
 END IF;
 SELECT p.organization_id INTO v_organization_id
 FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
 WHERE p.id=v_profile_id AND p.auth_user_id=v_auth_user_id AND p.is_active=true AND p.organization_id IS NOT NULL LIMIT 1;
 IF v_organization_id IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','An active organization membership is required.');
 END IF;
 SELECT c.scope_kind INTO v_scope_kind FROM public.authorization_capabilities c
 WHERE c.capability_key=p_capability_key AND c.is_active=true;
 IF NOT FOUND THEN RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Unknown or inactive capability.'); END IF;
 IF EXISTS(SELECT 1 FROM public.authorization_profile_denials d WHERE d.organization_id=v_organization_id AND d.profile_id=v_profile_id
  AND d.capability_key=p_capability_key AND d.is_active=true AND (d.expires_at IS NULL OR d.expires_at>statement_timestamp())) THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','An active explicit denial overrides all role grants.','scope_kind',v_scope_kind,'source','profile_explicit_deny');
 END IF;
 IF v_scope_kind<>'organization' THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','The required branch, warehouse, team, or resource relationship scope is not resolved for this operation.','scope_kind',v_scope_kind);
 END IF;
 IF p_capability_key='catalog.internal_prices.read' AND EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role='accountant') THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','Financial separation policy denies internal product pricing to identities with accountant scope.','scope_kind',v_scope_kind,'source','explicit_role_boundary');
 END IF;
 SELECT rc.grant_source,c.approval_mode,c.separation_of_duties INTO v_grant_source,v_approval_mode,v_separation_of_duties
 FROM public.authorization_role_capabilities rc JOIN public.user_roles ur ON ur.role=rc.role AND ur.profile_id=v_profile_id
 JOIN public.authorization_capabilities c ON c.capability_key=rc.capability_key AND c.is_active=true
 WHERE rc.capability_key=p_capability_key AND rc.valid_from<=statement_timestamp() AND (rc.expires_at IS NULL OR rc.expires_at>statement_timestamp())
 ORDER BY rc.role LIMIT 1;
 IF v_grant_source IS NULL THEN
  RETURN jsonb_build_object('decision','DENY','capability_key',p_capability_key,'reason','No active role grant exists for this capability.','scope_kind',v_scope_kind);
 END IF;
 RETURN jsonb_build_object('decision','PERMIT','capability_key',p_capability_key,'reason','An active server-side role grant satisfies the organization scope.',
  'scope_kind',v_scope_kind,'grant_source',v_grant_source,'approval_mode',v_approval_mode,'separation_of_duties',v_separation_of_duties);
END
$function$;
REVOKE ALL ON FUNCTION public.current_authorization_decision(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_authorization_decision(text) TO authenticated;
CREATE OR REPLACE FUNCTION public.set_authorization_profile_denial(
 p_target_profile_id uuid,p_capability_key text,p_reason text,p_expires_at timestamptz,p_is_active boolean
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_actor_profile_id uuid:=public.current_profile_id(); v_organization_id uuid;
 v_target public.profiles%ROWTYPE; v_existing public.authorization_profile_denials%ROWTYPE;
 v_previous jsonb; v_next jsonb; v_had_existing boolean:=false; v_changed boolean:=false;
BEGIN
 IF auth.uid() IS NULL OR v_actor_profile_id IS NULL OR NOT public.current_actor_has_capability('identity.roles.assign') THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='live administrator session with identity.roles.assign required';
 END IF;
 IF p_target_profile_id IS NULL OR p_capability_key IS NULL OR pg_catalog.btrim(p_capability_key)='' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='target profile and capability are required'; END IF;
 IF p_is_active AND (p_reason IS NULL OR pg_catalog.length(pg_catalog.btrim(p_reason))<5) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='an explicit denial reason of at least five characters is required'; END IF;
 IF p_expires_at IS NOT NULL AND p_expires_at<=statement_timestamp() THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='denial expiry must be in the future'; END IF;
 SELECT p.organization_id INTO v_organization_id FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
 WHERE p.id=v_actor_profile_id AND p.auth_user_id=auth.uid() AND p.is_active=true LIMIT 1;
 IF v_organization_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization administrator is required'; END IF;
 PERFORM 1 FROM public.organizations o WHERE o.id=v_organization_id FOR UPDATE;
 SELECT p.* INTO v_target FROM public.profiles p WHERE p.id=p_target_profile_id AND p.organization_id=v_organization_id AND p.is_active=true AND p.auth_user_id IS NOT NULL FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='target profile is outside the active organization or inactive'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.authorization_capabilities c WHERE c.capability_key=p_capability_key AND c.is_active=true) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unknown or inactive capability'; END IF;
 SELECT d.* INTO v_existing FROM public.authorization_profile_denials d WHERE d.organization_id=v_organization_id AND d.profile_id=v_target.id AND d.capability_key=p_capability_key FOR UPDATE;
 v_had_existing:=FOUND;
 IF p_is_active AND p_capability_key='identity.roles.assign'
  AND EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_target.id AND r.role='admin')
  AND NOT EXISTS(SELECT 1 FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id AND r.role='admin'
   WHERE p.organization_id=v_organization_id AND p.is_active=true AND p.auth_user_id IS NOT NULL AND p.id<>v_target.id) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='cannot deny role assignment to the last active organization administrator';
 END IF;
 IF p_is_active THEN
  IF v_had_existing AND v_existing.is_active AND v_existing.reason=pg_catalog.btrim(p_reason) AND v_existing.expires_at IS NOT DISTINCT FROM p_expires_at THEN
   RETURN jsonb_build_object('changed',false,'denial_id',v_existing.id,'is_active',true);
  END IF;
  IF v_had_existing THEN
   UPDATE public.authorization_profile_denials SET reason=pg_catalog.btrim(p_reason),is_active=true,expires_at=p_expires_at,updated_by=v_actor_profile_id,updated_at=statement_timestamp() WHERE id=v_existing.id;
  ELSE
   INSERT INTO public.authorization_profile_denials(organization_id,profile_id,capability_key,reason,is_active,expires_at,created_by,updated_by)
   VALUES(v_organization_id,v_target.id,p_capability_key,pg_catalog.btrim(p_reason),true,p_expires_at,v_actor_profile_id,v_actor_profile_id) RETURNING * INTO v_existing;
  END IF;
  v_changed:=true;
 ELSE
  IF NOT v_had_existing OR NOT v_existing.is_active THEN RETURN jsonb_build_object('changed',false,'denial_id',CASE WHEN v_had_existing THEN v_existing.id ELSE NULL END,'is_active',false); END IF;
  UPDATE public.authorization_profile_denials SET is_active=false,updated_by=v_actor_profile_id,updated_at=statement_timestamp() WHERE id=v_existing.id;
  v_changed:=true;
 END IF;
 v_previous:=CASE WHEN v_had_existing THEN jsonb_build_object('is_active',v_existing.is_active,'reason',v_existing.reason,'expires_at',v_existing.expires_at) ELSE NULL END;
 v_next:=jsonb_build_object('is_active',p_is_active,'reason',CASE WHEN p_is_active THEN pg_catalog.btrim(p_reason) ELSE v_existing.reason END,'expires_at',CASE WHEN p_is_active THEN p_expires_at ELSE v_existing.expires_at END);
 IF v_changed THEN
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_organization_id,v_actor_profile_id,'authorization.capability.explicit_deny.changed','profile_capability_denial',v_existing.id,v_previous,v_next);
 END IF;
 RETURN jsonb_build_object('changed',v_changed,'denial_id',v_existing.id,'is_active',p_is_active);
END
$function$;
REVOKE ALL ON FUNCTION public.set_authorization_profile_denial(uuid,text,text,timestamptz,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_authorization_profile_denial(uuid,text,text,timestamptz,boolean) TO authenticated;
CREATE OR REPLACE FUNCTION public.get_current_tenant_context()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile_id uuid:=public.current_profile_id(); v_organization_id uuid; v_warehouse_id uuid;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION USING ERRCODE='28000',MESSAGE='Authentication required'; END IF;
 IF v_profile_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='A live authenticated session and active profile are required'; END IF;
 SELECT p.organization_id INTO v_organization_id FROM public.profiles p WHERE p.id=v_profile_id AND p.auth_user_id=auth.uid() AND p.is_active=true LIMIT 1;
 IF v_organization_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='The profile has no organization scope'; END IF;
 SELECT w.id INTO v_warehouse_id FROM public.warehouses w WHERE w.organization_id=v_organization_id AND w.is_active=true ORDER BY w.created_at ASC,w.id ASC LIMIT 1;
 RETURN jsonb_build_object('profile_id',v_profile_id,'organization_id',v_organization_id,'warehouse_id',v_warehouse_id,
  'is_staff',EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','staff')),
  'can_manage_customers',EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','customer_manager')),
  'can_view_internal_product_prices',public.current_actor_has_capability('catalog.internal_prices.read'));
END
$function$;
REVOKE ALL ON FUNCTION public.get_current_tenant_context() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_current_tenant_context() TO authenticated;
NOTIFY pgrst, 'reload schema';
