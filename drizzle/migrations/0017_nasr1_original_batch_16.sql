-- SOURCE: 20261126100000_inventory_count_start_role_parity_upgrade.sql
INSERT INTO public.authorization_role_capabilities (
  role,
  capability_key,
  grant_source,
  valid_from,
  expires_at
)
SELECT
  source_grant.role,
  'inventory.count.start',
  'legacy-role-parity:' || source_grant.grant_source,
  source_grant.valid_from,
  source_grant.expires_at
FROM public.authorization_role_capabilities source_grant
JOIN public.authorization_capabilities source_capability
  ON source_capability.capability_key = source_grant.capability_key
 AND source_capability.is_active = true
 AND source_capability.scope_kind = 'warehouse'
JOIN public.authorization_capabilities target_capability
  ON target_capability.capability_key = 'inventory.count.start'
 AND target_capability.is_active = true
 AND target_capability.scope_kind = 'warehouse'
WHERE source_grant.capability_key = 'inventory.count.enter'
  -- Backfill only a wholly absent target matrix. If even one start grant is
  -- already present, it is policy state: a missing role may have been
  -- deliberately revoked and must not be silently restored.
  AND NOT EXISTS (
    SELECT 1
    FROM public.authorization_role_capabilities existing_target
    WHERE existing_target.capability_key = 'inventory.count.start'
  )
ON CONFLICT (role, capability_key) DO NOTHING;
DO $assert_count_start_role_parity$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM public.authorization_role_capabilities source_grant
    JOIN public.authorization_capabilities source_capability
      ON source_capability.capability_key = source_grant.capability_key
     AND source_capability.is_active = true
     AND source_capability.scope_kind = 'warehouse'
    JOIN public.authorization_capabilities target_capability
      ON target_capability.capability_key = 'inventory.count.start'
     AND target_capability.is_active = true
     AND target_capability.scope_kind = 'warehouse'
    WHERE source_grant.capability_key = 'inventory.count.enter'
  )
  AND NOT EXISTS (
    SELECT 1
    FROM public.authorization_role_capabilities existing_target
    WHERE existing_target.capability_key = 'inventory.count.start'
  ) THEN
    RAISE EXCEPTION 'inventory.count.start role parity backfill did not create the missing target matrix';
  END IF;
END
$assert_count_start_role_parity$;

-- SOURCE: 20261126110000_inventory_transfer_replay_endpoint_guard.sql
CREATE OR REPLACE FUNCTION public.transfer_inventory(
  p_product_id uuid,
  p_source_warehouse_id uuid,
  p_destination_warehouse_id uuid,
  p_quantity numeric,
  p_reason text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_product public.products%ROWTYPE;
  v_existing public.inventory_transfers%ROWTYPE;
  v_balance record;
  v_source_on_hand numeric(15,3);
  v_source_reserved numeric(15,3);
  v_source_available numeric(15,3);
  v_destination_on_hand numeric(15,3);
  v_destination_reserved numeric(15,3);
  v_source_available_after numeric(15,3);
  v_destination_available_after numeric(15,3);
  v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
  v_source_found boolean := false;
  v_destination_found boolean := false;
  v_warehouse_count integer := 0;
  v_transfer_id uuid;
  v_lot record; v_take numeric(15,3); v_remaining numeric(15,3); v_destination_batch_id uuid;
BEGIN
  PERFORM public.assert_inventory_transfer_scope_v2(p_source_warehouse_id,p_destination_warehouse_id);
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization required for inventory transfer';
  END IF;
  IF p_product_id IS NULL OR p_source_warehouse_id IS NULL OR p_destination_warehouse_id IS NULL
     OR p_source_warehouse_id=p_destination_warehouse_id THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product and two different warehouses are required';
  END IF;
  IF v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid inventory transfer idempotency key';
  END IF;
  IF p_quantity IS NULL OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity<=0 OR p_quantity>999999999999.999
     OR pg_catalog.round(p_quantity,3)<>p_quantity THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='transfer quantity must be positive with at most three decimals';
  END IF;
  IF v_reason IS NULL OR pg_catalog.char_length(v_reason)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='transfer reason must contain between 1 and 1000 characters';
  END IF;

  -- Lock and validate both live tenant endpoints before replaying an old idempotency result.
  FOR v_balance IN
    SELECT w.id FROM public.warehouses w
     WHERE w.id IN (p_source_warehouse_id,p_destination_warehouse_id)
       AND w.organization_id=v_org AND w.is_active
     ORDER BY w.id
     FOR SHARE
  LOOP
    v_warehouse_count:=v_warehouse_count+1;
  END LOOP;
  IF v_warehouse_count<>2 THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='source and destination warehouses must be active in this organization';
  END IF;

  -- Serialize retries with the same key. A reused key with a changed payload is rejected.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':inventory-transfer:' || v_key,0)
  );
  SELECT t.* INTO v_existing
    FROM public.inventory_transfers t
   WHERE t.organization_id=v_org AND t.idempotency_key=v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.product_id IS DISTINCT FROM p_product_id
       OR v_existing.source_warehouse_id IS DISTINCT FROM p_source_warehouse_id
       OR v_existing.destination_warehouse_id IS DISTINCT FROM p_destination_warehouse_id
       OR v_existing.quantity IS DISTINCT FROM p_quantity
       OR v_existing.reason IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'transfer_id',v_existing.id,'product_id',v_existing.product_id,
      'source_warehouse_id',v_existing.source_warehouse_id,
      'destination_warehouse_id',v_existing.destination_warehouse_id,
      'quantity',v_existing.quantity,'idempotent_replay',true
    );
  END IF;

  SELECT p.* INTO v_product
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_org AND p.status='active'
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='product is unavailable in this organization';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.inventory_balances ib
     WHERE ib.product_id=p_product_id AND ib.warehouse_id=p_source_warehouse_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='source warehouse has no stock balance for this product';
  END IF;

  -- The pair lock makes opposite-direction transfers for the same product deterministic
  -- and lets us safely create a zero destination balance when one does not yet exist.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      v_org::text || ':inventory-transfer-balance:' || p_product_id::text || ':' ||
      LEAST(p_source_warehouse_id::text,p_destination_warehouse_id::text) || ':' ||
      GREATEST(p_source_warehouse_id::text,p_destination_warehouse_id::text),1
    )
  );
  INSERT INTO public.inventory_balances(product_id,warehouse_id,quantity_on_hand,quantity_reserved,reorder_point)
  VALUES(p_product_id,p_destination_warehouse_id,0,0,coalesce(v_product.min_stock,0))
  ON CONFLICT(product_id,warehouse_id) DO NOTHING;

  FOR v_balance IN
    SELECT ib.warehouse_id,ib.quantity_on_hand,ib.quantity_reserved,ib.quantity_available
      FROM public.inventory_balances ib
     WHERE ib.product_id=p_product_id
       AND ib.warehouse_id IN (p_source_warehouse_id,p_destination_warehouse_id)
     ORDER BY ib.warehouse_id
     FOR UPDATE
  LOOP
    IF v_balance.warehouse_id=p_source_warehouse_id THEN
      v_source_found:=true;
      v_source_on_hand:=v_balance.quantity_on_hand;
      v_source_reserved:=v_balance.quantity_reserved;
      v_source_available:=v_balance.quantity_available;
    ELSIF v_balance.warehouse_id=p_destination_warehouse_id THEN
      v_destination_found:=true;
      v_destination_on_hand:=v_balance.quantity_on_hand;
      v_destination_reserved:=v_balance.quantity_reserved;
    END IF;
  END LOOP;
  IF NOT v_source_found OR NOT v_destination_found THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='could not lock both stock balances for transfer';
  END IF;
  IF v_source_reserved<0 OR v_source_on_hand<v_source_reserved OR v_source_available<p_quantity THEN
    RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='insufficient available stock for transfer';
  END IF;

  INSERT INTO public.inventory_transfers(
    organization_id,product_id,source_warehouse_id,destination_warehouse_id,
    quantity,reason,idempotency_key,created_by
  ) VALUES(
    v_org,p_product_id,p_source_warehouse_id,p_destination_warehouse_id,
    p_quantity,v_reason,v_key,v_actor
  ) RETURNING id INTO v_transfer_id;

  v_remaining:=p_quantity;
  FOR v_lot IN
    SELECT b.id,b.batch_number,b.expiry_date,b.received_at,b.unit_cost,b.quantity_on_hand,b.quantity_reserved
      FROM public.inventory_batches b
     WHERE b.organization_id=v_org AND b.product_id=p_product_id AND b.warehouse_id=p_source_warehouse_id
       AND b.quantity_on_hand>b.quantity_reserved
     ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.id FOR UPDATE
  LOOP
    EXIT WHEN v_remaining<=0;
    v_take:=LEAST(v_remaining,v_lot.quantity_on_hand-v_lot.quantity_reserved);
    IF v_take<=0 THEN CONTINUE; END IF;
    UPDATE public.inventory_batches SET quantity_on_hand=quantity_on_hand-v_take WHERE id=v_lot.id;
    INSERT INTO public.inventory_batches(
      organization_id,product_id,warehouse_id,parent_batch_id,batch_number,expiry_date,received_at,
      quantity_on_hand,quantity_reserved,unit_cost,source_type,source_reference_type,source_reference_id
    ) VALUES(v_org,p_product_id,p_destination_warehouse_id,v_lot.id,v_lot.batch_number,v_lot.expiry_date,v_lot.received_at,
      v_take,0,v_lot.unit_cost,'inventory_transfer','inventory_transfer',v_transfer_id)
    RETURNING id INTO v_destination_batch_id;
    INSERT INTO public.inventory_transfer_batch_items(
      organization_id,inventory_transfer_id,source_inventory_batch_id,destination_inventory_batch_id,quantity
    ) VALUES(v_org,v_transfer_id,v_lot.id,v_destination_batch_id,v_take);
    v_remaining:=v_remaining-v_take;
  END LOOP;
  IF v_remaining>0 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='source lots cannot satisfy transfer quantity'; END IF;
  UPDATE public.inventory_balances SET quantity_on_hand=quantity_on_hand-p_quantity,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
   WHERE product_id=p_product_id AND warehouse_id=p_source_warehouse_id RETURNING quantity_available INTO v_source_available_after;
  UPDATE public.inventory_balances SET quantity_on_hand=quantity_on_hand+p_quantity,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
   WHERE product_id=p_product_id AND warehouse_id=p_destination_warehouse_id RETURNING quantity_available INTO v_destination_available_after;
  INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
  SELECT p_product_id,p_source_warehouse_id,'transfer_out',-ti.quantity,v_source_available_after,'inventory_transfer',v_transfer_id,v_reason,v_actor,ti.source_inventory_batch_id
  FROM public.inventory_transfer_batch_items ti WHERE ti.inventory_transfer_id=v_transfer_id;
  INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
  SELECT p_product_id,p_destination_warehouse_id,'transfer_in',ti.quantity,v_destination_available_after,'inventory_transfer',v_transfer_id,v_reason,v_actor,ti.destination_inventory_batch_id
  FROM public.inventory_transfer_batch_items ti WHERE ti.inventory_transfer_id=v_transfer_id;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(
    v_org,v_actor,'inventory.transfer','inventory_transfer',v_transfer_id,
    pg_catalog.jsonb_build_object('source_quantity_on_hand',v_source_on_hand,'source_quantity_reserved',v_source_reserved,
      'destination_quantity_on_hand',v_destination_on_hand,'destination_quantity_reserved',v_destination_reserved),
    pg_catalog.jsonb_build_object('quantity',p_quantity,'source_warehouse_id',p_source_warehouse_id,
      'destination_warehouse_id',p_destination_warehouse_id,'source_quantity_available_after',v_source_available_after,
      'destination_quantity_available_after',v_destination_available_after,'reason',v_reason,'idempotency_key',v_key)
  );

  RETURN pg_catalog.jsonb_build_object(
    'transfer_id',v_transfer_id,'product_id',p_product_id,
    'source_warehouse_id',p_source_warehouse_id,
    'destination_warehouse_id',p_destination_warehouse_id,
    'quantity',p_quantity,'idempotent_replay',false,
    'source_quantity_available_after',v_source_available_after,
    'destination_quantity_available_after',v_destination_available_after
  );
END;
$$;
REVOKE ALL ON FUNCTION public.transfer_inventory(uuid,uuid,uuid,numeric,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.transfer_inventory(uuid,uuid,uuid,numeric,text,text) TO authenticated;
COMMENT ON FUNCTION public.transfer_inventory(uuid,uuid,uuid,numeric,text,text) IS
  'Atomic tenant-bound stock transfer with reserved-stock protection, deterministic row locking, idempotent replay, paired movement ledger entries and audit logging.';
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
  v_lot record; v_take numeric(15,3); v_remaining numeric(15,3); v_destination_batch_id uuid;
BEGIN
  PERFORM public.assert_inventory_transfer_scope_v2(p_source_warehouse_id,p_destination_warehouse_id);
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

  -- Lock and validate both live tenant endpoints before replaying an old idempotency result.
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

    v_remaining:=v_quantity;
    FOR v_lot IN
      SELECT b.id,b.batch_number,b.expiry_date,b.received_at,b.unit_cost,b.quantity_on_hand,b.quantity_reserved
        FROM public.inventory_batches b
       WHERE b.organization_id=v_org AND b.product_id=v_product_id AND b.warehouse_id=p_source_warehouse_id
         AND b.quantity_on_hand>b.quantity_reserved
       ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.id FOR UPDATE
    LOOP
      EXIT WHEN v_remaining<=0;
      v_take:=LEAST(v_remaining,v_lot.quantity_on_hand-v_lot.quantity_reserved);
      IF v_take<=0 THEN CONTINUE; END IF;
      UPDATE public.inventory_batches SET quantity_on_hand=quantity_on_hand-v_take WHERE id=v_lot.id;
      INSERT INTO public.inventory_batches(
        organization_id,product_id,warehouse_id,parent_batch_id,batch_number,expiry_date,received_at,
        quantity_on_hand,quantity_reserved,unit_cost,source_type,source_reference_type,source_reference_id
      ) VALUES(v_org,v_product_id,p_destination_warehouse_id,v_lot.id,v_lot.batch_number,v_lot.expiry_date,v_lot.received_at,
        v_take,0,v_lot.unit_cost,'inventory_transfer','inventory_transfer',v_transfer_id)
      RETURNING id INTO v_destination_batch_id;
      INSERT INTO public.inventory_transfer_batch_items(organization_id,inventory_transfer_id,source_inventory_batch_id,destination_inventory_batch_id,quantity)
      VALUES(v_org,v_transfer_id,v_lot.id,v_destination_batch_id,v_take);
      v_remaining:=v_remaining-v_take;
    END LOOP;
    IF v_remaining>0 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='source lots cannot satisfy batch transfer quantity'; END IF;
    UPDATE public.inventory_balances SET quantity_on_hand=quantity_on_hand-v_quantity,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
     WHERE product_id=v_product_id AND warehouse_id=p_source_warehouse_id RETURNING quantity_available INTO v_source_available_after;
    UPDATE public.inventory_balances SET quantity_on_hand=quantity_on_hand+v_quantity,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
     WHERE product_id=v_product_id AND warehouse_id=p_destination_warehouse_id RETURNING quantity_available INTO v_destination_available_after;
    INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
    SELECT v_product_id,p_source_warehouse_id,'transfer_out',-ti.quantity,v_source_available_after,'inventory_transfer',v_transfer_id,v_reason,v_actor,ti.source_inventory_batch_id
    FROM public.inventory_transfer_batch_items ti WHERE ti.inventory_transfer_id=v_transfer_id;
    INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
    SELECT v_product_id,p_destination_warehouse_id,'transfer_in',ti.quantity,v_destination_available_after,'inventory_transfer',v_transfer_id,v_reason,v_actor,ti.destination_inventory_batch_id
    FROM public.inventory_transfer_batch_items ti WHERE ti.inventory_transfer_id=v_transfer_id;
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

-- SOURCE: 20261126120000_catalog_product_details_authorization_v2.sql
DO $preflight$
BEGIN
  IF pg_catalog.to_regclass('public.authorization_capabilities') IS NULL
     OR pg_catalog.to_regclass('public.authorization_role_capabilities') IS NULL
     OR pg_catalog.to_regclass('public.authorization_profile_denials') IS NULL
     OR pg_catalog.to_regprocedure('public.current_actor_has_capability(text)') IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='Authorization V2 registry and capability decision function must be applied before product-details authorization';
  END IF;
END
$preflight$;
DO $seed$
DECLARE
  v_inserted integer;
BEGIN
  INSERT INTO public.authorization_capabilities(
    capability_key,domain,resource,action,sensitivity,scope_kind,
    approval_mode,separation_of_duties,state_requirements,legacy_operation_id
  ) VALUES(
    'catalog.product.details.manage','catalog','product_storefront_details','manage',
    'catalog','organization','none',false,
    '{"verified_facts_only":true,"tenant_scoped":true}'::jsonb,NULL
  )
  ON CONFLICT(capability_key) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  IF v_inserted=1 THEN
    INSERT INTO public.authorization_role_capabilities(
      role,capability_key,grant_source,valid_from,expires_at
    )
    VALUES
      ('admin','catalog.product.details.manage','migration:20261126120000',statement_timestamp(),NULL),
      ('manager','catalog.product.details.manage','migration:20261126120000',statement_timestamp(),NULL)
    ON CONFLICT(role,capability_key) DO NOTHING;
  END IF;
END
$seed$;
DO $rename$
BEGIN
  IF pg_catalog.to_regprocedure('public.get_admin_storefront_product_details_v2_legacy(uuid)') IS NULL THEN
    ALTER FUNCTION public.get_admin_storefront_product_details(uuid)
      RENAME TO get_admin_storefront_product_details_v2_legacy;
  END IF;

  IF pg_catalog.to_regprocedure(
    'public.save_admin_storefront_product_details_v2_legacy(uuid,text,text,text,boolean,jsonb,boolean,numeric,text,text,boolean,jsonb)'
  ) IS NULL THEN
    ALTER FUNCTION public.save_admin_storefront_product_details(
      uuid,text,text,text,boolean,jsonb,boolean,numeric,text,text,boolean,jsonb
    ) RENAME TO save_admin_storefront_product_details_v2_legacy;
  END IF;
END
$rename$;
CREATE OR REPLACE FUNCTION public.get_admin_storefront_product_details(p_product_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.current_actor_has_capability('catalog.product.details.manage') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='catalog.product.details.manage capability required';
  END IF;

  RETURN public.get_admin_storefront_product_details_v2_legacy(p_product_id);
END
$function$;
CREATE OR REPLACE FUNCTION public.save_admin_storefront_product_details(
  p_product_id uuid,
  p_brand_name text DEFAULT NULL,
  p_brand_name_en text DEFAULT NULL,
  p_country_of_origin_code text DEFAULT NULL,
  p_origin_verified boolean DEFAULT false,
  p_specifications jsonb DEFAULT '[]'::jsonb,
  p_specifications_verified boolean DEFAULT false,
  p_package_size_value numeric DEFAULT NULL,
  p_package_size_unit text DEFAULT NULL,
  p_carton_unit_name text DEFAULT NULL,
  p_packaging_verified boolean DEFAULT false,
  p_relations jsonb DEFAULT '[]'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  IF auth.uid() IS NULL
     OR NOT public.current_actor_has_capability('catalog.product.details.manage') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='catalog.product.details.manage capability required';
  END IF;

  RETURN public.save_admin_storefront_product_details_v2_legacy(
    p_product_id,p_brand_name,p_brand_name_en,p_country_of_origin_code,p_origin_verified,
    p_specifications,p_specifications_verified,p_package_size_value,p_package_size_unit,
    p_carton_unit_name,p_packaging_verified,p_relations
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_admin_storefront_product_details_v2_legacy(uuid)
  FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.save_admin_storefront_product_details_v2_legacy(
  uuid,text,text,text,boolean,jsonb,boolean,numeric,text,text,boolean,jsonb
) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.get_admin_storefront_product_details(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_admin_storefront_product_details(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.save_admin_storefront_product_details(
  uuid,text,text,text,boolean,jsonb,boolean,numeric,text,text,boolean,jsonb
) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_admin_storefront_product_details(
  uuid,text,text,text,boolean,jsonb,boolean,numeric,text,text,boolean,jsonb
) TO authenticated;
COMMENT ON FUNCTION public.get_admin_storefront_product_details(uuid) IS
  'Reads same-tenant management product facts only when Authorization V2 grants catalog.product.details.manage; legacy profile and role checks remain enforced.';
COMMENT ON FUNCTION public.save_admin_storefront_product_details(uuid,text,text,text,boolean,jsonb,boolean,numeric,text,text,boolean,jsonb) IS
  'Writes same-tenant management product facts only when Authorization V2 grants catalog.product.details.manage; legacy profile, role, validation and audit checks remain enforced.';

-- SOURCE: 20261126130000_onyx_stock_balance_as_of_guard.sql
ALTER TABLE public.onyx_inventory_reconciliation_commands
  ADD COLUMN IF NOT EXISTS source_as_of_date date;
ALTER TABLE public.onyx_inventory_reconciliation_items
  ADD COLUMN IF NOT EXISTS source_as_of_date date;
CREATE OR REPLACE FUNCTION public.guard_onyx_inventory_reconciliation_as_of_date()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid;
  v_snapshot_id uuid;
  v_warehouse_id uuid;
  v_command_status text;
  v_command_as_of_date date;
  v_source public.onyx_snapshot_rows%ROWTYPE;
  v_source_as_of_text text;
  v_source_as_of_date date;
  v_source_item_code text;
  v_cutoff timestamptz;
  v_latest_movement_at timestamptz;
  v_balance_updated_at timestamptz;
  v_balance_last_movement_at timestamptz;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF NEW.source_as_of_date IS DISTINCT FROM OLD.source_as_of_date THEN
      RAISE EXCEPTION USING ERRCODE = '55000',
        MESSAGE = 'Onyx reconciliation source as_of_date is immutable after preview';
    END IF;
    RETURN NEW;
  END IF;

  SELECT c.organization_id, c.snapshot_id, c.warehouse_id, c.status, c.source_as_of_date
    INTO v_org, v_snapshot_id, v_warehouse_id, v_command_status, v_command_as_of_date
    FROM public.onyx_inventory_reconciliation_commands c
   WHERE c.id = NEW.command_id
   FOR UPDATE;

  IF NOT FOUND OR v_org IS DISTINCT FROM NEW.organization_id OR v_command_status <> 'previewed' THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'Onyx source date can only be bound to a preview command in the same organization';
  END IF;

  SELECT r.* INTO v_source
    FROM public.onyx_snapshot_rows r
   WHERE r.id = NEW.snapshot_row_id
     AND r.snapshot_id = v_snapshot_id
     AND r.organization_id = v_org
   FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'Onyx source row is not part of the selected organization snapshot';
  END IF;

  IF NEW.source_row_hash IS DISTINCT FROM v_source.row_hash
     OR NEW.source_row_hash IS DISTINCT FROM pg_catalog.md5(v_source.data::text) THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'Onyx source row hash is missing or does not match its immutable payload';
  END IF;

  v_source_item_code := COALESCE(
    NULLIF(pg_catalog.btrim(v_source.data->>'item_code'), ''),
    v_source.canonical_key
  );
  IF NEW.item_code IS DISTINCT FROM v_source_item_code
     OR NOT EXISTS (
       SELECT 1
         FROM public.products p
        WHERE p.id = NEW.product_id
          AND p.organization_id = v_org
          AND p.item_code = v_source_item_code
          AND p.status = 'active'
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'Onyx source date row is not bound to the same active tenant product';
  END IF;

  v_source_as_of_text := NULLIF(pg_catalog.btrim(v_source.data->>'as_of_date'), '');
  IF v_source_as_of_text IS NULL OR v_source_as_of_text !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'Onyx StockBalances row requires a real YYYY-MM-DD as_of_date';
  END IF;

  BEGIN
    v_source_as_of_date := v_source_as_of_text::date;
  EXCEPTION
    WHEN datetime_field_overflow OR invalid_datetime_format THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'Onyx StockBalances as_of_date is not a valid calendar date';
  END;

  IF pg_catalog.to_char(v_source_as_of_date, 'YYYY-MM-DD') <> v_source_as_of_text THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'Onyx StockBalances as_of_date must use canonical YYYY-MM-DD format';
  END IF;

  IF v_source_as_of_date > (pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::date THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'Onyx StockBalances as_of_date cannot be in the future';
  END IF;

  IF v_command_as_of_date IS NOT NULL
     AND v_command_as_of_date IS DISTINCT FROM v_source_as_of_date THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'all rows in one warehouse reconciliation must share the same as_of_date';
  END IF;

  -- A date-only source is treated as a close-of-day snapshot. No later UTC-day
  -- balance update, last movement, or movement-ledger event may be overwritten.
  v_cutoff := ((v_source_as_of_date + 1)::timestamp without time zone AT TIME ZONE 'UTC');

  SELECT pg_catalog.max(m.created_at)
    INTO v_latest_movement_at
    FROM public.inventory_movements m
   WHERE m.product_id = NEW.product_id
     AND m.warehouse_id = v_warehouse_id;

  SELECT b.updated_at, b.last_movement_at
    INTO v_balance_updated_at, v_balance_last_movement_at
    FROM public.inventory_balances b
   WHERE b.product_id = NEW.product_id
     AND b.warehouse_id = v_warehouse_id;

  IF (v_latest_movement_at IS NOT NULL AND v_latest_movement_at >= v_cutoff)
     OR (v_balance_updated_at IS NOT NULL AND v_balance_updated_at >= v_cutoff)
     OR (v_balance_last_movement_at IS NOT NULL AND v_balance_last_movement_at >= v_cutoff) THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'Onyx StockBalances source is stale: a later stock movement or balance update exists; import a newer snapshot';
  END IF;

  IF v_command_as_of_date IS NULL THEN
    UPDATE public.onyx_inventory_reconciliation_commands
       SET source_as_of_date = v_source_as_of_date
     WHERE id = NEW.command_id
       AND organization_id = v_org
       AND source_as_of_date IS NULL;
  END IF;

  NEW.source_as_of_date := v_source_as_of_date;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_onyx_inventory_reconciliation_as_of_date() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS onyx_inventory_reconciliation_item_as_of_guard
  ON public.onyx_inventory_reconciliation_items;
CREATE TRIGGER onyx_inventory_reconciliation_item_as_of_guard
BEFORE INSERT OR UPDATE OF source_as_of_date
ON public.onyx_inventory_reconciliation_items
FOR EACH ROW
EXECUTE FUNCTION public.guard_onyx_inventory_reconciliation_as_of_date();
CREATE OR REPLACE FUNCTION public.guard_onyx_inventory_reconciliation_command_as_of_date()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF OLD.source_as_of_date IS NOT NULL
     AND NEW.source_as_of_date IS DISTINCT FROM OLD.source_as_of_date THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'Onyx reconciliation command source_as_of_date is immutable';
  END IF;

  IF OLD.status = 'previewed' AND NEW.status = 'applied'
     AND NEW.source_as_of_date IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'legacy Onyx preview has no verified source as_of_date and cannot be applied; create a new preview';
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_onyx_inventory_reconciliation_command_as_of_date() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS onyx_inventory_reconciliation_command_as_of_guard
  ON public.onyx_inventory_reconciliation_commands;
CREATE TRIGGER onyx_inventory_reconciliation_command_as_of_guard
BEFORE UPDATE OF status, source_as_of_date
ON public.onyx_inventory_reconciliation_commands
FOR EACH ROW
EXECUTE FUNCTION public.guard_onyx_inventory_reconciliation_command_as_of_date();
CREATE OR REPLACE FUNCTION public.list_onyx_inventory_reconciliation_commands(p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active staff organization required to read Onyx reconciliation history';
  END IF;
  IF p_snapshot_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.onyx_snapshots s
     WHERE s.id = p_snapshot_id AND s.organization_id = v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'Onyx snapshot is unavailable in the current organization';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'command_id', c.id,
    'snapshot_id', c.snapshot_id,
    'warehouse_id', c.warehouse_id,
    'warehouse_name', w.name,
    'warehouse_code', w.code,
    'status', c.status,
    'reason', c.reason,
    'source_as_of_date', c.source_as_of_date,
    'source_row_count', c.source_row_count,
    'adjusted_lines', c.adjusted_lines,
    'created_at', c.created_at,
    'applied_at', c.applied_at,
    'rolled_back_at', c.rolled_back_at
  ) ORDER BY c.created_at DESC, c.id DESC), '[]'::jsonb)
    INTO v_result
    FROM (
      SELECT *
        FROM public.onyx_inventory_reconciliation_commands
       WHERE organization_id = v_org
         AND snapshot_id = p_snapshot_id
       ORDER BY created_at DESC, id DESC
       LIMIT 50
    ) c
    JOIN public.warehouses w
      ON w.id = c.warehouse_id
     AND w.organization_id = v_org;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.list_onyx_inventory_reconciliation_commands(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_onyx_inventory_reconciliation_commands(uuid) TO authenticated;
COMMENT ON COLUMN public.onyx_inventory_reconciliation_commands.source_as_of_date IS
  'Immutable source StockBalances as_of_date; all rows in one warehouse command must share this close-of-UTC-day date.';
COMMENT ON COLUMN public.onyx_inventory_reconciliation_items.source_as_of_date IS
  'The immutable as_of_date copied and verified from this item source row at preview time.';
COMMENT ON FUNCTION public.guard_onyx_inventory_reconciliation_as_of_date() IS
  'Binds source rows to a canonical shared as_of_date and rejects snapshots older than current balance updates or movement-ledger events.';
COMMENT ON FUNCTION public.guard_onyx_inventory_reconciliation_command_as_of_date() IS
  'Prevents changing the verified source date and blocks application of pre-guard legacy previews without a dated source manifest.';

-- SOURCE: 20261126140000_onyx_reconciliation_fefo_batch_manifest.sql
ALTER TABLE public.onyx_inventory_reconciliation_items
  ADD COLUMN baseline_batch_manifest jsonb,
  ADD COLUMN applied_batch_manifest jsonb;
CREATE OR REPLACE FUNCTION public.get_onyx_inventory_batch_manifest(
  p_organization_id uuid,
  p_product_id uuid,
  p_warehouse_id uuid
)
RETURNS jsonb
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path=''
AS $function$
  SELECT coalesce(pg_catalog.jsonb_agg(l.row_value ORDER BY l.id),'[]'::jsonb)
    FROM (
      SELECT b.id,pg_catalog.to_jsonb(b) AS row_value
        FROM public.inventory_batches b
        JOIN public.products p
          ON p.id=b.product_id AND p.organization_id=b.organization_id
        JOIN public.warehouses w
          ON w.id=b.warehouse_id AND w.organization_id=b.organization_id
       WHERE b.organization_id=p_organization_id
         AND b.product_id=p_product_id
         AND b.warehouse_id=p_warehouse_id
       ORDER BY b.id
       FOR UPDATE OF b
    ) AS l
$function$;
REVOKE ALL ON FUNCTION public.get_onyx_inventory_batch_manifest(uuid,uuid,uuid)
  FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.capture_onyx_inventory_batch_manifests()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_warehouse_id uuid;
  v_manifest jsonb;
  v_validated_item_id text;
BEGIN
  IF TG_OP='INSERT' THEN
    SELECT c.warehouse_id INTO v_warehouse_id
      FROM public.onyx_inventory_reconciliation_commands c
     WHERE c.id=NEW.command_id
       AND c.organization_id=NEW.organization_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501',
        MESSAGE='Onyx batch manifest requires a current tenant reconciliation command';
    END IF;
    NEW.baseline_batch_manifest:=public.get_onyx_inventory_batch_manifest(
      NEW.organization_id,NEW.product_id,v_warehouse_id
    );
    NEW.applied_batch_manifest:=NULL;
    RETURN NEW;
  END IF;

  IF NEW.applied_delta IS DISTINCT FROM OLD.applied_delta
     OR NEW.applied_quantity_on_hand IS DISTINCT FROM OLD.applied_quantity_on_hand THEN
    IF OLD.baseline_batch_manifest IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='55000',
        MESSAGE='Onyx preview predates FEFO batch manifests; create a fresh preview before applying';
    END IF;

    IF coalesce(NEW.applied_delta,0)<>0 THEN
      v_validated_item_id:=NULLIF(
        pg_catalog.current_setting('nasr.onyx_reconciliation.validated_item_id',true),''
      );
      IF v_validated_item_id IS DISTINCT FROM NEW.id::text THEN
        RAISE EXCEPTION USING ERRCODE='55000',
          MESSAGE='Onyx stock application did not validate the original FEFO batch manifest';
      END IF;
    ELSE
      SELECT c.warehouse_id INTO v_warehouse_id
        FROM public.onyx_inventory_reconciliation_commands c
       WHERE c.id=NEW.command_id
         AND c.organization_id=NEW.organization_id;
      v_manifest:=public.get_onyx_inventory_batch_manifest(
        NEW.organization_id,NEW.product_id,v_warehouse_id
      );
      IF v_manifest IS DISTINCT FROM OLD.baseline_batch_manifest THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='FEFO batch distribution changed after Onyx preview; create a new preview';
      END IF;
    END IF;

    SELECT c.warehouse_id INTO v_warehouse_id
      FROM public.onyx_inventory_reconciliation_commands c
     WHERE c.id=NEW.command_id
       AND c.organization_id=NEW.organization_id;
    NEW.applied_batch_manifest:=public.get_onyx_inventory_batch_manifest(
      NEW.organization_id,NEW.product_id,v_warehouse_id
    );
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.capture_onyx_inventory_batch_manifests()
  FROM PUBLIC,anon,authenticated;
CREATE TRIGGER onyx_inventory_item_batch_manifest_capture
  BEFORE INSERT OR UPDATE OF applied_delta,applied_quantity_on_hand
  ON public.onyx_inventory_reconciliation_items
  FOR EACH ROW
  EXECUTE FUNCTION public.capture_onyx_inventory_batch_manifests();
CREATE OR REPLACE FUNCTION public.guard_onyx_inventory_batch_manifest_balance_write()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_apply_command_text text;
  v_rollback_command_text text;
  v_command_id uuid;
  v_item public.onyx_inventory_reconciliation_items%ROWTYPE;
  v_warehouse_id uuid;
  v_manifest jsonb;
BEGIN
  v_apply_command_text:=NULLIF(
    pg_catalog.current_setting('nasr.onyx_reconciliation.apply_command_id',true),''
  );
  v_rollback_command_text:=NULLIF(
    pg_catalog.current_setting('nasr.onyx_reconciliation.rollback_command_id',true),''
  );

  IF v_apply_command_text IS NOT NULL THEN
    v_command_id:=v_apply_command_text::uuid;
    SELECT i.*
      INTO v_item
      FROM public.onyx_inventory_reconciliation_items i
      JOIN public.onyx_inventory_reconciliation_commands c
        ON c.id=i.command_id AND c.organization_id=i.organization_id
     WHERE c.id=v_command_id
       AND c.status='previewed'
       AND i.product_id=NEW.product_id
       AND c.warehouse_id=NEW.warehouse_id
     FOR UPDATE OF i;
    IF FOUND THEN
      v_warehouse_id:=NEW.warehouse_id;
      IF OLD.quantity_on_hand IS DISTINCT FROM v_item.baseline_quantity_on_hand
         OR OLD.quantity_reserved IS DISTINCT FROM v_item.baseline_quantity_reserved
         OR NEW.quantity_on_hand IS DISTINCT FROM v_item.source_quantity
         OR NEW.quantity_reserved IS DISTINCT FROM v_item.baseline_quantity_reserved THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='aggregate stock changed outside the Onyx preview baseline';
      END IF;
      IF v_item.baseline_batch_manifest IS NULL THEN
        RAISE EXCEPTION USING ERRCODE='55000',
          MESSAGE='Onyx preview predates FEFO batch manifests; create a fresh preview before applying';
      END IF;
      v_manifest:=public.get_onyx_inventory_batch_manifest(
        v_item.organization_id,v_item.product_id,v_warehouse_id
      );
      IF v_manifest IS DISTINCT FROM v_item.baseline_batch_manifest THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='FEFO batch quantities or expiry lineage changed after Onyx preview';
      END IF;
      PERFORM pg_catalog.set_config(
        'nasr.onyx_reconciliation.validated_item_id',v_item.id::text,true
      );
    END IF;
    RETURN NEW;
  END IF;

  IF v_rollback_command_text IS NOT NULL THEN
    v_command_id:=v_rollback_command_text::uuid;
    SELECT i.*
      INTO v_item
      FROM public.onyx_inventory_reconciliation_items i
      JOIN public.onyx_inventory_reconciliation_commands c
        ON c.id=i.command_id AND c.organization_id=i.organization_id
     WHERE c.id=v_command_id
       AND c.status='applied'
       AND i.product_id=NEW.product_id
       AND c.warehouse_id=NEW.warehouse_id
     FOR UPDATE OF i;
    IF FOUND THEN
      v_warehouse_id:=NEW.warehouse_id;
      IF OLD.quantity_on_hand IS DISTINCT FROM v_item.applied_quantity_on_hand
         OR OLD.quantity_reserved IS DISTINCT FROM v_item.applied_quantity_reserved
         OR NEW.quantity_on_hand IS DISTINCT FROM v_item.baseline_quantity_on_hand
         OR NEW.quantity_reserved IS DISTINCT FROM v_item.baseline_quantity_reserved THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='Onyx rollback balance transition does not match the immutable applied manifest';
      END IF;
      IF v_item.baseline_batch_manifest IS NULL OR v_item.applied_batch_manifest IS NULL THEN
        RAISE EXCEPTION USING ERRCODE='55000',
          MESSAGE='Applied Onyx command has no FEFO batch manifests; rollback requires manual review';
      END IF;
      v_manifest:=public.get_onyx_inventory_batch_manifest(
        v_item.organization_id,v_item.product_id,v_warehouse_id
      );
      IF v_manifest IS DISTINCT FROM v_item.applied_batch_manifest THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='FEFO batches changed after Onyx apply; compensating rollback was denied';
      END IF;
      PERFORM pg_catalog.set_config(
        'nasr.onyx_reconciliation.validated_item_id',v_item.id::text,true
      );
    END IF;
    RETURN NEW;
  END IF;

  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.guard_onyx_inventory_batch_manifest_balance_write()
  FROM PUBLIC,anon,authenticated;
CREATE TRIGGER onyx_inventory_batch_manifest_balance_guard
  BEFORE UPDATE OF quantity_on_hand,quantity_reserved
  ON public.inventory_balances
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_onyx_inventory_batch_manifest_balance_write();
CREATE OR REPLACE FUNCTION public.guard_onyx_inventory_batch_manifest_rollback_item()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_warehouse_id uuid;
  v_manifest jsonb;
  v_validated_item_id text;
BEGIN
  IF OLD.rolled_back_at IS NOT NULL OR NEW.rolled_back_at IS NULL THEN
    RETURN NEW;
  END IF;
  IF OLD.baseline_batch_manifest IS NULL OR OLD.applied_batch_manifest IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='Applied Onyx command has no FEFO batch manifests; rollback requires manual review';
  END IF;

  IF coalesce(OLD.applied_delta,0)<>0 THEN
    v_validated_item_id:=NULLIF(
      pg_catalog.current_setting('nasr.onyx_reconciliation.validated_item_id',true),''
    );
    IF v_validated_item_id IS DISTINCT FROM OLD.id::text THEN
      RAISE EXCEPTION USING ERRCODE='55000',
        MESSAGE='Onyx rollback did not validate the applied FEFO batch manifest';
    END IF;
  ELSE
    SELECT c.warehouse_id INTO v_warehouse_id
      FROM public.onyx_inventory_reconciliation_commands c
     WHERE c.id=OLD.command_id AND c.organization_id=OLD.organization_id;
    v_manifest:=public.get_onyx_inventory_batch_manifest(
      OLD.organization_id,OLD.product_id,v_warehouse_id
    );
    IF v_manifest IS DISTINCT FROM OLD.applied_batch_manifest THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='FEFO batch quantities changed after zero-delta Onyx apply';
    END IF;
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.guard_onyx_inventory_batch_manifest_rollback_item()
  FROM PUBLIC,anon,authenticated;
CREATE TRIGGER onyx_inventory_batch_manifest_rollback_guard
  BEFORE UPDATE OF rolled_back_at
  ON public.onyx_inventory_reconciliation_items
  FOR EACH ROW
  EXECUTE FUNCTION public.guard_onyx_inventory_batch_manifest_rollback_item();
CREATE OR REPLACE FUNCTION public.restore_onyx_inventory_batch_manifest()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_warehouse_id uuid;
  v_batch record;
  v_on_hand numeric(15,3);
  v_reserved numeric(15,3);
BEGIN
  IF OLD.rolled_back_at IS NOT NULL OR NEW.rolled_back_at IS NULL THEN
    RETURN NEW;
  END IF;
  SELECT c.warehouse_id INTO v_warehouse_id
    FROM public.onyx_inventory_reconciliation_commands c
   WHERE c.id=NEW.command_id AND c.organization_id=NEW.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='Onyx rollback warehouse is unavailable for batch restoration';
  END IF;

  FOR v_batch IN
    SELECT x.id,x.quantity_on_hand,x.quantity_reserved
      FROM pg_catalog.jsonb_to_recordset(NEW.baseline_batch_manifest)
        AS x(id uuid,quantity_on_hand numeric(15,3),quantity_reserved numeric(15,3))
     ORDER BY x.id
  LOOP
    UPDATE public.inventory_batches b
       SET quantity_on_hand=v_batch.quantity_on_hand,
           quantity_reserved=v_batch.quantity_reserved
     WHERE b.id=v_batch.id
       AND b.organization_id=NEW.organization_id
       AND b.product_id=NEW.product_id
       AND b.warehouse_id=v_warehouse_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='55000',
        MESSAGE='An original Onyx FEFO batch disappeared; exact restoration was refused';
    END IF;
  END LOOP;

  -- Keep zero-quantity rows for lineage; never delete a lot that may be referenced by
  -- an immutable movement. Remove only the Onyx-created quantity from non-baseline lots.
  UPDATE public.inventory_batches b
     SET quantity_on_hand=0,quantity_reserved=0
   WHERE b.organization_id=NEW.organization_id
     AND b.product_id=NEW.product_id
     AND b.warehouse_id=v_warehouse_id
     AND NOT EXISTS (
       SELECT 1
         FROM pg_catalog.jsonb_array_elements(NEW.baseline_batch_manifest) AS original(value)
        WHERE original.value->>'id'=b.id::text
     );

  SELECT coalesce(pg_catalog.sum(b.quantity_on_hand),0)::numeric(15,3),
         coalesce(pg_catalog.sum(b.quantity_reserved),0)::numeric(15,3)
    INTO v_on_hand,v_reserved
    FROM public.inventory_batches b
   WHERE b.organization_id=NEW.organization_id
     AND b.product_id=NEW.product_id
     AND b.warehouse_id=v_warehouse_id;
  IF v_on_hand IS DISTINCT FROM NEW.baseline_quantity_on_hand
     OR v_reserved IS DISTINCT FROM NEW.baseline_quantity_reserved THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='Restored FEFO batch totals do not match the original Onyx stock baseline';
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.restore_onyx_inventory_batch_manifest()
  FROM PUBLIC,anon,authenticated;
CREATE TRIGGER onyx_inventory_batch_manifest_restore
  AFTER UPDATE OF rolled_back_at
  ON public.onyx_inventory_reconciliation_items
  FOR EACH ROW
  EXECUTE FUNCTION public.restore_onyx_inventory_batch_manifest();
ALTER FUNCTION public.apply_onyx_inventory_reconciliation(uuid,text)
  RENAME TO apply_onyx_inventory_reconciliation_unwrapped;
REVOKE ALL ON FUNCTION public.apply_onyx_inventory_reconciliation_unwrapped(uuid,text)
  FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.apply_onyx_inventory_reconciliation(
  p_command_id uuid,p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  PERFORM pg_catalog.set_config(
    'nasr.onyx_reconciliation.apply_command_id',coalesce(p_command_id::text,''),true
  );
  PERFORM pg_catalog.set_config(
    'nasr.onyx_reconciliation.rollback_command_id','',true
  );
  PERFORM pg_catalog.set_config(
    'nasr.onyx_reconciliation.validated_item_id','',true
  );
  RETURN public.apply_onyx_inventory_reconciliation_unwrapped(
    p_command_id,p_idempotency_key
  );
END
$function$;
REVOKE ALL ON FUNCTION public.apply_onyx_inventory_reconciliation(uuid,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.apply_onyx_inventory_reconciliation(uuid,text)
  TO authenticated;
ALTER FUNCTION public.rollback_onyx_inventory_reconciliation(uuid,text,text)
  RENAME TO rollback_onyx_inventory_reconciliation_unwrapped;
REVOKE ALL ON FUNCTION public.rollback_onyx_inventory_reconciliation_unwrapped(uuid,text,text)
  FROM PUBLIC,anon,authenticated;
CREATE FUNCTION public.rollback_onyx_inventory_reconciliation(
  p_command_id uuid,p_idempotency_key text,p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  PERFORM pg_catalog.set_config(
    'nasr.onyx_reconciliation.rollback_command_id',coalesce(p_command_id::text,''),true
  );
  PERFORM pg_catalog.set_config(
    'nasr.onyx_reconciliation.apply_command_id','',true
  );
  PERFORM pg_catalog.set_config(
    'nasr.onyx_reconciliation.validated_item_id','',true
  );
  RETURN public.rollback_onyx_inventory_reconciliation_unwrapped(
    p_command_id,p_idempotency_key,p_reason
  );
END
$function$;
REVOKE ALL ON FUNCTION public.rollback_onyx_inventory_reconciliation(uuid,text,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.rollback_onyx_inventory_reconciliation(uuid,text,text)
  TO authenticated;
COMMENT ON COLUMN public.onyx_inventory_reconciliation_items.baseline_batch_manifest IS
  'Immutable FEFO lot subledger at preview time; preserves exact lot IDs, expiry and source metadata for compensating rollback.';
COMMENT ON COLUMN public.onyx_inventory_reconciliation_items.applied_batch_manifest IS
  'Immutable FEFO lot subledger after the Onyx aggregate update and batch synchronization triggers completed.';
COMMENT ON FUNCTION public.get_onyx_inventory_batch_manifest(uuid,uuid,uuid) IS
  'Private, deterministic row-locked snapshot of every tenant/product/warehouse FEFO batch row.';
COMMENT ON FUNCTION public.apply_onyx_inventory_reconciliation(uuid,text) IS
  'Manager/admin Onyx apply with an exact pre-apply FEFO manifest check and post-trigger applied manifest capture.';
COMMENT ON FUNCTION public.rollback_onyx_inventory_reconciliation(uuid,text,text) IS
  'Manager/admin compensating rollback restores the exact pre-apply FEFO lot quantities and expiry lineage; later or unrecorded lot changes fail closed.';

-- SOURCE: 20261126141000_product_gross_margin_batch_cogs.sql
CREATE OR REPLACE FUNCTION public.fetch_product_gross_margin_by_invoice_source(
  p_from date,
  p_to date,
  p_as_of timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_currency text;
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_as_of timestamptz:=coalesce(p_as_of,pg_catalog.clock_timestamp());
  v_invoice_count integer:=0;
  v_invoice_line_count integer:=0;
  v_invoices_without_lines integer:=0;
  v_unmapped_line_count integer:=0;
  v_invalid_credit_line_count integer:=0;
  v_product_count integer:=0;
  v_verified_product_count integer:=0;
  v_products jsonb:='[]'::jsonb;
  v_evidence jsonb:='[]'::jsonb;
  v_status text;
  v_complete boolean:=false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL
     OR NOT public.can_manage_finance()
     OR NOT EXISTS(
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active finance manager permission required for product gross margin';
  END IF;

  SELECT o.organization_id,org.currency
    INTO v_org,v_currency
    FROM public.profiles o
    JOIN public.organizations org ON org.id=o.organization_id AND org.is_active
   WHERE o.id=v_actor AND o.auth_user_id=auth.uid() AND o.is_active;

  IF v_org IS NULL OR v_currency IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active organization and currency are required for product gross margin';
  END IF;

  IF p_from IS NULL OR p_to IS NULL OR p_from>p_to
     OR p_to-p_from>365
     OR v_as_of IS NULL
     OR p_to<>(v_as_of AT TIME ZONE 'UTC')::date
     OR v_as_of>v_now+interval '5 minutes'
     OR v_as_of<v_now-interval '5 minutes' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='product gross margin period must be a current bounded UTC window';
  END IF;

  WITH RECURSIVE invoice_scope AS MATERIALIZED (
    SELECT ci.id AS invoice_id,ci.order_id,ci.organization_id,
           ci.currency,ci.issued_at
      FROM public.customer_invoices ci
     WHERE ci.organization_id=v_org
       AND ci.status IN ('issued','partially_paid','paid')
       AND ci.issued_at>=(p_from::timestamp AT TIME ZONE 'UTC')
       AND ci.issued_at<((p_to+1)::timestamp AT TIME ZONE 'UTC')
       AND ci.issued_at<=v_as_of
  ),
  invoice_line_base AS MATERIALIZED (
    SELECT
      scope.invoice_id,scope.order_id,scope.currency,scope.issued_at,
      cii.id AS invoice_item_id,cii.order_item_id,cii.product_id,
      cii.description AS product_label,cii.unit AS unit_of_measure,
      cii.quantity,cii.line_total,
      oi.id AS resolved_order_item_id,oi.order_id AS resolved_order_id,
      oi.product_id AS order_product_id,oi.unit_snapshot AS order_unit,
      oi.quantity AS order_quantity,oi.line_total AS order_line_total,
      p.id AS resolved_product_id
    FROM invoice_scope scope
    JOIN public.customer_invoice_items cii
      ON cii.organization_id=scope.organization_id
     AND cii.invoice_id=scope.invoice_id
    LEFT JOIN public.order_items oi
      ON oi.id=cii.order_item_id
     AND oi.order_id=scope.order_id
    LEFT JOIN public.products p
      ON p.id=cii.product_id
     AND p.organization_id=scope.organization_id
  ),
  credit_rollup AS (
    SELECT
      il.invoice_item_id,
      coalesce(sum(cmi.credited_subtotal) FILTER(
        WHERE cm.status='posted'
          AND cm.posted_at IS NOT NULL
          AND cm.posted_at<=v_as_of
          AND cm.organization_id=v_org
          AND cm.invoice_id=il.invoice_id
          AND cm.currency=il.currency
          AND cmi.product_id IS NOT DISTINCT FROM il.product_id
          AND cmi.order_item_id IS NOT DISTINCT FROM il.order_item_id
      ),0)::numeric(18,2) AS posted_credit_amount,
      count(*) FILTER(
        WHERE cmi.id IS NOT NULL
          AND (
            cm.id IS NULL
            OR (cm.status='posted' AND cm.posted_at IS NOT NULL AND cm.posted_at<=v_as_of
              AND (
                cm.organization_id IS DISTINCT FROM v_org
                OR cm.invoice_id IS DISTINCT FROM il.invoice_id
                OR cm.currency IS DISTINCT FROM il.currency
                OR cmi.product_id IS DISTINCT FROM il.product_id
                OR cmi.order_item_id IS DISTINCT FROM il.order_item_id
              ))
          )
      )::integer AS invalid_credit_item_count,
      count(*) FILTER(
        WHERE cm.status='posted'
          AND cm.posted_at IS NOT NULL
          AND cm.posted_at<=v_as_of
      )::integer AS posted_credit_item_count
    FROM invoice_line_base il
    LEFT JOIN public.customer_return_credit_memo_items cmi
      ON cmi.organization_id=v_org
     AND cmi.invoice_item_id=il.invoice_item_id
    LEFT JOIN public.customer_return_credit_memos cm
      ON cm.id=cmi.credit_memo_id
     AND cm.organization_id=cmi.organization_id
    GROUP BY il.invoice_item_id
  ),
  invoice_lines AS MATERIALIZED (
    SELECT il.*,
      coalesce(cr.posted_credit_amount,0)::numeric(18,2) AS posted_credit_amount,
      coalesce(cr.invalid_credit_item_count,0)::integer AS invalid_credit_item_count,
      coalesce(cr.posted_credit_item_count,0)::integer AS posted_credit_item_count,
      (
        il.product_id IS NOT NULL
        AND il.resolved_product_id IS NOT NULL
        AND il.order_item_id IS NOT NULL
        AND il.resolved_order_item_id IS NOT NULL
        AND il.resolved_order_id=il.order_id
        AND il.order_product_id=il.product_id
        AND NULLIF(pg_catalog.btrim(il.unit_of_measure),'') IS NOT NULL
        AND NULLIF(pg_catalog.btrim(il.order_unit),'') IS NOT NULL
        AND il.order_unit IS NOT DISTINCT FROM il.unit_of_measure
        AND il.order_quantity IS NOT DISTINCT FROM il.quantity
        AND il.order_line_total IS NOT DISTINCT FROM il.line_total
        AND il.quantity>0
        AND il.line_total>=0
      ) AS source_line_valid,
      (
        coalesce(cr.invalid_credit_item_count,0)=0
        AND coalesce(cr.posted_credit_amount,0)<=il.line_total
      ) AS credit_line_valid
    FROM invoice_line_base il
    LEFT JOIN credit_rollup cr ON cr.invoice_item_id=il.invoice_item_id
  ),
  invoice_coverage AS (
    SELECT
      (SELECT count(*)::integer FROM invoice_scope) AS invoice_count,
      count(*)::integer AS invoice_line_count,
      count(DISTINCT invoice_id)::integer AS invoices_with_lines,
      count(*) FILTER(WHERE NOT source_line_valid)::integer AS unmapped_line_count,
      count(*) FILTER(WHERE NOT credit_line_valid)::integer AS invalid_credit_line_count
    FROM invoice_lines
  ),
  expected_order_product AS MATERIALIZED (
    SELECT order_id,product_id,
      sum(quantity)::numeric(18,3) AS expected_quantity,
      count(DISTINCT unit_of_measure)::integer AS unit_variant_count,
      min(unit_of_measure) AS unit_of_measure,
      count(DISTINCT order_item_id)::integer AS order_item_count
    FROM invoice_lines
    WHERE product_id IS NOT NULL AND order_item_id IS NOT NULL
    GROUP BY order_id,product_id
  ),
  sale_movements AS MATERIALIZED (
    SELECT im.id AS movement_id,im.reference_id AS order_id,
      im.product_id,im.warehouse_id,im.inventory_batch_id,
      (-im.quantity)::numeric(18,3) AS sale_quantity,
      im.created_at
    FROM public.inventory_movements im
    JOIN expected_order_product expected
      ON expected.order_id=im.reference_id
     AND expected.product_id=im.product_id
    JOIN public.orders o
      ON o.id=im.reference_id
     AND o.organization_id=v_org
    JOIN public.warehouses w
      ON w.id=im.warehouse_id
     AND w.organization_id=v_org
    WHERE im.reference_type='order'
      AND im.movement_type='sale'
      AND im.quantity<0
      AND im.created_at<=v_as_of
      AND o.created_at<=v_as_of
      AND o.updated_at<=v_as_of
      AND o.status IN ('shipped','delivered','invoiced')
  ),
  batch_walk AS (
    SELECT sm.movement_id,sm.order_id,sm.product_id,sm.warehouse_id,
      b.id AS batch_id,b.parent_batch_id,b.source_type,b.receipt_id,
      b.receipt_item_id,b.source_reference_type,b.source_reference_id,
      b.unit_cost,b.organization_id,b.product_id AS batch_product_id,
      0 AS depth,
      CASE WHEN b.id IS NULL THEN ARRAY[]::uuid[] ELSE ARRAY[b.id]::uuid[] END AS path,
      false AS cycle
    FROM sale_movements sm
    LEFT JOIN public.inventory_batches b
      ON b.id=sm.inventory_batch_id
     AND b.organization_id=v_org
     AND b.product_id=sm.product_id
     AND b.warehouse_id=sm.warehouse_id
    UNION ALL
    SELECT bw.movement_id,bw.order_id,bw.product_id,bw.warehouse_id,
      parent.id,parent.parent_batch_id,parent.source_type,parent.receipt_id,
      parent.receipt_item_id,parent.source_reference_type,parent.source_reference_id,
      parent.unit_cost,parent.organization_id,parent.product_id,
      bw.depth+1,bw.path||parent.id,parent.id=ANY(bw.path)
    FROM batch_walk bw
    JOIN public.inventory_batches parent
      ON parent.id=bw.parent_batch_id
     AND parent.organization_id=v_org
     AND parent.product_id=bw.product_id
    WHERE bw.parent_batch_id IS NOT NULL
      AND NOT bw.cycle
      AND bw.depth<32
  ),
  batch_lineage_quality AS (
    SELECT movement_id,
      count(*)::integer AS chain_rows,
      coalesce(bool_or(cycle),false) AS has_cycle,
      coalesce(bool_and(unit_cost IS NOT NULL AND unit_cost>=0),false) AS all_costs_present,
      count(*) FILTER(WHERE parent_batch_id IS NULL)::integer AS root_count,
      coalesce(bool_and(product_id=batch_product_id),false) AS product_chain_valid
    FROM batch_walk
    GROUP BY movement_id
  ),
  root_batches AS (
    SELECT movement_id,batch_id AS root_batch_id,source_type,receipt_id,
      receipt_item_id,source_reference_type,source_reference_id,unit_cost,
      organization_id,batch_product_id
    FROM batch_walk
    WHERE parent_batch_id IS NULL
  ),
  movement_cost_validation AS (
    SELECT sm.movement_id,sm.order_id,sm.product_id,sm.sale_quantity,
      root.unit_cost AS resolved_unit_cost,
      (
        sm.inventory_batch_id IS NOT NULL
        AND quality.root_count=1
        AND quality.chain_rows BETWEEN 1 AND 33
        AND NOT quality.has_cycle
        AND quality.all_costs_present
        AND quality.product_chain_valid
        AND root.source_type='purchase_receipt'
        AND root.receipt_item_id IS NOT NULL
        AND root.receipt_id IS NOT NULL
        AND root.source_reference_type='purchase_receipt'
        AND root.source_reference_id=root.receipt_id
        AND root.unit_cost IS NOT NULL
        AND root.unit_cost>=0
        AND root.unit_cost=pri.unit_cost
        AND poi.unit_cost=pri.unit_cost
        AND pri.organization_id=v_org
        AND pri.product_id=sm.product_id
        AND pri.receipt_id=root.receipt_id
        AND pri.quantity_received>0
        AND pri.line_total IS NOT NULL
        AND pri.line_total=round(pri.quantity_received*pri.unit_cost,2)
        AND poi.id=pri.purchase_order_item_id
        AND poi.organization_id=v_org
        AND poi.product_id=sm.product_id
        AND expected.unit_variant_count=1
        AND poi.unit_snapshot=expected.unit_of_measure
        AND pr.id=pri.receipt_id
        AND pr.organization_id=v_org
        AND pr.received_at<=v_as_of
        AND po.id=pr.purchase_order_id
        AND po.organization_id=v_org
        AND org.currency='YER'
        AND costs.line_count>0
        AND costs.costs_complete
        AND costs.line_total=pr.received_cost
        AND pr.received_cost IS NOT NULL
        AND NOT EXISTS(
          SELECT 1 FROM batch_walk chain
           WHERE chain.movement_id=sm.movement_id
             AND chain.unit_cost IS DISTINCT FROM root.unit_cost
        )
      ) AS cost_valid
    FROM sale_movements sm
    JOIN expected_order_product expected
      ON expected.order_id=sm.order_id AND expected.product_id=sm.product_id
    LEFT JOIN batch_lineage_quality quality ON quality.movement_id=sm.movement_id
    LEFT JOIN root_batches root ON root.movement_id=sm.movement_id
    LEFT JOIN public.purchase_receipt_items pri
      ON pri.id=root.receipt_item_id
     AND pri.organization_id=v_org
    LEFT JOIN public.purchase_order_items poi
      ON poi.id=pri.purchase_order_item_id
     AND poi.organization_id=v_org
    LEFT JOIN public.purchase_receipts pr
      ON pr.id=root.receipt_id
     AND pr.organization_id=v_org
    LEFT JOIN public.purchase_orders po
      ON po.id=pr.purchase_order_id
     AND po.organization_id=v_org
    JOIN public.organizations org ON org.id=v_org
    LEFT JOIN LATERAL(
      SELECT count(*)::integer AS line_count,
        coalesce(bool_and(item.unit_cost IS NOT NULL AND item.line_total IS NOT NULL),false) AS costs_complete,
        sum(item.line_total)::numeric(18,2) AS line_total
      FROM public.purchase_receipt_items item
      WHERE item.organization_id=v_org AND item.receipt_id=pr.id
    ) costs ON true
  ),
  order_product_sales AS (
    SELECT expected.order_id,expected.product_id,
      expected.expected_quantity,expected.unit_variant_count,
      coalesce(sum(sm.sale_quantity),0)::numeric(18,3) AS actual_quantity,
      count(sm.movement_id)::integer AS sale_movement_count,
      count(*) FILTER(WHERE sm.movement_id IS NOT NULL AND NOT coalesce(costs.cost_valid,false))::integer AS uncosted_movement_count,
      CASE
        WHEN count(sm.movement_id)>0
         AND bool_and(coalesce(costs.cost_valid,false))
        THEN round(sum(sm.sale_quantity*costs.resolved_unit_cost),2)::numeric(18,2)
        ELSE NULL
      END AS cost_of_goods_sold,
      (
        expected.expected_quantity>0
        AND expected.unit_variant_count=1
        AND coalesce(sum(sm.sale_quantity),0)=expected.expected_quantity
        AND count(sm.movement_id)>0
        AND bool_and(coalesce(costs.cost_valid,false))
      ) AS shipment_cost_complete
    FROM expected_order_product expected
    LEFT JOIN sale_movements sm
      ON sm.order_id=expected.order_id AND sm.product_id=expected.product_id
    LEFT JOIN movement_cost_validation costs
      ON costs.movement_id=sm.movement_id
    GROUP BY expected.order_id,expected.product_id,
      expected.expected_quantity,expected.unit_variant_count
  ),
  product_sales AS (
    SELECT product_id,
      sum(expected_quantity)::numeric(18,3) AS expected_shipped_quantity,
      sum(actual_quantity)::numeric(18,3) AS actual_shipped_quantity,
      sum(sale_movement_count)::integer AS sale_movement_count,
      sum(uncosted_movement_count)::integer AS uncosted_movement_count,
      coalesce(bool_and(shipment_cost_complete),false) AS shipment_cost_complete,
      CASE WHEN bool_and(shipment_cost_complete)
        THEN sum(cost_of_goods_sold)::numeric(18,2) ELSE NULL END AS cost_of_goods_sold
    FROM order_product_sales
    GROUP BY product_id
  ),
  return_affected_products AS (
    SELECT DISTINCT il.product_id
    FROM invoice_lines il
    WHERE il.product_id IS NOT NULL AND (
      EXISTS(
        SELECT 1
        FROM public.customer_return_request_items request_item
        JOIN public.customer_return_receipt_items receipt_item
          ON receipt_item.organization_id=request_item.organization_id
         AND receipt_item.request_item_id=request_item.id
        JOIN public.customer_return_receipts receipt
          ON receipt.id=receipt_item.receipt_id
         AND receipt.organization_id=receipt_item.organization_id
        WHERE request_item.organization_id=v_org
          AND request_item.order_item_id=il.order_item_id
          AND receipt.received_at<=v_as_of
          AND receipt_item.received_quantity>0
      )
      OR EXISTS(
        SELECT 1
        FROM public.customer_return_credit_memo_items credit_item
        JOIN public.customer_return_credit_memos memo
          ON memo.id=credit_item.credit_memo_id
         AND memo.organization_id=credit_item.organization_id
        WHERE credit_item.organization_id=v_org
          AND credit_item.order_item_id=il.order_item_id
          AND memo.status='posted'
          AND memo.posted_at IS NOT NULL
          AND memo.posted_at<=v_as_of
      )
    )
  ),
  product_revenue AS (
    SELECT product_id,
      min(product_label) AS product_label,
      CASE WHEN count(DISTINCT unit_of_measure)=1 THEN min(unit_of_measure) ELSE NULL END AS unit_of_measure,
      count(DISTINCT unit_of_measure)::integer AS unit_variant_count,
      CASE WHEN count(DISTINCT currency)=1 THEN min(currency) ELSE NULL END AS currency,
      count(DISTINCT currency)::integer AS currency_count,
      count(DISTINCT invoice_id)::integer AS invoice_count,
      count(*)::integer AS invoice_line_count,
      sum(quantity)::numeric(18,3) AS invoiced_quantity,
      CASE
        WHEN bool_and(source_line_valid AND credit_line_valid) AND count(DISTINCT currency)=1
        THEN sum(line_total)::numeric(18,2) ELSE NULL
      END AS gross_invoice_line_amount,
      CASE
        WHEN bool_and(source_line_valid AND credit_line_valid) AND count(DISTINCT currency)=1
        THEN sum(posted_credit_amount)::numeric(18,2) ELSE NULL
      END AS posted_credit_amount,
      CASE
        WHEN bool_and(source_line_valid AND credit_line_valid) AND count(DISTINCT currency)=1
        THEN sum(line_total-posted_credit_amount)::numeric(18,2)
        ELSE NULL
      END AS net_revenue,
      (coalesce(bool_and(source_line_valid AND credit_line_valid),false)
        AND count(DISTINCT currency)=1) AS revenue_complete,
      sum(invalid_credit_item_count)::integer AS invalid_credit_item_count
    FROM invoice_lines
    WHERE product_id IS NOT NULL
    GROUP BY product_id
  ),
  product_assessment AS (
    SELECT revenue.product_id,revenue.product_label,revenue.unit_of_measure,
      revenue.currency,revenue.currency_count,revenue.unit_variant_count,
      revenue.invoice_count,revenue.invoice_line_count,revenue.invoiced_quantity,
      revenue.gross_invoice_line_amount,revenue.posted_credit_amount,revenue.net_revenue,
      revenue.revenue_complete,
      coalesce(sales.expected_shipped_quantity,0)::numeric(18,3) AS expected_shipped_quantity,
      coalesce(sales.actual_shipped_quantity,0)::numeric(18,3) AS actual_shipped_quantity,
      coalesce(sales.sale_movement_count,0)::integer AS sale_movement_count,
      coalesce(sales.uncosted_movement_count,0)::integer AS uncosted_movement_count,
      sales.cost_of_goods_sold,
      coalesce(sales.shipment_cost_complete,false) AS shipment_cost_complete,
      (returns.product_id IS NOT NULL) AS has_returns
    FROM product_revenue revenue
    LEFT JOIN product_sales sales ON sales.product_id=revenue.product_id
    LEFT JOIN return_affected_products returns ON returns.product_id=revenue.product_id
  ),
  assessed AS (
    SELECT product_assessment.*,
      (
        revenue_complete
        AND expected_shipped_quantity>0
        AND actual_shipped_quantity=expected_shipped_quantity
        AND sale_movement_count>0
        AND shipment_cost_complete
        AND NOT has_returns
        AND v_currency='YER'
        AND currency='YER'
        AND currency_count=1
      ) AS gross_profit_verified,
      CASE
        WHEN revenue_complete AND expected_shipped_quantity>0
         AND actual_shipped_quantity=expected_shipped_quantity
         AND sale_movement_count>0 AND shipment_cost_complete
         AND NOT has_returns AND v_currency='YER'
         AND currency='YER' AND currency_count=1
        THEN 'VERIFIED'
        WHEN NOT revenue_complete OR has_returns OR v_currency<>'YER'
          OR currency IS DISTINCT FROM 'YER' OR currency_count<>1
        THEN 'NEEDS_REVIEW'
        ELSE 'PARTIAL'
      END AS row_status
    FROM product_assessment
  ),
  coverage AS (
    SELECT
      invoice_coverage.invoice_count,
      invoice_coverage.invoice_line_count,
      greatest(invoice_coverage.invoice_count-invoice_coverage.invoices_with_lines,0)::integer AS invoices_without_lines,
      invoice_coverage.unmapped_line_count,
      invoice_coverage.invalid_credit_line_count,
      (invoice_coverage.invoice_count>0
        AND invoice_coverage.invoice_line_count>0
        AND invoice_coverage.invoice_count=invoice_coverage.invoices_with_lines
        AND invoice_coverage.unmapped_line_count=0
        AND invoice_coverage.invalid_credit_line_count=0
        AND v_currency='YER') AS complete_population
    FROM invoice_coverage
  )
  SELECT
    coverage.invoice_count,coverage.invoice_line_count,coverage.invoices_without_lines,
    coverage.unmapped_line_count,coverage.invalid_credit_line_count,
    count(assessed.product_id)::integer,
    count(*) FILTER(WHERE assessed.row_status='VERIFIED')::integer,
    coalesce(jsonb_agg(
      jsonb_build_object(
        'productRef',assessed.product_id::text,
        'productLabel',assessed.product_label,
        'currency',assessed.currency,
        'currencyCount',assessed.currency_count,
        'unitOfMeasure',assessed.unit_of_measure,
        'unitVariantCount',assessed.unit_variant_count,
        'status',assessed.row_status,
        'invoiceCount',assessed.invoice_count,
        'invoiceLineCount',assessed.invoice_line_count,
        'invoicedQuantity',assessed.invoiced_quantity::text,
        'grossInvoiceLineAmount',assessed.gross_invoice_line_amount::text,
        'postedCreditAmount',assessed.posted_credit_amount::text,
        'netRevenue',assessed.net_revenue::text,
        'expectedShippedQuantity',assessed.expected_shipped_quantity::text,
        'actualShippedQuantity',assessed.actual_shipped_quantity::text,
        'saleMovementCount',assessed.sale_movement_count,
        'uncostedMovementCount',assessed.uncosted_movement_count,
        'costOfGoodsSold',CASE WHEN assessed.gross_profit_verified THEN assessed.cost_of_goods_sold::text ELSE NULL END,
        'grossProfit',CASE WHEN assessed.gross_profit_verified
          THEN (assessed.net_revenue-assessed.cost_of_goods_sold)::numeric(18,2)::text ELSE NULL END,
        'grossMarginPercent',CASE WHEN assessed.gross_profit_verified AND assessed.net_revenue>0
          THEN round(((assessed.net_revenue-assessed.cost_of_goods_sold)/assessed.net_revenue)*100,2)::text ELSE NULL END,
        'hasReturns',assessed.has_returns,
        'evidenceIds',jsonb_build_array(
          'product-gross-margin:'||assessed.product_id::text||':invoice-lines',
          'product-gross-margin:'||assessed.product_id::text||':shipment-batches',
          'product-gross-margin:'||assessed.product_id::text||':receipt-costs'
        ),
        'formulaId','nasr1.product-gross-margin.invoice-line-net-batch-cogs',
        'formulaVersion','1',
        'warnings',to_jsonb(ARRAY_REMOVE(ARRAY[
          CASE WHEN NOT assessed.revenue_complete THEN 'INVOICE_LINE_OR_CREDIT_EVIDENCE_INCOMPLETE' END,
          CASE WHEN assessed.expected_shipped_quantity<=0 OR assessed.actual_shipped_quantity<>assessed.expected_shipped_quantity THEN 'SHIPPED_QUANTITY_NOT_RECONCILED_TO_INVOICE' END,
          CASE WHEN assessed.uncosted_movement_count>0 OR NOT assessed.shipment_cost_complete THEN 'SALE_BATCH_COST_NOT_FULLY_TRACEABLE_TO_PURCHASE_RECEIPT' END,
          CASE WHEN assessed.has_returns THEN 'RETURNED_PRODUCT_GROSS_PROFIT_WITHHELD' END,
          CASE WHEN v_currency<>'YER' OR assessed.currency IS DISTINCT FROM 'YER' OR assessed.currency_count<>1
            THEN 'MULTI_CURRENCY_OR_FX_POLICY_UNAVAILABLE' END,
          CASE WHEN NOT coverage.complete_population THEN 'INVOICE_COHORT_NOT_COMPLETE' END
        ],NULL))
      ) ORDER BY assessed.product_label,assessed.product_id
    ) FILTER(WHERE assessed.product_id IS NOT NULL),'[]'::jsonb)
  INTO v_invoice_count,v_invoice_line_count,v_invoices_without_lines,
    v_unmapped_line_count,v_invalid_credit_line_count,v_product_count,
    v_verified_product_count,v_products
  FROM coverage
  LEFT JOIN assessed ON true
  GROUP BY coverage.invoice_count,coverage.invoice_line_count,coverage.invoices_without_lines,
    coverage.unmapped_line_count,coverage.invalid_credit_line_count,coverage.complete_population;

  IF v_invoice_count=0 THEN
    v_status:='EMPTY';
    v_complete:=true;
  ELSE
    v_complete:=v_invoices_without_lines=0
      AND v_unmapped_line_count=0
      AND v_invalid_credit_line_count=0
      AND v_currency='YER'
      AND v_verified_product_count=v_product_count;
    v_status:=CASE WHEN v_complete THEN 'VERIFIED' ELSE 'PARTIAL' END;
  END IF;

  SELECT coalesce(jsonb_agg(
    jsonb_build_object(
      'id',source.id,
      'source',jsonb_build_object('kind','RPC','name',source.name,'version','1'),
      'sourceTimestamp',v_as_of,
      'asOf',v_as_of,
      'period',jsonb_build_object('from',p_from::text,'to',p_to::text),
      'status',source.status,
      'completeness',CASE WHEN source.status='VERIFIED' THEN 'COMPLETE' ELSE 'PARTIAL' END,
      'quality',CASE WHEN source.status='VERIFIED' THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
      'currency',source.currency,
      'warnings',CASE WHEN source.status='VERIFIED' THEN '[]'::jsonb ELSE jsonb_build_array(source.warning) END
    ) ORDER BY source.id
  ),'[]'::jsonb)
  INTO v_evidence
  FROM (
    SELECT
      'product-gross-margin:'||product."productRef"||':invoice-lines' AS id,
      'customer_invoice_items_net_posted_credit_memos' AS name,
      CASE WHEN product.status='VERIFIED' AND product."netRevenue" IS NOT NULL THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END AS status,
      product.currency,
      'INVOICE_LINE_OR_CREDIT_EVIDENCE_INCOMPLETE' AS warning
    FROM jsonb_to_recordset(v_products) AS product(
      "productRef" text,"netRevenue" text,status text,currency text
    )
    UNION ALL
    SELECT
      'product-gross-margin:'||product."productRef"||':shipment-batches',
      'inventory_sale_movements_batch_lineage',
      CASE WHEN product.status='VERIFIED' AND product."costOfGoodsSold" IS NOT NULL THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
      product.currency,
      'SALE_BATCH_COST_NOT_FULLY_TRACEABLE_TO_PURCHASE_RECEIPT'
    FROM jsonb_to_recordset(v_products) AS product(
      "productRef" text,"costOfGoodsSold" text,status text,currency text
    )
    UNION ALL
    SELECT
      'product-gross-margin:'||product."productRef"||':receipt-costs',
      'purchase_receipt_items_cost_lineage',
      CASE WHEN product.status='VERIFIED' AND product."costOfGoodsSold" IS NOT NULL THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
      product.currency,
      'PURCHASE_RECEIPT_COST_LINEAGE_INCOMPLETE'
    FROM jsonb_to_recordset(v_products) AS product(
      "productRef" text,"costOfGoodsSold" text,status text,currency text
    )
  ) source;

  RETURN jsonb_build_object(
    'status',v_status,
    'asOf',v_as_of,
    'period',jsonb_build_object('from',p_from::text,'to',p_to::text),
    'completePopulation',v_complete,
    'invoiceCount',v_invoice_count,
    'invoiceLineCount',v_invoice_line_count,
    'invoicesWithoutLinesCount',v_invoices_without_lines,
    'unmappedLineCount',v_unmapped_line_count,
    'invalidCreditLineCount',v_invalid_credit_line_count,
    'productCount',v_product_count,
    'verifiedProductCount',v_verified_product_count,
    'currency',v_currency,
    'products',v_products,
    'evidenceRecords',v_evidence,
    'formulaId','nasr1.product-gross-margin.invoice-line-net-batch-cogs',
    'formulaVersion','1',
    'formulaDescription','Net revenue is issued invoice-line value less same-tenant posted return credit memos. COGS uses exact shipped sale movements joined to the purchase-receipt root of the consumed FEFO batch lineage. Physical returns, uncosted or unattributed batches, unmatched shipment quantities, incomplete invoice mappings, and non-YER currency withhold gross profit. Excludes tax, freight, overhead and operating expenses; this is product gross profit, not net profit.',
    'sourceTables',jsonb_build_array(
      'customer_invoices','customer_invoice_items','customer_return_credit_memos',
      'customer_return_credit_memo_items','customer_return_request_items',
      'customer_return_receipt_items','customer_return_receipts','orders','order_items','inventory_movements',
      'inventory_batches','purchase_receipt_items','purchase_receipts','purchase_order_items'
    ),
    'sideEffects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_product_gross_margin_by_invoice_source(date,date,timestamptz)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_product_gross_margin_by_invoice_source(date,date,timestamptz)
  TO authenticated;
COMMENT ON FUNCTION public.fetch_product_gross_margin_by_invoice_source(date,date,timestamptz) IS
  'Finance-only, tenant-scoped read-only product gross margin. Uses issued invoice lines net posted credit memos and exact shipped sale movement quantities/costs from purchase-receipt-rooted FEFO batch lineage. Any return, unmapped line, uncosted lot, mismatch or unsupported currency withholds gross profit. Excludes tax, freight and operating costs; not net profit.';

-- SOURCE: 20261126150000_supplier_invoice_register_server_filters.sql
CREATE OR REPLACE FUNCTION public.normalize_supplier_invoice_search(p_value text)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path=''
AS $function$
 SELECT pg_catalog.btrim(pg_catalog.regexp_replace(
   pg_catalog.translate(
     pg_catalog.lower(pg_catalog.regexp_replace(coalesce(p_value,''),U&'[\064B-\065F\0670\0640]','','g')),
     'أإآٱى٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹',
     'ااااي01234567890123456789'
   ),
   '[[:space:]]+',' ','g'
 ));
$function$;
REVOKE ALL ON FUNCTION public.normalize_supplier_invoice_search(text) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_invoice_workspace_filtered(
  p_purchase_order_id uuid,
  p_limit integer,
  p_offset integer,
  p_search text,
  p_match_status text
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_orders jsonb;
  v_receivable_lines jsonb;
  v_invoices jsonb;
  v_invoice_count integer;
  v_search text;
  v_status text;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for supplier invoice workspace';
  END IF;
  IF (p_purchase_order_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.purchase_orders po
       WHERE po.id=p_purchase_order_id AND po.organization_id=v_org
     ))
     OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset < 0 OR p_offset > 2147483647-p_limit
     OR (p_search IS NOT NULL AND char_length(p_search)>120)
     OR (p_match_status IS NOT NULL AND p_match_status NOT IN ('all','matched','variance_pending','variance_approved','variance_rejected')) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice search, status or pagination is invalid';
  END IF;
  v_search:=nullif(public.normalize_supplier_invoice_search(coalesce(p_search,'')),'');
  v_status:=CASE WHEN p_match_status IS NULL OR p_match_status='all' THEN NULL ELSE p_match_status END;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',po.id,'purchase_order_number',po.purchase_order_number,'supplier_id',s.id,
    'supplier_name',s.name,'status',po.status,'currency',org.currency
  ) ORDER BY po.created_at DESC,po.purchase_order_number DESC),'[]'::jsonb)
  INTO v_orders
  FROM public.purchase_orders po
  JOIN public.suppliers s ON s.id=po.supplier_id AND s.organization_id=po.organization_id
  JOIN public.organizations org ON org.id=po.organization_id
  WHERE po.organization_id=v_org AND po.status IN ('submitted','partially_received','received')
    AND (p_purchase_order_id IS NULL OR po.id=p_purchase_order_id)
    AND EXISTS (
      SELECT 1 FROM public.purchase_receipts r
      JOIN public.purchase_receipt_items ri
        ON ri.receipt_id=r.id AND ri.organization_id=r.organization_id
      WHERE r.organization_id=v_org AND r.purchase_order_id=po.id
    );

  SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY q.received_at DESC,q.receipt_number DESC,q.receipt_item_id),'[]'::jsonb)
  INTO v_receivable_lines
  FROM (
    SELECT
      po.id AS purchase_order_id,po.purchase_order_number,s.id AS supplier_id,s.name AS supplier_name,
      org.currency,r.id AS receipt_id,r.receipt_number,r.received_at,ri.id AS receipt_item_id,
      poi.id AS purchase_order_item_id,ri.product_id,poi.item_code_snapshot,poi.product_name_snapshot,
      poi.unit_snapshot,ri.quantity_received AS source_received_quantity,
      coalesce(billed.invoiced_quantity,0)::numeric(15,3) AS invoiced_quantity,
      (ri.quantity_received-coalesce(billed.invoiced_quantity,0))::numeric(15,3) AS remaining_to_invoice,
      poi.unit_cost AS ordered_unit_cost,ri.unit_cost AS received_unit_cost,ri.line_total AS received_line_total,
      (poi.unit_cost IS NOT NULL AND ri.unit_cost IS NOT NULL AND ri.line_total IS NOT NULL) AS source_cost_complete
    FROM public.purchase_receipts r
    JOIN public.purchase_orders po ON po.id=r.purchase_order_id AND po.organization_id=r.organization_id
    JOIN public.suppliers s ON s.id=po.supplier_id AND s.organization_id=po.organization_id
    JOIN public.organizations org ON org.id=po.organization_id
    JOIN public.purchase_receipt_items ri ON ri.receipt_id=r.id AND ri.organization_id=r.organization_id
    JOIN public.purchase_order_items poi ON poi.id=ri.purchase_order_item_id AND poi.organization_id=ri.organization_id
    LEFT JOIN LATERAL (
      SELECT coalesce(sum(line.invoiced_quantity),0)::numeric(15,3) AS invoiced_quantity
      FROM public.purchase_supplier_invoice_lines line
      JOIN public.purchase_supplier_invoices inv
        ON inv.id=line.invoice_id AND inv.organization_id=line.organization_id
      WHERE line.organization_id=v_org AND line.receipt_item_id=ri.id
        AND inv.match_status<>'variance_rejected'
    ) billed ON true
    WHERE r.organization_id=v_org AND po.status IN ('submitted','partially_received','received')
      AND (p_purchase_order_id IS NULL OR po.id=p_purchase_order_id)
      AND ri.quantity_received>coalesce(billed.invoiced_quantity,0)
    ORDER BY r.received_at DESC,r.receipt_number DESC,ri.id
    LIMIT 500
  ) q;

  SELECT count(*)::integer INTO v_invoice_count
  FROM public.purchase_supplier_invoices i
  JOIN public.purchase_orders po ON po.id=i.purchase_order_id AND po.organization_id=i.organization_id
  JOIN public.suppliers s ON s.id=i.supplier_id AND s.organization_id=i.organization_id
  WHERE i.organization_id=v_org
    AND (p_purchase_order_id IS NULL OR i.purchase_order_id=p_purchase_order_id)
    AND (v_status IS NULL OR i.match_status=v_status)
    AND (
      v_search IS NULL OR NOT EXISTS (
        SELECT 1 FROM pg_catalog.unnest(pg_catalog.string_to_array(v_search,' ')) AS term(value)
        WHERE term.value<>'' AND pg_catalog.strpos(
          public.normalize_supplier_invoice_search(pg_catalog.concat_ws(' ',
            i.id::text,s.name,i.supplier_invoice_number,po.purchase_order_number,i.invoice_date::text
          )),
          term.value
        )=0
      )
    );

  SELECT coalesce(jsonb_agg(q.invoice_row ORDER BY q.invoice_date DESC,q.created_at DESC,q.invoice_id DESC),'[]'::jsonb)
  INTO v_invoices
  FROM (
    SELECT
      i.id AS invoice_id,i.invoice_date,i.created_at,
      jsonb_build_object(
        'id',i.id,'purchase_order_id',i.purchase_order_id,'purchase_order_number',po.purchase_order_number,
        'supplier_id',i.supplier_id,'supplier_name',s.name,
        'supplier_invoice_number',i.supplier_invoice_number,'invoice_date',i.invoice_date,'currency',i.currency,
        'merchandise_subtotal',i.merchandise_subtotal::text,'tax_amount',i.tax_amount::text,
        'invoice_total_amount',i.invoice_total_amount::text,
        'expected_merchandise_subtotal',i.expected_merchandise_subtotal::text,
        'merchandise_variance_amount',i.merchandise_variance_amount::text,
        'match_status',i.match_status,'tax_accounting_status',i.tax_accounting_status,
        'created_by_profile_id',i.created_by_profile_id,'created_at',i.created_at,
        'reviewed_by_profile_id',i.reviewed_by_profile_id,'reviewed_at',i.reviewed_at,'review_reason',i.review_reason,
        'lines',coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'id',line.id,'receipt_id',line.receipt_id,'receipt_number',r.receipt_number,
            'receipt_item_id',line.receipt_item_id,'purchase_order_item_id',line.purchase_order_item_id,
            'product_id',line.product_id,'item_code',line.item_code_snapshot,'product_name',line.product_name_snapshot,
            'unit',line.unit_snapshot,'source_received_quantity',line.source_received_quantity::text,
            'invoiced_quantity',line.invoiced_quantity::text,'ordered_unit_cost',line.ordered_unit_cost::text,
            'received_unit_cost',line.received_unit_cost::text,'invoiced_unit_cost',line.invoiced_unit_cost::text,
            'expected_line_total',line.expected_line_total::text,'actual_line_total',line.actual_line_total::text,
            'price_match',line.price_match
          ) ORDER BY r.receipt_number,line.id)
          FROM public.purchase_supplier_invoice_lines line
          JOIN public.purchase_receipts r ON r.id=line.receipt_id AND r.organization_id=line.organization_id
          WHERE line.organization_id=i.organization_id AND line.invoice_id=i.id
        ),'[]'::jsonb),
        'history',coalesce((
          SELECT jsonb_agg(jsonb_build_object(
            'action',event.action,'actor_profile_id',event.actor_profile_id,
            'reason',event.reason,'created_at',event.created_at
          ) ORDER BY event.created_at,event.id)
          FROM public.purchase_supplier_invoice_events event
          WHERE event.organization_id=i.organization_id AND event.invoice_id=i.id
        ),'[]'::jsonb)
      ) AS invoice_row
    FROM public.purchase_supplier_invoices i
    JOIN public.purchase_orders po ON po.id=i.purchase_order_id AND po.organization_id=i.organization_id
    JOIN public.suppliers s ON s.id=i.supplier_id AND s.organization_id=i.organization_id
    WHERE i.organization_id=v_org
      AND (p_purchase_order_id IS NULL OR i.purchase_order_id=p_purchase_order_id)
      AND (v_status IS NULL OR i.match_status=v_status)
      AND (
      v_search IS NULL OR NOT EXISTS (
        SELECT 1 FROM pg_catalog.unnest(pg_catalog.string_to_array(v_search,' ')) AS term(value)
        WHERE term.value<>'' AND pg_catalog.strpos(
          public.normalize_supplier_invoice_search(pg_catalog.concat_ws(' ',
            i.id::text,s.name,i.supplier_invoice_number,po.purchase_order_number,i.invoice_date::text
          )),
          term.value
        )=0
      )
    )
    ORDER BY i.invoice_date DESC,i.created_at DESC,i.id DESC
    LIMIT p_limit OFFSET p_offset
  ) q;

  RETURN jsonb_build_object(
    'purchase_orders',v_orders,
    'receivable_lines',v_receivable_lines,
    'invoices',v_invoices,
    'invoice_count',v_invoice_count,
    'limit',p_limit,'offset',p_offset,
    'has_more',v_invoice_count>p_offset+p_limit,
    'as_of_date',current_date
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_invoice_workspace_filtered(uuid,integer,integer,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_invoice_workspace_filtered(uuid,integer,integer,text,text) TO authenticated;

-- SOURCE: 20261127055900_customer_account_profile_server_role_guard.sql
CREATE OR REPLACE FUNCTION public.assert_customer_account_profile_actor()
RETURNS uuid
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_profile uuid;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  v_profile := public.current_profile_id();
  IF v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active customer profile is required';
  END IF;

  -- Role assignment locks this same profile row FOR UPDATE before replacing user_roles.
  -- Hold a shared lock until the caller's RPC ends so a role revocation cannot race
  -- between the customer-role check and the profile read/write.
  SELECT p.id
    INTO v_profile
  FROM public.profiles p
  WHERE p.id = v_profile
    AND p.auth_user_id = v_uid
    AND p.is_active = true
    AND p.organization_id = public.current_organization_id()
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active customer profile is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile AND r.role = 'customer'
  ) OR EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile
      AND r.role IN ('admin', 'manager', 'staff', 'accountant', 'customer_manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer role is required for customer account profile';
  END IF;

  RETURN v_profile;
END;
$function$;
REVOKE ALL ON FUNCTION public.assert_customer_account_profile_actor() FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.get_my_customer_account_profile()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
  v_customer public.customers%ROWTYPE;
BEGIN
  v_profile := public.assert_customer_account_profile_actor();

  SELECT c.* INTO v_customer
  FROM public.customers c
  JOIN public.profiles p ON p.id = c.profile_id
  WHERE c.profile_id = v_profile
    AND p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = c.organization_id
    AND c.organization_id = public.current_organization_id()
  ORDER BY c.created_at, c.id
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'primary customer account is not linked to this profile';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'customer_code', v_customer.customer_code,
    'business_name', v_customer.business_name,
    'contact_name', v_customer.contact_name,
    'phone', v_customer.phone,
    'email', v_customer.email,
    'status', v_customer.status,
    'updated_at', v_customer.updated_at
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.update_my_customer_account_profile(
  p_business_name text,
  p_contact_name text,
  p_phone text,
  p_email text,
  p_expected_updated_at timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
  v_customer public.customers%ROWTYPE;
  v_business_name text := pg_catalog.btrim(coalesce(p_business_name, ''));
  v_contact_name text := pg_catalog.btrim(coalesce(p_contact_name, ''));
  v_phone text := pg_catalog.btrim(coalesce(p_phone, ''));
  v_email text := nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(p_email, ''))), '');
  v_changed_fields text[] := ARRAY[]::text[];
BEGIN
  v_profile := public.assert_customer_account_profile_actor();

  IF pg_catalog.length(v_business_name) NOT BETWEEN 2 AND 200
     OR pg_catalog.length(v_contact_name) NOT BETWEEN 2 AND 120
     OR pg_catalog.length(v_phone) NOT BETWEEN 7 AND 40
     OR pg_catalog.length(coalesce(v_email, '')) > 254
     OR (v_email IS NOT NULL AND v_email !~* '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'business profile fields are invalid or exceed their allowed lengths';
  END IF;

  IF p_expected_updated_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'profile revision is required';
  END IF;

  SELECT c.* INTO v_customer
  FROM public.customers c
  JOIN public.profiles p ON p.id = c.profile_id
  WHERE c.profile_id = v_profile
    AND p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = c.organization_id
    AND c.organization_id = public.current_organization_id()
  ORDER BY c.created_at, c.id
  LIMIT 1
  FOR UPDATE OF c;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'primary customer account is not linked to this profile';
  END IF;

  IF v_customer.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'customer account changed; reload the profile before saving';
  END IF;

  IF v_customer.business_name IS DISTINCT FROM v_business_name THEN
    v_changed_fields := pg_catalog.array_append(v_changed_fields, 'business_name');
  END IF;
  IF v_customer.contact_name IS DISTINCT FROM v_contact_name THEN
    v_changed_fields := pg_catalog.array_append(v_changed_fields, 'contact_name');
  END IF;
  IF v_customer.phone IS DISTINCT FROM v_phone THEN
    v_changed_fields := pg_catalog.array_append(v_changed_fields, 'phone');
  END IF;
  IF v_customer.email IS DISTINCT FROM v_email THEN
    v_changed_fields := pg_catalog.array_append(v_changed_fields, 'email');
  END IF;

  IF pg_catalog.cardinality(v_changed_fields) > 0 THEN
    UPDATE public.customers
    SET business_name = v_business_name,
        contact_name = v_contact_name,
        phone = v_phone,
        email = v_email,
        updated_at = pg_catalog.now()
    WHERE id = v_customer.id
      AND organization_id = v_customer.organization_id
      AND profile_id = v_profile;

    INSERT INTO public.audit_logs (
      organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
    ) VALUES (
      v_customer.organization_id,
      v_profile,
      'customer.account_profile.updated',
      'customer',
      v_customer.id,
      pg_catalog.jsonb_build_object('fields_changed', pg_catalog.to_jsonb(v_changed_fields)),
      pg_catalog.jsonb_build_object('fields_changed', pg_catalog.to_jsonb(v_changed_fields)),
      pg_catalog.now()
    );
  END IF;

  RETURN public.get_my_customer_account_profile();
END;
$function$;
REVOKE ALL ON FUNCTION public.get_my_customer_account_profile() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_customer_account_profile() TO authenticated;
REVOKE ALL ON FUNCTION public.update_my_customer_account_profile(text, text, text, text, timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_my_customer_account_profile(text, text, text, text, timestamptz) TO authenticated;

-- SOURCE: 20261127100000_customer_asset_atomic_replacement_v2.sql
CREATE OR REPLACE FUNCTION public.assert_customer_asset_replacement_request_keys_unique()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_duplicate_groups integer; v_sample text;
BEGIN
  SELECT pg_catalog.count(*)::integer INTO v_duplicate_groups
  FROM (
    SELECT 1 FROM public.customer_asset_events e
    WHERE e.event_type='replacement'
      AND nullif(e.metadata ->> 'request_key','') IS NOT NULL
    GROUP BY e.organization_id,e.metadata ->> 'request_key'
    HAVING pg_catalog.count(*)>1
  ) duplicate_groups;
  IF v_duplicate_groups>0 THEN
    SELECT pg_catalog.string_agg(
      pg_catalog.format('%s / %s (%s events)',sample.organization_id,sample.request_key,sample.event_count),
      '; ' ORDER BY sample.event_count DESC,sample.organization_id,sample.request_key
    ) INTO v_sample
    FROM (
      SELECT e.organization_id,e.metadata ->> 'request_key' AS request_key,
             pg_catalog.count(*)::integer AS event_count
      FROM public.customer_asset_events e
      WHERE e.event_type='replacement'
        AND nullif(e.metadata ->> 'request_key','') IS NOT NULL
      GROUP BY e.organization_id,e.metadata ->> 'request_key'
      HAVING pg_catalog.count(*)>1
      ORDER BY pg_catalog.count(*) DESC,e.organization_id,e.metadata ->> 'request_key'
      LIMIT 5
    ) sample;
    RAISE EXCEPTION USING ERRCODE='23505',
      MESSAGE=pg_catalog.format(
        'Customer asset replacement migration blocked: found %s duplicated historical tenant/request keys (%s). No history was changed; reconcile these immutable events before applying this migration.',
        v_duplicate_groups,coalesce(v_sample,'sample unavailable')
      );
  END IF;
END;
$function$;
REVOKE ALL ON FUNCTION public.assert_customer_asset_replacement_request_keys_unique()
  FROM PUBLIC,anon,authenticated;
DO $preflight$
BEGIN
  PERFORM public.assert_customer_asset_replacement_request_keys_unique();
END;
$preflight$;
CREATE UNIQUE INDEX IF NOT EXISTS customer_asset_replacement_request_key_unique
  ON public.customer_asset_events (organization_id, (metadata ->> 'request_key'))
  WHERE event_type = 'replacement'
    AND nullif(metadata ->> 'request_key', '') IS NOT NULL;
CREATE OR REPLACE FUNCTION public.replace_customer_asset(
  p_old_asset_id uuid,
  p_request_key text,
  p_asset_name text,
  p_reason text,
  p_product_id uuid DEFAULT NULL,
  p_source_order_id uuid DEFAULT NULL,
  p_source_invoice_id uuid DEFAULT NULL,
  p_manufacturer text DEFAULT NULL,
  p_model text DEFAULT NULL,
  p_serial_number text DEFAULT NULL,
  p_purchase_date date DEFAULT NULL,
  p_purchase_evidence_note text DEFAULT NULL,
  p_warranty_provider text DEFAULT NULL,
  p_warranty_reference text DEFAULT NULL,
  p_warranty_evidence_note text DEFAULT NULL,
  p_warranty_start_date date DEFAULT NULL,
  p_warranty_end_date date DEFAULT NULL,
  p_coverage_reference text DEFAULT NULL,
  p_coverage_start_date date DEFAULT NULL,
  p_coverage_end_date date DEFAULT NULL,
  p_notes text DEFAULT NULL,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_old public.customer_assets%ROWTYPE;
  v_replay public.customer_asset_events%ROWTYPE;
  v_created jsonb;
  v_new_asset_id uuid;
  v_fingerprint text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_customer_asset_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'customer asset management permission is required';
  END IF;

  IF p_old_asset_id IS NULL
     OR p_request_key IS NULL
     OR btrim(p_request_key) !~ '^[A-Za-z0-9_-]{16,128}$'
     OR p_asset_name IS NULL
     OR length(btrim(p_asset_name)) NOT BETWEEN 2 AND 180
     OR p_reason IS NULL
     OR length(btrim(p_reason)) NOT BETWEEN 5 AND 1000
     OR (p_metadata IS NOT NULL AND
         (jsonb_typeof(p_metadata) <> 'object' OR octet_length(p_metadata::text) > 8000)) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'customer asset replacement request is invalid';
  END IF;

  v_fingerprint := public.customer_activation_invitation_sha256(jsonb_build_object(
    'old_asset_id', p_old_asset_id,
    'asset_name', btrim(p_asset_name),
    'reason', btrim(p_reason),
    'product_id', p_product_id,
    'source_order_id', p_source_order_id,
    'source_invoice_id', p_source_invoice_id,
    'manufacturer', nullif(btrim(p_manufacturer), ''),
    'model', nullif(btrim(p_model), ''),
    'serial_number', nullif(btrim(p_serial_number), ''),
    'purchase_date', p_purchase_date,
    'purchase_evidence_note', nullif(btrim(p_purchase_evidence_note), ''),
    'warranty_provider', nullif(btrim(p_warranty_provider), ''),
    'warranty_reference', nullif(btrim(p_warranty_reference), ''),
    'warranty_evidence_note', nullif(btrim(p_warranty_evidence_note), ''),
    'warranty_start_date', p_warranty_start_date,
    'warranty_end_date', p_warranty_end_date,
    'coverage_reference', nullif(btrim(p_coverage_reference), ''),
    'coverage_start_date', p_coverage_start_date,
    'coverage_end_date', p_coverage_end_date,
    'notes', nullif(btrim(p_notes), ''),
    'metadata', coalesce(p_metadata, '{}'::jsonb)
  )::text);

  -- Serialize the same key within the tenant before checking for a prior commit.
  PERFORM pg_advisory_xact_lock(hashtextextended(v_org::text || ':' || btrim(p_request_key), 0));

  SELECT e.* INTO v_replay
  FROM public.customer_asset_events e
  WHERE e.organization_id = v_org
    AND e.event_type = 'replacement'
    AND e.metadata ->> 'request_key' = btrim(p_request_key)
  LIMIT 1;

  IF FOUND THEN
    IF v_replay.metadata ->> 'request_fingerprint' IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'replacement request key was already used with different device details';
    END IF;
    v_new_asset_id := nullif(v_replay.metadata ->> 'new_asset_id', '')::uuid;
    IF v_new_asset_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.customer_assets a
      WHERE a.id = v_new_asset_id AND a.organization_id = v_org
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '55000',
        MESSAGE = 'the previously created replacement asset is unavailable';
    END IF;
    RETURN jsonb_build_object(
      'old_asset_id', v_replay.asset_id,
      'new_asset_id', v_new_asset_id,
      'status', 'replaced',
      'replayed', true
    );
  END IF;

  SELECT a.* INTO v_old
  FROM public.customer_assets a
  WHERE a.id = p_old_asset_id
    AND a.organization_id = v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'customer asset is unavailable for the active organization';
  END IF;

  IF v_old.status NOT IN ('active', 'under_maintenance', 'under_repair') THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'only an active, maintained or repaired asset can be replaced';
  END IF;

  -- Reuse the established tenant/source/evidence validation for the new asset.
  -- Any failure rolls back this entire RPC, including the old asset status change.
  v_created := public.create_customer_asset(
    p_customer_id => v_old.customer_id,
    p_asset_name => btrim(p_asset_name),
    p_reason => 'تسجيل جهاز بديل للأصل السابق',
    p_product_id => p_product_id,
    p_source_order_id => p_source_order_id,
    p_source_invoice_id => p_source_invoice_id,
    p_manufacturer => p_manufacturer,
    p_model => p_model,
    p_serial_number => p_serial_number,
    p_purchase_date => p_purchase_date,
    p_purchase_evidence_note => p_purchase_evidence_note,
    p_warranty_provider => p_warranty_provider,
    p_warranty_reference => p_warranty_reference,
    p_warranty_evidence_note => p_warranty_evidence_note,
    p_warranty_start_date => p_warranty_start_date,
    p_warranty_end_date => p_warranty_end_date,
    p_coverage_reference => p_coverage_reference,
    p_coverage_start_date => p_coverage_start_date,
    p_coverage_end_date => p_coverage_end_date,
    p_notes => p_notes,
    p_metadata => coalesce(p_metadata, '{}'::jsonb) ||
      jsonb_build_object('replacement_of_asset_id', v_old.id)
  );
  v_new_asset_id := nullif(v_created ->> 'asset_id', '')::uuid;

  IF v_new_asset_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'the replacement asset was not created';
  END IF;

  UPDATE public.customer_assets
  SET status = 'replaced', updated_by = v_actor, updated_at = now()
  WHERE id = v_old.id AND organization_id = v_org;

  INSERT INTO public.customer_asset_events(
    organization_id, asset_id, event_type, previous_customer_id, new_customer_id,
    old_status, new_status, summary, reason, details, metadata, actor_profile_id
  )
  VALUES(
    v_org, v_old.id, 'replacement', NULL, NULL,
    v_old.status, 'replaced', 'استبدال الجهاز وربط الأصل البديل',
    btrim(p_reason),
    'الأصل البديل: ' || btrim(p_asset_name) || ' · المعرّف: ' || v_new_asset_id::text,
    jsonb_build_object(
      'request_key', btrim(p_request_key),
      'request_fingerprint', v_fingerprint,
      'new_asset_id', v_new_asset_id,
      'replacement_flow_version', 1
    ),
    v_actor
  );

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  )
  VALUES(
    v_org, v_actor, 'customer_asset.replacement', 'customer_asset', v_old.id,
    jsonb_build_object('status', v_old.status, 'asset_name', v_old.asset_name),
    jsonb_build_object('status', 'replaced', 'replacement_asset_id', v_new_asset_id)
  );

  RETURN jsonb_build_object(
    'old_asset_id', v_old.id,
    'new_asset_id', v_new_asset_id,
    'status', 'replaced',
    'replayed', false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.replace_customer_asset(
  uuid,text,text,text,uuid,uuid,uuid,text,text,text,date,text,text,text,text,date,date,text,date,date,text,jsonb
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.replace_customer_asset(
  uuid,text,text,text,uuid,uuid,uuid,text,text,text,date,text,text,text,text,date,date,text,date,date,text,jsonb
) TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_customer_asset_replacement_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_new_asset_id uuid;
BEGIN
  IF NEW.event_type IS DISTINCT FROM 'replacement' THEN
    RETURN NEW;
  END IF;

  IF NEW.metadata IS NULL
     OR pg_catalog.jsonb_typeof(NEW.metadata) IS DISTINCT FROM 'object'
     OR pg_catalog.char_length(coalesce(NEW.metadata ->> 'request_key', '')) NOT BETWEEN 16 AND 128
     OR coalesce(NEW.metadata ->> 'request_key', '') ~ '[^A-Za-z0-9_-]'
     OR pg_catalog.char_length(coalesce(NEW.metadata ->> 'request_fingerprint', '')) <> 64
     OR coalesce(NEW.metadata ->> 'request_fingerprint', '') ~ '[^0-9a-f]'
     OR pg_catalog.char_length(coalesce(NEW.metadata ->> 'new_asset_id', '')) <> 36
     OR coalesce(NEW.metadata ->> 'new_asset_id', '') !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
     OR NEW.old_status IS NULL
     OR NEW.old_status NOT IN ('active', 'under_maintenance', 'under_repair')
     OR NEW.new_status IS DISTINCT FROM 'replaced'
     OR NEW.actor_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'replacement events must be created by the atomic linked replacement operation';
  END IF;

  v_new_asset_id := (NEW.metadata ->> 'new_asset_id')::uuid;

  IF NOT EXISTS (
    SELECT 1
    FROM public.customer_assets old_asset
    JOIN public.customer_assets new_asset
      ON new_asset.id = v_new_asset_id
     AND new_asset.organization_id = old_asset.organization_id
     AND new_asset.customer_id = old_asset.customer_id
    WHERE old_asset.id = NEW.asset_id
      AND old_asset.organization_id = NEW.organization_id
      AND old_asset.status = 'replaced'
      AND new_asset.status = 'active'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'replacement event must link an active new asset to the replaced asset of the same customer';
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_customer_asset_replacement_event()
  FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS customer_asset_replacement_event_guard ON public.customer_asset_events;
CREATE TRIGGER customer_asset_replacement_event_guard
  BEFORE INSERT ON public.customer_asset_events
  FOR EACH ROW
  WHEN (NEW.event_type = 'replacement')
  EXECUTE FUNCTION public.guard_customer_asset_replacement_event();

-- SOURCE: 20261127230000_customer_financial_source_routing.sql
INSERT INTO public.authorization_capabilities
  (capability_key,domain,resource,action,sensitivity,scope_kind,approval_mode,separation_of_duties,state_requirements,legacy_operation_id)
VALUES
  ('finance.customer_source.request','finance','customer_financial_source','request_source_change','financial','organization','approval_required',false,
   '{"requires_reason":true,"requires_idempotency":true,"requires_source_reconciliation":true}','customer_financial_source_request'),
  ('finance.customer_source.approve','finance','customer_financial_source','approve_source_change','financial','organization','maker_checker',true,
   '{"maker_must_differ_from_checker":true,"requires_matched_reconciliation":true,"requires_current_revision":true}','customer_financial_source_approve')
ON CONFLICT (capability_key) DO NOTHING;
INSERT INTO public.authorization_role_capabilities(role,capability_key,grant_source)
SELECT rc.role, c.capability_key, 'finance-source:finance.workspace.manage-parity'
  FROM public.authorization_role_capabilities rc
  JOIN public.authorization_capabilities c
    ON c.capability_key IN ('finance.customer_source.request','finance.customer_source.approve')
 WHERE rc.capability_key='finance.workspace.manage'
ON CONFLICT (role,capability_key) DO NOTHING;
CREATE TABLE public.customer_financial_source_bindings (
  organization_id uuid NOT NULL,
  customer_id uuid NOT NULL,
  source_mode text NOT NULL DEFAULT 'APP_ONLY'
    CHECK (source_mode IN ('APP_ONLY','ONYX','MUTAKAMEL')),
  source_status text NOT NULL DEFAULT 'active'
    CHECK (source_status IN ('active','suspended')),
  external_account_ref text,
  company_external_ref text,
  branch_external_ref text,
  source_as_of timestamptz,
  last_synced_at timestamptz,
  source_evidence_sha256 text,
  verified_at timestamptz,
  revision integer NOT NULL DEFAULT 1 CHECK (revision >= 1),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (organization_id,customer_id),
  CONSTRAINT customer_financial_source_customer_tenant_fk
    FOREIGN KEY (customer_id,organization_id)
    REFERENCES public.customers(id,organization_id) ON DELETE RESTRICT,
  CONSTRAINT customer_financial_source_external_reference_ck CHECK (
    (source_mode='APP_ONLY' AND external_account_ref IS NULL AND company_external_ref IS NULL AND branch_external_ref IS NULL)
    OR (source_mode IN ('ONYX','MUTAKAMEL')
        AND external_account_ref IS NOT NULL AND length(btrim(external_account_ref)) BETWEEN 1 AND 160
        AND external_account_ref !~ '://' AND position('@' in external_account_ref)=0
        AND company_external_ref IS NOT NULL AND length(btrim(company_external_ref)) BETWEEN 1 AND 256
        AND company_external_ref !~ '://' AND position('@' in company_external_ref)=0
        AND branch_external_ref IS NOT NULL AND length(btrim(branch_external_ref)) BETWEEN 1 AND 256
        AND branch_external_ref !~ '://' AND position('@' in branch_external_ref)=0)
  ),
  CONSTRAINT customer_financial_source_external_evidence_ck CHECK (
    source_mode='APP_ONLY'
    OR (source_evidence_sha256 IS NOT NULL
        AND source_evidence_sha256 ~ '^[0-9a-f]{64}$'
        AND source_as_of IS NOT NULL
        AND last_synced_at IS NOT NULL
        AND verified_at IS NOT NULL)
  ),
  CONSTRAINT customer_financial_source_evidence_hash_ck CHECK (
    source_evidence_sha256 IS NULL OR source_evidence_sha256 ~ '^[0-9a-f]{64}$'
  )
);
GRANT ALL ON TABLE public."customer_financial_source_bindings" TO service_role;
CREATE INDEX customer_financial_source_provider_lookup
  ON public.customer_financial_source_bindings(organization_id,source_mode,source_status)
  WHERE source_mode IN ('ONYX','MUTAKAMEL');
CREATE UNIQUE INDEX customer_financial_source_external_identity_uniq
  ON public.customer_financial_source_bindings
    (organization_id,source_mode,company_external_ref,branch_external_ref,external_account_ref)
  WHERE source_mode IN ('ONYX','MUTAKAMEL');
CREATE TABLE public.customer_financial_source_change_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  customer_id uuid NOT NULL,
  current_source_mode text NOT NULL CHECK (current_source_mode IN ('APP_ONLY','ONYX','MUTAKAMEL')),
  target_source_mode text NOT NULL CHECK (target_source_mode IN ('APP_ONLY','ONYX','MUTAKAMEL')),
  target_external_account_ref text,
  target_company_external_ref text,
  target_branch_external_ref text,
  expected_binding_revision integer NOT NULL CHECK (expected_binding_revision>=1),
  idempotency_key text NOT NULL CHECK (length(btrim(idempotency_key)) BETWEEN 16 AND 128),
  request_fingerprint text NOT NULL CHECK (request_fingerprint ~ '^[0-9a-f]{64}$'),
  reason text NOT NULL CHECK (length(btrim(reason)) BETWEEN 5 AND 500),
  status text NOT NULL DEFAULT 'pending_reconciliation'
    CHECK (status IN ('pending_reconciliation','pending_approval','approved','rejected','cancelled')),
  latest_evidence_id uuid,
  requested_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  reviewed_by uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  review_reason text,
  requested_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  reviewed_at timestamptz,
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,idempotency_key),
  FOREIGN KEY (customer_id,organization_id)
    REFERENCES public.customers(id,organization_id) ON DELETE RESTRICT,
  CONSTRAINT customer_source_request_target_ref_ck CHECK (
    (target_source_mode='APP_ONLY' AND target_external_account_ref IS NULL
      AND target_company_external_ref IS NULL AND target_branch_external_ref IS NULL)
    OR (target_source_mode IN ('ONYX','MUTAKAMEL')
        AND target_external_account_ref IS NOT NULL AND length(btrim(target_external_account_ref)) BETWEEN 1 AND 160
        AND target_external_account_ref !~ '://' AND position('@' in target_external_account_ref)=0
        AND target_company_external_ref IS NOT NULL AND length(btrim(target_company_external_ref)) BETWEEN 1 AND 256
        AND target_company_external_ref !~ '://' AND position('@' in target_company_external_ref)=0
        AND target_branch_external_ref IS NOT NULL AND length(btrim(target_branch_external_ref)) BETWEEN 1 AND 256
        AND target_branch_external_ref !~ '://' AND position('@' in target_branch_external_ref)=0)
  ),
  CONSTRAINT customer_source_request_different_mode_ck CHECK (
    current_source_mode<>target_source_mode
    OR (current_source_mode IN ('ONYX','MUTAKAMEL') AND target_external_account_ref IS NOT NULL)
  )
);
GRANT ALL ON TABLE public."customer_financial_source_change_requests" TO service_role;
CREATE UNIQUE INDEX customer_financial_source_one_pending_change
  ON public.customer_financial_source_change_requests(organization_id,customer_id)
  WHERE status IN ('pending_reconciliation','pending_approval');
CREATE OR REPLACE FUNCTION public.enforce_customer_financial_source_change_request_integrity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  IF TG_OP='DELETE' THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='customer financial source change requests cannot be deleted';
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.customer_id IS DISTINCT FROM OLD.customer_id
     OR NEW.current_source_mode IS DISTINCT FROM OLD.current_source_mode
     OR NEW.target_source_mode IS DISTINCT FROM OLD.target_source_mode
     OR NEW.target_external_account_ref IS DISTINCT FROM OLD.target_external_account_ref
     OR NEW.target_company_external_ref IS DISTINCT FROM OLD.target_company_external_ref
     OR NEW.target_branch_external_ref IS DISTINCT FROM OLD.target_branch_external_ref
     OR NEW.expected_binding_revision IS DISTINCT FROM OLD.expected_binding_revision
     OR NEW.idempotency_key IS DISTINCT FROM OLD.idempotency_key
     OR NEW.request_fingerprint IS DISTINCT FROM OLD.request_fingerprint
     OR NEW.reason IS DISTINCT FROM OLD.reason
     OR NEW.requested_by IS DISTINCT FROM OLD.requested_by
     OR NEW.requested_at IS DISTINCT FROM OLD.requested_at
  THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='customer financial source change request identity and intent are immutable';
  END IF;

  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.enforce_customer_financial_source_change_request_integrity()
  FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER customer_financial_source_change_request_integrity
  BEFORE UPDATE OR DELETE ON public.customer_financial_source_change_requests
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_customer_financial_source_change_request_integrity();
COMMENT ON TABLE public.customer_financial_source_change_requests IS
  'Append-only change-request identity and intent. Workflow status/evidence/reviewer fields advance only through approved RPCs; the request cannot be deleted.';
CREATE INDEX customer_financial_source_change_history_page_idx
  ON public.customer_financial_source_change_requests
    (organization_id,customer_id,requested_at DESC,id DESC);
CREATE TABLE public.customer_financial_source_reconciliation_evidence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  customer_id uuid NOT NULL,
  request_id uuid NOT NULL,
  current_source_mode text NOT NULL CHECK (current_source_mode IN ('APP_ONLY','ONYX','MUTAKAMEL')),
  target_source_mode text NOT NULL CHECK (target_source_mode IN ('APP_ONLY','ONYX','MUTAKAMEL')),
  company_external_ref text,
  branch_external_ref text,
  reconciliation_result text NOT NULL CHECK (reconciliation_result IN ('matched','mismatch')),
  source_as_of timestamptz NOT NULL,
  evidence_sha256 text NOT NULL CHECK (evidence_sha256 ~ '^[0-9a-f]{64}$'),
  currency_codes text[] NOT NULL CHECK (cardinality(currency_codes) BETWEEN 1 AND 10),
  record_counts jsonb NOT NULL CHECK (jsonb_typeof(record_counts)='object'),
  balances_by_currency jsonb NOT NULL CHECK (jsonb_typeof(balances_by_currency)='object'),
  source_reference text CHECK (
    source_reference IS NULL
    OR (length(btrim(source_reference)) BETWEEN 1 AND 200
        AND source_reference !~ '://'
        AND position('@' in source_reference)=0)
  ),
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  UNIQUE (request_id,evidence_sha256),
  UNIQUE (request_id,id),
  FOREIGN KEY (organization_id,request_id)
    REFERENCES public.customer_financial_source_change_requests(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (customer_id,organization_id)
    REFERENCES public.customers(id,organization_id) ON DELETE RESTRICT,
  CHECK (source_as_of<=recorded_at),
  CHECK (
    (target_source_mode='APP_ONLY' AND company_external_ref IS NULL AND branch_external_ref IS NULL)
    OR (target_source_mode IN ('ONYX','MUTAKAMEL')
      AND company_external_ref IS NOT NULL AND length(btrim(company_external_ref)) BETWEEN 1 AND 256
      AND company_external_ref !~ '://' AND position('@' in company_external_ref)=0
      AND branch_external_ref IS NOT NULL AND length(btrim(branch_external_ref)) BETWEEN 1 AND 256
      AND branch_external_ref !~ '://' AND position('@' in branch_external_ref)=0)
  )
);
GRANT ALL ON TABLE public."customer_financial_source_reconciliation_evidence" TO service_role;
ALTER TABLE public.customer_financial_source_change_requests
  ADD CONSTRAINT customer_source_request_latest_evidence_fk
  FOREIGN KEY (id,latest_evidence_id)
  REFERENCES public.customer_financial_source_reconciliation_evidence(request_id,id)
  ON DELETE RESTRICT;
CREATE TABLE public.customer_financial_source_sync_evidence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  customer_id uuid NOT NULL,
  source_mode text NOT NULL CHECK (source_mode IN ('ONYX','MUTAKAMEL')),
  external_account_ref text NOT NULL CHECK (
    length(btrim(external_account_ref)) BETWEEN 1 AND 160
    AND external_account_ref !~ '://'
    AND position('@' in external_account_ref)=0
  ),
  company_external_ref text NOT NULL CHECK (length(btrim(company_external_ref)) BETWEEN 1 AND 256 AND company_external_ref !~ '://' AND position('@' in company_external_ref)=0),
  branch_external_ref text NOT NULL CHECK (length(btrim(branch_external_ref)) BETWEEN 1 AND 256 AND branch_external_ref !~ '://' AND position('@' in branch_external_ref)=0),
  source_as_of timestamptz NOT NULL,
  evidence_sha256 text NOT NULL CHECK (evidence_sha256 ~ '^[0-9a-f]{64}$'),
  record_count integer NOT NULL CHECK (record_count>=0),
  currency_codes text[] NOT NULL CHECK (cardinality(currency_codes) BETWEEN 1 AND 10),
  source_reference text CHECK (
    source_reference IS NULL
    OR (length(btrim(source_reference)) BETWEEN 1 AND 200
        AND source_reference !~ '://'
        AND position('@' in source_reference)=0)
  ),
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  UNIQUE (organization_id,customer_id,evidence_sha256),
  FOREIGN KEY (organization_id,customer_id)
    REFERENCES public.customer_financial_source_bindings(organization_id,customer_id) ON DELETE RESTRICT,
  CHECK (source_as_of<=recorded_at)
);
GRANT ALL ON TABLE public."customer_financial_source_sync_evidence" TO service_role;
ALTER TABLE public.customer_financial_source_bindings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_financial_source_change_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_financial_source_reconciliation_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_financial_source_sync_evidence ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_financial_source_bindings FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.customer_financial_source_change_requests FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.customer_financial_source_reconciliation_evidence FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.customer_financial_source_sync_evidence FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.customer_financial_source_bindings FROM service_role;
REVOKE ALL ON TABLE public.customer_financial_source_change_requests FROM service_role;
REVOKE ALL ON TABLE public.customer_financial_source_reconciliation_evidence FROM service_role;
REVOKE ALL ON TABLE public.customer_financial_source_sync_evidence FROM service_role;
CREATE OR REPLACE FUNCTION public.reject_customer_financial_source_evidence_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',
    MESSAGE='customer financial source evidence is append-only';
  RETURN NULL;
END
$function$;
REVOKE ALL ON FUNCTION public.reject_customer_financial_source_evidence_mutation()
  FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER customer_financial_source_reconciliation_evidence_append_only
  BEFORE UPDATE OR DELETE ON public.customer_financial_source_reconciliation_evidence
  FOR EACH ROW EXECUTE FUNCTION public.reject_customer_financial_source_evidence_mutation();
CREATE TRIGGER customer_financial_source_sync_evidence_append_only
  BEFORE UPDATE OR DELETE ON public.customer_financial_source_sync_evidence
  FOR EACH ROW EXECUTE FUNCTION public.reject_customer_financial_source_evidence_mutation();
COMMENT ON TABLE public.customer_financial_source_reconciliation_evidence IS
  'Append-only provider reconciliation evidence. Corrections require a new evidence row; existing evidence cannot be updated or deleted.';
COMMENT ON TABLE public.customer_financial_source_sync_evidence IS
  'Append-only provider sync evidence. Corrections require a new evidence row; existing evidence cannot be updated or deleted.';
INSERT INTO public.customer_financial_source_bindings(
  organization_id,customer_id,source_mode,source_status,revision,created_at,updated_at
)
SELECT c.organization_id,c.id,'APP_ONLY','active',1,statement_timestamp(),statement_timestamp()
  FROM public.customers c
ON CONFLICT (organization_id,customer_id) DO NOTHING;
CREATE OR REPLACE FUNCTION public.ensure_customer_financial_source_binding()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  INSERT INTO public.customer_financial_source_bindings(
    organization_id,customer_id,source_mode,source_status,revision,created_by,updated_by
  ) VALUES (
    NEW.organization_id,NEW.id,'APP_ONLY','active',1,public.current_profile_id(),public.current_profile_id()
  )
  ON CONFLICT (organization_id,customer_id) DO NOTHING;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.ensure_customer_financial_source_binding() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customers_create_financial_source_binding ON public.customers;
CREATE TRIGGER customers_create_financial_source_binding
AFTER INSERT ON public.customers
FOR EACH ROW EXECUTE FUNCTION public.ensure_customer_financial_source_binding();
CREATE OR REPLACE FUNCTION public.request_customer_financial_source_change(
  p_customer_id uuid,
  p_target_source_mode text,
  p_target_external_account_ref text,
  p_reason text,
  p_idempotency_key text,
  p_expected_binding_revision integer,
  p_target_company_external_ref text,
  p_target_branch_external_ref text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_binding public.customer_financial_source_bindings%ROWTYPE;
  v_existing public.customer_financial_source_change_requests%ROWTYPE;
  v_request public.customer_financial_source_change_requests%ROWTYPE;
  v_fingerprint text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL
     OR NOT public.current_actor_has_capability('finance.customer_source.request') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance.customer_source.request capability required';
  END IF;
  IF p_customer_id IS NULL
     OR p_target_source_mode IS NULL OR p_target_source_mode NOT IN ('APP_ONLY','ONYX','MUTAKAMEL')
     OR p_expected_binding_revision IS NULL OR p_expected_binding_revision<1
     OR p_reason IS NULL OR length(btrim(p_reason))<5 OR length(btrim(p_reason))>500
     OR p_idempotency_key IS NULL OR length(btrim(p_idempotency_key))<16 OR length(btrim(p_idempotency_key))>128 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid customer, source, revision, reason and idempotency key are required';
  END IF;
  IF p_target_source_mode='APP_ONLY' THEN
    IF nullif(btrim(coalesce(p_target_external_account_ref,'')),'') IS NOT NULL
       OR nullif(btrim(coalesce(p_target_company_external_ref,'')),'') IS NOT NULL
       OR nullif(btrim(coalesce(p_target_branch_external_ref,'')),'') IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='APP_ONLY source must not include ERP company, branch or account references';
    END IF;
  ELSIF p_target_external_account_ref IS NULL OR length(btrim(p_target_external_account_ref)) NOT BETWEEN 1 AND 160
     OR p_target_external_account_ref ~ '://' OR position('@' in p_target_external_account_ref)>0
     OR p_target_company_external_ref IS NULL OR length(btrim(p_target_company_external_ref)) NOT BETWEEN 1 AND 256
     OR p_target_company_external_ref ~ '://' OR position('@' in p_target_company_external_ref)>0
     OR p_target_branch_external_ref IS NULL OR length(btrim(p_target_branch_external_ref)) NOT BETWEEN 1 AND 256
     OR p_target_branch_external_ref ~ '://' OR position('@' in p_target_branch_external_ref)>0 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP source requires safe company, branch and customer account references';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization context required';
  END IF;

  v_fingerprint:=pg_catalog.encode(extensions.digest(
    pg_catalog.convert_to(pg_catalog.jsonb_build_object(
      'customer_id',p_customer_id,
      'target_source_mode',p_target_source_mode,
      'target_external_account_ref',nullif(btrim(coalesce(p_target_external_account_ref,'')),''),
      'target_company_external_ref',nullif(btrim(coalesce(p_target_company_external_ref,'')),''),
      'target_branch_external_ref',nullif(btrim(coalesce(p_target_branch_external_ref,'')),''),
      'reason',btrim(p_reason),
      'expected_binding_revision',p_expected_binding_revision
    )::text,'UTF8'),'sha256'),'hex');

  -- Serialize retries by tenant/idempotency key before lookup, including concurrent identical requests.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text || ':' || btrim(p_idempotency_key),0));
  SELECT r.* INTO v_existing
    FROM public.customer_financial_source_change_requests r
   WHERE r.organization_id=v_org AND r.idempotency_key=btrim(p_idempotency_key)
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.request_fingerprint<>v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source-change idempotency key was reused with a different payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'request_id',v_existing.id,'status',v_existing.status,'replayed',true,
      'target_source_mode',v_existing.target_source_mode);
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org AND c.status='approved'
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='approved customer is outside the active finance organization';
  END IF;
  SELECT b.* INTO v_binding
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_org AND b.customer_id=p_customer_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='customer financial source binding is missing; repair source identity before requesting a cutover';
  END IF;
  IF v_binding.source_status<>'active' THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='customer financial source is suspended; restore verified source state before cutover';
  END IF;
  IF v_binding.revision<>p_expected_binding_revision THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='financial source revision changed; reload the customer binding before retrying';
  END IF;
  IF v_binding.source_mode=p_target_source_mode
     AND v_binding.external_account_ref IS NOT DISTINCT FROM nullif(btrim(coalesce(p_target_external_account_ref,'')),'')
     AND v_binding.company_external_ref IS NOT DISTINCT FROM nullif(btrim(coalesce(p_target_company_external_ref,'')),'')
     AND v_binding.branch_external_ref IS NOT DISTINCT FROM nullif(btrim(coalesce(p_target_branch_external_ref,'')),'') THEN
    RETURN pg_catalog.jsonb_build_object('changed',false,'source_mode',v_binding.source_mode,'revision',v_binding.revision,'replayed',false);
  END IF;
  IF EXISTS(
    SELECT 1 FROM public.customer_financial_source_change_requests r
     WHERE r.organization_id=v_org AND r.customer_id=p_customer_id
       AND r.status IN ('pending_reconciliation','pending_approval')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='another financial source change is still pending for this customer';
  END IF;

  INSERT INTO public.customer_financial_source_change_requests(
    organization_id,customer_id,current_source_mode,target_source_mode,target_external_account_ref,
    target_company_external_ref,target_branch_external_ref,
    expected_binding_revision,idempotency_key,request_fingerprint,reason,status,requested_by
  ) VALUES (
    v_org,p_customer_id,v_binding.source_mode,p_target_source_mode,
    nullif(btrim(coalesce(p_target_external_account_ref,'')),''),
    nullif(btrim(coalesce(p_target_company_external_ref,'')),''),
    nullif(btrim(coalesce(p_target_branch_external_ref,'')),''),
    v_binding.revision,btrim(p_idempotency_key),v_fingerprint,btrim(p_reason),'pending_reconciliation',v_actor
  ) RETURNING * INTO v_request;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'customer.financial_source.change.requested','customer_financial_source_binding',p_customer_id,
    pg_catalog.jsonb_build_object('source_mode',v_binding.source_mode,'revision',v_binding.revision),
    pg_catalog.jsonb_build_object('request_id',v_request.id,'target_source_mode',v_request.target_source_mode,
      'external_account_ref',v_request.target_external_account_ref,
      'company_external_ref',v_request.target_company_external_ref,
      'branch_external_ref',v_request.target_branch_external_ref,
      'status',v_request.status,'reason',v_request.reason));
  RETURN pg_catalog.jsonb_build_object(
    'request_id',v_request.id,'status',v_request.status,'replayed',false,
    'current_source_mode',v_request.current_source_mode,'target_source_mode',v_request.target_source_mode,
    'expected_binding_revision',v_request.expected_binding_revision);
END
$function$;
REVOKE ALL ON FUNCTION public.request_customer_financial_source_change(uuid,text,text,text,text,integer,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.request_customer_financial_source_change(uuid,text,text,text,text,integer,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_customer_financial_source_reconciliation_evidence(
  p_request_id uuid,
  p_source_as_of timestamptz,
  p_evidence_sha256 text,
  p_reconciliation_result text,
  p_currency_codes text[],
  p_record_counts jsonb,
  p_balances_by_currency jsonb,
  p_source_reference text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_request public.customer_financial_source_change_requests%ROWTYPE;
  v_binding public.customer_financial_source_bindings%ROWTYPE;
  v_evidence public.customer_financial_source_reconciliation_evidence%ROWTYPE;
  v_existing public.customer_financial_source_reconciliation_evidence%ROWTYPE;
  v_balance record;
  v_balance_currency_count integer;
  v_balance_field_count integer;
  v_source_reference text;
BEGIN
  v_source_reference:=nullif(btrim(coalesce(p_source_reference,'')),'');
  IF auth.uid() IS NOT NULL OR coalesce(auth.role(),'')<>'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='service-role ERP reconciliation evidence writer required';
  END IF;
  -- Validate scalar and collection envelopes first. Do not mix JSON traversal,
  -- conditional casts and row locking inside one compound boolean expression.
  IF p_request_id IS NULL
     OR p_source_as_of IS NULL
     OR p_source_as_of>statement_timestamp()
     OR p_evidence_sha256 IS NULL
     OR p_evidence_sha256 !~ '^[0-9a-f]{64}$'
     OR p_reconciliation_result IS NULL
     OR p_reconciliation_result NOT IN ('matched','mismatch')
     OR p_currency_codes IS NULL
     OR cardinality(p_currency_codes) IS NULL
     OR cardinality(p_currency_codes) NOT BETWEEN 1 AND 10
     OR p_record_counts IS NULL
     OR jsonb_typeof(p_record_counts) IS DISTINCT FROM 'object'
     OR p_balances_by_currency IS NULL
     OR jsonb_typeof(p_balances_by_currency) IS DISTINCT FROM 'object'
     OR (p_source_reference IS NOT NULL AND (
          v_source_reference IS NULL
          OR length(v_source_reference) NOT BETWEEN 1 AND 200
          OR v_source_reference ~ '://'
          OR position('@' in v_source_reference)>0
        ))
  THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid provider reconciliation evidence metadata is required';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM unnest(p_currency_codes) AS currency(currency_code)
     WHERE currency.currency_code IS NULL
        OR currency.currency_code !~ '^[A-Z]{3}$'
  ) OR cardinality(p_currency_codes)<>(
    SELECT count(DISTINCT currency.currency_code)
      FROM unnest(p_currency_codes) AS currency(currency_code)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reconciliation currency codes must be unique ISO-style codes';
  END IF;

  SELECT count(*)
    INTO v_balance_currency_count
    FROM jsonb_object_keys(p_balances_by_currency);

  IF v_balance_currency_count<>cardinality(p_currency_codes) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reconciliation balances must cover every declared currency exactly once';
  END IF;

  FOR v_balance IN
    SELECT entry.key,entry.value
      FROM jsonb_each(p_balances_by_currency) AS entry(key,value)
  LOOP
    IF NOT (v_balance.key=ANY(p_currency_codes)) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reconciliation balances contain an undeclared currency';
    END IF;

    IF jsonb_typeof(v_balance.value) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each currency balance must be an object';
    END IF;

    SELECT count(*)
      INTO v_balance_field_count
      FROM jsonb_object_keys(v_balance.value);

    IF v_balance_field_count<>2 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each currency balance must contain exactly the source and target amounts';
    END IF;

    IF jsonb_typeof(v_balance.value->'current_source_balance') IS DISTINCT FROM 'string'
       OR jsonb_typeof(v_balance.value->'target_source_balance') IS DISTINCT FROM 'string'
       OR coalesce(v_balance.value->>'current_source_balance','') !~ '^-?(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
       OR coalesce(v_balance.value->>'target_source_balance','') !~ '^-?(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
    THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='currency balances must be canonical decimal strings';
    END IF;

    IF p_reconciliation_result='matched'
       AND (v_balance.value->>'current_source_balance')::numeric
           <> (v_balance.value->>'target_source_balance')::numeric
    THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='matched reconciliation requires equal source and target balances for every currency';
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1
      FROM jsonb_each_text(p_record_counts) AS entry(key,value)
     WHERE entry.value IS NULL OR entry.value !~ '^[0-9]{1,9}$'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reconciliation record counts must be non-negative integers';
  END IF;
  SELECT r.* INTO v_request
    FROM public.customer_financial_source_change_requests r
   WHERE r.id=p_request_id
   FOR UPDATE;
  IF NOT FOUND OR v_request.status NOT IN ('pending_reconciliation','pending_approval') THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='pending source-change request is not available for reconciliation';
  END IF;
  SELECT b.* INTO v_binding
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_request.organization_id AND b.customer_id=v_request.customer_id
   FOR UPDATE;
  IF NOT FOUND OR v_binding.revision<>v_request.expected_binding_revision
     OR v_binding.source_mode<>v_request.current_source_mode THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='current source binding changed before reconciliation evidence was recorded';
  END IF;
  SELECT e.* INTO v_existing
    FROM public.customer_financial_source_reconciliation_evidence e
   WHERE e.request_id=v_request.id AND e.evidence_sha256=p_evidence_sha256;
  IF FOUND THEN
    IF v_existing.reconciliation_result<>p_reconciliation_result
       OR v_existing.source_as_of<>p_source_as_of
       OR v_existing.currency_codes<>p_currency_codes
       OR v_existing.record_counts<>p_record_counts
       OR v_existing.balances_by_currency<>p_balances_by_currency
       OR v_existing.source_reference IS DISTINCT FROM v_source_reference
       OR v_existing.company_external_ref IS DISTINCT FROM v_request.target_company_external_ref
       OR v_existing.branch_external_ref IS DISTINCT FROM v_request.target_branch_external_ref THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reconciliation evidence hash was replayed with different metadata';
    END IF;
    RETURN pg_catalog.jsonb_build_object('evidence_id',v_existing.id,'status',v_request.status,'replayed',true);
  END IF;
  INSERT INTO public.customer_financial_source_reconciliation_evidence(
    organization_id,customer_id,request_id,current_source_mode,target_source_mode,
    company_external_ref,branch_external_ref,
    reconciliation_result,source_as_of,evidence_sha256,currency_codes,record_counts,balances_by_currency,source_reference
  ) VALUES (
    v_request.organization_id,v_request.customer_id,v_request.id,v_request.current_source_mode,v_request.target_source_mode,
    v_request.target_company_external_ref,v_request.target_branch_external_ref,
    p_reconciliation_result,p_source_as_of,p_evidence_sha256,p_currency_codes,p_record_counts,p_balances_by_currency,
    v_source_reference
  ) RETURNING * INTO v_evidence;
  UPDATE public.customer_financial_source_change_requests
     SET latest_evidence_id=v_evidence.id,
         status=CASE WHEN p_reconciliation_result='matched' THEN 'pending_approval' ELSE 'pending_reconciliation' END,
         updated_at=statement_timestamp()
   WHERE id=v_request.id;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_request.organization_id,NULL,'customer.financial_source.reconciliation.recorded',
    'customer_financial_source_change_request',v_request.id,
    pg_catalog.jsonb_build_object('status',v_request.status),
    pg_catalog.jsonb_build_object('evidence_id',v_evidence.id,'result',p_reconciliation_result,
      'source_as_of',p_source_as_of,'evidence_sha256',p_evidence_sha256));
  RETURN pg_catalog.jsonb_build_object('evidence_id',v_evidence.id,
    'status',CASE WHEN p_reconciliation_result='matched' THEN 'pending_approval' ELSE 'pending_reconciliation' END,
    'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.record_customer_financial_source_reconciliation_evidence(uuid,timestamptz,text,text,text[],jsonb,jsonb,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_customer_financial_source_reconciliation_evidence(uuid,timestamptz,text,text,text[],jsonb,jsonb,text) TO service_role;
CREATE OR REPLACE FUNCTION public.review_customer_financial_source_change(
  p_request_id uuid,
  p_decision text,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_request public.customer_financial_source_change_requests%ROWTYPE;
  v_binding public.customer_financial_source_bindings%ROWTYPE;
  v_evidence public.customer_financial_source_reconciliation_evidence%ROWTYPE;
  v_old jsonb;
  v_new jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL
     OR NOT public.current_actor_has_capability('finance.customer_source.approve') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance.customer_source.approve capability required';
  END IF;
  IF p_request_id IS NULL OR p_decision IS NULL OR p_decision NOT IN ('approve','reject')
     OR p_reason IS NULL OR length(btrim(p_reason))<5 OR length(btrim(p_reason))>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='request, approve/reject decision and review reason are required';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization context required';
  END IF;
  SELECT r.* INTO v_request
    FROM public.customer_financial_source_change_requests r
   WHERE r.id=p_request_id AND r.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='source-change request is outside the active finance organization';
  END IF;
  IF v_request.requested_by=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='maker-checker requires a reviewer different from the requester';
  END IF;
  IF v_request.status IN ('approved','rejected') THEN
    IF v_request.reviewed_by=v_actor
       AND ((p_decision='approve' AND v_request.status='approved')
         OR (p_decision='reject' AND v_request.status='rejected'))
       AND v_request.review_reason=btrim(p_reason) THEN
      RETURN pg_catalog.jsonb_build_object('request_id',v_request.id,'status',v_request.status,'replayed',true);
    END IF;
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='source-change request has already been reviewed';
  END IF;
  IF v_request.status NOT IN ('pending_reconciliation','pending_approval') THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='source-change request is not reviewable';
  END IF;
  SELECT b.* INTO v_binding
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_request.organization_id AND b.customer_id=v_request.customer_id
   FOR UPDATE;
  IF NOT FOUND OR v_binding.revision<>v_request.expected_binding_revision
     OR v_binding.source_mode<>v_request.current_source_mode THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='customer financial source changed while this request was pending';
  END IF;
  IF p_decision='reject' THEN
    UPDATE public.customer_financial_source_change_requests
       SET status='rejected',reviewed_by=v_actor,review_reason=btrim(p_reason),
           reviewed_at=statement_timestamp(),updated_at=statement_timestamp()
     WHERE id=v_request.id RETURNING * INTO v_request;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES(v_org,v_actor,'customer.financial_source.change.rejected','customer_financial_source_change_request',v_request.id,
      pg_catalog.jsonb_build_object('status','pending'),
      pg_catalog.jsonb_build_object('status','rejected','reason',v_request.review_reason));
    RETURN pg_catalog.jsonb_build_object('request_id',v_request.id,'status',v_request.status,'replayed',false);
  END IF;
  IF v_request.status<>'pending_approval' OR v_request.latest_evidence_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='a matched provider reconciliation is required before source activation';
  END IF;
  SELECT e.* INTO v_evidence
    FROM public.customer_financial_source_reconciliation_evidence e
   WHERE e.id=v_request.latest_evidence_id AND e.request_id=v_request.id
     AND e.organization_id=v_org AND e.reconciliation_result='matched'
     AND e.current_source_mode=v_request.current_source_mode
     AND e.target_source_mode=v_request.target_source_mode
     AND e.company_external_ref IS NOT DISTINCT FROM v_request.target_company_external_ref
     AND e.branch_external_ref IS NOT DISTINCT FROM v_request.target_branch_external_ref
   FOR SHARE;
  IF NOT FOUND OR v_evidence.source_as_of<statement_timestamp()-interval '24 hours'
     OR v_evidence.source_as_of>statement_timestamp() THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='matched source reconciliation evidence is missing or older than 24 hours';
  END IF;

  v_old:=pg_catalog.to_jsonb(v_binding);
  UPDATE public.customer_financial_source_bindings
     SET source_mode=v_request.target_source_mode,
         source_status='active',
         external_account_ref=v_request.target_external_account_ref,
         company_external_ref=v_request.target_company_external_ref,
         branch_external_ref=v_request.target_branch_external_ref,
         source_as_of=CASE WHEN v_request.target_source_mode='APP_ONLY' THEN NULL ELSE v_evidence.source_as_of END,
         last_synced_at=CASE WHEN v_request.target_source_mode='APP_ONLY' THEN NULL ELSE v_evidence.recorded_at END,
         source_evidence_sha256=CASE WHEN v_request.target_source_mode='APP_ONLY' THEN NULL ELSE v_evidence.evidence_sha256 END,
         verified_at=statement_timestamp(),
         revision=revision+1,updated_by=v_actor,updated_at=statement_timestamp()
   WHERE organization_id=v_org AND customer_id=v_request.customer_id
   RETURNING * INTO v_binding;
  v_new:=pg_catalog.to_jsonb(v_binding);
  UPDATE public.customer_financial_source_change_requests
     SET status='approved',reviewed_by=v_actor,review_reason=btrim(p_reason),
         reviewed_at=statement_timestamp(),updated_at=statement_timestamp()
   WHERE id=v_request.id RETURNING * INTO v_request;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'customer.financial_source.change.approved','customer_financial_source_binding',
    v_request.customer_id,v_old,v_new);
  RETURN pg_catalog.jsonb_build_object('request_id',v_request.id,'status',v_request.status,
    'source_mode',v_binding.source_mode,'revision',v_binding.revision,'replayed',false);
END
$function$;
REVOKE ALL ON FUNCTION public.review_customer_financial_source_change(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.review_customer_financial_source_change(uuid,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_customer_financial_source_sync(
  p_organization_id uuid,
  p_customer_id uuid,
  p_source_mode text,
  p_external_account_ref text,
  p_source_as_of timestamptz,
  p_evidence_sha256 text,
  p_record_count integer,
  p_currency_codes text[],
  p_company_external_ref text,
  p_branch_external_ref text,
  p_source_reference text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_binding public.customer_financial_source_bindings%ROWTYPE;
  v_existing public.customer_financial_source_sync_evidence%ROWTYPE;
  v_sync public.customer_financial_source_sync_evidence%ROWTYPE;
  v_source_reference text;
BEGIN
  v_source_reference:=nullif(btrim(coalesce(p_source_reference,'')),'');
  IF auth.uid() IS NOT NULL OR coalesce(auth.role(),'')<>'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='service-role ERP financial sync writer required';
  END IF;
  IF p_organization_id IS NULL OR p_customer_id IS NULL
     OR p_source_mode IS NULL OR p_source_mode NOT IN ('ONYX','MUTAKAMEL')
     OR p_external_account_ref IS NULL OR length(btrim(p_external_account_ref)) NOT BETWEEN 1 AND 160
     OR p_external_account_ref ~ '://' OR position('@' in p_external_account_ref)>0
     OR p_source_as_of IS NULL OR p_source_as_of>statement_timestamp()
     OR p_evidence_sha256 IS NULL OR p_evidence_sha256 !~ '^[0-9a-f]{64}$'
     OR p_record_count IS NULL OR p_record_count<0
     OR p_currency_codes IS NULL OR cardinality(p_currency_codes) NOT BETWEEN 1 AND 10
     OR p_company_external_ref IS NULL OR length(btrim(p_company_external_ref)) NOT BETWEEN 1 AND 256
     OR p_company_external_ref ~ '://' OR position('@' in p_company_external_ref)>0
     OR p_branch_external_ref IS NULL OR length(btrim(p_branch_external_ref)) NOT BETWEEN 1 AND 256
     OR p_branch_external_ref ~ '://' OR position('@' in p_branch_external_ref)>0
     OR array_position(p_currency_codes,NULL) IS NOT NULL
     OR EXISTS(SELECT 1 FROM unnest(p_currency_codes) AS u(currency_code) WHERE u.currency_code !~ '^[A-Z]{3}$')
     OR cardinality(p_currency_codes)<>(SELECT count(DISTINCT u.currency_code) FROM unnest(p_currency_codes) AS u(currency_code))
     OR (p_source_reference IS NOT NULL AND (v_source_reference IS NULL
        OR length(v_source_reference) NOT BETWEEN 1 AND 200
        OR v_source_reference ~ '://' OR position('@' in v_source_reference)>0)) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid ERP source sync evidence metadata is required';
  END IF;
  SELECT b.* INTO v_binding
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=p_organization_id AND b.customer_id=p_customer_id
   FOR UPDATE;
  IF NOT FOUND OR v_binding.source_status<>'active'
     OR v_binding.source_mode<>p_source_mode
     OR v_binding.external_account_ref<>btrim(p_external_account_ref)
     OR v_binding.company_external_ref<>btrim(p_company_external_ref)
     OR v_binding.branch_external_ref<>btrim(p_branch_external_ref) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='ERP sync does not match the active customer financial source binding';
  END IF;
  SELECT e.* INTO v_existing
    FROM public.customer_financial_source_sync_evidence e
   WHERE e.organization_id=p_organization_id AND e.customer_id=p_customer_id
     AND e.evidence_sha256=p_evidence_sha256;
  IF FOUND THEN
    IF v_existing.source_as_of<>p_source_as_of OR v_existing.source_mode<>p_source_mode
       OR v_existing.external_account_ref<>btrim(p_external_account_ref)
       OR v_existing.company_external_ref<>btrim(p_company_external_ref)
       OR v_existing.branch_external_ref<>btrim(p_branch_external_ref)
       OR v_existing.record_count<>p_record_count OR v_existing.currency_codes<>p_currency_codes
       OR v_existing.source_reference IS DISTINCT FROM v_source_reference THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP sync evidence hash was replayed with different metadata';
    END IF;
    RETURN pg_catalog.jsonb_build_object('sync_id',v_existing.id,'replayed',true,'source_as_of',v_existing.source_as_of);
  END IF;
  IF v_binding.source_as_of IS NOT NULL AND p_source_as_of<v_binding.source_as_of THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='stale ERP source snapshot cannot move the customer statement watermark backwards';
  END IF;
  INSERT INTO public.customer_financial_source_sync_evidence(
    organization_id,customer_id,source_mode,external_account_ref,company_external_ref,branch_external_ref,
    source_as_of,evidence_sha256,record_count,currency_codes,source_reference
  ) VALUES (
    p_organization_id,p_customer_id,p_source_mode,btrim(p_external_account_ref),
    btrim(p_company_external_ref),btrim(p_branch_external_ref),p_source_as_of,
    p_evidence_sha256,p_record_count,p_currency_codes,v_source_reference
  ) RETURNING * INTO v_sync;
  UPDATE public.customer_financial_source_bindings
     SET source_as_of=p_source_as_of,last_synced_at=statement_timestamp(),
         source_evidence_sha256=p_evidence_sha256,updated_at=statement_timestamp()
   WHERE organization_id=p_organization_id AND customer_id=p_customer_id
   RETURNING * INTO v_binding;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(p_organization_id,NULL,'customer.financial_source.sync.recorded','customer_financial_source_binding',p_customer_id,
    pg_catalog.jsonb_build_object('source_as_of',v_sync.source_as_of),
    pg_catalog.jsonb_build_object('sync_id',v_sync.id,'source_mode',v_sync.source_mode,
      'source_as_of',v_sync.source_as_of,'evidence_sha256',v_sync.evidence_sha256,'record_count',v_sync.record_count));
  RETURN pg_catalog.jsonb_build_object('sync_id',v_sync.id,'replayed',false,'source_as_of',v_sync.source_as_of);
END
$function$;
REVOKE ALL ON FUNCTION public.record_customer_financial_source_sync(uuid,uuid,text,text,timestamptz,text,integer,text[],text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_customer_financial_source_sync(uuid,uuid,text,text,timestamptz,text,integer,text[],text,text,text) TO service_role;
CREATE OR REPLACE FUNCTION public.get_my_customer_financial_source()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_customer uuid:=public.current_customer_id();
  v_org uuid;
  v_binding public.customer_financial_source_bindings%ROWTYPE;
  v_is_stale boolean;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_customer IS NULL
     OR NOT (public.current_customer_can('statement.read') OR public.current_customer_can('invoices.read')) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='an authenticated customer with invoice or statement read access is required';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active customer organization context required';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.customers c
     WHERE c.id=v_customer AND c.organization_id=v_org AND c.status='approved'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer is outside the active organization';
  END IF;
  SELECT b.* INTO v_binding
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_org AND b.customer_id=v_customer;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='customer financial source binding is not configured';
  END IF;
  v_is_stale:=v_binding.source_mode<>'APP_ONLY'
    AND (v_binding.source_as_of IS NULL OR v_binding.source_as_of<statement_timestamp()-interval '24 hours');
  RETURN pg_catalog.jsonb_build_object(
    'source_mode',v_binding.source_mode,
    'source_status',v_binding.source_status,
    'source_as_of',v_binding.source_as_of,
    'last_synced_at',v_binding.last_synced_at,
    'verified_at',v_binding.verified_at,
    'revision',v_binding.revision,
    'is_stale',v_is_stale,
    'can_read_app_ledger',v_binding.source_mode='APP_ONLY' AND v_binding.source_status='active'
      AND (NOT v_is_stale)
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_my_customer_financial_source() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_my_customer_financial_source() TO authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_financial_source_for_staff(p_customer_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_org uuid;
  v_binding public.customer_financial_source_bindings%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL
     OR NOT public.current_actor_has_capability('finance.workspace.manage') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance.workspace.manage capability required';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization context required';
  END IF;
  SELECT b.* INTO v_binding
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_org AND b.customer_id=p_customer_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer source is outside the active organization';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'customer_id',v_binding.customer_id,'source_mode',v_binding.source_mode,
    'source_status',v_binding.source_status,'external_account_ref',v_binding.external_account_ref,
    'company_external_ref',v_binding.company_external_ref,'branch_external_ref',v_binding.branch_external_ref,
    'source_as_of',v_binding.source_as_of,'last_synced_at',v_binding.last_synced_at,
    'verified_at',v_binding.verified_at,'revision',v_binding.revision,
    'is_stale',v_binding.source_mode<>'APP_ONLY'
      AND (v_binding.source_as_of IS NULL OR v_binding.source_as_of<statement_timestamp()-interval '24 hours')
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_customer_financial_source_for_staff(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_financial_source_for_staff(uuid) TO authenticated;
ALTER FUNCTION public.get_customer_account_statement()
  RENAME TO get_customer_account_statement_app_only_internal;
REVOKE ALL ON FUNCTION public.get_customer_account_statement_app_only_internal() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_account_statement()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_customer uuid;
  v_org uuid;
  v_locked_customer uuid;
  v_binding public.customer_financial_source_bindings%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='an authenticated customer account is required';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active customer organization context required';
  END IF;
  IF NOT public.current_customer_can('statement.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to read the account statement';
  END IF;
  v_customer:=public.current_customer_id();
  IF v_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer account is not linked to the active profile';
  END IF;
  SELECT c.id INTO v_locked_customer
    FROM public.customers c
   WHERE c.id=v_customer AND c.organization_id=v_org AND c.status='approved'
   FOR SHARE;
  IF v_locked_customer IS NULL OR NOT public.current_customer_can('statement.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer statement access is outside the active customer scope';
  END IF;
  SELECT b.* INTO v_binding
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_org AND b.customer_id=v_customer
   FOR SHARE;
  IF NOT FOUND OR v_binding.source_status<>'active' THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='customer financial source is not active; statement access is blocked';
  END IF;
  IF v_binding.source_mode<>'APP_ONLY' THEN
    IF v_binding.source_as_of IS NULL OR v_binding.source_as_of<statement_timestamp()-interval '24 hours' THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='external customer statement source is stale; app ledger fallback is prohibited';
    END IF;
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='external customer statement adapter is not available for the configured provider; app ledger fallback is prohibited';
  END IF;
  RETURN public.get_customer_account_statement_app_only_internal();
END
$function$;
REVOKE ALL ON FUNCTION public.get_customer_account_statement() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_account_statement() TO authenticated;
COMMENT ON FUNCTION public.get_customer_account_statement() IS
  'Routes the customer statement only to the server-selected financial source. APP_ONLY uses the existing internal ledger statement; ONYX/MUTAKAMEL fail closed until their provider reader is available and never fall back to the app ledger.';
REVOKE ALL ON FUNCTION public.get_customer_account_statement_app_only_internal() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.customer_app_only_invoice_read_allowed(
  p_customer_id uuid,
  p_organization_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_source_mode text;
  v_source_status text;
BEGIN
  IF auth.uid() IS NULL
     OR p_customer_id IS NULL
     OR p_organization_id IS NULL
     OR p_customer_id IS DISTINCT FROM public.current_customer_id()
     OR p_organization_id IS DISTINCT FROM public.current_organization_id()
     OR NOT public.current_customer_can('invoices.read') THEN
    RETURN false;
  END IF;

  -- Serialize a direct RLS invoice read with an approved source cutover.
  -- The shared row lock remains until the caller's statement transaction ends.
  SELECT b.source_mode,b.source_status
    INTO v_source_mode,v_source_status
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=p_organization_id
     AND b.customer_id=p_customer_id
   FOR SHARE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  RETURN v_source_mode='APP_ONLY' AND v_source_status='active';
END
$function$;
REVOKE ALL ON FUNCTION public.customer_app_only_invoice_read_allowed(uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_app_only_invoice_read_allowed(uuid,uuid) TO authenticated;
COMMENT ON FUNCTION public.customer_app_only_invoice_read_allowed(uuid,uuid) IS
  'Boolean-only source predicate for the current customer''s invoice RLS; does not disclose source mode, binding metadata or external account references.';
ALTER TABLE public.customer_invoices ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_invoice_items ENABLE ROW LEVEL SECURITY;
GRANT SELECT ON TABLE public.customer_invoice_items TO authenticated;
CREATE OR REPLACE FUNCTION public.staff_customer_app_only_financial_rows_read_allowed(
  p_customer_id uuid,
  p_organization_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_source_mode text;
  v_source_status text;
BEGIN
  IF auth.uid() IS NULL
     OR p_customer_id IS NULL
     OR p_organization_id IS NULL
     OR p_organization_id IS DISTINCT FROM public.current_organization_id()
     OR NOT public.is_staff() THEN
    RETURN false;
  END IF;

  -- Staff direct reads share the same source-binding lock order as source cutovers.
  SELECT b.source_mode,b.source_status
    INTO v_source_mode,v_source_status
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=p_organization_id
     AND b.customer_id=p_customer_id
   FOR SHARE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  RETURN v_source_mode='APP_ONLY' AND v_source_status='active';
END
$function$;
REVOKE ALL ON FUNCTION public.staff_customer_app_only_financial_rows_read_allowed(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.staff_customer_app_only_financial_rows_read_allowed(uuid,uuid) TO authenticated;
COMMENT ON FUNCTION public.staff_customer_app_only_financial_rows_read_allowed(uuid,uuid) IS
  'Boolean-only staff direct-read guard for app-ledger financial rows; preserves existing staff/current-organization scope and requires the active APP_ONLY customer source.';
DROP POLICY IF EXISTS customer_invoice_financial_source_read_guard ON public.customer_invoices;
CREATE POLICY customer_invoice_financial_source_read_guard
  ON public.customer_invoices
  AS RESTRICTIVE
  FOR SELECT
  TO authenticated
  USING (
    (public.is_staff()
      AND organization_id = public.current_organization_id()
      AND public.staff_customer_app_only_financial_rows_read_allowed(customer_id, organization_id))
    OR public.customer_app_only_invoice_read_allowed(customer_id, organization_id)
  );
DROP POLICY IF EXISTS customer_invoice_item_financial_source_read_guard ON public.customer_invoice_items;
CREATE POLICY customer_invoice_item_financial_source_read_guard
  ON public.customer_invoice_items
  AS RESTRICTIVE
  FOR SELECT
  TO authenticated
  USING (
    EXISTS (
      SELECT 1
        FROM public.customer_invoices staff_invoice
       WHERE staff_invoice.id = customer_invoice_items.invoice_id
         AND staff_invoice.organization_id = customer_invoice_items.organization_id
         AND staff_invoice.organization_id = public.current_organization_id()
         AND public.is_staff()
         AND public.staff_customer_app_only_financial_rows_read_allowed(
           staff_invoice.customer_id,staff_invoice.organization_id)
    )
    OR EXISTS (
      SELECT 1
        FROM public.customer_invoices customer_invoice
       WHERE customer_invoice.id = customer_invoice_items.invoice_id
         AND customer_invoice.organization_id = customer_invoice_items.organization_id
         AND public.customer_app_only_invoice_read_allowed(
           customer_invoice.customer_id,customer_invoice.organization_id)
    )
  );
COMMENT ON POLICY customer_invoice_financial_source_read_guard ON public.customer_invoices IS
  'Restricts customer direct invoice metadata reads to the active APP_ONLY source through a boolean-only SECURITY DEFINER guard; finance staff remain subject to existing permissive tenant/role policies.';
COMMENT ON POLICY customer_invoice_item_financial_source_read_guard ON public.customer_invoice_items IS
  'Restricts customer direct invoice-line reads to the active APP_ONLY source through the invoice source guard; finance staff remain subject to existing permissive tenant/role policies.';
CREATE OR REPLACE FUNCTION public.get_customer_invoice_pdf(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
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
  v_locked_customer uuid;
  v_show_financial boolean := false;
  v_show_tier boolean := false;
  v_customer_tier text := 'retail';
  v_customer_status text;
  v_tier_label text;
  v_app_only_source boolean;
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

  -- Serialize sensitive invoice reads with customer-company member revocation.
  -- The second capability check must see the committed result after a lock wait.
  SELECT c.id
    INTO v_locked_customer
    FROM public.customers c
   WHERE c.id = v_customer
     AND c.organization_id = v_org
   FOR SHARE;

  IF v_locked_customer IS NULL OR NOT public.current_customer_can('invoices.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='authenticated active customer with invoice-read permission required';
  END IF;

  -- Keep the source binding locked for the duration of the PDF read. A concurrent
  -- maker/checker source cutover must wait; a completed external cutover is fail-closed.
  SELECT b.source_mode = 'APP_ONLY' AND b.source_status = 'active'
    INTO v_app_only_source
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id = v_org
     AND b.customer_id = v_customer
   FOR SHARE;
  IF v_app_only_source IS DISTINCT FROM true THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='APP_ONLY invoice PDF is not available for an external customer financial source';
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
  'Returns only the active APP_ONLY customer invoice PDF; denies APP_ONLY documents after external-source cutover and locks the selected customer source during the read.';
ALTER TABLE public.customer_payments ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS customer_payment_financial_source_read_guard
  ON public.customer_payments;
CREATE POLICY customer_payment_financial_source_read_guard
  ON public.customer_payments
  AS RESTRICTIVE
  FOR SELECT
  TO authenticated
  USING (
    public.staff_customer_app_only_financial_rows_read_allowed(customer_id,organization_id)
  );
COMMENT ON POLICY customer_payment_financial_source_read_guard
  ON public.customer_payments IS
  'Restricts direct staff reads of app-ledger payment allocations to customers whose active financial source remains APP_ONLY.';
CREATE OR REPLACE FUNCTION public.customer_app_only_receipt_read_allowed(
  p_customer_id uuid,
  p_organization_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_source_mode text;
  v_source_status text;
BEGIN
  IF auth.uid() IS NULL
     OR p_customer_id IS NULL
     OR p_organization_id IS NULL
     OR p_organization_id IS DISTINCT FROM public.current_organization_id()
     OR NOT public.can_manage_finance() THEN
    RETURN false;
  END IF;

  -- Direct finance receipt reads must serialize with the same source cutover lock.
  SELECT b.source_mode,b.source_status
    INTO v_source_mode,v_source_status
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=p_organization_id
     AND b.customer_id=p_customer_id
   FOR SHARE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  RETURN v_source_mode='APP_ONLY' AND v_source_status='active';
END
$function$;
REVOKE ALL ON FUNCTION public.customer_app_only_receipt_read_allowed(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.customer_app_only_receipt_read_allowed(uuid,uuid) TO authenticated;
COMMENT ON FUNCTION public.customer_app_only_receipt_read_allowed(uuid,uuid) IS
  'Boolean-only current-organization finance receipt source guard; never returns source binding metadata or external account references.';
DROP POLICY IF EXISTS customer_payment_receipt_financial_source_read_guard
  ON public.customer_payment_receipts;
CREATE POLICY customer_payment_receipt_financial_source_read_guard
  ON public.customer_payment_receipts
  AS RESTRICTIVE
  FOR SELECT
  TO authenticated
  USING (
    public.customer_app_only_receipt_read_allowed(customer_id,organization_id)
  );
COMMENT ON POLICY customer_payment_receipt_financial_source_read_guard
  ON public.customer_payment_receipts IS
  'Restricts direct finance receipt reads to the active APP_ONLY source for the current organization.';
CREATE OR REPLACE FUNCTION public.get_customer_payment_receipt_print_options(
  p_limit integer DEFAULT 100,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_organization_name text;
  v_total bigint;
  v_receipts jsonb;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.can_manage_finance()
     OR NOT EXISTS (
       SELECT 1
         FROM public.user_roles r
        WHERE r.profile_id = v_actor
          AND r.role IN ('admin', 'manager', 'accountant')
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'finance permission required to list customer payment receipts';
  END IF;

  SELECT NULLIF(pg_catalog.btrim(o.name), '')
    INTO v_organization_name
    FROM public.organizations o
   WHERE o.id = v_org
     AND o.is_active = true;
  IF v_organization_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'active organization identity is unavailable for receipt printing';
  END IF;

  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 200
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'receipt print page must use a limit of 1..200 and an offset of 0..10000000';
  END IF;

  -- This SECURITY DEFINER reader bypasses receipt-table RLS. Lock every APP_ONLY
  -- binding that can contribute a receipt before building the page, in deterministic
  -- customer order. Maker/Checker source cutover uses FOR UPDATE on the same rows.
  PERFORM b.customer_id
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_org
     AND b.source_mode='APP_ONLY'
     AND b.source_status='active'
     AND EXISTS (
       SELECT 1
         FROM public.customer_payment_receipts r
        WHERE r.organization_id=b.organization_id
          AND r.customer_id=b.customer_id
     )
   ORDER BY b.customer_id
   FOR SHARE OF b;

  -- One statement snapshot keeps total, page rows and has_more consistent
  -- while receipts are recorded and customer financial sources are cut over.
  WITH scoped_receipts AS MATERIALIZED (
    SELECT
      r.id,
      r.receipt_number,
      c.customer_code,
      COALESCE(
        NULLIF(pg_catalog.btrim(c.business_name), ''),
        NULLIF(pg_catalog.btrim(c.contact_name), ''),
        'عميل غير مسمى'
      ) AS customer_name,
      r.currency,
      r.total_amount,
      r.allocation_count,
      r.paid_at,
      r.payment_method,
      r.reference
    FROM public.customer_payment_receipts r
    JOIN public.customer_financial_source_bindings b
      ON b.organization_id = r.organization_id
     AND b.customer_id = r.customer_id
     AND b.source_mode = 'APP_ONLY'
     AND b.source_status = 'active'
    JOIN public.customers c
      ON c.id = r.customer_id
     AND c.organization_id = r.organization_id
    WHERE r.organization_id = v_org
  ),
  page_receipts AS MATERIALIZED (
    SELECT *
      FROM scoped_receipts
     ORDER BY paid_at DESC,id DESC
     LIMIT p_limit
     OFFSET p_offset
  )
  SELECT
    (SELECT pg_catalog.count(*) FROM scoped_receipts),
    COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',page.id::text,
          'receipt_number',page.receipt_number::text,
          'customer_code',page.customer_code,
          'customer_name',page.customer_name,
          'currency',page.currency,
          'total_amount',page.total_amount::text,
          'allocation_count',page.allocation_count,
          'paid_at',page.paid_at,
          'payment_method',page.payment_method,
          'reference',page.reference
        )
        ORDER BY page.paid_at DESC,page.id DESC
      )
      FROM page_receipts page
    ),'[]'::jsonb)
    INTO v_total,v_receipts;

  RETURN pg_catalog.jsonb_build_object(
    'organization_name', v_organization_name,
    'receipts', v_receipts,
    'total', v_total,
    'limit', p_limit,
    'offset', p_offset,
    'has_more', v_total > (p_offset::bigint + p_limit::bigint)
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.get_staff_customer_payment_receipt_print_data(
  p_receipt_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_organization_name text;
  v_receipt public.customer_payment_receipts%ROWTYPE;
  v_customer jsonb;
  v_allocations jsonb;
  v_allocation_count integer;
  v_distinct_invoice_count integer;
  v_allocation_total numeric(15,2);
  v_invalid_allocation_count integer;
  v_source_mode text;
  v_source_status text;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.can_manage_finance()
     OR NOT EXISTS (
       SELECT 1
         FROM public.user_roles r
        WHERE r.profile_id = v_actor
          AND r.role IN ('admin', 'manager', 'accountant')
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'finance permission required to print a customer payment receipt';
  END IF;

  IF p_receipt_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'customer payment receipt id is required';
  END IF;

  SELECT r.*
    INTO v_receipt
    FROM public.customer_payment_receipts r
   WHERE r.id = p_receipt_id
     AND r.organization_id = v_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'customer payment receipt was not found in the active organization';
  END IF;

  -- A financial source cutover takes an exclusive binding lock. Lock and re-read
  -- the selected binding here so printing cannot race an approved APP_ONLY cutover.
  SELECT b.source_mode,b.source_status
    INTO v_source_mode,v_source_status
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_receipt.organization_id
     AND b.customer_id=v_receipt.customer_id
   FOR SHARE;
  IF NOT FOUND OR v_source_mode<>'APP_ONLY' OR v_source_status<>'active' THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='APP_ONLY receipt print is not available for an external customer financial source';
  END IF;

  -- Keep the global lock order consistent with customer receipt printing:
  -- financial-source binding, receipt header, then allocation rows.
  -- Re-read the header after the source lock and block FK KEY SHARE references
  -- that could append a new allocation after validation.
  SELECT r.*
    INTO v_receipt
    FROM public.customer_payment_receipts r
   WHERE r.id=p_receipt_id
     AND r.organization_id=v_org
     AND r.customer_id=v_receipt.customer_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='customer payment receipt was not found in the active organization';
  END IF;

  PERFORM cp.id
    FROM public.customer_payments cp
   WHERE cp.receipt_id=v_receipt.id
   FOR SHARE;


  -- Validate the exact allocation set and build the printable representation
  -- from one materialized statement snapshot.
  WITH staff_receipt_allocations AS MATERIALIZED (
    SELECT
      cp.id,
      cp.invoice_id,
      cp.amount,
      cp.organization_id,
      cp.customer_id,
      invoice.id AS matched_invoice_id,
      invoice.currency AS invoice_currency,
      invoice.invoice_number,
      invoice.issued_at
    FROM public.customer_payments cp
    LEFT JOIN public.customer_invoices invoice
      ON invoice.id=cp.invoice_id
     AND invoice.organization_id=cp.organization_id
     AND invoice.customer_id=cp.customer_id
    WHERE cp.receipt_id=v_receipt.id
  )
  SELECT
    pg_catalog.count(*)::integer,
    pg_catalog.count(DISTINCT staff_receipt_allocations.invoice_id)::integer,
    COALESCE(pg_catalog.sum(staff_receipt_allocations.amount),0)::numeric(15,2),
    pg_catalog.count(*) FILTER (
      WHERE staff_receipt_allocations.amount IS NULL
         OR staff_receipt_allocations.amount<=0
         OR staff_receipt_allocations.organization_id IS DISTINCT FROM v_org
         OR staff_receipt_allocations.customer_id IS DISTINCT FROM v_receipt.customer_id
         OR staff_receipt_allocations.invoice_id IS NULL
         OR staff_receipt_allocations.matched_invoice_id IS NULL
         OR staff_receipt_allocations.invoice_currency IS DISTINCT FROM v_receipt.currency
    )::integer,
    COALESCE(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'invoice_number',staff_receipt_allocations.invoice_number,
          'invoice_issued_at',staff_receipt_allocations.issued_at,
          'currency',staff_receipt_allocations.invoice_currency,
          'amount',staff_receipt_allocations.amount::text
        )
        ORDER BY staff_receipt_allocations.issued_at,staff_receipt_allocations.invoice_number,staff_receipt_allocations.id
      ),
      '[]'::jsonb
    )
    INTO
      v_allocation_count,
      v_distinct_invoice_count,
      v_allocation_total,
      v_invalid_allocation_count,
      v_allocations
    FROM staff_receipt_allocations;

  IF v_receipt.receipt_number IS NULL
     OR v_allocation_count <> v_receipt.allocation_count
     OR v_allocation_count NOT BETWEEN 2 AND 50
     OR v_distinct_invoice_count <> v_allocation_count
     OR v_invalid_allocation_count <> 0
     OR v_allocation_total IS DISTINCT FROM v_receipt.total_amount
     OR pg_catalog.jsonb_array_length(v_allocations) <> v_allocation_count THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'receipt allocations do not reconcile to the saved receipt header; printing was denied';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id', c.id::text,
    'customer_code', c.customer_code,
    'business_name', c.business_name,
    'contact_name', c.contact_name
  )
    INTO v_customer
    FROM public.customers c
   WHERE c.id = v_receipt.customer_id
     AND c.organization_id = v_org;
  IF v_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'receipt customer was not found in the active organization';
  END IF;

  SELECT NULLIF(pg_catalog.btrim(o.name), '')
    INTO v_organization_name
    FROM public.organizations o
   WHERE o.id = v_org
     AND o.is_active = true;
  IF v_organization_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'active organization identity is unavailable for receipt printing';
  END IF;

  -- v_allocations was reconciled and assembled in the same statement snapshot.

  -- Deliberately omit private notes, idempotency keys, raw organization IDs and internal payment IDs.
  RETURN pg_catalog.jsonb_build_object(
    'organization_name', v_organization_name,
    'receipt', pg_catalog.jsonb_build_object(
      'id', v_receipt.id::text,
      'receipt_number', v_receipt.receipt_number::text,
      'currency', v_receipt.currency,
      'total_amount', v_receipt.total_amount::text,
      'allocation_count', v_receipt.allocation_count,
      'payment_method', v_receipt.payment_method,
      'reference', v_receipt.reference,
      'paid_at', v_receipt.paid_at
    ),
    'customer', v_customer,
    'allocations', v_allocations
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.get_my_customer_payment_receipt_print_options(
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid := public.current_customer_id();
  v_org uuid := public.current_organization_id();
  v_profile_org uuid;
  v_source_mode text;
  v_source_status text;
  v_organization_name text;
  v_total bigint;
  v_receipts jsonb;
BEGIN
  IF auth.uid() IS NULL
     OR v_profile IS NULL
     OR v_customer IS NULL
     OR v_org IS NULL
     OR NOT (
       public.current_customer_can('statement.read')
       OR public.current_customer_can('invoices.read')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer with invoice or statement read permission required for receipt history';
  END IF;

  SELECT p.organization_id
    INTO v_profile_org
    FROM public.profiles p
    JOIN public.organizations o
      ON o.id=p.organization_id
     AND o.is_active=true
   WHERE p.id=v_profile
     AND p.auth_user_id=auth.uid()
     AND p.is_active=true
     AND p.organization_id=v_org;
  IF v_profile_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer organization context required for receipt history';
  END IF;

  IF NOT EXISTS (
    SELECT 1
      FROM public.customers c
     WHERE c.id=v_customer
       AND c.organization_id=v_org
       AND c.status='approved'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer is outside the active organization for receipt history';
  END IF;

  -- Keep the binding lock through the page read so a source cutover cannot
  -- interleave the APP_ONLY receipt snapshot.
  SELECT b.source_mode,b.source_status
    INTO v_source_mode,v_source_status
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_org
     AND b.customer_id=v_customer
   FOR SHARE;
  IF NOT FOUND
     OR v_source_mode IS DISTINCT FROM 'APP_ONLY'
     OR v_source_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='APP_ONLY customer receipt history is unavailable for this financial source';
  END IF;

  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer receipt page must use a limit of 1..100 and offset of 0..10000000';
  END IF;

  SELECT NULLIF(pg_catalog.btrim(o.name),'')
    INTO v_organization_name
    FROM public.organizations o
   WHERE o.id=v_org
     AND o.is_active=true;
  IF v_organization_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='active organization identity is unavailable for customer receipt printing';
  END IF;

  -- A materialized scoped set gives count and page the same statement snapshot.
  WITH scoped_receipts AS MATERIALIZED (
    SELECT
      r.id,
      r.receipt_number,
      c.customer_code,
      COALESCE(
        NULLIF(pg_catalog.btrim(c.business_name),''),
        NULLIF(pg_catalog.btrim(c.contact_name),''),
        'عميل غير مسمى'
      ) AS customer_name,
      r.currency,
      r.total_amount,
      r.allocation_count,
      r.paid_at,
      r.payment_method,
      r.reference
    FROM public.customer_payment_receipts r
    JOIN public.customers c
      ON c.id=r.customer_id
     AND c.organization_id=r.organization_id
    WHERE r.organization_id=v_org
      AND r.customer_id=v_customer
  ),
  page_receipts AS (
    SELECT *
      FROM scoped_receipts
     ORDER BY paid_at DESC,id DESC
     LIMIT p_limit
     OFFSET p_offset
  )
  SELECT
    (SELECT pg_catalog.count(*) FROM scoped_receipts),
    COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',page.id::text,
          'receipt_number',page.receipt_number::text,
          'customer_code',page.customer_code,
          'customer_name',page.customer_name,
          'currency',page.currency,
          'total_amount',page.total_amount::text,
          'allocation_count',page.allocation_count,
          'paid_at',page.paid_at,
          'payment_method',page.payment_method,
          'reference',page.reference
        )
        ORDER BY page.paid_at DESC,page.id DESC
      )
      FROM page_receipts page
    ),'[]'::jsonb)
    INTO v_total,v_receipts;

  RETURN pg_catalog.jsonb_build_object(
    'organization_name',v_organization_name,
    'receipts',v_receipts,
    'total',v_total,
    'limit',p_limit,
    'offset',p_offset,
    'has_more',v_total>(p_offset::bigint+p_limit::bigint)
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_my_customer_payment_receipt_print_options(integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_my_customer_payment_receipt_print_options(integer,integer) TO authenticated;
COMMENT ON FUNCTION public.get_my_customer_payment_receipt_print_options(integer,integer) IS
  'Customer-only paged APP_ONLY receipt selector. Derives identity from the authenticated customer and locks the source binding during the snapshot.';
CREATE OR REPLACE FUNCTION public.get_my_customer_payment_receipt_print_data(
  p_receipt_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid := public.current_customer_id();
  v_org uuid := public.current_organization_id();
  v_profile_org uuid;
  v_source_mode text;
  v_source_status text;
  v_receipt public.customer_payment_receipts%ROWTYPE;
  v_organization_name text;
  v_customer_document jsonb;
  v_allocations jsonb;
  v_allocation_count integer;
  v_distinct_invoice_count integer;
  v_allocation_total numeric(15,2);
  v_invalid_allocation_count integer;
BEGIN
  IF auth.uid() IS NULL
     OR v_profile IS NULL
     OR v_customer IS NULL
     OR v_org IS NULL
     OR NOT (
       public.current_customer_can('statement.read')
       OR public.current_customer_can('invoices.read')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer with invoice or statement read permission required for receipt printing';
  END IF;

  SELECT p.organization_id
    INTO v_profile_org
    FROM public.profiles p
    JOIN public.organizations o
      ON o.id=p.organization_id
     AND o.is_active=true
   WHERE p.id=v_profile
     AND p.auth_user_id=auth.uid()
     AND p.is_active=true
     AND p.organization_id=v_org;
  IF v_profile_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer organization context required for receipt printing';
  END IF;

  IF NOT EXISTS (
    SELECT 1
      FROM public.customers c
     WHERE c.id=v_customer
       AND c.organization_id=v_org
       AND c.status='approved'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer is outside the active organization for receipt printing';
  END IF;

  IF p_receipt_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer payment receipt id is required';
  END IF;

  -- Lock before resolving the receipt. Maker/checker cutover uses an exclusive
  -- lock on this row, so this read and an approved source switch serialize.
  SELECT b.source_mode,b.source_status
    INTO v_source_mode,v_source_status
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_org
     AND b.customer_id=v_customer
   FOR SHARE;
  IF NOT FOUND
     OR v_source_mode IS DISTINCT FROM 'APP_ONLY'
     OR v_source_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='APP_ONLY customer receipt print is unavailable for this financial source';
  END IF;

  SELECT r.*
    INTO v_receipt
    FROM public.customer_payment_receipts r
   WHERE r.id=p_receipt_id
     AND r.organization_id=v_org
     AND r.customer_id=v_customer
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='customer payment receipt was not found for this account';
  END IF;

  -- Freeze the existing allocation rows while the printable snapshot is assembled.
  -- Together with the header lock this prevents UPDATE/DELETE from changing the
  -- evidence between reconciliation and DTO construction.
  PERFORM cp.id
    FROM public.customer_payments cp
   WHERE cp.receipt_id=v_receipt.id
   FOR SHARE;

  -- Validate amount/count/currency and construct the exact printable detail in
  -- one statement. READ COMMITTED assigns a fresh snapshot per statement, so
  -- splitting validation and DTO construction across SELECTs can print rows
  -- different from the rows whose sum was checked.
  WITH receipt_allocations AS MATERIALIZED (
    SELECT
      cp.id,
      cp.invoice_id,
      cp.amount,
      cp.organization_id,
      cp.customer_id,
      invoice.id AS matched_invoice_id,
      invoice.currency AS invoice_currency,
      invoice.invoice_number,
      invoice.issued_at
    FROM public.customer_payments cp
    LEFT JOIN public.customer_invoices invoice
      ON invoice.id=cp.invoice_id
     AND invoice.organization_id=cp.organization_id
     AND invoice.customer_id=cp.customer_id
    WHERE cp.receipt_id=v_receipt.id
  )
  SELECT
    pg_catalog.count(*)::integer,
    pg_catalog.count(DISTINCT receipt_allocations.invoice_id)::integer,
    COALESCE(pg_catalog.sum(receipt_allocations.amount),0)::numeric(15,2),
    pg_catalog.count(*) FILTER (
      WHERE receipt_allocations.amount IS NULL
         OR receipt_allocations.amount<=0
         OR receipt_allocations.organization_id IS DISTINCT FROM v_org
         OR receipt_allocations.customer_id IS DISTINCT FROM v_customer
         OR receipt_allocations.invoice_id IS NULL
         OR receipt_allocations.matched_invoice_id IS NULL
         OR receipt_allocations.invoice_currency IS DISTINCT FROM v_receipt.currency
    )::integer,
    COALESCE(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'invoice_number',receipt_allocations.invoice_number,
          'invoice_issued_at',receipt_allocations.issued_at,
          'currency',receipt_allocations.invoice_currency,
          'amount',receipt_allocations.amount::text
        )
        ORDER BY receipt_allocations.issued_at,receipt_allocations.invoice_number,receipt_allocations.id
      ),
      '[]'::jsonb
    )
    INTO
      v_allocation_count,
      v_distinct_invoice_count,
      v_allocation_total,
      v_invalid_allocation_count,
      v_allocations
    FROM receipt_allocations;

  IF v_receipt.receipt_number IS NULL
     OR v_receipt.currency IS NULL
     OR v_receipt.total_amount<=0
     OR v_receipt.allocation_count NOT BETWEEN 2 AND 50
     OR v_allocation_count<>v_receipt.allocation_count
     OR v_distinct_invoice_count<>v_allocation_count
     OR v_invalid_allocation_count<>0
     OR v_allocation_total IS DISTINCT FROM v_receipt.total_amount
     OR pg_catalog.jsonb_array_length(v_allocations)<>v_allocation_count THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='receipt allocations do not reconcile to the saved receipt header; printing was denied';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id',c.id::text,
    'customer_code',c.customer_code,
    'business_name',c.business_name,
    'contact_name',c.contact_name
  )
    INTO v_customer_document
    FROM public.customers c
   WHERE c.id=v_customer
     AND c.organization_id=v_org
     AND c.status='approved';
  IF v_customer_document IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='customer identity is unavailable for receipt printing';
  END IF;

  SELECT NULLIF(pg_catalog.btrim(o.name),'')
    INTO v_organization_name
    FROM public.organizations o
   WHERE o.id=v_org
     AND o.is_active=true;
  IF v_organization_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='active organization identity is unavailable for customer receipt printing';
  END IF;

  -- v_allocations was built and reconciled in the same SQL snapshot above.

  -- The DTO contains only this customer's saved receipt and its invoice allocations.
  RETURN pg_catalog.jsonb_build_object(
    'organization_name',v_organization_name,
    'receipt',pg_catalog.jsonb_build_object(
      'id',v_receipt.id::text,
      'receipt_number',v_receipt.receipt_number::text,
      'currency',v_receipt.currency,
      'total_amount',v_receipt.total_amount::text,
      'allocation_count',v_receipt.allocation_count,
      'payment_method',v_receipt.payment_method,
      'reference',v_receipt.reference,
      'paid_at',v_receipt.paid_at
    ),
    'customer',v_customer_document,
    'allocations',v_allocations
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_my_customer_payment_receipt_print_data(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_my_customer_payment_receipt_print_data(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_my_customer_payment_receipt_print_data(uuid) IS
  'Customer-only APP_ONLY receipt print DTO. Derives the customer and tenant from the session, locks the financial source, validates all allocations and performs no write.';
CREATE OR REPLACE FUNCTION public.get_staff_customer_360(p_customer_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_financial_source_mode text;
  v_financial_source_status text;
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

  -- This SECURITY DEFINER reader bypasses table RLS. Bind it explicitly to the
  -- selected financial source and lock that binding for the complete snapshot.
  SELECT b.source_mode,b.source_status
    INTO v_financial_source_mode,v_financial_source_status
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=v_org
     AND b.customer_id=p_customer_id
   FOR SHARE;

  IF NOT FOUND OR v_financial_source_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='customer financial source is not active; Customer 360 finance snapshot is blocked';
  END IF;

  IF v_financial_source_mode<>'APP_ONLY' THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='APP_ONLY Customer 360 finance snapshot is unavailable for an external customer financial source';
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
CREATE OR REPLACE FUNCTION public.assert_customer_app_only_financial_write(
  p_organization_id uuid,
  p_customer_id uuid
)
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_source_mode text;
  v_source_status text;
BEGIN
  IF p_organization_id IS NULL OR p_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer financial source binding is required for payment writes';
  END IF;

  SELECT b.source_mode,b.source_status
    INTO v_source_mode,v_source_status
    FROM public.customer_financial_source_bindings b
   WHERE b.organization_id=p_organization_id
     AND b.customer_id=p_customer_id
   FOR SHARE;

  IF NOT FOUND OR v_source_mode IS DISTINCT FROM 'APP_ONLY'
     OR v_source_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='customer payment ledger writes require an active APP_ONLY financial source';
  END IF;
END
$function$;
REVOKE ALL ON FUNCTION public.assert_customer_app_only_financial_write(uuid,uuid)
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.enforce_customer_app_only_payment_source()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid;
  v_customer_id uuid;
BEGIN
  IF TG_OP='DELETE' THEN
    v_organization_id:=OLD.organization_id;
    v_customer_id:=OLD.customer_id;
  ELSE
    v_organization_id:=NEW.organization_id;
    v_customer_id:=NEW.customer_id;
  END IF;

  PERFORM public.assert_customer_app_only_financial_write(v_organization_id,v_customer_id);

  IF TG_OP='DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.enforce_customer_app_only_payment_source()
  FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS customer_payments_app_only_financial_source_guard
  ON public.customer_payments;
CREATE TRIGGER customer_payments_app_only_financial_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.customer_payments
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_payment_source();
DROP TRIGGER IF EXISTS customer_payment_receipts_app_only_financial_source_guard
  ON public.customer_payment_receipts;
CREATE TRIGGER customer_payment_receipts_app_only_financial_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.customer_payment_receipts
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_payment_source();
ALTER FUNCTION public.record_customer_payment(uuid,numeric,text,uuid,text,text)
  RENAME TO record_customer_payment_app_only_internal;
REVOKE ALL ON FUNCTION public.record_customer_payment_app_only_internal(uuid,numeric,text,uuid,text,text)
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.record_customer_payment(
  p_invoice_id uuid,
  p_amount numeric,
  p_payment_method text,
  p_idempotency_key uuid,
  p_reference text DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_org uuid;
  v_customer uuid;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT public.can_manage_finance() THEN
    RETURN public.record_customer_payment_app_only_internal(
      p_invoice_id,p_amount,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RETURN public.record_customer_payment_app_only_internal(
      p_invoice_id,p_amount,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;

  SELECT i.customer_id INTO v_customer
    FROM public.customer_invoices i
   WHERE i.id=p_invoice_id AND i.organization_id=v_org;
  IF NOT FOUND THEN
    RETURN public.record_customer_payment_app_only_internal(
      p_invoice_id,p_amount,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;

  PERFORM public.assert_customer_app_only_financial_write(v_org,v_customer);
  RETURN public.record_customer_payment_app_only_internal(
    p_invoice_id,p_amount,p_payment_method,p_idempotency_key,p_reference,p_notes
  );
END
$function$;
REVOKE ALL ON FUNCTION public.record_customer_payment(uuid,numeric,text,uuid,text,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_customer_payment(uuid,numeric,text,uuid,text,text)
  TO authenticated;
COMMENT ON FUNCTION public.record_customer_payment(uuid,numeric,text,uuid,text,text) IS
  'APP_ONLY-only wrapper for the existing idempotent payment writer; locks the server-selected source before new writes or replay.';
ALTER FUNCTION public.record_customer_payment_allocation(jsonb,text,uuid,text,text)
  RENAME TO record_customer_payment_allocation_app_only_internal;
REVOKE ALL ON FUNCTION public.record_customer_payment_allocation_app_only_internal(jsonb,text,uuid,text,text)
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.record_customer_payment_allocation(
  p_allocations jsonb,
  p_payment_method text,
  p_idempotency_key uuid,
  p_reference text DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_org uuid;
  v_invoice_id uuid;
  v_customer uuid;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT public.can_manage_finance() THEN
    RETURN public.record_customer_payment_allocation_app_only_internal(
      p_allocations,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL THEN
    RETURN public.record_customer_payment_allocation_app_only_internal(
      p_allocations,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;

  -- Split shape and cardinality validation so jsonb_array_length is never called
  -- on a non-array value; delegate malformed input to the canonical writer.
  IF p_allocations IS NULL OR pg_catalog.jsonb_typeof(p_allocations) IS DISTINCT FROM 'array' THEN
    RETURN public.record_customer_payment_allocation_app_only_internal(
      p_allocations,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;
  IF pg_catalog.jsonb_array_length(p_allocations) NOT BETWEEN 2 AND 50 THEN
    RETURN public.record_customer_payment_allocation_app_only_internal(
      p_allocations,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;

  BEGIN
    v_invoice_id:=nullif(p_allocations->0->>'invoice_id','')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RETURN public.record_customer_payment_allocation_app_only_internal(
      p_allocations,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END;
  IF v_invoice_id IS NULL THEN
    RETURN public.record_customer_payment_allocation_app_only_internal(
      p_allocations,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;

  SELECT i.customer_id INTO v_customer
    FROM public.customer_invoices i
   WHERE i.id=v_invoice_id AND i.organization_id=v_org;
  IF NOT FOUND THEN
    RETURN public.record_customer_payment_allocation_app_only_internal(
      p_allocations,p_payment_method,p_idempotency_key,p_reference,p_notes
    );
  END IF;

  PERFORM public.assert_customer_app_only_financial_write(v_org,v_customer);
  RETURN public.record_customer_payment_allocation_app_only_internal(
    p_allocations,p_payment_method,p_idempotency_key,p_reference,p_notes
  );
END
$function$;
REVOKE ALL ON FUNCTION public.record_customer_payment_allocation(jsonb,text,uuid,text,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_customer_payment_allocation(jsonb,text,uuid,text,text)
  TO authenticated;
COMMENT ON FUNCTION public.record_customer_payment_allocation(jsonb,text,uuid,text,text) IS
  'APP_ONLY-only wrapper for the existing atomic receipt writer; locks the source before new writes or idempotent replay.';
NOTIFY pgrst,'reload schema';
CREATE OR REPLACE FUNCTION public.enforce_customer_app_only_financial_document_source()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid;
  v_customer_id uuid;
  v_parent_id uuid;
BEGIN
  IF TG_OP<>'INSERT' THEN
    IF TG_TABLE_NAME IN ('customer_invoices','customer_return_credit_memos') THEN
      PERFORM public.assert_customer_app_only_financial_write(OLD.organization_id,OLD.customer_id);
    ELSIF TG_TABLE_NAME='customer_invoice_items' THEN
      SELECT i.customer_id INTO v_customer_id
        FROM public.customer_invoices i
       WHERE i.organization_id=OLD.organization_id AND i.id=OLD.invoice_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='23503',MESSAGE='invoice source row is required for APP_ONLY invoice-line mutation';
      END IF;
      PERFORM public.assert_customer_app_only_financial_write(OLD.organization_id,v_customer_id);
    ELSE
      SELECT m.customer_id INTO v_customer_id
        FROM public.customer_return_credit_memos m
       WHERE m.organization_id=OLD.organization_id AND m.id=OLD.credit_memo_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='23503',MESSAGE='credit memo source row is required for APP_ONLY credit-line mutation';
      END IF;
      PERFORM public.assert_customer_app_only_financial_write(OLD.organization_id,v_customer_id);
    END IF;
  END IF;

  IF TG_OP<>'DELETE' THEN
    IF TG_TABLE_NAME IN ('customer_invoices','customer_return_credit_memos') THEN
      PERFORM public.assert_customer_app_only_financial_write(NEW.organization_id,NEW.customer_id);
    ELSIF TG_TABLE_NAME='customer_invoice_items' THEN
      SELECT i.customer_id INTO v_customer_id
        FROM public.customer_invoices i
       WHERE i.organization_id=NEW.organization_id AND i.id=NEW.invoice_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='23503',MESSAGE='invoice source row is required for APP_ONLY invoice-line mutation';
      END IF;
      PERFORM public.assert_customer_app_only_financial_write(NEW.organization_id,v_customer_id);
    ELSE
      SELECT m.customer_id INTO v_customer_id
        FROM public.customer_return_credit_memos m
       WHERE m.organization_id=NEW.organization_id AND m.id=NEW.credit_memo_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='23503',MESSAGE='credit memo source row is required for APP_ONLY credit-line mutation';
      END IF;
      PERFORM public.assert_customer_app_only_financial_write(NEW.organization_id,v_customer_id);
    END IF;
  END IF;

  IF TG_OP='DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.enforce_customer_app_only_financial_document_source()
  FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS customer_invoices_app_only_financial_source_guard
  ON public.customer_invoices;
CREATE TRIGGER customer_invoices_app_only_financial_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.customer_invoices
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_financial_document_source();
DROP TRIGGER IF EXISTS customer_invoice_items_app_only_financial_source_guard
  ON public.customer_invoice_items;
CREATE TRIGGER customer_invoice_items_app_only_financial_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.customer_invoice_items
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_financial_document_source();
DROP TRIGGER IF EXISTS customer_return_credit_memos_app_only_financial_source_guard
  ON public.customer_return_credit_memos;
CREATE TRIGGER customer_return_credit_memos_app_only_financial_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.customer_return_credit_memos
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_financial_document_source();
DROP TRIGGER IF EXISTS customer_return_credit_memo_items_app_only_financial_source_guard
  ON public.customer_return_credit_memo_items;
CREATE TRIGGER customer_return_credit_memo_items_app_only_financial_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.customer_return_credit_memo_items
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_financial_document_source();
DROP TRIGGER IF EXISTS accounting_return_credit_memo_postings_app_only_financial_source_guard
  ON public.accounting_return_credit_memo_postings;
CREATE TRIGGER accounting_return_credit_memo_postings_app_only_financial_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.accounting_return_credit_memo_postings
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_financial_document_source();
DROP TRIGGER IF EXISTS accounting_return_credit_memo_reversals_app_only_financial_source_guard
  ON public.accounting_return_credit_memo_reversals;
CREATE TRIGGER accounting_return_credit_memo_reversals_app_only_financial_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.accounting_return_credit_memo_reversals
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_financial_document_source();
CREATE OR REPLACE FUNCTION public.assert_customer_app_only_customer_journal_source(
  p_organization_id uuid,
  p_source_type text,
  p_source_reference text
)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_customer_id uuid;
BEGIN
  IF p_source_type='customer_return_credit_memo' THEN
    SELECT m.customer_id INTO v_customer_id
      FROM public.customer_return_credit_memos m
     WHERE m.organization_id=p_organization_id
       AND m.id::text=p_source_reference
     FOR SHARE;
  ELSIF p_source_type='adjustment'
        AND p_source_reference LIKE 'customer-return-credit-memo-reversal:%' THEN
    SELECT m.customer_id INTO v_customer_id
      FROM public.customer_return_credit_memos m
     WHERE m.organization_id=p_organization_id
       AND 'customer-return-credit-memo-reversal:'||m.id::text=p_source_reference
     FOR SHARE;
  ELSIF p_source_type='invoice' THEN
    SELECT i.customer_id INTO v_customer_id
      FROM public.customer_invoices i
     WHERE i.organization_id=p_organization_id
       AND i.id::text=p_source_reference
     FOR SHARE;
  ELSIF p_source_type='payment' THEN
    SELECT i.customer_id INTO v_customer_id
      FROM public.customer_payments p
      JOIN public.customer_invoices i
        ON i.organization_id=p.organization_id AND i.id=p.invoice_id
     WHERE p.organization_id=p_organization_id
       AND p.id::text=p_source_reference
     FOR SHARE OF p,i;
  ELSIF p_source_type='customer_invoice' THEN
    SELECT i.customer_id INTO v_customer_id
      FROM public.customer_invoices i
     WHERE i.organization_id=p_organization_id
       AND i.id::text=p_source_reference
     FOR SHARE;
  ELSIF p_source_type='customer_payment' THEN
    SELECT i.customer_id INTO v_customer_id
      FROM public.customer_payments p
      JOIN public.customer_invoices i
        ON i.organization_id=p.organization_id AND i.id=p.invoice_id
     WHERE p.organization_id=p_organization_id
       AND p.id::text=p_source_reference
     FOR SHARE OF p,i;
  ELSE
    RETURN false;
  END IF;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='23503',
      MESSAGE='source-linked customer journal document is missing from the active organization';
  END IF;

  PERFORM public.assert_customer_app_only_financial_write(p_organization_id,v_customer_id);
  RETURN true;
END
$function$;
REVOKE ALL ON FUNCTION public.assert_customer_app_only_customer_journal_source(uuid,text,text)
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.enforce_customer_app_only_customer_journal_entry_source()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_old_linked boolean:=false;
BEGIN
  IF TG_OP<>'INSERT' THEN
    v_old_linked:=public.assert_customer_app_only_customer_journal_source(
      OLD.organization_id,OLD.source_type,OLD.source_reference
    );
  END IF;

  IF TG_OP<>'DELETE' THEN
    PERFORM public.assert_customer_app_only_customer_journal_source(
      NEW.organization_id,NEW.source_type,NEW.source_reference
    );
  END IF;

  IF TG_OP='UPDATE' AND v_old_linked
     AND (NEW.organization_id IS DISTINCT FROM OLD.organization_id
       OR NEW.source_type IS DISTINCT FROM OLD.source_type
       OR NEW.source_reference IS DISTINCT FROM OLD.source_reference) THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='source identity of a customer financial journal entry is immutable';
  END IF;

  IF TG_OP='DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.enforce_customer_app_only_customer_journal_entry_source()
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.enforce_customer_app_only_customer_journal_line_source()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_old_source_type text;
  v_old_source_reference text;
  v_new_source_type text;
  v_new_source_reference text;
  v_old_linked boolean:=false;
BEGIN
  IF TG_OP<>'INSERT' THEN
    SELECT e.source_type,e.source_reference
      INTO v_old_source_type,v_old_source_reference
      FROM public.accounting_journal_entries e
     WHERE e.organization_id=OLD.organization_id AND e.id=OLD.journal_entry_id
     FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='23503',
        MESSAGE='journal entry parent is required for source-bound journal line mutation';
    END IF;
    v_old_linked:=public.assert_customer_app_only_customer_journal_source(
      OLD.organization_id,v_old_source_type,v_old_source_reference
    );
  END IF;

  IF TG_OP<>'DELETE' THEN
    SELECT e.source_type,e.source_reference
      INTO v_new_source_type,v_new_source_reference
      FROM public.accounting_journal_entries e
     WHERE e.organization_id=NEW.organization_id AND e.id=NEW.journal_entry_id
     FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='23503',
        MESSAGE='journal entry parent is required for source-bound journal line mutation';
    END IF;
    PERFORM public.assert_customer_app_only_customer_journal_source(
      NEW.organization_id,v_new_source_type,v_new_source_reference
    );
  END IF;

  IF TG_OP='UPDATE' AND v_old_linked
     AND (NEW.organization_id IS DISTINCT FROM OLD.organization_id
       OR NEW.journal_entry_id IS DISTINCT FROM OLD.journal_entry_id) THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='source identity of a customer financial journal line is immutable';
  END IF;

  IF TG_OP='DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.enforce_customer_app_only_customer_journal_line_source()
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.enforce_customer_app_only_customer_source_posting()
RETURNS trigger
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF TG_OP='INSERT' THEN
    PERFORM public.assert_customer_app_only_customer_journal_source(
      NEW.organization_id,NEW.source_type,NEW.source_id::text
    );
    RETURN NEW;
  END IF;

  PERFORM public.assert_customer_app_only_customer_journal_source(
    OLD.organization_id,OLD.source_type,OLD.source_id::text
  );
  RAISE EXCEPTION USING ERRCODE='55000',
    MESSAGE='customer accounting source-posting evidence is append-only';
END
$function$;
REVOKE ALL ON FUNCTION public.enforce_customer_app_only_customer_source_posting()
  FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS accounting_customer_source_postings_app_only_customer_source_guard
  ON public.accounting_customer_source_postings;
CREATE TRIGGER accounting_customer_source_postings_app_only_customer_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.accounting_customer_source_postings
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_customer_source_posting();
DROP TRIGGER IF EXISTS accounting_journal_entries_app_only_credit_memo_source_guard
  ON public.accounting_journal_entries;
DROP TRIGGER IF EXISTS accounting_journal_lines_app_only_credit_memo_source_guard
  ON public.accounting_journal_lines;
DROP TRIGGER IF EXISTS accounting_journal_entries_app_only_customer_source_guard
  ON public.accounting_journal_entries;
CREATE TRIGGER accounting_journal_entries_app_only_customer_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.accounting_journal_entries
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_customer_journal_entry_source();
DROP TRIGGER IF EXISTS accounting_journal_lines_app_only_customer_source_guard
  ON public.accounting_journal_lines;
CREATE TRIGGER accounting_journal_lines_app_only_customer_source_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.accounting_journal_lines
  FOR EACH ROW EXECUTE FUNCTION public.enforce_customer_app_only_customer_journal_line_source();
CREATE OR REPLACE FUNCTION public.staff_customer_app_only_customer_journal_read_allowed(
  p_organization_id uuid,
  p_source_type text,
  p_source_reference text
)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_customer_id uuid;
BEGIN
  IF auth.uid() IS NULL
     OR p_organization_id IS NULL
     OR p_organization_id IS DISTINCT FROM public.current_organization_id()
     OR NOT public.is_staff() THEN
    RETURN false;
  END IF;

  IF p_source_type='customer_return_credit_memo' THEN
    SELECT m.customer_id INTO v_customer_id
      FROM public.customer_return_credit_memos m
     WHERE m.organization_id=p_organization_id
       AND m.id::text=p_source_reference
     FOR SHARE;
  ELSIF p_source_type='adjustment'
        AND p_source_reference LIKE 'customer-return-credit-memo-reversal:%' THEN
    SELECT m.customer_id INTO v_customer_id
      FROM public.customer_return_credit_memos m
     WHERE m.organization_id=p_organization_id
       AND 'customer-return-credit-memo-reversal:'||m.id::text=p_source_reference
     FOR SHARE;
  ELSIF p_source_type IN ('invoice','customer_invoice') THEN
    SELECT i.customer_id INTO v_customer_id
      FROM public.customer_invoices i
     WHERE i.organization_id=p_organization_id
       AND i.id::text=p_source_reference
     FOR SHARE;
  ELSIF p_source_type IN ('payment','customer_payment') THEN
    SELECT i.customer_id INTO v_customer_id
      FROM public.customer_payments p
      JOIN public.customer_invoices i
        ON i.organization_id=p.organization_id AND i.id=p.invoice_id
     WHERE p.organization_id=p_organization_id
       AND p.id::text=p_source_reference
     FOR SHARE OF p,i;
  ELSE
    -- Manual journals and unrelated accounting sources retain their existing
    -- permissive tenant/role policy; this helper narrows customer-owned sources.
    RETURN true;
  END IF;

  IF v_customer_id IS NULL THEN
    RETURN false;
  END IF;
  RETURN public.staff_customer_app_only_financial_rows_read_allowed(
    v_customer_id,p_organization_id
  );
END
$function$;
REVOKE ALL ON FUNCTION public.staff_customer_app_only_customer_journal_read_allowed(uuid,text,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.staff_customer_app_only_customer_journal_read_allowed(uuid,text,text)
  TO authenticated;
CREATE OR REPLACE FUNCTION public.staff_customer_app_only_journal_line_read_allowed(
  p_organization_id uuid,
  p_journal_entry_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_source_type text;
  v_source_reference text;
BEGIN
  SELECT e.source_type,e.source_reference
    INTO v_source_type,v_source_reference
    FROM public.accounting_journal_entries e
   WHERE e.organization_id=p_organization_id
     AND e.id=p_journal_entry_id
   FOR SHARE;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  RETURN public.staff_customer_app_only_customer_journal_read_allowed(
    p_organization_id,v_source_type,v_source_reference
  );
END
$function$;
REVOKE ALL ON FUNCTION public.staff_customer_app_only_journal_line_read_allowed(uuid,uuid)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.staff_customer_app_only_journal_line_read_allowed(uuid,uuid)
  TO authenticated;
DROP POLICY IF EXISTS accounting_journal_entries_customer_source_read_guard
  ON public.accounting_journal_entries;
CREATE POLICY accounting_journal_entries_customer_source_read_guard
  ON public.accounting_journal_entries
  AS RESTRICTIVE
  FOR SELECT TO authenticated
  USING (
    public.staff_customer_app_only_customer_journal_read_allowed(
      organization_id,source_type,source_reference
    )
  );
DROP POLICY IF EXISTS accounting_journal_lines_customer_source_read_guard
  ON public.accounting_journal_lines;
CREATE POLICY accounting_journal_lines_customer_source_read_guard
  ON public.accounting_journal_lines
  AS RESTRICTIVE
  FOR SELECT TO authenticated
  USING (
    public.staff_customer_app_only_journal_line_read_allowed(
      organization_id,journal_entry_id
    )
  );
DROP POLICY IF EXISTS accounting_customer_source_postings_customer_source_read_guard
  ON public.accounting_customer_source_postings;
CREATE POLICY accounting_customer_source_postings_customer_source_read_guard
  ON public.accounting_customer_source_postings
  AS RESTRICTIVE
  FOR SELECT TO authenticated
  USING (
    public.staff_customer_app_only_customer_journal_read_allowed(
      organization_id,source_type,source_id::text
    )
  );
DROP POLICY IF EXISTS customer_return_credit_memos_customer_source_read_guard
  ON public.customer_return_credit_memos;
CREATE POLICY customer_return_credit_memos_customer_source_read_guard
  ON public.customer_return_credit_memos
  AS RESTRICTIVE
  FOR SELECT TO authenticated
  USING (
    public.staff_customer_app_only_financial_rows_read_allowed(
      customer_id,organization_id
    )
  );
DROP POLICY IF EXISTS customer_return_credit_memo_items_customer_source_read_guard
  ON public.customer_return_credit_memo_items;
CREATE POLICY customer_return_credit_memo_items_customer_source_read_guard
  ON public.customer_return_credit_memo_items
  AS RESTRICTIVE
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
        FROM public.customer_return_credit_memos m
       WHERE m.organization_id=customer_return_credit_memo_items.organization_id
         AND m.id=customer_return_credit_memo_items.credit_memo_id
         AND public.staff_customer_app_only_financial_rows_read_allowed(
           m.customer_id,m.organization_id
         )
    )
  );
DROP POLICY IF EXISTS accounting_return_credit_memo_postings_customer_source_read_guard
  ON public.accounting_return_credit_memo_postings;
CREATE POLICY accounting_return_credit_memo_postings_customer_source_read_guard
  ON public.accounting_return_credit_memo_postings
  AS RESTRICTIVE
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
        FROM public.customer_return_credit_memos m
       WHERE m.organization_id=accounting_return_credit_memo_postings.organization_id
         AND m.id=accounting_return_credit_memo_postings.credit_memo_id
         AND public.staff_customer_app_only_financial_rows_read_allowed(
           m.customer_id,m.organization_id
         )
    )
  );
DROP POLICY IF EXISTS accounting_return_credit_memo_reversals_customer_source_read_guard
  ON public.accounting_return_credit_memo_reversals;
CREATE POLICY accounting_return_credit_memo_reversals_customer_source_read_guard
  ON public.accounting_return_credit_memo_reversals
  AS RESTRICTIVE
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
        FROM public.customer_return_credit_memos m
       WHERE m.organization_id=accounting_return_credit_memo_reversals.organization_id
         AND m.id=accounting_return_credit_memo_reversals.credit_memo_id
         AND public.staff_customer_app_only_financial_rows_read_allowed(
           m.customer_id,m.organization_id
         )
    )
  );

-- SOURCE: 20261128010000_erp_sync_durable_checkpoint_staging.sql
CREATE TABLE public.erp_sync_checkpoints (
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  scope_key text NOT NULL CHECK (scope_key ~ '^[0-9a-f]{64}$'),
  provider text NOT NULL CHECK (provider IN ('onyx_pro','al_mutakamel')),
  company_external_id text NOT NULL CHECK (length(btrim(company_external_id)) BETWEEN 1 AND 256),
  branch_external_id text NOT NULL CHECK (length(btrim(branch_external_id)) BETWEEN 1 AND 256),
  warehouse_external_id text,
  currency_code text,
  object_type text NOT NULL CHECK (object_type IN ('products','customers','warehouses','stock_balances','product_units','product_prices','customer_financial_documents','customer_payment_receipts','customer_statement_entries')),
  version bigint NOT NULL DEFAULT 0 CHECK (version >= 0),
  cursor_ciphertext text,
  pending_watermark timestamptz,
  completed_watermark timestamptz,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (organization_id,scope_key),
  CHECK (warehouse_external_id IS NULL OR length(btrim(warehouse_external_id)) BETWEEN 1 AND 256),
  CHECK (currency_code IS NULL OR currency_code ~ '^[A-Z]{3}$')
);
GRANT ALL ON TABLE public."erp_sync_checkpoints" TO service_role;
CREATE TABLE public.erp_sync_staged_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  scope_key text NOT NULL,
  provider text NOT NULL CHECK (provider IN ('onyx_pro','al_mutakamel')),
  object_type text NOT NULL CHECK (object_type IN ('products','customers','warehouses','stock_balances','product_units','product_prices','customer_financial_documents','customer_payment_receipts','customer_statement_entries')),
  external_id text NOT NULL CHECK (length(btrim(external_id)) BETWEEN 1 AND 256),
  idempotency_key text NOT NULL CHECK (idempotency_key ~ '^[0-9a-f]{64}$'),
  source_updated_at timestamptz NOT NULL,
  fields jsonb NOT NULL CHECK (jsonb_typeof(fields)='object'),
  first_seen_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  last_seen_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  UNIQUE (organization_id,scope_key,external_id),
  FOREIGN KEY (organization_id,scope_key)
    REFERENCES public.erp_sync_checkpoints(organization_id,scope_key) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."erp_sync_staged_records" TO service_role;
CREATE INDEX erp_sync_staged_records_scope_updated_idx
  ON public.erp_sync_staged_records(organization_id,scope_key,source_updated_at DESC);
CREATE TABLE public.erp_sync_page_receipts (
  organization_id uuid NOT NULL,
  scope_key text NOT NULL,
  page_fingerprint text NOT NULL CHECK (page_fingerprint ~ '^[0-9a-f]{64}$'),
  response_sha256 text NOT NULL CHECK (response_sha256 ~ '^[0-9a-f]{64}$'),
  next_cursor_present boolean NOT NULL,
  http_status integer NOT NULL CHECK (http_status BETWEEN 200 AND 299),
  external_request_id text,
  pending_watermark timestamptz,
  completed_watermark timestamptz,
  records_received integer NOT NULL CHECK (records_received BETWEEN 0 AND 1000),
  created_count integer NOT NULL CHECK (created_count >= 0),
  updated_count integer NOT NULL CHECK (updated_count >= 0),
  unchanged_count integer NOT NULL CHECK (unchanged_count >= 0),
  rejected_count integer NOT NULL CHECK (rejected_count >= 0),
  conflicted_count integer NOT NULL CHECK (conflicted_count >= 0),
  completed boolean NOT NULL,
  committed_version bigint NOT NULL CHECK (committed_version > 0),
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (organization_id,scope_key,page_fingerprint),
  FOREIGN KEY (organization_id,scope_key)
    REFERENCES public.erp_sync_checkpoints(organization_id,scope_key) ON DELETE RESTRICT,
  CHECK (external_request_id IS NULL OR (
    length(external_request_id) BETWEEN 1 AND 128
    AND external_request_id !~ '[[:cntrl:]]'
  ))
);
GRANT ALL ON TABLE public."erp_sync_page_receipts" TO service_role;
CREATE INDEX erp_sync_page_receipts_recent_idx
  ON public.erp_sync_page_receipts(organization_id,scope_key,recorded_at DESC,committed_version DESC);
CREATE TABLE public.erp_sync_page_record_outcomes (
  organization_id uuid NOT NULL,
  scope_key text NOT NULL,
  page_fingerprint text NOT NULL,
  external_id text NOT NULL CHECK (length(btrim(external_id)) BETWEEN 1 AND 256),
  source_updated_at timestamptz NOT NULL,
  fields jsonb NOT NULL CHECK (jsonb_typeof(fields)='object'),
  disposition text NOT NULL CHECK (disposition IN ('created','updated','unchanged','rejected','conflicted')),
  disposition_reason text CHECK (disposition_reason IN ('source_timestamp_older','same_timestamp_payload_mismatch')),
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (organization_id,scope_key,page_fingerprint,external_id),
  FOREIGN KEY (organization_id,scope_key,page_fingerprint)
    REFERENCES public.erp_sync_page_receipts(organization_id,scope_key,page_fingerprint) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."erp_sync_page_record_outcomes" TO service_role;
CREATE INDEX erp_sync_page_record_outcomes_latest_idx
  ON public.erp_sync_page_record_outcomes(organization_id,scope_key,external_id,recorded_at DESC);
ALTER TABLE public.erp_sync_checkpoints ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.erp_sync_checkpoints FORCE ROW LEVEL SECURITY;
ALTER TABLE public.erp_sync_staged_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.erp_sync_staged_records FORCE ROW LEVEL SECURITY;
ALTER TABLE public.erp_sync_page_receipts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.erp_sync_page_receipts FORCE ROW LEVEL SECURITY;
ALTER TABLE public.erp_sync_page_record_outcomes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.erp_sync_page_record_outcomes FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.erp_sync_checkpoints FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.erp_sync_staged_records FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.erp_sync_page_receipts FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.erp_sync_page_record_outcomes FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.erp_sync_checkpoints FROM service_role;
REVOKE ALL ON TABLE public.erp_sync_staged_records FROM service_role;
REVOKE ALL ON TABLE public.erp_sync_page_receipts FROM service_role;
REVOKE ALL ON TABLE public.erp_sync_page_record_outcomes FROM service_role;
COMMENT ON TABLE public.erp_sync_checkpoints IS
  'Server-only ERP cursor and watermark state. Cursor values are authenticated-encrypted by the server adapter before storage.';
COMMENT ON TABLE public.erp_sync_staged_records IS
  'Tenant-scoped, read-only ERP projection staging. Never posts or mutates operational stock, sales or financial ledgers.';
COMMENT ON TABLE public.erp_sync_page_receipts IS
  'Append-only page receipt/audit ledger for ERP sync replay, evidence and checkpoint commits.';
COMMENT ON TABLE public.erp_sync_page_record_outcomes IS
  'Append-only per-record ERP staging dispositions tied to a committed page receipt; contains no operational ledger posting.';
CREATE OR REPLACE FUNCTION public.load_erp_sync_checkpoint(
  p_organization_id uuid,
  p_scope_key text,
  p_provider text,
  p_company_external_id text,
  p_branch_external_id text,
  p_warehouse_external_id text,
  p_currency_code text,
  p_object_type text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_checkpoint public.erp_sync_checkpoints%ROWTYPE;
BEGIN
  IF p_organization_id IS NULL OR p_scope_key IS NULL OR p_scope_key !~ '^[0-9a-f]{64}$'
     OR p_provider IS NULL OR p_provider NOT IN ('onyx_pro','al_mutakamel')
     OR p_company_external_id IS NULL OR length(btrim(p_company_external_id)) NOT BETWEEN 1 AND 256
     OR p_branch_external_id IS NULL OR length(btrim(p_branch_external_id)) NOT BETWEEN 1 AND 256
     OR (p_warehouse_external_id IS NOT NULL AND length(btrim(p_warehouse_external_id)) NOT BETWEEN 1 AND 256)
     OR (p_currency_code IS NOT NULL AND p_currency_code !~ '^[A-Z]{3}$')
     OR (p_object_type IN ('customer_financial_documents','customer_payment_receipts','customer_statement_entries') AND p_currency_code IS NULL)
     OR p_object_type IS NULL OR p_object_type NOT IN ('products','customers','warehouses','stock_balances','product_units','product_prices','customer_financial_documents','customer_payment_receipts','customer_statement_entries')
  THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid ERP checkpoint scope is required';
  END IF;

  INSERT INTO public.erp_sync_checkpoints(
    organization_id,scope_key,provider,company_external_id,branch_external_id,
    warehouse_external_id,currency_code,object_type
  ) VALUES (
    p_organization_id,p_scope_key,p_provider,btrim(p_company_external_id),btrim(p_branch_external_id),
    nullif(btrim(coalesce(p_warehouse_external_id,'')),''),p_currency_code,p_object_type
  ) ON CONFLICT (organization_id,scope_key) DO NOTHING;

  SELECT c.* INTO v_checkpoint
    FROM public.erp_sync_checkpoints c
   WHERE c.organization_id=p_organization_id AND c.scope_key=p_scope_key
   FOR UPDATE;

  IF v_checkpoint.provider IS DISTINCT FROM p_provider
     OR v_checkpoint.company_external_id IS DISTINCT FROM btrim(p_company_external_id)
     OR v_checkpoint.branch_external_id IS DISTINCT FROM btrim(p_branch_external_id)
     OR v_checkpoint.warehouse_external_id IS DISTINCT FROM nullif(btrim(coalesce(p_warehouse_external_id,'')),'')
     OR v_checkpoint.currency_code IS DISTINCT FROM p_currency_code
     OR v_checkpoint.object_type IS DISTINCT FROM p_object_type
  THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='ERP checkpoint scope hash is already bound to different scope metadata';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'version',v_checkpoint.version,
    'cursor_ciphertext',v_checkpoint.cursor_ciphertext,
    'pending_watermark',v_checkpoint.pending_watermark,
    'completed_watermark',v_checkpoint.completed_watermark
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.reset_erp_sync_expired_cursor(
  p_organization_id uuid,
  p_scope_key text,
  p_expected_version bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_checkpoint public.erp_sync_checkpoints%ROWTYPE;
BEGIN
  IF p_organization_id IS NULL OR p_scope_key IS NULL OR p_scope_key !~ '^[0-9a-f]{64}$'
     OR p_expected_version IS NULL OR p_expected_version<0
  THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid ERP checkpoint reset identity is required';
  END IF;

  SELECT c.* INTO v_checkpoint
    FROM public.erp_sync_checkpoints c
   WHERE c.organization_id=p_organization_id AND c.scope_key=p_scope_key
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='ERP checkpoint was not found';
  END IF;
  IF v_checkpoint.version<>p_expected_version THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='ERP checkpoint version changed; reload before resetting';
  END IF;

  UPDATE public.erp_sync_checkpoints
     SET version=version+1,cursor_ciphertext=NULL,pending_watermark=NULL,
         updated_at=statement_timestamp()
   WHERE organization_id=p_organization_id AND scope_key=p_scope_key
   RETURNING * INTO v_checkpoint;

  RETURN pg_catalog.jsonb_build_object(
    'version',v_checkpoint.version,
    'cursor_ciphertext',v_checkpoint.cursor_ciphertext,
    'pending_watermark',v_checkpoint.pending_watermark,
    'completed_watermark',v_checkpoint.completed_watermark
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.list_erp_sync_staged_records(
 p_organization_id uuid,p_scope_key text,p_provider text,p_company_external_id text,
 p_branch_external_id text,p_warehouse_external_id text,p_currency_code text,p_object_type text,
 p_limit integer DEFAULT 20,p_offset integer DEFAULT 0
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_checkpoint public.erp_sync_checkpoints%ROWTYPE;
 v_total bigint;
 v_records jsonb;
BEGIN
 IF coalesce(auth.role(),'')<>'service_role' THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='service-role ERP staged preview required';
 END IF;
 IF p_organization_id IS NULL OR p_scope_key IS NULL OR p_scope_key !~ '^[0-9a-f]{64}$'
    OR p_provider IS NULL OR p_provider NOT IN ('onyx_pro','al_mutakamel')
    OR p_company_external_id IS NULL OR length(btrim(p_company_external_id)) NOT BETWEEN 1 AND 256
    OR p_branch_external_id IS NULL OR length(btrim(p_branch_external_id)) NOT BETWEEN 1 AND 256
    OR (p_warehouse_external_id IS NOT NULL AND length(btrim(p_warehouse_external_id)) NOT BETWEEN 1 AND 256)
    OR (p_currency_code IS NOT NULL AND p_currency_code !~ '^[A-Z]{3}$')
    OR p_object_type IS NULL OR p_object_type NOT IN (
      'products','customers','warehouses','stock_balances','product_units','product_prices',
      'customer_financial_documents','customer_payment_receipts','customer_statement_entries')
    OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50
    OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 5000
 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid bounded ERP staged preview scope is required';
 END IF;
 SELECT checkpoint.* INTO v_checkpoint FROM public.erp_sync_checkpoints checkpoint
  WHERE checkpoint.organization_id=p_organization_id AND checkpoint.scope_key=p_scope_key FOR SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='ERP staged preview scope has no checkpoint'; END IF;
 IF v_checkpoint.provider IS DISTINCT FROM p_provider
    OR v_checkpoint.company_external_id IS DISTINCT FROM btrim(p_company_external_id)
    OR v_checkpoint.branch_external_id IS DISTINCT FROM btrim(p_branch_external_id)
    OR v_checkpoint.warehouse_external_id IS DISTINCT FROM nullif(btrim(coalesce(p_warehouse_external_id,'')),'')
    OR v_checkpoint.currency_code IS DISTINCT FROM p_currency_code
    OR v_checkpoint.object_type IS DISTINCT FROM p_object_type
 THEN RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='ERP staged preview scope hash is already bound to different scope metadata'; END IF;
 WITH latest_outcomes AS MATERIALIZED (
   SELECT DISTINCT ON (outcome.external_id)
          outcome.external_id,outcome.source_updated_at,outcome.fields,outcome.disposition,outcome.disposition_reason
     FROM public.erp_sync_page_record_outcomes outcome
     JOIN public.erp_sync_page_receipts receipt
       ON receipt.organization_id=outcome.organization_id
      AND receipt.scope_key=outcome.scope_key
      AND receipt.page_fingerprint=outcome.page_fingerprint
    WHERE outcome.organization_id=p_organization_id AND outcome.scope_key=p_scope_key
    ORDER BY outcome.external_id,receipt.committed_version DESC,
             receipt.recorded_at DESC,outcome.recorded_at DESC,
             outcome.page_fingerprint DESC
 ),
 preview_rows AS MATERIALIZED (
   SELECT staged.external_id,
          coalesce(latest.source_updated_at,staged.source_updated_at) AS source_updated_at,
          coalesce(latest.fields,staged.fields) AS fields,
          latest.disposition,
          latest.disposition_reason
     FROM public.erp_sync_staged_records staged
     LEFT JOIN latest_outcomes latest ON latest.external_id=staged.external_id
    WHERE staged.organization_id=p_organization_id AND staged.scope_key=p_scope_key
   UNION ALL
   SELECT latest.external_id,latest.source_updated_at,latest.fields,latest.disposition,latest.disposition_reason
     FROM latest_outcomes latest
    WHERE latest.disposition IN ('rejected','conflicted')
      AND NOT EXISTS (
        SELECT 1 FROM public.erp_sync_staged_records staged
         WHERE staged.organization_id=p_organization_id
           AND staged.scope_key=p_scope_key
           AND staged.external_id=latest.external_id
      )
 )
 SELECT count(*) INTO v_total FROM preview_rows;

 WITH latest_outcomes AS MATERIALIZED (
   SELECT DISTINCT ON (outcome.external_id)
          outcome.external_id,outcome.source_updated_at,outcome.fields,outcome.disposition,outcome.disposition_reason
     FROM public.erp_sync_page_record_outcomes outcome
     JOIN public.erp_sync_page_receipts receipt
       ON receipt.organization_id=outcome.organization_id
      AND receipt.scope_key=outcome.scope_key
      AND receipt.page_fingerprint=outcome.page_fingerprint
    WHERE outcome.organization_id=p_organization_id AND outcome.scope_key=p_scope_key
    ORDER BY outcome.external_id,receipt.committed_version DESC,
             receipt.recorded_at DESC,outcome.recorded_at DESC,
             outcome.page_fingerprint DESC
 ),
 preview_rows AS MATERIALIZED (
   SELECT staged.external_id,
          coalesce(latest.source_updated_at,staged.source_updated_at) AS source_updated_at,
          coalesce(latest.fields,staged.fields) AS fields,
          latest.disposition,
          latest.disposition_reason
     FROM public.erp_sync_staged_records staged
     LEFT JOIN latest_outcomes latest ON latest.external_id=staged.external_id
    WHERE staged.organization_id=p_organization_id AND staged.scope_key=p_scope_key
   UNION ALL
   SELECT latest.external_id,latest.source_updated_at,latest.fields,latest.disposition,latest.disposition_reason
     FROM latest_outcomes latest
    WHERE latest.disposition IN ('rejected','conflicted')
      AND NOT EXISTS (
        SELECT 1 FROM public.erp_sync_staged_records staged
         WHERE staged.organization_id=p_organization_id
           AND staged.scope_key=p_scope_key
           AND staged.external_id=latest.external_id
      )
 )
 SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
     'external_id',page.external_id,
     'source_updated_at',page.source_updated_at,
     'fields',page.fields,
     'last_disposition',page.disposition,
     'last_disposition_reason',page.disposition_reason)
     ORDER BY page.source_updated_at DESC,page.external_id),'[]'::jsonb)
  INTO v_records
  FROM (
    SELECT preview_row.external_id,preview_row.source_updated_at,preview_row.fields,preview_row.disposition,preview_row.disposition_reason
      FROM preview_rows preview_row
     ORDER BY preview_row.source_updated_at DESC,preview_row.external_id
     LIMIT p_limit OFFSET p_offset
  ) page;
 RETURN pg_catalog.jsonb_build_object('records',v_records,'total',v_total,'limit',p_limit,'offset',p_offset,
   'checkpoint_version',v_checkpoint.version,'has_cursor',v_checkpoint.cursor_ciphertext IS NOT NULL,
   'pending_watermark',v_checkpoint.pending_watermark,
   'completed_watermark',v_checkpoint.completed_watermark);
END;
$function$;
CREATE OR REPLACE FUNCTION public.list_erp_sync_page_receipts(
 p_organization_id uuid,p_scope_key text,p_provider text,p_company_external_id text,
 p_branch_external_id text,p_warehouse_external_id text,p_currency_code text,p_object_type text,
 p_limit integer DEFAULT 10,p_offset integer DEFAULT 0
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_checkpoint public.erp_sync_checkpoints%ROWTYPE;
 v_total bigint;
 v_records jsonb;
BEGIN
 IF coalesce(auth.role(),'')<>'service_role' THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='service-role ERP page receipt history required';
 END IF;
 IF p_organization_id IS NULL OR p_scope_key IS NULL OR p_scope_key !~ '^[0-9a-f]{64}$'
    OR p_provider IS NULL OR p_provider NOT IN ('onyx_pro','al_mutakamel')
    OR p_company_external_id IS NULL OR length(btrim(p_company_external_id)) NOT BETWEEN 1 AND 256
    OR p_branch_external_id IS NULL OR length(btrim(p_branch_external_id)) NOT BETWEEN 1 AND 256
    OR (p_warehouse_external_id IS NOT NULL AND length(btrim(p_warehouse_external_id)) NOT BETWEEN 1 AND 256)
    OR (p_currency_code IS NOT NULL AND p_currency_code !~ '^[A-Z]{3}$')
    OR p_object_type IS NULL OR p_object_type NOT IN (
      'products','customers','warehouses','stock_balances','product_units','product_prices',
      'customer_financial_documents','customer_payment_receipts','customer_statement_entries')
    OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50
    OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 5000
 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid bounded ERP page receipt scope is required';
 END IF;
 SELECT checkpoint.* INTO v_checkpoint
   FROM public.erp_sync_checkpoints checkpoint
  WHERE checkpoint.organization_id=p_organization_id AND checkpoint.scope_key=p_scope_key
  FOR SHARE;
 IF NOT FOUND THEN
  RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='ERP page receipt scope has no checkpoint';
 END IF;
 IF v_checkpoint.provider IS DISTINCT FROM p_provider
    OR v_checkpoint.company_external_id IS DISTINCT FROM btrim(p_company_external_id)
    OR v_checkpoint.branch_external_id IS DISTINCT FROM btrim(p_branch_external_id)
    OR v_checkpoint.warehouse_external_id IS DISTINCT FROM nullif(btrim(coalesce(p_warehouse_external_id,'')),'')
    OR v_checkpoint.currency_code IS DISTINCT FROM p_currency_code
    OR v_checkpoint.object_type IS DISTINCT FROM p_object_type
 THEN
  RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='ERP page receipt scope hash is bound to different scope metadata';
 END IF;
 SELECT count(*) INTO v_total
   FROM public.erp_sync_page_receipts receipt
  WHERE receipt.organization_id=p_organization_id AND receipt.scope_key=p_scope_key;
 SELECT coalesce(pg_catalog.jsonb_agg(
   pg_catalog.jsonb_build_object(
     'page_number',page.page_number,
     'http_status',page.http_status,
     'has_next_cursor',page.next_cursor_present,
     'records_received',page.records_received,
     'counts',pg_catalog.jsonb_build_object(
       'created',page.created_count,'updated',page.updated_count,'unchanged',page.unchanged_count,
       'rejected',page.rejected_count,'conflicted',page.conflicted_count
     ),
     'completed',page.completed,
     'committed_version',page.committed_version,
     'recorded_at',page.recorded_at,
     'pending_watermark',page.pending_watermark,
     'completed_watermark',page.completed_watermark
   ) ORDER BY page.recorded_at DESC,page.committed_version DESC
 ),'[]'::jsonb)
 INTO v_records
 FROM (
   SELECT receipt.*,
          pg_catalog.row_number() OVER (ORDER BY receipt.recorded_at DESC,receipt.committed_version DESC)::bigint AS page_number
     FROM public.erp_sync_page_receipts receipt
    WHERE receipt.organization_id=p_organization_id AND receipt.scope_key=p_scope_key
    ORDER BY receipt.recorded_at DESC,receipt.committed_version DESC
    LIMIT p_limit OFFSET p_offset
 ) page;
 RETURN pg_catalog.jsonb_build_object(
   'records',v_records,'total',v_total,'limit',p_limit,'offset',p_offset,
   'checkpoint_version',v_checkpoint.version,'has_cursor',v_checkpoint.cursor_ciphertext IS NOT NULL
 );
END;
$function$;
REVOKE ALL ON FUNCTION public.load_erp_sync_checkpoint(uuid,text,text,text,text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.reset_erp_sync_expired_cursor(uuid,text,bigint) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.list_erp_sync_staged_records(uuid,text,text,text,text,text,text,text,integer,integer) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.list_erp_sync_page_receipts(uuid,text,text,text,text,text,text,text,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.load_erp_sync_checkpoint(uuid,text,text,text,text,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.reset_erp_sync_expired_cursor(uuid,text,bigint) TO service_role;
GRANT EXECUTE ON FUNCTION public.list_erp_sync_staged_records(uuid,text,text,text,text,text,text,text,integer,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.list_erp_sync_page_receipts(uuid,text,text,text,text,text,text,text,integer,integer) TO service_role;
COMMENT ON FUNCTION public.list_erp_sync_page_receipts(uuid,text,text,text,text,text,text,text,integer,integer) IS
  'Service-role-only bounded ERP page receipt history. Exposes disposition counts and watermarks without cursors, response hashes or provider request IDs.';
DO $do$
BEGIN
  IF pg_catalog.to_regprocedure('public.capture_customer_financial_source_statement_scope_from_checkpoint()') IS NOT NULL
     AND NOT EXISTS (
       SELECT 1
         FROM pg_catalog.pg_trigger
        WHERE tgname='customer_financial_source_statement_scope_from_checkpoint'
          AND tgrelid='public.erp_sync_checkpoints'::regclass
          AND NOT tgisinternal
     ) THEN
    EXECUTE
      'CREATE TRIGGER customer_financial_source_statement_scope_from_checkpoint ' ||
      'AFTER UPDATE OF completed_watermark,cursor_ciphertext,pending_watermark ' ||
      'ON public.erp_sync_checkpoints FOR EACH ROW ' ||
      'EXECUTE FUNCTION public.capture_customer_financial_source_statement_scope_from_checkpoint()';
  END IF;
END;
$do$;

-- SOURCE: 20261128010100_erp_sync_durable_checkpoint_persist_fn.sql
CREATE OR REPLACE FUNCTION public.persist_erp_sync_page_atomically(
  p_organization_id uuid,
  p_scope_key text,
  p_provider text,
  p_company_external_id text,
  p_branch_external_id text,
  p_warehouse_external_id text,
  p_currency_code text,
  p_object_type text,
  p_expected_version bigint,
  p_page_fingerprint text,
  p_http_status integer,
  p_external_request_id text,
  p_response_sha256 text,
  p_records jsonb,
  p_next_cursor_ciphertext text,
  p_pending_watermark timestamptz,
  p_completed_watermark timestamptz,
  p_completed boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_checkpoint public.erp_sync_checkpoints%ROWTYPE;
  v_receipt public.erp_sync_page_receipts%ROWTYPE;
  v_record jsonb;
  v_record_field_count integer;
  v_fields jsonb;
  v_allowed_fields text[];
  v_invalid_field text;
  v_external_id text;
  v_idempotency_key text;
  v_source_updated_at timestamptz;
  v_existing_key text;
  v_existing_updated_at timestamptz;
  v_existing_fields jsonb;
  v_records_received integer;
  v_created integer:=0;
  v_updated integer:=0;
  v_unchanged integer:=0;
  v_rejected integer:=0;
  v_conflicted integer:=0;
  v_disposition text;
  v_disposition_reason text;
  v_outcomes jsonb:='[]'::jsonb;

BEGIN
  IF coalesce(auth.role(),'')<>'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='service-role ERP checkpoint persistence required';
  END IF;

  IF p_organization_id IS NULL OR p_scope_key IS NULL OR p_scope_key !~ '^[0-9a-f]{64}$'
     OR p_provider IS NULL OR p_provider NOT IN ('onyx_pro','al_mutakamel')
     OR p_company_external_id IS NULL OR length(btrim(p_company_external_id)) NOT BETWEEN 1 AND 256
     OR p_branch_external_id IS NULL OR length(btrim(p_branch_external_id)) NOT BETWEEN 1 AND 256
     OR (p_warehouse_external_id IS NOT NULL AND length(btrim(p_warehouse_external_id)) NOT BETWEEN 1 AND 256)
     OR (p_currency_code IS NOT NULL AND p_currency_code !~ '^[A-Z]{3}$')
     OR (p_object_type IN ('customer_financial_documents','customer_payment_receipts','customer_statement_entries') AND p_currency_code IS NULL)
     OR p_object_type IS NULL OR p_object_type NOT IN ('products','customers','warehouses','stock_balances','product_units','product_prices','customer_financial_documents','customer_payment_receipts','customer_statement_entries')
     OR p_expected_version IS NULL OR p_expected_version<0
     OR p_page_fingerprint IS NULL OR p_page_fingerprint !~ '^[0-9a-f]{64}$'
     OR p_http_status IS NULL OR p_http_status NOT BETWEEN 200 AND 299
     OR p_response_sha256 IS NULL OR p_response_sha256 !~ '^[0-9a-f]{64}$'
     OR p_records IS NULL OR pg_catalog.jsonb_typeof(p_records) IS DISTINCT FROM 'array'
     OR (p_next_cursor_ciphertext IS NOT NULL AND (
          length(p_next_cursor_ciphertext) NOT BETWEEN 20 AND 8192
          OR left(p_next_cursor_ciphertext,3) IS DISTINCT FROM 'v1:'
        ))
     OR (p_external_request_id IS NOT NULL AND (
          length(p_external_request_id) NOT BETWEEN 1 AND 128
          OR p_external_request_id ~ '[[:cntrl:]]'
          OR p_external_request_id<>btrim(p_external_request_id)
        ))
     OR p_completed IS NULL
     OR (p_completed IS TRUE AND (p_next_cursor_ciphertext IS NOT NULL OR p_pending_watermark IS NOT NULL))
     OR (p_completed IS FALSE AND p_next_cursor_ciphertext IS NULL)
  THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid ERP page envelope and checkpoint metadata are required';
  END IF;

  IF (p_pending_watermark IS NOT NULL AND p_pending_watermark>statement_timestamp())
     OR (p_completed_watermark IS NOT NULL AND p_completed_watermark>statement_timestamp()) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP source watermarks cannot be in the future';
  END IF;

  v_records_received:=pg_catalog.jsonb_array_length(p_records);
  IF v_records_received>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP page exceeds the maximum accepted staging row count';
  END IF;

  v_allowed_fields:=CASE p_object_type
    WHEN 'products' THEN ARRAY['item_code','sku','barcode','name','name_en','description','category_code','category_name','brand_name','unit_code','unit_name','is_active']
    WHEN 'customers' THEN ARRAY['customer_code','business_name','phone','email','customer_status']
    WHEN 'warehouses' THEN ARRAY['warehouse_code','warehouse_name','is_active']
    WHEN 'stock_balances' THEN ARRAY['item_code','warehouse_code','quantity_on_hand','quantity_reserved','quantity_available']
    WHEN 'product_units' THEN ARRAY['item_code','unit_code','base_unit_code','conversion_factor','is_base_unit','is_active']
    WHEN 'product_prices' THEN ARRAY['item_code','price_list_code','customer_tier','currency_code','unit_code','unit_price','minimum_quantity','discount_percent','is_active']
    WHEN 'customer_financial_documents' THEN ARRAY['external_customer_id','document_number','document_type','document_status','issue_date','due_date','currency_code','total_amount','paid_amount','outstanding_amount','reference']
    WHEN 'customer_payment_receipts' THEN ARRAY['external_customer_id','receipt_number','receipt_date','currency_code','amount','payment_status','payment_method','applied_document_number','reference']
    WHEN 'customer_statement_entries' THEN ARRAY['external_customer_id','entry_reference','entry_date','due_date','currency_code','entry_type','debit_amount','credit_amount','source_document_number','description']
  END;

  -- Validate the entire source projection before acquiring the checkpoint lock or
  -- changing any staging row. The only accepted keys are object-specific safe fields.
  FOR v_record IN
    SELECT entry.value FROM pg_catalog.jsonb_array_elements(p_records) AS entry(value)
  LOOP
    IF pg_catalog.jsonb_typeof(v_record) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP staged record must be a JSON object';
    END IF;

    SELECT count(*) INTO v_record_field_count
      FROM pg_catalog.jsonb_object_keys(v_record);
    IF v_record_field_count<>4
       OR pg_catalog.jsonb_typeof(v_record->'external_id') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(v_record->'source_updated_at') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(v_record->'idempotency_key') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(v_record->'fields') IS DISTINCT FROM 'object'
    THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP staged record must contain its four canonical members';
    END IF;

    v_external_id:=v_record->>'external_id';
    v_idempotency_key:=v_record->>'idempotency_key';
    v_fields:=v_record->'fields';
    IF length(btrim(v_external_id)) NOT BETWEEN 1 AND 256
       OR v_idempotency_key !~ '^[0-9a-f]{64}$'
       OR pg_catalog.jsonb_typeof(v_fields) IS DISTINCT FROM 'object'
    THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP staged record identity is invalid';
    END IF;

    BEGIN
      IF (v_record->>'source_updated_at') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$' THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP source timestamp must be timezone-qualified ISO-8601 with microsecond precision';
      END IF;
      v_source_updated_at:=(v_record->>'source_updated_at')::timestamptz;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP source timestamp is invalid';
    END;
    IF v_source_updated_at>statement_timestamp() THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP source record timestamp cannot be in the future';
    END IF;

    SELECT entry.key INTO v_invalid_field
      FROM pg_catalog.jsonb_each(v_fields) AS entry(key,value)
     WHERE NOT (entry.key=ANY(v_allowed_fields))
        OR pg_catalog.jsonb_typeof(entry.value) IN ('object','array')
     LIMIT 1;
    IF v_invalid_field IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP staged record contains an unapproved or nested field';
    END IF;
    v_invalid_field:=NULL;

    IF EXISTS (
      SELECT 1 FROM pg_catalog.unnest(
        CASE p_object_type
          WHEN 'products' THEN ARRAY['item_code','name']
          WHEN 'customers' THEN ARRAY['customer_code','business_name']
          WHEN 'warehouses' THEN ARRAY['warehouse_code','warehouse_name']
          WHEN 'stock_balances' THEN ARRAY['item_code','warehouse_code','quantity_on_hand','quantity_reserved','quantity_available']
          WHEN 'product_units' THEN ARRAY['item_code','unit_code','base_unit_code','conversion_factor','is_base_unit']
          WHEN 'product_prices' THEN ARRAY['item_code','price_list_code','currency_code','unit_price']
          WHEN 'customer_financial_documents' THEN ARRAY['external_customer_id','document_number','document_type','document_status','issue_date','currency_code','total_amount']
          WHEN 'customer_payment_receipts' THEN ARRAY['external_customer_id','receipt_number','receipt_date','currency_code','amount','payment_status']
          WHEN 'customer_statement_entries' THEN ARRAY['external_customer_id','entry_reference','entry_date','currency_code','entry_type','debit_amount','credit_amount']
        END
      ) AS required(field_name)
      WHERE NOT (v_fields ? required.field_name)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP staged record is missing a required canonical field';
    END IF;

    IF p_object_type IN ('customer_financial_documents','customer_payment_receipts','customer_statement_entries') THEN
      IF jsonb_typeof(v_fields->'external_customer_id') IS DISTINCT FROM 'string'
         OR length(btrim(v_fields->>'external_customer_id')) NOT BETWEEN 1 AND 160
         OR (v_fields->>'external_customer_id') ~ '://'
         OR position('@' in v_fields->>'external_customer_id')>0
         OR jsonb_typeof(v_fields->'currency_code') IS DISTINCT FROM 'string'
         OR (v_fields->>'currency_code') !~ '^[A-Z]{3}$'
         OR (v_fields->>'currency_code') IS DISTINCT FROM p_currency_code
      THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP financial projection customer identity or currency is invalid';
      END IF;
    END IF;

    IF p_object_type='customer_financial_documents' THEN
      IF jsonb_typeof(v_fields->'document_number') IS DISTINCT FROM 'string'
         OR length(btrim(v_fields->>'document_number')) NOT BETWEEN 1 AND 160
         OR jsonb_typeof(v_fields->'document_type') IS DISTINCT FROM 'string'
         OR (v_fields->>'document_type') NOT IN ('invoice','credit_note','debit_note')
         OR jsonb_typeof(v_fields->'document_status') IS DISTINCT FROM 'string'
         OR (v_fields->>'document_status') NOT IN ('draft','posted','partial','paid','overdue','voided','cancelled','reversed')
         OR jsonb_typeof(v_fields->'issue_date') IS DISTINCT FROM 'string'
         OR (v_fields->>'issue_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
         OR jsonb_typeof(v_fields->'total_amount') IS DISTINCT FROM 'string'
         OR (v_fields->>'total_amount') !~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
         OR (v_fields ? 'due_date' AND jsonb_typeof(v_fields->'due_date')<>'null' AND
             (jsonb_typeof(v_fields->'due_date') IS DISTINCT FROM 'string' OR (v_fields->>'due_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'))
         OR (v_fields ? 'paid_amount' AND jsonb_typeof(v_fields->'paid_amount')<>'null' AND
             (jsonb_typeof(v_fields->'paid_amount') IS DISTINCT FROM 'string' OR (v_fields->>'paid_amount') !~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'))
         OR (v_fields ? 'outstanding_amount' AND jsonb_typeof(v_fields->'outstanding_amount')<>'null' AND
             (jsonb_typeof(v_fields->'outstanding_amount') IS DISTINCT FROM 'string' OR (v_fields->>'outstanding_amount') !~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'))
      THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP financial document fields must use approved statuses, ISO dates and canonical decimal strings';
      END IF;
      BEGIN
        PERFORM (v_fields->>'issue_date')::date;
        IF v_fields ? 'due_date' AND jsonb_typeof(v_fields->'due_date')<>'null' THEN
          PERFORM (v_fields->>'due_date')::date;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP financial document dates must be valid calendar dates';
      END;
    ELSIF p_object_type='customer_payment_receipts' THEN
      IF jsonb_typeof(v_fields->'receipt_number') IS DISTINCT FROM 'string'
         OR length(btrim(v_fields->>'receipt_number')) NOT BETWEEN 1 AND 160
         OR jsonb_typeof(v_fields->'payment_status') IS DISTINCT FROM 'string'
         OR (v_fields->>'payment_status') NOT IN ('confirmed','pending','voided','reversed')
         OR jsonb_typeof(v_fields->'receipt_date') IS DISTINCT FROM 'string'
         OR (v_fields->>'receipt_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
         OR jsonb_typeof(v_fields->'amount') IS DISTINCT FROM 'string'
         OR (v_fields->>'amount') !~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
      THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP receipt fields must use approved statuses, ISO dates and canonical decimal strings';
      END IF;
      BEGIN
        PERFORM (v_fields->>'receipt_date')::date;
      EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP receipt date must be a valid calendar date';
      END;
    ELSIF p_object_type='customer_statement_entries' THEN
      IF jsonb_typeof(v_fields->'entry_reference') IS DISTINCT FROM 'string'
         OR length(btrim(v_fields->>'entry_reference')) NOT BETWEEN 1 AND 160
         OR jsonb_typeof(v_fields->'entry_type') IS DISTINCT FROM 'string'
         OR (v_fields->>'entry_type') NOT IN ('invoice','payment','credit_note','debit_note','opening_balance','adjustment')
         OR jsonb_typeof(v_fields->'entry_date') IS DISTINCT FROM 'string'
         OR (v_fields->>'entry_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
         OR jsonb_typeof(v_fields->'debit_amount') IS DISTINCT FROM 'string'
         OR jsonb_typeof(v_fields->'credit_amount') IS DISTINCT FROM 'string'
         OR (v_fields->>'debit_amount') !~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
         OR (v_fields->>'credit_amount') !~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
         OR (v_fields ? 'due_date' AND jsonb_typeof(v_fields->'due_date')<>'null' AND
             (jsonb_typeof(v_fields->'due_date') IS DISTINCT FROM 'string' OR (v_fields->>'due_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'))
      THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP statement entry fields must use approved types, ISO dates and canonical decimal strings';
      END IF;
      BEGIN
        PERFORM (v_fields->>'entry_date')::date;
        IF v_fields ? 'due_date' AND jsonb_typeof(v_fields->'due_date')<>'null' THEN
          PERFORM (v_fields->>'due_date')::date;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP statement dates must be valid calendar dates';
      END;
      IF (v_fields->>'debit_amount')::numeric>0 AND (v_fields->>'credit_amount')::numeric>0 THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP statement entry cannot contain debit and credit amounts simultaneously';
      END IF;
    END IF;
  END LOOP;

  SELECT c.* INTO v_checkpoint
    FROM public.erp_sync_checkpoints c
   WHERE c.organization_id=p_organization_id AND c.scope_key=p_scope_key
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='ERP checkpoint must be initialized before persisting a page';
  END IF;

  IF v_checkpoint.provider IS DISTINCT FROM p_provider
     OR v_checkpoint.company_external_id IS DISTINCT FROM btrim(p_company_external_id)
     OR v_checkpoint.branch_external_id IS DISTINCT FROM btrim(p_branch_external_id)
     OR v_checkpoint.warehouse_external_id IS DISTINCT FROM nullif(btrim(coalesce(p_warehouse_external_id,'')),'')
     OR v_checkpoint.currency_code IS DISTINCT FROM p_currency_code
     OR v_checkpoint.object_type IS DISTINCT FROM p_object_type
  THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='ERP checkpoint scope hash is already bound to different scope metadata';
  END IF;

  -- An identical page replay must be recognized before CAS/version validation:
  -- a provider may have committed the page while the caller lost the response.
  SELECT r.* INTO v_receipt
    FROM public.erp_sync_page_receipts r
   WHERE r.organization_id=p_organization_id
     AND r.scope_key=p_scope_key
     AND r.page_fingerprint=p_page_fingerprint;
  IF FOUND THEN
    IF v_receipt.response_sha256 IS DISTINCT FROM p_response_sha256
       OR v_receipt.http_status IS DISTINCT FROM p_http_status
       OR v_receipt.records_received IS DISTINCT FROM v_records_received
       OR v_receipt.next_cursor_present IS DISTINCT FROM (p_next_cursor_ciphertext IS NOT NULL)
       OR v_receipt.completed IS DISTINCT FROM p_completed
       OR v_receipt.pending_watermark IS DISTINCT FROM p_pending_watermark
       OR v_receipt.completed_watermark IS DISTINCT FROM p_completed_watermark
    THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='ERP page fingerprint was replayed with different evidence metadata';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'checkpoint',pg_catalog.jsonb_build_object(
        'version',v_checkpoint.version,
        'cursor_ciphertext',v_checkpoint.cursor_ciphertext,
        'pending_watermark',v_checkpoint.pending_watermark,
        'completed_watermark',v_checkpoint.completed_watermark
      ),
      'counts',pg_catalog.jsonb_build_object(
        'created',0,'updated',0,'unchanged',0,'rejected',0,'conflicted',0
      ),
      'duplicate_page',true
    );
  END IF;

  IF v_checkpoint.version<>p_expected_version THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='ERP checkpoint version changed; reload before continuing';
  END IF;
  IF (v_checkpoint.completed_watermark IS NOT NULL AND
      (p_completed_watermark IS NULL OR p_completed_watermark<v_checkpoint.completed_watermark))
  THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ERP completed watermark cannot move backwards or be cleared';
  END IF;
  IF p_completed IS FALSE AND p_completed_watermark IS DISTINCT FROM v_checkpoint.completed_watermark THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='incomplete ERP pages must preserve the completed watermark';
  END IF;
  IF p_completed IS FALSE AND v_checkpoint.pending_watermark IS NOT NULL
     AND (p_pending_watermark IS NULL OR p_pending_watermark<v_checkpoint.pending_watermark)
  THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='incomplete ERP pages cannot move the pending watermark backwards';
  END IF;

  FOR v_record IN
    SELECT entry.value FROM pg_catalog.jsonb_array_elements(p_records) AS entry(value)
  LOOP
    v_external_id:=v_record->>'external_id';
    v_idempotency_key:=v_record->>'idempotency_key';
    v_source_updated_at:=(v_record->>'source_updated_at')::timestamptz;
    v_fields:=v_record->'fields';
    v_disposition_reason:=NULL;

    SELECT s.idempotency_key,s.source_updated_at,s.fields
      INTO v_existing_key,v_existing_updated_at,v_existing_fields
      FROM public.erp_sync_staged_records s
     WHERE s.organization_id=p_organization_id
       AND s.scope_key=p_scope_key
       AND s.external_id=v_external_id
     FOR UPDATE;

    IF NOT FOUND THEN
      INSERT INTO public.erp_sync_staged_records(
        organization_id,scope_key,provider,object_type,external_id,
        idempotency_key,source_updated_at,fields
      ) VALUES (
        p_organization_id,p_scope_key,p_provider,p_object_type,v_external_id,
        v_idempotency_key,v_source_updated_at,v_fields
      );
      v_created:=v_created+1;
      v_disposition:='created';
    ELSIF v_existing_key=v_idempotency_key THEN
      UPDATE public.erp_sync_staged_records
         SET last_seen_at=statement_timestamp()
       WHERE organization_id=p_organization_id AND scope_key=p_scope_key AND external_id=v_external_id;
      v_unchanged:=v_unchanged+1;
      v_disposition:='unchanged';
    ELSIF v_source_updated_at>v_existing_updated_at THEN
      UPDATE public.erp_sync_staged_records
         SET idempotency_key=v_idempotency_key,
             source_updated_at=v_source_updated_at,
             fields=v_fields,
             last_seen_at=statement_timestamp()
       WHERE organization_id=p_organization_id AND scope_key=p_scope_key AND external_id=v_external_id;
      v_updated:=v_updated+1;
      v_disposition:='updated';
    ELSIF v_source_updated_at<v_existing_updated_at THEN
      v_rejected:=v_rejected+1;
      v_disposition:='rejected';
      v_disposition_reason:='source_timestamp_older';
    ELSIF v_fields=v_existing_fields THEN
      UPDATE public.erp_sync_staged_records
         SET idempotency_key=v_idempotency_key,last_seen_at=statement_timestamp()
       WHERE organization_id=p_organization_id AND scope_key=p_scope_key AND external_id=v_external_id;
      v_unchanged:=v_unchanged+1;
      v_disposition:='unchanged';
    ELSE
      v_conflicted:=v_conflicted+1;
      v_disposition:='conflicted';
      v_disposition_reason:='same_timestamp_payload_mismatch';
    END IF;
    v_outcomes:=v_outcomes || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'external_id',v_external_id,
        'source_updated_at',v_source_updated_at,
        'fields',v_fields,
        'disposition',v_disposition,
        'disposition_reason',v_disposition_reason
      )
    );
  END LOOP;


  UPDATE public.erp_sync_checkpoints
     SET version=version+1,
         cursor_ciphertext=p_next_cursor_ciphertext,
         pending_watermark=p_pending_watermark,
         completed_watermark=p_completed_watermark,
         updated_at=statement_timestamp()
   WHERE organization_id=p_organization_id AND scope_key=p_scope_key
   RETURNING * INTO v_checkpoint;

  INSERT INTO public.erp_sync_page_receipts(
    organization_id,scope_key,page_fingerprint,response_sha256,
    next_cursor_present,http_status,external_request_id,pending_watermark,completed_watermark,records_received,
    created_count,updated_count,unchanged_count,rejected_count,conflicted_count,
    completed,committed_version
  ) VALUES (
    p_organization_id,p_scope_key,p_page_fingerprint,p_response_sha256,
    (p_next_cursor_ciphertext IS NOT NULL),p_http_status,nullif(btrim(coalesce(p_external_request_id,'')),''),p_pending_watermark,p_completed_watermark,
    v_records_received,v_created,v_updated,v_unchanged,v_rejected,v_conflicted,
    p_completed,v_checkpoint.version
  );

  INSERT INTO public.erp_sync_page_record_outcomes(
    organization_id,scope_key,page_fingerprint,external_id,source_updated_at,fields,disposition,disposition_reason
  )
  SELECT p_organization_id,p_scope_key,p_page_fingerprint,
         outcome.external_id,outcome.source_updated_at,outcome.fields,outcome.disposition,outcome.disposition_reason
    FROM pg_catalog.jsonb_to_recordset(v_outcomes) AS outcome(
      external_id text,source_updated_at timestamptz,fields jsonb,disposition text,disposition_reason text
    );

  RETURN pg_catalog.jsonb_build_object(
    'checkpoint',pg_catalog.jsonb_build_object(
      'version',v_checkpoint.version,
      'cursor_ciphertext',v_checkpoint.cursor_ciphertext,
      'pending_watermark',v_checkpoint.pending_watermark,
      'completed_watermark',v_checkpoint.completed_watermark
    ),
    'counts',pg_catalog.jsonb_build_object(
      'created',v_created,'updated',v_updated,'unchanged',v_unchanged,
      'rejected',v_rejected,'conflicted',v_conflicted
    ),
    'duplicate_page',false
  );
END;
$function$;

-- SOURCE: 20261128010200_erp_sync_durable_checkpoint_persist_revoke.sql
REVOKE ALL ON FUNCTION public.persist_erp_sync_page_atomically(uuid,text,text,text,text,text,text,text,bigint,text,integer,text,text,jsonb,text,timestamptz,timestamptz,boolean) FROM PUBLIC,anon,authenticated;

-- SOURCE: 20261128010300_erp_sync_durable_checkpoint_persist_grant.sql
GRANT EXECUTE ON FUNCTION public.persist_erp_sync_page_atomically(uuid,text,text,text,text,text,text,text,bigint,text,integer,text,text,jsonb,text,timestamptz,timestamptz,boolean) TO service_role;

-- SOURCE: 20261128030000_customer_financial_source_change_history.sql
CREATE OR REPLACE FUNCTION public.get_customer_financial_source_change_history_page(
  p_customer_id uuid,
  p_limit integer DEFAULT 10,
  p_before_requested_at timestamptz DEFAULT NULL,
  p_before_request_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_total integer:=0;
  v_records jsonb:='[]'::jsonb;
  v_has_more boolean:=false;
  v_next_cursor jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL
     OR NOT (
       public.current_actor_has_capability('finance.customer_source.request')
       OR public.current_actor_has_capability('finance.customer_source.approve')
     )
  THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance capability required to read customer source-change history';
  END IF;

  IF p_customer_id IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 20 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer ID and history limit between 1 and 20 are required';
  END IF;
  IF (p_before_requested_at IS NULL) <> (p_before_request_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='both source-history cursor timestamp and request ID must be supplied together';
  END IF;

  SELECT profile.organization_id INTO v_org
    FROM public.profiles profile
    JOIN public.organizations organization
      ON organization.id=profile.organization_id AND organization.is_active=true
   WHERE profile.id=v_actor
     AND profile.auth_user_id=auth.uid()
     AND profile.is_active=true;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization context required';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.customers customer
     WHERE customer.id=p_customer_id
       AND customer.organization_id=v_org
       AND customer.status='approved'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer is outside the active finance organization';
  END IF;

  SELECT count(*)::integer
    INTO v_total
    FROM public.customer_financial_source_change_requests request
   WHERE request.organization_id=v_org
     AND request.customer_id=p_customer_id;

  WITH candidate_page AS MATERIALIZED (
    SELECT request.*
      FROM public.customer_financial_source_change_requests request
     WHERE request.organization_id=v_org
       AND request.customer_id=p_customer_id
       AND (
         p_before_requested_at IS NULL
         OR (request.requested_at,request.id)<(p_before_requested_at,p_before_request_id)
       )
     ORDER BY request.requested_at DESC,request.id DESC
     LIMIT p_limit+1
  ),
  visible_page AS MATERIALIZED (
    SELECT candidate.*
      FROM candidate_page candidate
     ORDER BY candidate.requested_at DESC,candidate.id DESC
     LIMIT p_limit
  )
  SELECT coalesce(jsonb_agg(
    jsonb_build_object(
      'request_id',visible_page.id,
      'current_source_mode',visible_page.current_source_mode,
      'target_source_mode',visible_page.target_source_mode,
      'status',visible_page.status,
      'reason',visible_page.reason,
      'review_reason',visible_page.review_reason,
      'expected_binding_revision',visible_page.expected_binding_revision,
      'requested_at',visible_page.requested_at,
      'reviewed_at',visible_page.reviewed_at,
      'reconciliation_result',evidence.reconciliation_result,
      'reconciliation_source_as_of',evidence.source_as_of,
      'reconciliation_currency_codes',evidence.currency_codes,
      'reconciliation_record_counts',evidence.record_counts,
      'can_review',
        visible_page.status IN ('pending_reconciliation','pending_approval')
        AND visible_page.requested_by IS DISTINCT FROM v_actor
        AND public.current_actor_has_capability('finance.customer_source.approve')
    )
    ORDER BY visible_page.requested_at DESC,visible_page.id DESC
  ),'[]'::jsonb),
  (SELECT count(*)>p_limit FROM candidate_page),
  (SELECT jsonb_build_object(
      'requested_at',last_row.requested_at,
      'request_id',last_row.id
    )
     FROM (
       SELECT candidate.requested_at,candidate.id
         FROM visible_page candidate
        ORDER BY candidate.requested_at ASC,candidate.id ASC
        LIMIT 1
     ) last_row)
    INTO v_records,v_has_more,v_next_cursor
    FROM visible_page
    LEFT JOIN public.customer_financial_source_reconciliation_evidence evidence
      ON evidence.organization_id=visible_page.organization_id
     AND evidence.request_id=visible_page.id
     AND evidence.id=visible_page.latest_evidence_id;

  RETURN jsonb_build_object(
    'records',v_records,
    'total',v_total,
    'limit',p_limit,
    'has_more',coalesce(v_has_more,false),
    'next_cursor',CASE WHEN coalesce(v_has_more,false) THEN v_next_cursor ELSE NULL END
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_customer_financial_source_change_history_page(uuid,integer,timestamp with time zone,uuid)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_financial_source_change_history_page(uuid,integer,timestamp with time zone,uuid)
  TO authenticated;
COMMENT ON FUNCTION public.get_customer_financial_source_change_history_page(uuid,integer,timestamp with time zone,uuid) IS
  'Returns a bounded keyset-paginated, tenant-scoped source-change audit timeline. Cursor order is requested_at DESC, id DESC; raw ERP identifiers, evidence hashes and currency balances are excluded.';
CREATE OR REPLACE FUNCTION public.get_customer_financial_source_change_history(
  p_customer_id uuid,
  p_limit integer DEFAULT 10
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
  SELECT public.get_customer_financial_source_change_history_page(
    p_customer_id,p_limit,NULL::timestamptz,NULL::uuid
  );
$function$;
REVOKE ALL ON FUNCTION public.get_customer_financial_source_change_history(uuid,integer)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_financial_source_change_history(uuid,integer)
  TO authenticated;
COMMENT ON FUNCTION public.get_customer_financial_source_change_history(uuid,integer) IS
  'Compatibility first-page wrapper over the bounded keyset-paginated customer source-change history RPC.';

-- SOURCE: 20261128043000_customer_erp_statement_staging_reader.sql
CREATE TABLE public.customer_financial_source_statement_scopes (
  organization_id uuid NOT NULL,
  customer_id uuid NOT NULL,
  source_mode text NOT NULL CHECK (source_mode IN ('ONYX','MUTAKAMEL')),
  external_account_ref text NOT NULL CHECK (
    length(btrim(external_account_ref)) BETWEEN 1 AND 160
    AND external_account_ref !~ '://'
    AND position('@' in external_account_ref)=0
  ),
  company_external_ref text NOT NULL CHECK (
    length(btrim(company_external_ref)) BETWEEN 1 AND 256
    AND company_external_ref !~ '://'
    AND position('@' in company_external_ref)=0
  ),
  branch_external_ref text NOT NULL CHECK (
    length(btrim(branch_external_ref)) BETWEEN 1 AND 256
    AND branch_external_ref !~ '://'
    AND position('@' in branch_external_ref)=0
  ),
  currency_code text NOT NULL CHECK (currency_code ~ '^[A-Z]{3}$'),
  scope_key text NOT NULL CHECK (scope_key ~ '^[0-9a-f]{64}$'),
  binding_revision integer NOT NULL CHECK (binding_revision>=1),
  checkpoint_version bigint NOT NULL CHECK (checkpoint_version>=1),
  completed_watermark timestamptz NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (organization_id,customer_id,currency_code),
  FOREIGN KEY (organization_id,customer_id)
    REFERENCES public.customer_financial_source_bindings(organization_id,customer_id)
    ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."customer_financial_source_statement_scopes" TO service_role;
CREATE INDEX customer_financial_source_statement_scope_lookup
  ON public.customer_financial_source_statement_scopes(organization_id,scope_key);
ALTER TABLE public.customer_financial_source_statement_scopes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_financial_source_statement_scopes FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_financial_source_statement_scopes FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.refresh_customer_financial_source_statement_scopes(
  p_organization_id uuid,
  p_customer_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_binding public.customer_financial_source_bindings%ROWTYPE;
  v_sync public.customer_financial_source_sync_evidence%ROWTYPE;
  v_provider text;
  v_currency text;
  v_checkpoint record;
  v_rows integer;
BEGIN
  IF p_organization_id IS NULL OR p_customer_id IS NULL
     OR pg_catalog.to_regclass('public.erp_sync_checkpoints') IS NULL THEN
    RETURN;
  END IF;

  SELECT binding.* INTO v_binding
    FROM public.customer_financial_source_bindings binding
   WHERE binding.organization_id=p_organization_id
     AND binding.customer_id=p_customer_id
   FOR SHARE;
  IF NOT FOUND OR v_binding.source_status<>'active'
     OR v_binding.source_mode NOT IN ('ONYX','MUTAKAMEL')
     OR v_binding.external_account_ref IS NULL
     OR v_binding.company_external_ref IS NULL
     OR v_binding.branch_external_ref IS NULL
     OR v_binding.source_as_of IS NULL THEN
    RETURN;
  END IF;

  SELECT evidence.* INTO v_sync
    FROM public.customer_financial_source_sync_evidence evidence
   WHERE evidence.organization_id=p_organization_id
     AND evidence.customer_id=p_customer_id
     AND evidence.source_mode=v_binding.source_mode
     AND evidence.external_account_ref=v_binding.external_account_ref
     AND evidence.company_external_ref=v_binding.company_external_ref
     AND evidence.branch_external_ref=v_binding.branch_external_ref
   ORDER BY evidence.recorded_at DESC,evidence.id DESC
   LIMIT 1;
  IF NOT FOUND OR v_sync.source_as_of IS DISTINCT FROM v_binding.source_as_of
     OR v_sync.currency_codes IS NULL OR cardinality(v_sync.currency_codes) NOT BETWEEN 1 AND 10 THEN
    RETURN;
  END IF;

  v_provider:=CASE v_binding.source_mode
    WHEN 'ONYX' THEN 'onyx_pro'
    WHEN 'MUTAKAMEL' THEN 'al_mutakamel'
    ELSE NULL
  END;
  IF v_provider IS NULL THEN RETURN; END IF;

  FOREACH v_currency IN ARRAY v_sync.currency_codes LOOP
    EXECUTE
      'SELECT scope_key,provider,company_external_id,branch_external_id,' ||
      'warehouse_external_id,currency_code,object_type,version,cursor_ciphertext,' ||
      'pending_watermark,completed_watermark ' ||
      'FROM public.erp_sync_checkpoints ' ||
      'WHERE organization_id=$1 AND provider=$2 AND company_external_id=$3 ' ||
      'AND branch_external_id=$4 AND warehouse_external_id IS NULL ' ||
      'AND currency_code=$5 AND object_type=$6 ' ||
      'ORDER BY version DESC,updated_at DESC LIMIT 1'
      INTO v_checkpoint
      USING p_organization_id,v_provider,v_binding.company_external_ref,
        v_binding.branch_external_ref,v_currency,'customer_statement_entries';
    GET DIAGNOSTICS v_rows=ROW_COUNT;

    IF v_rows=1
       AND v_checkpoint.version>=1
       AND v_checkpoint.cursor_ciphertext IS NULL
       AND v_checkpoint.pending_watermark IS NULL
       AND v_checkpoint.completed_watermark IS NOT NULL
       AND v_checkpoint.completed_watermark>=v_binding.source_as_of
       AND v_checkpoint.completed_watermark<=statement_timestamp()
       AND v_checkpoint.completed_watermark>=statement_timestamp()-interval '24 hours' THEN
      INSERT INTO public.customer_financial_source_statement_scopes(
        organization_id,customer_id,source_mode,external_account_ref,
        company_external_ref,branch_external_ref,currency_code,scope_key,
        binding_revision,checkpoint_version,completed_watermark
      ) VALUES (
        p_organization_id,p_customer_id,v_binding.source_mode,v_binding.external_account_ref,
        v_binding.company_external_ref,v_binding.branch_external_ref,v_currency,v_checkpoint.scope_key,
        v_binding.revision,v_checkpoint.version,v_checkpoint.completed_watermark
      )
      ON CONFLICT (organization_id,customer_id,currency_code)
      DO UPDATE SET
        source_mode=EXCLUDED.source_mode,
        external_account_ref=EXCLUDED.external_account_ref,
        company_external_ref=EXCLUDED.company_external_ref,
        branch_external_ref=EXCLUDED.branch_external_ref,
        scope_key=EXCLUDED.scope_key,
        binding_revision=EXCLUDED.binding_revision,
        checkpoint_version=EXCLUDED.checkpoint_version,
        completed_watermark=EXCLUDED.completed_watermark,
        updated_at=statement_timestamp()
      WHERE public.customer_financial_source_statement_scopes.binding_revision<EXCLUDED.binding_revision
         OR (
           public.customer_financial_source_statement_scopes.binding_revision=EXCLUDED.binding_revision
           AND public.customer_financial_source_statement_scopes.scope_key=EXCLUDED.scope_key
           AND public.customer_financial_source_statement_scopes.external_account_ref=EXCLUDED.external_account_ref
           AND public.customer_financial_source_statement_scopes.company_external_ref=EXCLUDED.company_external_ref
           AND public.customer_financial_source_statement_scopes.branch_external_ref=EXCLUDED.branch_external_ref
         );
    END IF;
  END LOOP;
END
$function$;
REVOKE ALL ON FUNCTION public.refresh_customer_financial_source_statement_scopes(uuid,uuid)
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.capture_customer_financial_source_statement_scope_from_sync()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  PERFORM public.refresh_customer_financial_source_statement_scopes(NEW.organization_id,NEW.customer_id);
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.capture_customer_financial_source_statement_scope_from_sync()
  FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER customer_financial_source_statement_scope_from_sync
  AFTER INSERT ON public.customer_financial_source_sync_evidence
  FOR EACH ROW EXECUTE FUNCTION public.capture_customer_financial_source_statement_scope_from_sync();
CREATE OR REPLACE FUNCTION public.capture_customer_financial_source_statement_scope_from_checkpoint()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_customer record;
  v_provider_mode text;
BEGIN
  IF NEW.object_type<>'customer_statement_entries'
     OR NEW.currency_code IS NULL
     OR NEW.cursor_ciphertext IS NOT NULL
     OR NEW.pending_watermark IS NOT NULL
     OR NEW.completed_watermark IS NULL THEN
    RETURN NEW;
  END IF;

  v_provider_mode:=CASE NEW.provider
    WHEN 'onyx_pro' THEN 'ONYX'
    WHEN 'al_mutakamel' THEN 'MUTAKAMEL'
    ELSE NULL
  END;
  IF v_provider_mode IS NULL THEN RETURN NEW; END IF;

  FOR v_customer IN
    SELECT binding.organization_id,binding.customer_id
      FROM public.customer_financial_source_bindings binding
     WHERE binding.organization_id=NEW.organization_id
       AND binding.source_mode=v_provider_mode
       AND binding.source_status='active'
       AND binding.company_external_ref=NEW.company_external_id
       AND binding.branch_external_ref=NEW.branch_external_id
  LOOP
    PERFORM public.refresh_customer_financial_source_statement_scopes(
      v_customer.organization_id,v_customer.customer_id
    );
  END LOOP;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.capture_customer_financial_source_statement_scope_from_checkpoint()
  FROM PUBLIC,anon,authenticated,service_role;
DO $do$
BEGIN
  IF pg_catalog.to_regclass('public.erp_sync_checkpoints') IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1
        FROM pg_catalog.pg_trigger
       WHERE tgname='customer_financial_source_statement_scope_from_checkpoint'
         AND tgrelid=pg_catalog.to_regclass('public.erp_sync_checkpoints')
         AND NOT tgisinternal
    ) THEN
      EXECUTE
        'CREATE TRIGGER customer_financial_source_statement_scope_from_checkpoint ' ||
        'AFTER UPDATE OF completed_watermark,cursor_ciphertext,pending_watermark ' ||
        'ON public.erp_sync_checkpoints FOR EACH ROW ' ||
        'EXECUTE FUNCTION public.capture_customer_financial_source_statement_scope_from_checkpoint()';
    END IF;
  END IF;
END
$do$;
CREATE OR REPLACE FUNCTION public.capture_customer_financial_source_statement_scope_from_binding()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  IF NEW.source_mode IS DISTINCT FROM OLD.source_mode
     OR NEW.source_status IS DISTINCT FROM OLD.source_status
     OR NEW.external_account_ref IS DISTINCT FROM OLD.external_account_ref
     OR NEW.company_external_ref IS DISTINCT FROM OLD.company_external_ref
     OR NEW.branch_external_ref IS DISTINCT FROM OLD.branch_external_ref
     OR NEW.source_as_of IS DISTINCT FROM OLD.source_as_of
     OR NEW.last_synced_at IS DISTINCT FROM OLD.last_synced_at
     OR NEW.revision IS DISTINCT FROM OLD.revision THEN
    PERFORM public.refresh_customer_financial_source_statement_scopes(
      NEW.organization_id,NEW.customer_id
    );
  END IF;
  RETURN NEW;
END
$function$;
REVOKE ALL ON FUNCTION public.capture_customer_financial_source_statement_scope_from_binding()
  FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER customer_financial_source_statement_scope_from_binding
  AFTER UPDATE OF source_mode,source_status,external_account_ref,company_external_ref,
    branch_external_ref,source_as_of,last_synced_at,revision
  ON public.customer_financial_source_bindings
  FOR EACH ROW EXECUTE FUNCTION public.capture_customer_financial_source_statement_scope_from_binding();
CREATE OR REPLACE FUNCTION public.get_customer_account_statement()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_customer uuid;
  v_org uuid;
  v_locked_customer uuid;
  v_binding public.customer_financial_source_bindings%ROWTYPE;
  v_sync public.customer_financial_source_sync_evidence%ROWTYPE;
  v_scope record;
  v_checkpoint record;
  v_receipt record;
  v_rows integer;
  v_bad_records integer;
  v_scope_count integer;
  v_currencies jsonb:='[]'::jsonb;
  v_currency_statement jsonb;
  v_external_statement jsonb;
  v_app_statement jsonb;
  v_provider text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='an authenticated customer account is required';
  END IF;
  SELECT profile.organization_id INTO v_org
    FROM public.profiles profile
    JOIN public.organizations organization
      ON organization.id=profile.organization_id AND organization.is_active=true
   WHERE profile.id=v_profile
     AND profile.auth_user_id=auth.uid()
     AND profile.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active customer organization context required';
  END IF;
  IF NOT public.current_customer_can('statement.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to read the account statement';
  END IF;

  v_customer:=public.current_customer_id();
  IF v_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer account is not linked to the active profile';
  END IF;
  SELECT customer.id INTO v_locked_customer
    FROM public.customers customer
   WHERE customer.id=v_customer
     AND customer.organization_id=v_org
     AND customer.status='approved'
   FOR SHARE;
  IF v_locked_customer IS NULL OR NOT public.current_customer_can('statement.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer statement access is outside the active customer scope';
  END IF;

  SELECT binding.* INTO v_binding
    FROM public.customer_financial_source_bindings binding
   WHERE binding.organization_id=v_org
     AND binding.customer_id=v_customer
   FOR SHARE;
  IF NOT FOUND OR v_binding.source_status<>'active' THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='customer financial source is not active; statement access is blocked';
  END IF;

  IF v_binding.source_mode='APP_ONLY' THEN
    v_app_statement:=public.get_customer_account_statement_app_only_internal();
    RETURN v_app_statement || pg_catalog.jsonb_build_object('source_mode','APP_ONLY');
  END IF;

  IF v_binding.source_as_of IS NULL
     OR v_binding.source_as_of<statement_timestamp()-interval '24 hours'
     OR v_binding.source_as_of>statement_timestamp() THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='external customer statement source is stale; app ledger fallback is prohibited';
  END IF;

  IF pg_catalog.to_regclass('public.erp_sync_checkpoints') IS NULL
     OR pg_catalog.to_regclass('public.erp_sync_page_receipts') IS NULL
     OR pg_catalog.to_regclass('public.erp_sync_page_record_outcomes') IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='ERP statement staging is not installed; app ledger fallback is prohibited';
  END IF;

  SELECT evidence.* INTO v_sync
    FROM public.customer_financial_source_sync_evidence evidence
   WHERE evidence.organization_id=v_org
     AND evidence.customer_id=v_customer
     AND evidence.source_mode=v_binding.source_mode
     AND evidence.external_account_ref=v_binding.external_account_ref
     AND evidence.company_external_ref=v_binding.company_external_ref
     AND evidence.branch_external_ref=v_binding.branch_external_ref
   ORDER BY evidence.recorded_at DESC,evidence.id DESC
   LIMIT 1;
  IF NOT FOUND
     OR v_sync.source_as_of IS DISTINCT FROM v_binding.source_as_of
     OR v_sync.source_as_of<statement_timestamp()-interval '24 hours'
     OR v_sync.source_as_of>statement_timestamp()
     OR v_sync.currency_codes IS NULL
     OR cardinality(v_sync.currency_codes) NOT BETWEEN 1 AND 10 THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='external customer statement currency evidence is missing or stale; app ledger fallback is prohibited';
  END IF;

  SELECT count(*)::integer INTO v_scope_count
    FROM public.customer_financial_source_statement_scopes scope
   WHERE scope.organization_id=v_org
     AND scope.customer_id=v_customer
     AND scope.source_mode=v_binding.source_mode
     AND scope.external_account_ref=v_binding.external_account_ref
     AND scope.company_external_ref=v_binding.company_external_ref
     AND scope.branch_external_ref=v_binding.branch_external_ref
     AND scope.binding_revision=v_binding.revision
     AND scope.currency_code=ANY(v_sync.currency_codes);
  IF v_scope_count<>cardinality(v_sync.currency_codes) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='one or more ERP customer statement currency scopes are incomplete; app ledger fallback is prohibited';
  END IF;

  v_provider:=CASE v_binding.source_mode
    WHEN 'ONYX' THEN 'onyx_pro'
    WHEN 'MUTAKAMEL' THEN 'al_mutakamel'
    ELSE NULL
  END;
  IF v_provider IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='configured external customer statement provider is unsupported; app ledger fallback is prohibited';
  END IF;

  FOR v_scope IN
    SELECT scope.*
      FROM public.customer_financial_source_statement_scopes scope
     WHERE scope.organization_id=v_org
       AND scope.customer_id=v_customer
       AND scope.source_mode=v_binding.source_mode
       AND scope.external_account_ref=v_binding.external_account_ref
       AND scope.company_external_ref=v_binding.company_external_ref
       AND scope.branch_external_ref=v_binding.branch_external_ref
       AND scope.binding_revision=v_binding.revision
       AND scope.currency_code=ANY(v_sync.currency_codes)
     ORDER BY scope.currency_code
  LOOP
    v_checkpoint:=NULL;
    EXECUTE
      'SELECT scope_key,provider,company_external_id,branch_external_id,' ||
      'warehouse_external_id,currency_code,object_type,version,cursor_ciphertext,' ||
      'pending_watermark,completed_watermark ' ||
      'FROM public.erp_sync_checkpoints WHERE organization_id=$1 AND scope_key=$2'
      INTO v_checkpoint USING v_org,v_scope.scope_key;
    GET DIAGNOSTICS v_rows=ROW_COUNT;
    IF v_rows<>1
       OR v_checkpoint.provider IS DISTINCT FROM v_provider
       OR v_checkpoint.company_external_id IS DISTINCT FROM v_binding.company_external_ref
       OR v_checkpoint.branch_external_id IS DISTINCT FROM v_binding.branch_external_ref
       OR v_checkpoint.warehouse_external_id IS NOT NULL
       OR v_checkpoint.currency_code IS DISTINCT FROM v_scope.currency_code
       OR v_checkpoint.object_type IS DISTINCT FROM 'customer_statement_entries'
       OR v_checkpoint.version IS DISTINCT FROM v_scope.checkpoint_version
       OR v_checkpoint.completed_watermark IS DISTINCT FROM v_scope.completed_watermark
       OR v_checkpoint.cursor_ciphertext IS NOT NULL
       OR v_checkpoint.pending_watermark IS NOT NULL
       OR v_checkpoint.completed_watermark IS NULL
       OR v_checkpoint.completed_watermark<v_binding.source_as_of
       OR v_checkpoint.completed_watermark<statement_timestamp()-interval '24 hours'
       OR v_checkpoint.completed_watermark>statement_timestamp() THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='an ERP customer statement currency scope is stale or incomplete; app ledger fallback is prohibited';
    END IF;

    v_receipt:=NULL;
    EXECUTE
      'SELECT completed,next_cursor_present,completed_watermark ' ||
      'FROM public.erp_sync_page_receipts ' ||
      'WHERE organization_id=$1 AND scope_key=$2 ' ||
      'ORDER BY committed_version DESC,recorded_at DESC LIMIT 1'
      INTO v_receipt USING v_org,v_scope.scope_key;
    GET DIAGNOSTICS v_rows=ROW_COUNT;
    IF v_rows<>1
       OR v_receipt.completed IS DISTINCT FROM true
       OR v_receipt.next_cursor_present IS DISTINCT FROM false
       OR v_receipt.completed_watermark IS DISTINCT FROM v_checkpoint.completed_watermark THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='the latest ERP statement page receipt is not a completed snapshot; app ledger fallback is prohibited';
    END IF;

    EXECUTE $query$
      WITH latest_outcomes AS MATERIALIZED (
        SELECT DISTINCT ON (outcome.external_id)
               outcome.external_id,outcome.fields,outcome.disposition,
               outcome.source_updated_at
          FROM public.erp_sync_page_record_outcomes outcome
          JOIN public.erp_sync_page_receipts receipt
            ON receipt.organization_id=outcome.organization_id
           AND receipt.scope_key=outcome.scope_key
           AND receipt.page_fingerprint=outcome.page_fingerprint
         WHERE outcome.organization_id=$1 AND outcome.scope_key=$2
         ORDER BY outcome.external_id,receipt.committed_version DESC,
                  receipt.recorded_at DESC,outcome.recorded_at DESC,
                  outcome.page_fingerprint DESC
      )
      SELECT count(*)::integer
        FROM latest_outcomes latest
       WHERE (
           latest.fields->>'external_customer_id' IS DISTINCT FROM $3
           OR nullif(btrim(latest.fields->>'external_customer_id'),'') IS NULL
           OR coalesce(latest.fields->>'external_customer_id','') !~ '^[A-Za-z0-9._:/-]{1,160}$'
           OR latest.disposition NOT IN ('created','updated','unchanged')
           OR latest.fields->>'currency_code' IS DISTINCT FROM $4
           OR jsonb_typeof(latest.fields->'entry_reference') IS DISTINCT FROM 'string'
           OR length(btrim(coalesce(latest.fields->>'entry_reference',''))) NOT BETWEEN 1 AND 160
           OR jsonb_typeof(latest.fields->'entry_type') IS DISTINCT FROM 'string'
           OR (latest.fields->>'entry_type') NOT IN ('invoice','payment','credit_note','debit_note','opening_balance','adjustment')
           OR jsonb_typeof(latest.fields->'entry_date') IS DISTINCT FROM 'string'
           OR (latest.fields->>'entry_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
           OR NOT pg_catalog.pg_input_is_valid(latest.fields->>'entry_date','date')
           OR jsonb_typeof(latest.fields->'debit_amount') IS DISTINCT FROM 'string'
           OR coalesce(latest.fields->>'debit_amount','') !~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
           OR jsonb_typeof(latest.fields->'credit_amount') IS DISTINCT FROM 'string'
           OR coalesce(latest.fields->>'credit_amount','') !~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
           OR (
                (CASE WHEN coalesce(latest.fields->>'debit_amount','') ~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
                      THEN (latest.fields->>'debit_amount')::numeric>0 ELSE false END)
                =
                (CASE WHEN coalesce(latest.fields->>'credit_amount','') ~ '^(0|[1-9][0-9]{0,15})([.][0-9]{1,4})?$'
                      THEN (latest.fields->>'credit_amount')::numeric>0 ELSE false END)
           )
           OR (latest.fields ? 'due_date' AND jsonb_typeof(latest.fields->'due_date')<>'null'
               AND (jsonb_typeof(latest.fields->'due_date') IS DISTINCT FROM 'string'
                    OR (latest.fields->>'due_date') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
                    OR NOT pg_catalog.pg_input_is_valid(latest.fields->>'due_date','date')))
           OR (latest.fields ? 'description' AND jsonb_typeof(latest.fields->'description') NOT IN ('string','null'))
           OR (jsonb_typeof(latest.fields->'description')='string'
               AND length(latest.fields->>'description')>500)
           OR (latest.fields ? 'source_document_number' AND jsonb_typeof(latest.fields->'source_document_number') NOT IN ('string','null'))
           OR (jsonb_typeof(latest.fields->'source_document_number')='string'
               AND length(latest.fields->>'source_document_number')>160)
         )
      $query$
      INTO v_bad_records
      USING v_org,v_scope.scope_key,v_binding.external_account_ref,v_scope.currency_code;
    IF v_bad_records>0 THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='ERP customer statement contains rejected or invalid records for this account; app ledger fallback is prohibited';
    END IF;

    EXECUTE $query$
      WITH latest_outcomes AS MATERIALIZED (
        SELECT DISTINCT ON (outcome.external_id)
               outcome.external_id,outcome.fields,outcome.disposition,
               outcome.source_updated_at
          FROM public.erp_sync_page_record_outcomes outcome
          JOIN public.erp_sync_page_receipts receipt
            ON receipt.organization_id=outcome.organization_id
           AND receipt.scope_key=outcome.scope_key
           AND receipt.page_fingerprint=outcome.page_fingerprint
         WHERE outcome.organization_id=$1 AND outcome.scope_key=$2
         ORDER BY outcome.external_id,receipt.committed_version DESC,
                  receipt.recorded_at DESC,outcome.recorded_at DESC,
                  outcome.page_fingerprint DESC
      ),
      account_entries AS MATERIALIZED (
        SELECT latest.external_id,
               latest.fields->>'entry_reference' AS entry_reference,
               (latest.fields->>'entry_date')::date AS entry_date,
               CASE WHEN latest.fields->>'due_date' IS NULL OR latest.fields->>'due_date'=''
                    THEN NULL ELSE (latest.fields->>'due_date')::date END AS due_date,
               latest.fields->>'entry_type' AS entry_type,
               (latest.fields->>'debit_amount')::numeric AS debit_amount,
               (latest.fields->>'credit_amount')::numeric AS credit_amount,
               latest.fields->>'source_document_number' AS source_document_number,
               coalesce(latest.fields->>'description','') AS description
          FROM latest_outcomes latest
         WHERE latest.fields->>'external_customer_id'=$3
           AND latest.disposition IN ('created','updated','unchanged')
      ),
      calculated AS MATERIALIZED (
        SELECT entry.*,
               sum(entry.debit_amount-entry.credit_amount) OVER (
                 ORDER BY entry.entry_date ASC,entry.entry_reference ASC,entry.external_id ASC
                 ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
               ) AS running_balance,
               row_number() OVER (
                 ORDER BY entry.entry_date DESC,entry.entry_reference DESC,entry.external_id DESC
               ) AS detail_rank
          FROM account_entries entry
      )
      SELECT pg_catalog.jsonb_build_object(
        'currency_code',$4,
        'source_as_of',$5,
        'entry_count',(SELECT count(*) FROM calculated),
        'total_debit',coalesce((SELECT sum(debit_amount) FROM calculated),0)::text,
        'total_credit',coalesce((SELECT sum(credit_amount) FROM calculated),0)::text,
        'closing_balance',coalesce((
          SELECT running_balance FROM calculated
           ORDER BY entry_date DESC,entry_reference DESC,external_id DESC LIMIT 1
        ),0)::text,
        'details_partial',(SELECT count(*)>500 FROM calculated),
        'entries',coalesce((
          SELECT jsonb_agg(pg_catalog.jsonb_build_object(
            'entry_reference',entry_reference,
            'entry_date',entry_date,
            'due_date',due_date,
            'entry_type',entry_type,
            'debit_amount',debit_amount::text,
            'credit_amount',credit_amount::text,
            'running_balance',running_balance::text,
            'source_document_number',source_document_number,
            'description',description
          ) ORDER BY entry_date DESC,entry_reference DESC,external_id DESC)
            FROM calculated WHERE detail_rank<=500
        ),'[]'::jsonb)
      )
      $query$
      INTO v_currency_statement
      USING v_org,v_scope.scope_key,v_binding.external_account_ref,
        v_scope.currency_code,v_checkpoint.completed_watermark;

    v_currencies:=v_currencies || pg_catalog.jsonb_build_array(v_currency_statement);
  END LOOP;

  v_external_statement:=pg_catalog.jsonb_build_object(
    'source_mode',v_binding.source_mode,
    'source_as_of',v_binding.source_as_of,
    'currencies',v_currencies,
    'details_limit_per_currency',500
  );
  RETURN pg_catalog.jsonb_build_object(
    'source_mode',v_binding.source_mode,
    'summary_as_of_utc',v_binding.source_as_of,
    'invoices','[]'::jsonb,
    'payments','[]'::jsonb,
    'credits','[]'::jsonb,
    'summary',NULL,
    'external_statement',v_external_statement
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_customer_account_statement() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_account_statement() TO authenticated;
COMMENT ON FUNCTION public.get_customer_account_statement() IS
  'Routes APP_ONLY customers to the internal statement. ONYX/MUTAKAMEL customers receive only their own latest accepted P4 staged statement entries, per-currency balances and completed-scope watermarks. Stale, partial, conflicted or unmapped ERP scopes fail closed; there is no APP_ONLY fallback.';

-- SOURCE: 20261128120000_inventory_expired_order_fefo_reallocation.sql
INSERT INTO public.authorization_capabilities (
  capability_key,domain,resource,action,sensitivity,scope_kind,
  approval_mode,separation_of_duties,state_requirements,legacy_operation_id,is_active
) VALUES (
  'inventory.order_reservation.reallocate','inventory','order_reservation','reallocate',
  'inventory','warehouse','none',false,
  '{"requires_reason":true,"requires_order_state":["confirmed","processing"],"fefo":true}'::jsonb,
  NULL,true
)
ON CONFLICT (capability_key) DO NOTHING;
INSERT INTO public.authorization_role_capabilities(
  role,capability_key,grant_source,valid_from,expires_at
)
SELECT
  rc.role,
  'inventory.order_reservation.reallocate',
  'RBAC-V2:EXPIRED-ORDER-FEFO-REALLOCATION:'||rc.grant_source,
  rc.valid_from,
  rc.expires_at
  FROM public.authorization_role_capabilities rc
 WHERE rc.capability_key='inventory.transfer.execute'
   AND rc.role IN ('admin','manager')
ON CONFLICT (role,capability_key) DO NOTHING;
INSERT INTO public.authorization_capabilities (
  capability_key,domain,resource,action,sensitivity,scope_kind,
  approval_mode,separation_of_duties,state_requirements,legacy_operation_id,is_active
) VALUES (
  'inventory.order_reservation.reconcile','inventory','order_reservation','reconcile',
  'inventory','warehouse','none',false,
  '{"requires_reason":true,"requires_order_state":["confirmed","processing"],"warehouse_scope_required":true}'::jsonb,
  NULL,true
)
ON CONFLICT (capability_key) DO NOTHING;
INSERT INTO public.authorization_role_capabilities(
  role,capability_key,grant_source,valid_from,expires_at
)
SELECT rc.role,'inventory.order_reservation.reconcile',
  'RBAC-V2:ORDER-RESERVATION-RECONCILE:'||rc.grant_source,rc.valid_from,rc.expires_at
  FROM public.authorization_role_capabilities rc
 WHERE rc.capability_key='inventory.order_reservation.reallocate'
   AND rc.role IN ('admin','manager')
ON CONFLICT (role,capability_key) DO NOTHING;
CREATE TABLE public.inventory_order_reservation_reallocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL
    CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  request_payload jsonb NOT NULL CHECK (pg_catalog.jsonb_typeof(request_payload)='object'),
  result jsonb NOT NULL CHECK (pg_catalog.jsonb_typeof(result)='object'),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.statement_timestamp(),
  UNIQUE (organization_id,idempotency_key)
);
GRANT ALL ON TABLE public."inventory_order_reservation_reallocations" TO service_role;
ALTER TABLE public.inventory_order_reservation_reallocations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_order_reservation_reallocations FROM PUBLIC,anon,authenticated,service_role;
COMMENT ON TABLE public.inventory_order_reservation_reallocations IS
  'Server-only idempotency ledger for moving expired order reservations to non-expired FEFO lots; movement rows remain append-only source evidence.';
CREATE TABLE public.inventory_order_reservation_reconciliations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL
    CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  request_payload jsonb NOT NULL
    CHECK (pg_catalog.jsonb_typeof(request_payload)='object'),
  result jsonb NOT NULL
    CHECK (pg_catalog.jsonb_typeof(result)='object'),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.statement_timestamp(),
  UNIQUE (organization_id,idempotency_key)
);
GRANT ALL ON TABLE public."inventory_order_reservation_reconciliations" TO service_role;
ALTER TABLE public.inventory_order_reservation_reconciliations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_order_reservation_reconciliations
  FROM PUBLIC,anon,authenticated,service_role;
COMMENT ON TABLE public.inventory_order_reservation_reconciliations IS
  'Private idempotency ledger for repairing order reservation shortages and excesses; movement rows remain immutable source evidence.';
CREATE OR REPLACE FUNCTION public.list_orders_with_expired_fefo_reservations(
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_today date:=(pg_catalog.now() AT TIME ZONE 'UTC')::date;
  v_total bigint;
  v_orders jsonb;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active admin or manager inventory authority is required for expired FEFO order worklist';
  END IF;

  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 1000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='expired FEFO worklist page must use limit 1..100 and offset 0..1000000';
  END IF;

  -- The page and total are derived from one materialized snapshot. No internal
  -- batch costs, tenant ids, customer contact details, or other private fields
  -- are returned to the operator worklist.
  WITH outstanding_expired_lots AS MATERIALIZED (
    SELECT
      o.id AS order_id,
      b.id AS batch_id,
      b.product_id,
      b.warehouse_id,
      b.batch_number,
      b.expiry_date,
      pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity
             ELSE 0 END
      )::numeric(15,3) AS reserved_quantity,
      b.quantity_reserved AS batch_reserved_quantity
    FROM public.inventory_movements im
    JOIN public.orders o
      ON o.id=im.reference_id
     AND o.organization_id=v_org
    JOIN public.inventory_batches b
      ON b.id=im.inventory_batch_id
     AND b.organization_id=v_org
     AND b.product_id=im.product_id
     AND b.warehouse_id=im.warehouse_id
    WHERE im.reference_type='order'
      AND im.movement_type IN ('reserve','release_reservation')
      AND o.status IN ('confirmed','processing')
      AND b.expiry_date IS NOT NULL
      AND b.expiry_date<v_today
      AND NOT EXISTS (
        SELECT 1 FROM public.inventory_movements sale
         WHERE sale.reference_type='order'
           AND sale.reference_id=o.id
           AND sale.movement_type='sale'
      )
    GROUP BY o.id,b.id,b.product_id,b.warehouse_id,b.batch_number,b.expiry_date,b.quantity_reserved
    HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )>0
  ),
  eligible_orders AS MATERIALIZED (
    SELECT
      o.id,
      o.order_number,
      o.status,
      o.created_at,
      pg_catalog.sum(l.reserved_quantity)::numeric(15,3) AS expired_reserved_quantity,
      pg_catalog.count(*)::integer AS expired_lot_count,
      count(DISTINCT l.product_id)::integer AS affected_product_count,
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'batch_id',l.batch_id,
          'batch_number',l.batch_number,
          'expiry_date',l.expiry_date,
          'reserved_quantity',l.reserved_quantity::text,
          'batch_reserved_quantity',l.batch_reserved_quantity::text,
          'reservation_matches_batch',l.batch_reserved_quantity IS NOT DISTINCT FROM (
            SELECT coalesce(pg_catalog.sum(active_batch_reservations.reserved_quantity),0)::numeric(15,3)
              FROM (
                SELECT pg_catalog.sum(
                  CASE WHEN reservation_movement.movement_type='reserve' THEN reservation_movement.quantity
                       WHEN reservation_movement.movement_type='release_reservation' THEN -reservation_movement.quantity
                       ELSE 0 END
                )::numeric(15,3) AS reserved_quantity
                  FROM public.inventory_movements reservation_movement
                  JOIN public.orders active_order
                    ON active_order.id=reservation_movement.reference_id
                   AND active_order.organization_id=v_org
                 WHERE reservation_movement.reference_type='order'
                   AND reservation_movement.inventory_batch_id=l.batch_id
                   AND reservation_movement.movement_type IN ('reserve','release_reservation')
                   AND active_order.status IN ('confirmed','processing')
                   AND NOT EXISTS (
                     SELECT 1 FROM public.inventory_movements sale
                      WHERE sale.reference_type='order'
                        AND sale.reference_id=active_order.id
                        AND sale.movement_type='sale'
                   )
                 GROUP BY reservation_movement.reference_id
              ) active_batch_reservations
          ) AND NOT EXISTS (
            SELECT 1
              FROM public.inventory_movements negative_movement
              JOIN public.orders negative_order
                ON negative_order.id=negative_movement.reference_id
               AND negative_order.organization_id=v_org
             WHERE negative_movement.reference_type='order'
               AND negative_movement.inventory_batch_id=l.batch_id
               AND negative_movement.movement_type IN ('reserve','release_reservation')
               AND negative_order.status IN ('confirmed','processing')
               AND NOT EXISTS (
                 SELECT 1 FROM public.inventory_movements sale
                  WHERE sale.reference_type='order'
                    AND sale.reference_id=negative_order.id
                    AND sale.movement_type='sale'
               )
             GROUP BY negative_movement.reference_id
            HAVING pg_catalog.sum(
              CASE WHEN negative_movement.movement_type='reserve' THEN negative_movement.quantity
                   WHEN negative_movement.movement_type='release_reservation' THEN -negative_movement.quantity
                   ELSE 0 END
            )<0
          ),
          'reservation_matches_balance',coalesce((
            SELECT balance.quantity_reserved IS NOT DISTINCT FROM (
              SELECT coalesce(pg_catalog.sum(active_balance_reservations.reserved_quantity),0)::numeric(15,3)
                FROM (
                  SELECT pg_catalog.sum(
                    CASE WHEN reservation_movement.movement_type='reserve' THEN reservation_movement.quantity
                         WHEN reservation_movement.movement_type='release_reservation' THEN -reservation_movement.quantity
                         ELSE 0 END
                  )::numeric(15,3) AS reserved_quantity
                    FROM public.inventory_movements reservation_movement
                    JOIN public.orders active_order
                      ON active_order.id=reservation_movement.reference_id
                     AND active_order.organization_id=v_org
                   WHERE reservation_movement.reference_type='order'
                     AND reservation_movement.product_id=l.product_id
                     AND reservation_movement.warehouse_id=l.warehouse_id
                     AND reservation_movement.movement_type IN ('reserve','release_reservation')
                     AND active_order.status IN ('confirmed','processing')
                     AND NOT EXISTS (
                       SELECT 1 FROM public.inventory_movements sale
                        WHERE sale.reference_type='order'
                          AND sale.reference_id=active_order.id
                          AND sale.movement_type='sale'
                     )
                   GROUP BY reservation_movement.reference_id
                ) active_balance_reservations
            )
              FROM public.inventory_balances balance
             WHERE balance.product_id=l.product_id AND balance.warehouse_id=l.warehouse_id
              AND NOT EXISTS (
               SELECT 1
                 FROM public.inventory_movements negative_movement
                 JOIN public.orders negative_order
                   ON negative_order.id=negative_movement.reference_id
                  AND negative_order.organization_id=v_org
                WHERE negative_movement.reference_type='order'
                  AND negative_movement.product_id=l.product_id
                  AND negative_movement.warehouse_id=l.warehouse_id
                  AND negative_movement.movement_type IN ('reserve','release_reservation')
                  AND negative_order.status IN ('confirmed','processing')
                  AND NOT EXISTS (
                    SELECT 1 FROM public.inventory_movements sale
                     WHERE sale.reference_type='order'
                       AND sale.reference_id=negative_order.id
                       AND sale.movement_type='sale'
                  )
                GROUP BY negative_movement.reference_id
               HAVING pg_catalog.sum(
                 CASE WHEN negative_movement.movement_type='reserve' THEN negative_movement.quantity
                      WHEN negative_movement.movement_type='release_reservation' THEN -negative_movement.quantity
                      ELSE 0 END
               )<0
             )
          ),false),
          'product_id',p.id,
          'item_code',p.item_code,
          'product_name',p.name,
          'warehouse_id',w.id,
          'warehouse_name',w.name,
          'replacement_available_quantity',(
            SELECT coalesce(pg_catalog.sum(replacement.quantity_on_hand-replacement.quantity_reserved),0)::numeric(15,3)::text
              FROM public.inventory_batches replacement
              JOIN public.warehouses replacement_warehouse
                ON replacement_warehouse.id=replacement.warehouse_id
               AND replacement_warehouse.organization_id=replacement.organization_id
               AND replacement_warehouse.is_active=true
             WHERE replacement.organization_id=v_org
               AND replacement.product_id=l.product_id
               AND replacement.quantity_on_hand>replacement.quantity_reserved
               AND (replacement.expiry_date IS NULL OR replacement.expiry_date>=v_today)
               AND public.current_actor_has_capability(
                 'inventory.order_reservation.reallocate',replacement.warehouse_id)
          )
        )
        ORDER BY l.expiry_date,l.product_id,l.warehouse_id,l.batch_id
      ) AS expired_lots
    FROM public.orders o
    JOIN outstanding_expired_lots l ON l.order_id=o.id
    JOIN public.products p
      ON p.id=l.product_id AND p.organization_id=v_org
    JOIN public.warehouses w
      ON w.id=l.warehouse_id AND w.organization_id=v_org
    GROUP BY o.id,o.order_number,o.status,o.created_at
    HAVING pg_catalog.bool_and(
      public.current_actor_has_capability(
        'inventory.order_reservation.reallocate',l.warehouse_id)
    )
  ),
  page_orders AS MATERIALIZED (
    SELECT *
      FROM eligible_orders
     ORDER BY created_at,id
     LIMIT p_limit
     OFFSET p_offset
  )
  SELECT
    (SELECT pg_catalog.count(*) FROM eligible_orders),
    coalesce((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'order_id',page.id,
          'order_number',page.order_number,
          'status',page.status,
          'created_at',page.created_at,
          'expired_reserved_quantity',page.expired_reserved_quantity::text,
          'expired_lot_count',page.expired_lot_count,
          'affected_product_count',page.affected_product_count,
          'expired_lots',page.expired_lots
        )
        ORDER BY page.created_at,page.id
      )
      FROM page_orders page
    ),'[]'::jsonb)
    INTO v_total,v_orders;

  RETURN pg_catalog.jsonb_build_object(
    'orders',v_orders,
    'total',v_total,
    'limit',p_limit,
    'offset',p_offset,
    'has_more',v_total>(p_offset::bigint+p_limit::bigint),
    'as_of',pg_catalog.statement_timestamp()
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_orders_with_expired_fefo_reservations(integer,integer)
  FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.list_orders_with_expired_fefo_reservations(integer,integer)
  TO authenticated;
COMMENT ON FUNCTION public.list_orders_with_expired_fefo_reservations(integer,integer) IS
  'Manager/admin work queue for confirmed/processing orders with positive net reservations in expired FEFO batches; returns only scoped safe batch facts and in-date replacement availability from one statement snapshot.';
CREATE OR REPLACE FUNCTION public.list_orders_with_incomplete_inventory_reservations(
  p_limit integer DEFAULT 50,p_offset integer DEFAULT 0
)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid; v_today date:=(pg_catalog.now() AT TIME ZONE 'UTC')::date;
 v_total bigint; v_orders jsonb;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p JOIN public.organizations o
   ON o.id=p.organization_id AND o.is_active=true
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
    OR NOT EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active admin or manager inventory authority is required';
 END IF;
 IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 1000000 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='incomplete reservation page must use limit 1..100 and offset 0..1000000';
 END IF;
 WITH ordered AS MATERIALIZED (
  SELECT o.id order_id,o.order_number,o.status,o.created_at,oi.product_id,pg_catalog.sum(oi.quantity)::numeric(15,3) ordered_qty
   FROM public.orders o JOIN public.order_items oi ON oi.order_id=o.id
  WHERE o.organization_id=v_org AND o.status IN ('confirmed','processing')
    AND NOT EXISTS(SELECT 1 FROM public.inventory_movements s WHERE s.reference_type='order' AND s.reference_id=o.id AND s.movement_type='sale')
  GROUP BY o.id,o.order_number,o.status,o.created_at,oi.product_id
 ),
 net AS MATERIALIZED (
  SELECT im.reference_id order_id,im.product_id,
    pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) reserved_qty
   FROM public.inventory_movements im JOIN public.orders o ON o.id=im.reference_id AND o.organization_id=v_org
  WHERE im.reference_type='order' AND im.movement_type IN ('reserve','release_reservation')
    AND o.status IN ('confirmed','processing')
    AND NOT EXISTS(SELECT 1 FROM public.inventory_movements s WHERE s.reference_type='order' AND s.reference_id=o.id AND s.movement_type='sale')
  GROUP BY im.reference_id,im.product_id
 ),
 gaps AS MATERIALIZED (
  SELECT x.*,coalesce(n.reserved_qty,0)::numeric(15,3) reserved_qty,
    greatest(x.ordered_qty-coalesce(n.reserved_qty,0),0)::numeric(15,3) missing_qty,
    greatest(coalesce(n.reserved_qty,0)-x.ordered_qty,0)::numeric(15,3) excess_qty
   FROM ordered x LEFT JOIN net n ON n.order_id=x.order_id AND n.product_id=x.product_id
  WHERE x.ordered_qty IS DISTINCT FROM coalesce(n.reserved_qty,0)
 ),
 expired AS MATERIALIZED (
  SELECT DISTINCT im.reference_id order_id
   FROM public.inventory_movements im JOIN public.orders o ON o.id=im.reference_id AND o.organization_id=v_org
   JOIN public.inventory_batches b ON b.id=im.inventory_batch_id AND b.organization_id=v_org
  WHERE im.reference_type='order' AND im.movement_type IN ('reserve','release_reservation')
    AND o.status IN ('confirmed','processing') AND b.expiry_date IS NOT NULL AND b.expiry_date<v_today
  GROUP BY im.reference_id,b.id,b.expiry_date
  HAVING pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)>0
 ),
 grouped AS MATERIALIZED (
  SELECT g.order_id,g.order_number,g.status,g.created_at,
   pg_catalog.sum(g.ordered_qty)::numeric(15,3) ordered_quantity,
   pg_catalog.sum(g.reserved_qty)::numeric(15,3) reserved_quantity,
   pg_catalog.sum(g.missing_qty)::numeric(15,3) missing_quantity,
   pg_catalog.sum(g.excess_qty)::numeric(15,3) excess_quantity,
   pg_catalog.bool_or(g.missing_qty>0) has_shortage,
   pg_catalog.bool_or(g.excess_qty>0) has_excess,
   pg_catalog.count(*)::integer affected_product_count,
   (e.order_id IS NOT NULL) requires_expired_reallocation,
   pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'product_id',g.product_id,'item_code',p.item_code,'product_name',p.name,
    'ordered_quantity',g.ordered_qty::text,'reserved_quantity',g.reserved_qty::text,
    'missing_quantity',g.missing_qty::text,'excess_quantity',g.excess_qty::text,
    'reservation_status',CASE WHEN g.missing_qty>0 THEN 'short' WHEN g.excess_qty>0 THEN 'excess' ELSE 'matched' END,
    'reservation_batch_ledger_matches',
    NOT EXISTS(
      SELECT 1 FROM public.inventory_movements unbatched
       JOIN public.orders active_order
         ON active_order.id=unbatched.reference_id AND active_order.organization_id=v_org
       WHERE unbatched.reference_type='order' AND unbatched.product_id=g.product_id
         AND unbatched.movement_type='reserve' AND unbatched.inventory_batch_id IS NULL
         AND active_order.status IN ('confirmed','processing')
         AND NOT EXISTS(SELECT 1 FROM public.inventory_movements sale
           WHERE sale.reference_type='order' AND sale.reference_id=active_order.id AND sale.movement_type='sale')
    )
    AND NOT EXISTS(
      SELECT 1 FROM public.inventory_batches batch
       WHERE batch.organization_id=v_org AND batch.product_id=g.product_id
         AND batch.quantity_reserved IS DISTINCT FROM coalesce((
           SELECT pg_catalog.sum(active_batch_reservations.reserved_quantity)
             FROM (
               SELECT pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity
                 WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) reserved_quantity
                 FROM public.inventory_movements im JOIN public.orders ao
                   ON ao.id=im.reference_id AND ao.organization_id=v_org
                WHERE im.reference_type='order' AND im.inventory_batch_id=batch.id
                  AND im.movement_type IN ('reserve','release_reservation')
                  AND ao.status IN ('confirmed','processing')
                  AND NOT EXISTS(SELECT 1 FROM public.inventory_movements sale
                    WHERE sale.reference_type='order' AND sale.reference_id=ao.id AND sale.movement_type='sale')
                GROUP BY im.reference_id
             ) active_batch_reservations
         ),0)
    )
    AND NOT EXISTS (
      SELECT 1
        FROM public.inventory_movements negative_movement
        JOIN public.orders negative_order
          ON negative_order.id=negative_movement.reference_id
         AND negative_order.organization_id=v_org
       WHERE negative_movement.reference_type='order'
         AND negative_movement.product_id=g.product_id
         AND negative_movement.movement_type IN ('reserve','release_reservation')
         AND negative_order.status IN ('confirmed','processing')
         AND NOT EXISTS (
           SELECT 1 FROM public.inventory_movements sale
            WHERE sale.reference_type='order'
              AND sale.reference_id=negative_order.id
              AND sale.movement_type='sale'
         )
       GROUP BY negative_movement.reference_id,negative_movement.inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN negative_movement.movement_type='reserve' THEN negative_movement.quantity
             WHEN negative_movement.movement_type='release_reservation' THEN -negative_movement.quantity
             ELSE 0 END
      )<0
    ),
    'reservation_balance_ledger_matches',
    NOT EXISTS(
      SELECT 1
        FROM (
          SELECT active_by_order.warehouse_id
            FROM (
              SELECT unbatched_ledger.warehouse_id,unbatched_ledger.reference_id,
                     pg_catalog.sum(CASE WHEN unbatched_ledger.movement_type='reserve' THEN unbatched_ledger.quantity
                       WHEN unbatched_ledger.movement_type='release_reservation' THEN -unbatched_ledger.quantity
                       ELSE 0 END)::numeric(15,3) AS reserved_quantity
                FROM public.inventory_movements unbatched_ledger
                JOIN public.orders active_order
                  ON active_order.id=unbatched_ledger.reference_id AND active_order.organization_id=v_org
                JOIN public.warehouses active_warehouse
                  ON active_warehouse.id=unbatched_ledger.warehouse_id AND active_warehouse.organization_id=v_org
               WHERE unbatched_ledger.reference_type='order'
                 AND unbatched_ledger.product_id=g.product_id
                 AND unbatched_ledger.movement_type IN ('reserve','release_reservation')
                 AND active_order.status IN ('confirmed','processing')
                 AND NOT EXISTS(SELECT 1 FROM public.inventory_movements sale
                   WHERE sale.reference_type='order' AND sale.reference_id=active_order.id AND sale.movement_type='sale')
               GROUP BY unbatched_ledger.warehouse_id,unbatched_ledger.reference_id
            ) active_by_order
           GROUP BY active_by_order.warehouse_id
        ) active_warehouses
       WHERE NOT EXISTS(
         SELECT 1 FROM public.inventory_balances present
          JOIN public.warehouses present_warehouse
            ON present_warehouse.id=present.warehouse_id AND present_warehouse.organization_id=v_org
          WHERE present.product_id=g.product_id
            AND present.warehouse_id=active_warehouses.warehouse_id
       )
    )
    AND NOT EXISTS(
      SELECT 1 FROM public.inventory_balances balance
       JOIN public.warehouses balance_warehouse
         ON balance_warehouse.id=balance.warehouse_id AND balance_warehouse.organization_id=v_org
       WHERE balance.product_id=g.product_id
         AND balance.quantity_reserved IS DISTINCT FROM coalesce((
           SELECT pg_catalog.sum(active_balance_reservations.reserved_quantity)
             FROM (
               SELECT pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity
                 WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) reserved_quantity
                 FROM public.inventory_movements im JOIN public.orders ao
                   ON ao.id=im.reference_id AND ao.organization_id=v_org
                WHERE im.reference_type='order' AND im.product_id=balance.product_id
                  AND im.warehouse_id=balance.warehouse_id
                  AND im.movement_type IN ('reserve','release_reservation')
                  AND ao.status IN ('confirmed','processing')
                  AND NOT EXISTS(SELECT 1 FROM public.inventory_movements sale
                    WHERE sale.reference_type='order' AND sale.reference_id=ao.id AND sale.movement_type='sale')
                GROUP BY im.reference_id
             ) active_balance_reservations
         ),0)
    )
    AND NOT EXISTS (
      SELECT 1
        FROM public.inventory_movements negative_movement
        JOIN public.orders negative_order
          ON negative_order.id=negative_movement.reference_id
         AND negative_order.organization_id=v_org
       WHERE negative_movement.reference_type='order'
         AND negative_movement.product_id=g.product_id
         AND negative_movement.movement_type IN ('reserve','release_reservation')
         AND negative_order.status IN ('confirmed','processing')
         AND NOT EXISTS (
           SELECT 1 FROM public.inventory_movements sale
            WHERE sale.reference_type='order'
              AND sale.reference_id=negative_order.id
              AND sale.movement_type='sale'
         )
       GROUP BY negative_movement.reference_id,negative_movement.warehouse_id
      HAVING pg_catalog.sum(
        CASE WHEN negative_movement.movement_type='reserve' THEN negative_movement.quantity
             WHEN negative_movement.movement_type='release_reservation' THEN -negative_movement.quantity
             ELSE 0 END
      )<0
    ),
    'replacement_available_quantity',(
      SELECT coalesce(pg_catalog.sum(b.quantity_on_hand-b.quantity_reserved),0)::numeric(15,3)::text
       FROM public.inventory_batches b JOIN public.warehouses w ON w.id=b.warehouse_id AND w.organization_id=v_org AND w.is_active=true
      WHERE b.organization_id=v_org AND b.product_id=g.product_id AND b.quantity_on_hand>b.quantity_reserved
        AND (b.expiry_date IS NULL OR b.expiry_date>=v_today)
        AND public.current_actor_has_capability('inventory.order_reservation.reconcile',b.warehouse_id)
    )
   ) ORDER BY p.item_code,p.id) lines
  FROM gaps g JOIN public.products p ON p.id=g.product_id AND p.organization_id=v_org
  LEFT JOIN expired e ON e.order_id=g.order_id
  GROUP BY g.order_id,g.order_number,g.status,g.created_at,e.order_id
  HAVING NOT EXISTS (
    SELECT 1 FROM (
      SELECT im.warehouse_id
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=g.order_id
         AND im.movement_type IN ('reserve','release_reservation')
       GROUP BY im.warehouse_id,im.inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
      )<>0
    ) outstanding_source
    WHERE outstanding_source.warehouse_id IS NULL
       OR NOT coalesce(public.current_actor_has_capability(
            'inventory.order_reservation.reconcile',outstanding_source.warehouse_id
          ),false)
  )
 ),
 page AS MATERIALIZED (SELECT * FROM grouped ORDER BY created_at,order_id LIMIT p_limit OFFSET p_offset)
 SELECT (SELECT pg_catalog.count(*) FROM grouped),
  coalesce((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
   'order_id',x.order_id,'order_number',x.order_number,'status',x.status,'created_at',x.created_at,
   'ordered_quantity',x.ordered_quantity::text,'reserved_quantity',x.reserved_quantity::text,
   'missing_quantity',x.missing_quantity::text,'excess_quantity',x.excess_quantity::text,
   'has_shortage',x.has_shortage,'has_excess',x.has_excess,
   'affected_product_count',x.affected_product_count,
   'requires_expired_reallocation',x.requires_expired_reallocation,'lines',x.lines
  ) ORDER BY x.created_at,x.order_id) FROM page x),'[]'::jsonb)
 INTO v_total,v_orders;
 RETURN pg_catalog.jsonb_build_object('orders',v_orders,'total',v_total,'limit',p_limit,'offset',p_offset,
  'has_more',v_total>(p_offset::bigint+p_limit),'as_of',pg_catalog.statement_timestamp());
END;
$function$;
REVOKE ALL ON FUNCTION public.list_orders_with_incomplete_inventory_reservations(integer,integer) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.list_orders_with_incomplete_inventory_reservations(integer,integer) TO authenticated;
COMMENT ON FUNCTION public.list_orders_with_incomplete_inventory_reservations(integer,integer) IS
 'Manager/admin work queue for confirmed/processing orders with under- or over-reserved products; includes exact variance, safe FEFO availability and expiry prerequisite.';
CREATE OR REPLACE FUNCTION public.reconcile_incomplete_order_reservations(
 p_order_id uuid,p_idempotency_key text,p_reason text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_actor uuid:=public.current_profile_id(); v_org uuid; v_order public.orders%ROWTYPE;
 v_existing public.inventory_order_reservation_reconciliations%ROWTYPE;
 v_key text:=pg_catalog.btrim(coalesce(p_idempotency_key,'')); v_reason text:=nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
 v_payload jsonb; v_products uuid[]:=ARRAY[]::uuid[]; v_product uuid;
 v_ordered numeric(15,3); v_reserved numeric(15,3); v_missing numeric(15,3); v_left numeric(15,3);
 v_take numeric(15,3); v_after numeric(15,3); v_lot record; v_today date:=(pg_catalog.now() AT TIME ZONE 'UTC')::date;
 v_allocations jsonb:='[]'::jsonb; v_total numeric(15,3):=0; v_lot_count integer:=0;
 v_has_excess boolean:=false;
 v_result jsonb; v_id uuid;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
    OR NOT EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active admin or manager inventory authority is required';
 END IF;
 IF p_order_id IS NULL OR v_key !~ '^[A-Za-z0-9_-]{16,128}$' OR v_reason IS NULL OR pg_catalog.char_length(v_reason)>500 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='order id, valid idempotency key and reason of 1..500 characters are required';
 END IF;
 SELECT o.* INTO v_order FROM public.orders o WHERE o.id=p_order_id AND o.organization_id=v_org;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='order was not found in the active organization'; END IF;
  -- Lock all outstanding source warehouse assignment rows before idempotency.
  -- Batch grouping prevents offsetting lot ledgers hiding a protected source.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor
     AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT im.warehouse_id
         FROM public.inventory_movements im
        WHERE im.reference_type='order' AND im.reference_id=v_order.id
          AND im.movement_type IN ('reserve','release_reservation')
        GROUP BY im.warehouse_id,im.inventory_batch_id
       HAVING pg_catalog.sum(
         CASE WHEN im.movement_type='reserve' THEN im.quantity
              WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
       )<>0
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;

  IF EXISTS (
    SELECT 1 FROM (
      SELECT im.warehouse_id
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=v_order.id
         AND im.movement_type IN ('reserve','release_reservation')
       GROUP BY im.warehouse_id,im.inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
      )<>0
    ) outstanding_source
    WHERE outstanding_source.warehouse_id IS NULL
       OR NOT coalesce(public.current_actor_has_capability(
            'inventory.order_reservation.reconcile',outstanding_source.warehouse_id
          ),false)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse-scoped reservation reconciliation authority is required for every outstanding source warehouse';
  END IF;

 v_payload:=pg_catalog.jsonb_build_object('operation','reconcile_missing','order_id',p_order_id,'reason',v_reason);
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':order-reservation-reconcile:'||v_key,0));
 SELECT x.* INTO v_existing FROM public.inventory_order_reservation_reconciliations x
  WHERE x.organization_id=v_org AND x.idempotency_key=v_key FOR UPDATE;
 IF FOUND THEN
  IF v_existing.request_payload IS DISTINCT FROM v_payload THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reservation reconciliation idempotency payload conflict';
  END IF;
  -- Replays can disclose allocation details after original movements settle.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT (allocation.value->>'warehouse_id')::uuid
         FROM pg_catalog.jsonb_array_elements(
           coalesce(v_existing.result->'allocations','[]'::jsonb)
         ) AS allocation(value)
        WHERE jsonb_typeof(allocation.value->'warehouse_id')='string'
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;
  IF EXISTS (
    SELECT 1
      FROM pg_catalog.jsonb_array_elements(
        coalesce(v_existing.result->'allocations','[]'::jsonb)
      ) AS allocation(value)
     WHERE jsonb_typeof(allocation.value->'warehouse_id') IS DISTINCT FROM 'string'
        OR NOT coalesce(public.current_actor_has_capability(
             'inventory.order_reservation.reconcile',
             (allocation.value->>'warehouse_id')::uuid
           ),false)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse-scoped reservation reconciliation authority is required to replay this result';
  END IF;

  RETURN v_existing.result||pg_catalog.jsonb_build_object('idempotent_replay',true);
 END IF;

 SELECT o.* INTO v_order FROM public.orders o WHERE o.id=p_order_id AND o.organization_id=v_org FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='order was not found in the active organization'; END IF;
 -- Recheck scope after locking the order and retain warehouse-row locks to commit.
  -- Lock all outstanding source warehouse assignment rows before idempotency.
  -- Batch grouping prevents offsetting lot ledgers hiding a protected source.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor
     AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT im.warehouse_id
         FROM public.inventory_movements im
        WHERE im.reference_type='order' AND im.reference_id=v_order.id
          AND im.movement_type IN ('reserve','release_reservation')
        GROUP BY im.warehouse_id,im.inventory_batch_id
       HAVING pg_catalog.sum(
         CASE WHEN im.movement_type='reserve' THEN im.quantity
              WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
       )<>0
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;

  IF EXISTS (
    SELECT 1 FROM (
      SELECT im.warehouse_id
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=v_order.id
         AND im.movement_type IN ('reserve','release_reservation')
       GROUP BY im.warehouse_id,im.inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
      )<>0
    ) outstanding_source
    WHERE outstanding_source.warehouse_id IS NULL
       OR NOT coalesce(public.current_actor_has_capability(
            'inventory.order_reservation.reconcile',outstanding_source.warehouse_id
          ),false)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse-scoped reservation reconciliation authority is required for every outstanding source warehouse';
  END IF;

 IF v_order.status NOT IN ('confirmed','processing') THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='only confirmed or processing orders can reconcile reservations';
 END IF;
 IF EXISTS(SELECT 1 FROM public.inventory_movements im WHERE im.reference_type='order' AND im.reference_id=v_order.id AND im.movement_type='sale') THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='orders with a sale movement cannot reconcile reservations';
 END IF;
 IF EXISTS(SELECT 1 FROM public.inventory_movements im WHERE im.reference_type='order' AND im.reference_id=v_order.id AND im.movement_type='reserve' AND im.inventory_batch_id IS NULL) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order reservations have no batch lineage and cannot be reconciled safely';
 END IF;
 IF EXISTS(
  SELECT 1 FROM (
   SELECT im.inventory_batch_id,pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END) qty
    FROM public.inventory_movements im WHERE im.reference_type='order' AND im.reference_id=v_order.id
      AND im.movement_type IN ('reserve','release_reservation') AND im.inventory_batch_id IS NOT NULL
   GROUP BY im.inventory_batch_id
   HAVING pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)>0
  ) x JOIN public.inventory_batches b ON b.id=x.inventory_batch_id
  WHERE b.expiry_date IS NOT NULL AND b.expiry_date<v_today
 ) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='expired reservations require FEFO reallocation before missing stock reconciliation';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.order_items oi WHERE oi.order_id=v_order.id)
    OR EXISTS(SELECT 1 FROM public.order_items oi WHERE oi.order_id=v_order.id AND oi.product_id IS NULL) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order must contain linked product lines to reconcile reservations';
 END IF;
 IF EXISTS(
  WITH ordered AS(SELECT oi.product_id,pg_catalog.sum(oi.quantity)::numeric(15,3) qty FROM public.order_items oi WHERE oi.order_id=v_order.id GROUP BY oi.product_id),
  net AS(SELECT im.product_id,pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) qty
   FROM public.inventory_movements im WHERE im.reference_type='order' AND im.reference_id=v_order.id AND im.movement_type IN ('reserve','release_reservation') GROUP BY im.product_id)
  SELECT 1 FROM net n LEFT JOIN ordered o ON o.product_id=n.product_id WHERE o.product_id IS NULL OR n.qty<0
 ) THEN
  RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='reservation movement ledger is negative or references an unlinked ordered product';
 END IF;
 SELECT coalesce(pg_catalog.array_agg(DISTINCT oi.product_id ORDER BY oi.product_id),ARRAY[]::uuid[])
  INTO v_products FROM public.order_items oi WHERE oi.order_id=v_order.id;

 FOREACH v_product IN ARRAY v_products LOOP
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':inventory-batch-reservation:'||v_product::text,0));
  PERFORM ib.id FROM public.inventory_balances ib JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org AND w.is_active=true
   WHERE ib.product_id=v_product ORDER BY ib.warehouse_id FOR UPDATE OF ib;
  PERFORM b.id FROM public.inventory_batches b WHERE b.organization_id=v_org AND b.product_id=v_product
   ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.warehouse_id,b.id FOR UPDATE OF b;

  IF EXISTS (
    SELECT 1
      FROM public.inventory_movements im
      JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
     WHERE im.reference_type='order'
       AND im.product_id=v_product
       AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS (
         SELECT 1 FROM public.inventory_movements sale
          WHERE sale.reference_type='order' AND sale.reference_id=ao.id AND sale.movement_type='sale'
       )
     GROUP BY im.reference_id,im.inventory_batch_id
    HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )<0
  ) OR EXISTS (
    SELECT 1
      FROM public.inventory_movements im
      JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
     WHERE im.reference_type='order'
       AND im.product_id=v_product
       AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS (
         SELECT 1 FROM public.inventory_movements sale
          WHERE sale.reference_type='order' AND sale.reference_id=ao.id AND sale.movement_type='sale'
       )
     GROUP BY im.reference_id,im.warehouse_id
    HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )<0
  ) THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='negative active order reservation movement ledger; repair refused';
  END IF;

  IF EXISTS(
   SELECT 1 FROM public.inventory_batches b WHERE b.organization_id=v_org AND b.product_id=v_product
    AND b.quantity_reserved IS DISTINCT FROM coalesce((
     SELECT pg_catalog.sum(x.qty) FROM (
      SELECT pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) qty
       FROM public.inventory_movements im JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
      WHERE im.reference_type='order' AND im.inventory_batch_id=b.id AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS(SELECT 1 FROM public.inventory_movements s WHERE s.reference_type='order' AND s.reference_id=ao.id AND s.movement_type='sale')
     ) x
    ),0)
  ) THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='batch reserved quantity differs from active order movement ledger'; END IF;

  IF EXISTS(
   SELECT 1 FROM public.inventory_balances ib JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org
   WHERE ib.product_id=v_product AND ib.quantity_reserved IS DISTINCT FROM coalesce((
    SELECT pg_catalog.sum(x.qty) FROM (
     SELECT pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) qty
      FROM public.inventory_movements im JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
     WHERE im.reference_type='order' AND im.product_id=ib.product_id AND im.warehouse_id=ib.warehouse_id
       AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS(SELECT 1 FROM public.inventory_movements s WHERE s.reference_type='order' AND s.reference_id=ao.id AND s.movement_type='sale')
    ) x
   ),0)
  ) THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='aggregate reserved quantity differs from active order movement ledger'; END IF;

  SELECT coalesce(pg_catalog.sum(oi.quantity),0)::numeric(15,3) INTO v_ordered FROM public.order_items oi WHERE oi.order_id=v_order.id AND oi.product_id=v_product;
  SELECT coalesce(pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END),0)::numeric(15,3)
   INTO v_reserved FROM public.inventory_movements im
  WHERE im.reference_type='order' AND im.reference_id=v_order.id AND im.product_id=v_product AND im.movement_type IN ('reserve','release_reservation');
  IF v_reserved>v_ordered THEN v_has_excess:=true; END IF;
  v_missing:=greatest(v_ordered-v_reserved,0);
  v_left:=v_missing;
  -- Lock every eligible replacement warehouse assignment until commit.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT b.warehouse_id
         FROM public.inventory_batches b
         JOIN public.warehouses w ON w.id=b.warehouse_id AND w.organization_id=v_org AND w.is_active=true
        WHERE b.organization_id=v_org AND b.product_id=v_product
          AND b.quantity_on_hand>b.quantity_reserved
          AND (b.expiry_date IS NULL OR b.expiry_date>=v_today)
          AND public.current_actor_has_capability('inventory.order_reservation.reconcile',b.warehouse_id)
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;
  FOR v_lot IN
   SELECT b.id batch_id,b.product_id,b.warehouse_id,b.quantity_on_hand,b.quantity_reserved,ib.id balance_id
    FROM public.inventory_batches b JOIN public.inventory_balances ib ON ib.product_id=b.product_id AND ib.warehouse_id=b.warehouse_id
    JOIN public.warehouses w ON w.id=b.warehouse_id AND w.organization_id=v_org AND w.is_active=true
   WHERE b.organization_id=v_org AND b.product_id=v_product AND b.quantity_on_hand>b.quantity_reserved
     AND (b.expiry_date IS NULL OR b.expiry_date>=v_today)
     AND public.current_actor_has_capability('inventory.order_reservation.reconcile',b.warehouse_id)
   ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.warehouse_id,b.id
   FOR UPDATE OF b,ib
  LOOP
   EXIT WHEN v_left<=0;
   v_take:=LEAST(v_left,v_lot.quantity_on_hand-v_lot.quantity_reserved);
   IF v_take<=0 THEN CONTINUE; END IF;
   UPDATE public.inventory_batches
      SET quantity_reserved=quantity_reserved+v_take
    WHERE id=v_lot.batch_id
      AND quantity_on_hand>=quantity_reserved+v_take
      AND quantity_reserved>=0;
   IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='replacement batch availability changed during reservation reconciliation';
   END IF;
   UPDATE public.inventory_balances
      SET quantity_reserved=quantity_reserved+v_take,
          last_movement_at=pg_catalog.statement_timestamp(),
          updated_at=pg_catalog.statement_timestamp()
    WHERE id=v_lot.balance_id
      AND quantity_available>=v_take
    RETURNING quantity_available INTO v_after;
   IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='aggregate stock availability changed during reservation reconciliation';
   END IF;
   INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
    VALUES(v_lot.product_id,v_lot.warehouse_id,'reserve',v_take,v_after,'order',v_order.id,'استكمال الحجز الناقص للطلب حسب FEFO: '||v_reason,v_actor,v_lot.batch_id);
   v_allocations:=v_allocations||pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object('batch_id',v_lot.batch_id,'product_id',v_lot.product_id,'warehouse_id',v_lot.warehouse_id,'quantity',v_take));
   v_lot_count:=v_lot_count+1; v_left:=v_left-v_take;
  END LOOP;
  IF v_left>0 THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='insufficient non-expired FEFO stock to complete order reservation; no changes were committed'; END IF;
  v_total:=v_total+v_missing;
 END LOOP;

 v_result:=pg_catalog.jsonb_build_object('order_id',v_order.id,
  'reconciliation_status',CASE WHEN v_total>0 THEN 'reconciled'
    WHEN v_has_excess THEN 'no_shortage_to_fill' ELSE 'already_complete' END,
  'reconciled_quantity',v_total,'allocation_lot_count',v_lot_count,'allocations',v_allocations,'idempotent_replay',false);
 INSERT INTO public.inventory_order_reservation_reconciliations(organization_id,order_id,idempotency_key,request_payload,result,created_by)
  VALUES(v_org,v_order.id,v_key,v_payload,v_result,v_actor) RETURNING id INTO v_id;
 v_result:=v_result||pg_catalog.jsonb_build_object('reconciliation_id',v_id);
 UPDATE public.inventory_order_reservation_reconciliations SET result=v_result WHERE id=v_id;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'inventory.order_reservation.reconciled','order_reservation_reconciliation',v_id,
   pg_catalog.jsonb_build_object('order_id',v_order.id),v_result||pg_catalog.jsonb_build_object('reason',v_reason,'idempotency_key',v_key));
 RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.reconcile_incomplete_order_reservations(uuid,text,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.reconcile_incomplete_order_reservations(uuid,text,text) TO authenticated;
COMMENT ON FUNCTION public.reconcile_incomplete_order_reservations(uuid,text,text) IS
 'Manager/admin-only atomic FEFO repair that reserves only the missing order quantity; refuses expiry, ledger drift and insufficient stock.';
CREATE OR REPLACE FUNCTION public.release_excess_order_reservations(
 p_order_id uuid,p_idempotency_key text,p_reason text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_actor uuid:=public.current_profile_id(); v_org uuid; v_order public.orders%ROWTYPE;
 v_existing public.inventory_order_reservation_reconciliations%ROWTYPE;
 v_key text:=pg_catalog.btrim(coalesce(p_idempotency_key,'')); v_reason text:=nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
 v_payload jsonb; v_products uuid[]:=ARRAY[]::uuid[]; v_product uuid;
 v_ordered numeric(15,3); v_reserved numeric(15,3); v_excess numeric(15,3); v_left numeric(15,3);
 v_take numeric(15,3); v_after numeric(15,3); v_lot record;
 v_released numeric(15,3):=0; v_lot_count integer:=0; v_allocations jsonb:='[]'::jsonb;
 v_has_shortage boolean:=false;
 v_result jsonb; v_id uuid;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p
  JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
    OR NOT EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active admin or manager inventory authority is required';
 END IF;
 IF p_order_id IS NULL OR v_key !~ '^[A-Za-z0-9_-]{16,128}$'
    OR v_reason IS NULL OR pg_catalog.char_length(v_reason)>500 THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='order id, valid idempotency key and reason of 1..500 characters are required';
 END IF;
 SELECT o.* INTO v_order FROM public.orders o WHERE o.id=p_order_id AND o.organization_id=v_org;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='order was not found in the active organization'; END IF;
  -- Lock all outstanding source warehouse assignment rows before idempotency.
  -- Batch grouping prevents offsetting lot ledgers hiding a protected source.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor
     AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT im.warehouse_id
         FROM public.inventory_movements im
        WHERE im.reference_type='order' AND im.reference_id=v_order.id
          AND im.movement_type IN ('reserve','release_reservation')
        GROUP BY im.warehouse_id,im.inventory_batch_id
       HAVING pg_catalog.sum(
         CASE WHEN im.movement_type='reserve' THEN im.quantity
              WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
       )<>0
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;

  IF EXISTS (
    SELECT 1 FROM (
      SELECT im.warehouse_id
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=v_order.id
         AND im.movement_type IN ('reserve','release_reservation')
       GROUP BY im.warehouse_id,im.inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
      )<>0
    ) outstanding_source
    WHERE outstanding_source.warehouse_id IS NULL
       OR NOT coalesce(public.current_actor_has_capability(
            'inventory.order_reservation.reconcile',outstanding_source.warehouse_id
          ),false)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse-scoped reservation reconciliation authority is required for every outstanding source warehouse';
  END IF;

 v_payload:=pg_catalog.jsonb_build_object('operation','release_excess','order_id',p_order_id,'reason',v_reason);
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':order-reservation-reconcile:'||v_key,0));
 SELECT x.* INTO v_existing FROM public.inventory_order_reservation_reconciliations x
  WHERE x.organization_id=v_org AND x.idempotency_key=v_key FOR UPDATE;
 IF FOUND THEN
  IF v_existing.request_payload IS DISTINCT FROM v_payload THEN
   RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='excess reservation release idempotency payload conflict';
  END IF;
  -- Replays can disclose allocation details after original movements settle.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT (allocation.value->>'warehouse_id')::uuid
         FROM pg_catalog.jsonb_array_elements(
           coalesce(v_existing.result->'allocations','[]'::jsonb)
         ) AS allocation(value)
        WHERE jsonb_typeof(allocation.value->'warehouse_id')='string'
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;
  IF EXISTS (
    SELECT 1
      FROM pg_catalog.jsonb_array_elements(
        coalesce(v_existing.result->'allocations','[]'::jsonb)
      ) AS allocation(value)
     WHERE jsonb_typeof(allocation.value->'warehouse_id') IS DISTINCT FROM 'string'
        OR NOT coalesce(public.current_actor_has_capability(
             'inventory.order_reservation.reconcile',
             (allocation.value->>'warehouse_id')::uuid
           ),false)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse-scoped reservation reconciliation authority is required to replay this result';
  END IF;

  RETURN v_existing.result||pg_catalog.jsonb_build_object('idempotent_replay',true);
 END IF;

 SELECT o.* INTO v_order FROM public.orders o WHERE o.id=p_order_id AND o.organization_id=v_org FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='order was not found in the active organization'; END IF;
 -- Recheck scope after locking the order and retain warehouse-row locks to commit.
  -- Lock all outstanding source warehouse assignment rows before idempotency.
  -- Batch grouping prevents offsetting lot ledgers hiding a protected source.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor
     AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT im.warehouse_id
         FROM public.inventory_movements im
        WHERE im.reference_type='order' AND im.reference_id=v_order.id
          AND im.movement_type IN ('reserve','release_reservation')
        GROUP BY im.warehouse_id,im.inventory_batch_id
       HAVING pg_catalog.sum(
         CASE WHEN im.movement_type='reserve' THEN im.quantity
              WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
       )<>0
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;

  IF EXISTS (
    SELECT 1 FROM (
      SELECT im.warehouse_id
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=v_order.id
         AND im.movement_type IN ('reserve','release_reservation')
       GROUP BY im.warehouse_id,im.inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END
      )<>0
    ) outstanding_source
    WHERE outstanding_source.warehouse_id IS NULL
       OR NOT coalesce(public.current_actor_has_capability(
            'inventory.order_reservation.reconcile',outstanding_source.warehouse_id
          ),false)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse-scoped reservation reconciliation authority is required for every outstanding source warehouse';
  END IF;

 IF v_order.status NOT IN ('confirmed','processing') THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='only confirmed or processing orders can release excess reservations';
 END IF;
 IF EXISTS(SELECT 1 FROM public.inventory_movements im WHERE im.reference_type='order' AND im.reference_id=v_order.id AND im.movement_type='sale') THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='orders with a sale movement cannot release reservations';
 END IF;
 IF EXISTS(SELECT 1 FROM public.inventory_movements im WHERE im.reference_type='order' AND im.reference_id=v_order.id
   AND im.movement_type='reserve' AND im.inventory_batch_id IS NULL) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order reservations have no batch lineage and cannot be safely reconciled';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.order_items oi WHERE oi.order_id=v_order.id)
    OR EXISTS(SELECT 1 FROM public.order_items oi WHERE oi.order_id=v_order.id AND oi.product_id IS NULL) THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order must contain linked product lines to release excess reservations';
 END IF;
 IF EXISTS(
  WITH ordered AS(SELECT oi.product_id,pg_catalog.sum(oi.quantity)::numeric(15,3) qty
   FROM public.order_items oi WHERE oi.order_id=v_order.id GROUP BY oi.product_id),
  net AS(SELECT im.product_id,pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity
   WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) qty
   FROM public.inventory_movements im WHERE im.reference_type='order' AND im.reference_id=v_order.id
   AND im.movement_type IN ('reserve','release_reservation') GROUP BY im.product_id)
  SELECT 1 FROM net n LEFT JOIN ordered o ON o.product_id=n.product_id WHERE o.product_id IS NULL OR n.qty<0
 ) THEN
  RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='reservation movement ledger is negative or references an unlinked ordered product';
 END IF;

 SELECT coalesce(pg_catalog.array_agg(DISTINCT oi.product_id ORDER BY oi.product_id),ARRAY[]::uuid[])
  INTO v_products FROM public.order_items oi WHERE oi.order_id=v_order.id;
 FOREACH v_product IN ARRAY v_products LOOP
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':inventory-batch-reservation:'||v_product::text,0));
  PERFORM ib.id FROM public.inventory_balances ib JOIN public.warehouses w
   ON w.id=ib.warehouse_id AND w.organization_id=v_org
   WHERE ib.product_id=v_product ORDER BY ib.warehouse_id FOR UPDATE OF ib;
  PERFORM b.id FROM public.inventory_batches b WHERE b.organization_id=v_org AND b.product_id=v_product
   ORDER BY b.id FOR UPDATE OF b;

  IF EXISTS (
    SELECT 1
      FROM public.inventory_movements im
      JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
     WHERE im.reference_type='order'
       AND im.product_id=v_product
       AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS (
         SELECT 1 FROM public.inventory_movements sale
          WHERE sale.reference_type='order' AND sale.reference_id=ao.id AND sale.movement_type='sale'
       )
     GROUP BY im.reference_id,im.inventory_batch_id
    HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )<0
  ) OR EXISTS (
    SELECT 1
      FROM public.inventory_movements im
      JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
     WHERE im.reference_type='order'
       AND im.product_id=v_product
       AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS (
         SELECT 1 FROM public.inventory_movements sale
          WHERE sale.reference_type='order' AND sale.reference_id=ao.id AND sale.movement_type='sale'
       )
     GROUP BY im.reference_id,im.warehouse_id
    HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )<0
  ) THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='negative active order reservation movement ledger; repair refused';
  END IF;

  IF EXISTS(
   SELECT 1 FROM public.inventory_batches b WHERE b.organization_id=v_org AND b.product_id=v_product
    AND b.quantity_reserved IS DISTINCT FROM coalesce((
     SELECT pg_catalog.sum(x.qty) FROM (
      SELECT pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity
       WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) qty
      FROM public.inventory_movements im JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
      WHERE im.reference_type='order' AND im.inventory_batch_id=b.id AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS(SELECT 1 FROM public.inventory_movements s WHERE s.reference_type='order' AND s.reference_id=ao.id AND s.movement_type='sale')
     ) x
    ),0)
  ) THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='batch reserved quantity differs from active order movement ledger'; END IF;
  IF EXISTS(
   SELECT 1 FROM public.inventory_balances ib JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org
    WHERE ib.product_id=v_product AND ib.quantity_reserved IS DISTINCT FROM coalesce((
     SELECT pg_catalog.sum(x.qty) FROM (
      SELECT pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity
       WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) qty
      FROM public.inventory_movements im JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
      WHERE im.reference_type='order' AND im.product_id=ib.product_id AND im.warehouse_id=ib.warehouse_id
       AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS(SELECT 1 FROM public.inventory_movements s WHERE s.reference_type='order' AND s.reference_id=ao.id AND s.movement_type='sale')
     ) x
    ),0)
  ) THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='aggregate reserved quantity differs from active order movement ledger'; END IF;

  SELECT coalesce(pg_catalog.sum(oi.quantity),0)::numeric(15,3) INTO v_ordered
   FROM public.order_items oi WHERE oi.order_id=v_order.id AND oi.product_id=v_product;
  SELECT coalesce(pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity
    WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END),0)::numeric(15,3) INTO v_reserved
   FROM public.inventory_movements im WHERE im.reference_type='order' AND im.reference_id=v_order.id
    AND im.product_id=v_product AND im.movement_type IN ('reserve','release_reservation');
  IF v_reserved<v_ordered THEN v_has_shortage:=true; END IF;
  v_excess:=greatest(v_reserved-v_ordered,0);
  v_left:=v_excess;

  -- Release least-urgent lots first (no-expiry and latest expiry first),
  -- preserving earlier-expiry allocations for the commercial order.
  FOR v_lot IN
   SELECT b.id batch_id,b.product_id,b.warehouse_id,b.quantity_reserved,ib.id balance_id,
    pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity
      WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)::numeric(15,3) order_reserved
   FROM public.inventory_movements im JOIN public.inventory_batches b
    ON b.id=im.inventory_batch_id AND b.organization_id=v_org
   JOIN public.inventory_balances ib ON ib.product_id=b.product_id AND ib.warehouse_id=b.warehouse_id
   JOIN public.warehouses w ON w.id=b.warehouse_id AND w.organization_id=v_org
   WHERE im.reference_type='order' AND im.reference_id=v_order.id AND im.product_id=v_product
    AND im.movement_type IN ('reserve','release_reservation') AND im.inventory_batch_id IS NOT NULL
   GROUP BY b.id,b.product_id,b.warehouse_id,b.quantity_reserved,ib.id,b.expiry_date,b.received_at
   HAVING pg_catalog.sum(CASE WHEN im.movement_type='reserve' THEN im.quantity
     WHEN im.movement_type='release_reservation' THEN -im.quantity ELSE 0 END)>0
   ORDER BY b.expiry_date DESC NULLS FIRST,b.received_at DESC,b.id DESC
  LOOP
   EXIT WHEN v_left<=0;
   IF v_lot.quantity_reserved<v_lot.order_reserved THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='batch reserved counter is below this order movement ledger; excess release refused';
   END IF;
   v_take:=LEAST(v_left,v_lot.order_reserved);
   UPDATE public.inventory_batches SET quantity_reserved=quantity_reserved-v_take
    WHERE id=v_lot.batch_id AND quantity_reserved>=v_take;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='batch reserved counter changed during excess release'; END IF;
   UPDATE public.inventory_balances SET quantity_reserved=quantity_reserved-v_take,
    last_movement_at=pg_catalog.statement_timestamp(),updated_at=pg_catalog.statement_timestamp()
    WHERE id=v_lot.balance_id AND quantity_reserved>=v_take
    RETURNING quantity_available INTO v_after;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='aggregate reserved counter changed during excess release'; END IF;
   INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
    VALUES(v_lot.product_id,v_lot.warehouse_id,'release_reservation',v_take,v_after,'order',v_order.id,
     'تحرير الحجز الزائد للطلب: '||v_reason,v_actor,v_lot.batch_id);
   v_allocations:=v_allocations||pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
    'batch_id',v_lot.batch_id,'product_id',v_product,'warehouse_id',v_lot.warehouse_id,'quantity',v_take));
   v_released:=v_released+v_take; v_lot_count:=v_lot_count+1; v_left:=v_left-v_take;
  END LOOP;
  IF v_left>0 THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='excess reservation movement history has no matching batch quantity; release refused'; END IF;
 END LOOP;

 v_result:=pg_catalog.jsonb_build_object('order_id',v_order.id,'release_status',
   CASE WHEN v_released>0 THEN 'excess_released'
     WHEN v_has_shortage THEN 'no_excess_to_release' ELSE 'already_matched' END,
   'released_quantity',v_released,'released_lot_count',v_lot_count,'allocations',v_allocations,'idempotent_replay',false);
 INSERT INTO public.inventory_order_reservation_reconciliations(organization_id,order_id,idempotency_key,request_payload,result,created_by)
  VALUES(v_org,v_order.id,v_key,v_payload,v_result,v_actor) RETURNING id INTO v_id;
 v_result:=v_result||pg_catalog.jsonb_build_object('reconciliation_id',v_id);
 UPDATE public.inventory_order_reservation_reconciliations SET result=v_result WHERE id=v_id;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'inventory.order_reservation.excess_released','order_reservation_reconciliation',v_id,
   pg_catalog.jsonb_build_object('order_id',v_order.id),
   v_result||pg_catalog.jsonb_build_object('reason',v_reason,'idempotency_key',v_key));
 RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.release_excess_order_reservations(uuid,text,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.release_excess_order_reservations(uuid,text,text) TO authenticated;
COMMENT ON FUNCTION public.release_excess_order_reservations(uuid,text,text) IS
 'Manager/admin-only idempotent correction that releases only net order reservation excess, from least-urgent batches first; preserves actual order quantity and stock on hand.';
CREATE OR REPLACE FUNCTION public.finalize_order_inventory()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_product uuid;
  v_move record;
  v_after numeric(15,3);
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;

  -- Serialize shipment/cancellation with confirmation, FEFO repair and transfers
  -- using the same per-product mutex, then take locks in balance -> batch order.
  IF (
       NEW.status IN ('shipped','delivered')
       AND OLD.status IN ('confirmed','processing','shipped')
       AND NOT EXISTS (
         SELECT 1 FROM public.inventory_movements
          WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='sale'
       )
     )
     OR (
       NEW.status='cancelled'
       AND OLD.status IN ('confirmed','processing')
     ) THEN
    FOR v_product IN
      SELECT DISTINCT im.product_id
        FROM public.inventory_movements im
       WHERE im.reference_type='order'
         AND im.reference_id=NEW.id
         AND im.movement_type IN ('reserve','release_reservation')
       ORDER BY im.product_id
    LOOP
      PERFORM pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(
          NEW.organization_id::text||':inventory-batch-reservation:'||v_product::text,
          0
        )
      );
    END LOOP;

    PERFORM ib.id
      FROM public.inventory_balances ib
      JOIN (
        SELECT DISTINCT im.product_id,im.warehouse_id
          FROM public.inventory_movements im
         WHERE im.reference_type='order'
           AND im.reference_id=NEW.id
           AND im.movement_type IN ('reserve','release_reservation')
      ) affected_balance
        ON affected_balance.product_id=ib.product_id
       AND affected_balance.warehouse_id=ib.warehouse_id
     ORDER BY ib.product_id,ib.warehouse_id
     FOR UPDATE OF ib;

    PERFORM b.id
      FROM public.inventory_batches b
      JOIN (
        SELECT DISTINCT im.inventory_batch_id
          FROM public.inventory_movements im
         WHERE im.reference_type='order'
           AND im.reference_id=NEW.id
           AND im.movement_type IN ('reserve','release_reservation')
           AND im.inventory_batch_id IS NOT NULL
      ) affected_batch
        ON affected_batch.inventory_batch_id=b.id
     ORDER BY b.id
     FOR UPDATE OF b;

    -- A peer order with negative net movements is a corrupted ledger, even if
    -- positive peers happen to make the physical counter look plausible.
    IF EXISTS (
      SELECT 1
        FROM public.inventory_movements im
        JOIN public.orders active_order
          ON active_order.id=im.reference_id
         AND active_order.organization_id=NEW.organization_id
        JOIN (
          SELECT DISTINCT current_move.inventory_batch_id
            FROM public.inventory_movements current_move
           WHERE current_move.reference_type='order'
             AND current_move.reference_id=NEW.id
             AND current_move.movement_type IN ('reserve','release_reservation')
             AND current_move.inventory_batch_id IS NOT NULL
        ) affected_batch
          ON affected_batch.inventory_batch_id=im.inventory_batch_id
       WHERE im.reference_type='order'
         AND im.movement_type IN ('reserve','release_reservation')
         AND (active_order.status IN ('confirmed','processing') OR active_order.id=NEW.id)
         AND NOT EXISTS (
           SELECT 1 FROM public.inventory_movements sale
            WHERE sale.reference_type='order'
              AND sale.reference_id=active_order.id
              AND sale.movement_type='sale'
         )
       GROUP BY im.reference_id,im.inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity
             ELSE 0 END
      )<0
    ) OR EXISTS (
      SELECT 1
        FROM public.inventory_movements im
        JOIN public.orders active_order
          ON active_order.id=im.reference_id
         AND active_order.organization_id=NEW.organization_id
        JOIN (
          SELECT DISTINCT current_move.product_id,current_move.warehouse_id
            FROM public.inventory_movements current_move
           WHERE current_move.reference_type='order'
             AND current_move.reference_id=NEW.id
             AND current_move.movement_type IN ('reserve','release_reservation')
        ) affected_balance
          ON affected_balance.product_id=im.product_id
         AND affected_balance.warehouse_id=im.warehouse_id
       WHERE im.reference_type='order'
         AND im.movement_type IN ('reserve','release_reservation')
         AND (active_order.status IN ('confirmed','processing') OR active_order.id=NEW.id)
         AND NOT EXISTS (
           SELECT 1 FROM public.inventory_movements sale
            WHERE sale.reference_type='order'
              AND sale.reference_id=active_order.id
              AND sale.movement_type='sale'
         )
       GROUP BY im.reference_id,im.product_id,im.warehouse_id
      HAVING pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity
             ELSE 0 END
      )<0
    ) THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='negative active order reservation movement ledger; shipment/cancellation refused';
    END IF;

    -- A batch counter must equal the signed movement net of every active order
    -- sharing it. Include NEW.id because AFTER triggers see its updated status.
    IF EXISTS (
      SELECT 1
        FROM (
          SELECT DISTINCT im.inventory_batch_id
            FROM public.inventory_movements im
           WHERE im.reference_type='order'
             AND im.reference_id=NEW.id
             AND im.movement_type IN ('reserve','release_reservation')
             AND im.inventory_batch_id IS NOT NULL
        ) affected_batch
        LEFT JOIN public.inventory_batches b
          ON b.id=affected_batch.inventory_batch_id
       WHERE b.quantity_reserved IS DISTINCT FROM coalesce((
         SELECT pg_catalog.sum(active_batch_net.reserved_quantity)::numeric(15,3)
           FROM (
             SELECT pg_catalog.sum(
               CASE WHEN im.movement_type='reserve' THEN im.quantity
                    WHEN im.movement_type='release_reservation' THEN -im.quantity
                    ELSE 0 END
             )::numeric(15,3) AS reserved_quantity
               FROM public.inventory_movements im
               JOIN public.orders active_order
                 ON active_order.id=im.reference_id
                AND active_order.organization_id=NEW.organization_id
              WHERE im.reference_type='order'
                AND im.inventory_batch_id=affected_batch.inventory_batch_id
                AND im.movement_type IN ('reserve','release_reservation')
                AND (active_order.status IN ('confirmed','processing') OR active_order.id=NEW.id)
                AND NOT EXISTS (
                  SELECT 1 FROM public.inventory_movements sale
                   WHERE sale.reference_type='order'
                     AND sale.reference_id=active_order.id
                     AND sale.movement_type='sale'
                )
              GROUP BY im.reference_id
           ) active_batch_net
       ),0)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='batch reserved counter differs from the active order movement ledger; shipment/cancellation refused';
    END IF;

    -- The warehouse aggregate must include batched and legacy/unbatched order
    -- movement rows, and every referenced balance endpoint must exist.
    IF EXISTS (
      SELECT 1
        FROM (
          SELECT DISTINCT im.product_id,im.warehouse_id
            FROM public.inventory_movements im
           WHERE im.reference_type='order'
             AND im.reference_id=NEW.id
             AND im.movement_type IN ('reserve','release_reservation')
        ) affected_balance
        LEFT JOIN public.inventory_balances ib
          ON ib.product_id=affected_balance.product_id
         AND ib.warehouse_id=affected_balance.warehouse_id
       WHERE ib.quantity_reserved IS DISTINCT FROM coalesce((
         SELECT pg_catalog.sum(active_balance_net.reserved_quantity)::numeric(15,3)
           FROM (
             SELECT pg_catalog.sum(
               CASE WHEN im.movement_type='reserve' THEN im.quantity
                    WHEN im.movement_type='release_reservation' THEN -im.quantity
                    ELSE 0 END
             )::numeric(15,3) AS reserved_quantity
               FROM public.inventory_movements im
               JOIN public.orders active_order
                 ON active_order.id=im.reference_id
                AND active_order.organization_id=NEW.organization_id
              WHERE im.reference_type='order'
                AND im.product_id=affected_balance.product_id
                AND im.warehouse_id=affected_balance.warehouse_id
                AND im.movement_type IN ('reserve','release_reservation')
                AND (active_order.status IN ('confirmed','processing') OR active_order.id=NEW.id)
                AND NOT EXISTS (
                  SELECT 1 FROM public.inventory_movements sale
                   WHERE sale.reference_type='order'
                     AND sale.reference_id=active_order.id
                     AND sale.movement_type='sale'
                )
              GROUP BY im.reference_id
           ) active_balance_net
       ),0)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='warehouse reserved counter differs from the active order movement ledger; shipment/cancellation refused';
    END IF;
  END IF;

  IF NEW.status IN ('shipped','delivered')
     AND OLD.status IN ('confirmed','processing','shipped')
     AND NOT EXISTS (
       SELECT 1 FROM public.inventory_movements
        WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='sale'
     ) THEN
    IF EXISTS (
      SELECT 1 FROM public.inventory_movements
       WHERE reference_type='order' AND reference_id=NEW.id
         AND movement_type='reserve' AND inventory_batch_id IS NULL
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order reservation has no batch allocation';
    END IF;

    -- Match the full commercial quantity by product before settling any lot.
    IF EXISTS (
      WITH ordered_quantities AS MATERIALIZED (
        SELECT oi.product_id,pg_catalog.sum(oi.quantity)::numeric(15,3) AS quantity
          FROM public.order_items oi
         WHERE oi.order_id=NEW.id
         GROUP BY oi.product_id
      ),
      net_reservations AS MATERIALIZED (
        SELECT im.product_id,
               pg_catalog.sum(
                 CASE WHEN im.movement_type='reserve' THEN im.quantity
                      WHEN im.movement_type='release_reservation' THEN -im.quantity
                      ELSE 0 END
               )::numeric(15,3) AS quantity
          FROM public.inventory_movements im
         WHERE im.reference_type='order'
           AND im.reference_id=NEW.id
           AND im.movement_type IN ('reserve','release_reservation')
         GROUP BY im.product_id
      )
      SELECT 1
        FROM ordered_quantities oq
        LEFT JOIN net_reservations nr
          ON nr.product_id IS NOT DISTINCT FROM oq.product_id
       WHERE coalesce(oq.quantity,0) IS DISTINCT FROM coalesce(nr.quantity,0)
      UNION ALL
      SELECT 1
        FROM net_reservations nr
        LEFT JOIN ordered_quantities oq
          ON oq.product_id IS NOT DISTINCT FROM nr.product_id
       WHERE coalesce(nr.quantity,0) IS DISTINCT FROM coalesce(oq.quantity,0)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000',
        MESSAGE='order net reservation quantity does not match ordered quantity; shipment refused';
    END IF;

    IF EXISTS (
      SELECT 1
        FROM (
          SELECT im.inventory_batch_id,
                 pg_catalog.sum(
                   CASE WHEN im.movement_type='reserve' THEN im.quantity
                        WHEN im.movement_type='release_reservation' THEN -im.quantity
                        ELSE 0 END
                 ) AS reserved_quantity
            FROM public.inventory_movements im
           WHERE im.reference_type='order'
             AND im.reference_id=NEW.id
             AND im.movement_type IN ('reserve','release_reservation')
             AND im.inventory_batch_id IS NOT NULL
           GROUP BY im.inventory_batch_id
          HAVING pg_catalog.sum(
            CASE WHEN im.movement_type='reserve' THEN im.quantity
                 WHEN im.movement_type='release_reservation' THEN -im.quantity
                 ELSE 0 END
          )>0
        ) outstanding
        JOIN public.inventory_batches b ON b.id=outstanding.inventory_batch_id
       WHERE b.expiry_date IS NOT NULL
         AND b.expiry_date<(pg_catalog.now() AT TIME ZONE 'UTC')::date
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000',
        MESSAGE='order has an expired reserved batch; reallocate its reservation before shipment';
    END IF;

    FOR v_move IN
      SELECT product_id,warehouse_id,inventory_batch_id,
             pg_catalog.sum(
               CASE WHEN movement_type='reserve' THEN quantity
                    WHEN movement_type='release_reservation' THEN -quantity
                    ELSE 0 END
             )::numeric(15,3) AS quantity
        FROM public.inventory_movements
       WHERE reference_type='order' AND reference_id=NEW.id
         AND movement_type IN ('reserve','release_reservation')
         AND inventory_batch_id IS NOT NULL
       GROUP BY product_id,warehouse_id,inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN movement_type='reserve' THEN quantity
             WHEN movement_type='release_reservation' THEN -quantity
             ELSE 0 END
      )>0
       ORDER BY product_id,warehouse_id,inventory_batch_id
    LOOP
      UPDATE public.inventory_batches
         SET quantity_on_hand=quantity_on_hand-v_move.quantity,
             quantity_reserved=quantity_reserved-v_move.quantity
       WHERE id=v_move.inventory_batch_id
         AND product_id=v_move.product_id
         AND warehouse_id=v_move.warehouse_id
         AND quantity_on_hand>=v_move.quantity
         AND quantity_reserved>=v_move.quantity;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reserved batch settlement failed; shipment rolled back';
      END IF;

      UPDATE public.inventory_balances
         SET quantity_on_hand=quantity_on_hand-v_move.quantity,
             quantity_reserved=quantity_reserved-v_move.quantity,
             last_movement_at=pg_catalog.statement_timestamp(),
             updated_at=pg_catalog.statement_timestamp()
       WHERE product_id=v_move.product_id
         AND warehouse_id=v_move.warehouse_id
         AND quantity_on_hand>=v_move.quantity
         AND quantity_reserved>=v_move.quantity
       RETURNING quantity_available INTO v_after;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='aggregate stock settlement failed; shipment rolled back';
      END IF;

      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,
        reference_type,reference_id,reason,created_by,inventory_batch_id
      ) VALUES(
        v_move.product_id,v_move.warehouse_id,'sale',-v_move.quantity,v_after,
        'order',NEW.id,'خصم المخزون عند الشحن من الدفعة المحجوزة',
        v_actor,v_move.inventory_batch_id
      );
    END LOOP;

  ELSIF NEW.status='cancelled' AND OLD.status IN ('confirmed','processing') THEN
    IF EXISTS (
      SELECT 1 FROM public.inventory_movements
       WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='sale'
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000',
        MESSAGE='an order with a recorded sale cannot be cancelled without a documented return';
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.inventory_movements
       WHERE reference_type='order' AND reference_id=NEW.id
         AND movement_type='reserve' AND inventory_batch_id IS NULL
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order reservation has no batch allocation';
    END IF;

    FOR v_move IN
      SELECT product_id,warehouse_id,inventory_batch_id,
             pg_catalog.sum(
               CASE WHEN movement_type='reserve' THEN quantity
                    WHEN movement_type='release_reservation' THEN -quantity
                    ELSE 0 END
             )::numeric(15,3) AS quantity
        FROM public.inventory_movements
       WHERE reference_type='order' AND reference_id=NEW.id
         AND movement_type IN ('reserve','release_reservation')
         AND inventory_batch_id IS NOT NULL
       GROUP BY product_id,warehouse_id,inventory_batch_id
      HAVING pg_catalog.sum(
        CASE WHEN movement_type='reserve' THEN quantity
             WHEN movement_type='release_reservation' THEN -quantity
             ELSE 0 END
      )>0
       ORDER BY product_id,warehouse_id,inventory_batch_id
    LOOP
      UPDATE public.inventory_batches
         SET quantity_reserved=quantity_reserved-v_move.quantity
       WHERE id=v_move.inventory_batch_id
         AND product_id=v_move.product_id
         AND warehouse_id=v_move.warehouse_id
         AND quantity_reserved>=v_move.quantity;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='reserved batch cancellation release failed; transaction rolled back';
      END IF;

      UPDATE public.inventory_balances
         SET quantity_reserved=quantity_reserved-v_move.quantity,
             last_movement_at=pg_catalog.statement_timestamp(),
             updated_at=pg_catalog.statement_timestamp()
       WHERE product_id=v_move.product_id
         AND warehouse_id=v_move.warehouse_id
         AND quantity_reserved>=v_move.quantity
       RETURNING quantity_available INTO v_after;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='aggregate cancellation release failed; transaction rolled back';
      END IF;

      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,
        reference_type,reference_id,reason,created_by,inventory_batch_id
      ) VALUES(
        v_move.product_id,v_move.warehouse_id,'release_reservation',v_move.quantity,v_after,
        'order',NEW.id,'تحرير حجز المخزون عند إلغاء الطلب',v_actor,v_move.inventory_batch_id
      );
    END LOOP;
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.finalize_order_inventory()
  FROM PUBLIC,anon,authenticated,service_role;
COMMENT ON FUNCTION public.finalize_order_inventory() IS
  'Settles only exact net order batch reservations, blocks expired or incomplete shipment quantities, and releases only outstanding reservations on cancellation.';
CREATE OR REPLACE FUNCTION public.reallocate_expired_order_reservations(
  p_order_id uuid,
  p_idempotency_key text,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_order public.orders%ROWTYPE;
  v_existing public.inventory_order_reservation_reallocations%ROWTYPE;
  v_key text:=pg_catalog.btrim(coalesce(p_idempotency_key,''));
  v_reason text:=nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
  v_payload jsonb;
  v_product_ids uuid[]:=ARRAY[]::uuid[];
  v_product_id uuid;
  v_expired record;
  v_lot record;
  v_take numeric(15,3);
  v_remaining numeric(15,3);
  v_after numeric(15,3);
  v_batch_reserved numeric(15,3);
  v_active_batch_reserved numeric(15,3);
  v_balance_reserved numeric(15,3);
  v_balance_on_hand numeric(15,3);
  v_balance_available numeric(15,3);
  v_batch_on_hand numeric(15,3);
  v_active_balance_reserved numeric(15,3);
  v_today date:=(pg_catalog.now() AT TIME ZONE 'UTC')::date;
  v_reallocation_id uuid;
  v_reallocated_quantity numeric(15,3):=0;
  v_released_lot_count integer:=0;
  v_replacement_lot_count integer:=0;
  v_replacements jsonb:='[]'::jsonb;
  v_result jsonb;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active admin or manager inventory authority is required to reallocate expired order stock';
  END IF;

  IF p_order_id IS NULL
     OR v_key !~ '^[A-Za-z0-9_-]{16,128}$'
     OR v_reason IS NULL OR pg_catalog.char_length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='order id, a valid idempotency key, and a reason of 1..500 characters are required';
  END IF;

  -- Resolve the order and validate current expired source warehouses before
  -- taking the idempotency lock. Tenant membership alone does not authorize
  -- reservation mutations in unassigned warehouse resources.
  SELECT o.* INTO v_order
    FROM public.orders o
   WHERE o.id=p_order_id AND o.organization_id=v_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='order was not found in the active organization';
  END IF;
  -- Hold the exact source assignment rows through this transaction. Scope
  -- updates use row-level writes, so FOR SHARE closes the authorization TOCTOU.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor
     AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT b.warehouse_id
         FROM public.inventory_movements im
         JOIN public.inventory_batches b
           ON b.id=im.inventory_batch_id AND b.organization_id=v_org
        WHERE im.reference_type='order' AND im.reference_id=v_order.id
          AND im.movement_type IN ('reserve','release_reservation')
        GROUP BY b.id,b.warehouse_id,b.expiry_date
       HAVING pg_catalog.sum(
         CASE WHEN im.movement_type='reserve' THEN im.quantity
              WHEN im.movement_type='release_reservation' THEN -im.quantity
              ELSE 0 END
       )>0
          AND b.expiry_date IS NOT NULL
          AND b.expiry_date<v_today
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;

  IF EXISTS (
    SELECT 1
      FROM (
        SELECT b.warehouse_id
          FROM public.inventory_movements im
          JOIN public.inventory_batches b
            ON b.id=im.inventory_batch_id AND b.organization_id=v_org
         WHERE im.reference_type='order' AND im.reference_id=v_order.id
           AND im.movement_type IN ('reserve','release_reservation')
         GROUP BY b.id,b.warehouse_id,b.expiry_date
        HAVING pg_catalog.sum(
          CASE WHEN im.movement_type='reserve' THEN im.quantity
               WHEN im.movement_type='release_reservation' THEN -im.quantity
               ELSE 0 END
        )>0
           AND b.expiry_date IS NOT NULL
           AND b.expiry_date<v_today
      ) expired_source
     WHERE NOT public.current_actor_has_capability(
       'inventory.order_reservation.reallocate',expired_source.warehouse_id)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse-scoped reservation reallocation authority is required for every expired source warehouse';
  END IF;

  v_payload:=pg_catalog.jsonb_build_object('order_id',p_order_id,'reason',v_reason);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':expired-order-reservation-reallocation:'||v_key,0)
  );

  SELECT r.* INTO v_existing
    FROM public.inventory_order_reservation_reallocations r
   WHERE r.organization_id=v_org AND r.idempotency_key=v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.request_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='expired reservation reallocation idempotency key payload conflict';
    END IF;
    -- Lock all persisted source and destination assignment rows before evaluating
    -- replay access. A concurrent scope revocation must wait for this transaction.
    PERFORM s.id
      FROM public.authorization_profile_scopes s
     WHERE s.organization_id=v_org AND s.profile_id=v_actor
       AND s.scope_kind='warehouse'
       AND s.warehouse_id IN (
         SELECT source_batch.warehouse_id
           FROM pg_catalog.jsonb_array_elements(
             coalesce(v_existing.result->'replacement_allocations','[]'::jsonb)
           ) allocation
           JOIN public.inventory_batches source_batch
             ON source_batch.id=(allocation->>'from_batch_id')::uuid
            AND source_batch.organization_id=v_org
         UNION
         SELECT (allocation->>'warehouse_id')::uuid
           FROM pg_catalog.jsonb_array_elements(
             coalesce(v_existing.result->'replacement_allocations','[]'::jsonb)
           ) allocation
       )
     ORDER BY s.warehouse_id
     FOR SHARE OF s;

    -- Replays must not disclose prior allocation details after either endpoint's
    -- warehouse assignment has been revoked. Resolve the immutable source batch.
    IF EXISTS (
      SELECT 1
        FROM pg_catalog.jsonb_array_elements(
          coalesce(v_existing.result->'replacement_allocations','[]'::jsonb)
        ) allocation
        LEFT JOIN public.inventory_batches source_batch
          ON source_batch.id=(allocation->>'from_batch_id')::uuid
         AND source_batch.organization_id=v_org
       WHERE source_batch.id IS NULL
          OR NOT public.current_actor_has_capability(
            'inventory.order_reservation.reallocate',source_batch.warehouse_id)
          OR NOT public.current_actor_has_capability(
            'inventory.order_reservation.reallocate',(allocation->>'warehouse_id')::uuid)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='42501',
        MESSAGE='warehouse-scoped reservation reallocation authority is required to replay this result';
    END IF;
    RETURN v_existing.result||pg_catalog.jsonb_build_object('idempotent_replay',true);
  END IF;

  SELECT o.* INTO v_order
    FROM public.orders o
   WHERE o.id=p_order_id AND o.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='order was not found in the active organization';
  END IF;
  IF v_order.status NOT IN ('confirmed','processing') THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='only confirmed or processing orders can have expired reservations reallocated';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.inventory_movements im
     WHERE im.reference_type='order' AND im.reference_id=v_order.id AND im.movement_type='sale'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='an order with a recorded sale cannot have its reservation reallocated';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.inventory_movements im
     WHERE im.reference_type='order' AND im.reference_id=v_order.id
       AND im.movement_type='reserve' AND im.inventory_batch_id IS NULL
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='order reservation has no batch lineage and cannot be safely reallocated';
  END IF;

  SELECT coalesce(pg_catalog.array_agg(DISTINCT expired_products.product_id ORDER BY expired_products.product_id),ARRAY[]::uuid[])
    INTO v_product_ids
    FROM (
      SELECT b.product_id
        FROM public.inventory_movements im
        JOIN public.inventory_batches b
          ON b.id=im.inventory_batch_id AND b.organization_id=v_org
       WHERE im.reference_type='order' AND im.reference_id=v_order.id
         AND im.movement_type IN ('reserve','release_reservation')
       GROUP BY b.id,b.product_id,b.expiry_date
      HAVING pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity
             ELSE 0 END
      )>0
         AND b.expiry_date IS NOT NULL
         AND b.expiry_date<v_today
    ) expired_products;

  -- Lock current assignment rows for every potentially affected source or
  -- replacement warehouse before the final scope check and stock locks. This
  -- prevents a manager's assignment from being revoked mid-reallocation.
  PERFORM s.id
    FROM public.authorization_profile_scopes s
   WHERE s.organization_id=v_org AND s.profile_id=v_actor
     AND s.scope_kind='warehouse'
     AND s.warehouse_id IN (
       SELECT DISTINCT b.warehouse_id
         FROM public.inventory_batches b
         JOIN public.warehouses w
           ON w.id=b.warehouse_id AND w.organization_id=v_org AND w.is_active=true
        WHERE b.organization_id=v_org AND b.product_id=ANY(v_product_ids)
          AND b.quantity_on_hand>b.quantity_reserved
          AND (b.expiry_date IS NULL OR b.expiry_date>=v_today)
       UNION
       SELECT source_batch.warehouse_id
         FROM public.inventory_movements source_movement
         JOIN public.inventory_batches source_batch
           ON source_batch.id=source_movement.inventory_batch_id
          AND source_batch.organization_id=v_org
        WHERE source_movement.reference_type='order'
          AND source_movement.reference_id=v_order.id
          AND source_movement.movement_type IN ('reserve','release_reservation')
        GROUP BY source_batch.id,source_batch.warehouse_id,source_batch.expiry_date
       HAVING pg_catalog.sum(
         CASE WHEN source_movement.movement_type='reserve' THEN source_movement.quantity
              WHEN source_movement.movement_type='release_reservation' THEN -source_movement.quantity
              ELSE 0 END
       )>0
          AND source_batch.expiry_date IS NOT NULL
          AND source_batch.expiry_date<v_today
     )
   ORDER BY s.warehouse_id
   FOR SHARE OF s;

  -- Recheck source endpoint assignments after locking the order, closing the
  -- permission-revocation race before acquiring balance/lot locks or writing.
  IF EXISTS (
    SELECT 1
      FROM (
        SELECT b.warehouse_id
          FROM public.inventory_movements im
          JOIN public.inventory_batches b
            ON b.id=im.inventory_batch_id AND b.organization_id=v_org
         WHERE im.reference_type='order' AND im.reference_id=v_order.id
           AND im.movement_type IN ('reserve','release_reservation')
         GROUP BY b.id,b.warehouse_id,b.expiry_date
        HAVING pg_catalog.sum(
          CASE WHEN im.movement_type='reserve' THEN im.quantity
               WHEN im.movement_type='release_reservation' THEN -im.quantity
               ELSE 0 END
        )>0
           AND b.expiry_date IS NOT NULL
           AND b.expiry_date<v_today
      ) expired_source
     WHERE NOT public.current_actor_has_capability(
       'inventory.order_reservation.reallocate',expired_source.warehouse_id)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse-scoped reservation reallocation authority changed before inventory mutation';
  END IF;

  -- Share the same product reservation mutex as reserve_order_inventory().
  -- Then lock every same-tenant balance and lot row in deterministic order.
  FOREACH v_product_id IN ARRAY v_product_ids LOOP
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(v_org::text||':inventory-batch-reservation:'||v_product_id::text,0)
    );
  END LOOP;

  IF pg_catalog.cardinality(v_product_ids)>0 THEN
    PERFORM ib.id
      FROM public.inventory_balances ib
      JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org
     WHERE ib.product_id=ANY(v_product_ids)
     ORDER BY ib.product_id,ib.warehouse_id
     FOR UPDATE OF ib;

    PERFORM b.id
      FROM public.inventory_batches b
     WHERE b.organization_id=v_org AND b.product_id=ANY(v_product_ids)
     ORDER BY b.id
     FOR UPDATE OF b;
  END IF;

  IF EXISTS (
    SELECT 1
      FROM public.inventory_movements im
      JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
     WHERE im.reference_type='order'
       AND im.product_id=ANY(v_product_ids)
       AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS (
         SELECT 1 FROM public.inventory_movements sale
          WHERE sale.reference_type='order' AND sale.reference_id=ao.id AND sale.movement_type='sale'
       )
     GROUP BY im.product_id,im.reference_id,im.inventory_batch_id
    HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )<0
  ) OR EXISTS (
    SELECT 1
      FROM public.inventory_movements im
      JOIN public.orders ao ON ao.id=im.reference_id AND ao.organization_id=v_org
     WHERE im.reference_type='order'
       AND im.product_id=ANY(v_product_ids)
       AND im.movement_type IN ('reserve','release_reservation')
       AND ao.status IN ('confirmed','processing')
       AND NOT EXISTS (
         SELECT 1 FROM public.inventory_movements sale
          WHERE sale.reference_type='order' AND sale.reference_id=ao.id AND sale.movement_type='sale'
       )
     GROUP BY im.product_id,im.reference_id,im.warehouse_id
    HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )<0
  ) THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='negative active order reservation movement ledger; FEFO reallocation refused';
  END IF;

  FOR v_expired IN
    SELECT
      b.id AS inventory_batch_id,
      b.product_id,
      b.warehouse_id,
      pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity
             ELSE 0 END
      )::numeric(15,3) AS reserved_quantity
    FROM public.inventory_movements im
    JOIN public.inventory_batches b
      ON b.id=im.inventory_batch_id AND b.organization_id=v_org
   WHERE im.reference_type='order' AND im.reference_id=v_order.id
     AND im.movement_type IN ('reserve','release_reservation')
   GROUP BY b.id,b.product_id,b.warehouse_id,b.expiry_date
  HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )>0
     AND b.expiry_date IS NOT NULL
     AND b.expiry_date<v_today
   ORDER BY b.product_id,b.warehouse_id,b.id
  LOOP
    -- Fail closed unless the lot and aggregate reservation counters exactly equal
    -- every still-active order's immutable reserve/release movement net.
    -- A per-order comparison is insufficient when several orders share one lot.
    SELECT b.quantity_reserved INTO v_batch_reserved
      FROM public.inventory_batches b
     WHERE b.id=v_expired.inventory_batch_id
       AND b.organization_id=v_org;

    SELECT coalesce(pg_catalog.sum(active_batch_reservations.reserved_quantity),0)::numeric(15,3)
      INTO v_active_batch_reserved
      FROM (
        SELECT pg_catalog.sum(
          CASE WHEN im.movement_type='reserve' THEN im.quantity
               WHEN im.movement_type='release_reservation' THEN -im.quantity
               ELSE 0 END
        )::numeric(15,3) AS reserved_quantity
        FROM public.inventory_movements im
        JOIN public.orders active_order
          ON active_order.id=im.reference_id
         AND active_order.organization_id=v_org
        WHERE im.reference_type='order'
          AND im.inventory_batch_id=v_expired.inventory_batch_id
          AND im.movement_type IN ('reserve','release_reservation')
          AND active_order.status IN ('confirmed','processing')
          AND NOT EXISTS (
            SELECT 1 FROM public.inventory_movements sale
             WHERE sale.reference_type='order'
               AND sale.reference_id=active_order.id
               AND sale.movement_type='sale'
          )
        GROUP BY im.reference_id
      ) active_batch_reservations;

    IF v_batch_reserved IS NULL OR v_batch_reserved IS DISTINCT FROM v_active_batch_reserved THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='batch reserved quantity differs from its active order reservation movement ledger; reallocation refused';
    END IF;

    SELECT ib.quantity_reserved INTO v_balance_reserved
      FROM public.inventory_balances ib
     WHERE ib.product_id=v_expired.product_id
       AND ib.warehouse_id=v_expired.warehouse_id;

    SELECT coalesce(pg_catalog.sum(active_balance_reservations.reserved_quantity),0)::numeric(15,3)
      INTO v_active_balance_reserved
      FROM (
        SELECT pg_catalog.sum(
          CASE WHEN im.movement_type='reserve' THEN im.quantity
               WHEN im.movement_type='release_reservation' THEN -im.quantity
               ELSE 0 END
        )::numeric(15,3) AS reserved_quantity
        FROM public.inventory_movements im
        JOIN public.orders active_order
          ON active_order.id=im.reference_id
         AND active_order.organization_id=v_org
        WHERE im.reference_type='order'
          AND im.product_id=v_expired.product_id
          AND im.warehouse_id=v_expired.warehouse_id
          
          AND im.movement_type IN ('reserve','release_reservation')
          AND active_order.status IN ('confirmed','processing')
          AND NOT EXISTS (
            SELECT 1 FROM public.inventory_movements sale
             WHERE sale.reference_type='order'
               AND sale.reference_id=active_order.id
               AND sale.movement_type='sale'
          )
        GROUP BY im.reference_id
      ) active_balance_reservations;

    IF v_balance_reserved IS NULL OR v_balance_reserved IS DISTINCT FROM v_active_balance_reserved THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='aggregate reserved quantity differs from its active order reservation movement ledger; reallocation refused';
    END IF;

    UPDATE public.inventory_batches b
       SET quantity_reserved=b.quantity_reserved-v_expired.reserved_quantity
     WHERE b.id=v_expired.inventory_batch_id
       AND b.organization_id=v_org
       AND b.quantity_reserved>=v_expired.reserved_quantity;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='expired batch reservation no longer matches the order movement ledger';
    END IF;

    UPDATE public.inventory_balances ib
       SET quantity_reserved=ib.quantity_reserved-v_expired.reserved_quantity,
           last_movement_at=pg_catalog.statement_timestamp(),
           updated_at=pg_catalog.statement_timestamp()
     WHERE ib.product_id=v_expired.product_id
       AND ib.warehouse_id=v_expired.warehouse_id
       AND ib.quantity_reserved>=v_expired.reserved_quantity
     RETURNING ib.quantity_available INTO v_after;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='40001',
        MESSAGE='aggregate reserved quantity does not match the expired batch reservation';
    END IF;

    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,balance_after,
      reference_type,reference_id,reason,created_by,inventory_batch_id
    ) VALUES(
      v_expired.product_id,v_expired.warehouse_id,'release_reservation',
      v_expired.reserved_quantity,v_after,'order',v_order.id,
      'تحرير حجز دفعة منتهية قبل إعادة التخصيص: '||v_reason,
      v_actor,v_expired.inventory_batch_id
    );

    v_remaining:=v_expired.reserved_quantity;
    v_released_lot_count:=v_released_lot_count+1;

    FOR v_lot IN
      SELECT
        b.id AS inventory_batch_id,
        b.product_id,
        b.warehouse_id,
        b.quantity_on_hand,
        b.quantity_reserved,
        ib.id AS balance_id
      FROM public.inventory_batches b
      JOIN public.inventory_balances ib
        ON ib.product_id=b.product_id AND ib.warehouse_id=b.warehouse_id
      JOIN public.warehouses w
        ON w.id=b.warehouse_id AND w.organization_id=v_org AND w.is_active=true
      WHERE b.organization_id=v_org
        AND b.product_id=v_expired.product_id
        AND b.quantity_on_hand>b.quantity_reserved
        AND (b.expiry_date IS NULL OR b.expiry_date>=v_today)
        AND public.current_actor_has_capability(
          'inventory.order_reservation.reallocate',b.warehouse_id)
      ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.warehouse_id,b.id
      FOR UPDATE OF b,ib
    LOOP
      EXIT WHEN v_remaining<=0;
      v_take:=LEAST(v_remaining,v_lot.quantity_on_hand-v_lot.quantity_reserved);
      IF v_take<=0 THEN CONTINUE; END IF;

      -- Verify the replacement lot and warehouse counters against every active order
      -- before reserving stock; positive batch free quantity alone is not sufficient.
      v_batch_reserved:=v_lot.quantity_reserved;
      SELECT coalesce(pg_catalog.sum(active_batch_reservations.reserved_quantity),0)::numeric(15,3)
        INTO v_active_batch_reserved
        FROM (
          SELECT pg_catalog.sum(
            CASE WHEN im.movement_type='reserve' THEN im.quantity
                 WHEN im.movement_type='release_reservation' THEN -im.quantity
                 ELSE 0 END
          )::numeric(15,3) AS reserved_quantity
          FROM public.inventory_movements im
          JOIN public.orders active_order
            ON active_order.id=im.reference_id
           AND active_order.organization_id=v_org
          WHERE im.reference_type='order'
            AND im.inventory_batch_id=v_lot.inventory_batch_id
            AND im.movement_type IN ('reserve','release_reservation')
            AND active_order.status IN ('confirmed','processing')
            AND NOT EXISTS (
              SELECT 1 FROM public.inventory_movements sale
               WHERE sale.reference_type='order'
                 AND sale.reference_id=active_order.id
                 AND sale.movement_type='sale'
            )
          GROUP BY im.reference_id
        ) active_batch_reservations;
      IF v_batch_reserved IS DISTINCT FROM v_active_batch_reserved THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='replacement batch reserved quantity differs from its active order movement ledger; reallocation refused';
      END IF;

      SELECT ib.quantity_on_hand,ib.quantity_reserved,ib.quantity_available
        INTO v_balance_on_hand,v_balance_reserved,v_balance_available
        FROM public.inventory_balances ib
       WHERE ib.id=v_lot.balance_id;
      SELECT coalesce(pg_catalog.sum(active_balance_reservations.reserved_quantity),0)::numeric(15,3)
        INTO v_active_balance_reserved
        FROM (
          SELECT pg_catalog.sum(
            CASE WHEN im.movement_type='reserve' THEN im.quantity
                 WHEN im.movement_type='release_reservation' THEN -im.quantity
                 ELSE 0 END
          )::numeric(15,3) AS reserved_quantity
          FROM public.inventory_movements im
          JOIN public.orders active_order
            ON active_order.id=im.reference_id
           AND active_order.organization_id=v_org
          WHERE im.reference_type='order'
            AND im.product_id=v_lot.product_id
            AND im.warehouse_id=v_lot.warehouse_id
            AND im.movement_type IN ('reserve','release_reservation')
            AND active_order.status IN ('confirmed','processing')
            AND NOT EXISTS (
              SELECT 1 FROM public.inventory_movements sale
               WHERE sale.reference_type='order'
                 AND sale.reference_id=active_order.id
                 AND sale.movement_type='sale'
            )
          GROUP BY im.reference_id
        ) active_balance_reservations;
      IF v_balance_reserved IS NULL OR v_balance_reserved IS DISTINCT FROM v_active_balance_reserved THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='replacement warehouse reserved quantity differs from its active order movement ledger; reallocation refused';
      END IF;

      -- Check aggregate availability before changing the lot subledger. The
      -- balance AFTER trigger rejects any pre-existing batch/aggregate drift;
      -- allowing it to fire before this guard masks the intended shortage code.
      IF v_balance_available IS NULL OR v_balance_available<v_take THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='aggregate available balance is below the replacement batch quantity; reservation reallocation refused';
      END IF;

      SELECT coalesce(pg_catalog.sum(b.quantity_on_hand),0)::numeric(15,3)
        INTO v_batch_on_hand
        FROM public.inventory_batches b
       WHERE b.organization_id=v_org
         AND b.product_id=v_lot.product_id
         AND b.warehouse_id=v_lot.warehouse_id;
      IF v_batch_on_hand IS DISTINCT FROM v_balance_on_hand THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='replacement warehouse physical balance differs from its FEFO batch ledger; reallocation refused';
      END IF;

      UPDATE public.inventory_batches
         SET quantity_reserved=quantity_reserved+v_take
       WHERE id=v_lot.inventory_batch_id;

      UPDATE public.inventory_balances
         SET quantity_reserved=quantity_reserved+v_take,
             last_movement_at=pg_catalog.statement_timestamp(),
             updated_at=pg_catalog.statement_timestamp()
       WHERE id=v_lot.balance_id
         AND quantity_available>=v_take
       RETURNING quantity_available INTO v_after;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='40001',
          MESSAGE='aggregate available balance is below the replacement batch quantity; reservation reallocation refused';
      END IF;

      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,
        reference_type,reference_id,reason,created_by,inventory_batch_id
      ) VALUES(
        v_lot.product_id,v_lot.warehouse_id,'reserve',v_take,v_after,'order',v_order.id,
        'إعادة حجز من دفعة صالحة حسب FEFO: '||v_reason,
        v_actor,v_lot.inventory_batch_id
      );

      v_replacements:=v_replacements||pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'from_batch_id',v_expired.inventory_batch_id,
          'from_warehouse_id',v_expired.warehouse_id,
          'to_batch_id',v_lot.inventory_batch_id,
          'product_id',v_lot.product_id,
          'warehouse_id',v_lot.warehouse_id,
          'quantity',v_take
        )
      );
      v_replacement_lot_count:=v_replacement_lot_count+1;
      v_remaining:=v_remaining-v_take;
    END LOOP;

    IF v_remaining>0 THEN
      RAISE EXCEPTION USING ERRCODE='P0001',
        MESSAGE='insufficient non-expired FEFO stock to replace the expired order reservation; no changes were committed';
    END IF;
    v_reallocated_quantity:=v_reallocated_quantity+v_expired.reserved_quantity;
  END LOOP;

  v_result:=pg_catalog.jsonb_build_object(
    'order_id',v_order.id,
    'reallocation_status',CASE WHEN v_reallocated_quantity>0 THEN 'reallocated' ELSE 'no_expired_reservations' END,
    'reallocated_quantity',v_reallocated_quantity,
    'released_lot_count',v_released_lot_count,
    'replacement_lot_count',v_replacement_lot_count,
    'replacement_allocations',v_replacements,
    'idempotent_replay',false
  );

  INSERT INTO public.inventory_order_reservation_reallocations(
    organization_id,order_id,idempotency_key,request_payload,result,created_by
  ) VALUES(v_org,v_order.id,v_key,v_payload,v_result,v_actor)
  RETURNING id INTO v_reallocation_id;

  v_result:=v_result||pg_catalog.jsonb_build_object('reallocation_id',v_reallocation_id);

  UPDATE public.inventory_order_reservation_reallocations
     SET result=v_result
   WHERE id=v_reallocation_id;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES(
    v_org,v_actor,'inventory.order_reservation.reallocated',
    'order_reservation_reallocation',v_reallocation_id,
    pg_catalog.jsonb_build_object('order_id',v_order.id,'released_lot_count',v_released_lot_count),
    v_result||pg_catalog.jsonb_build_object('reason',v_reason,'idempotency_key',v_key)
  );

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.reallocate_expired_order_reservations(uuid,text,text)
  FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.reallocate_expired_order_reservations(uuid,text,text)
  TO authenticated;
COMMENT ON FUNCTION public.reallocate_expired_order_reservations(uuid,text,text) IS
  'Manager-only, idempotent FEFO reallocation of expired order reservations. Appends release/reserve movements, locks order/product/balances/lots atomically, and never posts financial entries.';
CREATE OR REPLACE FUNCTION public.list_orders_with_expired_fefo_reservations(
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_today date:=(pg_catalog.now() AT TIME ZONE 'UTC')::date;
  v_total bigint;
  v_orders jsonb;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id=p.organization_id AND o.is_active=true
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active admin or manager inventory authority is required for expired FEFO order worklist';
  END IF;

  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 1000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='expired FEFO worklist page must use limit 1..100 and offset 0..1000000';
  END IF;

  -- The page and total are derived from one materialized snapshot. No internal
  -- batch costs, tenant ids, customer contact details, or other private fields
  -- are returned to the operator worklist.
  WITH outstanding_expired_lots AS MATERIALIZED (
    SELECT
      o.id AS order_id,
      b.id AS batch_id,
      b.product_id,
      b.warehouse_id,
      b.batch_number,
      b.expiry_date,
      pg_catalog.sum(
        CASE WHEN im.movement_type='reserve' THEN im.quantity
             WHEN im.movement_type='release_reservation' THEN -im.quantity
             ELSE 0 END
      )::numeric(15,3) AS reserved_quantity,
      b.quantity_reserved AS batch_reserved_quantity
    FROM public.inventory_movements im
    JOIN public.orders o
      ON o.id=im.reference_id
     AND o.organization_id=v_org
    JOIN public.inventory_batches b
      ON b.id=im.inventory_batch_id
     AND b.organization_id=v_org
     AND b.product_id=im.product_id
     AND b.warehouse_id=im.warehouse_id
    WHERE im.reference_type='order'
      AND im.movement_type IN ('reserve','release_reservation')
      AND o.status IN ('confirmed','processing')
      AND b.expiry_date IS NOT NULL
      AND b.expiry_date<v_today
      AND NOT EXISTS (
        SELECT 1 FROM public.inventory_movements sale
         WHERE sale.reference_type='order'
           AND sale.reference_id=o.id
           AND sale.movement_type='sale'
      )
    GROUP BY o.id,b.id,b.product_id,b.warehouse_id,b.batch_number,b.expiry_date,b.quantity_reserved
    HAVING pg_catalog.sum(
      CASE WHEN im.movement_type='reserve' THEN im.quantity
           WHEN im.movement_type='release_reservation' THEN -im.quantity
           ELSE 0 END
    )>0
  ),
  eligible_orders AS MATERIALIZED (
    SELECT
      o.id,
      o.order_number,
      o.status,
      o.created_at,
      pg_catalog.sum(l.reserved_quantity)::numeric(15,3) AS expired_reserved_quantity,
      pg_catalog.count(*)::integer AS expired_lot_count,
      count(DISTINCT l.product_id)::integer AS affected_product_count,
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'batch_id',l.batch_id,
          'batch_number',l.batch_number,
          'expiry_date',l.expiry_date,
          'reserved_quantity',l.reserved_quantity::text,
          'batch_reserved_quantity',l.batch_reserved_quantity::text,
          'reservation_matches_batch',l.batch_reserved_quantity IS NOT DISTINCT FROM (
            SELECT coalesce(pg_catalog.sum(active_batch_reservations.reserved_quantity),0)::numeric(15,3)
              FROM (
                SELECT pg_catalog.sum(
                  CASE WHEN reservation_movement.movement_type='reserve' THEN reservation_movement.quantity
                       WHEN reservation_movement.movement_type='release_reservation' THEN -reservation_movement.quantity
                       ELSE 0 END
                )::numeric(15,3) AS reserved_quantity
                  FROM public.inventory_movements reservation_movement
                  JOIN public.orders active_order
                    ON active_order.id=reservation_movement.reference_id
                   AND active_order.organization_id=v_org
                 WHERE reservation_movement.reference_type='order'
                   AND reservation_movement.inventory_batch_id=l.batch_id
                   AND reservation_movement.movement_type IN ('reserve','release_reservation')
                   AND active_order.status IN ('confirmed','processing')
                   AND NOT EXISTS (
                     SELECT 1 FROM public.inventory_movements sale
                      WHERE sale.reference_type='order'
                        AND sale.reference_id=active_order.id
                        AND sale.movement_type='sale'
                   )
                 GROUP BY reservation_movement.reference_id
              ) active_batch_reservations
          ) AND NOT EXISTS (
            SELECT 1
              FROM public.inventory_movements negative_movement
              JOIN public.orders negative_order
                ON negative_order.id=negative_movement.reference_id
               AND negative_order.organization_id=v_org
             WHERE negative_movement.reference_type='order'
               AND negative_movement.inventory_batch_id=l.batch_id
               AND negative_movement.movement_type IN ('reserve','release_reservation')
               AND negative_order.status IN ('confirmed','processing')
               AND NOT EXISTS (
                 SELECT 1 FROM public.inventory_movements sale
                  WHERE sale.reference_type='order'
                    AND sale.reference_id=negative_order.id
                    AND sale.movement_type='sale'
               )
             GROUP BY negative_movement.reference_id
            HAVING pg_catalog.sum(
              CASE WHEN negative_movement.movement_type='reserve' THEN negative_movement.quantity
                   WHEN negative_movement.movement_type='release_reservation' THEN -negative_movement.quantity
                   ELSE 0 END
            )<0
          ),
          'reservation_matches_balance',coalesce((
            SELECT balance.quantity_reserved IS NOT DISTINCT FROM (
              SELECT coalesce(pg_catalog.sum(active_balance_reservations.reserved_quantity),0)::numeric(15,3)
                FROM (
                  SELECT pg_catalog.sum(
                    CASE WHEN reservation_movement.movement_type='reserve' THEN reservation_movement.quantity
                         WHEN reservation_movement.movement_type='release_reservation' THEN -reservation_movement.quantity
                         ELSE 0 END
                  )::numeric(15,3) AS reserved_quantity
                    FROM public.inventory_movements reservation_movement
                    JOIN public.orders active_order
                      ON active_order.id=reservation_movement.reference_id
                     AND active_order.organization_id=v_org
                   WHERE reservation_movement.reference_type='order'
                     AND reservation_movement.product_id=l.product_id
                     AND reservation_movement.warehouse_id=l.warehouse_id
                     AND reservation_movement.movement_type IN ('reserve','release_reservation')
                     AND active_order.status IN ('confirmed','processing')
                     AND NOT EXISTS (
                       SELECT 1 FROM public.inventory_movements sale
                        WHERE sale.reference_type='order'
                          AND sale.reference_id=active_order.id
                          AND sale.movement_type='sale'
                     )
                   GROUP BY reservation_movement.reference_id
                ) active_balance_reservations
            )
              FROM public.inventory_balances balance
             WHERE balance.product_id=l.product_id AND balance.warehouse_id=l.warehouse_id
              AND NOT EXISTS (
               SELECT 1
                 FROM public.inventory_movements negative_movement
                 JOIN public.orders negative_order
                   ON negative_order.id=negative_movement.reference_id
                  AND negative_order.organization_id=v_org
                WHERE negative_movement.reference_type='order'
                  AND negative_movement.product_id=l.product_id
                  AND negative_movement.warehouse_id=l.warehouse_id
                  AND negative_movement.movement_type IN ('reserve','release_reservation')
                  AND negative_order.status IN ('confirmed','processing')
                  AND NOT EXISTS (
                    SELECT 1 FROM public.inventory_movements sale
                     WHERE sale.reference_type='order'
                       AND sale.reference_id=negative_order.id
                       AND sale.movement_type='sale'
                  )
                GROUP BY negative_movement.reference_id
               HAVING pg_catalog.sum(
                 CASE WHEN negative_movement.movement_type='reserve' THEN negative_movement.quantity
                      WHEN negative_movement.movement_type='release_reservation' THEN -negative_movement.quantity
                      ELSE 0 END
               )<0
             )
          ),false),
          'product_id',p.id,
          'item_code',p.item_code,
          'product_name',p.name,
          'warehouse_id',w.id,
          'warehouse_name',w.name,
          'replacement_available_quantity',(
            SELECT coalesce(pg_catalog.sum(replacement.quantity_on_hand-replacement.quantity_reserved),0)::numeric(15,3)::text
              FROM public.inventory_batches replacement
              JOIN public.warehouses replacement_warehouse
                ON replacement_warehouse.id=replacement.warehouse_id
               AND replacement_warehouse.organization_id=replacement.organization_id
               AND replacement_warehouse.is_active=true
             WHERE replacement.organization_id=v_org
               AND replacement.product_id=l.product_id
               AND replacement.quantity_on_hand>replacement.quantity_reserved
               AND (replacement.expiry_date IS NULL OR replacement.expiry_date>=v_today)
               AND public.current_actor_has_capability(
                 'inventory.order_reservation.reallocate',replacement.warehouse_id)
          )
        )
        ORDER BY l.expiry_date,l.product_id,l.warehouse_id,l.batch_id
      ) AS expired_lots
    FROM public.orders o
    JOIN outstanding_expired_lots l ON l.order_id=o.id
    JOIN public.products p
      ON p.id=l.product_id AND p.organization_id=v_org
    JOIN public.warehouses w
      ON w.id=l.warehouse_id AND w.organization_id=v_org
    GROUP BY o.id,o.order_number,o.status,o.created_at
    HAVING pg_catalog.bool_and(
      public.current_actor_has_capability(
        'inventory.order_reservation.reallocate',l.warehouse_id)
    )
  ),
  page_orders AS MATERIALIZED (
    SELECT *
      FROM eligible_orders
     ORDER BY created_at,id
     LIMIT p_limit
     OFFSET p_offset
  )
  SELECT
    (SELECT pg_catalog.count(*) FROM eligible_orders),
    coalesce((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'order_id',page.id,
          'order_number',page.order_number,
          'status',page.status,
          'created_at',page.created_at,
          'expired_reserved_quantity',page.expired_reserved_quantity::text,
          'expired_lot_count',page.expired_lot_count,
          'affected_product_count',page.affected_product_count,
          'expired_lots',page.expired_lots
        )
        ORDER BY page.created_at,page.id
      )
      FROM page_orders page
    ),'[]'::jsonb)
    INTO v_total,v_orders;

  RETURN pg_catalog.jsonb_build_object(
    'orders',v_orders,
    'total',v_total,
    'limit',p_limit,
    'offset',p_offset,
    'has_more',v_total>(p_offset::bigint+p_limit::bigint),
    'as_of',pg_catalog.statement_timestamp()
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_orders_with_expired_fefo_reservations(integer,integer)
  FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.list_orders_with_expired_fefo_reservations(integer,integer)
  TO authenticated;
COMMENT ON FUNCTION public.list_orders_with_expired_fefo_reservations(integer,integer) IS
  'Manager/admin work queue for confirmed/processing orders with positive net reservations in expired FEFO batches; returns only scoped safe batch facts and in-date replacement availability from one statement snapshot.';

-- SOURCE: 20261203190000_erp_sync_status_failure_audit.sql
CREATE TABLE public.erp_sync_failures (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  scope_key text NOT NULL CHECK (scope_key ~ '^[0-9a-f]{64}$'),
  provider text NOT NULL CHECK (provider IN ('onyx_pro','al_mutakamel')),
  company_external_id text NOT NULL CHECK (length(btrim(company_external_id)) BETWEEN 1 AND 256),
  branch_external_id text NOT NULL CHECK (length(btrim(branch_external_id)) BETWEEN 1 AND 256),
  warehouse_external_id text,
  currency_code text,
  object_type text NOT NULL CHECK (object_type IN (
    'products','customers','warehouses','stock_balances','product_units','product_prices',
    'customer_financial_documents','customer_payment_receipts','customer_statement_entries'
  )),
  error_code text NOT NULL CHECK (error_code ~ '^[A-Z][A-Z0-9_]{0,63}$'),
  http_status integer NOT NULL CHECK (http_status BETWEEN 400 AND 599),
  retryable boolean NOT NULL,
  recorded_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  CHECK (warehouse_external_id IS NULL OR length(btrim(warehouse_external_id)) BETWEEN 1 AND 256),
  CHECK (currency_code IS NULL OR currency_code ~ '^[A-Z]{3}$'),
  CHECK (object_type NOT IN ('customer_financial_documents','customer_payment_receipts','customer_statement_entries') OR currency_code IS NOT NULL)
);
GRANT ALL ON TABLE public."erp_sync_failures" TO service_role;
CREATE INDEX erp_sync_failures_scope_recent_idx
  ON public.erp_sync_failures(organization_id,scope_key,recorded_at DESC,id DESC);
ALTER TABLE public.erp_sync_failures ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.erp_sync_failures FORCE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.erp_sync_failures FROM PUBLIC,anon,authenticated,service_role;
COMMENT ON TABLE public.erp_sync_failures IS
  'Append-only redacted ERP read-attempt failure ledger. Stores scope and error metadata only, never payloads, credentials, cursors or customer data.';
CREATE OR REPLACE FUNCTION public.record_erp_sync_failure(
  p_organization_id uuid,
  p_scope_key text,
  p_provider text,
  p_company_external_id text,
  p_branch_external_id text,
  p_warehouse_external_id text,
  p_currency_code text,
  p_object_type text,
  p_error_code text,
  p_http_status integer,
  p_retryable boolean
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_id uuid;
  v_checkpoint public.erp_sync_checkpoints%ROWTYPE;
  v_has_checkpoint boolean:=false;
BEGIN
  IF coalesce(auth.role(),'')<>'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='service-role ERP failure audit required';
  END IF;
  IF p_organization_id IS NULL
     OR p_scope_key IS NULL OR p_scope_key !~ '^[0-9a-f]{64}$'
     OR p_provider IS NULL OR p_provider NOT IN ('onyx_pro','al_mutakamel')
     OR p_company_external_id IS NULL OR length(btrim(p_company_external_id)) NOT BETWEEN 1 AND 256
     OR p_branch_external_id IS NULL OR length(btrim(p_branch_external_id)) NOT BETWEEN 1 AND 256
     OR (p_warehouse_external_id IS NOT NULL AND length(btrim(p_warehouse_external_id)) NOT BETWEEN 1 AND 256)
     OR (p_currency_code IS NOT NULL AND p_currency_code !~ '^[A-Z]{3}$')
     OR p_object_type IS NULL OR p_object_type NOT IN (
       'products','customers','warehouses','stock_balances','product_units','product_prices',
       'customer_financial_documents','customer_payment_receipts','customer_statement_entries'
     )
     OR (p_object_type IN ('customer_financial_documents','customer_payment_receipts','customer_statement_entries') AND p_currency_code IS NULL)
     OR p_error_code IS NULL OR p_error_code !~ '^[A-Z][A-Z0-9_]{0,63}$'
     OR p_http_status IS NULL OR p_http_status NOT BETWEEN 400 AND 599
     OR p_retryable IS NULL
  THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid ERP failure scope and safe error metadata are required';
  END IF;

  SELECT checkpoint.* INTO v_checkpoint
    FROM public.erp_sync_checkpoints checkpoint
   WHERE checkpoint.organization_id=p_organization_id
     AND checkpoint.scope_key=p_scope_key
   FOR SHARE;
  v_has_checkpoint:=FOUND;
  IF v_has_checkpoint AND (
       v_checkpoint.provider IS DISTINCT FROM p_provider
       OR v_checkpoint.company_external_id IS DISTINCT FROM btrim(p_company_external_id)
       OR v_checkpoint.branch_external_id IS DISTINCT FROM btrim(p_branch_external_id)
       OR v_checkpoint.warehouse_external_id IS DISTINCT FROM nullif(btrim(coalesce(p_warehouse_external_id,'')),'')
       OR v_checkpoint.currency_code IS DISTINCT FROM p_currency_code
       OR v_checkpoint.object_type IS DISTINCT FROM p_object_type
     )
  THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='ERP failure audit scope hash is bound to different checkpoint metadata';
  END IF;

  INSERT INTO public.erp_sync_failures(
    organization_id,scope_key,provider,company_external_id,branch_external_id,
    warehouse_external_id,currency_code,object_type,error_code,http_status,retryable
  ) VALUES (
    p_organization_id,p_scope_key,p_provider,btrim(p_company_external_id),btrim(p_branch_external_id),
    nullif(btrim(coalesce(p_warehouse_external_id,'')),''),p_currency_code,p_object_type,
    p_error_code,p_http_status,p_retryable
  ) RETURNING id INTO v_id;
  RETURN v_id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.get_erp_sync_scope_status(
  p_organization_id uuid,
  p_scope_key text,
  p_provider text,
  p_company_external_id text,
  p_branch_external_id text,
  p_warehouse_external_id text,
  p_currency_code text,
  p_object_type text,
  p_limit integer,
  p_offset integer
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_checkpoint public.erp_sync_checkpoints%ROWTYPE;
  v_has_checkpoint boolean:=false;
  v_state text:='never_read';
  v_last_successful_read_at timestamptz;
  v_receipts jsonb;
  v_failure_records jsonb;
  v_failure_total bigint;
BEGIN
  IF coalesce(auth.role(),'')<>'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='service-role ERP scope status required';
  END IF;
  IF p_organization_id IS NULL
     OR p_scope_key IS NULL OR p_scope_key !~ '^[0-9a-f]{64}$'
     OR p_provider IS NULL OR p_provider NOT IN ('onyx_pro','al_mutakamel')
     OR p_company_external_id IS NULL OR length(btrim(p_company_external_id)) NOT BETWEEN 1 AND 256
     OR p_branch_external_id IS NULL OR length(btrim(p_branch_external_id)) NOT BETWEEN 1 AND 256
     OR (p_warehouse_external_id IS NOT NULL AND length(btrim(p_warehouse_external_id)) NOT BETWEEN 1 AND 256)
     OR (p_currency_code IS NOT NULL AND p_currency_code !~ '^[A-Z]{3}$')
     OR p_object_type IS NULL OR p_object_type NOT IN (
       'products','customers','warehouses','stock_balances','product_units','product_prices',
       'customer_financial_documents','customer_payment_receipts','customer_statement_entries'
     )
     OR (p_object_type IN ('customer_financial_documents','customer_payment_receipts','customer_statement_entries') AND p_currency_code IS NULL)
     OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 5000
  THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid ERP status scope and pagination are required';
  END IF;

  SELECT checkpoint.* INTO v_checkpoint
    FROM public.erp_sync_checkpoints checkpoint
   WHERE checkpoint.organization_id=p_organization_id
     AND checkpoint.scope_key=p_scope_key;
  v_has_checkpoint:=FOUND;

  IF v_has_checkpoint THEN
    IF v_checkpoint.provider IS DISTINCT FROM p_provider
       OR v_checkpoint.company_external_id IS DISTINCT FROM btrim(p_company_external_id)
       OR v_checkpoint.branch_external_id IS DISTINCT FROM btrim(p_branch_external_id)
       OR v_checkpoint.warehouse_external_id IS DISTINCT FROM nullif(btrim(coalesce(p_warehouse_external_id,'')),'')
       OR v_checkpoint.currency_code IS DISTINCT FROM p_currency_code
       OR v_checkpoint.object_type IS DISTINCT FROM p_object_type
    THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='ERP status scope hash is bound to different metadata';
    END IF;
    v_state:=CASE
      WHEN v_checkpoint.cursor_ciphertext IS NOT NULL THEN 'in_progress'
      WHEN v_checkpoint.completed_watermark IS NOT NULL THEN 'complete'
      ELSE 'initialized'
    END;
    SELECT max(receipt.recorded_at) INTO v_last_successful_read_at
      FROM public.erp_sync_page_receipts receipt
     WHERE receipt.organization_id=p_organization_id
       AND receipt.scope_key=p_scope_key
       AND receipt.completed IS TRUE;
    v_receipts:=public.list_erp_sync_page_receipts(
      p_organization_id,p_scope_key,p_provider,btrim(p_company_external_id),btrim(p_branch_external_id),
      nullif(btrim(coalesce(p_warehouse_external_id,'')),''),p_currency_code,p_object_type,p_limit,p_offset
    );
  ELSE
    v_receipts:=jsonb_build_object(
      'records','[]'::jsonb,'total',0,'limit',p_limit,'offset',p_offset,
      'checkpoint_version',0,'has_cursor',false
    );
  END IF;

  SELECT count(*) INTO v_failure_total
    FROM public.erp_sync_failures failure
   WHERE failure.organization_id=p_organization_id
     AND failure.scope_key=p_scope_key
     AND failure.provider=p_provider
     AND failure.company_external_id=btrim(p_company_external_id)
     AND failure.branch_external_id=btrim(p_branch_external_id)
     AND failure.warehouse_external_id IS NOT DISTINCT FROM nullif(btrim(coalesce(p_warehouse_external_id,'')),'')
     AND failure.currency_code IS NOT DISTINCT FROM p_currency_code
     AND failure.object_type=p_object_type;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
      'error_code',page.error_code,
      'http_status',page.http_status,
      'retryable',page.retryable,
      'recorded_at',page.recorded_at
    ) ORDER BY page.recorded_at DESC,page.id DESC),'[]'::jsonb)
    INTO v_failure_records
    FROM (
      SELECT failure.id,failure.error_code,failure.http_status,failure.retryable,failure.recorded_at
        FROM public.erp_sync_failures failure
       WHERE failure.organization_id=p_organization_id
         AND failure.scope_key=p_scope_key
         AND failure.provider=p_provider
         AND failure.company_external_id=btrim(p_company_external_id)
         AND failure.branch_external_id=btrim(p_branch_external_id)
         AND failure.warehouse_external_id IS NOT DISTINCT FROM nullif(btrim(coalesce(p_warehouse_external_id,'')),'')
         AND failure.currency_code IS NOT DISTINCT FROM p_currency_code
         AND failure.object_type=p_object_type
       ORDER BY failure.recorded_at DESC,failure.id DESC
       LIMIT p_limit OFFSET p_offset
    ) page;

  RETURN jsonb_build_object(
    'state',v_state,
    'checkpoint_version',CASE WHEN v_has_checkpoint THEN v_checkpoint.version ELSE 0 END,
    'has_cursor',CASE WHEN v_has_checkpoint THEN v_checkpoint.cursor_ciphertext IS NOT NULL ELSE false END,
    'pending_watermark',CASE WHEN v_has_checkpoint THEN v_checkpoint.pending_watermark ELSE NULL END,
    'completed_watermark',CASE WHEN v_has_checkpoint THEN v_checkpoint.completed_watermark ELSE NULL END,
    'last_successful_read_at',v_last_successful_read_at,
    'receipts',v_receipts,
    'failures',jsonb_build_object(
      'records',v_failure_records,'total',v_failure_total,'limit',p_limit,'offset',p_offset
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.record_erp_sync_failure(uuid,text,text,text,text,text,text,text,text,integer,boolean) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.get_erp_sync_scope_status(uuid,text,text,text,text,text,text,text,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.record_erp_sync_failure(uuid,text,text,text,text,text,text,text,text,integer,boolean) TO service_role;
GRANT EXECUTE ON FUNCTION public.get_erp_sync_scope_status(uuid,text,text,text,text,text,text,text,integer,integer) TO service_role;

-- SOURCE: 20261204200000_decision_outcome_transition_event_snapshot.sql
DO $decision_outcome_transition_snapshot$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public.command_decision_outcome(uuid,text,text,integer,text,text,uuid,jsonb)'
  );
  v_before text;
  v_after text;
  v_old_block text :=
    '  v_new_snapshot:=public._decision_outcome_snapshot(v_org,p_outcome_id);'
    || pg_catalog.chr(10)
    || '  v_result:=pg_catalog.jsonb_build_object(''ok'',true,''duplicate'',false,''outcome'',v_new_snapshot);';
  v_new_block text :=
    '  v_new_snapshot:=public._decision_outcome_snapshot(v_org,p_outcome_id);'
    || pg_catalog.chr(10)
    || '  -- The new event is committed immediately after this response snapshot is stored.'
    || pg_catalog.chr(10)
    || '  -- Project it now so both the first response and idempotent replay are complete.'
    || pg_catalog.chr(10)
    || '  v_new_snapshot := v_new_snapshot || pg_catalog.jsonb_build_object('
    || pg_catalog.chr(10)
    || '    ''eventCount'',v_version + 1,'
    || pg_catalog.chr(10)
    || '    ''history'',coalesce(v_new_snapshot->''history'',''[]''::jsonb) || pg_catalog.jsonb_build_array('
    || pg_catalog.chr(10)
    || '      pg_catalog.jsonb_build_object('
    || pg_catalog.chr(10)
    || '        ''id'',p_event_id,'
    || pg_catalog.chr(10)
    || '        ''type'',p_event_type,'
    || pg_catalog.chr(10)
    || '        ''version'',v_version + 1,'
    || pg_catalog.chr(10)
    || '        ''actor'',pg_catalog.jsonb_build_object(''id'',v_actor::text,''role'',v_role),'
    || pg_catalog.chr(10)
    || '        ''at'',pg_catalog.now(),'
    || pg_catalog.chr(10)
    || '        ''reason'',v_payload->>''reason'','
    || pg_catalog.chr(10)
    || '        ''owner'',v_payload->>''ownerProfileId'','
    || pg_catalog.chr(10)
    || '        ''idempotencyKey'',p_idempotency_key'
    || pg_catalog.chr(10)
    || '      )'
    || pg_catalog.chr(10)
    || '    )'
    || pg_catalog.chr(10)
    || '  );'
    || pg_catalog.chr(10)
    || '  v_result:=pg_catalog.jsonb_build_object(''ok'',true,''duplicate'',false,''outcome'',v_new_snapshot);';
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION 'command_decision_outcome(uuid,text,text,integer,text,text,uuid,jsonb) is required';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after,v_new_block)=0 THEN
    IF pg_catalog.strpos(v_after,v_old_block)=0 THEN
      RAISE EXCEPTION 'decision outcome transition response snapshot anchor is missing';
    END IF;
    v_after := pg_catalog.replace(v_after,v_old_block,v_new_block);
  END IF;

  IF pg_catalog.strpos(v_after,v_new_block)=0 THEN
    RAISE EXCEPTION 'decision outcome command response does not include the committed event snapshot';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;
END
$decision_outcome_transition_snapshot$;
COMMENT ON FUNCTION public.command_decision_outcome(uuid,text,text,integer,text,text,uuid,jsonb) IS
  'Executes tenant-scoped decision transitions with source-validated MEASURE; the atomic response and idempotency result include the new append-only event so history, version and eventCount remain aligned.';

-- SOURCE: 20261204210000_admin_import_snapshot_application_row_replay_guards.sql
create or replace function public.apply_admin_import_snapshot(
  p_snapshot_id uuid,
  p_import_kind text,
  p_idempotency_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_snapshot public.onyx_snapshots%rowtype;
  v_prior public.admin_import_application_runs%rowtype;
  v_row public.onyx_snapshot_rows%rowtype;
  v_row_count integer := 0;
  v_created integer := 0;
  v_skipped integer := 0;
  v_rejected integer := 0;
  v_price_review integer := 0;
  v_category_review integer := 0;
  v_stock_pending integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_seen_codes text[] := array[]::text[];
  v_code text;
  v_name text;
  v_unit text;
  v_business_name text;
  v_category_name text;
  v_category_id uuid;
  v_base_text text;
  v_vip_text text;
  v_wholesale_text text;
  v_retail_text text;
  v_base numeric(14,2);
  v_vip numeric(14,2);
  v_wholesale numeric(14,2);
  v_retail numeric(14,2);
  v_prices_complete boolean;
  v_customer_id uuid;
  v_product_result jsonb;
  v_payload jsonb;
  v_job_status text;
  v_job_type text;
  v_result jsonb;
begin
  if auth.uid() is null or v_actor is null or v_org is null
     or not exists (
       select 1 from public.profiles p
        where p.id = v_actor and p.auth_user_id = auth.uid()
          and p.organization_id = v_org and p.is_active
     )
     or not exists (
       select 1 from public.user_roles r
        where r.profile_id = v_actor and r.role in ('admin', 'manager')
     ) then
    raise exception using errcode = '42501', message = 'active admin or manager required to apply an import snapshot';
  end if;

  if p_snapshot_id is null
     or p_import_kind is null
     or p_import_kind not in ('products', 'customers')
     or coalesce(p_idempotency_key, '') !~ '^[A-Za-z0-9_-]{16,128}$' then
    raise exception using errcode = '22023', message = 'snapshot, import kind, and valid idempotency key are required';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':admin-import:' || p_import_kind || ':' || p_snapshot_id::text, 0)
  );

  -- Resolve the source snapshot and its tenant-scoped import job before checking
  -- idempotent replay. The requested target type must never override source identity.
  select s.* into v_snapshot
    from public.onyx_snapshots s
   where s.id = p_snapshot_id
     and s.organization_id = v_org
     and s.status = 'ready'
   for share;

  if not found or v_snapshot.data_quality_score < 75 then
    raise exception using errcode = '22023', message = 'only a ready Onyx snapshot with quality score 75 or higher can be applied';
  end if;

  select j.status, j.job_type
    into v_job_status, v_job_type
    from public.import_jobs j
   where j.id = v_snapshot.source_import_job_id
     and j.organization_id = v_org
   for share;

  if not found or v_job_status not in ('completed', 'completed_with_warnings') then
    raise exception using errcode = '22023', message = 'source import job is not in an accepted terminal state';
  end if;

  if (p_import_kind = 'customers' and v_job_type <> 'unified_import_customers')
     or (p_import_kind = 'products' and v_job_type not in ('unified_import_products', 'unified_import')) then
    raise exception using errcode = '22023',
      message = 'selected import kind does not match the snapshot source job type';
  end if;

  select r.* into v_prior
    from public.admin_import_application_runs r
   where r.organization_id = v_org
     and r.snapshot_id = p_snapshot_id
     and r.import_kind = p_import_kind
   for update;

  if found then
    if v_prior.idempotency_key is distinct from p_idempotency_key then
      raise exception using errcode = '22023',
        message = 'this snapshot was already applied; create a new snapshot version to retry';
    end if;
    return v_prior.result || pg_catalog.jsonb_build_object('idempotent_replay', true);
  end if;

  select count(*)::integer into v_row_count
    from public.onyx_snapshot_rows r
   where r.snapshot_id = v_snapshot.id
     and r.organization_id = v_org;

  if v_row_count = 0 or v_row_count <> v_snapshot.row_count or v_row_count > 5000 then
    raise exception using errcode = '22023', message = 'snapshot row count is empty, inconsistent, or exceeds the 5000-row application limit';
  end if;

  for v_row in
    select r.* from public.onyx_snapshot_rows r
     where r.snapshot_id = v_snapshot.id
       and r.organization_id = v_org
     order by r.row_number, r.id
  loop
    if v_row.status not in ('valid', 'warning') then
      v_rejected := v_rejected + 1;
      if pg_catalog.jsonb_array_length(v_errors) < 50 then
        v_errors := v_errors || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'source_row_not_valid')
        );
      end if;
      continue;
    end if;

    if p_import_kind = 'products' then
      v_code := pg_catalog.upper(pg_catalog.btrim(coalesce(v_row.data->>'item_code', v_row.canonical_key, '')));
      v_name := pg_catalog.btrim(coalesce(v_row.data->>'product_name', v_row.data->>'name', ''));
      v_unit := pg_catalog.btrim(coalesce(v_row.data->>'unit', ''));

      if v_code = '' or pg_catalog.length(v_code) > 100
         or v_name = '' or pg_catalog.length(v_name) > 200
         or v_unit = '' or pg_catalog.length(v_unit) > 40 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'product_code_name_or_unit_missing_or_invalid')
          );
        end if;
        continue;
      end if;

      if v_code = any(v_seen_codes) or exists (
        select 1 from public.products p
         where p.organization_id = v_org and pg_catalog.upper(pg_catalog.btrim(p.item_code)) = v_code
      ) then
        v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
        v_skipped := v_skipped + 1;
        continue;
      end if;
      v_category_id := null;
      v_category_name := nullif(pg_catalog.btrim(coalesce(v_row.data->>'category_name', '')), '');
      if v_category_name is not null then
        select c.id into v_category_id
          from public.categories c
         where c.organization_id = v_org
           and c.is_active
           and pg_catalog.lower(pg_catalog.btrim(c.name)) = pg_catalog.lower(v_category_name)
         order by c.id
         limit 1;
      end if;
      if v_category_id is null then
        v_category_review := v_category_review + 1;
      end if;

      v_base_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'base_price', '')), '');
      v_vip_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_wholesale_of_wholesale', '')), '');
      v_wholesale_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_wholesale', '')), '');
      v_retail_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_retail', '')), '');
      v_prices_complete :=
        coalesce(v_base_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$'
        and coalesce(v_vip_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$'
        and coalesce(v_wholesale_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$'
        and coalesce(v_retail_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$';

      if v_prices_complete then
        v_prices_complete := v_base_text::numeric > 0
          and v_vip_text::numeric > 0
          and v_wholesale_text::numeric > 0
          and v_retail_text::numeric > 0;
      end if;

      if not v_prices_complete then
        -- Keep the source row in the immutable review snapshot. Never invent zero
        -- values for missing tier prices and never create a product that could leak them.
        v_price_review := v_price_review + 1;
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object(
              'row_number', v_row.row_number,
              'reason', 'product_price_tiers_missing_or_invalid_review_required'
            )
          );
        end if;
        continue;
      end if;

      v_base := v_base_text::numeric;
      v_vip := v_vip_text::numeric;
      v_wholesale := v_wholesale_text::numeric;
      v_retail := v_retail_text::numeric;

      v_payload := pg_catalog.jsonb_build_object(
        'name', v_name,
        'item_code', v_code,
        'barcode', nullif(pg_catalog.btrim(coalesce(v_row.data->>'barcode', '')), ''),
        'unit', v_unit,
        'description', nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'description', '')), 2000), ''),
        'category_id', v_category_id,
        'base_price', v_base,
        'price_wholesale_of_wholesale', v_vip,
        'price_wholesale', v_wholesale,
        'price_retail', v_retail,
        'status', 'inactive'
      );

      begin
        v_product_result := public.save_admin_catalog_product(null, v_payload);
        v_created := v_created + 1;
        v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
        if coalesce(v_row.data->>'warehouse_name', '') <> ''
           and coalesce(v_row.data->>'quantity', '') <> '' then
          v_stock_pending := v_stock_pending + 1;
        end if;
      exception when others then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object(
              'row_number', v_row.row_number,
              'reason', pg_catalog.left(SQLERRM, 240)
            )
          );
        end if;
      end;

    else
      v_code := pg_catalog.upper(pg_catalog.btrim(coalesce(v_row.data->>'customer_code', v_row.canonical_key, '')));
      v_business_name := pg_catalog.btrim(coalesce(v_row.data->>'business_name', v_row.data->>'customer_name', ''));

      if v_code = '' or pg_catalog.length(v_code) > 100
         or v_business_name = '' or pg_catalog.length(v_business_name) > 200 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'customer_code_or_business_name_missing_or_invalid')
          );
        end if;
        continue;
      end if;

      if v_code = any(v_seen_codes) or exists (
        select 1 from public.customers c
         where c.organization_id = v_org and pg_catalog.upper(pg_catalog.btrim(c.customer_code)) = v_code
      ) then
        v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
        v_skipped := v_skipped + 1;
        continue;
      end if;
      v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);

      if pg_catalog.length(coalesce(v_row.data->>'phone', '')) > 50
         or pg_catalog.length(coalesce(v_row.data->>'email', '')) > 254
         or pg_catalog.length(coalesce(v_row.data->>'address', '')) > 500 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'customer_contact_field_too_long')
          );
        end if;
        continue;
      end if;

      begin
        insert into public.customers(
          organization_id, customer_code, business_name, contact_name, phone, email, address,
          tier, status
        ) values (
          v_org,
          v_code,
          v_business_name,
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'contact_name', '')), 120), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'phone', '')), 50), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'email', '')), 254), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'address', '')), 500), ''),
          'retail',
          'pending'
        )
        returning id into v_customer_id;

        insert into public.audit_logs(
          organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
        ) values (
          v_org, v_actor, 'customer.imported_pending', 'customer', v_customer_id, '{}'::jsonb,
          pg_catalog.jsonb_build_object(
            'customer_code', v_code,
            'business_name', v_business_name,
            'tier', 'retail',
            'status', 'pending',
            'source_snapshot_id', p_snapshot_id
          )
        );
        v_created := v_created + 1;
      exception when others then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object(
              'row_number', v_row.row_number,
              'reason', pg_catalog.left(SQLERRM, 240)
            )
          );
        end if;
      end;
    end if;
  end loop;

  if v_created = 0 and v_skipped = 0 then
    raise exception using errcode = '22023',
      message = 'no valid rows matched the selected import type; choose the correct type or repair the source file';
  end if;

  v_result := pg_catalog.jsonb_build_object(
    'snapshot_id', p_snapshot_id,
    'import_kind', p_import_kind,
    'source_rows', v_row_count,
    'created', v_created,
    'skipped_duplicates', v_skipped,
    'rejected', v_rejected,
    'products_needing_price_review', case when p_import_kind = 'products' then v_price_review else 0 end,
    'products_needing_category_review', case when p_import_kind = 'products' then v_category_review else 0 end,
    'stock_rows_pending_reconciliation', case when p_import_kind = 'products' then v_stock_pending else 0 end,
    'row_errors_truncated', v_rejected > pg_catalog.jsonb_array_length(v_errors),
    'row_errors', v_errors,
    'status', 'applied',
    'idempotent_replay', false
  );

  insert into public.admin_import_application_runs(
    organization_id, snapshot_id, import_kind, idempotency_key, created_by, result
  ) values (
    v_org, p_snapshot_id, p_import_kind, p_idempotency_key, v_actor, v_result
  );

  insert into public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) values (
    v_org, v_actor, 'catalog.import_snapshot_applied', 'onyx_snapshot', p_snapshot_id, '{}'::jsonb,
    v_result
  );

  return v_result;
end;
$function$;
COMMENT ON FUNCTION public.apply_admin_import_snapshot(uuid,text,text) IS
  'Tenant-scoped, source-kind-bound, idempotent Onyx snapshot application. Product row identity is reserved only after canonical product creation succeeds; incomplete-price and failed rows cannot suppress a later valid duplicate. Snapshot replay requires the original idempotency key. Missing price tiers remain withheld and are never coerced to zero.';

-- SOURCE: 20261205093000_admin_import_product_snapshot_upsert.sql
create or replace function public.apply_admin_import_snapshot(
  p_snapshot_id uuid,
  p_import_kind text,
  p_idempotency_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_snapshot public.onyx_snapshots%rowtype;
  v_prior public.admin_import_application_runs%rowtype;
  v_row public.onyx_snapshot_rows%rowtype;
  v_row_count integer := 0;
  v_created integer := 0;
  v_updated integer := 0;
  v_skipped integer := 0;
  v_rejected integer := 0;
  v_price_review integer := 0;
  v_category_review integer := 0;
  v_stock_pending integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_seen_codes text[] := array[]::text[];
  v_code text;
  v_name text;
  v_unit text;
  v_business_name text;
  v_category_name text;
  v_category_id uuid;
  v_base_text text;
  v_vip_text text;
  v_wholesale_text text;
  v_retail_text text;
  v_base numeric(14,2);
  v_vip numeric(14,2);
  v_wholesale numeric(14,2);
  v_retail numeric(14,2);
  v_source_base numeric(14,2);
  v_source_vip numeric(14,2);
  v_source_wholesale numeric(14,2);
  v_source_retail numeric(14,2);
  v_base_valid boolean := false;
  v_vip_valid boolean := false;
  v_wholesale_valid boolean := false;
  v_retail_valid boolean := false;
  v_prices_complete boolean;
  v_existing_product_count integer := 0;
  v_existing_product public.products%rowtype;
  v_current_prices record;
  v_barcode text;
  v_description text;
  v_customer_id uuid;
  v_product_result jsonb;
  v_payload jsonb;
  v_job_status text;
  v_job_type text;
  v_result jsonb;
begin
  if auth.uid() is null or v_actor is null or v_org is null
     or not exists (
       select 1 from public.profiles p
        where p.id = v_actor and p.auth_user_id = auth.uid()
          and p.organization_id = v_org and p.is_active
     )
     or not exists (
       select 1 from public.user_roles r
        where r.profile_id = v_actor and r.role in ('admin', 'manager')
     ) then
    raise exception using errcode = '42501', message = 'active admin or manager required to apply an import snapshot';
  end if;

  if p_snapshot_id is null
     or p_import_kind is null
     or p_import_kind not in ('products', 'customers')
     or coalesce(p_idempotency_key, '') !~ '^[A-Za-z0-9_-]{16,128}$'
     or (pg_catalog.left(p_idempotency_key, 16) = 'import_snapshot_' and p_idempotency_key is distinct from
       'import_snapshot_' || pg_catalog.lower(p_snapshot_id::text) || '_' || p_import_kind) then
    raise exception using errcode = '22023', message = 'snapshot, import kind, and valid idempotency key are required';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':admin-import:' || p_import_kind || ':' || p_snapshot_id::text, 0)
  );

  -- Resolve the source snapshot and its tenant-scoped import job before checking
  -- idempotent replay. The requested target type must never override source identity.
  select s.* into v_snapshot
    from public.onyx_snapshots s
   where s.id = p_snapshot_id
     and s.organization_id = v_org
     and s.status = 'ready'
   for share;

  if not found or v_snapshot.data_quality_score < 75 then
    raise exception using errcode = '22023', message = 'only a ready Onyx snapshot with quality score 75 or higher can be applied';
  end if;

  select j.status, j.job_type
    into v_job_status, v_job_type
    from public.import_jobs j
   where j.id = v_snapshot.source_import_job_id
     and j.organization_id = v_org
   for share;

  if not found or v_job_status not in ('completed', 'completed_with_warnings') then
    raise exception using errcode = '22023', message = 'source import job is not in an accepted terminal state';
  end if;

  if (p_import_kind = 'customers' and v_job_type <> 'unified_import_customers')
     or (p_import_kind = 'products' and v_job_type not in ('unified_import_products', 'unified_import')) then
    raise exception using errcode = '22023',
      message = 'selected import kind does not match the snapshot source job type';
  end if;

  select r.* into v_prior
    from public.admin_import_application_runs r
   where r.organization_id = v_org
     and r.snapshot_id = p_snapshot_id
     and r.import_kind = p_import_kind
   for update;

  if found then
    if v_prior.idempotency_key is distinct from p_idempotency_key
       and (
         v_prior.idempotency_key !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
         or p_idempotency_key is distinct from
           'import_snapshot_' || pg_catalog.lower(p_snapshot_id::text) || '_' || p_import_kind
       ) then
      raise exception using errcode = '22023',
        message = 'this snapshot was already applied; create a new snapshot version to retry';
    end if;
    return v_prior.result || pg_catalog.jsonb_build_object(
      'updated',
        case
          when coalesce(v_prior.result->>'updated', '') ~ '^[0-9]+$'
            then (v_prior.result->>'updated')::integer
          else 0
        end,
      'idempotent_replay', true
    );
  end if;
  select count(*)::integer into v_row_count
    from public.onyx_snapshot_rows r
   where r.snapshot_id = v_snapshot.id
     and r.organization_id = v_org;

  if v_row_count = 0 or v_row_count <> v_snapshot.row_count or v_row_count > 5000 then
    raise exception using errcode = '22023', message = 'snapshot row count is empty, inconsistent, or exceeds the 5000-row application limit';
  end if;

  for v_row in
    select r.* from public.onyx_snapshot_rows r
     where r.snapshot_id = v_snapshot.id
       and r.organization_id = v_org
     order by r.row_number, r.id
  loop
    if v_row.status not in ('valid', 'warning') then
      v_rejected := v_rejected + 1;
      if pg_catalog.jsonb_array_length(v_errors) < 50 then
        v_errors := v_errors || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'source_row_not_valid')
        );
      end if;
      continue;
    end if;

    if p_import_kind = 'products' then
      v_code := pg_catalog.upper(pg_catalog.btrim(coalesce(v_row.data->>'item_code', v_row.canonical_key, '')));
      v_name := pg_catalog.btrim(coalesce(v_row.data->>'product_name', v_row.data->>'name', ''));
      v_unit := pg_catalog.btrim(coalesce(v_row.data->>'unit', ''));

      if v_code = '' or pg_catalog.length(v_code) > 100
         or v_name = '' or pg_catalog.length(v_name) > 200
         or v_unit = '' or pg_catalog.length(v_unit) > 40 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'product_code_name_or_unit_missing_or_invalid')
          );
        end if;
        continue;
      end if;

      -- A tenant/SKU advisory lock serializes concurrent snapshot upserts. A row
      -- only reserves its SKU after the canonical product writer succeeds.
      if v_code = any(v_seen_codes) then
        v_skipped := v_skipped + 1;
        continue;
      end if;
      perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(v_org::text || ':admin-import-product:' || v_code, 0)
      );

      select count(*)::integer
        into v_existing_product_count
        from public.products p
       where p.organization_id = v_org
         and pg_catalog.upper(pg_catalog.btrim(p.item_code)) = v_code;

      if v_existing_product_count > 1 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'product_item_code_matches_multiple_existing_records')
          );
        end if;
        continue;
      end if;

      if v_existing_product_count = 1 then
        select p.* into v_existing_product
          from public.products p
         where p.organization_id = v_org
           and pg_catalog.upper(pg_catalog.btrim(p.item_code)) = v_code
         order by p.id
         limit 1
         for update;
        if not found then
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'existing_product_disappeared_during_import')
            );
          end if;
          continue;
        end if;
      end if;

      v_category_id := null;
      v_category_name := nullif(pg_catalog.btrim(coalesce(v_row.data->>'category_name', '')), '');
      if v_category_name is not null then
        select c.id into v_category_id
          from public.categories c
         where c.organization_id = v_org
           and c.is_active
           and pg_catalog.lower(pg_catalog.btrim(c.name)) = pg_catalog.lower(v_category_name)
         order by c.id
         limit 1;
      end if;
      if v_category_id is null
         and (v_category_name is not null or v_existing_product_count = 0) then
        v_category_review := v_category_review + 1;
      end if;

      v_barcode := nullif(pg_catalog.btrim(coalesce(v_row.data->>'barcode', '')), '');
      v_description := nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'description', '')), 2000), '');

      -- Parse tier prices independently. Unknown source values never become
      -- zero writes; existing price tiers are retained exactly as stored.
      v_base_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'base_price', '')), '');
      v_vip_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_wholesale_of_wholesale', '')), '');
      v_wholesale_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_wholesale', '')), '');
      v_retail_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_retail', '')), '');

      v_base_valid := false;
      v_vip_valid := false;
      v_wholesale_valid := false;
      v_retail_valid := false;
      v_source_base := null;
      v_source_vip := null;
      v_source_wholesale := null;
      v_source_retail := null;

      if coalesce(v_base_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then
        v_source_base := v_base_text::numeric;
        v_base_valid := v_source_base > 0;
      end if;
      if coalesce(v_vip_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then
        v_source_vip := v_vip_text::numeric;
        v_vip_valid := v_source_vip > 0;
      end if;
      if coalesce(v_wholesale_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then
        v_source_wholesale := v_wholesale_text::numeric;
        v_wholesale_valid := v_source_wholesale > 0;
      end if;
      if coalesce(v_retail_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then
        v_source_retail := v_retail_text::numeric;
        v_retail_valid := v_source_retail > 0;
      end if;
      v_prices_complete := v_base_valid and v_vip_valid and v_wholesale_valid and v_retail_valid;

      if v_existing_product_count = 1 then
        -- Use the existing tenant-authorized price projection as the expected
        -- snapshot. The canonical save command rechecks all expected tiers under
        -- row locks, so a concurrent edit aborts this row rather than overwriting it.
        select g.base_price, g.price_wholesale_of_wholesale, g.price_wholesale, g.price_retail
          into v_current_prices
          from public.get_admin_product_price_grid() g
         where g.id = v_existing_product.id;
        if not found then
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'existing_product_price_snapshot_unavailable')
            );
          end if;
          continue;
        end if;

        if not v_prices_complete then
          v_price_review := v_price_review + 1;
        end if;
        v_base := case when v_base_valid then v_source_base else v_current_prices.base_price end;
        v_vip := case when v_vip_valid then v_source_vip else v_current_prices.price_wholesale_of_wholesale end;
        v_wholesale := case when v_wholesale_valid then v_source_wholesale else v_current_prices.price_wholesale end;
        v_retail := case when v_retail_valid then v_source_retail else v_current_prices.price_retail end;

        v_payload := pg_catalog.jsonb_build_object(
          'name', v_name,
          'item_code', v_code,
          'barcode', coalesce(v_barcode, v_existing_product.barcode),
          'unit', v_unit,
          'description', coalesce(v_description, v_existing_product.description),
          'category_id', coalesce(v_category_id, v_existing_product.category_id),
          'base_price', v_base,
          'price_wholesale_of_wholesale', v_vip,
          'price_wholesale', v_wholesale,
          'price_retail', v_retail,
          'status', v_existing_product.status,
          'expected_base_price', v_current_prices.base_price,
          'expected_price_wholesale_of_wholesale', v_current_prices.price_wholesale_of_wholesale,
          'expected_price_wholesale', v_current_prices.price_wholesale,
          'expected_price_retail', v_current_prices.price_retail
        );

        begin
          v_product_result := public.save_admin_catalog_product(v_existing_product.id, v_payload);
          v_updated := v_updated + 1;
          v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
          if coalesce(v_row.data->>'warehouse_name', '') <> ''
             and coalesce(v_row.data->>'quantity', '') <> '' then
            v_stock_pending := v_stock_pending + 1;
          end if;
        exception when others then
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object(
                'row_number', v_row.row_number,
                'reason', pg_catalog.left(SQLERRM, 240)
              )
            );
          end if;
        end;

      else
        if not v_prices_complete then
          -- New products cannot be imported until all four required price tiers
          -- are known. Keep incomplete source rows in the snapshot for correction.
          v_price_review := v_price_review + 1;
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object(
                'row_number', v_row.row_number,
                'reason', 'product_price_tiers_missing_or_invalid_review_required'
              )
            );
          end if;
          continue;
        end if;

        v_base := v_source_base;
        v_vip := v_source_vip;
        v_wholesale := v_source_wholesale;
        v_retail := v_source_retail;
        v_payload := pg_catalog.jsonb_build_object(
          'name', v_name,
          'item_code', v_code,
          'barcode', v_barcode,
          'unit', v_unit,
          'description', v_description,
          'category_id', v_category_id,
          'base_price', v_base,
          'price_wholesale_of_wholesale', v_vip,
          'price_wholesale', v_wholesale,
          'price_retail', v_retail,
          'status', 'inactive'
        );

        begin
          v_product_result := public.save_admin_catalog_product(null, v_payload);
          v_created := v_created + 1;
          v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
          if coalesce(v_row.data->>'warehouse_name', '') <> ''
             and coalesce(v_row.data->>'quantity', '') <> '' then
            v_stock_pending := v_stock_pending + 1;
          end if;
        exception when others then
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object(
                'row_number', v_row.row_number,
                'reason', pg_catalog.left(SQLERRM, 240)
              )
            );
          end if;
        end;
      end if;

    else
      v_code := pg_catalog.upper(pg_catalog.btrim(coalesce(v_row.data->>'customer_code', v_row.canonical_key, '')));
      v_business_name := pg_catalog.btrim(coalesce(v_row.data->>'business_name', v_row.data->>'customer_name', ''));

      if v_code = '' or pg_catalog.length(v_code) > 100
         or v_business_name = '' or pg_catalog.length(v_business_name) > 200 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'customer_code_or_business_name_missing_or_invalid')
          );
        end if;
        continue;
      end if;

      if v_code = any(v_seen_codes) or exists (
        select 1 from public.customers c
         where c.organization_id = v_org and pg_catalog.upper(pg_catalog.btrim(c.customer_code)) = v_code
      ) then
        v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
        v_skipped := v_skipped + 1;
        continue;
      end if;
      v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);

      if pg_catalog.length(coalesce(v_row.data->>'phone', '')) > 50
         or pg_catalog.length(coalesce(v_row.data->>'email', '')) > 254
         or pg_catalog.length(coalesce(v_row.data->>'address', '')) > 500 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'customer_contact_field_too_long')
          );
        end if;
        continue;
      end if;

      begin
        insert into public.customers(
          organization_id, customer_code, business_name, contact_name, phone, email, address,
          tier, status
        ) values (
          v_org,
          v_code,
          v_business_name,
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'contact_name', '')), 120), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'phone', '')), 50), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'email', '')), 254), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'address', '')), 500), ''),
          'retail',
          'pending'
        )
        returning id into v_customer_id;

        insert into public.audit_logs(
          organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
        ) values (
          v_org, v_actor, 'customer.imported_pending', 'customer', v_customer_id, '{}'::jsonb,
          pg_catalog.jsonb_build_object(
            'customer_code', v_code,
            'business_name', v_business_name,
            'tier', 'retail',
            'status', 'pending',
            'source_snapshot_id', p_snapshot_id
          )
        );
        v_created := v_created + 1;
      exception when others then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object(
              'row_number', v_row.row_number,
              'reason', pg_catalog.left(SQLERRM, 240)
            )
          );
        end if;
      end;
    end if;
  end loop;

  if v_created = 0 and v_updated = 0 and v_skipped = 0 then
    raise exception using errcode = '22023',
      message = 'no valid rows matched the selected import type; choose the correct type or repair the source file';
  end if;

  v_result := pg_catalog.jsonb_build_object(
    'snapshot_id', p_snapshot_id,
    'import_kind', p_import_kind,
    'source_rows', v_row_count,
    'created', v_created,
    'updated', v_updated,
    'skipped_duplicates', v_skipped,
    'rejected', v_rejected,
    'products_needing_price_review', case when p_import_kind = 'products' then v_price_review else 0 end,
    'products_needing_category_review', case when p_import_kind = 'products' then v_category_review else 0 end,
    'stock_rows_pending_reconciliation', case when p_import_kind = 'products' then v_stock_pending else 0 end,
    'row_errors_truncated', v_rejected > pg_catalog.jsonb_array_length(v_errors),
    'row_errors', v_errors,
    'status', 'applied',
    'idempotent_replay', false
  );

  insert into public.admin_import_application_runs(
    organization_id, snapshot_id, import_kind, idempotency_key, created_by, result
  ) values (
    v_org, p_snapshot_id, p_import_kind, p_idempotency_key, v_actor, v_result
  );

  insert into public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) values (
    v_org, v_actor, 'catalog.import_snapshot_applied', 'onyx_snapshot', p_snapshot_id, '{}'::jsonb,
    v_result
  );

  return v_result;
end;
$function$;
REVOKE ALL ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) TO authenticated;
COMMENT ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) IS
  'Tenant-scoped source-kind-bound snapshot apply. Existing products update through the canonical stale-safe catalog command; missing or invalid tier prices are retained unchanged. New products require all four non-zero tier prices. Inventory values remain staged for reconciliation.';

-- SOURCE: 20261205100000_admin_import_supplier_snapshot_application.sql
ALTER TABLE public.admin_import_application_runs
  DROP CONSTRAINT IF EXISTS admin_import_application_runs_import_kind_check;
ALTER TABLE public.admin_import_application_runs
  ADD CONSTRAINT admin_import_application_runs_import_kind_check
  CHECK (import_kind IN ('products', 'customers', 'suppliers'));
CREATE OR REPLACE FUNCTION public.ensure_supplier_import_profile()
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_profile_id uuid;
  v_next_version integer;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id = v_actor AND p.auth_user_id = auth.uid()
          AND p.organization_id = v_org AND p.is_active
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id = v_actor AND r.role IN ('admin', 'manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.organizations o
        WHERE o.id = v_org AND o.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'صلاحية المدير النشط مطلوبة لتهيئة ملف استيراد الموردين';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':import-profile:suppliers', 0)
  );

  SELECT ip.id INTO v_profile_id
    FROM public.import_profiles ip
   WHERE ip.organization_id = v_org
     AND ip.profile_name = 'Unified Supplier CSV'
     AND ip.status = 'active'
   ORDER BY ip.version DESC
   LIMIT 1;
  IF v_profile_id IS NOT NULL THEN
    RETURN v_profile_id;
  END IF;

  SELECT coalesce(max(ip.version), 0) + 1 INTO v_next_version
    FROM public.import_profiles ip
   WHERE ip.organization_id = v_org
     AND ip.profile_name = 'Unified Supplier CSV';

  INSERT INTO public.import_profiles (
    organization_id, profile_name, report_type, source, version,
    required_columns, optional_columns, ignored_columns, synonyms,
    transformation_rules, validation_rules, matching_key, merge_strategy,
    date_rules, is_full_dataset, status, created_by, published_at
  ) VALUES (
    v_org, 'Unified Supplier CSV', 'tabular', 'unified', v_next_version,
    '["supplier_code","supplier_name"]'::jsonb,
    '["contact_name","phone","email","address","supplier_status"]'::jsonb,
    '[]'::jsonb, '{}'::jsonb, '[]'::jsonb, '[]'::jsonb,
    'supplier_code', 'manual_review', '{}'::jsonb, false,
    'active', v_actor, pg_catalog.now()
  )
  RETURNING id INTO v_profile_id;
  RETURN v_profile_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.ensure_supplier_import_profile() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_supplier_import_profile() TO authenticated;
create or replace function public.apply_admin_import_snapshot(
  p_snapshot_id uuid,
  p_import_kind text,
  p_idempotency_key text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_snapshot public.onyx_snapshots%rowtype;
  v_prior public.admin_import_application_runs%rowtype;
  v_row public.onyx_snapshot_rows%rowtype;
  v_row_count integer := 0;
  v_created integer := 0;
  v_updated integer := 0;
  v_skipped integer := 0;
  v_rejected integer := 0;
  v_price_review integer := 0;
  v_category_review integer := 0;
  v_stock_pending integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_seen_codes text[] := array[]::text[];
  v_code text;
  v_name text;
  v_unit text;
  v_business_name text;
  v_category_name text;
  v_category_id uuid;
  v_base_text text;
  v_vip_text text;
  v_wholesale_text text;
  v_retail_text text;
  v_base numeric(14,2);
  v_vip numeric(14,2);
  v_wholesale numeric(14,2);
  v_retail numeric(14,2);
  v_source_base numeric(14,2);
  v_source_vip numeric(14,2);
  v_source_wholesale numeric(14,2);
  v_source_retail numeric(14,2);
  v_base_valid boolean := false;
  v_vip_valid boolean := false;
  v_wholesale_valid boolean := false;
  v_retail_valid boolean := false;
  v_prices_complete boolean;
  v_existing_product_count integer := 0;
  v_existing_product public.products%rowtype;
  v_current_prices record;
  v_barcode text;
  v_description text;
  v_customer_id uuid;
  v_existing_supplier_count integer := 0;
  v_existing_supplier public.suppliers%rowtype;
  v_supplier_id uuid;
  v_supplier_status text;
  v_supplier_before jsonb;
  v_supplier_after jsonb;
  v_product_result jsonb;
  v_payload jsonb;
  v_job_status text;
  v_job_type text;
  v_result jsonb;
begin
  if auth.uid() is null or v_actor is null or v_org is null
     or not exists (
       select 1 from public.profiles p
        where p.id = v_actor and p.auth_user_id = auth.uid()
          and p.organization_id = v_org and p.is_active
     )
     or not exists (
       select 1 from public.user_roles r
        where r.profile_id = v_actor and r.role in ('admin', 'manager')
     ) then
    raise exception using errcode = '42501', message = 'active admin or manager required to apply an import snapshot';
  end if;

  if p_snapshot_id is null
     or p_import_kind is null
     or p_import_kind not in ('products', 'customers', 'suppliers')
     or coalesce(p_idempotency_key, '') !~ '^[A-Za-z0-9_-]{16,128}$'
     or (pg_catalog.left(p_idempotency_key, 16) = 'import_snapshot_' and p_idempotency_key is distinct from
       'import_snapshot_' || pg_catalog.lower(p_snapshot_id::text) || '_' || p_import_kind) then
    raise exception using errcode = '22023', message = 'snapshot, import kind, and valid idempotency key are required';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':admin-import:' || p_import_kind || ':' || p_snapshot_id::text, 0)
  );

  -- Resolve the source snapshot and its tenant-scoped import job before checking
  -- idempotent replay. The requested target type must never override source identity.
  select s.* into v_snapshot
    from public.onyx_snapshots s
   where s.id = p_snapshot_id
     and s.organization_id = v_org
     and s.status = 'ready'
   for share;

  if not found or v_snapshot.data_quality_score < 75 then
    raise exception using errcode = '22023', message = 'only a ready Onyx snapshot with quality score 75 or higher can be applied';
  end if;

  select j.status, j.job_type
    into v_job_status, v_job_type
    from public.import_jobs j
   where j.id = v_snapshot.source_import_job_id
     and j.organization_id = v_org
   for share;

  if not found or v_job_status not in ('completed', 'completed_with_warnings') then
    raise exception using errcode = '22023', message = 'source import job is not in an accepted terminal state';
  end if;

  if (p_import_kind = 'customers' and v_job_type <> 'unified_import_customers')
     or (p_import_kind = 'products' and v_job_type not in ('unified_import_products', 'unified_import'))
     or (p_import_kind = 'suppliers' and v_job_type <> 'unified_import_suppliers') then
    raise exception using errcode = '22023',
      message = 'selected import kind does not match the snapshot source job type';
  end if;

  select r.* into v_prior
    from public.admin_import_application_runs r
   where r.organization_id = v_org
     and r.snapshot_id = p_snapshot_id
     and r.import_kind = p_import_kind
   for update;

  if found then
    if v_prior.idempotency_key is distinct from p_idempotency_key
       and (
         v_prior.idempotency_key !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
         or p_idempotency_key is distinct from
           'import_snapshot_' || pg_catalog.lower(p_snapshot_id::text) || '_' || p_import_kind
       ) then
      raise exception using errcode = '22023',
        message = 'this snapshot was already applied; create a new snapshot version to retry';
    end if;
    return v_prior.result || pg_catalog.jsonb_build_object(
      'updated',
        case
          when coalesce(v_prior.result->>'updated', '') ~ '^[0-9]+$'
            then (v_prior.result->>'updated')::integer
          else 0
        end,
      'idempotent_replay', true
    );
  end if;
  select count(*)::integer into v_row_count
    from public.onyx_snapshot_rows r
   where r.snapshot_id = v_snapshot.id
     and r.organization_id = v_org;

  if v_row_count = 0 or v_row_count <> v_snapshot.row_count or v_row_count > 5000 then
    raise exception using errcode = '22023', message = 'snapshot row count is empty, inconsistent, or exceeds the 5000-row application limit';
  end if;

  for v_row in
    select r.* from public.onyx_snapshot_rows r
     where r.snapshot_id = v_snapshot.id
       and r.organization_id = v_org
     order by r.row_number, r.id
  loop
    if v_row.status not in ('valid', 'warning') then
      v_rejected := v_rejected + 1;
      if pg_catalog.jsonb_array_length(v_errors) < 50 then
        v_errors := v_errors || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'source_row_not_valid')
        );
      end if;
      continue;
    end if;

    if p_import_kind = 'products' then
      v_code := pg_catalog.upper(pg_catalog.btrim(coalesce(v_row.data->>'item_code', v_row.canonical_key, '')));
      v_name := pg_catalog.btrim(coalesce(v_row.data->>'product_name', v_row.data->>'name', ''));
      v_unit := pg_catalog.btrim(coalesce(v_row.data->>'unit', ''));

      if v_code = '' or pg_catalog.length(v_code) > 100
         or v_name = '' or pg_catalog.length(v_name) > 200
         or v_unit = '' or pg_catalog.length(v_unit) > 40 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'product_code_name_or_unit_missing_or_invalid')
          );
        end if;
        continue;
      end if;

      -- A tenant/SKU advisory lock serializes concurrent snapshot upserts. A row
      -- only reserves its SKU after the canonical product writer succeeds.
      if v_code = any(v_seen_codes) then
        v_skipped := v_skipped + 1;
        continue;
      end if;
      perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(v_org::text || ':admin-import-product:' || v_code, 0)
      );

      select count(*)::integer
        into v_existing_product_count
        from public.products p
       where p.organization_id = v_org
         and pg_catalog.upper(pg_catalog.btrim(p.item_code)) = v_code;

      if v_existing_product_count > 1 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'product_item_code_matches_multiple_existing_records')
          );
        end if;
        continue;
      end if;

      if v_existing_product_count = 1 then
        select p.* into v_existing_product
          from public.products p
         where p.organization_id = v_org
           and pg_catalog.upper(pg_catalog.btrim(p.item_code)) = v_code
         order by p.id
         limit 1
         for update;
        if not found then
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'existing_product_disappeared_during_import')
            );
          end if;
          continue;
        end if;
      end if;

      v_category_id := null;
      v_category_name := nullif(pg_catalog.btrim(coalesce(v_row.data->>'category_name', '')), '');
      if v_category_name is not null then
        select c.id into v_category_id
          from public.categories c
         where c.organization_id = v_org
           and c.is_active
           and pg_catalog.lower(pg_catalog.btrim(c.name)) = pg_catalog.lower(v_category_name)
         order by c.id
         limit 1;
      end if;
      if v_category_id is null
         and (v_category_name is not null or v_existing_product_count = 0) then
        v_category_review := v_category_review + 1;
      end if;

      v_barcode := nullif(pg_catalog.btrim(coalesce(v_row.data->>'barcode', '')), '');
      v_description := nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'description', '')), 2000), '');

      -- Parse tier prices independently. Unknown source values never become
      -- zero writes; existing price tiers are retained exactly as stored.
      v_base_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'base_price', '')), '');
      v_vip_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_wholesale_of_wholesale', '')), '');
      v_wholesale_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_wholesale', '')), '');
      v_retail_text := nullif(pg_catalog.btrim(coalesce(v_row.data->>'price_retail', '')), '');

      v_base_valid := false;
      v_vip_valid := false;
      v_wholesale_valid := false;
      v_retail_valid := false;
      v_source_base := null;
      v_source_vip := null;
      v_source_wholesale := null;
      v_source_retail := null;

      if coalesce(v_base_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then
        v_source_base := v_base_text::numeric;
        v_base_valid := v_source_base > 0;
      end if;
      if coalesce(v_vip_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then
        v_source_vip := v_vip_text::numeric;
        v_vip_valid := v_source_vip > 0;
      end if;
      if coalesce(v_wholesale_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then
        v_source_wholesale := v_wholesale_text::numeric;
        v_wholesale_valid := v_source_wholesale > 0;
      end if;
      if coalesce(v_retail_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then
        v_source_retail := v_retail_text::numeric;
        v_retail_valid := v_source_retail > 0;
      end if;
      v_prices_complete := v_base_valid and v_vip_valid and v_wholesale_valid and v_retail_valid;

      if v_existing_product_count = 1 then
        -- Use the existing tenant-authorized price projection as the expected
        -- snapshot. The canonical save command rechecks all expected tiers under
        -- row locks, so a concurrent edit aborts this row rather than overwriting it.
        select g.base_price, g.price_wholesale_of_wholesale, g.price_wholesale, g.price_retail
          into v_current_prices
          from public.get_admin_product_price_grid() g
         where g.id = v_existing_product.id;
        if not found then
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'existing_product_price_snapshot_unavailable')
            );
          end if;
          continue;
        end if;

        if not v_prices_complete then
          v_price_review := v_price_review + 1;
        end if;
        v_base := case when v_base_valid then v_source_base else v_current_prices.base_price end;
        v_vip := case when v_vip_valid then v_source_vip else v_current_prices.price_wholesale_of_wholesale end;
        v_wholesale := case when v_wholesale_valid then v_source_wholesale else v_current_prices.price_wholesale end;
        v_retail := case when v_retail_valid then v_source_retail else v_current_prices.price_retail end;

        v_payload := pg_catalog.jsonb_build_object(
          'name', v_name,
          'item_code', v_code,
          'barcode', coalesce(v_barcode, v_existing_product.barcode),
          'unit', v_unit,
          'description', coalesce(v_description, v_existing_product.description),
          'category_id', coalesce(v_category_id, v_existing_product.category_id),
          'base_price', v_base,
          'price_wholesale_of_wholesale', v_vip,
          'price_wholesale', v_wholesale,
          'price_retail', v_retail,
          'status', v_existing_product.status,
          'expected_base_price', v_current_prices.base_price,
          'expected_price_wholesale_of_wholesale', v_current_prices.price_wholesale_of_wholesale,
          'expected_price_wholesale', v_current_prices.price_wholesale,
          'expected_price_retail', v_current_prices.price_retail
        );

        begin
          v_product_result := public.save_admin_catalog_product(v_existing_product.id, v_payload);
          v_updated := v_updated + 1;
          v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
          if coalesce(v_row.data->>'warehouse_name', '') <> ''
             and coalesce(v_row.data->>'quantity', '') <> '' then
            v_stock_pending := v_stock_pending + 1;
          end if;
        exception when others then
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object(
                'row_number', v_row.row_number,
                'reason', pg_catalog.left(SQLERRM, 240)
              )
            );
          end if;
        end;

      else
        if not v_prices_complete then
          -- New products cannot be imported until all four required price tiers
          -- are known. Keep incomplete source rows in the snapshot for correction.
          v_price_review := v_price_review + 1;
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object(
                'row_number', v_row.row_number,
                'reason', 'product_price_tiers_missing_or_invalid_review_required'
              )
            );
          end if;
          continue;
        end if;

        v_base := v_source_base;
        v_vip := v_source_vip;
        v_wholesale := v_source_wholesale;
        v_retail := v_source_retail;
        v_payload := pg_catalog.jsonb_build_object(
          'name', v_name,
          'item_code', v_code,
          'barcode', v_barcode,
          'unit', v_unit,
          'description', v_description,
          'category_id', v_category_id,
          'base_price', v_base,
          'price_wholesale_of_wholesale', v_vip,
          'price_wholesale', v_wholesale,
          'price_retail', v_retail,
          'status', 'inactive'
        );

        begin
          v_product_result := public.save_admin_catalog_product(null, v_payload);
          v_created := v_created + 1;
          v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
          if coalesce(v_row.data->>'warehouse_name', '') <> ''
             and coalesce(v_row.data->>'quantity', '') <> '' then
            v_stock_pending := v_stock_pending + 1;
          end if;
        exception when others then
          v_rejected := v_rejected + 1;
          if pg_catalog.jsonb_array_length(v_errors) < 50 then
            v_errors := v_errors || pg_catalog.jsonb_build_array(
              pg_catalog.jsonb_build_object(
                'row_number', v_row.row_number,
                'reason', pg_catalog.left(SQLERRM, 240)
              )
            );
          end if;
        end;
      end if;

    elsif p_import_kind = 'suppliers' then
      v_code := pg_catalog.upper(pg_catalog.btrim(coalesce(nullif(v_row.data->>'supplier_code', ''), nullif(v_row.canonical_key, ''), '')));
      v_name := pg_catalog.btrim(coalesce(nullif(v_row.data->>'supplier_name', ''), nullif(v_row.data->>'name', ''), ''));
      v_supplier_status := nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(v_row.data->>'supplier_status', ''))), '');

      if v_code = '' or pg_catalog.length(v_code) > 100
         or v_name = '' or pg_catalog.length(v_name) > 200 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'supplier_code_or_name_missing_or_invalid')
          );
        end if;
        continue;
      end if;

      if pg_catalog.length(coalesce(v_row.data->>'contact_name', '')) > 120
         or pg_catalog.length(coalesce(v_row.data->>'phone', '')) > 50
         or pg_catalog.length(coalesce(v_row.data->>'email', '')) > 254
         or pg_catalog.length(coalesce(v_row.data->>'address', '')) > 500 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'supplier_contact_field_too_long')
          );
        end if;
        continue;
      end if;

      if v_supplier_status is not null and v_supplier_status not in ('active', 'inactive') then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'supplier_status_must_be_active_or_inactive')
          );
        end if;
        continue;
      end if;

      if v_code = any(v_seen_codes) then
        v_skipped := v_skipped + 1;
        continue;
      end if;

      perform pg_catalog.pg_advisory_xact_lock(
        pg_catalog.hashtextextended(v_org::text || ':admin-import-supplier:' || v_code, 0)
      );

      select count(*)::integer
        into v_existing_supplier_count
        from public.suppliers s
       where s.organization_id = v_org
         and pg_catalog.upper(pg_catalog.btrim(s.supplier_code)) = v_code;

      if v_existing_supplier_count > 1 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'supplier_code_matches_multiple_existing_records')
          );
        end if;
        continue;
      end if;

      -- Isolate each supplier write with a subtransaction so a single-row conflict
      -- is counted and reported without rolling back the rest of this snapshot.
      begin
        if v_existing_supplier_count = 1 then
          select s.* into v_existing_supplier
            from public.suppliers s
           where s.organization_id = v_org
             and pg_catalog.upper(pg_catalog.btrim(s.supplier_code)) = v_code
           order by s.id
           limit 1
           for update;

          if not found then
            raise exception using errcode = 'P0002', message = 'existing supplier disappeared during import';
          end if;

          v_supplier_before := pg_catalog.jsonb_build_object(
            'supplier_code', v_existing_supplier.supplier_code,
            'name', v_existing_supplier.name,
            'contact_name', v_existing_supplier.contact_name,
            'phone', v_existing_supplier.phone,
            'email', v_existing_supplier.email,
            'address', v_existing_supplier.address,
            'status', v_existing_supplier.status
          );

          update public.suppliers s
             set name = v_name,
                 contact_name = coalesce(nullif(pg_catalog.btrim(v_row.data->>'contact_name'), ''), s.contact_name),
                 phone = coalesce(nullif(pg_catalog.btrim(v_row.data->>'phone'), ''), s.phone),
                 email = coalesce(nullif(pg_catalog.btrim(v_row.data->>'email'), ''), s.email),
                 address = coalesce(nullif(pg_catalog.btrim(v_row.data->>'address'), ''), s.address),
                 status = coalesce(v_supplier_status, s.status),
                 updated_at = pg_catalog.clock_timestamp()
           where s.id = v_existing_supplier.id
             and s.organization_id = v_org
          returning s.id into v_supplier_id;

          if v_supplier_id is null then
            raise exception using errcode = 'P0002', message = 'supplier update was not confirmed';
          end if;

          select pg_catalog.jsonb_build_object(
            'supplier_code', s.supplier_code,
            'name', s.name,
            'contact_name', s.contact_name,
            'phone', s.phone,
            'email', s.email,
            'address', s.address,
            'status', s.status
          ) into v_supplier_after
            from public.suppliers s
           where s.id = v_supplier_id
             and s.organization_id = v_org;

          insert into public.audit_logs(
            organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
          ) values (
            v_org, v_actor, 'supplier.updated_from_import', 'supplier', v_supplier_id,
            v_supplier_before,
            v_supplier_after || pg_catalog.jsonb_build_object('source_snapshot_id', p_snapshot_id)
          );

          v_updated := v_updated + 1;
        else
          insert into public.suppliers(
            organization_id, supplier_code, name, contact_name, phone, email, address, status
          ) values (
            v_org, v_code, v_name,
            nullif(pg_catalog.btrim(v_row.data->>'contact_name'), ''),
            nullif(pg_catalog.btrim(v_row.data->>'phone'), ''),
            nullif(pg_catalog.btrim(v_row.data->>'email'), ''),
            nullif(pg_catalog.btrim(v_row.data->>'address'), ''),
            coalesce(v_supplier_status, 'inactive')
          )
          returning id into v_supplier_id;

          insert into public.audit_logs(
            organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
          ) values (
            v_org, v_actor, 'supplier.created_from_import', 'supplier', v_supplier_id, '{}'::jsonb,
            pg_catalog.jsonb_build_object(
              'supplier_code', v_code,
              'name', v_name,
              'contact_name', nullif(pg_catalog.btrim(v_row.data->>'contact_name'), ''),
              'phone', nullif(pg_catalog.btrim(v_row.data->>'phone'), ''),
              'email', nullif(pg_catalog.btrim(v_row.data->>'email'), ''),
              'address', nullif(pg_catalog.btrim(v_row.data->>'address'), ''),
              'status', coalesce(v_supplier_status, 'inactive'),
              'source_snapshot_id', p_snapshot_id
            )
          );

          v_created := v_created + 1;
        end if;

        v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
      exception when others then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', pg_catalog.left(SQLERRM, 240))
          );
        end if;
      end;

    else
      v_code := pg_catalog.upper(pg_catalog.btrim(coalesce(v_row.data->>'customer_code', v_row.canonical_key, '')));
      v_business_name := pg_catalog.btrim(coalesce(v_row.data->>'business_name', v_row.data->>'customer_name', ''));

      if v_code = '' or pg_catalog.length(v_code) > 100
         or v_business_name = '' or pg_catalog.length(v_business_name) > 200 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'customer_code_or_business_name_missing_or_invalid')
          );
        end if;
        continue;
      end if;

      if v_code = any(v_seen_codes) or exists (
        select 1 from public.customers c
         where c.organization_id = v_org and pg_catalog.upper(pg_catalog.btrim(c.customer_code)) = v_code
      ) then
        v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);
        v_skipped := v_skipped + 1;
        continue;
      end if;
      v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);

      if pg_catalog.length(coalesce(v_row.data->>'phone', '')) > 50
         or pg_catalog.length(coalesce(v_row.data->>'email', '')) > 254
         or pg_catalog.length(coalesce(v_row.data->>'address', '')) > 500 then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object('row_number', v_row.row_number, 'reason', 'customer_contact_field_too_long')
          );
        end if;
        continue;
      end if;

      begin
        insert into public.customers(
          organization_id, customer_code, business_name, contact_name, phone, email, address,
          tier, status
        ) values (
          v_org,
          v_code,
          v_business_name,
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'contact_name', '')), 120), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'phone', '')), 50), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'email', '')), 254), ''),
          nullif(pg_catalog.left(pg_catalog.btrim(coalesce(v_row.data->>'address', '')), 500), ''),
          'retail',
          'pending'
        )
        returning id into v_customer_id;

        insert into public.audit_logs(
          organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
        ) values (
          v_org, v_actor, 'customer.imported_pending', 'customer', v_customer_id, '{}'::jsonb,
          pg_catalog.jsonb_build_object(
            'customer_code', v_code,
            'business_name', v_business_name,
            'tier', 'retail',
            'status', 'pending',
            'source_snapshot_id', p_snapshot_id
          )
        );
        v_created := v_created + 1;
      exception when others then
        v_rejected := v_rejected + 1;
        if pg_catalog.jsonb_array_length(v_errors) < 50 then
          v_errors := v_errors || pg_catalog.jsonb_build_array(
            pg_catalog.jsonb_build_object(
              'row_number', v_row.row_number,
              'reason', pg_catalog.left(SQLERRM, 240)
            )
          );
        end if;
      end;
    end if;
  end loop;

  if v_created = 0 and v_updated = 0 and v_skipped = 0 then
    raise exception using errcode = '22023',
      message = 'no valid rows matched the selected import type; choose the correct type or repair the source file';
  end if;

  v_result := pg_catalog.jsonb_build_object(
    'snapshot_id', p_snapshot_id,
    'import_kind', p_import_kind,
    'source_rows', v_row_count,
    'created', v_created,
    'updated', v_updated,
    'skipped_duplicates', v_skipped,
    'rejected', v_rejected,
    'products_needing_price_review', case when p_import_kind = 'products' then v_price_review else 0 end,
    'products_needing_category_review', case when p_import_kind = 'products' then v_category_review else 0 end,
    'stock_rows_pending_reconciliation', case when p_import_kind = 'products' then v_stock_pending else 0 end,
    'row_errors_truncated', v_rejected > pg_catalog.jsonb_array_length(v_errors),
    'row_errors', v_errors,
    'status', 'applied',
    'idempotent_replay', false
  );

  insert into public.admin_import_application_runs(
    organization_id, snapshot_id, import_kind, idempotency_key, created_by, result
  ) values (
    v_org, p_snapshot_id, p_import_kind, p_idempotency_key, v_actor, v_result
  );

  insert into public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) values (
    v_org, v_actor, 'catalog.import_snapshot_applied', 'onyx_snapshot', p_snapshot_id, '{}'::jsonb,
    v_result
  );

  return v_result;
end;
$function$;
REVOKE ALL ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) TO authenticated;
COMMENT ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) IS
  'Tenant-scoped source-kind-bound snapshot apply. Existing products update through the canonical stale-safe catalog command; missing or invalid tier prices are retained unchanged. New products require all four non-zero tier prices. Inventory values remain staged for reconciliation.';
REVOKE ALL ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) TO authenticated;
COMMENT ON FUNCTION public.apply_admin_import_snapshot(uuid, text, text) IS
  'Tenant-scoped, source-kind-bound, idempotent product/customer/supplier snapshot application. Supplier rows upsert only into public.suppliers by normalized supplier_code and preserve absent contact values. Inventory balances remain pending reconciliation.';

-- SOURCE: 20261207030000_admin_settings_integration_secret_roles.sql
CREATE SCHEMA IF NOT EXISTS private;
REVOKE ALL ON SCHEMA private FROM PUBLIC, anon, authenticated;
GRANT USAGE ON SCHEMA private TO authenticated;
CREATE OR REPLACE FUNCTION private.can_manage_integration_secrets()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT auth.uid() IS NOT NULL
    AND public.current_profile_id() IS NOT NULL
    AND EXISTS (
      SELECT 1
        FROM public.user_roles AS role_assignment
       WHERE role_assignment.profile_id = public.current_profile_id()
         AND role_assignment.role IN ('admin', 'manager')
    );
$function$;
REVOKE ALL ON FUNCTION private.can_manage_integration_secrets() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.can_manage_integration_secrets() TO authenticated;
DROP POLICY IF EXISTS admin_settings_integration_secret_admin_manager_only
  ON public.admin_settings;
CREATE POLICY admin_settings_integration_secret_admin_manager_only
  ON public.admin_settings
  AS RESTRICTIVE
  FOR ALL
  TO authenticated
  USING (
    key NOT IN (
      'onyx_client_key',
      'onyx_app_key',
      'onyx_token',
      'onyx_private_key',
      'whatsapp_meta_access_token',
      'whatsapp_webhook_verify_token'
    )
    OR private.can_manage_integration_secrets()
  )
  WITH CHECK (
    key NOT IN (
      'onyx_client_key',
      'onyx_app_key',
      'onyx_token',
      'onyx_private_key',
      'whatsapp_meta_access_token',
      'whatsapp_webhook_verify_token'
    )
    OR private.can_manage_integration_secrets()
  );
COMMENT ON FUNCTION private.can_manage_integration_secrets() IS
  'True only for an authenticated live profile assigned admin or manager in its organization; used solely to gate integration credential rows.';
COMMENT ON POLICY admin_settings_integration_secret_admin_manager_only
  ON public.admin_settings IS
  'Restricts direct SELECT/INSERT/UPDATE/DELETE of Onyx/WhatsApp credential keys to live admin and manager sessions, while retaining existing staff access to non-secret settings and tenant isolation.';

-- SOURCE: 20261208010000_admin_runtime_error_log.sql
CREATE TABLE public.admin_runtime_error_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  event_key uuid NOT NULL,
  error_name text NOT NULL
    CHECK (error_name ~ '^[A-Za-z][A-Za-z0-9_.-]{0,63}$'),
  boundary text
    CHECK (boundary IS NULL OR boundary ~ '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,79}$'),
  http_status integer
    CHECK (http_status IS NULL OR http_status BETWEEN 100 AND 599),
  source text NOT NULL DEFAULT 'BROWSER' CHECK (source = 'BROWSER'),
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  UNIQUE (organization_id, actor_profile_id, event_key)
);
GRANT ALL ON TABLE public."admin_runtime_error_events" TO service_role;
CREATE INDEX admin_runtime_error_events_org_recent_idx
  ON public.admin_runtime_error_events (organization_id, created_at DESC, id DESC);
CREATE INDEX admin_runtime_error_events_org_type_recent_idx
  ON public.admin_runtime_error_events (organization_id, error_name, created_at DESC, id DESC);
ALTER TABLE public.admin_runtime_error_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.admin_runtime_error_events FROM PUBLIC, anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION public.reject_admin_runtime_error_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '55000',
    MESSAGE = 'runtime error events are immutable';
END
$function$;
REVOKE ALL ON FUNCTION public.reject_admin_runtime_error_event_mutation()
  FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER admin_runtime_error_events_immutable
  BEFORE UPDATE OR DELETE ON public.admin_runtime_error_events
  FOR EACH ROW
  EXECUTE FUNCTION public.reject_admin_runtime_error_event_mutation();
CREATE OR REPLACE FUNCTION public.record_admin_runtime_error_event(
  p_event_key uuid,
  p_error_name text,
  p_boundary text DEFAULT NULL,
  p_http_status integer DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
  v_org uuid;
  v_recent_count bigint;
  v_inserted integer := 0;
BEGIN
  IF auth.uid() IS NULL OR public.current_auth_session_id() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'an active authenticated session is required';
  END IF;

  v_profile := public.current_profile_id();
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id = p.organization_id AND o.is_active = true
   WHERE p.id = v_profile
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF v_profile IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'an active organization profile is required';
  END IF;

  IF p_event_key IS NULL
     OR p_error_name IS NULL
     OR p_error_name !~ '^[A-Za-z][A-Za-z0-9_.-]{0,63}$'
     OR (p_boundary IS NOT NULL AND p_boundary !~ '^[A-Za-z0-9][A-Za-z0-9_.:-]{0,79}$')
     OR (p_http_status IS NOT NULL AND p_http_status NOT BETWEEN 100 AND 599) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'runtime error event metadata is invalid';
  END IF;

  -- Make retries idempotent before applying the per-profile rate limit.
  IF EXISTS (
    SELECT 1
      FROM public.admin_runtime_error_events e
     WHERE e.organization_id = v_org
       AND e.actor_profile_id = v_profile
       AND e.event_key = p_event_key
  ) THEN
    RETURN pg_catalog.jsonb_build_object('accepted', true, 'inserted', false, 'reason', 'DUPLICATE');
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':' || v_profile::text, 0)
  );

  SELECT count(*) INTO v_recent_count
    FROM public.admin_runtime_error_events e
   WHERE e.organization_id = v_org
     AND e.actor_profile_id = v_profile
     AND e.created_at >= statement_timestamp() - interval '10 minutes';

  IF v_recent_count >= 60 THEN
    RETURN pg_catalog.jsonb_build_object('accepted', false, 'inserted', false, 'reason', 'RATE_LIMITED');
  END IF;

  INSERT INTO public.admin_runtime_error_events (
    organization_id, actor_profile_id, event_key, error_name, boundary, http_status
  ) VALUES (
    v_org, v_profile, p_event_key, p_error_name, p_boundary, p_http_status
  )
  ON CONFLICT (organization_id, actor_profile_id, event_key) DO NOTHING;

  GET DIAGNOSTICS v_inserted = ROW_COUNT;
  RETURN pg_catalog.jsonb_build_object(
    'accepted', true,
    'inserted', v_inserted = 1,
    'reason', CASE WHEN v_inserted = 1 THEN 'RECORDED' ELSE 'DUPLICATE' END
  );
END
$function$;
REVOKE ALL ON FUNCTION public.record_admin_runtime_error_event(uuid, text, text, integer)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_admin_runtime_error_event(uuid, text, text, integer)
  TO authenticated;
CREATE OR REPLACE FUNCTION public.list_admin_runtime_error_events(
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0,
  p_error_name text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
  v_org uuid;
  v_limit integer := coalesce(p_limit, 50);
  v_offset integer := coalesce(p_offset, 0);
  v_total bigint;
  v_items jsonb;
BEGIN
  IF auth.uid() IS NULL OR public.current_auth_session_id() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'a live authenticated session is required';
  END IF;

  v_profile := public.current_profile_id();
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id = p.organization_id AND o.is_active = true
   WHERE p.id = v_profile
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF v_profile IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1
      FROM public.user_roles r
     WHERE r.profile_id = v_profile
       AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'runtime error log requires an active organization administrator or manager';
  END IF;

  IF p_error_name IS NOT NULL
     AND p_error_name !~ '^[A-Za-z][A-Za-z0-9_.-]{0,63}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'runtime error type filter is invalid';
  END IF;
  IF v_limit < 1 OR v_limit > 100 OR v_offset < 0 OR v_offset > 10000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'runtime error log page bounds are invalid';
  END IF;

  SELECT count(*) INTO v_total
    FROM public.admin_runtime_error_events e
   WHERE e.organization_id = v_org
     AND (p_error_name IS NULL OR e.error_name = p_error_name);

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', page_row.id,
        'error_name', page_row.error_name,
        'boundary', page_row.boundary,
        'http_status', page_row.http_status,
        'source', page_row.source,
        'created_at', page_row.created_at
      )
      ORDER BY page_row.created_at DESC, page_row.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_items
  FROM (
    SELECT e.id, e.error_name, e.boundary, e.http_status, e.source, e.created_at
      FROM public.admin_runtime_error_events e
     WHERE e.organization_id = v_org
       AND (p_error_name IS NULL OR e.error_name = p_error_name)
     ORDER BY e.created_at DESC, e.id DESC
     LIMIT v_limit OFFSET v_offset
  ) AS page_row;

  RETURN pg_catalog.jsonb_build_object(
    'items', v_items,
    'total', v_total,
    'limit', v_limit,
    'offset', v_offset
  );
END
$function$;
REVOKE ALL ON FUNCTION public.list_admin_runtime_error_events(integer, integer, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_admin_runtime_error_events(integer, integer, text)
  TO authenticated;
COMMENT ON TABLE public.admin_runtime_error_events IS
  'Append-only, tenant-scoped runtime diagnostics. Stores only allowlisted error class, safe boundary key, HTTP status, source and server timestamp; never stores message, stack, URL, token or customer payload. Direct table access is denied.';
COMMENT ON FUNCTION public.record_admin_runtime_error_event(uuid, text, text, integer) IS
  'Accepts minimal browser diagnostic metadata for the authenticated profile-derived organization, with idempotent event keys and a per-profile rate limit of 60 events per 10 minutes.';
COMMENT ON FUNCTION public.list_admin_runtime_error_events(integer, integer, text) IS
  'Returns a bounded, tenant-derived runtime error read model for active admin/manager sessions only.';

-- SOURCE: 20261208012000_organization_staff_invitations.sql
CREATE TABLE IF NOT EXISTS public.organization_staff_invitations (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  invited_email text NOT NULL CHECK (
    invited_email = pg_catalog.lower(pg_catalog.btrim(invited_email))
    AND pg_catalog.length(invited_email) BETWEEN 5 AND 254
    AND invited_email ~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
  ),
  invited_role text NOT NULL CHECK (invited_role IN ('manager','staff','accountant','customer_manager')),
  token_hash text NOT NULL UNIQUE CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','accepted','revoked','expired')),
  invited_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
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
GRANT ALL ON TABLE public."organization_staff_invitations" TO service_role;
CREATE INDEX IF NOT EXISTS organization_staff_invitations_tenant_created_idx
  ON public.organization_staff_invitations(organization_id, created_at DESC);
CREATE INDEX IF NOT EXISTS organization_staff_invitations_expiry_idx
  ON public.organization_staff_invitations(expires_at)
  WHERE status='pending';
CREATE UNIQUE INDEX IF NOT EXISTS organization_staff_invitations_pending_email_uidx
  ON public.organization_staff_invitations(invited_email)
  WHERE status='pending';
ALTER TABLE public.organization_staff_invitations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.organization_staff_invitations FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.organization_staff_invitations TO service_role;
CREATE OR REPLACE FUNCTION public.create_organization_staff_invitation(
  p_email text,
  p_role text,
  p_expires_hours integer DEFAULT 72
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_email text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_email,'')));
  v_role text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_role,'')));
  v_token text;
  v_invitation_id uuid;
  v_expires_at timestamptz;
  v_existing public.profiles%ROWTYPE;
  v_existing_count integer := 0;
  v_existing_profile_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_user_roles() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='admin role required to invite organization staff';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the active organization is required to invite staff';
  END IF;
  IF v_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$'
     OR pg_catalog.length(v_email)>254 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invited email is invalid';
  END IF;
  IF v_role NOT IN ('manager','staff','accountant','customer_manager') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='staff invitation role is not allowed';
  END IF;
  IF p_expires_hours IS NULL OR p_expires_hours<1 OR p_expires_hours>168 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invitation expiry must be between 1 and 168 hours';
  END IF;

  -- Synchronize invitation creation with ensure_profile for the same normalized email.
  -- If a customer or employee account was already provisioned, do not convert it.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('aghbari:profile-email:' || v_email,0)
  );

  WITH expired AS (
    UPDATE public.organization_staff_invitations
       SET status='expired',updated_at=pg_catalog.now()
     WHERE organization_id=v_org AND invited_email=v_email
       AND status='pending' AND expires_at<=pg_catalog.now()
     RETURNING id,invited_email
  )
  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  )
  SELECT v_org,v_actor,'organization_staff_invitation.expired',
         'organization_staff_invitation',expired.id,
         pg_catalog.jsonb_build_object('status','pending'),
         pg_catalog.jsonb_build_object('status','expired','email',expired.invited_email),
         pg_catalog.now()
    FROM expired;

  IF EXISTS (
    SELECT 1 FROM public.organization_staff_invitations i
     WHERE i.invited_email=v_email AND i.status='pending' AND i.expires_at>pg_catalog.now()
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='an active staff invitation already exists for this email';
  END IF;
  SELECT pg_catalog.count(*) INTO v_existing_count
    FROM public.profiles p
   WHERE pg_catalog.lower(pg_catalog.btrim(coalesce(p.email,'')))=v_email;
  IF v_existing_count>1 THEN
    RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='multiple profiles already use this email; resolve the identity before inviting';
  ELSIF v_existing_count=1 THEN
    SELECT p.* INTO v_existing
      FROM public.profiles p
     WHERE pg_catalog.lower(pg_catalog.btrim(coalesce(p.email,'')))=v_email
     FOR UPDATE;
    IF v_existing.organization_id IS DISTINCT FROM v_org OR NOT v_existing.is_active THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the existing profile belongs to another or inactive organization';
    END IF;
    IF EXISTS(SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_existing.id)
       OR EXISTS(SELECT 1 FROM public.customers c WHERE c.profile_id=v_existing.id)
       OR EXISTS(
         SELECT 1 FROM public.customer_company_memberships m
          WHERE m.profile_id=v_existing.id AND m.status='active'
       ) THEN
      RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='this email already belongs to a customer or a role-bearing profile; manage the existing account instead';
    END IF;
    IF v_existing.auth_user_id IS NOT NULL AND NOT EXISTS(
      SELECT 1 FROM auth.users u
       WHERE u.id=v_existing.auth_user_id
         AND pg_catalog.lower(pg_catalog.btrim(coalesce(u.email,'')))=v_email
    ) THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the existing auth identity does not match the invited email';
    END IF;
    v_existing_profile_id := v_existing.id;
  END IF;

  v_token := pg_catalog.encode(public.gen_random_bytes(32),'hex');
  v_expires_at := pg_catalog.now() + pg_catalog.make_interval(hours=>p_expires_hours);
  INSERT INTO public.organization_staff_invitations(
    organization_id,invited_email,invited_role,token_hash,
    invited_by_profile_id,profile_id,expires_at
  )
  VALUES(
    v_org,v_email,v_role,
    pg_catalog.encode(public.digest(v_token,'sha256'),'hex'),
    v_actor,v_existing_profile_id,v_expires_at
  )
  RETURNING id INTO v_invitation_id;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,new_value,created_at
  )
  VALUES(
    v_org,v_actor,'organization_staff_invitation.created',
    'organization_staff_invitation',v_invitation_id,
    pg_catalog.jsonb_build_object(
      'email',v_email,'role',v_role,'expires_at',v_expires_at
    ),pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'invitation_id',v_invitation_id,
    'invited_email',v_email,
    'invited_role',v_role,
    'token',v_token,
    'expires_at',v_expires_at
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.list_organization_staff_invitations()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.current_organization_id();
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR public.current_profile_id() IS NULL
     OR v_org IS NULL OR NOT public.can_manage_user_roles() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='admin role required to list staff invitations';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'invitation_id',q.id,
        'invited_email',q.invited_email,
        'invited_role',q.invited_role,
        'status',CASE WHEN q.status='pending' AND q.expires_at<=pg_catalog.now()
                      THEN 'expired' ELSE q.status END,
        'expires_at',q.expires_at,
        'created_at',q.created_at,
        'accepted_at',q.accepted_at,
        'account_created',q.profile_id IS NOT NULL,
        'account_linked',q.auth_user_id IS NOT NULL
      ) ORDER BY q.created_at DESC
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM (
    SELECT i.*,p.auth_user_id
      FROM public.organization_staff_invitations i
      LEFT JOIN public.profiles p ON p.id=i.profile_id
     WHERE i.organization_id=v_org
     ORDER BY i.created_at DESC
     LIMIT 100
  ) q;

  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.revoke_organization_staff_invitation(p_invitation_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_invitation public.organization_staff_invitations%ROWTYPE;
  v_next_status text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_user_roles() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='admin role required to revoke staff invitations';
  END IF;
  IF p_invitation_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invitation id is required';
  END IF;

  SELECT i.* INTO v_invitation
    FROM public.organization_staff_invitations i
   WHERE i.id=p_invitation_id AND i.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND OR v_invitation.status<>'pending' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='invitation is not pending or does not belong to the active organization';
  END IF;

  v_next_status := CASE WHEN v_invitation.expires_at<=pg_catalog.now() THEN 'expired' ELSE 'revoked' END;
  UPDATE public.organization_staff_invitations
     SET status=v_next_status,
         revoked_at=CASE WHEN v_next_status='revoked' THEN pg_catalog.now() ELSE NULL END,
         updated_at=pg_catalog.now()
   WHERE id=v_invitation.id AND organization_id=v_org AND status='pending';

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  )
  VALUES(
    v_org,v_actor,
    CASE WHEN v_next_status='expired'
         THEN 'organization_staff_invitation.expired'
         ELSE 'organization_staff_invitation.revoked' END,
    'organization_staff_invitation',v_invitation.id,
    pg_catalog.jsonb_build_object('status','pending'),
    pg_catalog.jsonb_build_object('status',v_next_status,'email',v_invitation.invited_email),
    pg_catalog.now()
  );
  RETURN true;
END;
$function$;
CREATE OR REPLACE FUNCTION public.accept_organization_staff_invitation(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_auth_email text;
  v_confirmed_at timestamptz;
  v_profile_id uuid;
  v_profile public.profiles%ROWTYPE;
  v_invitation public.organization_staff_invitations%ROWTYPE;
  v_has_role boolean;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in with the invited email first';
  END IF;
  IF coalesce(p_token,'') !~ '^[0-9a-fA-F]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='staff invitation token is invalid';
  END IF;

  SELECT pg_catalog.lower(pg_catalog.btrim(coalesce(u.email,''))),u.email_confirmed_at
    INTO v_auth_email,v_confirmed_at
    FROM auth.users u
   WHERE u.id=auth.uid();
  IF NOT FOUND OR v_confirmed_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='confirm the invited email before accepting the staff invitation';
  END IF;
  IF v_auth_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the authenticated email is not valid';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('aghbari:profile-email:' || v_auth_email,0)
  );

  -- Resolve and lock the exact invitation before profile provisioning. Invalid or
  -- mismatched tokens must not create even a roleless profile or bind an identity.
  SELECT i.* INTO v_invitation
    FROM public.organization_staff_invitations i
   WHERE i.token_hash=pg_catalog.encode(public.digest(pg_catalog.lower(pg_catalog.btrim(p_token)),'sha256'),'hex')
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff invitation does not exist';
  END IF;
  IF v_invitation.invited_email<>v_auth_email THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in with the exact email address that received this invitation';
  END IF;

  IF v_invitation.status='accepted' THEN
    SELECT p.* INTO v_profile
      FROM public.profiles p
     WHERE p.auth_user_id=auth.uid() AND p.is_active=true
     FOR UPDATE;
    IF NOT FOUND OR pg_catalog.lower(pg_catalog.btrim(coalesce(v_profile.email,'')))<>v_auth_email
       OR v_invitation.accepted_by_profile_id IS DISTINCT FROM v_profile.id
       OR v_invitation.profile_id IS DISTINCT FROM v_profile.id THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='accepted invitation replay belongs to a different profile';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'invitation_id',v_invitation.id,'profile_id',v_profile.id,
      'email',v_auth_email,'role',v_invitation.invited_role,
      'status','accepted','replayed',true
    );
  END IF;

  IF v_invitation.status<>'pending' OR v_invitation.expires_at<=pg_catalog.now() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff invitation is expired, revoked or already used';
  END IF;
  IF NOT EXISTS(
    SELECT 1 FROM public.organizations o
     WHERE o.id=v_invitation.organization_id AND o.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the invited organization is no longer active';
  END IF;

  -- ensure_profile recognizes this confirmed, tenant-bound invitation and
  -- deliberately creates a roleless profile until this transaction assigns the role.
  PERFORM public.ensure_profile(NULL);

  SELECT p.* INTO v_profile
    FROM public.profiles p
   WHERE p.auth_user_id=auth.uid() AND p.is_active=true
   FOR UPDATE;
  IF NOT FOUND OR pg_catalog.lower(pg_catalog.btrim(coalesce(v_profile.email,'')))<>v_auth_email THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the active profile does not match the confirmed email';
  END IF;
  v_profile_id := v_profile.id;

  IF v_invitation.profile_id IS DISTINCT FROM v_profile_id
     OR v_profile.organization_id IS DISTINCT FROM v_invitation.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the invitation is not bound to this profile and organization';
  END IF;

  SELECT EXISTS(
    SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_profile_id
  ) INTO v_has_role;
  IF v_has_role THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='this identity already has a role; customer and staff identities cannot be converted by invitation';
  END IF;
  IF EXISTS(SELECT 1 FROM public.customers c WHERE c.profile_id=v_profile_id)
     OR EXISTS(
       SELECT 1 FROM public.customer_company_memberships m
        WHERE m.profile_id=v_profile_id AND m.status='active'
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer-linked identities cannot accept a staff invitation';
  END IF;

  INSERT INTO public.user_roles(profile_id,role)
  VALUES(v_profile_id,v_invitation.invited_role);

  UPDATE public.organization_staff_invitations
     SET status='accepted',
         accepted_by_profile_id=v_profile_id,
         accepted_at=pg_catalog.now(),
         updated_at=pg_catalog.now()
   WHERE id=v_invitation.id AND status='pending';

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  )
  VALUES(
    v_invitation.organization_id,v_profile_id,
    'organization_staff_invitation.accepted',
    'organization_staff_invitation',v_invitation.id,
    pg_catalog.jsonb_build_object('status','pending'),
    pg_catalog.jsonb_build_object(
      'status','accepted','email',v_auth_email,
      'profile_id',v_profile_id,'role',v_invitation.invited_role
    ),pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'invitation_id',v_invitation.id,
    'profile_id',v_profile_id,
    'email',v_auth_email,
    'role',v_invitation.invited_role,
    'status','accepted',
    'replayed',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.ensure_profile(_full_name text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_email text := pg_catalog.lower(pg_catalog.btrim(coalesce(auth.jwt() ->> 'email','')));
  v_pid uuid;
  v_org uuid;
  v_invitation public.organization_staff_invitations%ROWTYPE;
  v_name text;
  v_roles text[];
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='not authenticated';
  END IF;

  IF v_email<>'' THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended('aghbari:profile-email:' || v_email,0)
    );
  END IF;

  SELECT p.id INTO v_pid
    FROM public.profiles p
   WHERE p.auth_user_id=v_uid;
  IF v_pid IS NULL THEN
    SELECT i.* INTO v_invitation
      FROM public.organization_staff_invitations i
     WHERE i.invited_email=v_email
       AND i.status='pending'
       AND i.expires_at>pg_catalog.now()
     FOR UPDATE;

    IF FOUND THEN
      IF NOT EXISTS(
        SELECT 1 FROM auth.users u
         WHERE u.id=v_uid
           AND u.email_confirmed_at IS NOT NULL
           AND pg_catalog.lower(pg_catalog.btrim(coalesce(u.email,'')))=v_email
      ) THEN
        RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='confirm the invited email before linking a staff profile';
      END IF;

      SELECT o.id INTO v_org
        FROM public.organizations o
       WHERE o.id=v_invitation.organization_id AND o.is_active;
      IF v_org IS NULL THEN
        RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the invited organization is no longer active';
      END IF;

      IF v_invitation.profile_id IS NOT NULL THEN
        SELECT p.id INTO v_pid
          FROM public.profiles p
         WHERE p.id=v_invitation.profile_id
           AND p.auth_user_id IS NULL
           AND p.organization_id=v_org
         FOR UPDATE;
        IF NOT FOUND THEN
          RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the staff invitation is already bound to another identity';
        END IF;
        UPDATE public.profiles
           SET auth_user_id=v_uid,
               full_name=coalesce(nullif(pg_catalog.btrim(_full_name),''),full_name),
               updated_at=pg_catalog.now()
         WHERE id=v_pid;
      ELSE
        INSERT INTO public.profiles(auth_user_id,organization_id,full_name,email)
        VALUES(
          v_uid,v_org,
          coalesce(nullif(pg_catalog.btrim(_full_name),''),nullif(pg_catalog.split_part(v_email,'@',1),''),'موظف'),
          nullif(v_email,'')
        )
        RETURNING id INTO v_pid;
        UPDATE public.organization_staff_invitations
           SET profile_id=v_pid,updated_at=pg_catalog.now()
         WHERE id=v_invitation.id AND status='pending' AND profile_id IS NULL;
        IF NOT FOUND THEN
          RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='the staff invitation changed while the profile was being created';
        END IF;
      END IF;
    ELSE
      -- Preserve the existing pre-provisioned-profile link and ordinary customer signup behavior.
      SELECT p.id INTO v_pid
        FROM public.profiles p
       WHERE pg_catalog.lower(coalesce(p.email,''))=v_email
         AND p.auth_user_id IS NULL
       ORDER BY p.created_at
       LIMIT 1
       FOR UPDATE;
      IF v_pid IS NOT NULL THEN
        UPDATE public.profiles
           SET auth_user_id=v_uid,
               full_name=coalesce(nullif(pg_catalog.btrim(_full_name),''),full_name),
               updated_at=pg_catalog.now()
         WHERE id=v_pid;
      ELSE
        SELECT o.id INTO v_org
          FROM public.organizations o
         WHERE o.is_active
         ORDER BY o.created_at
         LIMIT 1;
        IF v_org IS NULL THEN
          RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='no active organization is configured';
        END IF;
        INSERT INTO public.profiles(auth_user_id,organization_id,full_name,email)
        VALUES(
          v_uid,v_org,
          coalesce(nullif(pg_catalog.btrim(_full_name),''),nullif(pg_catalog.split_part(v_email,'@',1),''),'مستخدم'),
          nullif(v_email,'')
        )
        RETURNING id INTO v_pid;
        -- New self-service registrations without a live staff invitation remain customers.
        INSERT INTO public.user_roles(profile_id,role)
        VALUES(v_pid,'customer') ON CONFLICT DO NOTHING;
      END IF;
    END IF;
  END IF;

  SELECT p.full_name INTO v_name
    FROM public.profiles p WHERE p.id=v_pid;
  SELECT pg_catalog.array_agg(r.role ORDER BY r.role) INTO v_roles
    FROM public.user_roles r WHERE r.profile_id=v_pid;

  RETURN pg_catalog.jsonb_build_object(
    'profile_id',v_pid,
    'full_name',v_name,
    'email',v_email,
    'roles',coalesce(v_roles,ARRAY[]::text[])
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_organization_staff_invitation(text,text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_organization_staff_invitation(text,text,integer) TO authenticated;
REVOKE ALL ON FUNCTION public.list_organization_staff_invitations() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_organization_staff_invitations() TO authenticated;
REVOKE ALL ON FUNCTION public.revoke_organization_staff_invitation(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.revoke_organization_staff_invitation(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.accept_organization_staff_invitation(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.accept_organization_staff_invitation(text) TO authenticated;
REVOKE ALL ON FUNCTION public.ensure_profile(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.ensure_profile(text) TO authenticated;
COMMENT ON TABLE public.organization_staff_invitations IS
  'Tenant-bound one-time employee invitation. Raw tokens are returned once and never stored; accepted roles are limited to non-admin staff roles.';
COMMENT ON FUNCTION public.create_organization_staff_invitation(text,text,integer) IS
  'Admin-only tenant-scoped employee invite creation with global email uniqueness, bounded expiry and append-only audit.';
COMMENT ON FUNCTION public.accept_organization_staff_invitation(text) IS
  'Accepts a pending employee invite only for the confirmed Auth email and its roleless profile bound to the invited tenant; exact same-profile replay is safe.';
COMMENT ON FUNCTION public.ensure_profile(text) IS
  'Server-side profile bootstrap; pending employee invitations provision roleless tenant-bound profiles, otherwise existing pre-provision and customer signup behavior is preserved.';
NOTIFY pgrst, 'reload schema';
