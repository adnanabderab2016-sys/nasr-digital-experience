-- SOURCE: 20261024145000_ai_fallback_decision_reject_null.sql
CREATE OR REPLACE FUNCTION public.complete_ai_gateway_usage(
  p_reservation_id uuid,p_input_tokens bigint,p_output_tokens bigint,p_actual_cost numeric,p_execution_time_ms bigint,
  p_provider text,p_model_name text,p_result_status text,p_fallback_used boolean
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_res public.ai_usage_reservations%ROWTYPE;
BEGIN
  IF coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role' AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='trusted AI gateway required';
  END IF;
  IF p_fallback_used IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='AI fallback decision must be explicit';
  END IF;
  IF p_reservation_id IS NULL OR p_input_tokens IS NULL OR p_input_tokens<0 OR p_input_tokens>2000000
     OR p_output_tokens IS NULL OR p_output_tokens<0 OR p_output_tokens>100000
     OR p_actual_cost IS NULL OR p_actual_cost<0 OR p_actual_cost>10000
     OR p_execution_time_ms IS NULL OR p_execution_time_ms<0 OR p_execution_time_ms>600000
     OR p_provider IS NULL OR p_provider NOT IN ('openai_compatible','gemini','quota_gate')
     OR length(coalesce(p_model_name,''))>180 OR p_result_status IS NULL OR p_result_status NOT IN ('completed','failed','fallback') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='AI usage completion input is invalid';
  END IF;
  SELECT r.* INTO v_res FROM public.ai_usage_reservations r WHERE r.id=p_reservation_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='AI reservation not found'; END IF;
  IF v_res.status='completed' THEN RETURN jsonb_build_object('status','already_completed','request_id',v_res.request_id); END IF;
  IF v_res.status<>'reserved' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='AI reservation is not active'; END IF;
  UPDATE public.ai_usage_reservations SET status='completed',completed_at=now() WHERE id=v_res.id;
  INSERT INTO public.ai_usage_ledger(organization_id,request_id,model_name,input_tokens,output_tokens,estimated_cost,execution_time_ms,fallback_used,result_status)
  VALUES(v_res.organization_id,v_res.request_id,left(p_provider||'/'||coalesce(nullif(p_model_name,''),v_res.model_name),180),
    p_input_tokens,p_output_tokens,p_actual_cost,p_execution_time_ms,p_fallback_used,p_result_status)
  ON CONFLICT (organization_id,request_id) DO NOTHING;
  RETURN jsonb_build_object('status','completed','request_id',v_res.request_id,'result_status',p_result_status);
END;
$function$;
CREATE OR REPLACE FUNCTION public.complete_ai_gateway_usage_v2(
 p_reservation_id uuid,p_input_tokens bigint,p_output_tokens bigint,p_estimated_cost numeric,p_execution_time_ms bigint,p_provider text,p_model_name text,p_result_status text,p_fallback_used boolean,
 p_observed_input_tokens bigint,p_observed_output_tokens bigint,p_usage_measurement_status text,p_provider_attempts jsonb
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_res public.ai_usage_reservations%ROWTYPE; v_attempt jsonb; v_completion jsonb; v_rows integer:=0; v_success integer:=0; v_failed integer:=0; v_in bigint:=0; v_out bigint:=0;
BEGIN
 IF coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role' AND session_user NOT IN('postgres','supabase_admin') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='trusted AI gateway required'; END IF;
 IF p_fallback_used IS NULL THEN
  RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='AI fallback decision must be explicit';
 END IF;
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

-- SOURCE: 20261024151500_customer_payment_record_audit.sql
CREATE OR REPLACE FUNCTION public.audit_customer_payment_recorded()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_currency text;
BEGIN
  SELECT i.currency
    INTO v_currency
    FROM public.customer_invoices i
   WHERE i.id = NEW.invoice_id
     AND i.organization_id = NEW.organization_id
     AND i.customer_id = NEW.customer_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'customer payment must match its invoice organization and customer';
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,
    actor_id,
    action,
    entity_type,
    entity_id,
    old_value,
    new_value
  )
  VALUES (
    NEW.organization_id,
    NEW.created_by,
    'customer_payment.recorded',
    'customer_payment',
    NEW.id,
    '{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'invoice_id', NEW.invoice_id,
      'customer_id', NEW.customer_id,
      'amount', NEW.amount::text,
      'currency', v_currency,
      'payment_method', NEW.payment_method,
      'reference', NEW.reference,
      'paid_at', NEW.paid_at,
      'idempotency_key_present', NEW.idempotency_key IS NOT NULL
    )
  );

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.audit_customer_payment_recorded() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS customer_payment_recorded_audit ON public.customer_payments;
CREATE TRIGGER customer_payment_recorded_audit
AFTER INSERT ON public.customer_payments
FOR EACH ROW
EXECUTE FUNCTION public.audit_customer_payment_recorded();
COMMENT ON FUNCTION public.audit_customer_payment_recorded() IS
  'Writes a tenant-scoped audit event for each inserted customer payment; records the source amount/currency and never stores the raw idempotency key or payment notes.';

-- SOURCE: 20261024153000_import_quality_valid_row_scoring.sql
CREATE OR REPLACE FUNCTION public.calculate_import_job_quality(p_job_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_job public.import_jobs%ROWTYPE;
  v_profile public.import_profiles%ROWTYPE;
  v_total integer := 0;
  v_valid numeric := 0;
  v_unique numeric := 0;
  v_consistent numeric := 0;
  v_temporal numeric := 0;
  v_complete numeric := 0;
  v_key text;
  v_score integer := 0;
BEGIN
  -- Authenticate and authorize before revealing whether a requested job exists.
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='not authorized to calculate import quality';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='not authorized to calculate import quality';
  END IF;

  SELECT j.* INTO v_job
    FROM public.import_jobs j
   WHERE j.id=p_job_id AND j.organization_id=v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='import job not found in active organization';
  END IF;

  IF v_job.profile_id IS NOT NULL THEN
    SELECT p.* INTO v_profile
      FROM public.import_profiles p
     WHERE p.id=v_job.profile_id AND p.organization_id=v_org;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='import profile is unavailable in the active organization';
    END IF;
  END IF;

  v_key := coalesce(v_profile.matching_key,'item_code');
  SELECT count(*)::integer,
         coalesce(avg(CASE WHEN r.status='valid' THEN 100.0 ELSE 0.0 END),0),
         CASE WHEN count(*)=0 THEN 0 ELSE count(DISTINCT nullif(btrim(coalesce(r.data->>v_key,'')),''))::numeric/count(*)*100 END,
         coalesce(avg(CASE
           WHEN (
             nullif(r.data->>'quantity','') IS NULL OR (r.data->>'quantity') ~ '^-?[0-9]+([.][0-9]+)?$'
           ) AND (
             nullif(r.data->>'revenue','') IS NULL OR (r.data->>'revenue') ~ '^-?[0-9]+([.][0-9]+)?$'
           ) AND (
             nullif(r.data->>'price','') IS NULL OR (r.data->>'price') ~ '^-?[0-9]+([.][0-9]+)?$'
           ) THEN 100.0 ELSE 0.0 END),0),
         coalesce(avg(CASE
           WHEN nullif(pg_catalog.btrim(coalesce(r.data->>'date','')),'') IS NULL THEN 100.0
           WHEN public.is_valid_import_quality_date(pg_catalog.btrim(r.data->>'date')) IS TRUE THEN 100.0
           ELSE 0.0 END),0)
    INTO v_total,v_valid,v_unique,v_consistent,v_temporal
    FROM public.import_job_rows r
   WHERE r.import_job_id=v_job.id;

  IF v_total=0 THEN
    RETURN jsonb_build_object(
      'score',0,'label','rejected',
      'components',jsonb_build_object(
        'completeness',0,'validity',0,'uniqueness',0,
        'consistency',0,'temporal_referential_integrity',0
      ),
      'total_rows',0
    );
  END IF;

  SELECT coalesce(avg(
    CASE WHEN jsonb_array_length(coalesce(v_profile.required_columns,'["item_code"]'::jsonb))=0 THEN 100.0
    ELSE (
      SELECT count(*)::numeric / jsonb_array_length(coalesce(v_profile.required_columns,'["item_code"]'::jsonb)) * 100
        FROM jsonb_array_elements_text(coalesce(v_profile.required_columns,'["item_code"]'::jsonb)) AS req(field_name)
       WHERE nullif(btrim(coalesce(r.data->>req.field_name,'')),'') IS NOT NULL
    ) END),0)
    INTO v_complete
    FROM public.import_job_rows r
   WHERE r.import_job_id=v_job.id;

  v_score := round((v_complete+v_valid+v_unique+v_consistent+v_temporal)/5.0)::integer;
  RETURN jsonb_build_object(
    'score',v_score,
    'label',CASE WHEN v_score>=90 THEN 'excellent' WHEN v_score>=75 THEN 'acceptable' WHEN v_score>=50 THEN 'warning' ELSE 'rejected' END,
    'components',jsonb_build_object(
      'completeness',round(v_complete,2),'validity',round(v_valid,2),'uniqueness',round(v_unique,2),
      'consistency',round(v_consistent,2),'temporal_referential_integrity',round(v_temporal,2)
    ),
    'total_rows',v_total
  );
END;
$$;
REVOKE ALL ON FUNCTION public.calculate_import_job_quality(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.calculate_import_job_quality(uuid) TO authenticated;
COMMENT ON FUNCTION public.calculate_import_job_quality(uuid) IS
  'Calculates source quality only after an authenticated active staff profile is resolved; job and import profile lookups are scoped to that organization to avoid cross-tenant existence disclosure.';

-- SOURCE: 20261024160000_finalize_import_job_single_arg_scope.sql
CREATE OR REPLACE FUNCTION public.finalize_import_job(p_job_id uuid)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT public.finalize_import_job(p_job_id, 'new_version'::text);
$function$;
REVOKE ALL ON FUNCTION public.finalize_import_job(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalize_import_job(uuid) TO authenticated;
COMMENT ON FUNCTION public.finalize_import_job(uuid) IS
  'Legacy-compatible one-argument import finalizer. Delegates to the tenant-scoped two-argument contract with explicit new_version intent; does not lock or disclose a foreign-tenant import job before authorization.';

-- SOURCE: 20261024162000_stock_count_snapshot_balance_set_guard.sql
CREATE OR REPLACE FUNCTION public.start_stock_count(p_warehouse_id uuid,p_idempotency_key text,p_notes text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
 v_actor uuid := public.current_profile_id(); v_org uuid; v_session public.stock_count_sessions%ROWTYPE;
 v_existing_id uuid; v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
 v_notes text := nullif(pg_catalog.btrim(coalesce(p_notes,'')),''); v_line_count integer := 0;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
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
 -- Serialize the snapshot against purchase receipts, which can create a new balance row
 -- without first taking the warehouse row lock. This is the same key used by receive_purchase_order.
 PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':purchase-receiving-warehouse:'||p_warehouse_id::text,0));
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
REVOKE ALL ON FUNCTION public.start_stock_count(uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.start_stock_count(uuid,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.complete_stock_count(p_session_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
 v_actor uuid := public.current_profile_id(); v_org uuid; v_session public.stock_count_sessions%ROWTYPE;
 v_line public.stock_count_lines%ROWTYPE; v_balance public.inventory_balances%ROWTYPE;
 v_delta numeric(15,3); v_available numeric(15,3); v_adjusted_lines integer := 0;
 v_positive numeric(20,3) := 0; v_negative numeric(20,3) := 0; v_line_count integer := 0; v_counted_lines integer := 0;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to finalize a stock count';
 END IF;
 SELECT s.* INTO v_session FROM public.stock_count_sessions s WHERE s.id=p_session_id AND s.organization_id=v_org FOR UPDATE;
 IF NOT FOUND OR v_session.status<>'open' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock count is not open'; END IF;
 -- Hold the warehouse against transfer/return/Onyx balance writers during the atomic finalization.
 -- Purchase receiving uses a matching advisory lock because that writer may create a balance row.
 PERFORM 1 FROM public.warehouses w
  WHERE w.id=v_session.warehouse_id AND w.organization_id=v_org AND w.is_active
  FOR UPDATE;
 IF NOT FOUND THEN
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='stock-count warehouse is unavailable in this organization';
 END IF;
 PERFORM pg_catalog.pg_advisory_xact_lock(
  pg_catalog.hashtextextended(v_org::text||':purchase-receiving-warehouse:'||v_session.warehouse_id::text,0)
 );
 -- Other balance writers, including transfers, do not all acquire the purchase-receiving advisory key.
 -- Take the table lock before locking individual balance rows so no writer can insert a new
 -- product/warehouse balance between the snapshot-set check and the final adjustments.
 -- Stock counts are infrequent; correctness requires a consistent balance set for this transaction.
 LOCK TABLE public.inventory_balances IN EXCLUSIVE MODE;
 -- Lock existing balance rows in stable order before comparing the snapshot set.
 PERFORM 1
  FROM public.products p
  JOIN public.inventory_balances ib ON ib.product_id=p.id
  WHERE p.organization_id=v_org AND p.status='active' AND ib.warehouse_id=v_session.warehouse_id
  ORDER BY p.id
  FOR SHARE OF ib;
 -- New active balances (for example a receipt posted after the count started) invalidate
 -- the snapshot. Also fail closed if a captured product/balance is no longer active/present.
 IF EXISTS (
  SELECT 1
   FROM public.products p
   JOIN public.inventory_balances ib ON ib.product_id=p.id
   WHERE p.organization_id=v_org AND p.status='active'
     AND ib.warehouse_id=v_session.warehouse_id
     AND NOT EXISTS (
      SELECT 1 FROM public.stock_count_lines l
       WHERE l.session_id=v_session.id AND l.organization_id=v_org AND l.product_id=p.id
     )
 ) OR EXISTS (
  SELECT 1
   FROM public.stock_count_lines l
   WHERE l.session_id=v_session.id AND l.organization_id=v_org
     AND NOT EXISTS (
      SELECT 1
       FROM public.products p
       JOIN public.inventory_balances ib ON ib.product_id=p.id
       WHERE p.id=l.product_id AND p.organization_id=v_org AND p.status='active'
         AND ib.warehouse_id=v_session.warehouse_id
     )
 ) THEN
  RAISE EXCEPTION USING ERRCODE='40001',
   MESSAGE='inventory balance set changed after the count snapshot; cancel this session and start a new count';
 END IF;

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
REVOKE ALL ON FUNCTION public.complete_stock_count(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.complete_stock_count(uuid) TO authenticated;
COMMENT ON FUNCTION public.complete_stock_count(uuid) IS
 'Manager-approved atomic stock-count completion. Rejects stale quantity snapshots and any changed active warehouse balance set; serializes stock writers before applying movements and audit.';

-- SOURCE: 20261024163000_stock_count_line_count_audit.sql
ALTER TABLE public.stock_count_lines
  ADD COLUMN IF NOT EXISTS counted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
CREATE OR REPLACE FUNCTION public.set_stock_count_line(p_session_id uuid,p_product_id uuid,p_counted_quantity numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
 v_actor uuid := public.current_profile_id(); v_org uuid;
 v_session public.stock_count_sessions%ROWTYPE; v_line public.stock_count_lines%ROWTYPE;
 v_old_counted_quantity numeric(15,3); v_old_counted_by uuid; v_old_counted_at timestamptz;
 v_now timestamptz := pg_catalog.clock_timestamp();
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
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
 v_old_counted_quantity:=v_line.counted_quantity; v_old_counted_by:=v_line.counted_by; v_old_counted_at:=v_line.counted_at;
 UPDATE public.stock_count_lines SET counted_quantity=p_counted_quantity,variance=p_counted_quantity-v_line.expected_quantity,counted_by=v_actor,counted_at=v_now
  WHERE id=v_line.id RETURNING * INTO v_line;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
 VALUES(
  v_org,v_actor,'inventory.stock_count.line_counted','stock_count_line',v_line.id,
  CASE WHEN v_old_counted_quantity IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
   'counted_quantity',v_old_counted_quantity,'counted_by',v_old_counted_by,'counted_at',v_old_counted_at
  ) END,
  pg_catalog.jsonb_build_object(
   'session_id',v_session.id,'product_id',p_product_id,'counted_quantity',v_line.counted_quantity,
   'counted_by',v_actor,'counted_at',v_now
  )
 );
 UPDATE public.stock_count_sessions s SET counted_lines=(SELECT pg_catalog.count(*)::integer FROM public.stock_count_lines l WHERE l.session_id=s.id AND l.counted_quantity IS NOT NULL)
  WHERE s.id=v_session.id;
 RETURN pg_catalog.to_jsonb(v_line);
END;
$$;
REVOKE ALL ON FUNCTION public.set_stock_count_line(uuid,uuid,numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_stock_count_line(uuid,uuid,numeric) TO authenticated;
COMMENT ON COLUMN public.stock_count_lines.counted_by IS
  'Active profile that recorded the current counted quantity; each count or recount writes a tenant-scoped audit event.';
COMMENT ON FUNCTION public.set_stock_count_line(uuid,uuid,numeric) IS
  'Tenant-scoped stock count line entry; validates active staff and snapshot membership, stores the active profile, and records old/new count metadata in audit_logs transactionally.';

-- SOURCE: 20261024170000_import_finalization_verified_manifest.sql
ALTER TABLE public.import_jobs
  ADD COLUMN IF NOT EXISTS external_source_reference text;
ALTER TABLE public.import_upload_sessions
  ADD COLUMN IF NOT EXISTS external_source_reference text;
DO $constraints$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint WHERE conrelid='public.import_jobs'::regclass AND conname='import_jobs_external_source_reference_check') THEN
    ALTER TABLE public.import_jobs
      ADD CONSTRAINT import_jobs_external_source_reference_check
      CHECK (external_source_reference IS NULL OR (
        external_source_reference = pg_catalog.btrim(external_source_reference)
        AND pg_catalog.length(external_source_reference) BETWEEN 1 AND 200
      ));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_constraint WHERE conrelid='public.import_upload_sessions'::regclass AND conname='import_upload_sessions_external_source_reference_check') THEN
    ALTER TABLE public.import_upload_sessions
      ADD CONSTRAINT import_upload_sessions_external_source_reference_check
      CHECK (external_source_reference IS NULL OR (
        external_source_reference = pg_catalog.btrim(external_source_reference)
        AND pg_catalog.length(external_source_reference) BETWEEN 1 AND 200
      ));
  END IF;
END;
$constraints$;
ALTER FUNCTION public.finalize_import_job(uuid, text)
  RENAME TO finalize_import_job_without_manifest_guard;
REVOKE ALL ON FUNCTION public.finalize_import_job_without_manifest_guard(uuid, text)
  FROM PUBLIC, anon, authenticated, service_role;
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
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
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
  'Finalizes only a nonterminal tenant-owned import job with a matching complete SHA-256 upload manifest and persisted processing fingerprint; snapshot creation remains transactional.';
CREATE OR REPLACE FUNCTION public.create_import_upload_session(p_job_id uuid)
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
  v_file_type text;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='غير مصرح بإنشاء جلسة استيراد';
  END IF;

  SELECT j.* INTO v_job
    FROM public.import_jobs j
   WHERE j.id=p_job_id AND j.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND OR v_job.file_hash IS NULL OR v_job.file_size IS NULL
     OR v_job.file_size < 1 OR v_job.file_size > 104857600
     OR pg_catalog.length(v_job.file_hash) <> 64 OR v_job.file_hash ~ '[^0-9a-f]'
  THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='دفعة الاستيراد غير صالحة';
  END IF;

  IF v_job.upload_session_id IS NOT NULL THEN
    SELECT s.* INTO v_session
      FROM public.import_upload_sessions s
     WHERE s.id=v_job.upload_session_id
       AND s.organization_id=v_org
       AND s.import_job_id=v_job.id;
    IF FOUND THEN
      IF v_session.file_hash IS DISTINCT FROM v_job.file_hash
         OR v_session.file_size IS DISTINCT FROM v_job.file_size
         OR v_session.file_name IS DISTINCT FROM v_job.file_name
         OR v_session.profile_id IS DISTINCT FROM v_job.profile_id
         OR v_session.profile_version IS DISTINCT FROM v_job.profile_version
         OR v_session.period_key IS DISTINCT FROM v_job.period_key
         OR v_session.external_source_reference IS DISTINCT FROM v_job.external_source_reference THEN
        RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='جلسة الرفع لا تطابق هوية دفعة الاستيراد';
      END IF;
      RETURN pg_catalog.to_jsonb(v_session);
    END IF;
  END IF;

  v_file_type := CASE
    WHEN pg_catalog.strpos(coalesce(v_job.file_name,''), '.') > 0
      THEN pg_catalog.lower(pg_catalog.reverse(pg_catalog.split_part(pg_catalog.reverse(v_job.file_name),'.',1)))
    ELSE 'unknown'
  END;

  INSERT INTO public.import_upload_sessions(
    organization_id,import_job_id,profile_id,profile_version,created_by,file_name,file_type,file_size,
    file_hash,period_key,external_source_reference,chunk_size_bytes,total_chunks,status,retention_expires_at,raw_file_retained
  )
  VALUES(
    v_org,v_job.id,v_job.profile_id,v_job.profile_version,v_actor,coalesce(v_job.file_name,'import.csv'),
    v_file_type,v_job.file_size,v_job.file_hash,v_job.period_key,v_job.external_source_reference,4194304,
    ceil(v_job.file_size::numeric/4194304)::integer,'created',pg_catalog.now()+interval '30 days',false
  )
  RETURNING * INTO v_session;

  UPDATE public.import_jobs
     SET upload_session_id=v_session.id,
         retention_expires_at=v_session.retention_expires_at,
         raw_file_retained=false
   WHERE id=v_job.id AND organization_id=v_org;

  RETURN pg_catalog.to_jsonb(v_session);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_import_upload_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_import_upload_session(uuid) TO authenticated;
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
           || p_error_summary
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
  'Atomically reconciles persisted staging row counts and marks a nonterminal import failed; terminal finalization/cancellation states cannot be downgraded after a lost response.';
CREATE OR REPLACE FUNCTION public.rollback_import_snapshot(
  p_job_id uuid,
  p_reason text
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
  v_snapshot public.onyx_snapshots%ROWTYPE;
  v_latest public.onyx_snapshots%ROWTYPE;
  v_reason text := pg_catalog.btrim(coalesce(p_reason,''));
  v_audit_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='تسجيل الدخول مطلوب للتراجع عن لقطة الاستيراد';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='التراجع عن لقطة الاستيراد متاح للمدير أو مدير النظام فقط';
  END IF;

  IF pg_catalog.length(v_reason) < 3 OR pg_catalog.length(v_reason) > 1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='سبب التراجع مطلوب ويجب أن يكون بين 3 و1000 حرف';
  END IF;

  SELECT j.* INTO v_job
    FROM public.import_jobs j
   WHERE j.id=p_job_id AND j.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='دفعة الاستيراد غير موجودة في المؤسسة النشطة';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      v_org::text || ':' || COALESCE(v_job.profile_id::text,'<null>') || ':' || COALESCE(v_job.period_key,'<null>'),
      0
    )
  );

  IF v_job.status='rolled_back' THEN
    SELECT s.* INTO v_snapshot
      FROM public.onyx_snapshots s
     WHERE s.source_import_job_id=v_job.id
       AND s.organization_id=v_org
       AND s.status='archived'
     ORDER BY s.snapshot_version DESC
     LIMIT 1;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='الدفعة معلّمة كمتراجع عنها لكن لم تُعثر على اللقطة المؤرشفة؛ يلزم تدقيق يدوي';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'job_id',v_job.id,'snapshot_id',v_snapshot.id,'status','rolled_back',
      'snapshot_status','archived','rolled_back',false,'already_rolled_back',true,
      'snapshot_version',v_snapshot.snapshot_version
    );
  END IF;

  IF v_job.status NOT IN ('completed','completed_with_warnings') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن التراجع إلا عن دفعة اعتمدت لقطة بنجاح';
  END IF;

  SELECT s.* INTO v_snapshot
    FROM public.onyx_snapshots s
   WHERE s.source_import_job_id=v_job.id
     AND s.organization_id=v_org
     AND s.status='ready'
   ORDER BY s.snapshot_version DESC
   LIMIT 1
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='لا توجد لقطة جاهزة مرتبطة بهذه الدفعة';
  END IF;

  SELECT s.* INTO v_latest
    FROM public.onyx_snapshots s
   WHERE s.organization_id=v_org
     AND s.profile_id IS NOT DISTINCT FROM v_snapshot.profile_id
     AND s.period_key IS NOT DISTINCT FROM v_snapshot.period_key
     AND s.status='ready'
   ORDER BY s.snapshot_version DESC
   LIMIT 1
   FOR UPDATE;
  IF NOT FOUND OR v_latest.id IS DISTINCT FROM v_snapshot.id THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='توجد لقطة أحدث جاهزة لهذه الفترة والملف التعريفي؛ لا يمكن أرشفة لقطة أقدم قبل معالجة اللقطة الأحدث';
  END IF;

  UPDATE public.onyx_snapshots
     SET status='archived'
   WHERE id=v_snapshot.id
     AND organization_id=v_org
     AND status='ready'
   RETURNING * INTO v_snapshot;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='تغيرت حالة اللقطة أثناء التراجع؛ لم يتم اعتماد التراجع';
  END IF;

  UPDATE public.import_jobs
     SET status='rolled_back',
         error_summary=coalesce(error_summary,'{}'::jsonb)
           || pg_catalog.jsonb_build_object(
             'rollback_status','completed',
             'rollback_reason',v_reason,
             'rollback_actor_profile_id',v_actor,
             'rollback_snapshot_id',v_snapshot.id,
             'rollback_at',pg_catalog.now(),
             'no_snapshot_rows_deleted',true
           )
   WHERE id=v_job.id AND organization_id=v_org;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  )
  VALUES(
    v_org,v_actor,'import.snapshot_rolled_back','onyx_snapshot',v_snapshot.id,
    pg_catalog.jsonb_build_object(
      'status','ready','source_import_job_id',v_job.id,
      'source_file_hash',v_snapshot.source_file_hash,
      'snapshot_version',v_snapshot.snapshot_version,
      'row_count',v_snapshot.row_count
    ),
    pg_catalog.jsonb_build_object(
      'status','archived','source_import_job_id',v_job.id,
      'reason',v_reason,'snapshot_rows_retained',true
    ),
    pg_catalog.now()
  )
  RETURNING id INTO v_audit_id;

  RETURN pg_catalog.jsonb_build_object(
    'job_id',v_job.id,'snapshot_id',v_snapshot.id,'status','rolled_back',
    'snapshot_status','archived','rolled_back',true,'already_rolled_back',false,
    'snapshot_version',v_snapshot.snapshot_version,'audit_id',v_audit_id,
    'snapshot_rows_retained',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.rollback_import_snapshot(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.rollback_import_snapshot(uuid,text) TO authenticated;
COMMENT ON FUNCTION public.rollback_import_snapshot(uuid,text) IS
  'Archives only the newest ready tenant-owned snapshot for a completed import, retains all imported/snapshot rows and writes an audit event; repeated requests replay the rolled-back result.';
CREATE OR REPLACE FUNCTION public.create_import_job_idempotent(
  p_request_key uuid,
  p_file_name text,
  p_file_hash text,
  p_file_size bigint,
  p_job_type text,
  p_external_source_reference text,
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
  v_job_row public.import_jobs%ROWTYPE;
  v_period_key text := NULLIF(pg_catalog.left(COALESCE(p_period_key, ''), 120), '');
  v_source_system text := pg_catalog.left(COALESCE(NULLIF(p_source_system, ''), 'manual'), 80);
  v_external_source_reference text := NULLIF(pg_catalog.btrim(COALESCE(p_external_source_reference, '')), '');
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
  IF pg_catalog.length(v_external_source_reference) > 200 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'مرجع المصدر الخارجي لا يتجاوز 200 حرف';
  END IF;
  IF v_source_system <> 'manual' AND v_external_source_reference IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'مرجع المصدر الخارجي/رقم الدفعة مطلوب لغير الرفع اليدوي';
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

  v_payload := pg_catalog.jsonb_build_object(
    'file_name', p_file_name,
    'file_hash', p_file_hash,
    'file_size', p_file_size,
    'job_type', p_job_type,
    'requested_profile_id', p_profile_id,
    'period_key', v_period_key,
    'source_system', v_source_system,
    'external_source_reference', v_external_source_reference,
    'intent', p_intent
  );

  INSERT INTO public.import_job_request_keys (
    organization_id, actor_profile_id, request_key, request_payload
  )
  VALUES (v_org, v_actor, p_request_key, v_payload)
  ON CONFLICT (organization_id, actor_profile_id, request_key) DO NOTHING
  RETURNING request_key INTO v_claimed_key;

  IF v_claimed_key IS NULL THEN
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

  UPDATE public.import_jobs
     SET external_source_reference = v_external_source_reference
   WHERE id = v_job_id
     AND organization_id = v_org
     AND created_by = v_actor
  RETURNING * INTO v_job_row;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'تعذر تثبيت هوية المصدر الخارجي على دفعة الاستيراد';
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

  RETURN pg_catalog.to_jsonb(v_job_row);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_import_job_idempotent(uuid,text,text,bigint,text,uuid,text,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_import_job(text,text,bigint,text,uuid,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_import_job_idempotent(uuid,text,text,bigint,text,uuid,text,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.create_import_job_idempotent(uuid,text,text,bigint,text,text,uuid,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_import_job_idempotent(uuid,text,text,bigint,text,text,uuid,text,text,text) TO authenticated;
COMMENT ON FUNCTION public.create_import_job_idempotent(uuid,text,text,bigint,text,text,uuid,text,text,text) IS
  'Atomically creates/replays one import batch per tenant/actor/request key while binding the external source reference into the request payload and persisted job metadata.';

-- SOURCE: 20261024180000_customer_quote_response_explicit_decision.sql
CREATE OR REPLACE FUNCTION public.customer_respond_to_quote(p_quote_id uuid,p_accept boolean)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid;
BEGIN
  IF NOT public.current_customer_can('quotes.manage') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to respond to quotes';
  END IF;
  IF v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required';
  END IF;
  IF p_quote_id IS NULL OR p_accept IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote id and explicit accept or reject decision are required';
  END IF;
  v_customer:=public.current_customer_id();
  IF v_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account required';
  END IF;
  UPDATE public.sales_quotes q
     SET status=CASE WHEN p_accept THEN 'accepted' ELSE 'rejected' END, updated_at=pg_catalog.now()
   WHERE q.id=p_quote_id AND q.customer_id=v_customer AND q.status='quoted';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='quote is unavailable or no longer awaiting a response';
  END IF;
END;
$function$;
REVOKE ALL ON FUNCTION public.customer_respond_to_quote(uuid,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_respond_to_quote(uuid,boolean) TO authenticated;
COMMENT ON FUNCTION public.customer_respond_to_quote(uuid,boolean) IS
  'Accepts or rejects an awaiting quote only for the active authorized customer; NULL quote IDs or decisions are rejected as invalid input.';

-- SOURCE: 20261025050000_customer_payment_audit_actor_tenant_guard.sql
CREATE OR REPLACE FUNCTION public.audit_customer_payment_recorded()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_currency text;
BEGIN
  SELECT i.currency
    INTO v_currency
    FROM public.customer_invoices i
   WHERE i.id = NEW.invoice_id
     AND i.organization_id = NEW.organization_id
     AND i.customer_id = NEW.customer_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'customer payment must match its invoice organization and customer';
  END IF;

  IF NEW.created_by IS NOT NULL AND NOT EXISTS (
    SELECT 1
      FROM public.profiles p
     WHERE p.id = NEW.created_by
       AND p.organization_id = NEW.organization_id
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '23514',
      MESSAGE = 'customer payment actor must belong to its organization';
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,
    actor_id,
    action,
    entity_type,
    entity_id,
    old_value,
    new_value
  )
  VALUES (
    NEW.organization_id,
    NEW.created_by,
    'customer_payment.recorded',
    'customer_payment',
    NEW.id,
    '{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'invoice_id', NEW.invoice_id,
      'customer_id', NEW.customer_id,
      'amount', NEW.amount::text,
      'currency', v_currency,
      'payment_method', NEW.payment_method,
      'reference', NEW.reference,
      'paid_at', NEW.paid_at,
      'idempotency_key_present', NEW.idempotency_key IS NOT NULL
    )
  );

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.audit_customer_payment_recorded() FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION public.audit_customer_payment_recorded() IS
  'Atomically audits a customer payment after validating invoice/customer/organization consistency and prevents cross-organization actor attribution; omits raw idempotency keys and payment notes.';

-- SOURCE: 20261026170000_staff_dashboard_posted_credit_memo_parity.sql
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

  IF EXISTS (
    SELECT 1
    FROM public.customer_return_credit_memos cm
    LEFT JOIN public.customer_invoices ci
      ON ci.id = cm.invoice_id
     AND ci.organization_id = cm.organization_id
     AND ci.customer_id = cm.customer_id
    WHERE cm.organization_id = v_org
      AND cm.status = 'posted'
      AND (
        ci.id IS NULL
        OR cm.currency IS DISTINCT FROM ci.currency
      )
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'posted credit memo source or currency does not reconcile to the dashboard receivables invoice';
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
  payments_by_invoice AS (
    SELECT
      cp.organization_id,
      cp.invoice_id,
      pg_catalog.sum(cp.amount)::numeric(15,2) AS paid_amount
    FROM public.customer_payments cp
    WHERE cp.organization_id = v_org
    GROUP BY cp.organization_id, cp.invoice_id
  ),
  credits_by_invoice AS (
    SELECT
      cm.organization_id,
      cm.invoice_id,
      pg_catalog.sum(cm.total_amount)::numeric(15,2) AS credited_amount
    FROM public.customer_return_credit_memos cm
    JOIN public.customer_invoices ci
      ON ci.id = cm.invoice_id
     AND ci.organization_id = cm.organization_id
     AND ci.customer_id = cm.customer_id
    WHERE cm.organization_id = v_org
      AND cm.status = 'posted'
      AND cm.currency = ci.currency
    GROUP BY cm.organization_id, cm.invoice_id
  ),
  invoice_balances AS (
    SELECT
      i.id,
      i.currency,
      greatest(
        i.total_amount
          - coalesce(pbi.paid_amount, 0)
          - coalesce(cbi.credited_amount, 0),
        0
      )::numeric AS outstanding
    FROM public.customer_invoices i
    LEFT JOIN payments_by_invoice pbi
      ON pbi.organization_id = i.organization_id
     AND pbi.invoice_id = i.id
    LEFT JOIN credits_by_invoice cbi
      ON cbi.organization_id = i.organization_id
     AND cbi.invoice_id = i.id
    WHERE i.organization_id = v_org
      AND i.status <> 'void'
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

-- SOURCE: 20261026174000_staff_finance_invoice_pagination.sql
CREATE OR REPLACE FUNCTION public.fetch_staff_finance_invoice_page(
  p_limit integer DEFAULT 200,
  p_before_issued_at timestamptz DEFAULT NULL,
  p_before_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_total bigint;
  v_invoices jsonb;
  v_has_more boolean;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='finance permission required to read invoice ledger pages';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active finance organization is required';
  END IF;

  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200
     OR ((p_before_issued_at IS NULL) IS DISTINCT FROM (p_before_id IS NULL)) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='invoice page limit must be 1..200 and both cursor fields must be null or present';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM public.customer_return_credit_memos cm
      LEFT JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
       AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org
       AND cm.status='posted'
       AND (ci.id IS NULL OR cm.currency IS DISTINCT FROM ci.currency)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='posted credit memo source or currency does not reconcile to the invoice';
  END IF;

  SELECT count(*) INTO v_total
    FROM public.customer_invoices ci
   WHERE ci.organization_id=v_org;

  WITH page_candidates AS MATERIALIZED (
    SELECT ci.*
      FROM public.customer_invoices ci
     WHERE ci.organization_id=v_org
       AND (
         p_before_issued_at IS NULL
         OR ci.issued_at < p_before_issued_at
         OR (ci.issued_at = p_before_issued_at AND ci.id > p_before_id)
       )
     ORDER BY ci.issued_at DESC,ci.id ASC
     LIMIT (p_limit + 1)
  ),
  invoice_page AS (
    SELECT *
      FROM page_candidates
     ORDER BY issued_at DESC,id ASC
     LIMIT p_limit
  ),
  page_flags AS (
    SELECT pg_catalog.count(*) > p_limit AS has_more
      FROM page_candidates
  ),
  payments_by_invoice AS (
    SELECT cp.organization_id,cp.invoice_id,cp.customer_id,
           pg_catalog.sum(cp.amount)::numeric(15,2) AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id=v_org
     GROUP BY cp.organization_id,cp.invoice_id,cp.customer_id
  ),
  credits_by_invoice AS (
    SELECT cm.organization_id,cm.invoice_id,cm.customer_id,
           pg_catalog.sum(cm.total_amount)::numeric(15,2) AS credit_memo_amount
      FROM public.customer_return_credit_memos cm
      JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
       AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org
       AND cm.status='posted'
       AND cm.currency=ci.currency
     GROUP BY cm.organization_id,cm.invoice_id,cm.customer_id
  )
  SELECT
    COALESCE(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',i.id,
          'organization_id',i.organization_id,
          'customer_id',i.customer_id,
          'order_id',i.order_id,
          'invoice_number',i.invoice_number,
          'status',i.status,
          'issued_at',i.issued_at,
          'due_at',i.due_at,
          'currency',i.currency,
          'subtotal',i.subtotal::text,
          'tax_amount',i.tax_amount::text,
          'total_amount',i.total_amount::text,
          'paid_amount',COALESCE(p.paid_amount,0)::numeric(15,2)::text,
          'credit_memo_amount',COALESCE(c.credit_memo_amount,0)::numeric(15,2)::text,
          'outstanding_amount',(
            CASE WHEN i.status='void' THEN 0
              ELSE GREATEST(
                i.total_amount-COALESCE(p.paid_amount,0)-COALESCE(c.credit_memo_amount,0),
                0
              )
            END
          )::numeric(15,2)::text
        )
        ORDER BY i.issued_at DESC,i.id ASC
      ),
      '[]'::jsonb
    ),
    COALESCE((SELECT pf.has_more FROM page_flags pf),false)
    INTO v_invoices,v_has_more
    FROM invoice_page i
    LEFT JOIN payments_by_invoice p
      ON p.organization_id=i.organization_id
     AND p.invoice_id=i.id
     AND p.customer_id=i.customer_id
    LEFT JOIN credits_by_invoice c
      ON c.organization_id=i.organization_id
     AND c.invoice_id=i.id
     AND c.customer_id=i.customer_id;

  RETURN pg_catalog.jsonb_build_object(
    'invoices',v_invoices,
    'total_invoices',v_total,
    'limit',p_limit,
    'has_more',v_has_more
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_staff_finance_invoice_page(integer,timestamptz,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_finance_invoice_page(integer,timestamptz,uuid) TO authenticated;

-- SOURCE: 20261026210000_staff_customer_360_credit_memo_parity.sql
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
  'Staff-only, tenant-scoped customer 360 with full-ledger order/finance aggregates, posted source credit memo parity, bounded detail lists and deterministic follow-up signals.';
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

-- SOURCE: 20261027160000_customer_activation_replacement_audit.sql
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
  IF auth.uid() IS NULL OR v_profile_id IS NULL OR v_org_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
       WHERE p.id=v_profile_id AND p.auth_user_id=auth.uid()
         AND p.organization_id=v_org_id AND p.is_active=true
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_profile_id
         AND r.role IN ('admin','manager','staff','customer_manager')
     ) THEN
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

  -- Supersede prior pending links atomically and record each revocation.
  -- The bearer token is never stored in the invitation row or its audit record.
  WITH superseded AS (
    UPDATE public.customer_activation_invitations
    SET status='revoked', revoked_at=pg_catalog.now(), updated_at=pg_catalog.now()
    WHERE customer_id=v_customer.id AND organization_id=v_org_id AND status='pending'
    RETURNING id, customer_id, invited_email, expires_at
  )
  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
  )
  SELECT
    v_org_id, v_profile_id, 'customer_activation_invitation.revoked',
    'customer_activation_invitation', s.id,
    pg_catalog.jsonb_build_object(
      'status','pending','customer_id',s.customer_id,
      'invited_email',s.invited_email,'expires_at',s.expires_at
    ),
    pg_catalog.jsonb_build_object(
      'status','revoked','customer_id',s.customer_id,
      'reason','superseded_by_replacement_invitation'
    ),
    pg_catalog.now()
  FROM superseded AS s;

  -- Use schema-aware pgcrypto helpers; only the one-time token is returned to the authorized creator.
  v_token := public.customer_activation_invitation_random_token();
  v_expires_at := pg_catalog.now() + pg_catalog.make_interval(hours => p_expires_hours);
  INSERT INTO public.customer_activation_invitations(
    organization_id, customer_id, invited_email, token_hash,
    invited_by_profile_id, expires_at
  )
  VALUES(
    v_org_id, v_customer.id, v_email,
    public.customer_activation_invitation_sha256(v_token),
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
REVOKE ALL ON FUNCTION public.create_customer_activation_invitation(uuid,text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_activation_invitation(uuid,text,integer) TO authenticated;

-- SOURCE: 20261027170000_company_member_revocation_mutation_guard.sql
CREATE OR REPLACE FUNCTION public.guard_customer_company_member_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
  v_customer_id uuid;
  v_organization_id uuid;
  v_capability text;
BEGIN
  -- Trusted jobs with no end-user identity may perform controlled maintenance.
  -- Authenticated requests must still prove current customer scope below.
  IF coalesce(auth.jwt()->>'role', '') = 'service_role'
     OR (auth.uid() IS NULL AND session_user = 'postgres') THEN
    -- A trusted service-role caller or direct PostgreSQL migration/admin session.
    IF TG_OP = 'DELETE' THEN
      RETURN OLD;
    END IF;
    RETURN NEW;
  END IF;

  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer identity required';
  END IF;

  v_profile := public.current_profile_id();

  IF TG_TABLE_NAME = 'customer_addresses' THEN
    v_capability := 'addresses.manage';
  ELSIF TG_TABLE_NAME = 'customer_company_contacts' THEN
    v_capability := 'contacts.manage';
  ELSE
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'unsupported customer mutation target';
  END IF;

  IF TG_OP = 'DELETE' THEN
    v_customer_id := OLD.customer_id;
    v_organization_id := OLD.organization_id;
  ELSE
    v_customer_id := NEW.customer_id;
    v_organization_id := NEW.organization_id;
  END IF;

  -- These records belong to one customer for their lifetime. A row update
  -- cannot be used to move content from one customer or tenant to another.
  IF TG_OP = 'UPDATE'
     AND (OLD.customer_id IS DISTINCT FROM NEW.customer_id
       OR OLD.organization_id IS DISTINCT FROM NEW.organization_id) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer-owned records cannot be transferred';
  END IF;

  IF v_profile IS NULL
     OR v_organization_id IS NULL
     OR v_organization_id IS DISTINCT FROM public.current_organization_id()
     OR NOT EXISTS (
       SELECT 1
         FROM public.profiles p
        WHERE p.id = v_profile
          AND p.auth_user_id = auth.uid()
          AND p.is_active
          AND p.organization_id = v_organization_id
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active customer identity required';
  END IF;

  -- This check executes at the actual write statement, after any preceding
  -- customer-row lock has been acquired. It denies a member whose access was
  -- revoked while the RPC was waiting, even if the RPC's early check was true.
  IF public.current_customer_id() IS DISTINCT FROM v_customer_id
     OR NOT public.current_customer_can(v_capability) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'company membership is no longer active or lacks mutation capability';
  END IF;

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_customer_company_member_mutation() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS customer_addresses_member_mutation_guard ON public.customer_addresses;
CREATE TRIGGER customer_addresses_member_mutation_guard
BEFORE INSERT OR UPDATE OR DELETE ON public.customer_addresses
FOR EACH ROW EXECUTE FUNCTION public.guard_customer_company_member_mutation();
DROP TRIGGER IF EXISTS customer_company_contacts_member_mutation_guard ON public.customer_company_contacts;
CREATE TRIGGER customer_company_contacts_member_mutation_guard
BEFORE INSERT OR UPDATE OR DELETE ON public.customer_company_contacts
FOR EACH ROW EXECUTE FUNCTION public.guard_customer_company_member_mutation();

-- SOURCE: 20261027180000_company_member_order_revocation_guard.sql
CREATE OR REPLACE FUNCTION public.guard_customer_order_member_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
BEGIN
  IF coalesce(auth.jwt()->>'role', '') = 'service_role'
     OR (auth.uid() IS NULL AND session_user = 'postgres') THEN
    RETURN NEW;
  END IF;

  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer identity required';
  END IF;

  IF public.is_staff() THEN
    RETURN NEW;
  END IF;

  v_profile := public.current_profile_id();
  IF v_profile IS NULL OR NEW.created_by IS DISTINCT FROM v_profile
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id = v_profile AND r.role = 'customer'
     ) THEN
    RETURN NEW;
  END IF;

  IF NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id = v_profile
          AND p.auth_user_id = auth.uid()
          AND p.is_active
          AND p.organization_id = NEW.organization_id
          AND p.organization_id = public.current_organization_id()
     )
     OR public.current_customer_id() IS DISTINCT FROM NEW.customer_id
     OR NOT public.current_customer_can('orders.create') THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'company membership is no longer active or lacks order capability';
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_customer_order_member_mutation() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS orders_customer_member_mutation_guard ON public.orders;
CREATE TRIGGER orders_customer_member_mutation_guard
AFTER INSERT ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.guard_customer_order_member_mutation();
COMMENT ON FUNCTION public.guard_customer_order_member_mutation() IS
  'Revalidates authenticated customer order capability after order insertion/FK lock waits, so a company-member revocation committed while checkout is blocked aborts the entire order transaction.';

-- SOURCE: 20261027190000_company_member_reorder_revocation_guard.sql
CREATE OR REPLACE FUNCTION public.guard_customer_reorder_template_member_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
BEGIN
  IF coalesce(auth.jwt()->>'role', '') = 'service_role'
     OR (auth.uid() IS NULL AND session_user = 'postgres') THEN
    RETURN NEW;
  END IF;

  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'authenticated customer identity required';
  END IF;

  IF public.is_staff() THEN
    RETURN NEW;
  END IF;

  v_profile := public.current_profile_id();
  IF v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active customer profile required for reorder template creation';
  END IF;

  IF NOT EXISTS (
       SELECT 1
         FROM public.profiles p
        WHERE p.id = v_profile
          AND p.auth_user_id = auth.uid()
          AND p.is_active
          AND p.organization_id = NEW.organization_id
          AND p.organization_id = public.current_organization_id()
     )
     OR public.current_customer_id() IS DISTINCT FROM NEW.customer_id
     OR NOT public.current_customer_can('reorder.manage') THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'company membership is no longer active or lacks reorder capability';
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_customer_reorder_template_member_insert()
  FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS reorder_templates_customer_member_mutation_guard
  ON public.reorder_templates;
CREATE TRIGGER reorder_templates_customer_member_mutation_guard
AFTER INSERT ON public.reorder_templates
FOR EACH ROW
EXECUTE FUNCTION public.guard_customer_reorder_template_member_insert();
COMMENT ON FUNCTION public.guard_customer_reorder_template_member_insert() IS
  'Revalidates active customer-company membership and reorder.manage after reorder-template insertion/FK lock waits so an in-flight create cannot commit after revocation.';

-- SOURCE: 20261027200000_company_member_quote_revocation_guard.sql
CREATE OR REPLACE FUNCTION public.customer_respond_to_quote(p_quote_id uuid,p_accept boolean)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid;
BEGIN
  IF NOT public.current_customer_can('quotes.manage') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to respond to quotes';
  END IF;
  IF v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required';
  END IF;
  IF p_quote_id IS NULL OR p_accept IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote id and explicit accept or reject decision are required';
  END IF;
  v_customer := public.current_customer_id();
  IF v_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account required';
  END IF;
  UPDATE public.sales_quotes q
     SET status=CASE WHEN p_accept THEN 'accepted' ELSE 'rejected' END,
         responded_by=v_profile, updated_at=pg_catalog.now()
   WHERE q.id=p_quote_id AND q.customer_id=v_customer AND q.status='quoted';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='quote is unavailable or no longer awaiting a response';
  END IF;
END;
$function$;
REVOKE ALL ON FUNCTION public.customer_respond_to_quote(uuid,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_respond_to_quote(uuid,boolean) TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_customer_quote_member_response()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
BEGIN
  IF coalesce(auth.jwt()->>'role', '') = 'service_role'
     OR (auth.uid() IS NULL AND session_user = 'postgres') THEN
    RETURN NEW;
  END IF;
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated customer identity required';
  END IF;
  IF public.is_staff() THEN
    RETURN NEW;
  END IF;
  v_profile := public.current_profile_id();
  IF v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer profile required';
  END IF;
  IF NEW.responded_by IS DISTINCT FROM v_profile
     OR OLD.status IS DISTINCT FROM 'quoted'
     OR NEW.status NOT IN ('accepted','rejected') THEN
    RETURN NEW;
  END IF;
  IF NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
          AND p.organization_id=NEW.organization_id
          AND p.organization_id=public.current_organization_id()
     )
     OR public.current_customer_id() IS DISTINCT FROM NEW.customer_id
     OR NOT public.current_customer_can('quotes.manage') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='company membership is no longer active or lacks quote capability';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_customer_quote_member_response() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS sales_quotes_customer_member_response_guard ON public.sales_quotes;
CREATE TRIGGER sales_quotes_customer_member_response_guard
AFTER UPDATE OF status ON public.sales_quotes
FOR EACH ROW EXECUTE FUNCTION public.guard_customer_quote_member_response();
COMMENT ON FUNCTION public.guard_customer_quote_member_response() IS
  'Revalidates customer quote response capability after quote-row lock waits, so a membership revocation committed while acceptance/rejection is blocked aborts the quote transaction.';

-- SOURCE: 20261027210000_company_member_quote_request_revocation_guard.sql
CREATE OR REPLACE FUNCTION public.guard_customer_quote_request_member_insert()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid;
BEGIN
  IF coalesce(auth.jwt()->>'role', '') = 'service_role'
     OR (auth.uid() IS NULL AND session_user = 'postgres') THEN
    RETURN NEW;
  END IF;

  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'authenticated customer identity required';
  END IF;

  IF public.is_staff() THEN
    RETURN NEW;
  END IF;

  v_profile := public.current_profile_id();
  IF v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active customer profile required for quote requests';
  END IF;

  IF NEW.created_by IS DISTINCT FROM v_profile THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'customer quote requests must be attributed to the authenticated customer profile';
  END IF;

  IF NEW.status IS DISTINCT FROM 'requested' THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'customer quote requests must start in requested state';
  END IF;

  IF NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id = v_profile
          AND p.auth_user_id = auth.uid()
          AND p.is_active
          AND p.organization_id = NEW.organization_id
          AND p.organization_id = public.current_organization_id()
     )
     OR public.current_customer_id() IS DISTINCT FROM NEW.customer_id
     OR NOT public.current_customer_can('quotes.manage') THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'company membership is no longer active or lacks quote request capability';
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_customer_quote_request_member_insert()
  FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS sales_quotes_customer_member_request_guard ON public.sales_quotes;
CREATE TRIGGER sales_quotes_customer_member_request_guard
AFTER INSERT ON public.sales_quotes
FOR EACH ROW EXECUTE FUNCTION public.guard_customer_quote_request_member_insert();
COMMENT ON FUNCTION public.guard_customer_quote_request_member_insert() IS
  'Revalidates company membership and quotes.manage after quote-request insertion/FK lock waits so a request cannot commit after revocation.';

-- SOURCE: 20261027220000_customer_cart_member_revocation_guard.sql
CREATE OR REPLACE FUNCTION public.get_customer_cart()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer_id uuid;
  v_locked_customer_id uuid;
  v_cart_id uuid;
  v_updated_at timestamptz;
  v_items jsonb := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR public.is_staff()
     OR public.current_customer_id() IS NULL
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

  -- Serialize cart reads with membership revocation. If revocation holds the customer
  -- row first, this read waits and re-checks membership after the lock is granted.
  v_customer_id := public.current_customer_id();
  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'company membership is no longer active for persistent cart';
  END IF;

  SELECT c.id
    INTO v_locked_customer_id
    FROM public.customers AS c
   WHERE c.id = v_customer_id
     AND c.organization_id = v_org
   FOR SHARE;

  IF v_locked_customer_id IS NULL
     OR public.current_customer_id() IS DISTINCT FROM v_customer_id THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'company membership is no longer active for persistent cart';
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
  v_customer_id uuid;
  v_locked_customer_id uuid;
  v_item jsonb;
  v_product_id uuid;
  v_quantity integer;
  v_seen uuid[] := ARRAY[]::uuid[];
  v_validated jsonb := '[]'::jsonb;
  v_cart_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR public.is_staff()
     OR public.current_customer_id() IS NULL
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

  -- Lock and re-check membership before examining client-supplied product IDs.
  -- This serializes cart reads/writes against the owner's FOR UPDATE revocation lock.
  v_customer_id := public.current_customer_id();
  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'company membership is no longer active for persistent cart';
  END IF;

  SELECT c.id
    INTO v_locked_customer_id
    FROM public.customers AS c
   WHERE c.id = v_customer_id
     AND c.organization_id = v_org
   FOR SHARE;

  IF v_locked_customer_id IS NULL
     OR public.current_customer_id() IS DISTINCT FROM v_customer_id THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'company membership is no longer active for persistent cart';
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
COMMENT ON FUNCTION public.get_customer_cart() IS
  'Returns the authenticated customer cart only while customer ownership or company membership is active; serializes reads against member revocation and returns no prices or totals.';
COMMENT ON FUNCTION public.sync_customer_cart(jsonb) IS
  'Atomically replaces the authenticated customer cart after strict tenant/product/quantity validation and serializes writes against company-member revocation.';

-- SOURCE: 20261027230000_customer_return_status_revocation_guard.sql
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
  v_customer_id uuid;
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

  -- Resolve the same candidate first, then lock/re-check that exact row. The second
  -- predicate prevents the query from falling through to a different customer if the
  -- chosen customer's status changes while the FOR SHARE lock is waiting.
  SELECT c.id INTO v_customer_id
    FROM public.customers c
   WHERE c.profile_id = v_actor AND c.organization_id = v_org AND c.status = 'approved'
   ORDER BY c.created_at, c.id
   LIMIT 1;
  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='approved customer account required to request a return';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.id = v_customer_id
     AND c.profile_id = v_actor
     AND c.organization_id = v_org
     AND c.status = 'approved'
   FOR SHARE;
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
COMMENT ON FUNCTION public.request_customer_return(uuid,jsonb,text,text,text) IS
  'Customer-owned delivered-order return intake with line ownership, remaining quantity, idempotency and tenant guards; locks the approved customer row so status changes serialize at the mutation boundary.';

-- SOURCE: 20261027240000_customer_statement_member_scope_guard.sql
CREATE OR REPLACE FUNCTION public.get_customer_account_statement()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid;
  v_org uuid;
  v_target_customer uuid;
  v_invoices jsonb;
  v_payments jsonb;
  v_credits jsonb;
  v_summary jsonb;
  v_summary_as_of_utc timestamptz := pg_catalog.clock_timestamp();
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT EXISTS (
    SELECT 1
      FROM public.profiles p
     WHERE p.id=v_profile
       AND p.auth_user_id=auth.uid()
       AND p.is_active
       AND p.organization_id=public.current_organization_id()
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated active customer required for account statement';
  END IF;

  IF NOT public.current_customer_can('statement.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='company member is not allowed to read the account statement';
  END IF;

  v_target_customer := public.current_customer_id();
  IF v_target_customer IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account is not linked to the active profile';
  END IF;

  -- Lock the exact tenant-scoped customer row and re-check capability after any wait.
  -- This serializes statement reads with member revocation without widening the data scope.
  SELECT c.id, c.organization_id INTO v_customer, v_org
    FROM public.customers c
   WHERE c.id=v_target_customer
     AND c.organization_id=public.current_organization_id()
     AND c.status='approved'
   FOR SHARE;

  IF v_customer IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account is not linked to the active profile';
  END IF;

  IF NOT public.current_customer_can('statement.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='company member is not allowed to read the account statement';
  END IF;

  -- A posted credit that cannot be reconciled to its original invoice is not safe to
  -- silently omit from the customer's balance. Reversed memos are excluded below.
  IF EXISTS (
    SELECT 1
      FROM public.customer_return_credit_memos cm
      LEFT JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
       AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org
       AND cm.customer_id=v_customer
       AND cm.status='posted'
       AND (ci.id IS NULL OR cm.currency IS DISTINCT FROM ci.currency)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='posted credit memo source or currency does not reconcile to the customer invoice';
  END IF;

  -- Detail is capped, but each invoice carries a full-ledger payment aggregate
  -- so old payments remain reflected even when omitted from the 500-row payment list.
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',i.id,
    'invoice_number',i.invoice_number,
    'order_id',i.order_id,
    'customer_id',i.customer_id,
    'status',i.status,
    'issued_at',i.issued_at,
    'due_at',i.due_at,
    'currency',i.currency,
    'subtotal',i.subtotal,
    'tax_amount',i.tax_amount,
    'total_amount',i.total_amount,
    'paid_amount',i.paid_amount::text,
    'credit_memo_amount',i.credit_memo_amount::text,
    'outstanding_amount',(CASE WHEN i.status='void' THEN 0 ELSE GREATEST(i.total_amount-i.paid_amount-i.credit_memo_amount,0) END)::numeric(15,2)::text
  ) ORDER BY i.issued_at DESC),'[]'::jsonb)
    INTO v_invoices
    FROM (
      SELECT ci.*,
             COALESCE(payments_by_invoice.paid_amount,0) AS paid_amount,
             COALESCE(credits_by_invoice.credited_amount,0) AS credit_memo_amount
        FROM public.customer_invoices ci
        LEFT JOIN (
          SELECT cp.invoice_id, SUM(cp.amount) AS paid_amount
            FROM public.customer_payments cp
           WHERE cp.organization_id=v_org
             AND cp.customer_id=v_customer
           GROUP BY cp.invoice_id
        ) payments_by_invoice ON payments_by_invoice.invoice_id=ci.id
        LEFT JOIN (
          SELECT cm.invoice_id, SUM(cm.total_amount) AS credited_amount
            FROM public.customer_return_credit_memos cm
           WHERE cm.organization_id=v_org
             AND cm.customer_id=v_customer
             AND cm.status='posted'
           GROUP BY cm.invoice_id
        ) credits_by_invoice ON credits_by_invoice.invoice_id=ci.id
       WHERE ci.organization_id=v_org AND ci.customer_id=v_customer
       ORDER BY ci.issued_at DESC, ci.id
       LIMIT 200
    ) i;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',p.id,
    'invoice_id',p.invoice_id,
    'amount',p.amount,
    'paid_at',p.paid_at
  ) ORDER BY p.paid_at DESC),'[]'::jsonb)
    INTO v_payments
    FROM (
      SELECT cp.*
        FROM public.customer_payments cp
       WHERE cp.organization_id=v_org AND cp.customer_id=v_customer
       ORDER BY cp.paid_at DESC, cp.id
       LIMIT 500
    ) p;

  -- Credit detail is separately bounded; the financial summary below is full-ledger.
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',m.id,
    'invoice_id',m.invoice_id,
    'invoice_number',m.invoice_number,
    'memo_number',m.memo_number,
    'currency',m.currency,
    'total_amount',m.total_amount::text,
    'posted_at',m.posted_at
  ) ORDER BY m.posted_at DESC,m.id),'[]'::jsonb)
    INTO v_credits
    FROM (
      SELECT cm.*,ci.invoice_number
        FROM public.customer_return_credit_memos cm
        JOIN public.customer_invoices ci
          ON ci.id=cm.invoice_id
         AND ci.organization_id=cm.organization_id
         AND ci.customer_id=cm.customer_id
       WHERE cm.organization_id=v_org
         AND cm.customer_id=v_customer
         AND cm.status='posted'
       ORDER BY cm.posted_at DESC,cm.id
       LIMIT 500
    ) m;

  WITH payments_by_invoice AS (
    SELECT cp.invoice_id, SUM(cp.amount) AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id=v_org
       AND cp.customer_id=v_customer
     GROUP BY cp.invoice_id
  ),
  credits_by_invoice AS (
    SELECT cm.invoice_id, SUM(cm.total_amount) AS credited_amount
      FROM public.customer_return_credit_memos cm
      JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
       AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org
       AND cm.customer_id=v_customer
       AND cm.status='posted'
       AND cm.currency=ci.currency
     GROUP BY cm.invoice_id
  ),
  invoice_balances AS (
    SELECT
      ci.currency,
      ci.due_at,
      ci.total_amount AS invoiced_amount,
      COALESCE(pbi.paid_amount,0) AS paid_amount,
      COALESCE(cbi.credited_amount,0) AS credited_amount,
      GREATEST(ci.total_amount-COALESCE(pbi.paid_amount,0)-COALESCE(cbi.credited_amount,0),0) AS outstanding_amount
    FROM public.customer_invoices ci
    LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id=ci.id
    LEFT JOIN credits_by_invoice cbi ON cbi.invoice_id=ci.id
    WHERE ci.organization_id=v_org
      AND ci.customer_id=v_customer
      AND ci.status <> 'void'
  ),
  summary_by_currency AS (
    SELECT
      ib.currency,
      COALESCE(SUM(ib.invoiced_amount),0) AS invoiced,
      COALESCE(SUM(ib.paid_amount),0) AS paid,
      COALESCE(SUM(ib.credited_amount),0) AS credited,
      COALESCE(SUM(ib.outstanding_amount),0) AS outstanding,
      COUNT(*) FILTER (
        WHERE ib.outstanding_amount > 0 AND ib.due_at IS NOT NULL AND (ib.due_at AT TIME ZONE 'UTC')::date < (v_summary_as_of_utc AT TIME ZONE 'UTC')::date
      )::integer AS overdue_invoice_count,
      COALESCE(SUM(ib.outstanding_amount) FILTER (
        WHERE ib.outstanding_amount > 0 AND ib.due_at IS NOT NULL AND (ib.due_at AT TIME ZONE 'UTC')::date < (v_summary_as_of_utc AT TIME ZONE 'UTC')::date
      ),0) AS overdue_outstanding,
      COUNT(*) FILTER (
        WHERE ib.outstanding_amount > 0 AND ib.due_at IS NULL
      )::integer AS unknown_due_date_invoice_count,
      COALESCE(SUM(ib.outstanding_amount) FILTER (
        WHERE ib.outstanding_amount > 0 AND ib.due_at IS NULL
      ),0) AS unknown_due_date_outstanding
    FROM invoice_balances ib
    GROUP BY ib.currency
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'currency',s.currency,
    'invoiced',s.invoiced::text,
    'paid',s.paid::text,
    'credited',s.credited::text,
    'outstanding',s.outstanding::text,
    'overdue_invoice_count',s.overdue_invoice_count,
    'overdue_outstanding',s.overdue_outstanding::text,
    'unknown_due_date_invoice_count',s.unknown_due_date_invoice_count,
    'unknown_due_date_outstanding',s.unknown_due_date_outstanding::text
  ) ORDER BY s.currency),'[]'::jsonb)
    INTO v_summary
    FROM summary_by_currency s;

  RETURN pg_catalog.jsonb_build_object(
    'invoices',v_invoices,
    'payments',v_payments,
    'credits',v_credits,
    'summary_as_of_utc',v_summary_as_of_utc,
    'summary',v_summary
  );
END;
$$;
REVOKE ALL ON FUNCTION public.get_customer_account_statement() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_account_statement() TO authenticated;
COMMENT ON FUNCTION public.get_customer_account_statement() IS
  'Returns only the active tenant customer statement for owner or authorized finance members; revalidates statement.read after acquiring a customer-row share lock and includes full-ledger invoice/payment/posted-credit balances with bounded details.';

-- SOURCE: 20261027250000_storefront_saved_product_member_revocation_guard.sql
CREATE OR REPLACE FUNCTION public.list_storefront_saved_products()
RETURNS uuid[]
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
  v_customer_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '28000', MESSAGE = 'Authentication required';
  END IF;

  SELECT p.id, p.organization_id
    INTO v_profile_id, v_organization_id
  FROM public.profiles AS p
  WHERE p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = public.current_organization_id()
  LIMIT 1;

  IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active tenant profile is required';
  END IF;

  IF NOT public.is_staff() THEN
    v_customer_id := public.current_customer_id();
    IF v_customer_id IS NULL OR NOT public.current_customer_can('catalog.read') THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Active customer membership with storefront catalog access is required';
    END IF;

    PERFORM 1
      FROM public.customers AS c
     WHERE c.id = v_customer_id
       AND c.organization_id = v_organization_id
       AND c.status = 'approved'
     FOR SHARE;

    IF NOT FOUND OR NOT public.current_customer_can('catalog.read') THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Active customer membership with storefront catalog access is required';
    END IF;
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
  v_customer_id uuid;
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
    AND p.organization_id = public.current_organization_id()
  LIMIT 1;

  IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active tenant profile is required';
  END IF;

  IF NOT public.is_staff() THEN
    v_customer_id := public.current_customer_id();
    IF v_customer_id IS NULL OR NOT public.current_customer_can('catalog.read') THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Active customer membership with storefront catalog access is required';
    END IF;

    PERFORM 1
      FROM public.customers AS c
     WHERE c.id = v_customer_id
       AND c.organization_id = v_organization_id
       AND c.status = 'approved'
     FOR SHARE;

    IF NOT FOUND OR NOT public.current_customer_can('catalog.read') THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Active customer membership with storefront catalog access is required';
    END IF;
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

-- SOURCE: 20261027260000_checkout_validation_member_revocation_guard.sql
CREATE OR REPLACE FUNCTION public.validate_checkout_cart(p_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_organization_id uuid;
  v_customer_id uuid;
  v_preview jsonb;
  v_items jsonb;
  v_safe_items jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'sign in required';
  END IF;

  SELECT p.organization_id
    INTO v_organization_id
    FROM public.profiles AS p
   WHERE p.id = v_profile_id
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF v_organization_id IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.organizations AS o
        WHERE o.id = v_organization_id
          AND o.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active organization context required';
  END IF;

  IF NOT public.is_staff() THEN
    v_customer_id := public.current_customer_id();

    IF v_customer_id IS NULL OR NOT public.current_customer_can('catalog.read') THEN
      RAISE EXCEPTION USING ERRCODE = '42501',
        MESSAGE = 'Active customer membership with storefront catalog access is required';
    END IF;

    -- Match the lock used by company-member revocation. Recheck capability after
    -- waiting so a request that races the revoke cannot validate with stale scope.
    PERFORM 1
      FROM public.customers AS c
     WHERE c.id = v_customer_id
       AND c.organization_id = v_organization_id
       AND c.status = 'approved'
     FOR SHARE;

    IF NOT FOUND OR NOT public.current_customer_can('catalog.read') THEN
      RAISE EXCEPTION USING ERRCODE = '42501',
        MESSAGE = 'Active customer membership with storefront catalog access is required';
    END IF;
  END IF;

  -- Keep financial preview on the trusted server boundary; only safe metadata leaves.
  v_preview := public.preview_order_pricing(p_items);
  v_items := coalesce(v_preview->'items', '[]'::jsonb);
  IF pg_catalog.jsonb_typeof(v_items) <> 'array'
     OR pg_catalog.jsonb_array_length(v_items) < 1 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'تعذر التحقق من أصناف السلة';
  END IF;

  SELECT pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'product_id', line.value->'product_id',
      'name', line.value->'name',
      'item_code', line.value->'item_code',
      'unit', line.value->'unit',
      'quantity', line.value->'quantity'
    ) ORDER BY line.ordinality
  )
    INTO v_safe_items
    FROM pg_catalog.jsonb_array_elements(v_items) WITH ORDINALITY AS line(value, ordinality);

  RETURN pg_catalog.jsonb_build_object(
    'valid', true,
    'items', coalesce(v_safe_items, '[]'::jsonb),
    'item_count', pg_catalog.jsonb_array_length(v_items),
    'currency', coalesce(v_preview->>'currency', 'YER'),
    'pricing_verified', true
  );
END
$function$;
REVOKE ALL ON FUNCTION public.validate_checkout_cart(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.validate_checkout_cart(jsonb) TO authenticated;
COMMENT ON FUNCTION public.validate_checkout_cart(jsonb) IS
  'Customer-facing non-financial validation only. Requires active approved membership for customer actors, serializes with membership revocation, and never returns unit prices or totals.';

-- SOURCE: 20261027270000_storefront_price_member_revocation_guard.sql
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
                  AND r.role IN ('admin','manager','staff')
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

      -- Serialize price resolution against owner-triggered membership revocation.
      -- The revocation RPC holds FOR UPDATE on this same customer row. After waiting,
      -- re-evaluate the active membership capability before returning any price row.
      SELECT c.status, c.tier INTO v_customer_status, v_tier
        FROM public.customers c
       WHERE c.id = v_customer_id
         AND c.organization_id = v_organization_id
       FOR SHARE;
      IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
        RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='approved customer required to resolve catalog prices';
      END IF;
      IF NOT public.current_customer_can('catalog.read') THEN
        RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer membership lacks permission to resolve catalog prices';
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
      SELECT p.id, NULL::numeric(15,2)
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
  'Returns only caller-specific prices from the current customer tier. When show_price_on_cards is disabled, customer RPC calls return NULL for unit_price, never a numeric sentinel; raw tier-price rows remain inaccessible to browser roles.';

-- SOURCE: 20261027280000_customer_invoice_pdf_member_revocation_guard.sql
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
  'Returns only the active customer''s own invoice, omits financial values according to tenant settings, and locks/re-checks invoices.read after waits so an in-flight PDF read cannot outlive company-member revocation.';
NOTIFY pgrst, 'reload schema';
