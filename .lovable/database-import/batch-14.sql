-- SOURCE: 20261117052016_authorization_v2_business_command_guards.sql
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
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT public.current_actor_has_capability('inventory.transfer.create') THEN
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

  UPDATE public.inventory_balances
     SET quantity_on_hand=quantity_on_hand-p_quantity,
         last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
   WHERE product_id=p_product_id AND warehouse_id=p_source_warehouse_id
   RETURNING quantity_available INTO v_source_available_after;
  UPDATE public.inventory_balances
     SET quantity_on_hand=quantity_on_hand+p_quantity,
         last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
   WHERE product_id=p_product_id AND warehouse_id=p_destination_warehouse_id
   RETURNING quantity_available INTO v_destination_available_after;

  INSERT INTO public.inventory_movements(
    product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
  ) VALUES
    (p_product_id,p_source_warehouse_id,'transfer_out',-p_quantity,v_source_available_after,'inventory_transfer',v_transfer_id,v_reason,v_actor),
    (p_product_id,p_destination_warehouse_id,'transfer_in',p_quantity,v_destination_available_after,'inventory_transfer',v_transfer_id,v_reason,v_actor);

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
CREATE OR REPLACE FUNCTION public.start_stock_count(p_warehouse_id uuid,p_idempotency_key text,p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
 v_actor uuid := public.current_profile_id(); v_org uuid; v_session public.stock_count_sessions%ROWTYPE;
 v_existing_id uuid; v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
 v_notes text := nullif(pg_catalog.btrim(coalesce(p_notes,'')),''); v_line_count integer := 0;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_actor_has_capability('inventory.count.enter') THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization required to start a stock count';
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
CREATE OR REPLACE FUNCTION public.set_stock_count_line(p_session_id uuid,p_product_id uuid,p_counted_quantity numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_actor uuid := public.current_profile_id(); v_org uuid; v_session public.stock_count_sessions%ROWTYPE; v_line public.stock_count_lines%ROWTYPE;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_actor_has_capability('inventory.count.enter') THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization required to record a stock count';
 END IF;
 IF p_session_id IS NULL OR p_product_id IS NULL OR p_counted_quantity IS NULL
  OR p_counted_quantity::text IN ('NaN','Infinity','-Infinity') OR p_counted_quantity<0
  OR p_counted_quantity>999999999999.999 OR pg_catalog.round(p_counted_quantity,3)<>p_counted_quantity THEN
  RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='counted quantity must be non-negative with at most three decimals';
 END IF;
 SELECT s.* INTO v_session FROM public.stock_count_sessions s WHERE s.id=p_session_id AND s.organization_id=v_org FOR UPDATE;
 IF NOT FOUND OR v_session.status<>'open' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock count is not open'; END IF;
 SELECT l.* INTO v_line FROM public.stock_count_lines l WHERE l.session_id=v_session.id AND l.organization_id=v_org AND l.product_id=p_product_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product is not part of this stock-count snapshot'; END IF;
 UPDATE public.stock_count_lines SET counted_quantity=p_counted_quantity,variance=p_counted_quantity-v_line.expected_quantity,counted_at=pg_catalog.now()
  WHERE id=v_line.id RETURNING * INTO v_line;
 UPDATE public.stock_count_sessions s SET counted_lines=(SELECT pg_catalog.count(*)::integer FROM public.stock_count_lines l WHERE l.session_id=s.id AND l.counted_quantity IS NOT NULL)
  WHERE s.id=v_session.id;
 RETURN pg_catalog.to_jsonb(v_line);
END;
$$;
REVOKE ALL ON FUNCTION public.set_stock_count_line(uuid,uuid,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_stock_count_line(uuid,uuid,numeric) TO authenticated;
CREATE OR REPLACE FUNCTION public.complete_stock_count(p_session_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
 v_actor uuid := public.current_profile_id(); v_org uuid; v_session public.stock_count_sessions%ROWTYPE;
 v_line public.stock_count_lines%ROWTYPE; v_balance public.inventory_balances%ROWTYPE;
 v_delta numeric(15,3); v_available numeric(15,3); v_adjusted_lines integer := 0;
 v_positive numeric(20,3) := 0; v_negative numeric(20,3) := 0; v_line_count integer := 0; v_counted_lines integer := 0;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_actor_has_capability('inventory.count.finalize') THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to finalize a stock count';
 END IF;
 SELECT s.* INTO v_session FROM public.stock_count_sessions s WHERE s.id=p_session_id AND s.organization_id=v_org FOR UPDATE;
 IF NOT FOUND OR v_session.status<>'open' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock count is not open'; END IF;
 SELECT pg_catalog.count(*)::integer,pg_catalog.count(l.counted_quantity)::integer INTO v_line_count,v_counted_lines
  FROM public.stock_count_lines l WHERE l.session_id=v_session.id;
 IF v_line_count=0 OR v_counted_lines<>v_line_count OR v_session.counted_lines<>v_session.total_lines THEN
  RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='all stock-count lines must be counted before finalization';
 END IF;
 FOR v_line IN SELECT l.* FROM public.stock_count_lines l WHERE l.session_id=v_session.id ORDER BY l.product_id
 LOOP
  SELECT ib.* INTO v_balance FROM public.inventory_balances ib WHERE ib.product_id=v_line.product_id AND ib.warehouse_id=v_session.warehouse_id FOR UPDATE;
  IF NOT FOUND OR v_balance.quantity_on_hand IS DISTINCT FROM v_line.expected_quantity
   OR v_balance.quantity_reserved IS DISTINCT FROM v_line.expected_reserved_quantity
   OR v_balance.last_movement_at IS DISTINCT FROM v_line.expected_last_movement_at THEN
   RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='stock balance changed after the count snapshot; cancel this session and start a new count';
  END IF;
  IF v_line.counted_quantity<v_balance.quantity_reserved THEN
   RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='counted quantity is below reserved stock; resolve reserved orders before finalization';
  END IF;
  v_delta:=v_line.counted_quantity-v_line.expected_quantity;
  IF v_delta<>0 THEN
   UPDATE public.inventory_balances SET quantity_on_hand=v_line.counted_quantity,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
    WHERE id=v_balance.id RETURNING quantity_available INTO v_available;
   INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by)
   VALUES(v_line.product_id,v_session.warehouse_id,'stock_count_adjustment',v_delta,v_available,'stock_count_session',v_session.id,
    pg_catalog.left('Physical stock count'||CASE WHEN v_session.notes IS NULL THEN '' ELSE ': '||v_session.notes END,1000),v_actor);
   v_adjusted_lines:=v_adjusted_lines+1;
   IF v_delta>0 THEN v_positive:=v_positive+v_delta; ELSE v_negative:=v_negative+(-v_delta); END IF;
  END IF;
  UPDATE public.stock_count_lines SET completed_quantity=v_line.counted_quantity,variance=v_delta,completed_at=pg_catalog.now() WHERE id=v_line.id;
 END LOOP;
 UPDATE public.stock_count_sessions SET status='completed',completed_by=v_actor,completed_at=pg_catalog.now(),counted_lines=total_lines WHERE id=v_session.id;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
 VALUES(v_org,v_actor,'inventory.stock_count.completed','stock_count_session',v_session.id,
  pg_catalog.jsonb_build_object('warehouse_id',v_session.warehouse_id,'total_lines',v_line_count),
  pg_catalog.jsonb_build_object('adjusted_lines',v_adjusted_lines,'positive_adjustment',v_positive,'negative_adjustment',v_negative,'notes',v_session.notes));
 RETURN pg_catalog.jsonb_build_object('session_id',v_session.id,'status','completed','total_lines',v_line_count,'adjusted_lines',v_adjusted_lines,'positive_adjustment',v_positive,'negative_adjustment',v_negative);
END;
$$;
REVOKE ALL ON FUNCTION public.complete_stock_count(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.complete_stock_count(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.cancel_stock_count(p_session_id uuid,p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE v_actor uuid := public.current_profile_id(); v_org uuid; v_session public.stock_count_sessions%ROWTYPE; v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_actor_has_capability('inventory.count.finalize') THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to cancel a stock count';
 END IF;
 IF p_session_id IS NULL OR v_reason IS NULL OR pg_catalog.char_length(v_reason)>1000 THEN
  RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock-count cancellation requires a reason between 1 and 1000 characters';
 END IF;
 SELECT s.* INTO v_session FROM public.stock_count_sessions s WHERE s.id=p_session_id AND s.organization_id=v_org FOR UPDATE;
 IF NOT FOUND OR v_session.status<>'open' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock count is not open'; END IF;
 UPDATE public.stock_count_sessions SET status='cancelled',cancelled_by=v_actor,cancelled_at=pg_catalog.now(),cancellation_reason=v_reason WHERE id=v_session.id;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
 VALUES(v_org,v_actor,'inventory.stock_count.cancelled','stock_count_session',v_session.id,
  pg_catalog.jsonb_build_object('status','open','warehouse_id',v_session.warehouse_id),
  pg_catalog.jsonb_build_object('status','cancelled','reason',v_reason));
 RETURN pg_catalog.jsonb_build_object('session_id',v_session.id,'status','cancelled','reason',v_reason);
END;
$$;
REVOKE ALL ON FUNCTION public.cancel_stock_count(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.cancel_stock_count(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.save_product_price_grid(p_changes jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid := public.current_organization_id();
  v_profile_id uuid := public.current_profile_id();
  v_item jsonb;
  v_id uuid;
  v_old_base numeric;
  v_old_ww numeric;
  v_old_wholesale numeric;
  v_old_retail numeric;
  v_expected_base numeric;
  v_expected_ww numeric;
  v_expected_wholesale numeric;
  v_expected_retail numeric;
  v_new_base numeric;
  v_new_ww numeric;
  v_new_wholesale numeric;
  v_new_retail numeric;
  v_count integer := 0;
  v_ids uuid[] := ARRAY[]::uuid[];
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR v_profile_id IS NULL
     OR NOT public.current_actor_has_capability('pricing.edit_draft') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Price grid updates require pricing.edit_draft capability in the active organization';
  END IF;
  IF p_changes IS NULL OR jsonb_typeof(p_changes) <> 'array'
     OR jsonb_array_length(p_changes) < 1 OR jsonb_array_length(p_changes) > 200 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Price grid batch must contain between 1 and 200 products';
  END IF;
  IF (
    SELECT count(DISTINCT (value ->> 'id')::uuid)
    FROM jsonb_array_elements(p_changes)
  ) <> jsonb_array_length(p_changes) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Price grid batch contains duplicate product ids';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_changes)
  LOOP
    IF jsonb_typeof(v_item) <> 'object'
      OR (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_object_keys(v_item)) <> 9
      OR NOT (v_item ?& ARRAY[
        'id','expected_base_price','expected_price_wholesale_of_wholesale',
        'expected_price_wholesale','expected_price_retail','base_price',
        'price_wholesale_of_wholesale','price_wholesale','price_retail'
      ])
      OR jsonb_typeof(v_item -> 'id') <> 'string'
      OR jsonb_typeof(v_item -> 'expected_base_price') <> 'number'
      OR jsonb_typeof(v_item -> 'expected_price_wholesale_of_wholesale') <> 'number'
      OR jsonb_typeof(v_item -> 'expected_price_wholesale') <> 'number'
      OR jsonb_typeof(v_item -> 'expected_price_retail') <> 'number'
      OR jsonb_typeof(v_item -> 'base_price') <> 'number'
      OR jsonb_typeof(v_item -> 'price_wholesale_of_wholesale') <> 'number'
      OR jsonb_typeof(v_item -> 'price_wholesale') <> 'number'
      OR jsonb_typeof(v_item -> 'price_retail') <> 'number' THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Each price row must contain exactly the id, four expected values and four new numeric prices';
    END IF;
    v_id := (v_item ->> 'id')::uuid;
    v_expected_base := (v_item ->> 'expected_base_price')::numeric;
    v_expected_ww := (v_item ->> 'expected_price_wholesale_of_wholesale')::numeric;
    v_expected_wholesale := (v_item ->> 'expected_price_wholesale')::numeric;
    v_expected_retail := (v_item ->> 'expected_price_retail')::numeric;
    v_new_base := (v_item ->> 'base_price')::numeric;
    v_new_ww := (v_item ->> 'price_wholesale_of_wholesale')::numeric;
    v_new_wholesale := (v_item ->> 'price_wholesale')::numeric;
    v_new_retail := (v_item ->> 'price_retail')::numeric;
    IF least(v_new_base,v_new_ww,v_new_wholesale,v_new_retail) < 0
      OR v_new_base > 999999999999 OR v_new_ww > 999999999999
      OR v_new_wholesale > 999999999999 OR v_new_retail > 999999999999
      OR round(v_new_base,2) <> v_new_base OR round(v_new_ww,2) <> v_new_ww
      OR round(v_new_wholesale,2) <> v_new_wholesale OR round(v_new_retail,2) <> v_new_retail THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Prices must be non-negative, no greater than 999999999999, with at most two decimal places';
    END IF;
    SELECT p.base_price,p.price_wholesale_of_wholesale,p.price_wholesale,p.price_retail
      INTO v_old_base,v_old_ww,v_old_wholesale,v_old_retail
    FROM public.products AS p
    WHERE p.id=v_id AND p.organization_id=v_organization_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Product not found in current organization';
    END IF;
    IF v_old_base IS DISTINCT FROM v_expected_base
      OR v_old_ww IS DISTINCT FROM v_expected_ww
      OR v_old_wholesale IS DISTINCT FROM v_expected_wholesale
      OR v_old_retail IS DISTINCT FROM v_expected_retail THEN
      RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'A product price changed after the grid was loaded; reload and review the current values';
    END IF;
    UPDATE public.products AS p
    SET base_price=v_new_base,
        price_wholesale_of_wholesale=v_new_ww,
        price_wholesale=v_new_wholesale,
        price_retail=v_new_retail
    WHERE p.id=v_id AND p.organization_id=v_organization_id;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES (
      v_organization_id,v_profile_id,'product.price_grid_updated','product',v_id,
      jsonb_build_object('base_price',v_old_base,'price_wholesale_of_wholesale',v_old_ww,'price_wholesale',v_old_wholesale,'price_retail',v_old_retail),
      jsonb_build_object('base_price',v_new_base,'price_wholesale_of_wholesale',v_new_ww,'price_wholesale',v_new_wholesale,'price_retail',v_new_retail)
    );
    v_count := v_count + 1;
    v_ids := array_append(v_ids,v_id);
  END LOOP;
  RETURN jsonb_build_object('updated_count',v_count,'product_ids',to_jsonb(v_ids));
END
$function$;
REVOKE ALL ON FUNCTION public.save_product_price_grid(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_product_price_grid(jsonb) TO authenticated;
CREATE OR REPLACE FUNCTION public.purchase_orders_can_manage()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT auth.uid() IS NOT NULL AND public.current_profile_id() IS NOT NULL
   AND public.current_actor_has_capability('purchasing.orders.manage');
$function$;
REVOKE ALL ON FUNCTION public.purchase_orders_can_manage() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.purchase_orders_can_manage() TO authenticated;
CREATE OR REPLACE FUNCTION public.can_manage_finance()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT auth.uid() IS NOT NULL AND public.current_profile_id() IS NOT NULL
   AND public.current_actor_has_capability('finance.workspace.manage');
$function$;
REVOKE ALL ON FUNCTION public.can_manage_finance() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.can_manage_finance() TO authenticated;

-- SOURCE: 20261117100000_stock_count_line_manager_access.sql
CREATE OR REPLACE FUNCTION public.set_stock_count_line(
  p_session_id uuid,
  p_product_id uuid,
  p_counted_quantity numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_session public.stock_count_sessions%ROWTYPE;
  v_line public.stock_count_lines%ROWTYPE;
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
     OR NOT (public.is_staff() OR public.operational_tasks_can_manage()) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'active staff, administrator or manager organization required to record a stock count';
  END IF;

  IF p_session_id IS NULL
     OR p_product_id IS NULL
     OR p_counted_quantity IS NULL
     OR p_counted_quantity::text IN ('NaN', 'Infinity', '-Infinity')
     OR p_counted_quantity < 0
     OR p_counted_quantity > 999999999999.999
     OR pg_catalog.round(p_counted_quantity, 3) <> p_counted_quantity THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'counted quantity must be non-negative with at most three decimals';
  END IF;

  SELECT s.*
    INTO v_session
    FROM public.stock_count_sessions s
   WHERE s.id = p_session_id
     AND s.organization_id = v_org
   FOR UPDATE;

  IF NOT FOUND OR v_session.status <> 'open' THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'stock count is not open';
  END IF;

  SELECT l.*
    INTO v_line
    FROM public.stock_count_lines l
   WHERE l.session_id = v_session.id
     AND l.organization_id = v_org
     AND l.product_id = p_product_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'product is not part of this stock-count snapshot';
  END IF;

  UPDATE public.stock_count_lines
     SET counted_quantity = p_counted_quantity,
         variance = p_counted_quantity - v_line.expected_quantity,
         counted_at = pg_catalog.now()
   WHERE id = v_line.id
   RETURNING * INTO v_line;

  UPDATE public.stock_count_sessions s
     SET counted_lines = (
       SELECT pg_catalog.count(*)::integer
         FROM public.stock_count_lines l
        WHERE l.session_id = s.id
          AND l.counted_quantity IS NOT NULL
     )
   WHERE s.id = v_session.id;

  RETURN pg_catalog.to_jsonb(v_line);
END
$function$;
REVOKE ALL ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric)
  TO authenticated;
COMMENT ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) IS
  'Records a counted quantity for an open tenant-scoped stock-count snapshot. Mirrors start_stock_count admission for active staff and operational managers; it does not grant inventory adjustment or stock-count finalization authority.';

-- SOURCE: 20261117110000_restore_stock_count_capability_guard.sql
CREATE OR REPLACE FUNCTION public.start_stock_count(
  p_warehouse_id uuid,
  p_idempotency_key text,
  p_notes text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_session public.stock_count_sessions%ROWTYPE;
  v_existing_id uuid;
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key, ''));
  v_notes text := nullif(pg_catalog.btrim(coalesce(p_notes, '')), '');
  v_line_count integer := 0;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.count.enter') THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'inventory.count.enter capability and active organization are required to start a stock count';
  END IF;

  IF p_warehouse_id IS NULL OR v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'warehouse and valid stock-count idempotency key are required';
  END IF;
  IF v_notes IS NOT NULL AND pg_catalog.char_length(v_notes) > 1000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'stock-count notes cannot exceed 1000 characters';
  END IF;

  PERFORM 1 FROM public.warehouses w
   WHERE w.id = p_warehouse_id AND w.organization_id = v_org AND w.is_active = true
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'warehouse is unavailable in this organization';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':stock-count-key:' || v_key, 0)
  );
  SELECT s.* INTO v_session
    FROM public.stock_count_sessions s
   WHERE s.organization_id = v_org AND s.idempotency_key = v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_session.warehouse_id IS DISTINCT FROM p_warehouse_id
       OR v_session.notes IS DISTINCT FROM v_notes THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'stock-count idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.to_jsonb(v_session) || pg_catalog.jsonb_build_object('replayed', true);
  END IF;

  SELECT s.id INTO v_existing_id
    FROM public.stock_count_sessions s
   WHERE s.organization_id = v_org AND s.warehouse_id = p_warehouse_id AND s.status = 'open'
   FOR UPDATE;
  IF FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55006',
      MESSAGE = 'an open stock count already exists for this warehouse';
  END IF;

  INSERT INTO public.stock_count_sessions(
    organization_id, warehouse_id, status, idempotency_key, notes, started_by
  ) VALUES (v_org, p_warehouse_id, 'open', v_key, v_notes, v_actor)
  RETURNING * INTO v_session;

  PERFORM 1
    FROM public.inventory_balances ib
    JOIN public.products p ON p.id = ib.product_id
      AND p.organization_id = v_org AND p.status = 'active'
   WHERE ib.warehouse_id = p_warehouse_id
   ORDER BY ib.product_id FOR SHARE OF ib;

  INSERT INTO public.stock_count_lines(
    organization_id, session_id, product_id, product_code, product_name, unit,
    expected_quantity, expected_reserved_quantity, expected_last_movement_at
  )
  SELECT v_org, v_session.id, ib.product_id, coalesce(p.item_code, p.name),
    p.name, p.unit, ib.quantity_on_hand, ib.quantity_reserved, ib.last_movement_at
    FROM public.inventory_balances ib
    JOIN public.products p ON p.id = ib.product_id
      AND p.organization_id = v_org AND p.status = 'active'
   WHERE ib.warehouse_id = p_warehouse_id
   ORDER BY ib.product_id;

  GET DIAGNOSTICS v_line_count = ROW_COUNT;
  IF v_line_count = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'no verified inventory balances exist for this warehouse';
  END IF;

  UPDATE public.stock_count_sessions
     SET total_lines = v_line_count, counted_lines = 0
   WHERE id = v_session.id
  RETURNING * INTO v_session;

  RETURN pg_catalog.to_jsonb(v_session) || pg_catalog.jsonb_build_object('replayed', false);
END
$function$;
CREATE OR REPLACE FUNCTION public.set_stock_count_line(
  p_session_id uuid,
  p_product_id uuid,
  p_counted_quantity numeric
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_session public.stock_count_sessions%ROWTYPE;
  v_line public.stock_count_lines%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.count.enter') THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'inventory.count.enter capability and active organization are required to record a stock count';
  END IF;

  IF p_session_id IS NULL OR p_product_id IS NULL OR p_counted_quantity IS NULL
     OR p_counted_quantity::text IN ('NaN', 'Infinity', '-Infinity')
     OR p_counted_quantity < 0 OR p_counted_quantity > 999999999999.999
     OR pg_catalog.round(p_counted_quantity, 3) <> p_counted_quantity THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'counted quantity must be non-negative with at most three decimals';
  END IF;

  SELECT s.* INTO v_session
    FROM public.stock_count_sessions s
   WHERE s.id = p_session_id AND s.organization_id = v_org
   FOR UPDATE;
  IF NOT FOUND OR v_session.status <> 'open' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'stock count is not open';
  END IF;

  SELECT l.* INTO v_line
    FROM public.stock_count_lines l
   WHERE l.session_id = v_session.id AND l.organization_id = v_org
     AND l.product_id = p_product_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product is not part of this stock-count snapshot';
  END IF;

  UPDATE public.stock_count_lines
     SET counted_quantity = p_counted_quantity,
         variance = p_counted_quantity - v_line.expected_quantity,
         counted_at = pg_catalog.now()
   WHERE id = v_line.id
  RETURNING * INTO v_line;

  UPDATE public.stock_count_sessions s
     SET counted_lines = (
       SELECT pg_catalog.count(*)::integer
         FROM public.stock_count_lines l
        WHERE l.session_id = s.id AND l.counted_quantity IS NOT NULL
     )
   WHERE s.id = v_session.id;

  RETURN pg_catalog.to_jsonb(v_line);
END
$function$;
REVOKE ALL ON FUNCTION public.start_stock_count(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_stock_count(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) TO authenticated;
COMMENT ON FUNCTION public.start_stock_count(uuid, text, text) IS
  'Creates a tenant-scoped source-backed count only when the active actor has inventory.count.enter; does not grant inventory.balance.adjust or inventory.count.finalize.';
COMMENT ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) IS
  'Records a line in an open tenant-scoped count only when the active actor has inventory.count.enter; draft count entry never moves canonical inventory balances.';

-- SOURCE: 20261117111000_stock_count_resource_scoped_entry_guard.sql
CREATE OR REPLACE FUNCTION public.start_stock_count(
  p_warehouse_id uuid,
  p_idempotency_key text,
  p_notes text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_session public.stock_count_sessions%ROWTYPE;
  v_existing_id uuid;
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key, ''));
  v_notes text := nullif(pg_catalog.btrim(coalesce(p_notes, '')), '');
  v_line_count integer := 0;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.count.enter', p_warehouse_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'inventory.count.enter capability and active organization are required to start a stock count';
  END IF;

  IF p_warehouse_id IS NULL OR v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'warehouse and valid stock-count idempotency key are required';
  END IF;
  IF v_notes IS NOT NULL AND pg_catalog.char_length(v_notes) > 1000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'stock-count notes cannot exceed 1000 characters';
  END IF;

  PERFORM 1 FROM public.warehouses w
   WHERE w.id = p_warehouse_id AND w.organization_id = v_org AND w.is_active = true
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'warehouse is unavailable in this organization';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':stock-count-key:' || v_key, 0)
  );
  SELECT s.* INTO v_session
    FROM public.stock_count_sessions s
   WHERE s.organization_id = v_org AND s.idempotency_key = v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_session.warehouse_id IS DISTINCT FROM p_warehouse_id
       OR v_session.notes IS DISTINCT FROM v_notes THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'stock-count idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.to_jsonb(v_session) || pg_catalog.jsonb_build_object('replayed', true);
  END IF;

  SELECT s.id INTO v_existing_id
    FROM public.stock_count_sessions s
   WHERE s.organization_id = v_org AND s.warehouse_id = p_warehouse_id AND s.status = 'open'
   FOR UPDATE;
  IF FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '55006',
      MESSAGE = 'an open stock count already exists for this warehouse';
  END IF;

  INSERT INTO public.stock_count_sessions(
    organization_id, warehouse_id, status, idempotency_key, notes, started_by
  ) VALUES (v_org, p_warehouse_id, 'open', v_key, v_notes, v_actor)
  RETURNING * INTO v_session;

  PERFORM 1
    FROM public.inventory_balances ib
    JOIN public.products p ON p.id = ib.product_id
      AND p.organization_id = v_org AND p.status = 'active'
   WHERE ib.warehouse_id = p_warehouse_id
   ORDER BY ib.product_id FOR SHARE OF ib;

  INSERT INTO public.stock_count_lines(
    organization_id, session_id, product_id, product_code, product_name, unit,
    expected_quantity, expected_reserved_quantity, expected_last_movement_at
  )
  SELECT v_org, v_session.id, ib.product_id, coalesce(p.item_code, p.name),
    p.name, p.unit, ib.quantity_on_hand, ib.quantity_reserved, ib.last_movement_at
    FROM public.inventory_balances ib
    JOIN public.products p ON p.id = ib.product_id
      AND p.organization_id = v_org AND p.status = 'active'
   WHERE ib.warehouse_id = p_warehouse_id
   ORDER BY ib.product_id;

  GET DIAGNOSTICS v_line_count = ROW_COUNT;
  IF v_line_count = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'no verified inventory balances exist for this warehouse';
  END IF;

  UPDATE public.stock_count_sessions
     SET total_lines = v_line_count, counted_lines = 0
   WHERE id = v_session.id
  RETURNING * INTO v_session;

  RETURN pg_catalog.to_jsonb(v_session) || pg_catalog.jsonb_build_object('replayed', false);
END
$function$;
CREATE OR REPLACE FUNCTION public.set_stock_count_line(
  p_session_id uuid,
  p_product_id uuid,
  p_counted_quantity numeric
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_session public.stock_count_sessions%ROWTYPE;
  v_line public.stock_count_lines%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'an active organization session is required to record a stock count';
  END IF;

  IF p_session_id IS NULL OR p_product_id IS NULL OR p_counted_quantity IS NULL
     OR p_counted_quantity::text IN ('NaN', 'Infinity', '-Infinity')
     OR p_counted_quantity < 0 OR p_counted_quantity > 999999999999.999
     OR pg_catalog.round(p_counted_quantity, 3) <> p_counted_quantity THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'counted quantity must be non-negative with at most three decimals';
  END IF;

  SELECT s.* INTO v_session
    FROM public.stock_count_sessions s
   WHERE s.id = p_session_id AND s.organization_id = v_org
   FOR UPDATE;
  IF NOT FOUND OR v_session.status <> 'open' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'stock count is not open';
  END IF;

  IF NOT public.current_actor_has_capability('inventory.count.enter', v_session.warehouse_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'inventory.count.enter capability and assigned warehouse are required to record a stock count';
  END IF;

  SELECT l.* INTO v_line
    FROM public.stock_count_lines l
   WHERE l.session_id = v_session.id AND l.organization_id = v_org
     AND l.product_id = p_product_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product is not part of this stock-count snapshot';
  END IF;

  UPDATE public.stock_count_lines
     SET counted_quantity = p_counted_quantity,
         variance = p_counted_quantity - v_line.expected_quantity,
         counted_at = pg_catalog.now()
   WHERE id = v_line.id
  RETURNING * INTO v_line;

  UPDATE public.stock_count_sessions s
     SET counted_lines = (
       SELECT pg_catalog.count(*)::integer
         FROM public.stock_count_lines l
        WHERE l.session_id = s.id AND l.counted_quantity IS NOT NULL
     )
   WHERE s.id = v_session.id;

  RETURN pg_catalog.to_jsonb(v_line);
END
$function$;
REVOKE ALL ON FUNCTION public.start_stock_count(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_stock_count(uuid, text, text) TO authenticated;
REVOKE ALL ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) TO authenticated;
COMMENT ON FUNCTION public.start_stock_count(uuid, text, text) IS
  'Creates/replays a stock-count snapshot only after inventory.count.enter is permitted for the exact active warehouse, in addition to active tenant membership and row locking.';
COMMENT ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) IS
  'Updates a draft count line only after inventory.count.enter is permitted for the exact warehouse of its open tenant-owned session; the line trigger independently enforces the same capability and counted_by identity.';

-- SOURCE: 20261117113000_stock_count_line_authorization_precedes_payload.sql
CREATE OR REPLACE FUNCTION public.set_stock_count_line(
  p_session_id uuid,
  p_product_id uuid,
  p_counted_quantity numeric
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_session public.stock_count_sessions%ROWTYPE;
  v_line public.stock_count_lines%ROWTYPE;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  -- The command capability and a usable tenant/session identity are checked
  -- before product IDs or counted quantities are validated.
  IF auth.uid() IS NULL
     OR v_actor IS NULL
     OR v_org IS NULL
     OR p_session_id IS NULL
     OR NOT public.current_actor_has_capability('inventory.count.enter') THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'an active authorized stock-count session is required';
  END IF;

  SELECT s.*
    INTO v_session
    FROM public.stock_count_sessions s
   WHERE s.id = p_session_id
     AND s.organization_id = v_org
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'stock-count session is unavailable in this organization';
  END IF;

  -- Resolve and enforce the exact warehouse scope before checking any
  -- product/count payload, and before attempting to update a count line.
  IF NOT public.current_actor_has_capability('inventory.count.enter', v_session.warehouse_id) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'inventory.count.enter capability and assigned warehouse are required to record a stock count';
  END IF;

  IF v_session.status <> 'open' THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'stock count is not open';
  END IF;

  IF p_product_id IS NULL
     OR p_counted_quantity IS NULL
     OR p_counted_quantity::text IN ('NaN', 'Infinity', '-Infinity')
     OR p_counted_quantity < 0
     OR p_counted_quantity > 999999999999.999
     OR pg_catalog.round(p_counted_quantity, 3) <> p_counted_quantity THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'counted quantity must be non-negative with at most three decimals';
  END IF;

  SELECT l.*
    INTO v_line
    FROM public.stock_count_lines l
   WHERE l.session_id = v_session.id
     AND l.organization_id = v_org
     AND l.product_id = p_product_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'product is not part of this stock-count snapshot';
  END IF;

  UPDATE public.stock_count_lines
     SET counted_quantity = p_counted_quantity,
         variance = p_counted_quantity - v_line.expected_quantity,
         counted_at = pg_catalog.now()
   WHERE id = v_line.id
  RETURNING * INTO v_line;

  UPDATE public.stock_count_sessions s
     SET counted_lines = (
       SELECT pg_catalog.count(*)::integer
         FROM public.stock_count_lines l
        WHERE l.session_id = s.id
          AND l.counted_quantity IS NOT NULL
     )
   WHERE s.id = v_session.id;

  RETURN pg_catalog.to_jsonb(v_line);
END
$function$;
REVOKE ALL ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) TO authenticated;
COMMENT ON FUNCTION public.set_stock_count_line(uuid, uuid, numeric) IS
  'Updates a draft count line only after the caller has active tenant identity, base inventory.count.enter capability, and capability for the exact warehouse of the open tenant-owned session; authorization precedes count/product payload validation and no canonical inventory balance is moved.';

-- SOURCE: 20261117120000_admin_products_status_filter_v2.sql
CREATE OR REPLACE FUNCTION public.get_admin_products_page_v2(
  p_page integer DEFAULT 1,
  p_page_size integer DEFAULT 40,
  p_search text DEFAULT NULL,
  p_status text DEFAULT 'all',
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
     OR p_status IS NULL OR p_status NOT IN ('all','active','inactive')
     OR pg_catalog.length(coalesce(p_search,''))>100 THEN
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
      AND (p_status='all' OR p.status=p_status)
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
REVOKE ALL ON FUNCTION public.get_admin_products_page_v2(integer,integer,text,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_admin_products_page_v2(integer,integer,text,text,uuid) TO authenticated;
COMMENT ON FUNCTION public.get_admin_products_page_v2(integer,integer,text,text,uuid) IS
  'Tenant-derived PostgreSQL product administration pagination v2; applies literal all/active/inactive status and category filters before LIMIT and JSON aggregation, and omits base_price unless authorized.';

-- SOURCE: 20261117130000_admin_product_price_grid_category_projection.sql
CREATE OR REPLACE FUNCTION public.get_admin_product_price_grid_v2()
RETURNS TABLE (
  id uuid,
  name text,
  item_code text,
  unit text,
  is_active boolean,
  category_id uuid,
  category_name text,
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
      MESSAGE='Price grid category projection requires an active admin or manager in this organization';
  END IF;

  RETURN QUERY
  SELECT
    p.id,
    p.name,
    p.item_code,
    p.unit,
    (p.status = 'active'),
    c.id,
    c.name,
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
  LEFT JOIN public.categories c
    ON c.id = p.category_id
   AND c.organization_id = v_organization_id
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
END;
$function$;
REVOKE ALL ON FUNCTION public.get_admin_product_price_grid_v2() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_admin_product_price_grid_v2() TO authenticated;
COMMENT ON FUNCTION public.get_admin_product_price_grid_v2() IS
  'Active admin/manager only: tenant-scoped product category identity plus persisted price tiers and read-only active-warehouse stock aggregates. Category joins are constrained to the caller organization. No stock or price writes are performed by this read model.';

-- SOURCE: 20261117140000_decision_outcome_snapshot_required.sql
REVOKE ALL ON FUNCTION public.create_decision_outcome_proposal(text,text,text,uuid,text,text,text)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.create_decision_outcome_proposal_with_snapshot(text,text,text,uuid,text,text,jsonb,text)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_decision_outcome_proposal_with_snapshot(text,text,text,uuid,text,text,jsonb,text)
  TO authenticated;
COMMENT ON FUNCTION public.create_decision_outcome_proposal(text,text,text,uuid,text,text,text) IS
  'Private legacy insert helper. Authenticated callers must use create_decision_outcome_proposal_with_snapshot so each new decision carries its immutable ranked and evidence snapshot.';
COMMENT ON FUNCTION public.create_decision_outcome_proposal_with_snapshot(text,text,text,uuid,text,text,jsonb,text) IS
  'Sole authenticated decision proposal command. Validates and atomically persists the immutable P0-P3, impact, currency/unit, formula, owner and evidence snapshot with append-only CREATE event and idempotency.';

-- SOURCE: 20261117141000_customer_return_review_queue_cursor_pagination.sql
CREATE INDEX IF NOT EXISTS customer_return_requests_review_queue_cursor_idx
  ON public.customer_return_requests (organization_id, created_at, id)
  WHERE status IN ('submitted', 'under_review');
CREATE OR REPLACE FUNCTION public.list_customer_return_review_queue_page(
  p_limit integer DEFAULT 50,
  p_after_created_at timestamptz DEFAULT NULL,
  p_after_id uuid DEFAULT NULL,
  p_search text DEFAULT NULL,
  p_status text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.current_organization_id();
  v_search text := nullif(pg_catalog.btrim(coalesce(p_search, '')), '');
  v_status text := nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(p_status, ''))), '');
  v_items jsonb := '[]'::jsonb;
  v_total bigint := 0;
  v_has_more boolean := false;
  v_next_created_at timestamptz;
  v_next_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'administrator or manager permission required to review customer returns';
  END IF;

  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'return review page limit must be between 1 and 100';
  END IF;

  IF (p_after_created_at IS NULL) <> (p_after_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'both return review cursor values must be supplied together';
  END IF;

  IF v_search IS NOT NULL AND pg_catalog.char_length(v_search) > 120 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'return review search must be 120 characters or fewer';
  END IF;

  IF v_status IS NOT NULL AND v_status NOT IN ('submitted', 'under_review') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'unsupported return review queue status';
  END IF;

  WITH filtered AS MATERIALIZED (
    SELECT
      r.id,
      r.request_number,
      r.status,
      r.reason,
      r.notes,
      r.created_at,
      r.order_id,
      o.order_number,
      c.business_name AS customer_name,
      c.customer_code
    FROM public.customer_return_requests r
    JOIN public.orders o ON o.id = r.order_id AND o.organization_id = r.organization_id
    JOIN public.customers c ON c.id = r.customer_id AND c.organization_id = r.organization_id
    WHERE r.organization_id = v_org
      AND r.status IN ('submitted', 'under_review')
      AND (v_status IS NULL OR r.status = v_status)
      AND (
        v_search IS NULL
        OR pg_catalog.strpos(pg_catalog.lower(r.request_number), pg_catalog.lower(v_search)) > 0
        OR pg_catalog.strpos(pg_catalog.lower(o.order_number), pg_catalog.lower(v_search)) > 0
        OR pg_catalog.strpos(pg_catalog.lower(coalesce(c.business_name, '')), pg_catalog.lower(v_search)) > 0
        OR pg_catalog.strpos(pg_catalog.lower(coalesce(c.customer_code, '')), pg_catalog.lower(v_search)) > 0
        OR pg_catalog.strpos(pg_catalog.lower(coalesce(r.notes, '')), pg_catalog.lower(v_search)) > 0
        OR EXISTS (
          SELECT 1
          FROM public.customer_return_request_items ri
          WHERE ri.return_request_id = r.id
            AND ri.organization_id = v_org
            AND (
              pg_catalog.strpos(pg_catalog.lower(coalesce(ri.item_code_snapshot, '')), pg_catalog.lower(v_search)) > 0
              OR pg_catalog.strpos(pg_catalog.lower(coalesce(ri.product_name_snapshot, '')), pg_catalog.lower(v_search)) > 0
            )
        )
      )
  ),
  page AS MATERIALIZED (
    SELECT *
    FROM filtered
    WHERE p_after_created_at IS NULL
       OR (created_at, id) > (p_after_created_at, p_after_id)
    ORDER BY created_at, id
    LIMIT p_limit + 1
  ),
  visible AS MATERIALIZED (
    SELECT *
    FROM page
    ORDER BY created_at, id
    LIMIT p_limit
  )
  SELECT
    coalesce((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id', visible.id,
          'request_number', visible.request_number,
          'status', visible.status,
          'reason', visible.reason,
          'notes', visible.notes,
          'created_at', visible.created_at,
          'order_id', visible.order_id,
          'order_number', visible.order_number,
          'customer_name', visible.customer_name,
          'customer_code', visible.customer_code,
          'items', coalesce((
            SELECT pg_catalog.jsonb_agg(
              pg_catalog.jsonb_build_object(
                'item_code', ri.item_code_snapshot,
                'product_name', ri.product_name_snapshot,
                'unit', ri.unit_snapshot,
                'requested_quantity', ri.requested_quantity
              )
              ORDER BY ri.id
            )
            FROM public.customer_return_request_items ri
            WHERE ri.return_request_id = visible.id
              AND ri.organization_id = v_org
          ), '[]'::jsonb)
        )
        ORDER BY visible.created_at, visible.id
      )
      FROM visible
    ), '[]'::jsonb),
    (SELECT pg_catalog.count(*) FROM filtered),
    (SELECT pg_catalog.count(*) > p_limit FROM page),
    (SELECT created_at FROM visible ORDER BY created_at DESC, id DESC LIMIT 1),
    (SELECT id FROM visible ORDER BY created_at DESC, id DESC LIMIT 1)
  INTO v_items, v_total, v_has_more, v_next_created_at, v_next_id;

  IF v_has_more AND (v_next_created_at IS NULL OR v_next_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'return review page cursor could not be established';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'items', v_items,
    'total_count', v_total,
    'page_size', p_limit,
    'has_more', v_has_more,
    'next_cursor', CASE
      WHEN v_has_more THEN pg_catalog.jsonb_build_object('created_at', v_next_created_at, 'id', v_next_id)
      ELSE NULL
    END
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_customer_return_review_queue_page(integer, timestamptz, uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_customer_return_review_queue_page(integer, timestamptz, uuid, text, text) TO authenticated;

-- SOURCE: 20261117150000_inventory_replenishment_open_po_unit_normalization.sql
CREATE OR REPLACE FUNCTION public.get_inventory_intelligence_aggregate(
  p_period_from date,
  p_period_to date,
  p_as_of timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_role text;
  v_now timestamptz;
  v_period jsonb;
  v_product_count integer;
  v_product public.products%ROWTYPE;
  v_balance_count integer;
  v_available numeric(18,3);
  v_reorder numeric(18,3);
  v_balance_updated_at timestamptz;
  v_last_movement timestamptz;
  v_sold numeric(18,3);
  v_sold_rows integer;
  v_sales_history_valid boolean:=true;
  v_incoming_unit_mismatch_rows integer;
  v_incoming_quantity numeric;
  v_incoming_updated_at timestamptz;
  v_incoming_evidence_id text;
  v_incoming_metric jsonb;
  v_lead_rows integer;
  v_lead_days numeric(12,3);
  v_lead_ids text[];
  v_lead_evidence jsonb;
  v_balance_evidence_id text;
  v_movement_evidence_id text;
  v_sales_evidence_id text;
  v_available_metric jsonb;
  v_reorder_metric jsonb;
  v_sold_metric jsonb;
  v_lead_metric jsonb;
  v_dead_stock_products jsonb:='[]'::jsonb;
  v_replenishment_products jsonb:='[]'::jsonb;
  v_evidence jsonb:='[]'::jsonb;
  v_warnings jsonb:='[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance manager permission required for inventory intelligence';
  END IF;

  SELECT p.organization_id,r.role
    INTO v_org,v_role
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active
     AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;
  IF v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active inventory organization required';
  END IF;

  v_now:=pg_catalog.now();
  IF p_period_from IS NULL OR p_period_to IS NULL OR p_as_of IS NULL
     OR p_period_from>p_period_to
     OR p_period_to<>(p_as_of AT TIME ZONE 'UTC')::date
     OR p_period_from<p_period_to-179
     OR p_as_of<v_now-interval '1 minute'
     OR p_as_of>v_now+interval '1 minute' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='inventory evidence period must be a current, bounded historical window';
  END IF;
  v_period:=pg_catalog.jsonb_build_object('from',p_period_from::text,'to',p_period_to::text);

  SELECT pg_catalog.count(*)::integer INTO v_product_count
    FROM public.products p
   WHERE p.organization_id=v_org AND p.status='active';

  IF v_product_count=0 THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','UNAVAILABLE','asOf',p_as_of,'period',v_period,
      'authorization',pg_catalog.jsonb_build_object('tenantScope','SERVER_RESOLVED_AUTHENTICATED_TENANT','effectiveRole',v_role),
      'totalProducts',0,'returnedProducts',0,'deadStockProducts','[]'::jsonb,
      'replenishmentProducts','[]'::jsonb,'evidenceRecords','[]'::jsonb,
      'sideEffects','NONE','warnings',pg_catalog.jsonb_build_array('NO_ACTIVE_PRODUCT_POPULATION')
    );
  END IF;

  -- Do not return a partial product population that could be mistaken for a complete stock report.
  IF v_product_count>2000 THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','PARTIAL','asOf',p_as_of,'period',v_period,
      'authorization',pg_catalog.jsonb_build_object('tenantScope','SERVER_RESOLVED_AUTHENTICATED_TENANT','effectiveRole',v_role),
      'totalProducts',v_product_count,'returnedProducts',0,'deadStockProducts','[]'::jsonb,
      'replenishmentProducts','[]'::jsonb,'evidenceRecords','[]'::jsonb,
      'sideEffects','NONE','warnings',pg_catalog.jsonb_build_array('PRODUCT_POPULATION_EXCEEDS_COMPLETE_REPORT_BOUND')
    );
  END IF;

  -- Validate the complete same-tenant shipment ledger before exposing sales velocity.
  -- Stock is issued on shipment, not order creation; every shipped/delivered/invoiced
  -- order line must reconcile exactly to its append-only sale movements.
  WITH expected AS (
    SELECT o.id AS order_id,oi.product_id,
           pg_catalog.sum(oi.quantity)::numeric(18,3) AS quantity
      FROM public.orders o
      JOIN public.order_items oi ON oi.order_id=o.id
     WHERE o.organization_id=v_org
       AND o.status IN ('shipped','delivered','invoiced')
       AND o.created_at<=p_as_of
       AND o.updated_at<=p_as_of
     GROUP BY o.id,oi.product_id
  ),
  actual AS (
    SELECT o.id AS order_id,im.product_id,
           pg_catalog.sum(-im.quantity)::numeric(18,3) AS quantity,
           pg_catalog.bool_and(im.quantity<0) AS all_negative
      FROM public.inventory_movements im
      JOIN public.orders o
        ON o.id=im.reference_id AND o.organization_id=v_org
      JOIN public.warehouses w
        ON w.id=im.warehouse_id AND w.organization_id=v_org
     WHERE im.reference_type='order'
       AND im.movement_type='sale'
       AND im.created_at<=p_as_of
       AND o.created_at<=p_as_of
       AND o.updated_at<=p_as_of
     GROUP BY o.id,im.product_id
  )
  SELECT NOT EXISTS (
    SELECT 1
      FROM expected e
      FULL OUTER JOIN actual a
        ON a.order_id=e.order_id AND a.product_id=e.product_id
     WHERE e.order_id IS NULL
        OR a.order_id IS NULL
        OR e.product_id IS NULL
        OR e.quantity IS DISTINCT FROM a.quantity
        OR a.all_negative IS DISTINCT FROM true
  )
    INTO v_sales_history_valid;
  FOR v_product IN
    SELECT p.* FROM public.products p
     WHERE p.organization_id=v_org AND p.status='active'
     ORDER BY p.item_code,p.id
  LOOP
    SELECT pg_catalog.count(*)::integer,
           pg_catalog.sum(ib.quantity_available)::numeric(18,3),
           pg_catalog.sum(ib.reorder_point)::numeric(18,3),
           pg_catalog.max(ib.updated_at)
      INTO v_balance_count,v_available,v_reorder,v_balance_updated_at
      FROM public.inventory_balances ib
      JOIN public.warehouses w
        ON w.id=ib.warehouse_id AND w.organization_id=v_org
     WHERE ib.product_id=v_product.id
       AND ib.updated_at<=p_as_of;

    SELECT pg_catalog.max(m.created_at)
      INTO v_last_movement
      FROM public.inventory_movements m
      JOIN public.warehouses w
        ON w.id=m.warehouse_id AND w.organization_id=v_org
     WHERE m.product_id=v_product.id AND m.created_at<=p_as_of;

    SELECT pg_catalog.count(*)::integer,
           coalesce(pg_catalog.sum(-im.quantity),0)::numeric(18,3)
      INTO v_sold_rows,v_sold
      FROM public.inventory_movements im
      JOIN public.orders o
        ON o.id=im.reference_id AND o.organization_id=v_org
      JOIN public.warehouses w
        ON w.id=im.warehouse_id AND w.organization_id=v_org
     WHERE im.product_id=v_product.id
       AND im.reference_type='order'
       AND im.movement_type='sale'
       AND im.quantity<0
       AND o.status IN ('shipped','delivered','invoiced')
       AND im.created_at>=(p_period_from::timestamp AT TIME ZONE 'UTC')
       AND im.created_at<((p_period_to+1)::timestamp AT TIME ZONE 'UTC')
       AND im.created_at<=p_as_of
       AND o.created_at<=p_as_of
       AND o.updated_at<=p_as_of;

    -- Normalize remaining submitted and partially received PO quantities to the current product base unit.
    -- Draft, cancelled and fully received orders are excluded; unmapped alternate units fail closed.
    SELECT
      (pg_catalog.count(*) FILTER (
        WHERE pg_catalog.lower(poi.unit_snapshot)<>pg_catalog.lower(v_product.unit)
          AND conversion.base_units_per_unit IS NULL
      ))::integer,
      coalesce(pg_catalog.sum(
        (poi.quantity_ordered-poi.quantity_received) *
        CASE
          WHEN pg_catalog.lower(poi.unit_snapshot)=pg_catalog.lower(v_product.unit) THEN 1
          ELSE conversion.base_units_per_unit
        END
      ) FILTER (
        WHERE pg_catalog.lower(poi.unit_snapshot)=pg_catalog.lower(v_product.unit)
           OR conversion.base_units_per_unit IS NOT NULL
      ),0),
      pg_catalog.max(po.updated_at)
      INTO v_incoming_unit_mismatch_rows,v_incoming_quantity,v_incoming_updated_at
      FROM public.purchase_order_items poi
      JOIN public.purchase_orders po ON po.id=poi.purchase_order_id AND po.organization_id=poi.organization_id
      LEFT JOIN public.product_unit_conversions conversion
        ON conversion.organization_id=poi.organization_id
       AND conversion.product_id=poi.product_id
       AND pg_catalog.lower(conversion.unit_name)=pg_catalog.lower(poi.unit_snapshot)
     WHERE poi.organization_id=v_org AND poi.product_id=v_product.id
       AND po.status IN ('submitted','partially_received') AND po.submitted_at IS NOT NULL
       AND po.submitted_at<=p_as_of AND po.updated_at<=p_as_of AND poi.created_at<=p_as_of
       AND poi.quantity_ordered>poi.quantity_received;

    -- Do not silently round or overflow a normalized commitment.
    IF v_incoming_quantity>999999999999999.999 THEN
      v_incoming_unit_mismatch_rows:=v_incoming_unit_mismatch_rows+1;
    END IF;

    SELECT pg_catalog.count(*)::integer
      INTO v_lead_rows
      FROM public.purchase_receipt_items pri
      JOIN public.purchase_receipts pr
        ON pr.id=pri.receipt_id AND pr.organization_id=pri.organization_id
      JOIN public.purchase_orders po
        ON po.id=pr.purchase_order_id AND po.organization_id=pr.organization_id
     WHERE pri.product_id=v_product.id
       AND pri.organization_id=v_org
       AND pr.received_at<=p_as_of
       AND pr.received_at>=p_as_of-interval '365 days'
       AND po.status IN ('partially_received','received')
       AND po.submitted_at IS NOT NULL
       AND pr.received_at>=po.submitted_at
       AND pri.quantity_received>0;

    v_balance_evidence_id:='inventory-balance:'||v_product.id::text;
    v_movement_evidence_id:='movement-window:'||v_product.id::text;
    v_sales_evidence_id:='sales-window:'||v_product.id::text;
    v_incoming_evidence_id:='purchase-order-commitments:'||v_product.id::text;

    v_evidence:=v_evidence||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'id',v_movement_evidence_id,
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','inventory.movement_history','recordId',v_product.id::text,'version','v1'),
        'sourceTimestamp',p_as_of,'asOf',p_as_of,'period',v_period,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      ),
      pg_catalog.jsonb_build_object(
        'id',v_sales_evidence_id,
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','inventory.sale_movements','recordId',v_product.id::text,'version','v2'),
        'sourceTimestamp',p_as_of,'asOf',p_as_of,'period',v_period,
        'status',CASE WHEN v_sales_history_valid THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
        'completeness',CASE WHEN v_sales_history_valid THEN 'COMPLETE' ELSE 'PARTIAL' END,
        'quality',CASE WHEN v_sales_history_valid THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
        'warnings',CASE WHEN v_sales_history_valid THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('SALES_MOVEMENT_HISTORY_NOT_RECONCILED') END
      ),
      pg_catalog.jsonb_build_object(
        'id',v_incoming_evidence_id,
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','purchase_orders.remaining_quantity','recordId',v_product.id::text,'version','v2'),
        'sourceTimestamp',coalesce(v_incoming_updated_at,p_as_of),'asOf',p_as_of,'period',NULL,
        'status',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
        'completeness',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'COMPLETE' ELSE 'PARTIAL' END,
        'quality',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
        'warnings',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('OPEN_PURCHASE_ORDER_UNIT_CONVERSION_UNRESOLVED') END
      )
    );

    IF v_balance_count>0 THEN
      v_evidence:=v_evidence||pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id',v_balance_evidence_id,
          'source',pg_catalog.jsonb_build_object('kind','RPC','name','inventory.current_balances','recordId',v_product.id::text,'version','v1'),
          'sourceTimestamp',coalesce(v_balance_updated_at,p_as_of),'asOf',p_as_of,'period',NULL,
          'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
        )
      );
    END IF;

    v_available_metric:=pg_catalog.jsonb_build_object(
      'id','metric:inventory.available:'||v_product.id::text,
      'key','inventory.available_to_promise',
      'value',CASE WHEN v_balance_count>0 THEN coalesce(v_available,0) ELSE NULL END,
      'unit','QUANTITY','unitOfMeasure',v_product.unit,
      'status',CASE WHEN v_balance_count>0 THEN 'VERIFIED' ELSE 'UNAVAILABLE' END,
      'completeness',CASE WHEN v_balance_count>0 THEN 'COMPLETE' ELSE 'UNKNOWN' END,
      'quality',CASE WHEN v_balance_count>0 THEN 'ACCEPTABLE' ELSE 'UNKNOWN' END,
      'period',NULL,'asOf',p_as_of,
      'lineage',pg_catalog.jsonb_build_object(
        'evidenceIds',CASE WHEN v_balance_count>0 THEN pg_catalog.jsonb_build_array(v_balance_evidence_id) ELSE '[]'::jsonb END,
        'calculatedAt',p_as_of,'formulaId','inventory.available-to-promise','formulaVersion','1',
        'transformations',pg_catalog.jsonb_build_array('sum of current quantity_available across same-organization warehouses')
      ),
      'warnings',CASE WHEN v_balance_count>0 THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('NO_INVENTORY_BALANCE') END
    );
    v_reorder_metric:=pg_catalog.jsonb_build_object(
      'id','metric:inventory.reorder-point:'||v_product.id::text,
      'key','inventory.reorder_point',
      'value',CASE WHEN v_balance_count>0 THEN coalesce(v_reorder,0) ELSE NULL END,
      'unit','QUANTITY','unitOfMeasure',v_product.unit,
      'status',CASE WHEN v_balance_count>0 THEN 'VERIFIED' ELSE 'UNAVAILABLE' END,
      'completeness',CASE WHEN v_balance_count>0 THEN 'COMPLETE' ELSE 'UNKNOWN' END,
      'quality',CASE WHEN v_balance_count>0 THEN 'ACCEPTABLE' ELSE 'UNKNOWN' END,
      'period',NULL,'asOf',p_as_of,
      'lineage',pg_catalog.jsonb_build_object(
        'evidenceIds',CASE WHEN v_balance_count>0 THEN pg_catalog.jsonb_build_array(v_balance_evidence_id) ELSE '[]'::jsonb END,
        'calculatedAt',p_as_of,'formulaId','inventory.reorder-point','formulaVersion','1',
        'transformations',pg_catalog.jsonb_build_array('sum of persisted warehouse reorder points; no missing warehouse row is substituted with zero')
      ),
      'warnings',CASE WHEN v_balance_count>0 THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('NO_INVENTORY_BALANCE') END
    );
    v_sold_metric:=pg_catalog.jsonb_build_object(
      'id','metric:inventory.sold-quantity:'||v_product.id::text,
      'key','inventory.sold_quantity_window',
      'value',CASE WHEN v_sales_history_valid THEN v_sold ELSE NULL END,
      'unit','QUANTITY','unitOfMeasure',v_product.unit,
      'status',CASE WHEN v_sales_history_valid THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
      'completeness',CASE WHEN v_sales_history_valid THEN 'COMPLETE' ELSE 'PARTIAL' END,
      'quality',CASE WHEN v_sales_history_valid THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
      'period',v_period,'asOf',p_as_of,
      'lineage',pg_catalog.jsonb_build_object(
        'evidenceIds',pg_catalog.jsonb_build_array(v_sales_evidence_id),
        'calculatedAt',p_as_of,'formulaId','inventory.sale-movement-quantity','formulaVersion','2',
        'transformations',pg_catalog.jsonb_build_array('sum of same-tenant negative sale inventory movements by movement timestamp; shipment is the stock-issue point')
      ),
      'warnings',CASE WHEN v_sales_history_valid THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('SALES_MOVEMENT_HISTORY_NOT_RECONCILED') END
    );

    v_incoming_metric:=pg_catalog.jsonb_build_object(
      'id','metric:inventory.incoming-purchase-quantity:'||v_product.id::text,
      'key','inventory.incoming_purchase_order_quantity',
      'value',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN coalesce(v_incoming_quantity,0) ELSE NULL END,
      'unit','QUANTITY','unitOfMeasure',v_product.unit,
      'status',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
      'completeness',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'COMPLETE' ELSE 'PARTIAL' END,
      'quality',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
      'period',NULL,'asOf',p_as_of,
      'lineage',pg_catalog.jsonb_build_object('evidenceIds',pg_catalog.jsonb_build_array(v_incoming_evidence_id),
        'calculatedAt',p_as_of,'formulaId','inventory.open-purchase-order-commitments','formulaVersion','2',
        'transformations',pg_catalog.jsonb_build_array('sum remaining quantities for same-organization submitted/partially received orders; exclude draft, cancelled and fully received; subtract partial receipts in the saved purchase unit, then convert the remainder to product base units using tenant-scoped saved factors; unknown mappings withhold the metric')),
      'warnings',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('OPEN_PURCHASE_ORDER_UNIT_CONVERSION_UNRESOLVED') END
    );

    v_lead_ids:=ARRAY[]::text[];
    v_lead_evidence:='[]'::jsonb;
    v_lead_days:=NULL;
    IF v_lead_rows>0 AND v_lead_rows<=500 THEN
      SELECT
        (pg_catalog.sum(pg_catalog.date_part('epoch',pr.received_at-po.submitted_at)/86400*pri.quantity_received)
          /NULLIF(pg_catalog.sum(pri.quantity_received),0))::numeric(12,3),
        pg_catalog.array_agg('purchase-receipt-item:'||pri.id::text ORDER BY pr.received_at,pri.id),
        coalesce(pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'id','purchase-receipt-item:'||pri.id::text,
            'source',pg_catalog.jsonb_build_object('kind','TABLE','name','purchase_receipt_items','recordId',pri.id::text),
            'sourceTimestamp',pr.received_at,'asOf',p_as_of,'period',NULL,
            'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
          ) ORDER BY pr.received_at,pri.id
        ),'[]'::jsonb)
        INTO v_lead_days,v_lead_ids,v_lead_evidence
        FROM public.purchase_receipt_items pri
        JOIN public.purchase_receipts pr
          ON pr.id=pri.receipt_id AND pr.organization_id=pri.organization_id
        JOIN public.purchase_orders po
          ON po.id=pr.purchase_order_id AND po.organization_id=pr.organization_id
       WHERE pri.product_id=v_product.id
         AND pri.organization_id=v_org
         AND pr.received_at<=p_as_of
         AND pr.received_at>=p_as_of-interval '365 days'
         AND po.status IN ('partially_received','received')
         AND po.submitted_at IS NOT NULL
         AND pr.received_at>=po.submitted_at
         AND pri.quantity_received>0;
      v_evidence:=v_evidence||v_lead_evidence;
    END IF;
    v_lead_metric:=pg_catalog.jsonb_build_object(
      'id','metric:inventory.observed-lead-time:'||v_product.id::text,
      'key','inventory.observed_supplier_lead_time_days',
      'value',CASE WHEN v_lead_rows>0 AND v_lead_rows<=500 THEN v_lead_days ELSE NULL END,
      'unit','DAYS',
      'status',CASE WHEN v_lead_rows>0 AND v_lead_rows<=500 THEN 'VERIFIED' WHEN v_lead_rows>500 THEN 'NEEDS_REVIEW' ELSE 'UNAVAILABLE' END,
      'completeness',CASE WHEN v_lead_rows>0 AND v_lead_rows<=500 THEN 'COMPLETE' WHEN v_lead_rows>500 THEN 'PARTIAL' ELSE 'UNKNOWN' END,
      'quality',CASE WHEN v_lead_rows>0 AND v_lead_rows<=500 THEN 'ACCEPTABLE' WHEN v_lead_rows>500 THEN 'WARNINGS' ELSE 'UNKNOWN' END,
      'period',NULL,'asOf',p_as_of,
      'lineage',pg_catalog.jsonb_build_object(
        'evidenceIds',to_jsonb(CASE WHEN v_lead_rows>0 AND v_lead_rows<=500 THEN v_lead_ids ELSE ARRAY[]::text[] END),
        'calculatedAt',p_as_of,'formulaId','inventory.observed-receipt-lead-time','formulaVersion','1',
        'transformations',pg_catalog.jsonb_build_array('quantity-weighted average days from purchase order submission to actual same-organization receipt; trailing 365 days')
      ),
      'warnings',CASE WHEN v_lead_rows>500 THEN pg_catalog.jsonb_build_array('RECEIPT_EVIDENCE_EXCEEDS_COMPLETE_LINEAGE_BOUND') WHEN v_lead_rows=0 THEN pg_catalog.jsonb_build_array('NO_OBSERVED_SUPPLIER_RECEIPT_HISTORY') ELSE '[]'::jsonb END
    );

    v_dead_stock_products:=v_dead_stock_products||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'productRef',coalesce(nullif(pg_catalog.btrim(v_product.item_code),''),v_product.id::text),
        'lastMovementAt',v_last_movement,
        'movementCoverage',pg_catalog.jsonb_build_object(
          'status','VERIFIED','period',v_period,'completeness','COMPLETE','quality','ACCEPTABLE',
          'evidenceIds',pg_catalog.jsonb_build_array(v_movement_evidence_id)
        ),
        'availableQuantity',v_available_metric,
        'quantityUnit',v_product.unit,
        'unitCost',NULL,
        'soldQuantityWindow',v_sold_metric,
        'averageInventoryWindow',NULL
      )
    );
    v_replenishment_products:=v_replenishment_products||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'productRef',coalesce(nullif(pg_catalog.btrim(v_product.item_code),''),v_product.id::text),
        'availableToPromise',v_available_metric,
        'reorderPoint',v_reorder_metric,
        'soldQuantityWindow',v_sold_metric,
        'supplierLeadTimeDays',v_lead_metric,
        'incomingPurchaseQuantity',v_incoming_metric,
        'quantityUnit',v_product.unit
      )
    );
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'status','OK','asOf',p_as_of,'period',v_period,
    'authorization',pg_catalog.jsonb_build_object(
      'tenantScope','SERVER_RESOLVED_AUTHENTICATED_TENANT','effectiveRole',v_role
    ),
    'totalProducts',v_product_count,'returnedProducts',v_product_count,
    'deadStockProducts',v_dead_stock_products,
    'replenishmentProducts',v_replenishment_products,
    'evidenceRecords',v_evidence,
    'sideEffects','NONE',
    'warnings',v_warnings
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_inventory_intelligence_aggregate(date,date,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_inventory_intelligence_aggregate(date,date,timestamptz) TO authenticated;
COMMENT ON FUNCTION public.get_inventory_intelligence_aggregate(date,date,timestamptz) IS
  'Tenant-scoped inventory intelligence with shipment-time sales velocity. Every same-tenant shipped/delivered/invoiced order line must reconcile exactly to negative sale movements before any product sales quantity is exposed. Sales windows use stock-issue movement timestamps, not order creation timestamps. Open submitted/partially received purchase-order remainder is converted from its saved unit snapshot to the product base unit using the tenant/product conversion registry; drafts, cancelled and fully received orders are excluded, and unknown units fail closed. Current ATP/reorder requires persisted balances; observed lead time uses actual submitted-to-received purchase records. Cost exposure and average historical inventory remain unavailable until their source contracts exist.';

-- SOURCE: 20261117153000_decision_policy_learning_candidates.sql
CREATE TABLE IF NOT EXISTS public.decision_policy_learning_candidates (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  rule_id text NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(rule_id)) BETWEEN 1 AND 150),
  base_profile_version text NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(base_profile_version)) BETWEEN 1 AND 80),
  candidate_version integer NOT NULL CHECK (candidate_version >= 2),
  state text NOT NULL DEFAULT 'DRAFT' CHECK (state IN ('DRAFT','IN_REVIEW','APPROVED','REJECTED')),
  version integer NOT NULL DEFAULT 1 CHECK (version > 0),
  source_fingerprint text NOT NULL CHECK (source_fingerprint ~ '^[0-9a-f]{32}$'),
  candidate_snapshot jsonb NOT NULL CHECK (pg_catalog.jsonb_typeof(candidate_snapshot) = 'object'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_by_role text NOT NULL CHECK (created_by_role IN ('admin','manager')),
  submitted_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  submitted_at timestamptz,
  reviewed_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  reviewed_at timestamptz,
  review_reason text,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  UNIQUE (organization_id,rule_id,base_profile_version,candidate_version),
  UNIQUE (organization_id,rule_id,base_profile_version,source_fingerprint),
  CHECK ((state IN ('DRAFT') AND submitted_at IS NULL AND reviewed_at IS NULL)
      OR (state IN ('IN_REVIEW') AND submitted_at IS NOT NULL AND reviewed_at IS NULL)
      OR (state IN ('APPROVED','REJECTED') AND submitted_at IS NOT NULL AND reviewed_at IS NOT NULL
          AND reviewed_by_profile_id IS NOT NULL AND review_reason IS NOT NULL))
);
GRANT ALL ON TABLE public."decision_policy_learning_candidates" TO service_role;
CREATE TABLE IF NOT EXISTS public.decision_policy_learning_events (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  candidate_id uuid NOT NULL REFERENCES public.decision_policy_learning_candidates(id) ON DELETE RESTRICT,
  event_id text NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(event_id)) BETWEEN 1 AND 100),
  event_type text NOT NULL CHECK (event_type IN ('CREATE','SUBMIT_FOR_REVIEW','APPROVE','REJECT')),
  version_after integer NOT NULL CHECK (version_after > 0),
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  actor_role text NOT NULL CHECK (actor_role IN ('admin','manager')),
  idempotency_key text NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(idempotency_key)) BETWEEN 1 AND 100),
  command_payload jsonb NOT NULL CHECK (pg_catalog.jsonb_typeof(command_payload) = 'object'),
  result_snapshot jsonb NOT NULL CHECK (pg_catalog.jsonb_typeof(result_snapshot) = 'object'),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,event_id),
  UNIQUE (candidate_id,version_after)
);
GRANT ALL ON TABLE public."decision_policy_learning_events" TO service_role;
CREATE INDEX IF NOT EXISTS decision_policy_learning_candidates_org_updated_idx
  ON public.decision_policy_learning_candidates(organization_id,updated_at DESC,id DESC);
CREATE INDEX IF NOT EXISTS decision_policy_learning_events_history_idx
  ON public.decision_policy_learning_events(organization_id,candidate_id,version_after);
ALTER TABLE public.decision_policy_learning_candidates ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.decision_policy_learning_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.decision_policy_learning_candidates,public.decision_policy_learning_events
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public._guard_decision_policy_learning_candidate()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision learning candidates are immutable; lifecycle changes require the command RPC';
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.rule_id IS DISTINCT FROM OLD.rule_id
     OR NEW.base_profile_version IS DISTINCT FROM OLD.base_profile_version
     OR NEW.candidate_version IS DISTINCT FROM OLD.candidate_version
     OR NEW.source_fingerprint IS DISTINCT FROM OLD.source_fingerprint
     OR NEW.candidate_snapshot IS DISTINCT FROM OLD.candidate_snapshot
     OR NEW.created_by_profile_id IS DISTINCT FROM OLD.created_by_profile_id
     OR NEW.created_by_role IS DISTINCT FROM OLD.created_by_role
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision learning candidate source snapshot and identity are immutable';
  END IF;

  IF NEW.version <> OLD.version + 1
     OR NOT (
       (OLD.state='DRAFT' AND NEW.state='IN_REVIEW')
       OR (OLD.state='IN_REVIEW' AND NEW.state IN ('APPROVED','REJECTED'))
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='invalid decision learning candidate lifecycle mutation';
  END IF;

  IF OLD.state='DRAFT' AND NEW.state='IN_REVIEW' THEN
    IF NEW.submitted_by_profile_id IS NULL OR NEW.submitted_at IS NULL
       OR NEW.reviewed_by_profile_id IS DISTINCT FROM OLD.reviewed_by_profile_id
       OR NEW.reviewed_at IS DISTINCT FROM OLD.reviewed_at
       OR NEW.review_reason IS DISTINCT FROM OLD.review_reason THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='invalid decision learning candidate submission metadata';
    END IF;
  ELSIF OLD.state='IN_REVIEW' AND NEW.state IN ('APPROVED','REJECTED') THEN
    IF NEW.submitted_by_profile_id IS DISTINCT FROM OLD.submitted_by_profile_id
       OR NEW.submitted_at IS DISTINCT FROM OLD.submitted_at
       OR NEW.reviewed_by_profile_id IS NULL
       OR NEW.reviewed_at IS NULL
       OR NEW.review_reason IS NULL
       OR pg_catalog.char_length(pg_catalog.btrim(NEW.review_reason)) NOT BETWEEN 3 AND 2000 THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='invalid decision learning candidate review metadata';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;
CREATE OR REPLACE FUNCTION public._deny_decision_policy_learning_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision learning events are append-only';
END;
$function$;
DROP TRIGGER IF EXISTS decision_policy_learning_candidates_guard ON public.decision_policy_learning_candidates;
CREATE TRIGGER decision_policy_learning_candidates_guard
  BEFORE UPDATE OR DELETE ON public.decision_policy_learning_candidates
  FOR EACH ROW EXECUTE FUNCTION public._guard_decision_policy_learning_candidate();
DROP TRIGGER IF EXISTS decision_policy_learning_events_append_only ON public.decision_policy_learning_events;
CREATE TRIGGER decision_policy_learning_events_append_only
  BEFORE UPDATE OR DELETE ON public.decision_policy_learning_events
  FOR EACH ROW EXECUTE FUNCTION public._deny_decision_policy_learning_event_mutation();
REVOKE ALL ON FUNCTION public._guard_decision_policy_learning_candidate() FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public._deny_decision_policy_learning_event_mutation() FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public._decision_policy_learning_candidate_snapshot(
  p_organization_id uuid,
  p_candidate_id uuid
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'id',c.id::text,
    'ruleId',c.rule_id,
    'baseProfileVersion',c.base_profile_version,
    'candidateVersion',c.candidate_version,
    'state',c.state,
    'version',c.version,
    'createdByProfileId',c.created_by_profile_id::text,
    'createdByRole',c.created_by_role,
    'submittedByProfileId',c.submitted_by_profile_id::text,
    'submittedAt',c.submitted_at,
    'reviewedByProfileId',c.reviewed_by_profile_id::text,
    'reviewedAt',c.reviewed_at,
    'reviewReason',c.review_reason,
    'createdAt',c.created_at,
    'updatedAt',c.updated_at,
    'candidateSnapshot',c.candidate_snapshot,
    'eventCount',(SELECT pg_catalog.count(*)::integer
                    FROM public.decision_policy_learning_events e
                   WHERE e.organization_id=c.organization_id AND e.candidate_id=c.id),
    'history',coalesce((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',e.event_id,
          'type',e.event_type,
          'version',e.version_after,
          'at',e.created_at,
          'actorProfileId',e.actor_profile_id::text,
          'actorRole',e.actor_role,
          'reason',e.command_payload->>'reason'
        ) ORDER BY e.version_after
      )
      FROM public.decision_policy_learning_events e
      WHERE e.organization_id=c.organization_id AND e.candidate_id=c.id
    ),'[]'::jsonb)
  )
  FROM public.decision_policy_learning_candidates c
  WHERE c.organization_id=p_organization_id AND c.id=p_candidate_id;
$function$;
REVOKE ALL ON FUNCTION public._decision_policy_learning_candidate_snapshot(uuid,uuid)
  FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.create_decision_policy_learning_candidate(
  p_decision_ids uuid[],
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_role text;
  v_decision_id uuid;
  v_rule_id text;
  v_base_version text;
  v_outcome_rule_id text;
  v_outcome_rule_version text;
  v_outcome_state text;
  v_outcome_created_at timestamptz;
  v_memory jsonb;
  v_source_memory_snapshots jsonb := '[]'::jsonb;
  v_expected jsonb;
  v_actual jsonb;
  v_expected_lineage jsonb;
  v_actual_lineage jsonb;
  v_expected_evidence jsonb;
  v_actual_evidence jsonb;
  v_period jsonb;
  v_metric_key text;
  v_metric_unit text;
  v_currency text;
  v_unit_of_measure text;
  v_formula_id text;
  v_formula_version text;
  v_expected_value numeric;
  v_actual_value numeric;
  v_expected_as_of timestamptz;
  v_actual_as_of timestamptz;
  v_difference numeric;
  v_difference_percent numeric;
  v_expected_values numeric[] := ARRAY[]::numeric[];
  v_actual_values numeric[] := ARRAY[]::numeric[];
  v_observations jsonb := '[]'::jsonb;
  v_differences numeric[] := ARRAY[]::numeric[];
  v_percentages numeric[] := ARRAY[]::numeric[];
  v_sorted_differences numeric[];
  v_lessons text[] := ARRAY[]::text[];
  v_evidence_ids text[] := ARRAY[]::text[];
  v_lesson text;
  v_item text;
  v_count integer;
  v_percentage_count integer;
  v_above_count integer := 0;
  v_below_count integer := 0;
  v_equal_count integer := 0;
  v_zero_baseline_count integer := 0;
  v_mean_expected numeric;
  v_mean_actual numeric;
  v_mean_difference numeric;
  v_median_difference numeric;
  v_mean_absolute_difference numeric;
  v_mean_absolute_percent numeric;
  v_decision_ids uuid[];
  v_payload jsonb;
  v_existing_actor uuid;
  v_existing_payload jsonb;
  v_existing_result jsonb;
  v_source_fingerprint text;
  v_existing_candidate_id uuid;
  v_candidate_id uuid := pg_catalog.gen_random_uuid();
  v_candidate_version integer;
  v_candidate jsonb;
  v_candidate_snapshot jsonb;
  v_event_snapshot jsonb;
  v_result jsonb;
  v_now timestamptz := pg_catalog.clock_timestamp();
BEGIN
  IF auth.uid() IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for outcome learning';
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

  IF v_actor IS NULL OR v_org IS NULL OR v_role IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required';
  END IF;

  IF p_decision_ids IS NULL
     OR pg_catalog.cardinality(p_decision_ids) NOT BETWEEN 1 AND 100
     OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(p_decision_ids) x WHERE x IS NULL)
     OR pg_catalog.cardinality(p_decision_ids) <> (
       SELECT pg_catalog.count(DISTINCT x)::integer FROM pg_catalog.unnest(p_decision_ids) x
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='outcome learning source selection is invalid';
  END IF;

  SELECT pg_catalog.array_agg(x ORDER BY x)
    INTO v_decision_ids
    FROM pg_catalog.unnest(p_decision_ids) x;

  v_payload := pg_catalog.jsonb_build_object('decisionIds',pg_catalog.to_jsonb(v_decision_ids));
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':decision-policy-learning:'||pg_catalog.btrim(p_idempotency_key),0)
  );

  SELECT e.actor_profile_id,e.command_payload,e.result_snapshot
    INTO v_existing_actor,v_existing_payload,v_existing_result
    FROM public.decision_policy_learning_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=pg_catalog.btrim(p_idempotency_key);
  IF FOUND THEN
    IF v_existing_actor IS DISTINCT FROM v_actor OR v_existing_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='outcome learning idempotency payload conflict';
    END IF;
    RETURN v_existing_result||pg_catalog.jsonb_build_object('duplicate',true);
  END IF;

  FOR v_decision_id IN SELECT x FROM pg_catalog.unnest(v_decision_ids) x LOOP
    SELECT o.state,o.rule_id,o.rule_version,o.created_at
      INTO v_outcome_state,v_outcome_rule_id,v_outcome_rule_version,v_outcome_created_at
      FROM public.decision_outcomes o
     WHERE o.organization_id=v_org AND o.id=v_decision_id
     FOR SHARE;

    IF NOT FOUND OR v_outcome_state<>'MEASURED' THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='one or more measured decisions are unavailable in the active organization';
    END IF;

    IF v_rule_id IS NULL THEN
      v_rule_id := v_outcome_rule_id;
      v_base_version := v_outcome_rule_version;
    ELSIF v_rule_id IS DISTINCT FROM v_outcome_rule_id
       OR v_base_version IS DISTINCT FROM v_outcome_rule_version THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate sources must share one immutable rule and base profile version';
    END IF;

    v_memory := public._decision_memory_snapshot(v_org,v_decision_id);
    v_expected := v_memory->'expectedMetric';
    v_actual := v_memory->'actualMetric';

    IF v_memory IS NULL
       OR NOT (v_memory ? 'id')
       OR v_memory->>'id' IS NULL
       OR NOT (v_memory ? 'version')
       OR pg_catalog.jsonb_typeof(v_memory->'version') IS DISTINCT FROM 'number'
       OR (v_memory->>'version')::integer < 1
       OR pg_catalog.jsonb_typeof(v_expected) IS DISTINCT FROM 'object'
       OR pg_catalog.jsonb_typeof(v_actual) IS DISTINCT FROM 'object'
       OR v_memory->>'lessonsReviewed' IS DISTINCT FROM 'true'
       OR pg_catalog.jsonb_typeof(v_memory->'lessons') IS DISTINCT FROM 'array'
       OR pg_catalog.jsonb_array_length(v_memory->'lessons') < 1
       OR v_expected->>'status' IS DISTINCT FROM 'VERIFIED'
       OR v_expected->>'completeness' IS DISTINCT FROM 'COMPLETE'
       OR v_expected->>'quality' IS DISTINCT FROM 'ACCEPTABLE'
       OR v_actual->>'status' IS DISTINCT FROM 'VERIFIED'
       OR v_actual->>'completeness' IS DISTINCT FROM 'COMPLETE'
       OR v_actual->>'quality' IS DISTINCT FROM 'ACCEPTABLE'
       OR pg_catalog.jsonb_typeof(v_expected->'value') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(v_actual->'value') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(v_expected->'period') IS DISTINCT FROM 'object'
       OR pg_catalog.jsonb_typeof(v_actual->'period') IS DISTINCT FROM 'object'
       OR v_expected->'period' IS DISTINCT FROM v_actual->'period'
       OR v_expected->>'key' IS NULL OR v_expected->>'key' IS DISTINCT FROM v_actual->>'key'
       OR v_expected->>'unit' IS NULL OR v_expected->>'unit' IS DISTINCT FROM v_actual->>'unit'
       OR v_expected->>'currency' IS DISTINCT FROM v_actual->>'currency'
       OR v_expected->>'unitOfMeasure' IS DISTINCT FROM v_actual->>'unitOfMeasure'
       OR pg_catalog.jsonb_typeof(v_expected->'lineage') IS DISTINCT FROM 'object'
       OR pg_catalog.jsonb_typeof(v_actual->'lineage') IS DISTINCT FROM 'object'
       OR v_expected->'lineage'->>'formulaId' IS NULL
       OR v_expected->'lineage'->>'formulaId' IS DISTINCT FROM v_actual->'lineage'->>'formulaId'
       OR v_expected->'lineage'->>'formulaVersion' IS NULL
       OR v_expected->'lineage'->>'formulaVersion' IS DISTINCT FROM v_actual->'lineage'->>'formulaVersion'
       OR pg_catalog.jsonb_typeof(v_expected->'lineage'->'evidenceIds') IS DISTINCT FROM 'array'
       OR pg_catalog.jsonb_typeof(v_actual->'lineage'->'evidenceIds') IS DISTINCT FROM 'array'
       OR pg_catalog.jsonb_array_length(v_expected->'lineage'->'evidenceIds') < 1
       OR pg_catalog.jsonb_array_length(v_actual->'lineage'->'evidenceIds') < 1
       OR NOT (v_expected ? 'asOf') OR NOT (v_actual ? 'asOf')
       OR v_expected->>'asOf' IS NULL OR v_actual->>'asOf' IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate requires verified expected and actual metrics, reviewed lessons and identical measurement context';
    END IF;

    v_source_memory_snapshots := v_source_memory_snapshots || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'decisionId',v_decision_id::text,
        'snapshotId',v_memory->>'id',
        'version',(v_memory->>'version')::integer,
        'capturedAt',v_memory->>'capturedAt'
      )
    );

    BEGIN
      v_expected_value := (v_expected->>'value')::numeric;
      v_actual_value := (v_actual->>'value')::numeric;
      v_expected_as_of := (v_expected->>'asOf')::timestamptz;
      v_actual_as_of := (v_actual->>'asOf')::timestamptz;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate metric values or timestamps are invalid';
    END;

    IF v_expected_as_of IS NULL
       OR v_actual_as_of IS NULL
       OR v_expected_as_of IS DISTINCT FROM v_actual_as_of THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate expected and actual metrics must use the same as-of timestamp';
    END IF;

    IF v_expected_value::text IN ('NaN','Infinity','-Infinity')
       OR v_actual_value::text IN ('NaN','Infinity','-Infinity')
       OR pg_catalog.abs(v_expected_value)>9007199254740991
       OR pg_catalog.abs(v_actual_value)>9007199254740991 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate metric values exceed the safe arithmetic range';
    END IF;

    v_expected_lineage := v_expected->'lineage';
    v_actual_lineage := v_actual->'lineage';
    v_expected_evidence := v_expected_lineage->'evidenceIds';
    v_actual_evidence := v_actual_lineage->'evidenceIds';

    SELECT pg_catalog.count(*)::integer,
           pg_catalog.count(DISTINCT e.value #>> '{}')::integer
      INTO v_count,v_percentage_count
      FROM pg_catalog.jsonb_array_elements(v_expected_evidence) e(value)
     WHERE pg_catalog.jsonb_typeof(e.value)='string'
       AND pg_catalog.btrim(e.value #>> '{}')<>'';
    IF v_count<>pg_catalog.jsonb_array_length(v_expected_evidence) OR v_count<>v_percentage_count THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expected metric evidence IDs are incomplete or duplicated';
    END IF;

    SELECT pg_catalog.count(*)::integer,
           pg_catalog.count(DISTINCT e.value #>> '{}')::integer
      INTO v_count,v_percentage_count
      FROM pg_catalog.jsonb_array_elements(v_actual_evidence) e(value)
     WHERE pg_catalog.jsonb_typeof(e.value)='string'
       AND pg_catalog.btrim(e.value #>> '{}')<>'';
    IF v_count<>pg_catalog.jsonb_array_length(v_actual_evidence) OR v_count<>v_percentage_count THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='actual metric evidence IDs are incomplete or duplicated';
    END IF;

    IF EXISTS (
      SELECT 1
        FROM pg_catalog.jsonb_array_elements(v_expected_evidence) e(value)
       WHERE NOT EXISTS (
         SELECT 1
           FROM pg_catalog.jsonb_array_elements(coalesce(v_memory->'evidenceRecords','[]'::jsonb)) r(value)
          WHERE r.value->>'id'=e.value #>> '{}'
            AND r.value->>'status'='VERIFIED'
            AND r.value->>'completeness'='COMPLETE'
            AND r.value->>'quality'='ACCEPTABLE'
       )
    ) OR EXISTS (
      SELECT 1
        FROM pg_catalog.jsonb_array_elements(v_actual_evidence) e(value)
       WHERE NOT EXISTS (
         SELECT 1
           FROM pg_catalog.jsonb_array_elements(coalesce(v_memory->'evidenceRecords','[]'::jsonb)) r(value)
          WHERE r.value->>'id'=e.value #>> '{}'
            AND r.value->>'status'='VERIFIED'
            AND r.value->>'completeness'='COMPLETE'
            AND r.value->>'quality'='ACCEPTABLE'
       )
    ) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='candidate evidence no longer resolves to complete same-tenant source records';
    END IF;

    IF v_metric_key IS NULL THEN
      v_metric_key := v_expected->>'key';
      v_metric_unit := v_expected->>'unit';
      v_currency := v_expected->>'currency';
      v_unit_of_measure := v_expected->>'unitOfMeasure';
      v_formula_id := v_expected_lineage->>'formulaId';
      v_formula_version := v_expected_lineage->>'formulaVersion';
      v_period := v_expected->'period';
    ELSIF v_metric_key IS DISTINCT FROM v_expected->>'key'
       OR v_metric_unit IS DISTINCT FROM v_expected->>'unit'
       OR v_currency IS DISTINCT FROM v_expected->>'currency'
       OR v_unit_of_measure IS DISTINCT FROM v_expected->>'unitOfMeasure'
       OR v_formula_id IS DISTINCT FROM v_expected_lineage->>'formulaId'
       OR v_formula_version IS DISTINCT FROM v_expected_lineage->>'formulaVersion'
       OR v_period IS DISTINCT FROM v_expected->'period' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate observations do not share one currency, unit, period and formula context';
    END IF;

    v_difference := v_actual_value-v_expected_value;
    IF v_metric_unit='CURRENCY' OR v_metric_unit='CURRENCY_PER_UNIT' THEN
      v_difference := pg_catalog.round(v_difference,2);
    END IF;
    IF pg_catalog.abs(v_difference)>9007199254740991 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate difference exceeds the safe arithmetic range';
    END IF;
    IF v_expected_value=0 THEN
      v_difference_percent := NULL;
      v_zero_baseline_count := v_zero_baseline_count+1;
    ELSE
      v_difference_percent := (v_difference/pg_catalog.abs(v_expected_value))*100;
      IF pg_catalog.abs(v_difference_percent)>9007199254740991 THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate relative difference exceeds the safe arithmetic range';
      END IF;
      v_percentages := pg_catalog.array_append(v_percentages,v_difference_percent);
    END IF;

    v_expected_values := pg_catalog.array_append(v_expected_values,v_expected_value);
    v_actual_values := pg_catalog.array_append(v_actual_values,v_actual_value);
    v_differences := pg_catalog.array_append(v_differences,v_difference);
    IF v_difference>0 THEN v_above_count:=v_above_count+1;
    ELSIF v_difference<0 THEN v_below_count:=v_below_count+1;
    ELSE v_equal_count:=v_equal_count+1;
    END IF;

    v_observations := coalesce(v_observations,'[]'::jsonb) || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'decisionId',v_decision_id::text,
        'createdAt',v_outcome_created_at,
        'expected',pg_catalog.jsonb_build_object(
          'metricKey',v_expected->>'key','value',v_expected_value,'unit',v_expected->>'unit',
          'currency',v_expected->'currency','unitOfMeasure',v_expected->'unitOfMeasure',
          'period',v_expected->'period','asOf',v_expected->'asOf',
          'status',v_expected->>'status','completeness',v_expected->>'completeness','quality',v_expected->>'quality',
          'formulaId',v_expected_lineage->>'formulaId','formulaVersion',v_expected_lineage->>'formulaVersion',
          'evidenceIds',v_expected_evidence
        ),
        'actual',pg_catalog.jsonb_build_object(
          'metricKey',v_actual->>'key','value',v_actual_value,'unit',v_actual->>'unit',
          'currency',v_actual->'currency','unitOfMeasure',v_actual->'unitOfMeasure',
          'period',v_actual->'period','asOf',v_actual->'asOf',
          'status',v_actual->>'status','completeness',v_actual->>'completeness','quality',v_actual->>'quality',
          'formulaId',v_actual_lineage->>'formulaId','formulaVersion',v_actual_lineage->>'formulaVersion',
          'evidenceIds',v_actual_evidence
        ),
        'difference',v_difference,
        'differencePercent',v_difference_percent,
        'lessons',v_memory->'lessons',
        'evidenceIds',(
          SELECT coalesce(pg_catalog.jsonb_agg(to_jsonb(all_ids.evidence_id) ORDER BY all_ids.evidence_id),'[]'::jsonb)
            FROM (
              SELECT DISTINCT evidence_id
                FROM (
                  SELECT e.value #>> '{}' AS evidence_id FROM pg_catalog.jsonb_array_elements(v_expected_evidence) e(value)
                  UNION
                  SELECT e.value #>> '{}' AS evidence_id FROM pg_catalog.jsonb_array_elements(v_actual_evidence) e(value)
                ) ids
            ) all_ids
        )
      )
    );

    FOR v_item IN
      SELECT e.value #>> '{}'
        FROM pg_catalog.jsonb_array_elements(v_memory->'lessons') e(value)
       WHERE pg_catalog.jsonb_typeof(e.value)='string'
         AND pg_catalog.btrim(e.value #>> '{}')<>''
    LOOP
      IF NOT (v_item=ANY(v_lessons)) THEN v_lessons:=pg_catalog.array_append(v_lessons,v_item); END IF;
    END LOOP;

    v_expected_evidence := v_expected_lineage->'evidenceIds';
    FOR v_item IN SELECT e.value #>> '{}' FROM pg_catalog.jsonb_array_elements(v_expected_evidence) e(value) LOOP
      IF NOT (v_item=ANY(v_evidence_ids)) THEN v_evidence_ids:=pg_catalog.array_append(v_evidence_ids,v_item); END IF;
    END LOOP;
    FOR v_item IN SELECT e.value #>> '{}' FROM pg_catalog.jsonb_array_elements(v_actual_lineage->'evidenceIds') e(value) LOOP
      IF NOT (v_item=ANY(v_evidence_ids)) THEN v_evidence_ids:=pg_catalog.array_append(v_evidence_ids,v_item); END IF;
    END LOOP;
  END LOOP;

  v_count := pg_catalog.cardinality(v_decision_ids);
  v_mean_expected := (SELECT pg_catalog.avg(x) FROM pg_catalog.unnest(v_expected_values) x);
  v_mean_actual := (SELECT pg_catalog.avg(x) FROM pg_catalog.unnest(v_actual_values) x);
  v_mean_difference := (SELECT pg_catalog.avg(x) FROM pg_catalog.unnest(v_differences) x);
  v_mean_absolute_difference := (SELECT pg_catalog.avg(pg_catalog.abs(x)) FROM pg_catalog.unnest(v_differences) x);
  v_mean_absolute_percent := (SELECT pg_catalog.avg(pg_catalog.abs(x)) FROM pg_catalog.unnest(v_percentages) x);
  v_percentage_count := (SELECT pg_catalog.count(*)::integer FROM pg_catalog.unnest(v_percentages) x);

  SELECT pg_catalog.array_agg(x ORDER BY x) INTO v_sorted_differences
    FROM pg_catalog.unnest(v_differences) x;
  v_median_difference := CASE
    WHEN v_count%2=1 THEN v_sorted_differences[(v_count+1)/2]
    ELSE (v_sorted_differences[v_count/2]+v_sorted_differences[(v_count/2)+1])/2
  END;

  v_source_fingerprint := pg_catalog.md5(v_rule_id||':'||v_base_version||':'||v_source_memory_snapshots::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':decision-policy-learning-source:'||v_rule_id||':'||v_base_version,0)
  );

  SELECT c.id INTO v_existing_candidate_id
    FROM public.decision_policy_learning_candidates c
   WHERE c.organization_id=v_org
     AND c.rule_id=v_rule_id
     AND c.base_profile_version=v_base_version
     AND c.source_fingerprint=v_source_fingerprint;
  IF FOUND THEN
    v_candidate := public._decision_policy_learning_candidate_snapshot(v_org,v_existing_candidate_id);
    RETURN pg_catalog.jsonb_build_object('ok',true,'duplicate',true,'candidate',v_candidate);
  END IF;

  SELECT coalesce(pg_catalog.max(c.candidate_version),1)+1
    INTO v_candidate_version
    FROM public.decision_policy_learning_candidates c
   WHERE c.organization_id=v_org AND c.rule_id=v_rule_id AND c.base_profile_version=v_base_version;

  v_candidate_snapshot := pg_catalog.jsonb_build_object(
    'schemaVersion','1.0.0',
    'purpose','CALIBRATION_REVIEW_ONLY_NOT_ACTIVE',
    'ruleId',v_rule_id,
    'baseProfileVersion',v_base_version,
    'candidateVersion',v_candidate_version,
    'metricContext',pg_catalog.jsonb_build_object(
      'metricKey',v_metric_key,'unit',v_metric_unit,'currency',v_currency,
      'unitOfMeasure',v_unit_of_measure,'period',v_period,
      'formulaId',v_formula_id,'formulaVersion',v_formula_version
    ),
    'sourceDecisionIds',pg_catalog.to_jsonb(v_decision_ids),
    'sourceMemorySnapshots',v_source_memory_snapshots,
    'observations',v_observations,
    'calibration',pg_catalog.jsonb_build_object(
      'sampleCount',v_count,
      'meanExpectedValue',v_mean_expected,
      'meanActualValue',v_mean_actual,
      'meanSignedDifference',v_mean_difference,
      'medianSignedDifference',v_median_difference,
      'meanAbsoluteDifference',v_mean_absolute_difference,
      'meanAbsoluteDifferencePercent',v_mean_absolute_percent,
      'percentageSampleCount',v_percentage_count,
      'zeroBaselineCount',v_zero_baseline_count,
      'aboveExpectedCount',v_above_count,
      'belowExpectedCount',v_below_count,
      'equalExpectedCount',v_equal_count
    ),
    'lessons',(SELECT coalesce(pg_catalog.jsonb_agg(to_jsonb(x) ORDER BY x),'[]'::jsonb) FROM pg_catalog.unnest(v_lessons) x),
    'evidenceIds',(SELECT coalesce(pg_catalog.jsonb_agg(to_jsonb(x) ORDER BY x),'[]'::jsonb) FROM pg_catalog.unnest(v_evidence_ids) x),
    'sourceCoverage','SELECTED_VERIFIED_MEASUREMENTS',
    'activeProfileChanged',false,
    'createdAt',v_now,
    'activationInstruction','NOT_ACTIVE_UNTIL_A_SEPARATE_EXPLICIT_PROFILE_RELEASE'
  );

  INSERT INTO public.decision_policy_learning_candidates(
    id,organization_id,rule_id,base_profile_version,candidate_version,state,version,
    source_fingerprint,candidate_snapshot,created_by_profile_id,created_by_role,created_at,updated_at
  ) VALUES (
    v_candidate_id,v_org,v_rule_id,v_base_version,v_candidate_version,'DRAFT',1,
    v_source_fingerprint,v_candidate_snapshot,v_actor,v_role,v_now,v_now
  );

  v_candidate := public._decision_policy_learning_candidate_snapshot(v_org,v_candidate_id);
  v_event_snapshot := v_candidate||pg_catalog.jsonb_build_object(
    'eventCount',1,
    'history',pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'id',pg_catalog.gen_random_uuid()::text,'type','CREATE','version',1,
      'at',v_now,'actorProfileId',v_actor::text,'actorRole',v_role,'reason',NULL
    ))
  );
  v_result := pg_catalog.jsonb_build_object('ok',true,'duplicate',false,'candidate',v_event_snapshot);

  INSERT INTO public.decision_policy_learning_events(
    organization_id,candidate_id,event_id,event_type,version_after,actor_profile_id,actor_role,
    idempotency_key,command_payload,result_snapshot,created_at
  ) VALUES (
    v_org,v_candidate_id,v_event_snapshot->'history'->0->>'id','CREATE',1,v_actor,v_role,
    pg_catalog.btrim(p_idempotency_key),v_payload,v_result,v_now
  );

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'decision_policy_learning.candidate_created','decision_policy_learning_candidate',v_candidate_id,NULL,v_event_snapshot);

  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.command_decision_policy_learning_candidate(
  p_candidate_id uuid,
  p_event_id text,
  p_idempotency_key text,
  p_expected_version integer,
  p_event_type text,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_role text;
  v_state text;
  v_version integer;
  v_creator uuid;
  v_next_state text;
  v_payload jsonb;
  v_existing_actor uuid;
  v_existing_payload jsonb;
  v_existing_result jsonb;
  v_candidate jsonb;
  v_event_snapshot jsonb;
  v_event_id text;
  v_result jsonb;
  v_old_snapshot jsonb;
  v_now timestamptz := pg_catalog.clock_timestamp();
BEGIN
  IF auth.uid() IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for outcome learning review';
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

  IF v_actor IS NULL OR v_org IS NULL OR v_role IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required';
  END IF;

  IF p_candidate_id IS NULL
     OR p_event_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_event_id)) NOT BETWEEN 1 AND 100
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100
     OR p_expected_version IS NULL OR p_expected_version<1
     OR p_event_type NOT IN ('SUBMIT_FOR_REVIEW','APPROVE','REJECT')
     OR p_reason IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_reason)) NOT BETWEEN 3 AND 2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid outcome learning candidate command';
  END IF;

  v_payload := pg_catalog.jsonb_build_object(
    'candidateId',p_candidate_id::text,'expectedVersion',p_expected_version,
    'eventType',p_event_type,'reason',pg_catalog.btrim(p_reason)
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':decision-policy-learning:'||pg_catalog.btrim(p_idempotency_key),0)
  );

  SELECT e.actor_profile_id,e.command_payload,e.result_snapshot
    INTO v_existing_actor,v_existing_payload,v_existing_result
    FROM public.decision_policy_learning_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=pg_catalog.btrim(p_idempotency_key);
  IF FOUND THEN
    IF v_existing_actor IS DISTINCT FROM v_actor OR v_existing_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='outcome learning command idempotency conflict';
    END IF;
    RETURN v_existing_result||pg_catalog.jsonb_build_object('duplicate',true);
  END IF;

  SELECT c.state,c.version,c.created_by_profile_id
    INTO v_state,v_version,v_creator
    FROM public.decision_policy_learning_candidates c
   WHERE c.organization_id=v_org AND c.id=p_candidate_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='candidate is unavailable in the active organization';
  END IF;
  IF v_version<>p_expected_version THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='candidate version changed; reload before retrying';
  END IF;

  v_next_state := CASE
    WHEN v_state='DRAFT' AND p_event_type='SUBMIT_FOR_REVIEW' THEN 'IN_REVIEW'
    WHEN v_state='IN_REVIEW' AND p_event_type='APPROVE' THEN 'APPROVED'
    WHEN v_state='IN_REVIEW' AND p_event_type='REJECT' THEN 'REJECTED'
    ELSE NULL
  END;
  IF v_next_state IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid outcome learning candidate transition';
  END IF;

  IF p_event_type IN ('APPROVE','REJECT') AND v_creator=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='maker-checker rule: candidate creator cannot approve or reject the same candidate';
  END IF;

  v_old_snapshot := public._decision_policy_learning_candidate_snapshot(v_org,p_candidate_id);

  UPDATE public.decision_policy_learning_candidates
     SET state=v_next_state,
         version=v_version+1,
         submitted_by_profile_id=CASE WHEN p_event_type='SUBMIT_FOR_REVIEW' THEN v_actor ELSE submitted_by_profile_id END,
         submitted_at=CASE WHEN p_event_type='SUBMIT_FOR_REVIEW' THEN v_now ELSE submitted_at END,
         reviewed_by_profile_id=CASE WHEN p_event_type IN ('APPROVE','REJECT') THEN v_actor ELSE reviewed_by_profile_id END,
         reviewed_at=CASE WHEN p_event_type IN ('APPROVE','REJECT') THEN v_now ELSE reviewed_at END,
         review_reason=CASE WHEN p_event_type IN ('APPROVE','REJECT') THEN pg_catalog.btrim(p_reason) ELSE review_reason END,
         updated_at=v_now
   WHERE organization_id=v_org AND id=p_candidate_id;

  v_event_id := pg_catalog.btrim(p_event_id);
  v_candidate := public._decision_policy_learning_candidate_snapshot(v_org,p_candidate_id);
  v_event_snapshot := v_candidate||pg_catalog.jsonb_build_object(
    'eventCount',coalesce((v_candidate->>'eventCount')::integer,0)+1,
    'history',coalesce(v_candidate->'history','[]'::jsonb)||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'id',v_event_id,'type',p_event_type,'version',v_version+1,
        'at',v_now,'actorProfileId',v_actor::text,'actorRole',v_role,'reason',pg_catalog.btrim(p_reason)
      )
    )
  );
  v_result := pg_catalog.jsonb_build_object('ok',true,'duplicate',false,'candidate',v_event_snapshot);

  INSERT INTO public.decision_policy_learning_events(
    organization_id,candidate_id,event_id,event_type,version_after,actor_profile_id,actor_role,
    idempotency_key,command_payload,result_snapshot,created_at
  ) VALUES (
    v_org,p_candidate_id,v_event_id,p_event_type,v_version+1,v_actor,v_role,
    pg_catalog.btrim(p_idempotency_key),v_payload,v_result,v_now
  );

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'decision_policy_learning.'||pg_catalog.lower(p_event_type),
    'decision_policy_learning_candidate',p_candidate_id,v_old_snapshot,v_event_snapshot);

  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_decision_policy_learning_candidates(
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
  v_actor uuid;
  v_org uuid;
  v_items jsonb;
  v_total integer;
BEGIN
  IF auth.uid() IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read outcome learning candidates';
  END IF;

  SELECT p.id,p.organization_id
    INTO v_actor,v_org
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
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 5000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='outcome learning pagination is invalid';
  END IF;

  SELECT pg_catalog.count(*)::integer INTO v_total
    FROM public.decision_policy_learning_candidates c
   WHERE c.organization_id=v_org;

  SELECT coalesce(pg_catalog.jsonb_agg(
    public._decision_policy_learning_candidate_snapshot(v_org,page.id)
    ORDER BY page.updated_at DESC,page.id DESC
  ),'[]'::jsonb)
    INTO v_items
    FROM (
      SELECT c.id,c.updated_at
        FROM public.decision_policy_learning_candidates c
       WHERE c.organization_id=v_org
       ORDER BY c.updated_at DESC,c.id DESC
       LIMIT p_limit OFFSET p_offset
    ) page;

  RETURN pg_catalog.jsonb_build_object(
    'items',v_items,'total',v_total,'limit',p_limit,'offset',p_offset
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_decision_policy_learning_candidate(uuid[],text)
  FROM PUBLIC,anon,service_role;
REVOKE ALL ON FUNCTION public.command_decision_policy_learning_candidate(uuid,text,text,integer,text,text)
  FROM PUBLIC,anon,service_role;
REVOKE ALL ON FUNCTION public.fetch_decision_policy_learning_candidates(integer,integer)
  FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.create_decision_policy_learning_candidate(uuid[],text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.command_decision_policy_learning_candidate(uuid,text,text,integer,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_decision_policy_learning_candidates(integer,integer) TO authenticated;
COMMENT ON TABLE public.decision_policy_learning_candidates IS
  'Immutable evidence-backed calibration candidates for human review; APPROVED does not activate or replace the base rule/profile.';
COMMENT ON TABLE public.decision_policy_learning_events IS
  'Append-only audit trail for candidate creation, submission, approval and rejection.';
COMMENT ON FUNCTION public.create_decision_policy_learning_candidate(uuid[],text) IS
  'Builds a source-derived versioned candidate from measured, same-tenant decisions with verified matching metrics and reviewed lessons. First candidate is v2; never changes the active profile.';
COMMENT ON FUNCTION public.command_decision_policy_learning_candidate(uuid,text,text,integer,text,text) IS
  'Performs optimistic, idempotent DRAFT->IN_REVIEW->APPROVED/REJECTED transitions with maker-checker enforcement and append-only audit.';
COMMENT ON FUNCTION public.fetch_decision_policy_learning_candidates(integer,integer) IS
  'Reads the authenticated finance tenant candidate collection and immutable event history.';

-- SOURCE: 20261117160000_cash_expense_commitment_cashflow.sql
ALTER TABLE public.cash_expenses
  ADD CONSTRAINT cash_expenses_organization_id_id_key UNIQUE(organization_id,id);
CREATE TABLE public.cash_expense_commitments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  commitment_number bigint GENERATED ALWAYS AS IDENTITY,
  category text NOT NULL CHECK(char_length(btrim(category)) BETWEEN 2 AND 80),
  description text NOT NULL CHECK(char_length(btrim(description)) BETWEEN 2 AND 600),
  amount numeric(18,2) NOT NULL CHECK(amount>0 AND amount<10000000000000000),
  currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'),
  payment_method text NOT NULL CHECK(payment_method IN ('cash','transfer','card','other')),
  reference text CHECK(reference IS NULL OR char_length(reference)<=200),
  due_date date NOT NULL,
  status text NOT NULL DEFAULT 'pending_approval'
    CHECK(status IN ('pending_approval','approved','cancelled','payment_recorded','settled')),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK(payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  approved_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  approved_at timestamptz,
  approval_reason text,
  cancelled_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  cancelled_at timestamptz,
  cancellation_reason text,
  payment_cash_expense_id uuid,
  payment_recorded_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  payment_recorded_at timestamptz,
  settled_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  settled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(organization_id,commitment_number),
  UNIQUE(organization_id,id),
  UNIQUE(organization_id,idempotency_key),
  FOREIGN KEY(organization_id,payment_cash_expense_id)
    REFERENCES public.cash_expenses(organization_id,id) ON DELETE RESTRICT,
  CHECK (
    (status='pending_approval'
      AND approved_by_profile_id IS NULL AND approved_at IS NULL AND approval_reason IS NULL
      AND cancelled_by_profile_id IS NULL AND cancelled_at IS NULL AND cancellation_reason IS NULL
      AND payment_cash_expense_id IS NULL AND payment_recorded_by_profile_id IS NULL AND payment_recorded_at IS NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL)
    OR
    (status='approved'
      AND approved_by_profile_id IS NOT NULL AND approved_at IS NOT NULL
      AND char_length(btrim(coalesce(approval_reason,''))) BETWEEN 3 AND 500
      AND cancelled_by_profile_id IS NULL AND cancelled_at IS NULL AND cancellation_reason IS NULL
      AND payment_cash_expense_id IS NULL AND payment_recorded_by_profile_id IS NULL AND payment_recorded_at IS NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL)
    OR
    (status='cancelled'
      AND cancelled_by_profile_id IS NOT NULL AND cancelled_at IS NOT NULL
      AND char_length(btrim(coalesce(cancellation_reason,''))) BETWEEN 5 AND 500
      AND payment_cash_expense_id IS NULL AND payment_recorded_by_profile_id IS NULL AND payment_recorded_at IS NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL)
    OR
    (status='payment_recorded'
      AND approved_by_profile_id IS NOT NULL AND approved_at IS NOT NULL
      AND payment_cash_expense_id IS NOT NULL AND payment_recorded_by_profile_id IS NOT NULL AND payment_recorded_at IS NOT NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL)
    OR
    (status='settled'
      AND approved_by_profile_id IS NOT NULL AND approved_at IS NOT NULL
      AND payment_cash_expense_id IS NOT NULL AND payment_recorded_by_profile_id IS NOT NULL AND payment_recorded_at IS NOT NULL
      AND settled_by_profile_id IS NOT NULL AND settled_at IS NOT NULL)
  ),
  CHECK(approved_by_profile_id IS NULL OR approved_by_profile_id<>created_by_profile_id),
  CHECK(payment_recorded_by_profile_id IS NULL OR payment_recorded_by_profile_id<>approved_by_profile_id)
);
GRANT ALL ON TABLE public."cash_expense_commitments" TO service_role;
CREATE INDEX cash_expense_commitments_org_due_idx
  ON public.cash_expense_commitments(organization_id,due_date,status,created_at);
CREATE UNIQUE INDEX cash_expense_commitments_payment_expense_uidx
  ON public.cash_expense_commitments(organization_id,payment_cash_expense_id)
  WHERE payment_cash_expense_id IS NOT NULL;
CREATE TABLE public.cash_expense_commitment_evidence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  commitment_id uuid NOT NULL,
  storage_path text NOT NULL UNIQUE,
  file_name text NOT NULL CHECK(
    char_length(btrim(file_name)) BETWEEN 1 AND 180
    AND file_name !~ '[[:cntrl:]/]'
    AND position(chr(92) in file_name)=0
  ),
  mime_type text NOT NULL CHECK(mime_type IN ('application/pdf','image/jpeg','image/png','image/webp')),
  byte_size bigint NOT NULL CHECK(byte_size BETWEEN 1 AND 10485760),
  content_sha256 text NOT NULL CHECK(content_sha256 ~ '^[0-9a-f]{64}$'),
  uploaded_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(organization_id,id),
  FOREIGN KEY(organization_id,commitment_id)
    REFERENCES public.cash_expense_commitments(organization_id,id) ON DELETE RESTRICT,
  CHECK(storage_path ~ (
    '^'||commitment_id::text||'/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$'
  ))
);
GRANT ALL ON TABLE public."cash_expense_commitment_evidence" TO service_role;
CREATE INDEX cash_expense_commitment_evidence_commitment_idx
  ON public.cash_expense_commitment_evidence(organization_id,commitment_id,created_at,id);
CREATE TABLE public.cash_expense_commitment_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  commitment_id uuid NOT NULL,
  event_type text NOT NULL CHECK(event_type IN (
    'CREATED','EVIDENCE_ATTACHED','APPROVED','CANCELLED','PAYMENT_RECORDED','SETTLED'
  )),
  actor_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK(payload_fingerprint ~ '^[0-9a-f]{32}$'),
  event_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY(organization_id,commitment_id)
    REFERENCES public.cash_expense_commitments(organization_id,id) ON DELETE RESTRICT,
  UNIQUE(organization_id,id),
  UNIQUE(organization_id,idempotency_key)
);
GRANT ALL ON TABLE public."cash_expense_commitment_events" TO service_role;
CREATE INDEX cash_expense_commitment_events_commitment_idx
  ON public.cash_expense_commitment_events(organization_id,commitment_id,created_at,id);
ALTER TABLE public.cash_expense_commitments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cash_expense_commitment_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cash_expense_commitment_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY cash_expense_commitments_finance_read
  ON public.cash_expense_commitments FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(
      SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
CREATE POLICY cash_expense_commitment_evidence_finance_read
  ON public.cash_expense_commitment_evidence FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(
      SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
CREATE POLICY cash_expense_commitment_events_finance_read
  ON public.cash_expense_commitment_events FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(
      SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
GRANT SELECT ON public.cash_expense_commitments,public.cash_expense_commitment_evidence,public.cash_expense_commitment_events TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.cash_expense_commitments,public.cash_expense_commitment_evidence,public.cash_expense_commitment_events
  FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_cash_expense_commitment_append_only()
RETURNS trigger LANGUAGE plpgsql SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='cash expense commitment evidence and event history are append-only';
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_cash_expense_commitment_append_only() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER cash_expense_commitment_evidence_immutable
  BEFORE UPDATE OR DELETE ON public.cash_expense_commitment_evidence
  FOR EACH ROW EXECUTE FUNCTION public.guard_cash_expense_commitment_append_only();
CREATE TRIGGER cash_expense_commitment_events_immutable
  BEFORE UPDATE OR DELETE ON public.cash_expense_commitment_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_cash_expense_commitment_append_only();
DROP POLICY IF EXISTS cash_expense_commitment_evidence_finance_read ON storage.objects;
CREATE POLICY cash_expense_commitment_evidence_finance_read
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id='cash-expense-commitment-evidence'
    AND public.can_manage_finance()
    AND EXISTS(
      SELECT 1 FROM public.cash_expense_commitments c
      JOIN public.profiles p ON p.organization_id=c.organization_id
      WHERE c.id::text=(storage.foldername(name))[1]
        AND p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
DROP POLICY IF EXISTS cash_expense_commitment_evidence_finance_upload ON storage.objects;
CREATE POLICY cash_expense_commitment_evidence_finance_upload
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id='cash-expense-commitment-evidence'
    AND public.can_manage_finance()
    AND name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$'
    AND EXISTS(
      SELECT 1 FROM public.cash_expense_commitments c
      JOIN public.profiles p ON p.organization_id=c.organization_id
      WHERE c.id::text=(storage.foldername(name))[1]
        AND c.status='pending_approval'
        AND c.created_by_profile_id=p.id
        AND p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
DROP POLICY IF EXISTS cash_expense_commitment_evidence_orphan_cleanup ON storage.objects;
CREATE POLICY cash_expense_commitment_evidence_orphan_cleanup
  ON storage.objects FOR DELETE TO authenticated
  USING(
    bucket_id='cash-expense-commitment-evidence'
    AND public.can_manage_finance()
    AND EXISTS(
      SELECT 1 FROM public.cash_expense_commitments c
      JOIN public.profiles p ON p.organization_id=c.organization_id
      WHERE c.id::text=(storage.foldername(name))[1] AND c.status='pending_approval'
        AND c.created_by_profile_id=p.id
        AND p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
    AND NOT EXISTS(
      SELECT 1 FROM public.cash_expense_commitment_evidence e WHERE e.storage_path=name
    )
  );
CREATE OR REPLACE FUNCTION public.record_cash_expense_commitment(
  p_idempotency_key uuid,
  p_category text,
  p_description text,
  p_amount numeric,
  p_currency text,
  p_payment_method text,
  p_reference text,
  p_due_date date
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_category text:=pg_catalog.btrim(coalesce(p_category,''));
  v_description text:=pg_catalog.btrim(coalesce(p_description,''));
  v_currency text:=pg_catalog.upper(pg_catalog.btrim(coalesce(p_currency,'')));
  v_method text:=pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_method,'')));
  v_reference text:=nullif(pg_catalog.btrim(coalesce(p_reference,'')),'');
  v_fingerprint text;
  v_row public.cash_expense_commitments%ROWTYPE;
  v_payload jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to create an operating expense commitment';
  END IF;
  IF p_idempotency_key IS NULL OR p_due_date IS NULL
     OR pg_catalog.char_length(v_category) NOT BETWEEN 2 AND 80
     OR pg_catalog.char_length(v_description) NOT BETWEEN 2 AND 600
     OR (v_reference IS NOT NULL AND pg_catalog.char_length(v_reference)>200)
     OR p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_amount<=0 OR p_amount>=10000000000000000 OR p_amount<>pg_catalog.round(p_amount,2)
     OR v_currency !~ '^[A-Z]{3}$'
     OR v_method NOT IN ('cash','transfer','card','other') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid operating expense commitment payload or exact-cent amount';
  END IF;
  v_payload:=pg_catalog.jsonb_build_object(
    'category',v_category,'description',v_description,'amount',p_amount::text,'currency',v_currency,
    'payment_method',v_method,'reference',v_reference,'due_date',p_due_date::text
  );
  v_fingerprint:=pg_catalog.md5(v_payload::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':cash-expense-commitment:'||p_idempotency_key::text,0));
  SELECT c.* INTO v_row FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_row.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='cash expense commitment idempotency payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,
      'status',v_row.status,'replayed',true);
  END IF;
  INSERT INTO public.cash_expense_commitments(
    organization_id,category,description,amount,currency,payment_method,reference,due_date,
    idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES(
    v_org,v_category,v_description,p_amount,v_currency,v_method,v_reference,p_due_date,
    p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_row;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload
  ) VALUES(
    v_org,v_row.id,'CREATED',v_actor,p_idempotency_key,v_fingerprint,
    pg_catalog.jsonb_build_object('status','pending_approval','due_date',p_due_date::text,'amount',p_amount::text,'currency',v_currency)
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.created','cash_expense_commitment',v_row.id,NULL,
    pg_catalog.jsonb_build_object('status',v_row.status,'amount',v_row.amount::text,'currency',v_currency,'due_date',p_due_date::text));
  RETURN pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,'status',v_row.status,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.record_cash_expense_commitment(uuid,text,text,numeric,text,text,text,date) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cash_expense_commitment(uuid,text,text,numeric,text,text,text,date) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_cash_expense_commitment_evidence(
  p_commitment_id uuid,p_storage_path text,p_file_name text,p_mime_type text,
  p_byte_size bigint,p_content_sha256 text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_commitment public.cash_expense_commitments%ROWTYPE;
  v_object_metadata jsonb;
  v_existing public.cash_expense_commitment_evidence%ROWTYPE;
  v_row public.cash_expense_commitment_evidence%ROWTYPE;
  v_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to attach operating expense evidence';
  END IF;
  SELECT c.* INTO v_commitment FROM public.cash_expense_commitments c
   WHERE c.id=p_commitment_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_commitment.status<>'pending_approval'
     OR v_commitment.created_by_profile_id<>v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only the commitment creator may attach evidence while it awaits approval';
  END IF;
  IF p_file_name IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_file_name)) NOT BETWEEN 1 AND 180
     OR p_file_name ~ '[[:cntrl:]/]' OR pg_catalog.strpos(p_file_name,chr(92))>0
     OR p_mime_type NOT IN ('application/pdf','image/jpeg','image/png','image/webp')
     OR p_byte_size IS NULL OR p_byte_size NOT BETWEEN 1 AND 10485760
     OR p_content_sha256 IS NULL OR p_content_sha256 !~ '^[0-9a-f]{64}$'
     OR p_storage_path IS NULL OR p_storage_path !~ (
       '^'||p_commitment_id::text||'/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$'
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='operating expense evidence metadata or path is invalid';
  END IF;
  IF (p_mime_type='application/pdf' AND p_storage_path !~ '[.]pdf$')
     OR (p_mime_type='image/jpeg' AND p_storage_path !~ '[.]jpg$')
     OR (p_mime_type='image/png' AND p_storage_path !~ '[.]png$')
     OR (p_mime_type='image/webp' AND p_storage_path !~ '[.]webp$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='evidence extension does not match MIME type';
  END IF;
  SELECT o.metadata INTO v_object_metadata FROM storage.objects o
   WHERE o.bucket_id='cash-expense-commitment-evidence' AND o.name=p_storage_path;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='uploaded operating expense evidence object was not found';
  END IF;
  IF coalesce(v_object_metadata->>'size','') !~ '^[0-9]+$'
     OR (v_object_metadata->>'size')::bigint IS DISTINCT FROM p_byte_size
     OR (v_object_metadata->>'size')::bigint NOT BETWEEN 1 AND 10485760
     OR v_object_metadata->>'mimetype' IS DISTINCT FROM p_mime_type THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='uploaded evidence size or MIME metadata does not match the registered object';
  END IF;
  SELECT e.* INTO v_existing FROM public.cash_expense_commitment_evidence e
   WHERE e.organization_id=v_org AND e.storage_path=p_storage_path;
  IF FOUND THEN
    IF v_existing.commitment_id<>p_commitment_id OR v_existing.file_name<>p_file_name
       OR v_existing.mime_type<>p_mime_type OR v_existing.byte_size<>p_byte_size
       OR v_existing.content_sha256<>p_content_sha256 THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='evidence object is already registered with another payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object('id',v_existing.id,'storage_path',v_existing.storage_path,'replayed',true);
  END IF;
  SELECT count(*)::integer INTO v_count FROM public.cash_expense_commitment_evidence e
   WHERE e.organization_id=v_org AND e.commitment_id=p_commitment_id;
  IF v_count>=10 THEN RAISE EXCEPTION USING ERRCODE='54000',MESSAGE='at most ten supporting files may be attached'; END IF;
  INSERT INTO public.cash_expense_commitment_evidence(
    organization_id,commitment_id,storage_path,file_name,mime_type,byte_size,content_sha256,uploaded_by_profile_id
  ) VALUES(v_org,p_commitment_id,p_storage_path,p_file_name,p_mime_type,p_byte_size,p_content_sha256,v_actor)
  RETURNING * INTO v_row;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload
  ) VALUES(
    v_org,p_commitment_id,'EVIDENCE_ATTACHED',v_actor,gen_random_uuid(),
    pg_catalog.md5(pg_catalog.jsonb_build_object('evidence_id',v_row.id,'sha256',v_row.content_sha256)::text),
    pg_catalog.jsonb_build_object('evidence_id',v_row.id,'file_name',v_row.file_name,'mime_type',v_row.mime_type,'byte_size',v_row.byte_size)
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.evidence_attached','cash_expense_commitment',p_commitment_id,NULL,
    pg_catalog.jsonb_build_object('evidence_id',v_row.id,'mime_type',v_row.mime_type,'byte_size',v_row.byte_size,'content_sha256',v_row.content_sha256));
  RETURN pg_catalog.jsonb_build_object('id',v_row.id,'storage_path',v_row.storage_path,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.record_cash_expense_commitment_evidence(uuid,text,text,text,bigint,text) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cash_expense_commitment_evidence(uuid,text,text,text,bigint,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.approve_cash_expense_commitment(
  p_commitment_id uuid,p_reason text,p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_role text;
  v_reason text:=pg_catalog.btrim(coalesce(p_reason,''));
  v_fingerprint text;
  v_row public.cash_expense_commitments%ROWTYPE;
  v_event public.cash_expense_commitment_events%ROWTYPE;
BEGIN
  SELECT p.organization_id,r.role INTO v_org,v_role
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true
    AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='an active finance administrator or manager is required to approve an expense commitment';
  END IF;
  IF p_commitment_id IS NULL OR p_idempotency_key IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment, approval reason and idempotency key are required';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object('action','APPROVE','commitment_id',p_commitment_id,'reason',v_reason)::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':cash-expense-commitment-event:'||p_idempotency_key::text,0));
  SELECT e.* INTO v_event FROM public.cash_expense_commitment_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_event.event_type<>'APPROVED' OR v_event.payload_fingerprint<>v_fingerprint OR v_event.actor_profile_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='expense commitment approval idempotency payload conflict';
    END IF;
    RETURN v_event.event_payload||pg_catalog.jsonb_build_object('replayed',true);
  END IF;
  SELECT c.* INTO v_row FROM public.cash_expense_commitments c
   WHERE c.id=p_commitment_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='expense commitment not found in this organization'; END IF;
  IF v_row.created_by_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='commitment creator cannot approve their own request';
  END IF;
  IF v_row.status<>'pending_approval' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a pending expense commitment can be approved';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e WHERE e.organization_id=v_org AND e.commitment_id=v_row.id) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='an uploaded and registered source document is required before approval';
  END IF;
  UPDATE public.cash_expense_commitments
     SET status='approved',approved_by_profile_id=v_actor,approved_at=statement_timestamp(),
         approval_reason=v_reason,updated_at=statement_timestamp()
   WHERE organization_id=v_org AND id=v_row.id RETURNING * INTO v_row;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload
  ) VALUES(
    v_org,v_row.id,'APPROVED',v_actor,p_idempotency_key,v_fingerprint,
    pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,'status',v_row.status,'approved_at',v_row.approved_at,'replayed',false)
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.approved','cash_expense_commitment',v_row.id,
    pg_catalog.jsonb_build_object('status','pending_approval'),
    pg_catalog.jsonb_build_object('status','approved','reason',v_reason,'evidence_count',(SELECT count(*) FROM public.cash_expense_commitment_evidence e WHERE e.commitment_id=v_row.id)));
  RETURN pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,'status',v_row.status,'approved_at',v_row.approved_at,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.approve_cash_expense_commitment(uuid,text,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.approve_cash_expense_commitment(uuid,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.cancel_cash_expense_commitment(
  p_commitment_id uuid,p_reason text,p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_role text;
  v_reason text:=pg_catalog.btrim(coalesce(p_reason,''));
  v_fingerprint text;
  v_row public.cash_expense_commitments%ROWTYPE;
  v_event public.cash_expense_commitment_events%ROWTYPE;
BEGIN
  SELECT p.organization_id,r.role INTO v_org,v_role
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true
    AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='an active finance administrator or manager is required to cancel an expense commitment';
  END IF;
  IF p_commitment_id IS NULL OR p_idempotency_key IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 5 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment, cancellation reason and idempotency key are required';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object('action','CANCEL','commitment_id',p_commitment_id,'reason',v_reason)::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':cash-expense-commitment-event:'||p_idempotency_key::text,0));
  SELECT e.* INTO v_event FROM public.cash_expense_commitment_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_event.event_type<>'CANCELLED' OR v_event.payload_fingerprint<>v_fingerprint OR v_event.actor_profile_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='expense commitment cancellation idempotency payload conflict';
    END IF;
    RETURN v_event.event_payload||pg_catalog.jsonb_build_object('replayed',true);
  END IF;
  SELECT c.* INTO v_row FROM public.cash_expense_commitments c
   WHERE c.id=p_commitment_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='expense commitment not found in this organization'; END IF;
  IF v_row.status NOT IN ('pending_approval','approved') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='payment-recorded or settled commitments require reconciliation and cannot be cancelled';
  END IF;
  UPDATE public.cash_expense_commitments
     SET status='cancelled',cancelled_by_profile_id=v_actor,cancelled_at=statement_timestamp(),
         cancellation_reason=v_reason,updated_at=statement_timestamp()
   WHERE organization_id=v_org AND id=v_row.id RETURNING * INTO v_row;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload
  ) VALUES(
    v_org,v_row.id,'CANCELLED',v_actor,p_idempotency_key,v_fingerprint,
    pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,'status',v_row.status,'replayed',false)
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.cancelled','cash_expense_commitment',v_row.id,
    pg_catalog.jsonb_build_object('status','pending_or_approved'),
    pg_catalog.jsonb_build_object('status','cancelled','reason',v_reason));
  RETURN pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,'status',v_row.status,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.cancel_cash_expense_commitment(uuid,text,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.cancel_cash_expense_commitment(uuid,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_cash_expense_commitment_payment(
  p_commitment_id uuid,p_payment_date date,p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_fingerprint text;
  v_row public.cash_expense_commitments%ROWTYPE;
  v_event public.cash_expense_commitment_events%ROWTYPE;
  v_expense_result jsonb;
  v_expense_id uuid;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to record an operating commitment payment';
  END IF;
  IF p_commitment_id IS NULL OR p_payment_date IS NULL OR p_payment_date>current_date OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment, non-future payment date and idempotency key are required';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'action','PAYMENT_RECORDED','commitment_id',p_commitment_id,'payment_date',p_payment_date::text
  )::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':cash-expense-commitment-event:'||p_idempotency_key::text,0));
  SELECT e.* INTO v_event FROM public.cash_expense_commitment_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_event.event_type<>'PAYMENT_RECORDED' OR v_event.payload_fingerprint<>v_fingerprint OR v_event.actor_profile_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='expense commitment payment idempotency payload conflict';
    END IF;
    RETURN v_event.event_payload||pg_catalog.jsonb_build_object('replayed',true);
  END IF;
  SELECT c.* INTO v_row FROM public.cash_expense_commitments c
   WHERE c.id=p_commitment_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='expense commitment not found in this organization'; END IF;
  IF v_row.status<>'approved' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only an approved operating expense commitment can record payment';
  END IF;
  IF v_row.approved_by_profile_id=v_actor OR v_row.created_by_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='payment recording must be performed by a person independent from commitment creation and approval';
  END IF;
  IF v_row.currency<>'YER' THEN
    RAISE EXCEPTION USING ERRCODE='0A000',MESSAGE='foreign-currency settlement is unavailable until an approved exact-rate FX accounting policy exists';
  END IF;
  v_expense_result:=public.record_cash_expense(
    p_idempotency_key,v_row.category,v_row.description,v_row.amount,v_row.currency,
    v_row.payment_method,v_row.reference,p_payment_date
  );
  v_expense_id:=nullif(v_expense_result->>'expense_id','')::uuid;
  IF v_expense_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='cash expense source could not be resolved; retry the same idempotency key'; END IF;
  UPDATE public.cash_expense_commitments
     SET status='payment_recorded',payment_cash_expense_id=v_expense_id,
         payment_recorded_by_profile_id=v_actor,payment_recorded_at=statement_timestamp(),
         updated_at=statement_timestamp()
   WHERE organization_id=v_org AND id=v_row.id RETURNING * INTO v_row;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload
  ) VALUES(
    v_org,v_row.id,'PAYMENT_RECORDED',v_actor,p_idempotency_key,v_fingerprint,
    pg_catalog.jsonb_build_object('id',v_row.id,'status',v_row.status,'cash_expense_id',v_expense_id,
      'expense_number',v_expense_result->>'expense_number','payment_date',p_payment_date::text,'replayed',false)
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.payment_recorded','cash_expense_commitment',v_row.id,
    pg_catalog.jsonb_build_object('status','approved'),
    pg_catalog.jsonb_build_object('status','payment_recorded','cash_expense_id',v_expense_id,
      'expense_number',v_expense_result->>'expense_number','payment_date',p_payment_date::text));
  RETURN pg_catalog.jsonb_build_object('id',v_row.id,'status',v_row.status,'cash_expense_id',v_expense_id,
    'expense_number',v_expense_result->>'expense_number','replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.record_cash_expense_commitment_payment(uuid,date,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.record_cash_expense_commitment_payment(uuid,date,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_cash_expense_commitments(p_limit integer DEFAULT 50,p_offset integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_limit integer:=coalesce(p_limit,50);
  v_offset integer:=coalesce(p_offset,0);
  v_items jsonb;
  v_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read operating expense commitments';
  END IF;
  IF v_limit NOT BETWEEN 1 AND 100 OR v_offset NOT BETWEEN 0 AND 100000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid operating expense commitment page bounds';
  END IF;
  SELECT count(*)::integer INTO v_count FROM public.cash_expense_commitments c WHERE c.organization_id=v_org;
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',q.id,'commitment_number',q.commitment_number::text,'category',q.category,'description',q.description,
    'amount',q.amount::text,'currency',q.currency,'payment_method',q.payment_method,'reference',q.reference,
    'due_date',q.due_date::text,'status',q.status,'created_by_profile_id',q.created_by_profile_id,
    'approved_by_profile_id',q.approved_by_profile_id,'approved_at',q.approved_at,'approval_reason',q.approval_reason,
    'cancelled_by_profile_id',q.cancelled_by_profile_id,'cancellation_reason',q.cancellation_reason,
    'payment_cash_expense_id',q.payment_cash_expense_id,'payment_recorded_at',q.payment_recorded_at,
    'settled_at',q.settled_at,'journal_entry_id',q.journal_entry_id,'journal_status',q.journal_status,
    'evidence_count',q.evidence_count
  ) ORDER BY q.due_date,q.created_at,q.id),'[]'::jsonb)
  INTO v_items
  FROM(
    SELECT c.*,
      (SELECT count(*)::integer FROM public.cash_expense_commitment_evidence e
       WHERE e.organization_id=c.organization_id AND e.commitment_id=c.id) AS evidence_count,
      j.journal_entry_id,j.journal_status
    FROM public.cash_expense_commitments c
    LEFT JOIN LATERAL (
      SELECT sp.journal_entry_id,je.status AS journal_status
      FROM public.accounting_source_postings sp
      JOIN public.accounting_journal_entries je ON je.organization_id=sp.organization_id AND je.id=sp.journal_entry_id
      WHERE sp.organization_id=c.organization_id AND sp.source_type='cash_expense'
        AND sp.source_id=c.payment_cash_expense_id AND sp.posting_kind='original'
      ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1
    ) j ON true
    WHERE c.organization_id=v_org
    ORDER BY c.due_date,c.created_at,c.id LIMIT v_limit OFFSET v_offset
  ) q;
  RETURN pg_catalog.jsonb_build_object('items',v_items,'total_count',v_count,'has_more',(v_offset+pg_catalog.jsonb_array_length(v_items))<v_count,'limit',v_limit,'offset',v_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_cash_expense_commitments(integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_cash_expense_commitments(integer,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.sync_cash_expense_commitment_after_journal_post()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_source_id uuid;
  v_link public.accounting_source_postings%ROWTYPE;
  v_commitment public.cash_expense_commitments%ROWTYPE;
  v_expense public.cash_expenses%ROWTYPE;
  v_actor uuid:=NEW.posted_by_profile_id;
  v_snapshot jsonb;
BEGIN
  IF OLD.status IS DISTINCT FROM 'draft' OR NEW.status IS DISTINCT FROM 'posted'
     OR NEW.source_type IS DISTINCT FROM 'cash_expense' THEN RETURN NEW; END IF;
  SELECT sp.* INTO v_link FROM public.accounting_source_postings sp
   WHERE sp.organization_id=NEW.organization_id AND sp.journal_entry_id=NEW.id
     AND sp.source_type='cash_expense' AND sp.posting_kind='original' FOR UPDATE;
  IF NOT FOUND THEN RETURN NEW; END IF;
  SELECT c.* INTO v_commitment FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_link.organization_id AND c.payment_cash_expense_id=v_link.source_id
     AND c.status='payment_recorded' FOR UPDATE;
  IF NOT FOUND THEN RETURN NEW; END IF;
  SELECT e.* INTO v_expense FROM public.cash_expenses e
   WHERE e.organization_id=v_link.organization_id AND e.id=v_link.source_id;
  IF v_expense.id IS NULL OR v_expense.status IS DISTINCT FROM 'posted'
     OR v_expense.amount IS DISTINCT FROM v_commitment.amount
     OR v_expense.currency IS DISTINCT FROM v_commitment.currency
     OR v_link.source_amount IS DISTINCT FROM v_commitment.amount
     OR v_link.source_currency IS DISTINCT FROM v_commitment.currency
     OR NEW.source_reference IS DISTINCT FROM v_expense.id::text
     OR NEW.entry_date IS DISTINCT FROM v_expense.expense_date THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='posted cash-expense journal does not exactly reconcile to the approved commitment';
  END IF;
  IF v_actor IS NULL OR v_actor=v_commitment.payment_recorded_by_profile_id
     OR v_actor=NEW.created_by_profile_id THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='settlement requires a journal poster independent from the payment recorder and journal creator';
  END IF;
  UPDATE public.cash_expense_commitments
     SET status='settled',settled_by_profile_id=v_actor,settled_at=statement_timestamp(),
         updated_at=statement_timestamp()
   WHERE organization_id=v_link.organization_id AND id=v_commitment.id
   RETURNING pg_catalog.jsonb_build_object('id',id,'status',status,'cash_expense_id',payment_cash_expense_id,
      'journal_entry_id',NEW.id,'settled_at',settled_at) INTO v_snapshot;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload
  ) VALUES(
    v_link.organization_id,v_commitment.id,'SETTLED',v_actor,gen_random_uuid(),
    pg_catalog.md5(pg_catalog.jsonb_build_object('journal_entry_id',NEW.id,'cash_expense_id',v_link.source_id)::text),v_snapshot
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_link.organization_id,v_actor,'finance.cash_expense_commitment.settled','cash_expense_commitment',v_commitment.id,
    pg_catalog.jsonb_build_object('status','payment_recorded','cash_expense_id',v_link.source_id),
    v_snapshot||pg_catalog.jsonb_build_object('status','settled'));
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.sync_cash_expense_commitment_after_journal_post() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS cash_expense_commitment_settlement_after_journal_post ON public.accounting_journal_entries;
CREATE TRIGGER cash_expense_commitment_settlement_after_journal_post
AFTER UPDATE OF status ON public.accounting_journal_entries
FOR EACH ROW WHEN(OLD.status='draft' AND NEW.status='posted' AND NEW.source_type='cash_expense')
EXECUTE FUNCTION public.sync_cash_expense_commitment_after_journal_post();
CREATE OR REPLACE FUNCTION public.fetch_cash_expense_commitment_cashflow_schedule(
  p_from date,p_to date,p_as_of timestamptz,p_currency text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_role text;
  v_currency text:=nullif(pg_catalog.upper(pg_catalog.btrim(coalesce(p_currency,''))),'');
  v_today date;
  v_now timestamptz:=statement_timestamp();
  v_pending integer:=0;
  v_overdue integer:=0;
  v_payment_pending integer:=0;
  v_missing_evidence integer:=0;
  v_changed_after_asof integer:=0;
  v_entries jsonb:='[]'::jsonb;
  v_evidence jsonb:='[]'::jsonb;
  v_period jsonb;
BEGIN
  SELECT p.organization_id,r.role INTO v_org,v_role
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true
    AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance administrator or manager permission required for operating expense cashflow';
  END IF;
  v_today:=(p_as_of AT TIME ZONE 'UTC')::date;
  IF p_from IS NULL OR p_to IS NULL OR p_as_of IS NULL OR p_from>p_to
     OR p_from<v_today OR p_to>v_today+90
     OR p_as_of<v_now-interval '5 minutes' OR p_as_of>v_now+interval '1 minute'
     OR (v_currency IS NOT NULL AND v_currency !~ '^[A-Z]{3}$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='operating expense cashflow period, currency or as-of snapshot is invalid';
  END IF;
  v_period:=pg_catalog.jsonb_build_object('from',p_from::text,'to',p_to::text);

  SELECT count(*)::integer INTO v_pending FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.status='pending_approval' AND c.due_date<=p_to AND c.created_at<=p_as_of
     AND (v_currency IS NULL OR c.currency=v_currency);
  SELECT count(*)::integer INTO v_overdue FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.status='approved' AND c.due_date<p_from AND c.created_at<=p_as_of
     AND (v_currency IS NULL OR c.currency=v_currency);
  SELECT count(*)::integer INTO v_payment_pending FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.status='payment_recorded' AND c.due_date<=p_to AND c.created_at<=p_as_of
     AND (v_currency IS NULL OR c.currency=v_currency);
  SELECT count(*)::integer INTO v_missing_evidence FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.status='approved' AND c.due_date BETWEEN p_from AND p_to
     AND c.created_at<=p_as_of AND (v_currency IS NULL OR c.currency=v_currency)
     AND NOT EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e
       WHERE e.organization_id=c.organization_id AND e.commitment_id=c.id AND e.created_at<=p_as_of);

  SELECT count(*)::integer INTO v_changed_after_asof
    FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.due_date<=p_to
     AND (v_currency IS NULL OR c.currency=v_currency)
     AND (c.created_at>p_as_of OR c.updated_at>p_as_of);

  WITH approved AS (
    SELECT c.* FROM public.cash_expense_commitments c
    WHERE c.organization_id=v_org AND c.status='approved' AND c.due_date BETWEEN p_from AND p_to
      AND (v_currency IS NULL OR c.currency=v_currency)
      AND c.created_at<=p_as_of
      AND EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e
        WHERE e.organization_id=c.organization_id AND e.commitment_id=c.id AND e.created_at<=p_as_of)
  ), positions AS (
    SELECT a.id,a.commitment_number,a.category,a.currency,a.due_date,a.created_at,a.amount,
      (SELECT array_agg(e.id::text ORDER BY e.id)
       FROM public.cash_expense_commitment_evidence e
       WHERE e.organization_id=a.organization_id AND e.commitment_id=a.id) AS evidence_ids
    FROM approved a
  )
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id','cash-expense-commitment-outflow:'||p.id::text,
    'direction','OUTFLOW','dueDate',p.due_date::text,
    'amount',pg_catalog.jsonb_build_object(
      'id','metric:cash-expense-commitment:'||p.id::text,
      'key','cashflow.operating_expense_commitment',
      'value',p.amount::text,'unit','CURRENCY','currency',p.currency,
      'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','asOf',p_as_of,
      'lineage',pg_catalog.jsonb_build_object(
        'evidenceIds',pg_catalog.to_jsonb(ARRAY['cash-expense-commitment:'||p.id::text]||
          ARRAY(SELECT 'cash-expense-commitment-evidence:'||u.evidence_id FROM pg_catalog.unnest(p.evidence_ids) AS u(evidence_id))),
        'formulaId','nasr1.approved-operating-expense-commitment','formulaVersion','1'
      )
    )
  ) ORDER BY p.due_date,p.id),'[]'::jsonb)
  INTO v_entries FROM positions p;

  WITH approved AS (
    SELECT c.* FROM public.cash_expense_commitments c
    WHERE c.organization_id=v_org AND c.status='approved' AND c.due_date BETWEEN p_from AND p_to
      AND (v_currency IS NULL OR c.currency=v_currency)
      AND c.created_at<=p_as_of
      AND EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e
        WHERE e.organization_id=c.organization_id AND e.commitment_id=c.id AND e.created_at<=p_as_of)
  ), commitment_records AS (
    SELECT
      'cash-expense-commitment:'||c.id::text AS id,
      pg_catalog.jsonb_build_object(
        'id','cash-expense-commitment:'||c.id::text,
        'source',pg_catalog.jsonb_build_object('kind','TABLE','name','cash_expense_commitments','recordId',c.id::text),
        'sourceTimestamp',c.created_at,'asOf',p_as_of,'period',v_period,'currency',c.currency,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      ) AS payload
    FROM approved c
    UNION ALL
    SELECT
      'cash-expense-commitment-evidence:'||e.id::text,
      pg_catalog.jsonb_build_object(
        'id','cash-expense-commitment-evidence:'||e.id::text,
        'source',pg_catalog.jsonb_build_object('kind','TABLE','name','cash_expense_commitment_evidence','recordId',e.id::text),
        'sourceTimestamp',e.created_at,'asOf',p_as_of,'period',v_period,'currency',c.currency,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      )
    FROM approved c JOIN public.cash_expense_commitment_evidence e
      ON e.organization_id=c.organization_id AND e.commitment_id=c.id
  )
  SELECT coalesce(pg_catalog.jsonb_agg(payload ORDER BY id),'[]'::jsonb)
    INTO v_evidence FROM commitment_records;

  RETURN pg_catalog.jsonb_build_object(
    'status',CASE WHEN v_pending=0 AND v_overdue=0 AND v_payment_pending=0 AND v_missing_evidence=0 AND v_changed_after_asof=0 THEN 'OK' ELSE 'PARTIAL' END,
    'completeness',CASE WHEN v_pending=0 AND v_overdue=0 AND v_payment_pending=0 AND v_missing_evidence=0 AND v_changed_after_asof=0 THEN 'COMPLETE' ELSE 'PARTIAL' END,
    'quality',CASE WHEN v_pending=0 AND v_overdue=0 AND v_payment_pending=0 AND v_missing_evidence=0 AND v_changed_after_asof=0 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
    'asOf',p_as_of,'period',v_period,'currency',v_currency,'sideEffects','NONE',
    'entries',v_entries,'evidenceRecords',v_evidence,
    'pendingApprovalCount',v_pending,'overdueApprovedCount',v_overdue,
    'paymentAwaitingJournalCount',v_payment_pending,'missingEvidenceCount',v_missing_evidence,
    'changedAfterAsOfCount',v_changed_after_asof,
    'warnings',CASE
      WHEN v_pending>0 AND v_overdue>0 AND v_payment_pending>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: commitments await approval, overdue approved commitments exist, and recorded payments await posted journals.'
      )
      WHEN v_pending>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: one or more due commitments await independent approval and are not included as verified outflows.'
      )
      WHEN v_overdue>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: overdue approved commitments fall before the forecast window and are not assigned fabricated future dates.'
      )
      WHEN v_payment_pending>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: cash-expense payment sources exist but their original accounting journals are not yet posted; projected cash remains withheld.'
      )
      WHEN v_missing_evidence>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: an approved commitment has no registered source evidence.'
      )
      WHEN v_changed_after_asof>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: one or more commitment records changed after this snapshot timestamp; refresh the schedule before relying on its totals.'
      )
      ELSE '[]'::jsonb
    END
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_cash_expense_commitment_cashflow_schedule(date,date,timestamptz,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_cash_expense_commitment_cashflow_schedule(date,date,timestamptz,text) TO authenticated;
COMMENT ON TABLE public.cash_expense_commitments IS
  'Source-document-backed upcoming operating expenses. Maker/checker approval is required before inclusion in cashflow; actual payment remains unresolved until its cash-expense journal is posted.';
COMMENT ON FUNCTION public.fetch_cash_expense_commitment_cashflow_schedule(date,date,timestamptz,text) IS
  'Tenant-scoped, exact-cent forward outflows from independently approved, source-attached operating expense commitments. Pending approval, overdue and payment-awaiting-journal states force PARTIAL completeness.';

-- SOURCE: 20261117163000_cash_expense_commitment_asof_evidence.sql
CREATE OR REPLACE FUNCTION public.fetch_cash_expense_commitment_cashflow_schedule(
  p_from date,p_to date,p_as_of timestamptz,p_currency text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_role text;
  v_currency text:=nullif(pg_catalog.upper(pg_catalog.btrim(coalesce(p_currency,''))),'');
  v_today date;
  v_now timestamptz:=statement_timestamp();
  v_pending integer:=0;
  v_overdue integer:=0;
  v_payment_pending integer:=0;
  v_missing_evidence integer:=0;
  v_changed_after_asof integer:=0;
  v_entries jsonb:='[]'::jsonb;
  v_evidence jsonb:='[]'::jsonb;
  v_period jsonb;
BEGIN
  SELECT p.organization_id,r.role INTO v_org,v_role
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true
    AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance administrator or manager permission required for operating expense cashflow';
  END IF;
  v_today:=(p_as_of AT TIME ZONE 'UTC')::date;
  IF p_from IS NULL OR p_to IS NULL OR p_as_of IS NULL OR p_from>p_to
     OR p_from<v_today OR p_to>v_today+90
     OR p_as_of<v_now-interval '5 minutes' OR p_as_of>v_now+interval '1 minute'
     OR (v_currency IS NOT NULL AND v_currency !~ '^[A-Z]{3}$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='operating expense cashflow period, currency or as-of snapshot is invalid';
  END IF;
  v_period:=pg_catalog.jsonb_build_object('from',p_from::text,'to',p_to::text);

  SELECT count(*)::integer INTO v_pending FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.status='pending_approval' AND c.due_date<=p_to AND c.created_at<=p_as_of AND c.updated_at<=p_as_of
     AND (v_currency IS NULL OR c.currency=v_currency);
  SELECT count(*)::integer INTO v_overdue FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.status='approved' AND c.due_date<p_from AND c.created_at<=p_as_of AND c.updated_at<=p_as_of
     AND (v_currency IS NULL OR c.currency=v_currency);
  SELECT count(*)::integer INTO v_payment_pending FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.status='payment_recorded' AND c.due_date<=p_to AND c.created_at<=p_as_of AND c.updated_at<=p_as_of
     AND (v_currency IS NULL OR c.currency=v_currency);
  SELECT count(*)::integer INTO v_missing_evidence FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.status='approved' AND c.due_date BETWEEN p_from AND p_to
     AND c.created_at<=p_as_of AND c.updated_at<=p_as_of AND (v_currency IS NULL OR c.currency=v_currency)
     AND NOT EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e
       WHERE e.organization_id=c.organization_id AND e.commitment_id=c.id AND e.created_at<=p_as_of);

  SELECT count(*)::integer INTO v_changed_after_asof
    FROM public.cash_expense_commitments c
   WHERE c.organization_id=v_org AND c.due_date<=p_to
     AND (v_currency IS NULL OR c.currency=v_currency)
     AND (c.created_at>p_as_of OR c.updated_at>p_as_of
       OR EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence future_evidence
         WHERE future_evidence.organization_id=c.organization_id
           AND future_evidence.commitment_id=c.id AND future_evidence.created_at>p_as_of));

  WITH approved AS (
    SELECT c.* FROM public.cash_expense_commitments c
    WHERE c.organization_id=v_org AND c.status='approved' AND c.due_date BETWEEN p_from AND p_to
      AND (v_currency IS NULL OR c.currency=v_currency)
      AND c.created_at<=p_as_of AND c.updated_at<=p_as_of
      AND EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e
        WHERE e.organization_id=c.organization_id AND e.commitment_id=c.id AND e.created_at<=p_as_of)
  ), positions AS (
    SELECT a.id,a.commitment_number,a.category,a.currency,a.due_date,a.created_at,a.amount,
      (SELECT array_agg(e.id::text ORDER BY e.id)
       FROM public.cash_expense_commitment_evidence e
       WHERE e.organization_id=a.organization_id AND e.commitment_id=a.id AND e.created_at<=p_as_of) AS evidence_ids
    FROM approved a
  )
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id','cash-expense-commitment-outflow:'||p.id::text,
    'direction','OUTFLOW','dueDate',p.due_date::text,
    'amount',pg_catalog.jsonb_build_object(
      'id','metric:cash-expense-commitment:'||p.id::text,
      'key','cashflow.operating_expense_commitment',
      'value',p.amount::text,'unit','CURRENCY','currency',p.currency,
      'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','asOf',p_as_of,
      'lineage',pg_catalog.jsonb_build_object(
        'evidenceIds',pg_catalog.to_jsonb(ARRAY['cash-expense-commitment:'||p.id::text]||
          ARRAY(SELECT 'cash-expense-commitment-evidence:'||u.evidence_id FROM pg_catalog.unnest(p.evidence_ids) AS u(evidence_id))),
        'formulaId','nasr1.approved-operating-expense-commitment','formulaVersion','1'
      )
    )
  ) ORDER BY p.due_date,p.id),'[]'::jsonb)
  INTO v_entries FROM positions p;

  WITH approved AS (
    SELECT c.* FROM public.cash_expense_commitments c
    WHERE c.organization_id=v_org AND c.status='approved' AND c.due_date BETWEEN p_from AND p_to
      AND (v_currency IS NULL OR c.currency=v_currency)
      AND c.created_at<=p_as_of AND c.updated_at<=p_as_of
      AND EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e
        WHERE e.organization_id=c.organization_id AND e.commitment_id=c.id AND e.created_at<=p_as_of)
  ), commitment_records AS (
    SELECT
      'cash-expense-commitment:'||c.id::text AS id,
      pg_catalog.jsonb_build_object(
        'id','cash-expense-commitment:'||c.id::text,
        'source',pg_catalog.jsonb_build_object('kind','TABLE','name','cash_expense_commitments','recordId',c.id::text),
        'sourceTimestamp',c.created_at,'asOf',p_as_of,'period',v_period,'currency',c.currency,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      ) AS payload
    FROM approved c
    UNION ALL
    SELECT
      'cash-expense-commitment-evidence:'||e.id::text,
      pg_catalog.jsonb_build_object(
        'id','cash-expense-commitment-evidence:'||e.id::text,
        'source',pg_catalog.jsonb_build_object('kind','TABLE','name','cash_expense_commitment_evidence','recordId',e.id::text),
        'sourceTimestamp',e.created_at,'asOf',p_as_of,'period',v_period,'currency',c.currency,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      )
    FROM approved c JOIN public.cash_expense_commitment_evidence e
      ON e.organization_id=c.organization_id AND e.commitment_id=c.id AND e.created_at<=p_as_of
  )
  SELECT coalesce(pg_catalog.jsonb_agg(payload ORDER BY id),'[]'::jsonb)
    INTO v_evidence FROM commitment_records;

  RETURN pg_catalog.jsonb_build_object(
    'status',CASE WHEN v_pending=0 AND v_overdue=0 AND v_payment_pending=0 AND v_missing_evidence=0 AND v_changed_after_asof=0 THEN 'OK' ELSE 'PARTIAL' END,
    'completeness',CASE WHEN v_pending=0 AND v_overdue=0 AND v_payment_pending=0 AND v_missing_evidence=0 AND v_changed_after_asof=0 THEN 'COMPLETE' ELSE 'PARTIAL' END,
    'quality',CASE WHEN v_pending=0 AND v_overdue=0 AND v_payment_pending=0 AND v_missing_evidence=0 AND v_changed_after_asof=0 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
    'asOf',p_as_of,'period',v_period,'currency',v_currency,'sideEffects','NONE',
    'entries',v_entries,'evidenceRecords',v_evidence,
    'pendingApprovalCount',v_pending,'overdueApprovedCount',v_overdue,
    'paymentAwaitingJournalCount',v_payment_pending,'missingEvidenceCount',v_missing_evidence,
    'changedAfterAsOfCount',v_changed_after_asof,
    'warnings',CASE
      WHEN v_pending>0 AND v_overdue>0 AND v_payment_pending>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: commitments await approval, overdue approved commitments exist, and recorded payments await posted journals.'
      )
      WHEN v_pending>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: one or more due commitments await independent approval and are not included as verified outflows.'
      )
      WHEN v_overdue>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: overdue approved commitments fall before the forecast window and are not assigned fabricated future dates.'
      )
      WHEN v_payment_pending>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: cash-expense payment sources exist but their original accounting journals are not yet posted; projected cash remains withheld.'
      )
      WHEN v_missing_evidence>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: an approved commitment has no registered source evidence.'
      )
      WHEN v_changed_after_asof>0 THEN pg_catalog.jsonb_build_array(
        'Operating expense coverage is partial: one or more commitment records changed after this snapshot timestamp; refresh the schedule before relying on its totals.'
      )
      ELSE '[]'::jsonb
    END
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_cash_expense_commitment_cashflow_schedule(date,date,timestamptz,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_cash_expense_commitment_cashflow_schedule(date,date,timestamptz,text) TO authenticated;
COMMENT ON COLUMN public.cash_expense_commitment_evidence.content_sha256 IS
  'SHA-256 computed by the browser and supplied as evidence metadata. The database verifies upload metadata and format but does not re-hash stored object bytes; this value is not a server-verified content digest.';
COMMENT ON FUNCTION public.fetch_cash_expense_commitment_cashflow_schedule(date,date,timestamptz,text) IS
  'Tenant-scoped and currency-isolated forward outflows; only commitments and evidence created/updated at or before p_as_of are included. Any post-as-of commitment/evidence change forces PARTIAL completeness and withholds closing cash.';

-- SOURCE: 20261117170000_claim_evidence_drilldown.sql
CREATE OR REPLACE FUNCTION public.fetch_claim_evidence_drilldown(
  p_source_name text,
  p_record_id uuid,
  p_period_from date DEFAULT NULL,
  p_period_to date DEFAULT NULL,
  p_as_of timestamptz DEFAULT NULL,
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
  v_role text;
  v_rows jsonb := '[]'::jsonb;
  v_has_more boolean := false;
  v_count integer := 0;
  v_now timestamptz := statement_timestamp();
  v_period jsonb;
BEGIN
  SELECT p.organization_id, r.role
    INTO v_org, v_role
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id = p.id
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true
     AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance administrator or manager permission required for claim evidence';
  END IF;

  IF p_source_name IS NULL OR pg_catalog.char_length(p_source_name) NOT BETWEEN 1 AND 100
     OR p_record_id IS NULL OR p_as_of IS NULL
     OR p_as_of > v_now + interval '1 minute'
     OR p_as_of < v_now - interval '365 days'
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000
     OR ((p_period_from IS NULL) <> (p_period_to IS NULL))
     OR (p_period_from IS NOT NULL AND (
       p_period_from > p_period_to OR p_period_to - p_period_from > 365
     )) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid claim evidence drill-down source, period, as-of or page offset';
  END IF;

  IF p_period_from IS NOT NULL THEN
    v_period := pg_catalog.jsonb_build_object('from',p_period_from::text,'to',p_period_to::text);
  END IF;

  IF p_source_name NOT IN (
    'customer_invoices',
    'customer_payments',
    'inventory.current_balances',
    'inventory.movement_history',
    'orders.completed_sales_quantity',
    'purchase_receipt_items',
    'purchase_supplier_invoices',
    'purchase_supplier_invoice_due_dates',
    'supplier_payment_open_receipts',
    'cash_expense_commitments',
    'cash_expense_commitment_evidence',
    'finance_cash_account_evidence',
    'finance_cash_opening_balance_reviews'
  ) THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','UNSUPPORTED',
      'sourceName',p_source_name,
      'asOf',p_as_of,
      'period',v_period,
      'rows','[]'::jsonb,
      'hasMore',false,
      'nextOffset',NULL,
      'authorization',pg_catalog.jsonb_build_object(
        'tenantScope','SERVER_RESOLVED_AUTHENTICATED_TENANT',
        'effectiveRole',v_role
      ),
      'sideEffects','NONE'
    );
  END IF;

  IF p_source_name = 'customer_invoices' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'invoiceStatus',i.status,
          'issuedAt',i.issued_at,
          'dueAt',i.due_at,
          'totalAmount',i.total_amount::text,
          'currency',i.currency
        ) AS payload, i.issued_at AS sort_at
        FROM public.customer_invoices i
        WHERE i.id=p_record_id
          AND i.organization_id=v_org
          AND i.issued_at<=p_as_of
          AND (p_period_from IS NULL OR i.issued_at::date BETWEEN p_period_from AND p_period_to)
        ORDER BY i.issued_at DESC,i.id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'customer_payments' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'paidAt',p.paid_at,
          'amount',p.amount::text,
          'currency',i.currency
        ) AS payload, p.paid_at AS sort_at
        FROM public.customer_payments p
        JOIN public.customer_invoices i
          ON i.id=p.invoice_id AND i.organization_id=p.organization_id
        WHERE p.id=p_record_id
          AND p.organization_id=v_org
          AND p.paid_at<=p_as_of
          AND (p_period_from IS NULL OR p.paid_at::date BETWEEN p_period_from AND p_period_to)
        ORDER BY p.paid_at DESC,p.id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'inventory.current_balances' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'quantityAvailable',pg_catalog.sum(ib.quantity_available)::text,
          'reorderPoint',pg_catalog.sum(ib.reorder_point)::text,
          'unit',p.unit,
          'warehouseCount',pg_catalog.count(*)::integer,
          'lastUpdatedAt',pg_catalog.max(ib.updated_at)
        ) AS payload
        FROM public.inventory_balances ib
        JOIN public.warehouses w
          ON w.id=ib.warehouse_id AND w.organization_id=v_org
        JOIN public.products p
          ON p.id=ib.product_id AND p.organization_id=v_org
        WHERE ib.product_id=p_record_id
          AND ib.updated_at<=p_as_of
        GROUP BY p.unit
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'inventory.movement_history' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'movementType',m.movement_type,
          'quantity',m.quantity::text,
          'balanceAfter',m.balance_after::text,
          'occurredAt',m.created_at
        ) AS payload, m.created_at AS sort_at
        FROM public.inventory_movements m
        JOIN public.warehouses w
          ON w.id=m.warehouse_id AND w.organization_id=v_org
        JOIN public.products p
          ON p.id=m.product_id AND p.organization_id=v_org
        WHERE m.product_id=p_record_id
          AND m.created_at<=p_as_of
          AND (p_period_from IS NULL OR m.created_at::date BETWEEN p_period_from AND p_period_to)
        ORDER BY m.created_at DESC,m.id DESC
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'orders.completed_sales_quantity' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'quantity',oi.quantity::text,
          'orderStatus',o.status,
          'occurredAt',o.created_at
        ) AS payload, o.created_at AS sort_at
        FROM public.order_items oi
        JOIN public.orders o ON o.id=oi.order_id
        WHERE oi.product_id=p_record_id
          AND o.organization_id=v_org
          AND o.status IN ('delivered','invoiced')
          AND o.created_at<=p_as_of
          AND o.updated_at<=p_as_of
          AND (p_period_from IS NULL OR o.created_at::date BETWEEN p_period_from AND p_period_to)
        ORDER BY o.created_at DESC,o.id DESC
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'purchase_receipt_items' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'receiptNumber',r.receipt_number,
          'receivedAt',r.received_at,
          'quantityReceived',ri.quantity_received::text,
          'unit',poi.unit_snapshot,
          'batchNumber',ri.batch_number,
          'expiryDate',ri.expiry_date
        ) AS payload, r.received_at AS sort_at
        FROM public.purchase_receipt_items ri
        JOIN public.purchase_receipts r
          ON r.id=ri.receipt_id AND r.organization_id=ri.organization_id
        JOIN public.purchase_order_items poi
          ON poi.id=ri.purchase_order_item_id AND poi.organization_id=ri.organization_id
        JOIN public.purchase_orders po
          ON po.id=r.purchase_order_id AND po.organization_id=r.organization_id
        WHERE ri.id=p_record_id
          AND ri.organization_id=v_org
          AND r.received_at<=p_as_of
          AND (p_period_from IS NULL OR r.received_at::date BETWEEN p_period_from AND p_period_to)
        ORDER BY r.received_at DESC,ri.id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'purchase_supplier_invoice_due_dates' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'supplierInvoiceNumber',i.supplier_invoice_number,
          'invoiceDate',i.invoice_date,
          'currency',i.currency,
          'invoiceTotalAmount',i.invoice_total_amount::text,
          'matchStatus',i.match_status,
          'dueDate',d.due_date,
          'recordedAt',d.recorded_at
        ) AS payload, d.recorded_at AS sort_at
        FROM public.purchase_supplier_invoice_due_dates d
        JOIN public.purchase_supplier_invoices i
          ON i.id=d.invoice_id AND i.organization_id=d.organization_id
        WHERE d.id=p_record_id
          AND d.organization_id=v_org
          AND d.recorded_at<=p_as_of
          AND (p_period_from IS NULL OR d.due_date BETWEEN p_period_from AND p_period_to)
        ORDER BY d.recorded_at DESC,d.id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'purchase_supplier_invoices' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'supplierInvoiceNumber',i.supplier_invoice_number,
          'invoiceDate',i.invoice_date,
          'currency',i.currency,
          'invoiceTotalAmount',i.invoice_total_amount::text,
          'matchStatus',i.match_status,
          'createdAt',i.created_at
        ) AS payload, i.created_at AS sort_at
        FROM public.purchase_supplier_invoices i
        WHERE i.id=p_record_id
          AND i.organization_id=v_org
          AND i.created_at<=p_as_of
          AND (p_period_from IS NULL OR i.invoice_date BETWEEN p_period_from AND p_period_to)
        ORDER BY i.created_at DESC,i.id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'supplier_payment_open_receipts' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'receiptNumber',r.receipt_number,
          'receiptDate',r.receipt_date,
          'outstandingPayable',r.outstanding_payable::text,
          'currency',r.currency
        ) AS payload, r.receipt_date::timestamptz AS sort_at
        FROM public.supplier_payment_open_receipts(v_org,NULL,NULL) r
        WHERE r.receipt_id=p_record_id
          AND (p_period_from IS NULL OR r.receipt_date BETWEEN p_period_from AND p_period_to)
        ORDER BY r.receipt_date DESC,r.receipt_id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'cash_expense_commitments' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'category',c.category,
          'description',c.description,
          'amount',c.amount::text,
          'currency',c.currency,
          'paymentMethod',c.payment_method,
          'dueDate',c.due_date,
          'status',c.status,
          'createdAt',c.created_at,
          'approvedAt',c.approved_at,
          'approvalReason',c.approval_reason,
          'paymentRecordedAt',c.payment_recorded_at,
          'settledAt',c.settled_at
        ) AS payload, c.created_at AS sort_at
        FROM public.cash_expense_commitments c
        WHERE c.id=p_record_id
          AND c.organization_id=v_org
          AND c.created_at<=p_as_of
          AND c.updated_at<=p_as_of
          AND (p_period_from IS NULL OR c.due_date BETWEEN p_period_from AND p_period_to)
        ORDER BY c.created_at DESC,c.id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'cash_expense_commitment_evidence' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'fileName',e.file_name,
          'mimeType',e.mime_type,
          'byteSize',e.byte_size::text,
          'contentSha256',e.content_sha256,
          'createdAt',e.created_at
        ) AS payload, e.created_at AS sort_at
        FROM public.cash_expense_commitment_evidence e
        WHERE e.id=p_record_id
          AND e.organization_id=v_org
          AND e.created_at<=p_as_of
        ORDER BY e.created_at DESC,e.id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'finance_cash_account_evidence' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'evidenceKind',e.evidence_kind,
          'fileName',e.file_name,
          'mimeType',e.mime_type,
          'byteSize',e.byte_size::text,
          'contentSha256',e.content_sha256,
          'createdAt',e.created_at
        ) AS payload, e.created_at AS sort_at
        FROM public.finance_cash_account_evidence e
        WHERE e.id=p_record_id
          AND e.organization_id=v_org
          AND e.created_at<=p_as_of
        ORDER BY e.created_at DESC,e.id
        LIMIT 51 OFFSET p_offset
      ) q;

  ELSIF p_source_name = 'finance_cash_opening_balance_reviews' THEN
    SELECT coalesce(pg_catalog.jsonb_agg(q.payload ORDER BY q.sort_at DESC),'[]'::jsonb)
      INTO v_rows
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'asOfDate',p.as_of_date,
          'openingBalance',p.opening_balance::text,
          'currency',p.currency,
          'decision',r.decision,
          'reviewReason',r.reason,
          'postedGlBalance',r.posted_gl_balance::text,
          'postedGlLineCount',r.posted_gl_line_count,
          'reviewedAt',r.reviewed_at
        ) AS payload, r.reviewed_at AS sort_at
        FROM public.finance_cash_opening_balance_proposals p
        JOIN public.finance_cash_opening_balance_reviews r
          ON r.organization_id=p.organization_id AND r.proposal_id=p.id
        WHERE p.id=p_record_id
          AND p.organization_id=v_org
          AND p.created_at<=p_as_of
          AND r.reviewed_at<=p_as_of
        ORDER BY r.reviewed_at DESC,p.id
        LIMIT 51 OFFSET p_offset
      ) q;
  END IF;

  v_count := pg_catalog.jsonb_array_length(v_rows);
  v_has_more := v_count > 50 AND p_offset < 10000;
  IF v_count > 50 THEN
    SELECT coalesce(pg_catalog.jsonb_agg(item.value ORDER BY item.ordinality),'[]'::jsonb)
      INTO v_rows
      FROM pg_catalog.jsonb_array_elements(v_rows) WITH ORDINALITY AS item(value,ordinality)
     WHERE item.ordinality <= 50;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'status',CASE WHEN pg_catalog.jsonb_array_length(v_rows)>0 THEN 'OK' ELSE 'NOT_FOUND' END,
    'sourceName',p_source_name,
    'asOf',p_as_of,
    'period',v_period,
    'rows',v_rows,
    'hasMore',v_has_more,
    'nextOffset',CASE WHEN v_has_more THEN p_offset+50 ELSE NULL END,
    'authorization',pg_catalog.jsonb_build_object(
      'tenantScope','SERVER_RESOLVED_AUTHENTICATED_TENANT',
      'effectiveRole',v_role
    ),
    'sideEffects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_claim_evidence_drilldown(text,uuid,date,date,timestamptz,integer)
  FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.fetch_claim_evidence_drilldown(text,uuid,date,date,timestamptz,integer)
  TO authenticated;

-- SOURCE: 20261117171000_cash_expense_commitment_rejection_and_due_date_guard.sql
ALTER TABLE public.cash_expense_commitments
  ADD COLUMN rejected_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  ADD COLUMN rejected_at timestamptz,
  ADD COLUMN rejection_reason text;
ALTER TABLE public.cash_expense_commitments
  DROP CONSTRAINT IF EXISTS cash_expense_commitments_status_check,
  DROP CONSTRAINT IF EXISTS cash_expense_commitments_check;
ALTER TABLE public.cash_expense_commitments
  ADD CONSTRAINT cash_expense_commitments_lifecycle_check CHECK (
    (status='pending_approval'
      AND approved_by_profile_id IS NULL AND approved_at IS NULL AND approval_reason IS NULL
      AND rejected_by_profile_id IS NULL AND rejected_at IS NULL AND rejection_reason IS NULL
      AND cancelled_by_profile_id IS NULL AND cancelled_at IS NULL AND cancellation_reason IS NULL
      AND payment_cash_expense_id IS NULL AND payment_recorded_by_profile_id IS NULL AND payment_recorded_at IS NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL)
    OR
    (status='approved'
      AND approved_by_profile_id IS NOT NULL AND approved_at IS NOT NULL
      AND char_length(btrim(coalesce(approval_reason,''))) BETWEEN 3 AND 500
      AND rejected_by_profile_id IS NULL AND rejected_at IS NULL AND rejection_reason IS NULL
      AND cancelled_by_profile_id IS NULL AND cancelled_at IS NULL AND cancellation_reason IS NULL
      AND payment_cash_expense_id IS NULL AND payment_recorded_by_profile_id IS NULL AND payment_recorded_at IS NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL)
    OR
    (status='rejected'
      AND approved_by_profile_id IS NULL AND approved_at IS NULL AND approval_reason IS NULL
      AND rejected_by_profile_id IS NOT NULL AND rejected_at IS NOT NULL
      AND char_length(btrim(coalesce(rejection_reason,''))) BETWEEN 3 AND 500
      AND cancelled_by_profile_id IS NULL AND cancelled_at IS NULL AND cancellation_reason IS NULL
      AND payment_cash_expense_id IS NULL AND payment_recorded_by_profile_id IS NULL AND payment_recorded_at IS NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL)
    OR
    (status='cancelled'
      AND cancelled_by_profile_id IS NOT NULL AND cancelled_at IS NOT NULL
      AND char_length(btrim(coalesce(cancellation_reason,''))) BETWEEN 5 AND 500
      AND rejected_by_profile_id IS NULL AND rejected_at IS NULL AND rejection_reason IS NULL
      AND payment_cash_expense_id IS NULL AND payment_recorded_by_profile_id IS NULL AND payment_recorded_at IS NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL
      AND (
        (approved_by_profile_id IS NULL AND approved_at IS NULL AND approval_reason IS NULL)
        OR
        (approved_by_profile_id IS NOT NULL AND approved_at IS NOT NULL
          AND char_length(btrim(coalesce(approval_reason,''))) BETWEEN 3 AND 500)
      ))
    OR
    (status='payment_recorded'
      AND approved_by_profile_id IS NOT NULL AND approved_at IS NOT NULL
      AND char_length(btrim(coalesce(approval_reason,''))) BETWEEN 3 AND 500
      AND rejected_by_profile_id IS NULL AND rejected_at IS NULL AND rejection_reason IS NULL
      AND cancelled_by_profile_id IS NULL AND cancelled_at IS NULL AND cancellation_reason IS NULL
      AND payment_cash_expense_id IS NOT NULL AND payment_recorded_by_profile_id IS NOT NULL AND payment_recorded_at IS NOT NULL
      AND settled_by_profile_id IS NULL AND settled_at IS NULL)
    OR
    (status='settled'
      AND approved_by_profile_id IS NOT NULL AND approved_at IS NOT NULL
      AND char_length(btrim(coalesce(approval_reason,''))) BETWEEN 3 AND 500
      AND rejected_by_profile_id IS NULL AND rejected_at IS NULL AND rejection_reason IS NULL
      AND cancelled_by_profile_id IS NULL AND cancelled_at IS NULL AND cancellation_reason IS NULL
      AND payment_cash_expense_id IS NOT NULL AND payment_recorded_by_profile_id IS NOT NULL AND payment_recorded_at IS NOT NULL
      AND settled_by_profile_id IS NOT NULL AND settled_at IS NOT NULL)
  );
ALTER TABLE public.cash_expense_commitments
  ADD CONSTRAINT cash_expense_commitments_rejector_not_creator
  CHECK(rejected_by_profile_id IS NULL OR rejected_by_profile_id<>created_by_profile_id);
ALTER TABLE public.cash_expense_commitment_events
  DROP CONSTRAINT IF EXISTS cash_expense_commitment_events_event_type_check;
ALTER TABLE public.cash_expense_commitment_events
  ADD CONSTRAINT cash_expense_commitment_events_event_type_check CHECK(event_type IN (
    'CREATED','EVIDENCE_ATTACHED','APPROVED','REJECTED','CANCELLED','PAYMENT_RECORDED','SETTLED'
  ));
CREATE OR REPLACE FUNCTION public.guard_cash_expense_commitment_due_date()
RETURNS trigger LANGUAGE plpgsql SET search_path=''
AS $function$
DECLARE
  v_today date:=(pg_catalog.statement_timestamp() AT TIME ZONE 'UTC')::date;
BEGIN
  IF NEW.due_date<v_today OR NEW.due_date>(v_today+interval '10 years')::date THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='operating expense commitment due date must be today through ten years ahead';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_cash_expense_commitment_due_date() FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS cash_expense_commitment_due_date_guard ON public.cash_expense_commitments;
CREATE TRIGGER cash_expense_commitment_due_date_guard
BEFORE INSERT OR UPDATE OF due_date ON public.cash_expense_commitments
FOR EACH ROW EXECUTE FUNCTION public.guard_cash_expense_commitment_due_date();
CREATE OR REPLACE FUNCTION public.reject_cash_expense_commitment(
  p_commitment_id uuid,p_reason text,p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_reason text:=pg_catalog.btrim(coalesce(p_reason,''));
  v_fingerprint text;
  v_row public.cash_expense_commitments%ROWTYPE;
  v_event public.cash_expense_commitment_events%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true
    AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='an active finance administrator or manager is required to reject an expense commitment';
  END IF;
  IF p_commitment_id IS NULL OR p_idempotency_key IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment, rejection reason and idempotency key are required';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'action','REJECT','commitment_id',p_commitment_id,'reason',v_reason
  )::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    v_org::text||':cash-expense-commitment-event:'||p_idempotency_key::text,0
  ));
  SELECT e.* INTO v_event FROM public.cash_expense_commitment_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_event.event_type<>'REJECTED' OR v_event.payload_fingerprint<>v_fingerprint
       OR v_event.actor_profile_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='expense commitment rejection idempotency payload conflict';
    END IF;
    RETURN v_event.event_payload||pg_catalog.jsonb_build_object('replayed',true);
  END IF;
  SELECT c.* INTO v_row FROM public.cash_expense_commitments c
   WHERE c.id=p_commitment_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='expense commitment not found in this organization'; END IF;
  IF v_row.created_by_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='commitment creator cannot reject their own request';
  END IF;
  IF v_row.status<>'pending_approval' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a pending expense commitment can be rejected';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e
    WHERE e.organization_id=v_org AND e.commitment_id=v_row.id) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a registered source document is required before rejection review';
  END IF;
  UPDATE public.cash_expense_commitments
     SET status='rejected',rejected_by_profile_id=v_actor,rejected_at=statement_timestamp(),
         rejection_reason=v_reason,updated_at=statement_timestamp()
   WHERE organization_id=v_org AND id=v_row.id RETURNING * INTO v_row;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload
  ) VALUES(
    v_org,v_row.id,'REJECTED',v_actor,p_idempotency_key,v_fingerprint,
    pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,
      'status',v_row.status,'rejected_at',v_row.rejected_at,'replayed',false)
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.rejected','cash_expense_commitment',v_row.id,
    pg_catalog.jsonb_build_object('status','pending_approval'),
    pg_catalog.jsonb_build_object('status','rejected','reason',v_reason));
  RETURN pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,
    'status',v_row.status,'rejected_at',v_row.rejected_at,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.reject_cash_expense_commitment(uuid,text,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.reject_cash_expense_commitment(uuid,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_cash_expense_commitments(p_limit integer DEFAULT 50,p_offset integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_limit integer:=coalesce(p_limit,50);
  v_offset integer:=coalesce(p_offset,0);
  v_items jsonb;
  v_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read operating expense commitments';
  END IF;
  IF v_limit NOT BETWEEN 1 AND 100 OR v_offset NOT BETWEEN 0 AND 100000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid operating expense commitment page bounds';
  END IF;
  SELECT count(*)::integer INTO v_count FROM public.cash_expense_commitments c WHERE c.organization_id=v_org;
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',q.id,'commitment_number',q.commitment_number::text,'category',q.category,'description',q.description,
    'amount',q.amount::text,'currency',q.currency,'payment_method',q.payment_method,'reference',q.reference,
    'due_date',q.due_date::text,'status',q.status,'created_by_profile_id',q.created_by_profile_id,
    'approved_by_profile_id',q.approved_by_profile_id,'approved_at',q.approved_at,'approval_reason',q.approval_reason,
    'cancelled_by_profile_id',q.cancelled_by_profile_id,'cancellation_reason',q.cancellation_reason,
    'rejected_by_profile_id',q.rejected_by_profile_id,'rejected_at',q.rejected_at,'rejection_reason',q.rejection_reason,
    'payment_cash_expense_id',q.payment_cash_expense_id,'payment_recorded_at',q.payment_recorded_at,
    'settled_at',q.settled_at,'journal_entry_id',q.journal_entry_id,'journal_status',q.journal_status,
    'evidence_count',q.evidence_count
  ) ORDER BY q.due_date,q.created_at,q.id),'[]'::jsonb)
  INTO v_items
  FROM(
    SELECT c.*,
      (SELECT count(*)::integer FROM public.cash_expense_commitment_evidence e
       WHERE e.organization_id=c.organization_id AND e.commitment_id=c.id) AS evidence_count,
      j.journal_entry_id,j.journal_status
    FROM public.cash_expense_commitments c
    LEFT JOIN LATERAL (
      SELECT sp.journal_entry_id,je.status AS journal_status
      FROM public.accounting_source_postings sp
      JOIN public.accounting_journal_entries je ON je.organization_id=sp.organization_id AND je.id=sp.journal_entry_id
      WHERE sp.organization_id=c.organization_id AND sp.source_type='cash_expense'
        AND sp.source_id=c.payment_cash_expense_id AND sp.posting_kind='original'
      ORDER BY sp.created_at DESC,sp.id DESC LIMIT 1
    ) j ON true
    WHERE c.organization_id=v_org
    ORDER BY c.due_date,c.created_at,c.id LIMIT v_limit OFFSET v_offset
  ) q;
  RETURN pg_catalog.jsonb_build_object('items',v_items,'total_count',v_count,'has_more',(v_offset+pg_catalog.jsonb_array_length(v_items))<v_count,'limit',v_limit,'offset',v_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_cash_expense_commitments(integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_cash_expense_commitments(integer,integer) TO authenticated;

-- SOURCE: 20261117172000_organization_owner_binding_for_opening_baseline.sql
CREATE TABLE public.organization_owner_bindings (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  owner_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  bound_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  bound_by text NOT NULL CHECK (bound_by='service_role'),
  reason text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(reason)) BETWEEN 10 AND 500),
  revoked_at timestamptz,
  revoked_by text,
  revoke_reason text,
  CONSTRAINT organization_owner_binding_revocation_fields_check CHECK (
    (revoked_at IS NULL AND revoked_by IS NULL AND revoke_reason IS NULL)
    OR
    (revoked_at IS NOT NULL AND revoked_by='service_role'
      AND revoke_reason IS NOT NULL
      AND pg_catalog.length(pg_catalog.btrim(revoke_reason)) BETWEEN 10 AND 500)
  )
);
GRANT ALL ON TABLE public."organization_owner_bindings" TO service_role;
CREATE UNIQUE INDEX organization_owner_bindings_one_active_per_org
  ON public.organization_owner_bindings(organization_id)
  WHERE revoked_at IS NULL;
CREATE INDEX organization_owner_bindings_profile_history_idx
  ON public.organization_owner_bindings(owner_profile_id,bound_at DESC);
ALTER TABLE public.organization_owner_bindings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.organization_owner_bindings FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.guard_organization_owner_binding_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  IF TG_OP='DELETE' THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='organization owner bindings are retained as immutable ownership history';
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.owner_profile_id IS DISTINCT FROM OLD.owner_profile_id
     OR NEW.bound_at IS DISTINCT FROM OLD.bound_at
     OR NEW.bound_by IS DISTINCT FROM OLD.bound_by
     OR NEW.reason IS DISTINCT FROM OLD.reason
     OR OLD.revoked_at IS NOT NULL
     OR NEW.revoked_at IS NULL
     OR NEW.revoked_by IS DISTINCT FROM 'service_role'
     OR NEW.revoke_reason IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='owner binding identity is immutable; only a one-time service-role revocation is allowed';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_organization_owner_binding_mutation() FROM PUBLIC,anon,authenticated,service_role;
CREATE TRIGGER organization_owner_binding_immutable
  BEFORE UPDATE OR DELETE ON public.organization_owner_bindings
  FOR EACH ROW EXECUTE FUNCTION public.guard_organization_owner_binding_mutation();
CREATE OR REPLACE FUNCTION public.current_actor_is_organization_owner()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1
      FROM public.profiles p
      JOIN public.organization_owner_bindings b
        ON b.organization_id=p.organization_id
       AND b.owner_profile_id=p.id
       AND b.revoked_at IS NULL
      JOIN public.organizations o
        ON o.id=p.organization_id AND o.is_active=true
     WHERE p.id=public.current_profile_id()
       AND p.auth_user_id=auth.uid()
       AND p.is_active=true
  );
$function$;
REVOKE ALL ON FUNCTION public.current_actor_is_organization_owner() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_actor_is_organization_owner() TO authenticated;
CREATE OR REPLACE FUNCTION public.bind_organization_owner(
  p_organization_id uuid,
  p_owner_profile_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_binding public.organization_owner_bindings%ROWTYPE;
  v_owner uuid;
  v_reason text:=pg_catalog.btrim(coalesce(p_reason,''));
  v_now timestamptz:=pg_catalog.clock_timestamp();
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='organization owner provisioning requires the trusted service role';
  END IF;
  IF p_organization_id IS NULL OR p_owner_profile_id IS NULL
     OR pg_catalog.length(v_reason) NOT BETWEEN 10 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='organization, owner profile and a 10-to-500 character reason are required';
  END IF;

  PERFORM 1 FROM public.organizations o
   WHERE o.id=p_organization_id AND o.is_active=true
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='organization is unavailable for owner provisioning';
  END IF;

  SELECT p.id INTO v_owner
    FROM public.profiles p
   WHERE p.id=p_owner_profile_id
     AND p.organization_id=p_organization_id
     AND p.is_active=true
     AND p.auth_user_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.user_roles r WHERE r.profile_id=p.id AND r.role='admin')
     AND NOT EXISTS (SELECT 1 FROM public.user_roles r WHERE r.profile_id=p.id AND r.role='customer')
   FOR KEY SHARE;
  IF v_owner IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='owner must be an active authenticated administrator in the same organization';
  END IF;

  SELECT b.* INTO v_binding
    FROM public.organization_owner_bindings b
   WHERE b.organization_id=p_organization_id AND b.revoked_at IS NULL
   FOR UPDATE;
  IF FOUND THEN
    IF v_binding.owner_profile_id=p_owner_profile_id THEN
      RETURN pg_catalog.jsonb_build_object(
        'binding_id',v_binding.id,'organization_id',p_organization_id,
        'owner_profile_id',p_owner_profile_id,'bound_at',v_binding.bound_at,
        'idempotent_replay',true
      );
    END IF;
    RAISE EXCEPTION USING ERRCODE='23505',
      MESSAGE='an active owner is already bound; revoke the previous binding before replacement';
  END IF;

  INSERT INTO public.organization_owner_bindings(
    organization_id,owner_profile_id,bound_at,bound_by,reason
  ) VALUES(p_organization_id,p_owner_profile_id,v_now,'service_role',v_reason)
  RETURNING * INTO v_binding;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES(
    p_organization_id,NULL,'organization.owner.bound','organization_owner_binding',v_binding.id,NULL,
    pg_catalog.jsonb_build_object(
      'owner_profile_id',p_owner_profile_id,'bound_at',v_now,
      'provisioning_role','service_role','reason',v_reason
    ),v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'binding_id',v_binding.id,'organization_id',p_organization_id,
    'owner_profile_id',p_owner_profile_id,'bound_at',v_binding.bound_at,
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.bind_organization_owner(uuid,uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.bind_organization_owner(uuid,uuid,text) TO service_role;
CREATE OR REPLACE FUNCTION public.revoke_organization_owner_binding(
  p_organization_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_binding public.organization_owner_bindings%ROWTYPE;
  v_reason text:=pg_catalog.btrim(coalesce(p_reason,''));
  v_now timestamptz:=pg_catalog.clock_timestamp();
BEGIN
  IF auth.role() IS DISTINCT FROM 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='organization owner revocation requires the trusted service role';
  END IF;
  IF p_organization_id IS NULL OR pg_catalog.length(v_reason) NOT BETWEEN 10 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='organization and a 10-to-500 character revocation reason are required';
  END IF;
  PERFORM 1 FROM public.organizations o
   WHERE o.id=p_organization_id AND o.is_active=true
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='organization is unavailable for owner revocation';
  END IF;

  SELECT b.* INTO v_binding
    FROM public.organization_owner_bindings b
   WHERE b.organization_id=p_organization_id AND b.revoked_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='no active owner binding exists for this organization';
  END IF;

  UPDATE public.organization_owner_bindings
     SET revoked_at=v_now,revoked_by='service_role',revoke_reason=v_reason
   WHERE id=v_binding.id;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES(
    p_organization_id,NULL,'organization.owner.revoked','organization_owner_binding',v_binding.id,
    pg_catalog.jsonb_build_object('owner_profile_id',v_binding.owner_profile_id,'bound_at',v_binding.bound_at),
    pg_catalog.jsonb_build_object('revoked_at',v_now,'provisioning_role','service_role','reason',v_reason),
    v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'binding_id',v_binding.id,'owner_profile_id',v_binding.owner_profile_id,
    'revoked_at',v_now,'revoked',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.revoke_organization_owner_binding(uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.revoke_organization_owner_binding(uuid,text) TO service_role;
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
     OR NOT public.current_actor_has_capability('inventory.opening_balance.approve')
     OR NOT public.current_actor_is_organization_owner() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='verified organization owner identity and approval capability are required';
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
     OR NOT public.current_actor_has_capability('inventory.opening_balance.approve')
     OR NOT public.current_actor_is_organization_owner() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='verified organization owner identity and approval capability are required';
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
COMMENT ON FUNCTION public.current_actor_is_organization_owner() IS
  'True only when the live authenticated profile is the explicitly service-provisioned owner binding for its active organization; no role can self-claim ownership.';
COMMENT ON FUNCTION public.bind_organization_owner(uuid,uuid,text) IS
  'Service-role-only owner provisioning. Requires an active same-tenant admin identity, records an audit event, and is idempotent for the same owner.';
COMMENT ON FUNCTION public.revoke_organization_owner_binding(uuid,text) IS
  'Service-role-only revocation with immutable ownership history and an audit event; a new owner must be separately provisioned.';
COMMENT ON FUNCTION public.approve_opening_inventory_baseline(uuid) IS
  'One-time snapshot of the exact owner-authorized 114-product/3,235-unit source batch. Requires both the current admin capability and the explicit organization-owner relationship. Does not alter balances or create stock movements.';

-- SOURCE: 20261117180000_cash_expense_commitment_persisted_evidence_review.sql
ALTER TABLE public.cash_expense_commitment_evidence
  ADD CONSTRAINT cash_expense_commitment_evidence_org_commitment_evidence_key UNIQUE(organization_id,commitment_id,id);
ALTER TABLE public.cash_expense_commitment_events DROP CONSTRAINT IF EXISTS cash_expense_commitment_events_event_type_check;
ALTER TABLE public.cash_expense_commitment_events
  ADD CONSTRAINT cash_expense_commitment_events_event_type_check CHECK(event_type IN (
    'CREATED','EVIDENCE_ATTACHED','EVIDENCE_REVIEWED','APPROVED','REJECTED','CANCELLED','PAYMENT_RECORDED','SETTLED'
  ));
CREATE TABLE public.cash_expense_commitment_evidence_reviews (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  commitment_id uuid NOT NULL,
  evidence_id uuid NOT NULL,
  reviewed_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  content_sha256 text NOT NULL CHECK(content_sha256 ~ '^[0-9a-f]{64}$'),
  reviewed_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  FOREIGN KEY(organization_id,commitment_id)
    REFERENCES public.cash_expense_commitments(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY(organization_id,commitment_id,evidence_id)
    REFERENCES public.cash_expense_commitment_evidence(organization_id,commitment_id,id) ON DELETE RESTRICT,
  UNIQUE(organization_id,commitment_id,evidence_id,reviewed_by_profile_id),
  UNIQUE(organization_id,id)
);
GRANT ALL ON TABLE public."cash_expense_commitment_evidence_reviews" TO service_role;
CREATE INDEX cash_expense_commitment_evidence_reviews_reviewer_idx
  ON public.cash_expense_commitment_evidence_reviews
  (organization_id,commitment_id,reviewed_by_profile_id,evidence_id);
ALTER TABLE public.cash_expense_commitment_evidence_reviews ENABLE ROW LEVEL SECURITY;
CREATE POLICY cash_expense_commitment_evidence_reviews_finance_read
  ON public.cash_expense_commitment_evidence_reviews FOR SELECT TO authenticated
  USING (public.can_manage_finance() AND organization_id=(
    SELECT p.organization_id FROM public.profiles p
    WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
  ));
GRANT SELECT ON public.cash_expense_commitment_evidence_reviews TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.cash_expense_commitment_evidence_reviews FROM PUBLIC,anon,authenticated;
CREATE TRIGGER cash_expense_commitment_evidence_reviews_immutable
  BEFORE UPDATE OR DELETE ON public.cash_expense_commitment_evidence_reviews
  FOR EACH ROW EXECUTE FUNCTION public.guard_cash_expense_commitment_append_only();
CREATE OR REPLACE FUNCTION public.review_cash_expense_commitment_evidence(
  p_commitment_id uuid,p_evidence_id uuid,p_content_sha256 text,p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_fingerprint text;
  v_commitment public.cash_expense_commitments%ROWTYPE;
  v_evidence public.cash_expense_commitment_evidence%ROWTYPE;
  v_review public.cash_expense_commitment_evidence_reviews%ROWTYPE;
  v_event public.cash_expense_commitment_events%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true
    AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance administrator or manager required';
  END IF;
  IF p_commitment_id IS NULL OR p_evidence_id IS NULL OR p_idempotency_key IS NULL
     OR p_content_sha256 IS NULL OR p_content_sha256 !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment, evidence, digest and idempotency key are required';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'action','REVIEW_EVIDENCE','commitment_id',p_commitment_id,
    'evidence_id',p_evidence_id,'content_sha256',p_content_sha256)::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(
    v_org::text||':cash-expense-commitment-event:'||p_idempotency_key::text,0));
  SELECT e.* INTO v_event FROM public.cash_expense_commitment_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_event.event_type<>'EVIDENCE_REVIEWED' OR v_event.payload_fingerprint<>v_fingerprint
       OR v_event.actor_profile_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='evidence review idempotency conflict';
    END IF;
    RETURN v_event.event_payload||pg_catalog.jsonb_build_object('replayed',true);
  END IF;
  SELECT c.* INTO v_commitment FROM public.cash_expense_commitments c
   WHERE c.id=p_commitment_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='commitment not found'; END IF;
  IF v_commitment.created_by_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='creator cannot review own evidence';
  END IF;
  IF v_commitment.status<>'pending_approval' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='evidence review only allowed while pending approval';
  END IF;
  SELECT e.* INTO v_evidence FROM public.cash_expense_commitment_evidence e
   WHERE e.organization_id=v_org AND e.commitment_id=v_commitment.id AND e.id=p_evidence_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='evidence not found for commitment'; END IF;
  IF v_evidence.content_sha256<>p_content_sha256 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='review digest differs from registered evidence digest';
  END IF;
  SELECT r.* INTO v_review FROM public.cash_expense_commitment_evidence_reviews r
   WHERE r.organization_id=v_org AND r.commitment_id=v_commitment.id
     AND r.evidence_id=v_evidence.id AND r.reviewed_by_profile_id=v_actor FOR UPDATE;
  IF FOUND THEN
    IF v_review.content_sha256<>v_evidence.content_sha256 THEN
      RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='persisted review digest differs from immutable source digest';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'commitment_id',v_commitment.id,'evidence_id',v_evidence.id,
      'reviewed_by_profile_id',v_review.reviewed_by_profile_id,'content_sha256',v_review.content_sha256,
      'reviewed_at',v_review.reviewed_at,'replayed',true);
  END IF;
  INSERT INTO public.cash_expense_commitment_evidence_reviews(
    organization_id,commitment_id,evidence_id,reviewed_by_profile_id,content_sha256)
  VALUES(v_org,v_commitment.id,v_evidence.id,v_actor,v_evidence.content_sha256)
  RETURNING * INTO v_review;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload)
  VALUES(v_org,v_commitment.id,'EVIDENCE_REVIEWED',v_actor,p_idempotency_key,v_fingerprint,
    pg_catalog.jsonb_build_object('commitment_id',v_commitment.id,'evidence_id',v_evidence.id,
      'reviewed_by_profile_id',v_actor,'content_sha256',v_evidence.content_sha256,
      'reviewed_at',v_review.reviewed_at,'replayed',false));
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.evidence_reviewed','cash_expense_commitment',v_commitment.id,NULL,
    pg_catalog.jsonb_build_object('evidence_id',v_evidence.id,'reviewed_by_profile_id',v_actor,
      'content_sha256',v_evidence.content_sha256,'reviewed_at',v_review.reviewed_at));
  RETURN pg_catalog.jsonb_build_object('commitment_id',v_commitment.id,'evidence_id',v_evidence.id,
    'reviewed_by_profile_id',v_actor,'content_sha256',v_evidence.content_sha256,
    'reviewed_at',v_review.reviewed_at,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.review_cash_expense_commitment_evidence(uuid,uuid,text,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.review_cash_expense_commitment_evidence(uuid,uuid,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.approve_cash_expense_commitment(
  p_commitment_id uuid,p_reason text,p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_role text;
  v_reason text:=pg_catalog.btrim(coalesce(p_reason,'')); v_fingerprint text;
  v_row public.cash_expense_commitments%ROWTYPE; v_event public.cash_expense_commitment_events%ROWTYPE;
BEGIN
  SELECT p.organization_id,r.role INTO v_org,v_role
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance administrator or manager required';
  END IF;
  IF p_commitment_id IS NULL OR p_idempotency_key IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment, approval reason and idempotency key are required';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object('action','APPROVE','commitment_id',p_commitment_id,'reason',v_reason)::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':cash-expense-commitment-event:'||p_idempotency_key::text,0));
  SELECT e.* INTO v_event FROM public.cash_expense_commitment_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_event.event_type<>'APPROVED' OR v_event.payload_fingerprint<>v_fingerprint OR v_event.actor_profile_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='expense commitment approval idempotency conflict';
    END IF;
    RETURN v_event.event_payload||pg_catalog.jsonb_build_object('replayed',true);
  END IF;
  SELECT c.* INTO v_row FROM public.cash_expense_commitments c
   WHERE c.id=p_commitment_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='commitment not found'; END IF;
  IF v_row.created_by_profile_id=v_actor THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='creator cannot approve own commitment'; END IF;
  IF v_row.status<>'pending_approval' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment is not awaiting approval'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e WHERE e.organization_id=v_org AND e.commitment_id=v_row.id) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='registered source document required before approval';
  END IF;
  IF EXISTS(
    SELECT 1 FROM public.cash_expense_commitment_evidence e
    WHERE e.organization_id=v_org AND e.commitment_id=v_row.id
      AND NOT EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence_reviews r
        WHERE r.organization_id=e.organization_id AND r.commitment_id=e.commitment_id
          AND r.evidence_id=e.id AND r.reviewed_by_profile_id=v_actor AND r.content_sha256=e.content_sha256)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='approver must persistently attest every registered source document';
  END IF;
  UPDATE public.cash_expense_commitments SET status='approved',approved_by_profile_id=v_actor,
    approved_at=statement_timestamp(),approval_reason=v_reason,updated_at=statement_timestamp()
   WHERE organization_id=v_org AND id=v_row.id RETURNING * INTO v_row;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload)
  VALUES(v_org,v_row.id,'APPROVED',v_actor,p_idempotency_key,v_fingerprint,
    pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,
      'status',v_row.status,'approved_at',v_row.approved_at,'replayed',false));
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.approved','cash_expense_commitment',v_row.id,
    pg_catalog.jsonb_build_object('status','pending_approval'),
    pg_catalog.jsonb_build_object('status','approved','reason',v_reason,
      'evidence_count',(SELECT count(*) FROM public.cash_expense_commitment_evidence e WHERE e.organization_id=v_org AND e.commitment_id=v_row.id),
      'reviewed_evidence_count',(SELECT count(*) FROM public.cash_expense_commitment_evidence_reviews r
        WHERE r.organization_id=v_org AND r.commitment_id=v_row.id AND r.reviewed_by_profile_id=v_actor)));
  RETURN pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,
    'status',v_row.status,'approved_at',v_row.approved_at,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.approve_cash_expense_commitment(uuid,text,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.approve_cash_expense_commitment(uuid,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.reject_cash_expense_commitment(
  p_commitment_id uuid,p_reason text,p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid;
  v_reason text:=pg_catalog.btrim(coalesce(p_reason,'')); v_fingerprint text;
  v_row public.cash_expense_commitments%ROWTYPE; v_event public.cash_expense_commitment_events%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance administrator or manager required';
  END IF;
  IF p_commitment_id IS NULL OR p_idempotency_key IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment, rejection reason and idempotency key are required';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object('action','REJECT','commitment_id',p_commitment_id,'reason',v_reason)::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':cash-expense-commitment-event:'||p_idempotency_key::text,0));
  SELECT e.* INTO v_event FROM public.cash_expense_commitment_events e
   WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_event.event_type<>'REJECTED' OR v_event.payload_fingerprint<>v_fingerprint OR v_event.actor_profile_id IS DISTINCT FROM v_actor THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='expense commitment rejection idempotency conflict';
    END IF;
    RETURN v_event.event_payload||pg_catalog.jsonb_build_object('replayed',true);
  END IF;
  SELECT c.* INTO v_row FROM public.cash_expense_commitments c
   WHERE c.id=p_commitment_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='commitment not found'; END IF;
  IF v_row.created_by_profile_id=v_actor THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='creator cannot reject own commitment'; END IF;
  IF v_row.status<>'pending_approval' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='commitment is not awaiting rejection'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence e WHERE e.organization_id=v_org AND e.commitment_id=v_row.id) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='registered source document required before rejection';
  END IF;
  IF EXISTS(
    SELECT 1 FROM public.cash_expense_commitment_evidence e
    WHERE e.organization_id=v_org AND e.commitment_id=v_row.id
      AND NOT EXISTS(SELECT 1 FROM public.cash_expense_commitment_evidence_reviews r
        WHERE r.organization_id=e.organization_id AND r.commitment_id=e.commitment_id
          AND r.evidence_id=e.id AND r.reviewed_by_profile_id=v_actor AND r.content_sha256=e.content_sha256)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reviewer must persistently attest every registered source document before rejection';
  END IF;
  UPDATE public.cash_expense_commitments SET status='rejected',rejected_by_profile_id=v_actor,
    rejected_at=statement_timestamp(),rejection_reason=v_reason,updated_at=statement_timestamp()
   WHERE organization_id=v_org AND id=v_row.id RETURNING * INTO v_row;
  INSERT INTO public.cash_expense_commitment_events(
    organization_id,commitment_id,event_type,actor_profile_id,idempotency_key,payload_fingerprint,event_payload)
  VALUES(v_org,v_row.id,'REJECTED',v_actor,p_idempotency_key,v_fingerprint,
    pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,
      'status',v_row.status,'rejected_at',v_row.rejected_at,'replayed',false));
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_expense_commitment.rejected','cash_expense_commitment',v_row.id,
    pg_catalog.jsonb_build_object('status','pending_approval'),
    pg_catalog.jsonb_build_object('status','rejected','reason',v_reason,
      'reviewed_evidence_count',(SELECT count(*) FROM public.cash_expense_commitment_evidence_reviews r
        WHERE r.organization_id=v_org AND r.commitment_id=v_row.id AND r.reviewed_by_profile_id=v_actor)));
  RETURN pg_catalog.jsonb_build_object('id',v_row.id,'commitment_number',v_row.commitment_number::text,
    'status',v_row.status,'rejected_at',v_row.rejected_at,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.reject_cash_expense_commitment(uuid,text,uuid) FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.reject_cash_expense_commitment(uuid,text,uuid) TO authenticated;

-- SOURCE: 20261117181000_customer_device_change_requests.sql
CREATE TABLE public.customer_device_change_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id),
  customer_id uuid NOT NULL REFERENCES public.customers(id),
  profile_id uuid NOT NULL REFERENCES public.profiles(id),
  auth_user_id uuid NOT NULL,
  requested_session_id uuid NOT NULL,
  requested_user_agent text,
  requested_session_created_at timestamptz NOT NULL,
  reason text NOT NULL,
  status text NOT NULL DEFAULT 'pending_approval'
    CHECK (status IN ('pending_approval','approved','rejected','expired')),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL,
  reviewed_by_profile_id uuid REFERENCES public.profiles(id),
  reviewed_at timestamptz,
  review_reason text,
  unlinked_session_ids uuid[] NOT NULL DEFAULT ARRAY[]::uuid[],
  decision_idempotency_key uuid,
  decision_fingerprint text,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT customer_device_change_request_idempotency_uq
    UNIQUE (organization_id,idempotency_key),
  CONSTRAINT customer_device_change_request_review_shape_ck CHECK (
    (status='pending_approval'
      AND reviewed_by_profile_id IS NULL AND reviewed_at IS NULL
      AND review_reason IS NULL AND decision_idempotency_key IS NULL
      AND decision_fingerprint IS NULL)
    OR
    (status IN ('approved','rejected','expired')
      AND reviewed_by_profile_id IS NOT NULL AND reviewed_at IS NOT NULL
      AND review_reason IS NOT NULL AND decision_idempotency_key IS NOT NULL
      AND decision_fingerprint IS NOT NULL)
  )
);
GRANT ALL ON TABLE public."customer_device_change_requests" TO service_role;
CREATE UNIQUE INDEX customer_device_change_one_pending_per_customer_uq
  ON public.customer_device_change_requests(organization_id,customer_id)
  WHERE status='pending_approval';
CREATE INDEX customer_device_change_requests_profile_created_idx
  ON public.customer_device_change_requests(organization_id,profile_id,created_at DESC,id DESC);
CREATE INDEX customer_device_change_requests_status_created_idx
  ON public.customer_device_change_requests(organization_id,status,created_at,id);
CREATE TABLE public.customer_device_change_request_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id),
  request_id uuid NOT NULL REFERENCES public.customer_device_change_requests(id),
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id),
  event_type text NOT NULL CHECK (event_type IN ('CREATED','APPROVED','REJECTED','EXPIRED')),
  event_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now()
);
GRANT ALL ON TABLE public."customer_device_change_request_events" TO service_role;
CREATE INDEX customer_device_change_request_events_request_idx
  ON public.customer_device_change_request_events(organization_id,request_id,created_at,id);
ALTER TABLE public.customer_device_change_requests ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_device_change_request_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_device_change_requests FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.customer_device_change_request_events FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.prevent_customer_device_change_request_rewrite()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  IF TG_OP='DELETE' THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='customer device change requests cannot be deleted';
  END IF;

  IF ROW(
    NEW.id,NEW.organization_id,NEW.customer_id,NEW.profile_id,NEW.auth_user_id,
    NEW.requested_session_id,NEW.requested_user_agent,NEW.requested_session_created_at,
    NEW.reason,NEW.idempotency_key,NEW.payload_fingerprint,NEW.created_at
  ) IS DISTINCT FROM ROW(
    OLD.id,OLD.organization_id,OLD.customer_id,OLD.profile_id,OLD.auth_user_id,
    OLD.requested_session_id,OLD.requested_user_agent,OLD.requested_session_created_at,
    OLD.reason,OLD.idempotency_key,OLD.payload_fingerprint,OLD.created_at
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='customer device change request identity and source are immutable';
  END IF;

  IF OLD.status <> 'pending_approval'
     OR NEW.status NOT IN ('approved','rejected','expired') THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='customer device change request permits one terminal decision only';
  END IF;

  RETURN NEW;
END;
$function$;
CREATE TRIGGER customer_device_change_request_no_rewrite
  BEFORE UPDATE OR DELETE ON public.customer_device_change_requests
  FOR EACH ROW EXECUTE FUNCTION public.prevent_customer_device_change_request_rewrite();
CREATE OR REPLACE FUNCTION public.prevent_customer_device_change_event_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='customer device change events are append-only';
END;
$function$;
CREATE TRIGGER customer_device_change_event_append_only
  BEFORE UPDATE OR DELETE ON public.customer_device_change_request_events
  FOR EACH ROW EXECUTE FUNCTION public.prevent_customer_device_change_event_mutation();
REVOKE ALL ON FUNCTION public.prevent_customer_device_change_request_rewrite() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.prevent_customer_device_change_event_mutation() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.request_customer_device_change(
  p_idempotency_key uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_organization_id uuid := public.current_organization_id();
  v_customer_id uuid := public.current_customer_id();
  v_session_id uuid := public.current_auth_session_id();
  v_user_agent text;
  v_session_created_at timestamptz;
  v_fingerprint text;
  v_existing public.customer_device_change_requests%ROWTYPE;
  v_pending_id uuid;
  v_new public.customer_device_change_requests%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL OR v_organization_id IS NULL
     OR v_customer_id IS NULL OR v_session_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer profile and live device session required';
  END IF;
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='device change idempotency key is required';
  END IF;
  IF p_reason IS NULL OR pg_catalog.length(pg_catalog.btrim(p_reason)) < 10
     OR pg_catalog.length(pg_catalog.btrim(p_reason)) > 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='device change reason must contain 10 to 500 characters';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id=v_profile_id AND r.role='customer'
  ) OR EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id=v_profile_id
      AND r.role IN ('admin','manager','staff','accountant','customer_manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer-only device change workflow required';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.customers c
    WHERE c.id=v_customer_id AND c.organization_id=v_organization_id
      AND c.status='approved'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='an approved customer in the active organization is required';
  END IF;

  SELECT pg_catalog.left(s.user_agent,512),s.created_at
    INTO v_user_agent,v_session_created_at
  FROM auth.sessions s
  WHERE s.id=v_session_id AND s.user_id=auth.uid()
    AND (s.not_after IS NULL OR s.not_after>pg_catalog.now())
  FOR UPDATE;

  IF v_session_created_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='the requesting Auth device session is not active';
  END IF;

  v_fingerprint := pg_catalog.md5(
    pg_catalog.jsonb_build_object(
      'profile_id',v_profile_id,
      'customer_id',v_customer_id,
      'session_id',v_session_id,
      'reason',pg_catalog.btrim(p_reason)
    )::text
  );

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_organization_id::text||':device-change-key:'||p_idempotency_key::text,0)
  );
  SELECT r.* INTO v_existing
  FROM public.customer_device_change_requests r
  WHERE r.organization_id=v_organization_id AND r.idempotency_key=p_idempotency_key
  FOR UPDATE;

  IF FOUND THEN
    IF v_existing.payload_fingerprint<>v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='device change idempotency key was reused with a different payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing.id,'status',v_existing.status,'created_at',v_existing.created_at,
      'requested_device',v_existing.requested_user_agent,'replayed',true
    );
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_organization_id::text||':device-change-customer:'||v_customer_id::text,0)
  );
  SELECT r.id INTO v_pending_id
  FROM public.customer_device_change_requests r
  WHERE r.organization_id=v_organization_id
    AND r.customer_id=v_customer_id
    AND r.status='pending_approval'
  FOR UPDATE;

  IF v_pending_id IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='23505', MESSAGE='customer already has a pending device change request';
  END IF;

  INSERT INTO public.customer_device_change_requests(
    organization_id,customer_id,profile_id,auth_user_id,requested_session_id,
    requested_user_agent,requested_session_created_at,reason,idempotency_key,payload_fingerprint
  )
  VALUES(
    v_organization_id,v_customer_id,v_profile_id,auth.uid(),v_session_id,
    v_user_agent,v_session_created_at,pg_catalog.btrim(p_reason),p_idempotency_key,v_fingerprint
  )
  RETURNING * INTO v_new;

  INSERT INTO public.customer_device_change_request_events(
    organization_id,request_id,actor_profile_id,event_type,event_payload
  )
  VALUES(
    v_organization_id,v_new.id,v_profile_id,'CREATED',
    pg_catalog.jsonb_build_object(
      'requested_session_id',v_session_id,
      'requested_session_created_at',v_session_created_at,
      'requested_user_agent',v_user_agent
    )
  );

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_organization_id,v_profile_id,'auth.customer_device_change.requested',
    'customer_device_change_request',v_new.id,NULL,
    pg_catalog.jsonb_build_object('status','pending_approval','requested_session_id',v_session_id)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id',v_new.id,'status',v_new.status,'created_at',v_new.created_at,
    'requested_device',v_new.requested_user_agent,'replayed',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_my_customer_device_change_requests(
  p_limit integer DEFAULT 20
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_organization_id uuid := public.current_organization_id();
  v_customer_id uuid := public.current_customer_id();
  v_items jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL OR v_organization_id IS NULL OR v_customer_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_profile_id AND r.role='customer'
     )
     OR EXISTS (
       SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_profile_id
         AND r.role IN ('admin','manager','staff','accountant','customer_manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer identity required';
  END IF;
  IF p_limit IS NULL OR p_limit<1 OR p_limit>50 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='device change request limit must be between 1 and 50';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.customers c
    WHERE c.id=v_customer_id AND c.organization_id=v_organization_id
      AND c.status='approved'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='an approved customer in the active organization is required';
  END IF;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(shaped.item ORDER BY q.created_at DESC,q.id DESC),
    '[]'::jsonb
  ) INTO v_items
  FROM (
    SELECT
      r.id,r.status,r.reason,r.review_reason,r.created_at,r.reviewed_at,
      r.requested_user_agent,r.unlinked_session_ids
    FROM public.customer_device_change_requests r
    WHERE r.organization_id=v_organization_id
      AND r.profile_id=v_profile_id
      AND r.customer_id=v_customer_id
    ORDER BY r.created_at DESC,r.id DESC
    LIMIT p_limit
  ) q
  CROSS JOIN LATERAL (
    SELECT pg_catalog.jsonb_build_object(
      'id',q.id,'status',q.status,'reason',q.reason,
      'review_reason',q.review_reason,'created_at',q.created_at,
      'reviewed_at',q.reviewed_at,'requested_device',q.requested_user_agent,
      'unlinked_session_count',pg_catalog.cardinality(q.unlinked_session_ids)
    ) AS item
  ) shaped;

  RETURN pg_catalog.jsonb_build_object('items',v_items);
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_customer_device_change_requests(
  p_status text DEFAULT 'pending_approval',
  p_limit integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_organization_id uuid := public.current_organization_id();
  v_items jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL OR v_organization_id IS NULL
     OR NOT public.can_manage_user_roles() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active organization administrator required';
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('pending_approval','approved','rejected','expired','all')
     OR p_limit IS NULL OR p_limit<1 OR p_limit>200 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid device change request filter or limit';
  END IF;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(shaped.item ORDER BY q.created_at ASC,q.id ASC),
    '[]'::jsonb
  ) INTO v_items
  FROM (
    SELECT
      r.id,r.status,r.reason,r.review_reason,r.created_at,r.reviewed_at,
      r.requested_user_agent,r.unlinked_session_ids,p.full_name,p.email
    FROM public.customer_device_change_requests r
    JOIN public.profiles p
      ON p.id=r.profile_id AND p.organization_id=r.organization_id
    WHERE r.organization_id=v_organization_id
      AND (p_status='all' OR r.status=p_status)
    ORDER BY r.created_at ASC,r.id ASC
    LIMIT p_limit
  ) q
  CROSS JOIN LATERAL (
    SELECT pg_catalog.jsonb_build_object(
      'id',q.id,'status',q.status,'reason',q.reason,'created_at',q.created_at,
      'requested_device',q.requested_user_agent,'customer_name',q.full_name,'customer_email',q.email,
      'review_reason',q.review_reason,'reviewed_at',q.reviewed_at,
      'unlinked_session_count',pg_catalog.cardinality(q.unlinked_session_ids)
    ) AS item
  ) shaped;

  RETURN pg_catalog.jsonb_build_object('items',v_items);
END;
$function$;
CREATE OR REPLACE FUNCTION public.review_customer_device_change_request(
  p_request_id uuid,
  p_decision text,
  p_reason text,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$BEGIN RAISE EXCEPTION USING ERRCODE='0A000', MESSAGE='Session revocation requires the application auth service'; END;$function$;
REVOKE ALL ON FUNCTION public.request_customer_device_change(uuid,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_my_customer_device_change_requests(integer) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_customer_device_change_requests(text,integer) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.review_customer_device_change_request(uuid,text,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.request_customer_device_change(uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_my_customer_device_change_requests(integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_customer_device_change_requests(text,integer) TO authenticated;
GRANT EXECUTE ON FUNCTION public.review_customer_device_change_request(uuid,text,text,uuid) TO authenticated;
COMMENT ON TABLE public.customer_device_change_requests IS
  'Customer-only new-login-device replacement requests. Request creation never unlinks sessions; one administrator decision controls the session transition.';
COMMENT ON TABLE public.customer_device_change_request_events IS
  'Append-only customer device-change lifecycle events. Separate from organization staff session inventory.';
COMMENT ON FUNCTION public.request_customer_device_change(uuid,text) IS
  'Creates one tenant-scoped request using the verified current Auth session; it does not revoke any session.';
COMMENT ON FUNCTION public.review_customer_device_change_request(uuid,text,text,uuid) IS
  'Administrator-only one-time decision: approval retains the requested new session and unlinks siblings; rejection unlinks only the requested session.';

-- SOURCE: 20261117190000_inventory_batch_allocation_fefo.sql
CREATE TABLE public.inventory_batches (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
 product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
 warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
 receipt_id uuid REFERENCES public.purchase_receipts(id) ON DELETE RESTRICT,
 receipt_item_id uuid REFERENCES public.purchase_receipt_items(id) ON DELETE RESTRICT,
 parent_batch_id uuid REFERENCES public.inventory_batches(id) ON DELETE RESTRICT,
 batch_number text, expiry_date date, received_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
 quantity_on_hand numeric(15,3) NOT NULL DEFAULT 0, quantity_reserved numeric(15,3) NOT NULL DEFAULT 0,
 quantity_available numeric(15,3) GENERATED ALWAYS AS (quantity_on_hand-quantity_reserved) STORED,
 unit_cost numeric(15,2),
 source_type text NOT NULL CHECK(source_type IN ('legacy_unattributed','purchase_receipt','unattributed_balance_increase','inventory_transfer')),
 source_reference_type text, source_reference_id uuid, created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
 CHECK(quantity_on_hand::text NOT IN ('NaN','Infinity','-Infinity') AND quantity_reserved::text NOT IN ('NaN','Infinity','-Infinity')
   AND quantity_on_hand>=0 AND quantity_reserved>=0 AND quantity_reserved<=quantity_on_hand),
 CHECK(batch_number IS NULL OR (batch_number=pg_catalog.btrim(batch_number) AND pg_catalog.char_length(batch_number) BETWEEN 1 AND 100)),
 CHECK(expiry_date IS NULL OR batch_number IS NOT NULL),
 UNIQUE(receipt_item_id)
);
GRANT ALL ON TABLE public."inventory_batches" TO service_role;
CREATE INDEX inventory_batches_fefo_idx ON public.inventory_batches(organization_id,product_id,warehouse_id,expiry_date ASC NULLS LAST,received_at,id) WHERE quantity_on_hand>0;
CREATE INDEX inventory_batches_trace_idx ON public.inventory_batches(organization_id,product_id,warehouse_id,received_at DESC,id DESC);
ALTER TABLE public.inventory_movements ADD COLUMN inventory_batch_id uuid REFERENCES public.inventory_batches(id) ON DELETE RESTRICT;
CREATE INDEX inventory_movements_batch_trace_idx ON public.inventory_movements(inventory_batch_id,created_at,id) WHERE inventory_batch_id IS NOT NULL;
DO $tenant_guard$ BEGIN
 IF EXISTS(SELECT 1 FROM public.inventory_balances ib JOIN public.products p ON p.id=ib.product_id JOIN public.warehouses w ON w.id=ib.warehouse_id
 WHERE p.organization_id IS DISTINCT FROM w.organization_id) THEN
  RAISE EXCEPTION 'Cannot enable batch tracking while stock balances cross organization boundaries.';
 END IF;
END; $tenant_guard$;
INSERT INTO public.inventory_batches(organization_id,product_id,warehouse_id,batch_number,expiry_date,received_at,quantity_on_hand,quantity_reserved,source_type,source_reference_type)
SELECT p.organization_id,ib.product_id,ib.warehouse_id,NULL,NULL,COALESCE(ib.last_movement_at,ib.updated_at,ib.created_at,pg_catalog.now()),
       ib.quantity_on_hand,ib.quantity_reserved,'legacy_unattributed','pre_batch_balance'
FROM public.inventory_balances ib JOIN public.products p ON p.id=ib.product_id
JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=p.organization_id WHERE ib.quantity_on_hand>0;
UPDATE public.inventory_movements im SET inventory_batch_id=b.id
FROM public.orders o,public.inventory_batches b
WHERE im.reference_type='order' AND im.movement_type='reserve' AND im.reference_id=o.id
AND o.status IN ('confirmed','processing') AND b.source_type='legacy_unattributed'
AND b.product_id=im.product_id AND b.warehouse_id=im.warehouse_id AND b.organization_id=o.organization_id;
DO $opening_check$ BEGIN
 IF EXISTS(SELECT 1 FROM public.inventory_balances ib LEFT JOIN LATERAL(
  SELECT COALESCE(pg_catalog.sum(b.quantity_on_hand),0)::numeric(15,3) h,COALESCE(pg_catalog.sum(b.quantity_reserved),0)::numeric(15,3) r
  FROM public.inventory_batches b WHERE b.product_id=ib.product_id AND b.warehouse_id=ib.warehouse_id) lots ON true
 WHERE lots.h IS DISTINCT FROM ib.quantity_on_hand OR lots.r IS DISTINCT FROM ib.quantity_reserved) THEN
  RAISE EXCEPTION 'Batch opening subledger does not match aggregate inventory balances.';
 END IF;
 IF EXISTS(SELECT 1 FROM public.inventory_movements im JOIN public.orders o ON o.id=im.reference_id
  WHERE im.reference_type='order' AND im.movement_type='reserve' AND o.status IN ('confirmed','processing') AND im.inventory_batch_id IS NULL) THEN
  RAISE EXCEPTION 'An open order reservation has no legacy batch attribution.';
 END IF;
 IF EXISTS(SELECT 1 FROM public.inventory_balances ib LEFT JOIN LATERAL(
  SELECT COALESCE(pg_catalog.sum(im.quantity),0)::numeric(15,3) reserved
  FROM public.inventory_movements im JOIN public.orders o ON o.id=im.reference_id
  WHERE im.product_id=ib.product_id AND im.warehouse_id=ib.warehouse_id AND im.reference_type='order'
  AND im.movement_type='reserve' AND im.inventory_batch_id IS NOT NULL AND o.status IN ('confirmed','processing')) r ON true
 WHERE ib.quantity_reserved IS DISTINCT FROM r.reserved) THEN
  RAISE EXCEPTION 'Open reservation movement totals do not match reserved stock.';
 END IF;
END; $opening_check$;
CREATE TABLE public.inventory_transfer_batch_items(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
 inventory_transfer_id uuid NOT NULL REFERENCES public.inventory_transfers(id) ON DELETE RESTRICT,
 source_inventory_batch_id uuid NOT NULL REFERENCES public.inventory_batches(id) ON DELETE RESTRICT,
 destination_inventory_batch_id uuid NOT NULL REFERENCES public.inventory_batches(id) ON DELETE RESTRICT,
 quantity numeric(15,3) NOT NULL CHECK(quantity>0),
 created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
 UNIQUE(inventory_transfer_id,source_inventory_batch_id)
);
GRANT ALL ON TABLE public."inventory_transfer_batch_items" TO service_role;
ALTER TABLE public.inventory_batches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_transfer_batch_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_batches FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.inventory_transfer_batch_items FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_inventory_batch_movement()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
BEGIN
 IF NEW.inventory_batch_id IS NULL THEN RETURN NEW; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.inventory_batches b JOIN public.products p ON p.id=b.product_id AND p.organization_id=b.organization_id
 JOIN public.warehouses w ON w.id=b.warehouse_id AND w.organization_id=b.organization_id
 WHERE b.id=NEW.inventory_batch_id AND b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id) THEN
  RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='movement lot does not match product, warehouse and tenant';
 END IF;
 RETURN NEW;
END; $function$;
REVOKE ALL ON FUNCTION public.guard_inventory_batch_movement() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER inventory_movements_batch_guard BEFORE INSERT OR UPDATE OF inventory_batch_id ON public.inventory_movements FOR EACH ROW EXECUTE FUNCTION public.guard_inventory_batch_movement();
CREATE OR REPLACE FUNCTION public.seed_inventory_batch_after_balance_insert()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_org uuid; v_h numeric(15,3); v_r numeric(15,3);
BEGIN
 SELECT COALESCE(pg_catalog.sum(b.quantity_on_hand),0)::numeric(15,3),COALESCE(pg_catalog.sum(b.quantity_reserved),0)::numeric(15,3)
 INTO v_h,v_r FROM public.inventory_batches b WHERE b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id;
 IF v_h=NEW.quantity_on_hand AND v_r=NEW.quantity_reserved THEN RETURN NEW; END IF;
 IF v_h<>0 OR v_r<>0 THEN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='lot rows exist before aggregate balance insert'; END IF;
 IF NEW.quantity_on_hand=0 AND NEW.quantity_reserved=0 THEN RETURN NEW; END IF;
 SELECT p.organization_id INTO v_org FROM public.products p JOIN public.warehouses w ON w.id=NEW.warehouse_id AND w.organization_id=p.organization_id WHERE p.id=NEW.product_id;
 IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='stock product and warehouse tenant mismatch'; END IF;
 INSERT INTO public.inventory_batches(organization_id,product_id,warehouse_id,received_at,quantity_on_hand,quantity_reserved,source_type,source_reference_type)
 VALUES(v_org,NEW.product_id,NEW.warehouse_id,pg_catalog.now(),NEW.quantity_on_hand,NEW.quantity_reserved,'unattributed_balance_increase','balance_insert');
 RETURN NEW;
END; $function$;
REVOKE ALL ON FUNCTION public.seed_inventory_batch_after_balance_insert() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER inventory_balances_batch_seed_after_insert AFTER INSERT ON public.inventory_balances FOR EACH ROW EXECUTE FUNCTION public.seed_inventory_batch_after_balance_insert();
CREATE OR REPLACE FUNCTION public.sync_inventory_batches_after_balance_update()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
 v_org uuid; v_hd numeric(15,3):=NEW.quantity_on_hand-OLD.quantity_on_hand; v_rd numeric(15,3):=NEW.quantity_reserved-OLD.quantity_reserved;
 v_lot record; v_left numeric(15,3); v_take numeric(15,3); v_h numeric(15,3); v_r numeric(15,3);
BEGIN
 IF v_hd=0 AND v_rd=0 THEN RETURN NEW; END IF;
 SELECT p.organization_id INTO v_org FROM public.products p JOIN public.warehouses w ON w.id=NEW.warehouse_id AND w.organization_id=p.organization_id WHERE p.id=NEW.product_id;
 IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='stock product and warehouse tenant mismatch'; END IF;
 SELECT COALESCE(pg_catalog.sum(b.quantity_on_hand),0)::numeric(15,3),COALESCE(pg_catalog.sum(b.quantity_reserved),0)::numeric(15,3)
 INTO v_h,v_r FROM public.inventory_batches b WHERE b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id;
 IF v_h=NEW.quantity_on_hand AND v_r=NEW.quantity_reserved THEN RETURN NEW; END IF;
 IF v_h IS DISTINCT FROM OLD.quantity_on_hand OR v_r IS DISTINCT FROM OLD.quantity_reserved THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='batch ledger differs from previous aggregate stock balance'; END IF;
 IF v_hd>0 AND v_rd>=0 AND v_rd<=v_hd THEN
  INSERT INTO public.inventory_batches(organization_id,product_id,warehouse_id,received_at,quantity_on_hand,quantity_reserved,source_type,source_reference_type)
  VALUES(v_org,NEW.product_id,NEW.warehouse_id,pg_catalog.now(),v_hd,v_rd,'unattributed_balance_increase','balance_update');
 ELSIF v_hd=0 AND v_rd>0 THEN
  v_left:=v_rd;
  FOR v_lot IN SELECT b.id,b.quantity_on_hand,b.quantity_reserved FROM public.inventory_batches b
   WHERE b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id AND b.quantity_on_hand>b.quantity_reserved
    AND (b.expiry_date IS NULL OR b.expiry_date >= (pg_catalog.now() AT TIME ZONE 'UTC')::date)
   ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.id FOR UPDATE
  LOOP
   EXIT WHEN v_left<=0; v_take:=LEAST(v_left,v_lot.quantity_on_hand-v_lot.quantity_reserved);
   UPDATE public.inventory_batches SET quantity_reserved=quantity_reserved+v_take WHERE id=v_lot.id; v_left:=v_left-v_take;
  END LOOP;
  IF v_left>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reservation exceeds non-expired batch quantities'; END IF;
 ELSIF v_hd=0 AND v_rd<0 THEN
  v_left:=-v_rd;
  FOR v_lot IN SELECT b.id,b.quantity_reserved FROM public.inventory_batches b WHERE b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id AND b.quantity_reserved>0
   ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.id FOR UPDATE
  LOOP
   EXIT WHEN v_left<=0; v_take:=LEAST(v_left,v_lot.quantity_reserved);
   UPDATE public.inventory_batches SET quantity_reserved=quantity_reserved-v_take WHERE id=v_lot.id; v_left:=v_left-v_take;
  END LOOP;
  IF v_left>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reservation release exceeds batch reservations'; END IF;
 ELSIF v_hd<0 AND v_rd=0 THEN
  v_left:=-v_hd;
  FOR v_lot IN SELECT b.id,b.quantity_on_hand,b.quantity_reserved FROM public.inventory_batches b WHERE b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id AND b.quantity_on_hand>b.quantity_reserved
   ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.id FOR UPDATE
  LOOP
   EXIT WHEN v_left<=0; v_take:=LEAST(v_left,v_lot.quantity_on_hand-v_lot.quantity_reserved);
   UPDATE public.inventory_batches SET quantity_on_hand=quantity_on_hand-v_take WHERE id=v_lot.id; v_left:=v_left-v_take;
  END LOOP;
  IF v_left>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='stock decrease exceeds available batch quantities'; END IF;
 ELSIF v_hd<0 AND v_rd<0 AND (-v_rd)<=(-v_hd) THEN
  v_left:=-v_rd;
  FOR v_lot IN SELECT b.id,b.quantity_on_hand,b.quantity_reserved FROM public.inventory_batches b WHERE b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id AND b.quantity_reserved>0
   ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.id FOR UPDATE
  LOOP
   EXIT WHEN v_left<=0; v_take:=LEAST(v_left,v_lot.quantity_reserved);
   UPDATE public.inventory_batches SET quantity_on_hand=quantity_on_hand-v_take,quantity_reserved=quantity_reserved-v_take WHERE id=v_lot.id;
   v_left:=v_left-v_take;
  END LOOP;
  IF v_left>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reserved stock decrease exceeds batch reservations'; END IF;
  v_left:=(-v_hd)-(-v_rd);
  FOR v_lot IN SELECT b.id,b.quantity_on_hand,b.quantity_reserved FROM public.inventory_batches b WHERE b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id AND b.quantity_on_hand>b.quantity_reserved
   ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.id FOR UPDATE
  LOOP
   EXIT WHEN v_left<=0; v_take:=LEAST(v_left,v_lot.quantity_on_hand-v_lot.quantity_reserved);
   UPDATE public.inventory_batches SET quantity_on_hand=quantity_on_hand-v_take WHERE id=v_lot.id; v_left:=v_left-v_take;
  END LOOP;
  IF v_left>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='available stock decrease exceeds batch quantities'; END IF;
 ELSE
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported stock delta; use atomic inventory commands';
 END IF;
 SELECT COALESCE(pg_catalog.sum(b.quantity_on_hand),0)::numeric(15,3),COALESCE(pg_catalog.sum(b.quantity_reserved),0)::numeric(15,3)
 INTO v_h,v_r FROM public.inventory_batches b WHERE b.product_id=NEW.product_id AND b.warehouse_id=NEW.warehouse_id;
 IF v_h IS DISTINCT FROM NEW.quantity_on_hand OR v_r IS DISTINCT FROM NEW.quantity_reserved THEN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='batch lot totals do not match aggregate stock balance'; END IF;
 RETURN NEW;
END; $function$;
REVOKE ALL ON FUNCTION public.sync_inventory_batches_after_balance_update() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER inventory_balances_batch_sync_after_update AFTER UPDATE OF quantity_on_hand,quantity_reserved ON public.inventory_balances FOR EACH ROW EXECUTE FUNCTION public.sync_inventory_batches_after_balance_update();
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
  v_batch_number text; v_expiry_raw text; v_expiry_date date;
  v_batch_lines integer:=0; v_expiry_lines integer:=0;
  v_receipt_item_id uuid; v_inventory_batch_id uuid;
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

    v_batch_number:=NULL;
    IF v_line ? 'batch_number' AND v_line->'batch_number'<>'null'::jsonb THEN
      IF pg_catalog.jsonb_typeof(v_line->'batch_number')<>'string' THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='batch number must be text or null';
      END IF;
      v_batch_number:=NULLIF(pg_catalog.btrim(v_line->>'batch_number'),'');
      IF v_batch_number IS NOT NULL AND pg_catalog.char_length(v_batch_number)>100 THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='batch number must not exceed 100 characters';
      END IF;
    END IF;

    v_expiry_raw:=NULL;
    v_expiry_date:=NULL;
    IF v_line ? 'expiry_date' AND v_line->'expiry_date'<>'null'::jsonb THEN
      IF pg_catalog.jsonb_typeof(v_line->'expiry_date')<>'string' THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expiry date must be an ISO date or null';
      END IF;
      v_expiry_raw:=pg_catalog.btrim(v_line->>'expiry_date');
      IF v_expiry_raw<>'' THEN
        IF v_expiry_raw !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
          RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expiry date must use YYYY-MM-DD';
        END IF;
        BEGIN
          v_expiry_date:=v_expiry_raw::date;
        EXCEPTION WHEN OTHERS THEN
          RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expiry date must be a real calendar date';
        END;
        IF pg_catalog.to_char(v_expiry_date,'YYYY-MM-DD') IS DISTINCT FROM v_expiry_raw THEN
          RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expiry date must be a real calendar date';
        END IF;
      END IF;
    END IF;
    IF v_expiry_date IS NOT NULL THEN
      IF v_batch_number IS NULL THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a batch number is required when an expiry date is recorded';
      END IF;
      IF v_expiry_date<(pg_catalog.now() AT TIME ZONE 'UTC')::date THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='expired stock cannot be posted into available inventory';
      END IF;
      v_expiry_lines:=v_expiry_lines+1;
    END IF;
    IF v_batch_number IS NOT NULL THEN v_batch_lines:=v_batch_lines+1; END IF;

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
    v_batch_number:=NULLIF(pg_catalog.btrim(v_line->>'batch_number'),'');
    v_expiry_date:=CASE
      WHEN v_line ? 'expiry_date' AND v_line->'expiry_date'<>'null'::jsonb AND pg_catalog.btrim(v_line->>'expiry_date')<>'' THEN (v_line->>'expiry_date')::date
      ELSE NULL
    END;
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
    v_item_id:=v_item.id;
    v_line_total:=CASE WHEN v_item.unit_cost IS NULL THEN NULL ELSE (v_qty*v_item.unit_cost)::numeric(15,2) END;
    IF v_line_total IS NULL THEN v_costs_complete:=false; ELSE v_total:=v_total+v_line_total; END IF;
    INSERT INTO public.purchase_receipt_items(
      organization_id,receipt_id,purchase_order_item_id,product_id,quantity_received,unit_cost,line_total,batch_number,expiry_date
    ) VALUES(v_org,v_receipt_id,v_item.id,v_item.product_id,v_qty,v_item.unit_cost,v_line_total,v_batch_number,v_expiry_date)
    RETURNING id INTO v_receipt_item_id;
    INSERT INTO public.inventory_batches(
      organization_id,product_id,warehouse_id,receipt_id,receipt_item_id,batch_number,expiry_date,received_at,
      quantity_on_hand,quantity_reserved,unit_cost,source_type,source_reference_type,source_reference_id
    ) VALUES(v_org,v_item.product_id,v_po.warehouse_id,v_receipt_id,v_receipt_item_id,v_batch_number,v_expiry_date,
      pg_catalog.now(),v_qty,0,v_item.unit_cost,'purchase_receipt','purchase_receipt',v_receipt_id)
    RETURNING id INTO v_inventory_batch_id;
    UPDATE public.inventory_balances SET quantity_on_hand=quantity_on_hand+v_qty,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
     WHERE id=v_balance.id RETURNING quantity_available INTO v_new_available;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='could not update aggregate stock balance for receipt'; END IF;
    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id
    ) VALUES(v_item.product_id,v_po.warehouse_id,'purchase_receipt',v_qty,v_new_available,'purchase_receipt',v_receipt_id,
      COALESCE(NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),''),'استلام أمر شراء '||v_po.purchase_order_number),v_actor,v_inventory_batch_id);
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
      'received_lines',pg_catalog.jsonb_array_length(p_lines),
      'batch_tracked_lines',v_batch_lines,
      'expiry_tracked_lines',v_expiry_lines,
      'received_cost',CASE WHEN v_costs_complete THEN v_total ELSE NULL END));

  RETURN pg_catalog.jsonb_build_object(
    'purchase_order',public.purchase_order_detail(v_po.id),
    'receipt',pg_catalog.jsonb_build_object('id',v_receipt_id,'receipt_number',v_receipt_number,'purchase_order_id',v_po.id,'received_at',now()),
    'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.reserve_order_inventory(p_order_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_order public.orders%ROWTYPE; v_actor uuid:=public.current_profile_id(); v_line record; v_lot record;
 v_left numeric(15,3); v_take numeric(15,3); v_after numeric(15,3);
BEGIN
 SELECT o.* INTO v_order FROM public.orders o WHERE o.id=p_order_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='order not found'; END IF;
 IF EXISTS(SELECT 1 FROM public.inventory_movements WHERE reference_type='order' AND reference_id=v_order.id AND movement_type='reserve') THEN RETURN; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.order_items WHERE order_id=v_order.id) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cannot confirm order without items'; END IF;
 IF EXISTS(SELECT 1 FROM public.order_items WHERE order_id=v_order.id AND product_id IS NULL) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='order line has no linked product'; END IF;
 FOR v_line IN SELECT oi.product_id,pg_catalog.sum(oi.quantity)::numeric(15,3) quantity FROM public.order_items oi WHERE oi.order_id=v_order.id GROUP BY oi.product_id ORDER BY oi.product_id LOOP
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_order.organization_id::text||':inventory-batch-reservation:'||v_line.product_id::text,0));
  PERFORM 1 FROM public.inventory_balances ib JOIN public.warehouses w ON w.id=ib.warehouse_id
   WHERE ib.product_id=v_line.product_id AND w.organization_id=v_order.organization_id AND w.is_active
   ORDER BY ib.warehouse_id FOR UPDATE OF ib;
  v_left:=v_line.quantity;
  FOR v_lot IN SELECT b.id batch_id,b.product_id,b.warehouse_id,b.quantity_on_hand on_hand,b.quantity_reserved reserved,ib.id balance_id
   FROM public.inventory_batches b JOIN public.inventory_balances ib ON ib.product_id=b.product_id AND ib.warehouse_id=b.warehouse_id
   JOIN public.warehouses w ON w.id=b.warehouse_id AND w.organization_id=v_order.organization_id AND w.is_active
   WHERE b.organization_id=v_order.organization_id AND b.product_id=v_line.product_id AND b.quantity_on_hand>b.quantity_reserved
   AND (b.expiry_date IS NULL OR b.expiry_date >= (pg_catalog.now() AT TIME ZONE 'UTC')::date)
   ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.warehouse_id,b.id FOR UPDATE OF b
  LOOP
   EXIT WHEN v_left<=0; v_take:=LEAST(v_left,v_lot.on_hand-v_lot.reserved); IF v_take<=0 THEN CONTINUE; END IF;
   UPDATE public.inventory_batches SET quantity_reserved=quantity_reserved+v_take WHERE id=v_lot.batch_id;
   UPDATE public.inventory_balances SET quantity_reserved=quantity_reserved+v_take,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
    WHERE id=v_lot.balance_id RETURNING quantity_available INTO v_after;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='aggregate reservation balance disappeared'; END IF;
   INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
   VALUES(v_lot.product_id,v_lot.warehouse_id,'reserve',v_take,v_after,'order',v_order.id,'حجز المخزون حسب الأقدم انتهاءً (FEFO)',v_actor,v_lot.batch_id);
   v_left:=v_left-v_take;
  END LOOP;
  IF v_left>0 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='insufficient non-expired lots under FEFO; reservation rolled back'; END IF;
 END LOOP;
END; $function$;
REVOKE ALL ON FUNCTION public.reserve_order_inventory(uuid) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.finalize_order_inventory()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_move record; v_after numeric(15,3);
BEGIN
 IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;
 IF NEW.status IN ('shipped','delivered') AND OLD.status IN ('confirmed','processing','shipped')
 AND NOT EXISTS(SELECT 1 FROM public.inventory_movements WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='sale') THEN
  IF EXISTS(SELECT 1 FROM public.inventory_movements WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='reserve' AND inventory_batch_id IS NULL) THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order reservation has no batch allocation'; END IF;
  PERFORM 1 FROM public.inventory_balances ib JOIN
   (SELECT DISTINCT product_id,warehouse_id FROM public.inventory_movements WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='reserve') r
   ON r.product_id=ib.product_id AND r.warehouse_id=ib.warehouse_id ORDER BY ib.product_id,ib.warehouse_id FOR UPDATE OF ib;
  FOR v_move IN SELECT product_id,warehouse_id,inventory_batch_id,pg_catalog.sum(quantity)::numeric(15,3) quantity
   FROM public.inventory_movements WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='reserve' AND inventory_batch_id IS NOT NULL
   GROUP BY product_id,warehouse_id,inventory_batch_id ORDER BY product_id,warehouse_id,inventory_batch_id LOOP
   UPDATE public.inventory_batches SET quantity_on_hand=quantity_on_hand-v_move.quantity,quantity_reserved=quantity_reserved-v_move.quantity
    WHERE id=v_move.inventory_batch_id AND product_id=v_move.product_id AND warehouse_id=v_move.warehouse_id
    AND quantity_on_hand>=v_move.quantity AND quantity_reserved>=v_move.quantity;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reserved batch settlement failed; shipment rolled back'; END IF;
   UPDATE public.inventory_balances SET quantity_on_hand=quantity_on_hand-v_move.quantity,quantity_reserved=quantity_reserved-v_move.quantity,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
    WHERE product_id=v_move.product_id AND warehouse_id=v_move.warehouse_id AND quantity_on_hand>=v_move.quantity AND quantity_reserved>=v_move.quantity
    RETURNING quantity_available INTO v_after;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='aggregate stock settlement failed; shipment rolled back'; END IF;
   INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
   VALUES(v_move.product_id,v_move.warehouse_id,'sale',-v_move.quantity,v_after,'order',NEW.id,'خصم المخزون عند الشحن من الدفعة المحجوزة',v_actor,v_move.inventory_batch_id);
  END LOOP;
 ELSIF NEW.status='cancelled' AND OLD.status IN ('confirmed','processing') THEN
  IF EXISTS(SELECT 1 FROM public.inventory_movements WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='reserve' AND inventory_batch_id IS NULL) THEN
   RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='order reservation has no batch allocation'; END IF;
  PERFORM 1 FROM public.inventory_balances ib JOIN
   (SELECT DISTINCT product_id,warehouse_id FROM public.inventory_movements WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='reserve') r
   ON r.product_id=ib.product_id AND r.warehouse_id=ib.warehouse_id ORDER BY ib.product_id,ib.warehouse_id FOR UPDATE OF ib;
  FOR v_move IN SELECT product_id,warehouse_id,inventory_batch_id,pg_catalog.sum(quantity)::numeric(15,3) quantity
   FROM public.inventory_movements WHERE reference_type='order' AND reference_id=NEW.id AND movement_type='reserve' AND inventory_batch_id IS NOT NULL
   GROUP BY product_id,warehouse_id,inventory_batch_id ORDER BY product_id,warehouse_id,inventory_batch_id LOOP
   UPDATE public.inventory_batches SET quantity_reserved=quantity_reserved-v_move.quantity
    WHERE id=v_move.inventory_batch_id AND product_id=v_move.product_id AND warehouse_id=v_move.warehouse_id AND quantity_reserved>=v_move.quantity;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reserved lot release failed; cancellation rolled back'; END IF;
   UPDATE public.inventory_balances SET quantity_reserved=quantity_reserved-v_move.quantity,last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
    WHERE product_id=v_move.product_id AND warehouse_id=v_move.warehouse_id AND quantity_reserved>=v_move.quantity
    RETURNING quantity_available INTO v_after;
   IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='aggregate reservation release failed; cancellation rolled back'; END IF;
   INSERT INTO public.inventory_movements(product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by,inventory_batch_id)
   VALUES(v_move.product_id,v_move.warehouse_id,'release_reservation',v_move.quantity,v_after,'order',NEW.id,'تحرير حجز الدفعة عند إلغاء الطلب',v_actor,v_move.inventory_batch_id);
  END LOOP;
 END IF;
 RETURN NEW;
END; $function$;
REVOKE ALL ON FUNCTION public.finalize_order_inventory() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.list_inventory_batch_stock(p_product_id uuid,p_warehouse_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid; v_result jsonb;
BEGIN
 SELECT organization_id INTO v_org FROM public.profiles WHERE id=v_actor AND auth_user_id=auth.uid() AND is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active profile required'; END IF;
 IF p_product_id IS NULL OR p_warehouse_id IS NULL OR NOT public.current_actor_has_capability('inventory.read_balance',p_warehouse_id) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory.read_balance capability and warehouse assignment required'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.products p JOIN public.warehouses w ON w.id=p_warehouse_id AND w.organization_id=p.organization_id AND w.is_active WHERE p.id=p_product_id AND p.organization_id=v_org) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='product and warehouse unavailable in current organization'; END IF;
 SELECT pg_catalog.jsonb_build_object('product_id',p.id,'warehouse_id',p_warehouse_id,
  'quantity_on_hand',COALESCE(ib.quantity_on_hand,0),'quantity_reserved',COALESCE(ib.quantity_reserved,0),'quantity_available',COALESCE(ib.quantity_available,0),
  'lots',COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id',b.id,'batch_number',b.batch_number,'expiry_date',b.expiry_date,
    'received_at',b.received_at,'quantity_on_hand',b.quantity_on_hand,'quantity_reserved',b.quantity_reserved,'quantity_available',b.quantity_available,
    'source_type',b.source_type,'expired',b.expiry_date IS NOT NULL AND b.expiry_date<(pg_catalog.now() AT TIME ZONE 'UTC')::date)
    ORDER BY b.expiry_date ASC NULLS LAST,b.received_at,b.id) FROM public.inventory_batches b
    WHERE b.organization_id=v_org AND b.product_id=p.id AND b.warehouse_id=p_warehouse_id),'[]'::jsonb),'as_of',pg_catalog.now())
 INTO v_result FROM public.products p LEFT JOIN public.inventory_balances ib ON ib.product_id=p.id AND ib.warehouse_id=p_warehouse_id
 WHERE p.id=p_product_id AND p.organization_id=v_org;
 RETURN v_result;
END; $function$;
REVOKE ALL ON FUNCTION public.list_inventory_batch_stock(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_inventory_batch_stock(uuid,uuid) TO authenticated;
COMMENT ON TABLE public.inventory_batches IS 'Private lot subledger; lot on-hand and reserved sums must equal authoritative inventory balances. Historical stock lacking source data remains unattributed.';
COMMENT ON COLUMN public.inventory_movements.inventory_batch_id IS 'Exact lot ID for receipt, transfer, reservation, sale and release movements; null denotes historical or non-lot-specific movement.';
COMMENT ON TABLE public.inventory_transfer_batch_items IS 'Private source-to-destination lot lineage for warehouse transfers.';
DO $checks$
BEGIN
 IF has_table_privilege('anon','public.inventory_batches','SELECT') OR has_table_privilege('authenticated','public.inventory_batches','SELECT')
 OR has_table_privilege('anon','public.inventory_batches','INSERT') OR has_table_privilege('authenticated','public.inventory_batches','INSERT')
 OR has_table_privilege('anon','public.inventory_transfer_batch_items','SELECT') OR has_table_privilege('authenticated','public.inventory_transfer_batch_items','SELECT') THEN
  RAISE EXCEPTION 'Inventory batch ledgers must stay private.';
 END IF;
END; $checks$;

-- SOURCE: 20261117193000_onyx_product_unit_import.sql
CREATE OR REPLACE FUNCTION public.ensure_onyx_product_unit_import_profile()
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
      MESSAGE = 'active admin or manager required to initialize Onyx product-unit import';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':import-profile:onyx-product-units', 0)
  );

  SELECT ip.id INTO v_profile_id
    FROM public.import_profiles ip
   WHERE ip.organization_id = v_org
     AND ip.profile_name = 'Onyx Pro Product Units'
     AND ip.report_type = 'product_units'
     AND ip.matching_key = 'product_unit_key'
     AND ip.required_columns = '["item_code","unit_code","unit_name","conversion_factor"]'::jsonb
     AND ip.status = 'active'
   ORDER BY ip.version DESC
   LIMIT 1;

  IF v_profile_id IS NOT NULL THEN
    RETURN v_profile_id;
  END IF;

  SELECT coalesce(max(ip.version), 0) + 1 INTO v_next_version
    FROM public.import_profiles ip
   WHERE ip.organization_id = v_org
     AND ip.profile_name = 'Onyx Pro Product Units';

  INSERT INTO public.import_profiles (
    organization_id, profile_name, report_type, source, version,
    required_columns, optional_columns, ignored_columns, synonyms,
    transformation_rules, validation_rules, matching_key, merge_strategy,
    date_rules, is_full_dataset, status, created_by, published_at
  ) VALUES (
    v_org, 'Onyx Pro Product Units', 'product_units', 'onyx_pro', v_next_version,
    '["item_code","unit_code","unit_name","conversion_factor"]'::jsonb,
    '["unit_name_en","is_base_unit","barcode","sales_allowed","purchase_allowed","default_sales_unit","default_purchase_unit","unit_cost_price","unit_selling_price","is_active"]'::jsonb,
    '[]'::jsonb, '{}'::jsonb, '[]'::jsonb, '[]'::jsonb,
    'product_unit_key', 'manual_review', '{}'::jsonb, false,
    'active', v_actor, pg_catalog.now()
  )
  RETURNING id INTO v_profile_id;

  RETURN v_profile_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.ensure_onyx_product_unit_import_profile() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_onyx_product_unit_import_profile() TO authenticated;
CREATE TABLE IF NOT EXISTS public.onyx_product_unit_import_applications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  snapshot_id uuid NOT NULL REFERENCES public.onyx_snapshots(id) ON DELETE RESTRICT,
  source_import_job_id uuid NOT NULL REFERENCES public.import_jobs(id) ON DELETE RESTRICT,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  result jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT onyx_product_unit_import_applications_snapshot_key UNIQUE (organization_id, snapshot_id)
);
GRANT ALL ON TABLE public."onyx_product_unit_import_applications" TO service_role;
ALTER TABLE public.onyx_product_unit_import_applications ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.onyx_product_unit_import_applications FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.onyx_product_unit_import_applications TO service_role;
CREATE OR REPLACE FUNCTION public.apply_onyx_product_unit_snapshot(p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_snapshot public.onyx_snapshots%rowtype;
  v_prior public.onyx_product_unit_import_applications%rowtype;
  v_row public.onyx_snapshot_rows%rowtype;
  v_product_id uuid;
  v_product_matches integer;
  v_base_unit text;
  v_item_code text;
  v_unit_code text;
  v_unit_name text;
  v_factor_text text;
  v_factor numeric;
  v_base_flag text;
  v_is_base boolean;
  v_product_units jsonb := '{}'::jsonb;
  v_merged jsonb;
  v_existing_name boolean;
  v_existing_factor integer;
  v_product_ids uuid[] := ARRAY[]::uuid[];
  v_seen_source_keys text[] := ARRAY[]::text[];
  v_seen_unit_names text[] := ARRAY[]::text[];
  v_source_key text;
  v_name_key text;
  v_row_count integer := 0;
  v_rows_applied integer := 0;
  v_units_created integer := 0;
  v_units_updated integer := 0;
  v_units_unchanged integer := 0;
  v_base_rows_skipped integer := 0;
  v_rejected integer := 0;
  v_metadata_pending integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_error_reason text;
  v_product_key text;
  v_units jsonb;
  v_result jsonb;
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
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager required to apply Onyx product units';
  END IF;

  IF p_snapshot_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'product-unit snapshot id is required';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':onyx-product-unit-snapshot:' || p_snapshot_id::text, 0)
  );

  SELECT a.* INTO v_prior
    FROM public.onyx_product_unit_import_applications a
   WHERE a.organization_id = v_org AND a.snapshot_id = p_snapshot_id
   FOR UPDATE;

  IF FOUND THEN
    RETURN v_prior.result || pg_catalog.jsonb_build_object('idempotent_replay', true);
  END IF;

  SELECT s.* INTO v_snapshot
    FROM public.onyx_snapshots s
   WHERE s.id = p_snapshot_id
     AND s.organization_id = v_org
     AND s.status = 'ready'
     AND s.report_type = 'product_units'
   FOR SHARE;

  IF NOT FOUND OR coalesce(v_snapshot.data_quality_score, 0) < 75 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'only a ready ProductUnits snapshot with quality score 75 or higher can be applied';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.import_jobs j
     WHERE j.id = v_snapshot.source_import_job_id
       AND j.organization_id = v_org
       AND j.job_type = 'product_units'
       AND j.status IN ('completed', 'completed_with_warnings')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'snapshot source job is not an accepted ProductUnits import';
  END IF;

  SELECT count(*)::integer INTO v_row_count
    FROM public.onyx_snapshot_rows r
   WHERE r.snapshot_id = v_snapshot.id
     AND r.organization_id = v_org;

  IF v_row_count = 0 OR v_row_count <> v_snapshot.row_count OR v_row_count > 5000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'snapshot row count is empty, inconsistent, or exceeds the 5000-row application limit';
  END IF;

  -- Serialize independent snapshots targeting the same products BEFORE reading
  -- current conversions. save_product_unit_conversions also locks the product,
  -- but taking that later would allow a stale pre-lock merge payload to overwrite
  -- another snapshot's committed unit additions.
  PERFORM p.id
    FROM public.products p
    JOIN (
      SELECT DISTINCT
             pg_catalog.upper(pg_catalog.btrim(coalesce(
               nullif(pg_catalog.btrim(r.data->>'item_code'), ''),
               nullif(pg_catalog.btrim(pg_catalog.split_part(coalesce(r.canonical_key, ''), '::', 1)), ''),
               ''
             ))) AS item_code
        FROM public.onyx_snapshot_rows r
       WHERE r.snapshot_id = v_snapshot.id
         AND r.organization_id = v_org
    ) source
      ON pg_catalog.upper(pg_catalog.btrim(p.item_code)) = source.item_code
   WHERE p.organization_id = v_org
     AND source.item_code <> ''
   ORDER BY p.id
   FOR UPDATE OF p;

  FOR v_row IN
    SELECT r.* FROM public.onyx_snapshot_rows r
     WHERE r.snapshot_id = v_snapshot.id
       AND r.organization_id = v_org
     ORDER BY r.row_number, r.id
  LOOP
    v_error_reason := NULL;

    IF v_row.status IS NULL OR v_row.status NOT IN ('valid', 'warning') THEN
      v_error_reason := 'source_row_not_valid';
    ELSE
      v_item_code := pg_catalog.upper(pg_catalog.btrim(coalesce(v_row.data->>'item_code', v_row.canonical_key, '')));
      v_unit_code := pg_catalog.upper(pg_catalog.btrim(coalesce(v_row.data->>'unit_code', '')));
      v_unit_name := pg_catalog.btrim(coalesce(v_row.data->>'unit_name', ''));
      v_factor_text := pg_catalog.btrim(coalesce(v_row.data->>'conversion_factor', ''));
      v_base_flag := pg_catalog.lower(pg_catalog.btrim(coalesce(v_row.data->>'is_base_unit', '')));

      IF v_item_code = '' OR pg_catalog.length(v_item_code) > 100
         OR v_unit_code = '' OR pg_catalog.length(v_unit_code) > 80
         OR v_unit_name = '' OR pg_catalog.length(v_unit_name) > 40 THEN
        v_error_reason := 'product_code_unit_code_or_unit_name_missing_or_invalid';
      ELSIF v_factor_text = '' OR v_factor_text !~ '^[0-9]{1,7}([.]0+)?$' THEN
        v_error_reason := 'conversion_factor_must_be_a_positive_integer';
      ELSE
        v_factor := v_factor_text::numeric;
        IF v_base_flag IN ('true', '1', 'yes', 'y', 'نعم', 'نعم، وحدة أساسية') THEN
          v_is_base := true;
        ELSIF v_base_flag IN ('false', '0', 'no', 'n', 'لا', '') THEN
          v_is_base := false;
        ELSE
          v_error_reason := 'is_base_unit_flag_is_not_a_recognized_boolean';
        END IF;

        IF v_error_reason IS NULL THEN
          SELECT count(*)::integer,
                 (pg_catalog.array_agg(p.id ORDER BY p.id))[1],
                 (pg_catalog.array_agg(p.unit ORDER BY p.id))[1]
            INTO v_product_matches, v_product_id, v_base_unit
            FROM public.products p
           WHERE p.organization_id = v_org
             AND pg_catalog.upper(pg_catalog.btrim(p.item_code)) = v_item_code;
          IF coalesce(v_product_matches, 0) = 0 THEN
            v_error_reason := 'product_code_not_found_apply_products_snapshot_first';
          ELSIF v_product_matches <> 1 THEN
            v_error_reason := 'product_code_matches_multiple_products_in_organization';
          ELSIF pg_catalog.lower(v_unit_name) = pg_catalog.lower(pg_catalog.btrim(v_base_unit)) THEN
            IF v_factor = 1 THEN
              v_is_base := true;
            ELSE
              v_error_reason := 'base_unit_row_must_have_conversion_factor_one';
            END IF;
          ELSIF v_is_base THEN
            v_error_reason := 'declared_base_unit_does_not_match_product_base_unit';
          ELSIF v_factor < 2 OR v_factor > 1000000 OR v_factor <> pg_catalog.trunc(v_factor) THEN
            v_error_reason := 'alternate_unit_factor_must_be_an_integer_between_2_and_1000000';
          END IF;

          IF v_error_reason IS NULL AND v_is_base THEN
            v_base_rows_skipped := v_base_rows_skipped + 1;
          ELSIF v_error_reason IS NULL THEN
            v_source_key := v_product_id::text || ':' || v_unit_code;
            v_name_key := v_product_id::text || ':' || pg_catalog.lower(v_unit_name);

            IF v_source_key = ANY(v_seen_source_keys) THEN
              v_error_reason := 'duplicate_product_unit_code_in_source_workbook';
            ELSIF v_name_key = ANY(v_seen_unit_names) THEN
              v_error_reason := 'duplicate_product_unit_name_in_source_workbook';
            ELSE
              v_seen_source_keys := pg_catalog.array_append(v_seen_source_keys, v_source_key);
              v_seen_unit_names := pg_catalog.array_append(v_seen_unit_names, v_name_key);

              v_product_key := v_product_id::text;
              IF NOT (v_product_units ? v_product_key) THEN
                SELECT coalesce(
                  pg_catalog.jsonb_agg(
                    pg_catalog.jsonb_build_object(
                      'unit_name', u.unit_name,
                      'base_units_per_unit', u.base_units_per_unit
                    ) ORDER BY pg_catalog.lower(u.unit_name)
                  ),
                  '[]'::jsonb
                )
                INTO v_merged
                FROM public.product_unit_conversions u
                WHERE u.organization_id = v_org AND u.product_id = v_product_id;
              ELSE
                v_merged := v_product_units->v_product_key;
              END IF;

              SELECT EXISTS (
                SELECT 1
                  FROM pg_catalog.jsonb_array_elements(v_merged) unit_row
                 WHERE pg_catalog.lower(unit_row->>'unit_name') = pg_catalog.lower(v_unit_name)
              ) INTO v_existing_name;

              v_existing_factor := NULL;
              IF v_existing_name THEN
                SELECT nullif(unit_row->>'base_units_per_unit', '')::integer
                  INTO v_existing_factor
                  FROM pg_catalog.jsonb_array_elements(v_merged) unit_row
                 WHERE pg_catalog.lower(unit_row->>'unit_name') = pg_catalog.lower(v_unit_name)
                 LIMIT 1;
                IF v_existing_factor = v_factor::integer THEN
                  v_units_unchanged := v_units_unchanged + 1;
                ELSE
                  v_units_updated := v_units_updated + 1;
                END IF;
              ELSE
                IF pg_catalog.jsonb_array_length(v_merged) >= 20 THEN
                  v_error_reason := 'product_already_has_twenty_alternate_units';
                ELSE
                  v_units_created := v_units_created + 1;
                END IF;
              END IF;

              IF v_error_reason IS NULL THEN
                SELECT coalesce(
                  pg_catalog.jsonb_agg(unit_row ORDER BY pg_catalog.lower(unit_row->>'unit_name')),
                  '[]'::jsonb
                )
                INTO v_merged
                FROM pg_catalog.jsonb_array_elements(v_merged) unit_row
                WHERE pg_catalog.lower(unit_row->>'unit_name') <> pg_catalog.lower(v_unit_name);

                v_merged := v_merged || pg_catalog.jsonb_build_array(
                  pg_catalog.jsonb_build_object(
                    'unit_name', v_unit_name,
                    'base_units_per_unit', v_factor::integer
                  )
                );
                v_product_units := pg_catalog.jsonb_set(
                  v_product_units,
                  ARRAY[v_product_key],
                  v_merged,
                  true
                );
                IF NOT (v_product_id = ANY(v_product_ids)) THEN
                  v_product_ids := pg_catalog.array_append(v_product_ids, v_product_id);
                END IF;
                v_rows_applied := v_rows_applied + 1;

                IF nullif(pg_catalog.btrim(coalesce(v_row.data->>'unit_cost_price', '')), '') IS NOT NULL
                   OR nullif(pg_catalog.btrim(coalesce(v_row.data->>'unit_selling_price', '')), '') IS NOT NULL
                   OR nullif(pg_catalog.btrim(coalesce(v_row.data->>'barcode', '')), '') IS NOT NULL
                   OR nullif(pg_catalog.btrim(coalesce(v_row.data->>'sales_allowed', '')), '') IS NOT NULL
                   OR nullif(pg_catalog.btrim(coalesce(v_row.data->>'purchase_allowed', '')), '') IS NOT NULL
                   OR nullif(pg_catalog.btrim(coalesce(v_row.data->>'default_sales_unit', '')), '') IS NOT NULL
                   OR nullif(pg_catalog.btrim(coalesce(v_row.data->>'default_purchase_unit', '')), '') IS NOT NULL
                   OR nullif(pg_catalog.btrim(coalesce(v_row.data->>'unit_name_en', '')), '') IS NOT NULL
                   OR nullif(pg_catalog.btrim(coalesce(v_row.data->>'is_active', '')), '') IS NOT NULL THEN
                  v_metadata_pending := v_metadata_pending + 1;
                  IF pg_catalog.jsonb_array_length(v_errors) < 50 THEN
                    v_errors := v_errors || pg_catalog.jsonb_build_array(
                      pg_catalog.jsonb_build_object(
                        'row_number', v_row.row_number,
                        'reason', 'unit_conversion_applied_but_source_price_barcode_and_usage_flags_remain_review_only'
                      )
                    );
                  END IF;
                END IF;
              END IF;
            END IF;
          END IF;
        END IF;
      END IF;
    END IF;

    IF v_error_reason IS NOT NULL THEN
      v_rejected := v_rejected + 1;
      IF pg_catalog.jsonb_array_length(v_errors) < 50 THEN
        v_errors := v_errors || pg_catalog.jsonb_build_array(
          pg_catalog.jsonb_build_object(
            'row_number', v_row.row_number,
            'reason', v_error_reason
          )
        );
      END IF;
    END IF;
  END LOOP;

  IF v_rows_applied = 0 AND v_base_rows_skipped = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'no valid ProductUnits rows matched active products; approve Products first and correct the rejected rows';
  END IF;

  FOREACH v_product_id IN ARRAY v_product_ids LOOP
    PERFORM public.save_product_unit_conversions(v_product_id, v_product_units->v_product_id::text);
  END LOOP;

  v_result := pg_catalog.jsonb_build_object(
    'snapshot_id', p_snapshot_id,
    'status', 'applied',
    'source_rows', v_row_count,
    'product_count', pg_catalog.cardinality(v_product_ids),
    'unit_rows_applied', v_rows_applied,
    'units_created', v_units_created,
    'units_updated', v_units_updated,
    'units_unchanged', v_units_unchanged,
    'base_unit_rows_skipped', v_base_rows_skipped,
    'metadata_rows_pending_review', v_metadata_pending,
    'rejected', v_rejected,
    'row_errors_truncated', v_rejected + v_metadata_pending > pg_catalog.jsonb_array_length(v_errors),
    'row_errors', v_errors,
    'idempotent_replay', false
  );

  INSERT INTO public.onyx_product_unit_import_applications (
    organization_id, snapshot_id, source_import_job_id, created_by, result
  ) VALUES (
    v_org, p_snapshot_id, v_snapshot.source_import_job_id, v_actor, v_result
  );

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_actor, 'catalog.product_units_imported', 'onyx_snapshot', p_snapshot_id, '{}'::jsonb, v_result
  );

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.apply_onyx_product_unit_snapshot(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_onyx_product_unit_snapshot(uuid) TO authenticated;
COMMENT ON FUNCTION public.ensure_onyx_product_unit_import_profile() IS
  'Creates an organization-scoped immutable Onyx ProductUnits import profile; it stages conversion rows only.';
COMMENT ON FUNCTION public.apply_onyx_product_unit_snapshot(uuid) IS
  'Applies ready ProductUnits snapshots with strict product resolution, integer conversion validation, merge-preservation of existing alternate units, replay protection and audit history. Source unit pricing/barcodes/usage flags remain review-only.';

-- SOURCE: 20261117200000_inventory_batch_products_reader.sql
CREATE OR REPLACE FUNCTION public.list_inventory_batch_products(p_warehouse_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid; v_items jsonb;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p
 WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='authenticated active profile required'; END IF;
 IF p_warehouse_id IS NULL OR NOT public.current_actor_has_capability('inventory.read_balance',p_warehouse_id) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory.read_balance capability and assigned warehouse required'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.warehouses w WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active) THEN
  RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='warehouse unavailable in current organization'; END IF;
 SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
  'product_id',p.id,'item_code',p.item_code,'product_name',p.name,'unit',p.unit
 ) ORDER BY p.name,p.item_code,p.id),'[]'::jsonb)
 INTO v_items FROM public.inventory_balances ib
 JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org
 WHERE ib.warehouse_id=p_warehouse_id AND ib.quantity_on_hand>0;
 RETURN pg_catalog.jsonb_build_object('items',v_items,'warehouse_id',p_warehouse_id,'as_of',pg_catalog.now());
END;
$function$;
REVOKE ALL ON FUNCTION public.list_inventory_batch_products(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_inventory_batch_products(uuid) TO authenticated;
COMMENT ON FUNCTION public.list_inventory_batch_products(uuid) IS
 'Returns product identity only for positive inventory balances in a warehouse the caller can read; no cost or price is exposed.';

-- SOURCE: 20261117210000_storefront_visual_artwork_management.sql
ALTER TABLE public.categories
  ADD COLUMN IF NOT EXISTS icon text;
DO $block$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid='public.categories'::regclass
      AND conname='categories_storefront_artwork_key_check'
  ) THEN
    ALTER TABLE public.categories
      ADD CONSTRAINT categories_storefront_artwork_key_check
      CHECK (icon IS NULL OR icon IN ('food','beverage','cleaning','personal-care','electrical','tools','stationery','general'));
  END IF;
END
$block$;
ALTER TABLE public.storefront_announcements
  ADD COLUMN IF NOT EXISTS visual_key text NOT NULL DEFAULT 'general';
DO $block$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid='public.storefront_announcements'::regclass
      AND conname='storefront_announcements_visual_key_check'
  ) THEN
    ALTER TABLE public.storefront_announcements
      ADD CONSTRAINT storefront_announcements_visual_key_check
      CHECK (visual_key IN ('food','beverage','cleaning','personal-care','electrical','tools','stationery','general'));
  END IF;
END
$block$;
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
      'theme_primary','theme_accent','hero_title','hero_subtitle','hero_artwork',
      'store_name','store_tagline','store_phone','store_email','store_address',
      'ticker_enabled','ticker_messages'
    );

  RETURN v_settings;
END
$function$;
REVOKE ALL ON FUNCTION public.get_public_storefront_settings() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_storefront_settings() TO anon, authenticated;
DROP FUNCTION IF EXISTS public.get_public_storefront_categories();
CREATE FUNCTION public.get_public_storefront_categories()
RETURNS TABLE (
  id uuid,
  name text,
  code text,
  parent_id uuid,
  sort_order integer,
  is_active boolean,
  icon text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT c.id,c.name,c.code,c.parent_id,c.sort_order,c.is_active,
    CASE WHEN c.icon IN ('food','beverage','cleaning','personal-care','electrical','tools','stationery','general')
      THEN c.icon ELSE NULL END AS icon
  FROM public.categories AS c
  WHERE c.organization_id = public.public_storefront_organization_id()
    AND c.is_active = true
  ORDER BY c.sort_order ASC,c.name ASC,c.id ASC;
$function$;
REVOKE ALL ON FUNCTION public.get_public_storefront_categories() FROM PUBLIC, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_public_storefront_categories() TO anon;
CREATE OR REPLACE FUNCTION public.set_admin_catalog_category_artwork(
  p_category_id uuid,
  p_artwork_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_category public.categories%ROWTYPE;
  v_changed boolean;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       JOIN public.user_roles AS r ON r.profile_id=p.id
       WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=v_org AND p.is_active=true
         AND r.role IN ('admin','manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active admin or manager profile required to change category artwork';
  END IF;

  IF p_category_id IS NULL OR p_artwork_key IS NULL
     OR p_artwork_key NOT IN ('food','beverage','cleaning','personal-care','electrical','tools','stationery','general') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='category artwork key is not supported';
  END IF;

  SELECT c.* INTO v_category
  FROM public.categories AS c
  WHERE c.id=p_category_id AND c.organization_id=v_org AND c.is_active=true
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='active category not found in organization';
  END IF;

  v_changed := v_category.icon IS DISTINCT FROM p_artwork_key;
  IF v_changed THEN
    UPDATE public.categories AS c SET icon=p_artwork_key
    WHERE c.id=p_category_id AND c.organization_id=v_org;

    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES (
      v_org,v_actor,'catalog.category_artwork_changed','category',p_category_id,
      pg_catalog.jsonb_build_object('name',v_category.name,'artwork_key',v_category.icon),
      pg_catalog.jsonb_build_object('name',v_category.name,'artwork_key',p_artwork_key)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object('id',p_category_id,'artwork_key',p_artwork_key,'changed',v_changed);
END
$function$;
REVOKE ALL ON FUNCTION public.set_admin_catalog_category_artwork(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_admin_catalog_category_artwork(uuid,text) TO authenticated;
DROP FUNCTION IF EXISTS public.get_storefront_announcements();
CREATE FUNCTION public.get_storefront_announcements()
RETURNS TABLE (
  id uuid,title text,content text,href text,color text,priority integer,
  starts_at timestamptz,ends_at timestamptz,audience text,visual_key text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid := public.public_storefront_organization_id();
  v_is_customer boolean := false;
  v_is_staff boolean := false;
BEGIN
  IF v_organization_id IS NULL THEN RETURN; END IF;
  IF auth.uid() IS NOT NULL THEN
    SELECT EXISTS (
      SELECT 1 FROM public.profiles AS p JOIN public.user_roles AS r ON r.profile_id=p.id
      WHERE p.auth_user_id=auth.uid() AND p.organization_id=v_organization_id AND p.is_active=true AND r.role='customer'
    ) INTO v_is_customer;
    SELECT EXISTS (
      SELECT 1 FROM public.profiles AS p JOIN public.user_roles AS r ON r.profile_id=p.id
      WHERE p.auth_user_id=auth.uid() AND p.organization_id=v_organization_id AND p.is_active=true
        AND r.role IN ('admin','manager','staff','accountant')
    ) INTO v_is_staff;
  END IF;
  RETURN QUERY
  SELECT a.id,a.title,a.content,a.href,a.color,a.priority,a.starts_at,a.ends_at,a.audience,a.visual_key
  FROM public.storefront_announcements AS a
  WHERE a.organization_id=v_organization_id AND a.is_active=true
    AND (a.starts_at IS NULL OR a.starts_at<=pg_catalog.now())
    AND (a.ends_at IS NULL OR a.ends_at>pg_catalog.now())
    AND (a.audience='all' OR (a.audience='customers' AND v_is_customer) OR (a.audience='staff' AND v_is_staff))
  ORDER BY a.priority ASC,a.created_at DESC,a.id LIMIT 10;
END
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_announcements() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_storefront_announcements() TO anon,authenticated;
DROP FUNCTION IF EXISTS public.get_admin_storefront_announcements();
CREATE FUNCTION public.get_admin_storefront_announcements()
RETURNS TABLE (
  id uuid,title text,content text,href text,color text,priority integer,is_active boolean,
  starts_at timestamptz,ends_at timestamptz,audience text,created_at timestamptz,updated_at timestamptz,visual_key text
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid:=public.current_organization_id();
  v_profile_id uuid:=public.current_profile_id();
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p JOIN public.user_roles AS r ON r.profile_id=p.id
    WHERE p.id=v_profile_id AND p.organization_id=v_organization_id AND p.is_active=true AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Storefront announcement management requires an active admin or manager';
  END IF;
  RETURN QUERY SELECT a.id,a.title,a.content,a.href,a.color,a.priority,a.is_active,
    a.starts_at,a.ends_at,a.audience,a.created_at,a.updated_at,a.visual_key
  FROM public.storefront_announcements AS a
  WHERE a.organization_id=v_organization_id
  ORDER BY a.priority ASC,a.created_at DESC,a.id;
END
$function$;
REVOKE ALL ON FUNCTION public.get_admin_storefront_announcements() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_admin_storefront_announcements() TO authenticated;
CREATE OR REPLACE FUNCTION public.save_storefront_announcement(
  p_announcement_id uuid,
  p_title text,
  p_content text,
  p_href text,
  p_color text,
  p_priority integer,
  p_is_active boolean,
  p_starts_at timestamptz,
  p_ends_at timestamptz,
  p_audience text,
  p_visual_key text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid:=public.current_organization_id();
  v_profile_id uuid:=public.current_profile_id();
  v_title text:=btrim(coalesce(p_title,''));
  v_content text:=nullif(btrim(coalesce(p_content,'')),'');
  v_href text:=nullif(btrim(coalesce(p_href,'')),'');
  v_id uuid:=p_announcement_id;
  v_old jsonb;
  v_row public.storefront_announcements%ROWTYPE;
  v_action text;
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p JOIN public.user_roles AS r ON r.profile_id=p.id
    WHERE p.id=v_profile_id AND p.organization_id=v_organization_id AND p.is_active=true AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Storefront announcement writes require an active admin or manager';
  END IF;
  IF char_length(v_title) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement title must contain 1 to 120 characters';
  END IF;
  IF v_content IS NOT NULL AND char_length(v_content)>600 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement content must not exceed 600 characters';
  END IF;
  IF v_href IS NOT NULL AND NOT (
    (left(v_href,1)='/' AND left(v_href,2)<>'//') OR
    (v_href LIKE 'https://%' AND char_length(v_href)>8 AND v_href !~ '[[:space:]]')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement link must be an internal path or HTTPS URL';
  END IF;
  IF p_color IS NULL OR p_color !~ '^#[0-9A-Fa-f]{6}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement color must be a six-digit hex color';
  END IF;
  IF p_priority IS NULL OR p_priority NOT BETWEEN 0 AND 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement priority must be an integer from 0 to 10000';
  END IF;
  IF p_audience IS NULL OR p_audience NOT IN ('all','customers','staff') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement audience is not supported';
  END IF;
  IF p_visual_key IS NULL OR p_visual_key NOT IN ('food','beverage','cleaning','personal-care','electrical','tools','stationery','general') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement artwork key is not supported';
  END IF;
  IF p_starts_at IS NOT NULL AND p_ends_at IS NOT NULL AND p_ends_at<=p_starts_at THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement end must be after its start';
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO public.storefront_announcements(
      organization_id,title,content,href,color,priority,is_active,starts_at,ends_at,audience,visual_key,created_by,updated_by
    ) VALUES (
      v_organization_id,v_title,v_content,v_href,p_color,p_priority,coalesce(p_is_active,false),
      p_starts_at,p_ends_at,p_audience,p_visual_key,v_profile_id,v_profile_id
    ) RETURNING * INTO v_row;
    v_id:=v_row.id;
    v_action:='storefront_announcement.created';
  ELSE
    SELECT pg_catalog.to_jsonb(a) INTO v_old
    FROM public.storefront_announcements AS a
    WHERE a.id=v_id AND a.organization_id=v_organization_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='Announcement not found for this organization';
    END IF;
    UPDATE public.storefront_announcements AS a SET
      title=v_title,content=v_content,href=v_href,color=p_color,priority=p_priority,
      is_active=coalesce(p_is_active,false),starts_at=p_starts_at,ends_at=p_ends_at,
      audience=p_audience,visual_key=p_visual_key,updated_by=v_profile_id,updated_at=pg_catalog.now()
    WHERE a.id=v_id AND a.organization_id=v_organization_id
    RETURNING a.* INTO v_row;
    v_action:='storefront_announcement.updated';
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_organization_id,v_profile_id,v_action,'storefront_announcement',v_id,v_old,pg_catalog.to_jsonb(v_row));
  RETURN v_id;
END
$function$;
REVOKE ALL ON FUNCTION public.save_storefront_announcement(uuid,text,text,text,text,integer,boolean,timestamptz,timestamptz,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_storefront_announcement(uuid,text,text,text,text,integer,boolean,timestamptz,timestamptz,text,text) TO authenticated;
NOTIFY pgrst, 'reload schema';

-- SOURCE: 20261117211000_onyx_stock_balance_import_profile.sql
CREATE OR REPLACE FUNCTION public.ensure_onyx_stock_balance_import_profile()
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
      MESSAGE = 'صلاحية المدير النشط مطلوبة لتهيئة ملف استيراد أرصدة المخزون';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':import-profile:onyx-stock-balances', 0)
  );

  SELECT ip.id INTO v_profile_id
    FROM public.import_profiles ip
   WHERE ip.organization_id = v_org
     AND ip.profile_name = 'Onyx Pro Stock Balances'
     AND ip.report_type = 'inventory_stock'
     AND ip.matching_key = 'warehouse_item_key'
     AND ip.required_columns = '["item_code","quantity","warehouse_code","as_of_date"]'::jsonb
     AND ip.status = 'active'
   ORDER BY ip.version DESC
   LIMIT 1;

  IF v_profile_id IS NOT NULL THEN
    RETURN v_profile_id;
  END IF;

  SELECT coalesce(max(ip.version), 0) + 1 INTO v_next_version
    FROM public.import_profiles ip
   WHERE ip.organization_id = v_org
     AND ip.profile_name = 'Onyx Pro Stock Balances';

  INSERT INTO public.import_profiles (
    organization_id, profile_name, report_type, source, version,
    required_columns, optional_columns, ignored_columns, synonyms,
    transformation_rules, validation_rules, matching_key, merge_strategy,
    date_rules, is_full_dataset, status, created_by, published_at
  ) VALUES (
    v_org, 'Onyx Pro Stock Balances', 'inventory_stock', 'onyx_pro', v_next_version,
    '["item_code","quantity","warehouse_code","as_of_date"]'::jsonb,
    '["branch_code","location_code","quantity_reserved","quantity_available","quantity_incoming","quantity_damaged","quantity_in_transit","opening_quantity","opening_cost","average_unit_cost","total_stock_value","currency_code","external_id","external_code","notes"]'::jsonb,
    '[]'::jsonb, '{}'::jsonb, '[]'::jsonb,
    '[{"field":"quantity","rule":"numeric","message":"كمية الرصيد يجب أن تكون رقمًا صالحًا."},{"field":"quantity","rule":"min","value":0,"message":"كمية الرصيد لا يمكن أن تكون سالبة."},{"field":"as_of_date","rule":"required","message":"تاريخ لقطة الرصيد مطلوب."}]'::jsonb,
    'warehouse_item_key', 'manual_review', '{}'::jsonb, false,
    'active', v_actor, pg_catalog.now()
  )
  RETURNING id INTO v_profile_id;

  RETURN v_profile_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.ensure_onyx_stock_balance_import_profile() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_onyx_stock_balance_import_profile() TO authenticated;
COMMENT ON FUNCTION public.ensure_onyx_stock_balance_import_profile() IS
  'Creates or reuses a tenant-scoped immutable profile for Onyx StockBalances snapshots. The canonical identity is warehouse_code + item_code, so one product may legitimately appear in multiple warehouses. It stages a source snapshot only; protected warehouse reconciliation remains a separate preview/apply command.';

-- SOURCE: 20261117230000_storefront_cart_product_details.sql
CREATE OR REPLACE FUNCTION public.get_storefront_cart_product_details(
  p_product_ids uuid[]
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_context jsonb;
  v_organization_id uuid;
  v_warehouse_id uuid;
  v_product_ids uuid[] := coalesce(p_product_ids, ARRAY[]::uuid[]);
  v_unique_count integer;
  v_items jsonb := '[]'::jsonb;
BEGIN
  IF pg_catalog.cardinality(v_product_ids) > 100
     OR pg_catalog.array_position(v_product_ids, NULL) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'cart product lookup accepts at most 100 non-null product IDs';
  END IF;

  SELECT pg_catalog.count(DISTINCT requested.product_id)::integer
    INTO v_unique_count
    FROM pg_catalog.unnest(v_product_ids) AS requested(product_id);

  IF v_unique_count <> pg_catalog.cardinality(v_product_ids) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'cart product lookup does not accept duplicate product IDs';
  END IF;

  IF auth.uid() IS NULL THEN
    v_context := public.get_public_storefront_context();
  ELSE
    v_context := public.get_current_tenant_context();
  END IF;

  v_organization_id := nullif(v_context ->> 'organization_id', '')::uuid;
  v_warehouse_id := nullif(v_context ->> 'warehouse_id', '')::uuid;

  IF v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1
      FROM public.organizations AS organization
     WHERE organization.id = v_organization_id
       AND organization.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active storefront organization is required';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', product.id,
        'category_id', product.category_id,
        'brand_id', NULL,
        'name', product.name,
        'name_en', product.name_en,
        'item_code', product.item_code,
        'sku', product.sku,
        'barcode', product.barcode,
        'unit', product.unit,
        'description', product.description,
        'image_url', product.image_url,
        'is_active', true,
        'is_featured', product.is_featured,
        'sort_order', product.sort_order,
        'min_order_quantity', product.min_order_quantity,
        'order_quantity_multiple', product.order_quantity_multiple,
        'status', product.status,
        'created_at', product.created_at,
        -- Cart rendering does not need price data. The dedicated pricing-preview
        -- RPC remains responsible for any authorized price disclosure.
        'display_price', NULL,
        'inventory',
          CASE WHEN inventory.product_id IS NULL THEN NULL
            ELSE pg_catalog.jsonb_build_object(
              'product_id', product.id,
              'quantity_available', inventory.quantity_available
            )
          END
      )
      ORDER BY requested.ordinality
    ),
    '[]'::jsonb
  )
    INTO v_items
    FROM pg_catalog.unnest(v_product_ids) WITH ORDINALITY AS requested(product_id, ordinality)
    JOIN public.products AS product
      ON product.id = requested.product_id
     AND product.organization_id = v_organization_id
     AND product.status = 'active'
    LEFT JOIN LATERAL (
      SELECT balance.product_id, balance.quantity_available
        FROM public.inventory_balances AS balance
        JOIN public.warehouses AS warehouse
          ON warehouse.id = balance.warehouse_id
         AND warehouse.organization_id = v_organization_id
         AND warehouse.is_active = true
       WHERE balance.product_id = product.id
         AND balance.warehouse_id = v_warehouse_id
       ORDER BY balance.id
       LIMIT 1
    ) AS inventory ON true;

  RETURN pg_catalog.jsonb_build_object('items', v_items);
END;
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_cart_product_details(uuid[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_storefront_cart_product_details(uuid[]) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_cart_product_details(uuid[]) IS
  'Returns only active same-tenant product display fields and selected-warehouse availability for up to 100 cart product IDs. Does not load the full catalogue or resolve prices; prices remain on the authorized pricing-preview RPC.';

-- SOURCE: 20261117240000_inventory_transfer_replay_scope_guard.sql
DO $transfer_scope_guard$
DECLARE
  v_function record;
  v_source_arg text;
  v_destination_arg text;
  v_definition text;
  v_guard text;
  v_guard_position integer;
  v_replay_lock_position integer;
  v_guarded_count integer := 0;
BEGIN
  FOR v_function IN
    SELECT p.oid,p.proname,p.proargnames
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
     WHERE n.nspname='public'
       AND p.proname IN ('transfer_inventory','transfer_inventory_batch')
  LOOP
    SELECT arg_name INTO v_source_arg
      FROM unnest(v_function.proargnames) WITH ORDINALITY AS args(arg_name,ordinality)
     WHERE arg_name ~* '(source|from).*warehouse|warehouse.*(source|from)'
     ORDER BY ordinality LIMIT 1;

    SELECT arg_name INTO v_destination_arg
      FROM unnest(v_function.proargnames) WITH ORDINALITY AS args(arg_name,ordinality)
     WHERE arg_name ~* '(destination|dest|to).*warehouse|warehouse.*(destination|dest|to)'
     ORDER BY ordinality LIMIT 1;

    IF v_source_arg IS NULL OR v_destination_arg IS NULL THEN
      RAISE EXCEPTION 'cannot identify source/destination warehouse parameters for public.%',v_function.proname;
    END IF;

    v_guard := 'PERFORM public.assert_inventory_transfer_scope_v2('
      || pg_catalog.quote_ident(v_source_arg) || ','
      || pg_catalog.quote_ident(v_destination_arg) || ');';
    v_definition := pg_catalog.pg_get_functiondef(v_function.oid);

    IF pg_catalog.strpos(v_definition,'PERFORM public.assert_inventory_transfer_scope_v2(')=0 THEN
      v_definition := pg_catalog.regexp_replace(
        v_definition,
        E'(?m)^([[:blank:]]*)BEGIN([[:blank:]]*)$',
        E'\\1BEGIN\\2\n  ' || v_guard,
        'i'
      );
      IF pg_catalog.strpos(v_definition,'PERFORM public.assert_inventory_transfer_scope_v2(')=0 THEN
        RAISE EXCEPTION 'failed to insert warehouse scope guard into public.%',v_function.proname;
      END IF;
      EXECUTE v_definition;
    END IF;

    SELECT pg_catalog.pg_get_functiondef(p.oid)
      INTO v_definition
      FROM pg_catalog.pg_proc p
     WHERE p.oid=v_function.oid;
    v_guard_position := pg_catalog.strpos(v_definition,'PERFORM public.assert_inventory_transfer_scope_v2(');
    v_replay_lock_position := pg_catalog.strpos(v_definition,'pg_advisory_xact_lock');
    IF v_guard_position=0 OR v_replay_lock_position=0 OR v_guard_position>v_replay_lock_position THEN
      RAISE EXCEPTION 'warehouse scope guard is missing or follows the idempotency lock in public.%',v_function.proname;
    END IF;
    v_guarded_count := v_guarded_count+1;
  END LOOP;

  IF v_guarded_count<>2 THEN
    RAISE EXCEPTION 'expected to harden both inventory transfer RPCs; guarded %',v_guarded_count;
  END IF;
END
$transfer_scope_guard$;
NOTIFY pgrst, 'reload schema';
