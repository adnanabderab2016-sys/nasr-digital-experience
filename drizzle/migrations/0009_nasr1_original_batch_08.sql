-- SOURCE: 20261031030000_intelligence_inventory_aggregate.sql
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
           coalesce(pg_catalog.sum(oi.quantity),0)::numeric(18,3)
      INTO v_sold_rows,v_sold
      FROM public.order_items oi
      JOIN public.orders o
        ON o.id=oi.order_id AND o.organization_id=v_org
     WHERE oi.product_id=v_product.id
       AND o.status IN ('delivered','invoiced')
       AND o.created_at>=p_period_from::timestamp
       AND o.created_at<(p_period_to+1)::timestamp
       AND o.created_at<=p_as_of
       AND o.updated_at<=p_as_of;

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

    v_evidence:=v_evidence||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'id',v_movement_evidence_id,
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','inventory.movement_history','recordId',v_product.id::text,'version','v1'),
        'sourceTimestamp',p_as_of,'asOf',p_as_of,'period',v_period,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      ),
      pg_catalog.jsonb_build_object(
        'id',v_sales_evidence_id,
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','orders.completed_sales_quantity','recordId',v_product.id::text,'version','v1'),
        'sourceTimestamp',p_as_of,'asOf',p_as_of,'period',v_period,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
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
      'value',v_sold,
      'unit','QUANTITY','unitOfMeasure',v_product.unit,
      'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE',
      'period',v_period,'asOf',p_as_of,
      'lineage',pg_catalog.jsonb_build_object(
        'evidenceIds',pg_catalog.jsonb_build_array(v_sales_evidence_id),
        'calculatedAt',p_as_of,'formulaId','inventory.completed-sales-quantity','formulaVersion','1',
        'transformations',pg_catalog.jsonb_build_array('sum of delivered and invoiced order item quantities in the requested period')
      ),
      'warnings','[]'::jsonb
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
  'Complete tenant-scoped inventory evidence. Movement coverage and sales quantities come from full same-organization scans; current ATP/reorder values require persisted balances; supplier lead time is quantity-weighted from actual submitted-to-received purchase records. Cost exposure and average historical inventory remain unavailable until source records exist.';

-- SOURCE: 20261102120000_customer_payment_receipt_allocation.sql
CREATE TABLE IF NOT EXISTS public.customer_payment_receipts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  total_amount numeric(15,2) NOT NULL CHECK (total_amount > 0),
  allocation_count integer NOT NULL CHECK (allocation_count BETWEEN 2 AND 50),
  payment_method text NOT NULL CHECK (payment_method IN ('cash','transfer','card','credit_adjustment','other')),
  reference text,
  notes text,
  paid_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  idempotency_key uuid NOT NULL,
  request_fingerprint text NOT NULL CHECK (request_fingerprint ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (id, organization_id, customer_id)
);
GRANT ALL ON TABLE public."customer_payment_receipts" TO service_role;
ALTER TABLE public.customer_payments
  ADD COLUMN IF NOT EXISTS receipt_id uuid;
DO $constraint$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid='public.customer_payments'::regclass
      AND conname='customer_payments_receipt_tenant_fk'
  ) THEN
    ALTER TABLE public.customer_payments
      ADD CONSTRAINT customer_payments_receipt_tenant_fk
      FOREIGN KEY (receipt_id, organization_id, customer_id)
      REFERENCES public.customer_payment_receipts(id, organization_id, customer_id)
      ON DELETE RESTRICT;
  END IF;
END
$constraint$;
CREATE INDEX IF NOT EXISTS customer_payments_receipt_id_idx
  ON public.customer_payments (receipt_id, paid_at DESC)
  WHERE receipt_id IS NOT NULL;
ALTER TABLE public.customer_payment_receipts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.customer_payment_receipts FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT ON public.customer_payment_receipts TO authenticated;
DROP POLICY IF EXISTS customer_payment_receipts_scoped_read ON public.customer_payment_receipts;
CREATE POLICY customer_payment_receipts_scoped_read
  ON public.customer_payment_receipts
  FOR SELECT TO authenticated
  USING (
    organization_id = (
      SELECT p.organization_id
        FROM public.profiles p
       WHERE p.id=public.current_profile_id()
         AND p.auth_user_id=auth.uid()
         AND p.is_active=true
    )
    AND public.can_manage_finance()
  );
CREATE OR REPLACE FUNCTION public.record_customer_payment_allocation(
  p_allocations jsonb,
  p_payment_method text,
  p_idempotency_key uuid,
  p_reference text DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer uuid;
  v_currency text;
  v_method text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_method,'')));
  v_reference text;
  v_notes text;
  v_paid_at timestamptz := pg_catalog.now();
  v_count integer := 0;
  v_key_count integer;
  v_invoice_id uuid;
  v_amount_raw numeric;
  v_total numeric(15,2) := 0;
  v_paid numeric(15,2);
  v_credited numeric(15,2);
  v_invoice public.customer_invoices%ROWTYPE;
  v_input_allocations jsonb := '[]'::jsonb;
  v_normalized_allocations jsonb;
  v_request_payload jsonb;
  v_fingerprint text;
  v_existing_fingerprint text;
  v_existing_receipt uuid;
  v_existing_total numeric(15,2);
  v_existing_currency text;
  v_existing_count integer;
  v_receipt uuid;
  v_payment uuid;
  v_child_key uuid;
  v_child_fingerprint text;
  v_line record;
  v_lock record;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='finance permission required to record a customer payment receipt';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile
     AND p.auth_user_id=auth.uid()
     AND p.is_active=true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active finance organization context required';
  END IF;

  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment receipt idempotency key is required';
  END IF;
  IF p_allocations IS NULL OR pg_catalog.jsonb_typeof(p_allocations) IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_allocations) NOT BETWEEN 2 AND 50 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='a payment receipt requires between 2 and 50 invoice allocations';
  END IF;
  IF v_method NOT IN ('cash','transfer','card','credit_adjustment','other') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid payment method';
  END IF;

  v_reference := nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_reference,'')),200),'');
  v_notes := nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_notes,'')),1000),'');

  -- Normalize and validate every line before taking locks or writing receipt data.
  FOR v_line IN
    SELECT item.value
      FROM pg_catalog.jsonb_array_elements(p_allocations) AS item(value)
  LOOP
    IF pg_catalog.jsonb_typeof(v_line.value) IS DISTINCT FROM 'object'
       OR NOT (v_line.value ? 'invoice_id')
       OR NOT (v_line.value ? 'amount') THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='each receipt allocation must contain invoice_id and amount only';
    END IF;

    SELECT pg_catalog.count(*)::integer INTO v_key_count
      FROM pg_catalog.jsonb_object_keys(v_line.value) AS keys(key);
    IF v_key_count <> 2 THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='receipt allocation contains unsupported fields';
    END IF;

    IF nullif(v_line.value->>'invoice_id','') IS NULL
       OR nullif(v_line.value->>'amount','') IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='receipt allocation invoice and amount are required';
    END IF;

    v_invoice_id := (v_line.value->>'invoice_id')::uuid;
    v_amount_raw := (v_line.value->>'amount')::numeric;
    IF v_amount_raw::text IN ('NaN','Infinity','-Infinity')
       OR v_amount_raw <= 0
       OR v_amount_raw <> pg_catalog.round(v_amount_raw,2)
       OR v_amount_raw > 9999999999999.99 THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='each allocation amount must be finite, positive and exact to two decimal places';
    END IF;
    IF EXISTS (
      SELECT 1
        FROM pg_catalog.jsonb_array_elements(v_input_allocations) AS existing(value)
       WHERE existing.value->>'invoice_id'=v_invoice_id::text
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='an invoice may appear only once in a payment receipt';
    END IF;

    v_total := v_total + v_amount_raw::numeric(15,2);
    v_count := v_count + 1;
    v_input_allocations := v_input_allocations || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('invoice_id',v_invoice_id::text,'amount',v_amount_raw::numeric(15,2)::text)
    );
  END LOOP;

  SELECT pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'invoice_id',allocation.invoice_id::text,
      'amount',allocation.amount::numeric(15,2)::text
    )
    ORDER BY allocation.invoice_id
  )
    INTO v_normalized_allocations
    FROM pg_catalog.jsonb_to_recordset(v_input_allocations)
      AS allocation(invoice_id uuid, amount numeric);

  v_request_payload := pg_catalog.jsonb_build_object(
    'allocations',v_normalized_allocations,
    'payment_method',v_method,
    'reference',v_reference,
    'notes',v_notes
  );
  v_fingerprint := public.customer_payment_request_sha256(v_request_payload::text);

  -- Lock the receipt request key first. Exact retries replay one canonical receipt.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':customer-payment-receipt:'||p_idempotency_key::text,0)
  );

  SELECT r.id,r.request_fingerprint,r.total_amount,r.currency,r.allocation_count
    INTO v_existing_receipt,v_existing_fingerprint,v_existing_total,v_existing_currency,v_existing_count
    FROM public.customer_payment_receipts r
   WHERE r.organization_id=v_org
     AND r.idempotency_key=p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='payment receipt idempotency key reused with a different allocation payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'receipt_id',v_existing_receipt,
      'total_amount',v_existing_total::text,
      'currency',v_existing_currency,
      'allocation_count',v_existing_count,
      'replayed',true
    );
  END IF;

  -- Use the same invoice-settlement namespace as single-invoice payments and credit posting.
  -- A stable UUID order prevents two overlapping multi-invoice requests from deadlocking.
  FOR v_lock IN
    SELECT (item.value->>'invoice_id')::uuid AS invoice_id
      FROM pg_catalog.jsonb_array_elements(v_normalized_allocations) AS item(value)
     ORDER BY (item.value->>'invoice_id')::uuid
  LOOP
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtextextended(
        v_org::text||':customer-invoice-settlement:'||v_lock.invoice_id::text,
        0
      )
    );
  END LOOP;

  -- Reconcile every invoice after all settlement locks have been acquired.
  FOR v_line IN
    SELECT
      (item.value->>'invoice_id')::uuid AS invoice_id,
      (item.value->>'amount')::numeric(15,2) AS amount
      FROM pg_catalog.jsonb_array_elements(v_normalized_allocations) AS item(value)
     ORDER BY (item.value->>'invoice_id')::uuid
  LOOP
    SELECT i.* INTO v_invoice
      FROM public.customer_invoices i
     WHERE i.id=v_line.invoice_id
       AND i.organization_id=v_org;
    IF NOT FOUND OR v_invoice.status='void' THEN
      RAISE EXCEPTION USING ERRCODE='P0002',
        MESSAGE='one or more active invoices are unavailable in the current organization';
    END IF;

    IF v_customer IS NULL THEN
      v_customer := v_invoice.customer_id;
      v_currency := v_invoice.currency;
    ELSIF v_invoice.customer_id IS DISTINCT FROM v_customer THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='all receipt allocations must belong to the same customer';
    ELSIF v_invoice.currency IS DISTINCT FROM v_currency THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='all receipt allocations must use the same currency; foreign exchange is not performed';
    END IF;

    IF EXISTS (
      SELECT 1
        FROM public.customer_return_credit_memos cm
        LEFT JOIN public.customer_invoices ci
          ON ci.id=cm.invoice_id
         AND ci.organization_id=cm.organization_id
         AND ci.customer_id=cm.customer_id
       WHERE cm.organization_id=v_org
         AND cm.invoice_id=v_invoice.id
         AND cm.status='posted'
         AND (ci.id IS NULL OR cm.currency IS DISTINCT FROM v_invoice.currency)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='posted credit memo source or currency does not reconcile to the invoice';
    END IF;

    SELECT COALESCE(pg_catalog.sum(cp.amount),0)::numeric(15,2)
      INTO v_paid
      FROM public.customer_payments cp
     WHERE cp.organization_id=v_org
       AND cp.invoice_id=v_invoice.id
       AND cp.customer_id=v_invoice.customer_id;

    SELECT COALESCE(pg_catalog.sum(cm.total_amount),0)::numeric(15,2)
      INTO v_credited
      FROM public.customer_return_credit_memos cm
     WHERE cm.organization_id=v_org
       AND cm.invoice_id=v_invoice.id
       AND cm.customer_id=v_invoice.customer_id
       AND cm.status='posted'
       AND cm.currency=v_invoice.currency;

    IF v_paid+v_credited>v_invoice.total_amount THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='recorded payments and posted credits exceed an invoice total; reconcile source records before accepting the receipt';
    END IF;
    IF v_line.amount>v_invoice.total_amount-v_paid-v_credited THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='one or more receipt allocations exceed the remaining invoice balance after posted credits';
    END IF;
  END LOOP;

  INSERT INTO public.customer_payment_receipts(
    organization_id,customer_id,currency,total_amount,allocation_count,payment_method,
    reference,notes,paid_at,created_by,idempotency_key,request_fingerprint
  )
  VALUES(
    v_org,v_customer,v_currency,v_total,v_count,v_method,v_reference,v_notes,
    v_paid_at,v_profile,p_idempotency_key,v_fingerprint
  )
  RETURNING id INTO v_receipt;

  -- Maintain the existing per-invoice payment ledger. Statements, aging and the
  -- accounting journal source all continue to see one payment row per invoice.
  FOR v_line IN
    SELECT
      (item.value->>'invoice_id')::uuid AS invoice_id,
      (item.value->>'amount')::numeric(15,2) AS amount
      FROM pg_catalog.jsonb_array_elements(v_normalized_allocations) AS item(value)
     ORDER BY (item.value->>'invoice_id')::uuid
  LOOP
    v_child_key := pg_catalog.gen_random_uuid();
    v_child_fingerprint := public.customer_payment_request_sha256(
      pg_catalog.jsonb_build_object(
        'receipt_id',v_receipt,
        'invoice_id',v_line.invoice_id,
        'amount',v_line.amount::text
      )::text
    );
    INSERT INTO public.customer_payments(
      organization_id,customer_id,invoice_id,amount,payment_method,reference,notes,
      paid_at,created_by,idempotency_key,request_fingerprint,receipt_id
    )
    VALUES(
      v_org,v_customer,v_line.invoice_id,v_line.amount,v_method,v_reference,v_notes,
      v_paid_at,v_profile,v_child_key,v_child_fingerprint,v_receipt
    )
    RETURNING id INTO v_payment;
  END LOOP;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_org,v_profile,'customer_payment_receipt.recorded','customer_payment_receipt',v_receipt,
    '{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'customer_id',v_customer,
      'currency',v_currency,
      'total_amount',v_total::text,
      'allocation_count',v_count,
      'allocations',v_normalized_allocations,
      'payment_method',v_method,
      'reference',v_reference,
      'paid_at',v_paid_at,
      'idempotency_key_present',true
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'receipt_id',v_receipt,
    'total_amount',v_total::text,
    'currency',v_currency,
    'allocation_count',v_count,
    'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.record_customer_payment_allocation(jsonb,text,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_customer_payment_allocation(jsonb,text,uuid,text,text) TO authenticated;
COMMENT ON TABLE public.customer_payment_receipts IS
  'One tenant-scoped idempotent customer receipt. Child customer_payments rows are invoice allocations; their sum equals total_amount.';
COMMENT ON FUNCTION public.record_customer_payment_allocation(jsonb,text,uuid,text,text) IS
  'Atomically records one same-customer/same-currency receipt across 2..50 invoices. Uses sorted invoice settlement locks, exact-decimal allocations, tenant/role guards, idempotent replay and receipt/allocation audit. Performs no FX conversion.';

-- SOURCE: 20261102175500_inventory_sales_movement_period.sql
CREATE INDEX IF NOT EXISTS inventory_order_sale_window_idx
  ON public.inventory_movements(product_id,created_at,reference_id)
  WHERE movement_type='sale' AND reference_type='order';
COMMENT ON INDEX public.inventory_order_sale_window_idx IS
  'Supports tenant-scoped shipped-sales velocity from order sale movements, filtered by movement timestamp.';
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
  'Tenant-scoped inventory evidence. Sales velocity is measured from same-tenant negative order sale movements by shipment timestamp; every shipped/delivered/invoiced order line must reconcile exactly to its sale movements or the sales metric is withheld. Current ATP/reorder values require persisted balances; supplier lead time is quantity-weighted from actual submitted-to-received purchase records. Cost exposure and average historical inventory remain unavailable until source records exist.';

-- SOURCE: 20261102183100_customer_payment_receipt_print.sql
ALTER TABLE public.customer_payment_receipts
  ADD COLUMN IF NOT EXISTS receipt_number bigint GENERATED ALWAYS AS IDENTITY;
CREATE UNIQUE INDEX IF NOT EXISTS customer_payment_receipts_org_number_uidx
  ON public.customer_payment_receipts (organization_id, receipt_number);
CREATE INDEX IF NOT EXISTS customer_payment_receipts_org_paid_at_idx
  ON public.customer_payment_receipts (organization_id, paid_at DESC, id DESC);
CREATE OR REPLACE FUNCTION public.get_customer_payment_receipt_print_options(
  p_limit integer DEFAULT 100,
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

  SELECT pg_catalog.count(*)
    INTO v_total
    FROM public.customer_payment_receipts r
   WHERE r.organization_id = v_org;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', page.id::text,
        'receipt_number', page.receipt_number::text,
        'customer_code', page.customer_code,
        'customer_name', page.customer_name,
        'currency', page.currency,
        'total_amount', page.total_amount::text,
        'allocation_count', page.allocation_count,
        'paid_at', page.paid_at,
        'payment_method', page.payment_method,
        'reference', page.reference
      )
      ORDER BY page.paid_at DESC, page.id DESC
    ),
    '[]'::jsonb
  )
    INTO v_receipts
    FROM (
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
      JOIN public.customers c
        ON c.id = r.customer_id
       AND c.organization_id = r.organization_id
      WHERE r.organization_id = v_org
      ORDER BY r.paid_at DESC, r.id DESC
      LIMIT p_limit
      OFFSET p_offset
    ) AS page;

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
STABLE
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

  SELECT
    pg_catalog.count(*)::integer,
    pg_catalog.count(DISTINCT cp.invoice_id)::integer,
    COALESCE(pg_catalog.sum(cp.amount), 0)::numeric(15,2),
    pg_catalog.count(*) FILTER (
      WHERE cp.amount <= 0
         OR cp.customer_id IS DISTINCT FROM v_receipt.customer_id
         OR invoice.id IS NULL
         OR invoice.currency IS DISTINCT FROM v_receipt.currency
    )::integer
    INTO
      v_allocation_count,
      v_distinct_invoice_count,
      v_allocation_total,
      v_invalid_allocation_count
    FROM public.customer_payments cp
    LEFT JOIN public.customer_invoices invoice
      ON invoice.id = cp.invoice_id
     AND invoice.organization_id = cp.organization_id
     AND invoice.customer_id = cp.customer_id
   WHERE cp.organization_id = v_org
     AND cp.receipt_id = v_receipt.id;

  IF v_receipt.receipt_number IS NULL
     OR v_allocation_count <> v_receipt.allocation_count
     OR v_allocation_count NOT BETWEEN 2 AND 50
     OR v_distinct_invoice_count <> v_allocation_count
     OR v_invalid_allocation_count <> 0
     OR v_allocation_total IS DISTINCT FROM v_receipt.total_amount THEN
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

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'invoice_number', invoice.invoice_number,
        'invoice_issued_at', invoice.issued_at,
        'currency', invoice.currency,
        'amount', cp.amount::text
      )
      ORDER BY invoice.issued_at, invoice.invoice_number, cp.id
    ),
    '[]'::jsonb
  )
    INTO v_allocations
    FROM public.customer_payments cp
    JOIN public.customer_invoices invoice
      ON invoice.id = cp.invoice_id
     AND invoice.organization_id = cp.organization_id
     AND invoice.customer_id = cp.customer_id
   WHERE cp.organization_id = v_org
     AND cp.customer_id = v_receipt.customer_id
     AND cp.receipt_id = v_receipt.id;

  IF pg_catalog.jsonb_array_length(v_allocations) <> v_receipt.allocation_count THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'receipt allocation details are incomplete; printing was denied';
  END IF;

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
REVOKE ALL ON FUNCTION public.get_customer_payment_receipt_print_options(integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_payment_receipt_print_options(integer,integer) TO authenticated;
REVOKE ALL ON FUNCTION public.get_staff_customer_payment_receipt_print_data(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_staff_customer_payment_receipt_print_data(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_customer_payment_receipt_print_options(integer,integer) IS
  'Paginated, tenant-derived selector for saved multi-invoice customer receipts. Excludes notes and idempotency metadata.';
COMMENT ON FUNCTION public.get_staff_customer_payment_receipt_print_data(uuid) IS
  'Finance-only receipt print snapshot. Reconciles allocation count, unique invoices, currency and exact total before returning a customer-facing allowlist.';

-- SOURCE: 20261102193000_purchase_receipt_print_history.sql
CREATE OR REPLACE FUNCTION public.fetch_purchase_order_receipt_history(
  p_purchase_order_id uuid,
  p_limit integer DEFAULT 20,
  p_offset integer DEFAULT 0
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_total integer;
  v_receipts jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true;

  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL
     OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'admin or manager role required for purchase receipt history';
  END IF;

  IF p_purchase_order_id IS NULL
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 100
     OR p_offset IS NULL OR p_offset < 0 OR p_offset > 500000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'valid purchase order and receipt history page are required';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.purchase_orders po
    WHERE po.id = p_purchase_order_id AND po.organization_id = v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'purchase order is not available in this organization';
  END IF;

  SELECT count(*)::integer INTO v_total
  FROM public.purchase_receipts r
  WHERE r.organization_id = v_org
    AND r.purchase_order_id = p_purchase_order_id;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', page.id,
        'receipt_number', page.receipt_number,
        'received_at', page.received_at,
        'item_count', page.item_count
      ) ORDER BY page.received_at DESC, page.id DESC
    ),
    '[]'::jsonb
  ) INTO v_receipts
  FROM (
    SELECT
      r.id,
      r.receipt_number,
      r.received_at,
      count(ri.id)::integer AS item_count
    FROM public.purchase_receipts r
    LEFT JOIN public.purchase_receipt_items ri
      ON ri.organization_id = r.organization_id
      AND ri.receipt_id = r.id
    WHERE r.organization_id = v_org
      AND r.purchase_order_id = p_purchase_order_id
    GROUP BY r.id, r.receipt_number, r.received_at
    ORDER BY r.received_at DESC, r.id DESC
    LIMIT p_limit OFFSET p_offset
  ) page;

  RETURN pg_catalog.jsonb_build_object(
    'receipts', v_receipts,
    'total_count', v_total,
    'limit', p_limit,
    'offset', p_offset,
    'has_more', p_offset + pg_catalog.jsonb_array_length(v_receipts) < v_total
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_order_receipt_history(uuid, integer, integer)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_order_receipt_history(uuid, integer, integer)
  TO authenticated;
CREATE OR REPLACE FUNCTION public.get_purchase_receipt_print_data(
  p_receipt_id uuid
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_receipt public.purchase_receipts%ROWTYPE;
  v_purchase_order_number text;
  v_supplier_name text;
  v_warehouse_name text;
  v_currency text;
  v_line_count integer;
  v_line_costs_complete boolean;
  v_line_total numeric(15,2);
  v_costs_complete boolean;
  v_items jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true;

  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL
     OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'admin or manager role required for purchase receipt printing';
  END IF;

  IF p_receipt_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'purchase receipt ID is required';
  END IF;

  SELECT r.*
    INTO v_receipt
  FROM public.purchase_receipts r
  WHERE r.id = p_receipt_id
    AND r.organization_id = v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'purchase receipt is not available in this organization';
  END IF;

  SELECT po.purchase_order_number, s.name, w.name, o.currency
    INTO v_purchase_order_number, v_supplier_name, v_warehouse_name, v_currency
  FROM public.purchase_orders po
  JOIN public.suppliers s
    ON s.id = po.supplier_id
   AND s.organization_id = po.organization_id
  JOIN public.warehouses w
    ON w.id = v_receipt.warehouse_id
   AND w.organization_id = v_org
  JOIN public.organizations o
    ON o.id = v_org
   AND o.is_active = true
  WHERE po.id = v_receipt.purchase_order_id
    AND po.organization_id = v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'purchase receipt references are unavailable for printing';
  END IF;

  SELECT
    count(*)::integer,
    COALESCE(bool_and(ri.unit_cost IS NOT NULL AND ri.line_total IS NOT NULL), false),
    sum(ri.line_total)::numeric(15,2)
  INTO v_line_count, v_line_costs_complete, v_line_total
  FROM public.purchase_receipt_items ri
  WHERE ri.organization_id = v_org
    AND ri.receipt_id = v_receipt.id;

  IF v_line_count < 1 OR v_line_count > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'purchase receipt item snapshot is outside the supported range';
  END IF;

  v_costs_complete :=
    v_receipt.received_cost IS NOT NULL
    AND v_line_costs_complete
    AND v_line_total IS NOT DISTINCT FROM v_receipt.received_cost;

  SELECT pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'item_code', poi.item_code_snapshot,
      'product_name', poi.product_name_snapshot,
      'unit', poi.unit_snapshot,
      'quantity_received', ri.quantity_received::text,
      'unit_cost', CASE WHEN v_costs_complete THEN ri.unit_cost::text ELSE NULL END,
      'line_total', CASE WHEN v_costs_complete THEN ri.line_total::text ELSE NULL END
    ) ORDER BY poi.product_name_snapshot, poi.item_code_snapshot, poi.id, ri.id
  ) INTO v_items
  FROM public.purchase_receipt_items ri
  JOIN public.purchase_order_items poi
    ON poi.id = ri.purchase_order_item_id
    AND poi.organization_id = ri.organization_id
    AND poi.purchase_order_id = v_receipt.purchase_order_id
  WHERE ri.organization_id = v_org
    AND ri.receipt_id = v_receipt.id;

  IF v_items IS NULL OR pg_catalog.jsonb_array_length(v_items) <> v_line_count THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'purchase receipt item snapshot is incomplete';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'receipt_number', v_receipt.receipt_number,
    'purchase_order_number', v_purchase_order_number,
    'supplier_name', v_supplier_name,
    'warehouse_name', v_warehouse_name,
    'received_at', v_receipt.received_at,
    'currency', v_currency,
    'costs_complete', v_costs_complete,
    'received_cost', CASE WHEN v_costs_complete THEN v_receipt.received_cost::text ELSE NULL END,
    'items', v_items
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_purchase_receipt_print_data(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_purchase_receipt_print_data(uuid) TO authenticated;
COMMENT ON FUNCTION public.fetch_purchase_order_receipt_history(uuid, integer, integer)
  IS 'Lists saved physical receipt identifiers and paging metadata for an active same-tenant admin/manager; never exposes direct receipt-table access.';
COMMENT ON FUNCTION public.get_purchase_receipt_print_data(uuid)
  IS 'Rebuilds a print-only snapshot from a saved receipt for an active same-tenant admin/manager; withholds all costs unless saved receipt lines reconcile exactly.';

-- SOURCE: 20261105100000_operational_task_reassignment.sql
CREATE OR REPLACE FUNCTION public.assign_operational_task(
  p_task_id uuid,
  p_assigned_to uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_task public.ai_tasks%ROWTYPE;
  v_assignee_roles text[];
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to reassign tasks';
  END IF;

  IF p_task_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='task ID is required';
  END IF;

  SELECT t.*
  INTO v_task
  FROM public.ai_tasks t
  WHERE t.id=p_task_id
    AND t.organization_id=v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='task is unavailable for this organization';
  END IF;

  IF v_task.status IN ('completed','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='only open tasks can be reassigned';
  END IF;

  IF p_assigned_to IS NOT NULL THEN
    SELECT coalesce(array_agg(r.role),'{}'::text[])
    INTO v_assignee_roles
    FROM public.profiles p
    LEFT JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.id=p_assigned_to
      AND p.organization_id=v_org
      AND p.is_active
      AND p.auth_user_id IS NOT NULL;

    IF cardinality(coalesce(v_assignee_roles,'{}'::text[]))=0 THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='assignee must be an active user in this organization';
    END IF;

    IF v_task.task_role='accountant'
       AND NOT (v_assignee_roles && ARRAY['admin','manager','accountant']::text[]) THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='accountant tasks require an accountant or manager assignee';
    ELSIF v_task.task_role='management'
       AND NOT (v_assignee_roles && ARRAY['admin','manager']::text[]) THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='management tasks require a manager assignee';
    ELSIF v_task.task_role NOT IN ('accountant','management')
       AND NOT (v_assignee_roles && ARRAY['admin','manager','staff']::text[]) THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='operational tasks require an active staff assignee';
    END IF;
  END IF;

  -- An identical replay is a no-op: do not churn updated_at or create duplicate audit rows.
  IF v_task.assigned_to IS NOT DISTINCT FROM p_assigned_to THEN
    RETURN jsonb_build_object(
      'id',v_task.id,
      'assigned_to',v_task.assigned_to,
      'task_role',v_task.task_role,
      'status',v_task.status,
      'changed',false
    );
  END IF;

  UPDATE public.ai_tasks
  SET assigned_to=p_assigned_to,
      updated_at=now()
  WHERE id=v_task.id
    AND organization_id=v_org;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_org,v_actor,'operational_task.assignee_changed','ai_task',v_task.id,
    jsonb_build_object(
      'assigned_to',v_task.assigned_to,
      'task_role',v_task.task_role,
      'status',v_task.status
    ),
    jsonb_build_object(
      'assigned_to',p_assigned_to,
      'task_role',v_task.task_role,
      'status',v_task.status
    )
  );

  RETURN jsonb_build_object(
    'id',v_task.id,
    'assigned_to',p_assigned_to,
    'task_role',v_task.task_role,
    'status',v_task.status,
    'changed',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.assign_operational_task(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.assign_operational_task(uuid,uuid) TO authenticated;
COMMENT ON FUNCTION public.assign_operational_task(uuid,uuid) IS
  'Manager-only tenant-scoped assignment/unassignment of open operational tasks; validates assignee activity and role compatibility, locks the task row, and writes an audit event.';

-- SOURCE: 20261105103000_operational_task_details_update.sql
CREATE OR REPLACE FUNCTION public.update_operational_task_details(
  p_task_id uuid,
  p_priority text,
  p_due_at timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_task public.ai_tasks%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to edit tasks';
  END IF;

  IF p_task_id IS NULL OR p_priority IS NULL
     OR p_priority NOT IN ('low','medium','high','critical') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='task ID and supported priority are required';
  END IF;

  SELECT t.*
  INTO v_task
  FROM public.ai_tasks t
  WHERE t.id=p_task_id
    AND t.organization_id=v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='task is unavailable for this organization';
  END IF;

  IF v_task.status IN ('completed','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='only open tasks can be edited';
  END IF;

  IF v_task.priority IS NOT DISTINCT FROM p_priority
     AND v_task.due_at IS NOT DISTINCT FROM p_due_at THEN
    RETURN jsonb_build_object(
      'id',v_task.id,
      'priority',v_task.priority,
      'due_at',v_task.due_at,
      'changed',false
    );
  END IF;

  UPDATE public.ai_tasks
  SET priority=p_priority,
      due_at=p_due_at,
      task_payload=coalesce(task_payload,'{}'::jsonb) || jsonb_build_object(
        'manager_overrides',jsonb_build_object(
          'priority',p_priority,
          'due_at',p_due_at,
          'updated_at',now(),
          'updated_by',v_actor
        )
      ),
      updated_at=now()
  WHERE id=v_task.id
    AND organization_id=v_org;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_org,v_actor,'operational_task.details_changed','ai_task',v_task.id,
    jsonb_build_object('priority',v_task.priority,'due_at',v_task.due_at),
    jsonb_build_object('priority',p_priority,'due_at',p_due_at)
  );

  RETURN jsonb_build_object(
    'id',v_task.id,
    'priority',p_priority,
    'due_at',p_due_at,
    'changed',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.update_operational_task_details(uuid,text,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_operational_task_details(uuid,text,timestamptz) TO authenticated;
COMMENT ON FUNCTION public.update_operational_task_details(uuid,text,timestamptz) IS
  'Manager-only tenant-scoped priority and due-date edit for open operational tasks; row-locked, idempotent and audited.';

-- SOURCE: 20261105104500_manual_operational_task_edit.sql
CREATE OR REPLACE FUNCTION public.update_manual_operational_task(
  p_task_id uuid,
  p_title text,
  p_description text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_task public.ai_tasks%ROWTYPE;
  v_title text := pg_catalog.btrim(coalesce(p_title,''));
  v_description text := nullif(pg_catalog.btrim(coalesce(p_description,'')),'');
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to edit manual tasks';
  END IF;

  IF p_task_id IS NULL OR v_title='' OR pg_catalog.length(v_title)>240
     OR pg_catalog.length(coalesce(v_description,''))>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='manual task title or description is invalid';
  END IF;

  SELECT t.*
  INTO v_task
  FROM public.ai_tasks t
  WHERE t.id=p_task_id
    AND t.organization_id=v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='task is unavailable for this organization';
  END IF;

  IF v_task.task_type IS DISTINCT FROM 'manual_operational_task'
     OR v_task.source_entity_type IS NOT NULL
     OR v_task.source_entity_id IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='source-generated tasks cannot be edited as manual tasks';
  END IF;

  IF v_task.status IN ('completed','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='only open manual tasks can be edited';
  END IF;

  IF v_task.title IS NOT DISTINCT FROM v_title
     AND v_task.description IS NOT DISTINCT FROM v_description THEN
    RETURN jsonb_build_object(
      'id',v_task.id,
      'title',v_task.title,
      'description',v_task.description,
      'changed',false
    );
  END IF;

  UPDATE public.ai_tasks
  SET title=v_title,
      description=v_description,
      updated_at=now()
  WHERE id=v_task.id
    AND organization_id=v_org;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_org,v_actor,'operational_task.manual_text_changed','ai_task',v_task.id,
    jsonb_build_object('title',v_task.title,'description',v_task.description),
    jsonb_build_object('title',v_title,'description',v_description)
  );

  RETURN jsonb_build_object(
    'id',v_task.id,
    'title',v_title,
    'description',v_description,
    'changed',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.update_manual_operational_task(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_manual_operational_task(uuid,text,text) TO authenticated;
COMMENT ON FUNCTION public.update_manual_operational_task(uuid,text,text) IS
  'Manager-only, same-tenant editing of open manual task title and description; source-generated tasks are immutable, updates are row-locked and audited.';

-- SOURCE: 20261105110000_operational_task_cancel_reason.sql
CREATE OR REPLACE FUNCTION public.upsert_operational_task(
  p_org uuid,p_title text,p_description text,p_role text,p_priority text,p_type text,
  p_event_key text,p_entity_type text,p_entity_id uuid,p_due_at timestamptz DEFAULT NULL,
  p_payload jsonb DEFAULT '{}'::jsonb,p_reopen boolean DEFAULT false
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_id uuid;
  v_title text:=pg_catalog.btrim(coalesce(p_title,''));
  v_payload jsonb:=coalesce(p_payload,'{}'::jsonb);
BEGIN
  IF p_org IS NULL OR v_title='' OR length(v_title)>240 OR p_event_key IS NULL OR length(p_event_key)>240 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid organization, title and source event key are required';
  END IF;
  IF p_role NOT IN ('sales','accountant','warehouse','purchasing','management','operations')
     OR p_priority NOT IN ('low','medium','high','critical') OR jsonb_typeof(v_payload) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid operational task attributes';
  END IF;

  INSERT INTO public.ai_tasks(organization_id,title,description,task_type,priority,status,task_role,
    source_event_key,source_entity_type,source_entity_id,due_at,task_payload,updated_at)
  VALUES(p_org,v_title,nullif(pg_catalog.left(coalesce(p_description,''),2000),''),p_type,p_priority,'pending',p_role,
    p_event_key,p_entity_type,p_entity_id,p_due_at,v_payload,now())
  ON CONFLICT (organization_id,source_event_key) WHERE source_event_key IS NOT NULL
  DO UPDATE SET
    title=EXCLUDED.title,
    description=EXCLUDED.description,
    task_type=EXCLUDED.task_type,
    task_role=EXCLUDED.task_role,
    source_entity_type=EXCLUDED.source_entity_type,
    source_entity_id=EXCLUDED.source_entity_id,
    task_payload=EXCLUDED.task_payload
      || CASE WHEN public.ai_tasks.task_payload ? 'manager_cancellation'
        THEN jsonb_build_object('manager_cancellation',public.ai_tasks.task_payload->'manager_cancellation')
        ELSE '{}'::jsonb END
      || CASE WHEN public.ai_tasks.task_payload ? 'manager_overrides'
        THEN jsonb_build_object('manager_overrides',public.ai_tasks.task_payload->'manager_overrides')
        ELSE '{}'::jsonb END,
    priority=CASE
      WHEN public.ai_tasks.task_payload ? 'manager_overrides'
      THEN coalesce(public.ai_tasks.task_payload->'manager_overrides'->>'priority',EXCLUDED.priority)
      ELSE EXCLUDED.priority
    END,
    due_at=CASE
      WHEN public.ai_tasks.task_payload ? 'manager_overrides'
      THEN NULLIF(public.ai_tasks.task_payload->'manager_overrides'->>'due_at','')::timestamptz
      ELSE EXCLUDED.due_at
    END,
    status=CASE
      WHEN public.ai_tasks.status='cancelled'
       AND public.ai_tasks.task_payload ? 'manager_cancellation' THEN 'cancelled'
      WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN 'pending'
      ELSE public.ai_tasks.status
    END,
    completed_at=CASE
      WHEN public.ai_tasks.status='cancelled'
       AND public.ai_tasks.task_payload ? 'manager_cancellation' THEN NULL
      WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL
      ELSE public.ai_tasks.completed_at
    END,
    completed_by=CASE
      WHEN public.ai_tasks.status='cancelled'
       AND public.ai_tasks.task_payload ? 'manager_cancellation' THEN NULL
      WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL
      ELSE public.ai_tasks.completed_by
    END,
    resolution_note=CASE
      WHEN public.ai_tasks.status='cancelled'
       AND public.ai_tasks.task_payload ? 'manager_cancellation' THEN public.ai_tasks.resolution_note
      WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL
      ELSE public.ai_tasks.resolution_note
    END,
    updated_at=now()
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.upsert_operational_task(uuid,text,text,text,text,text,text,text,uuid,timestamptz,jsonb,boolean) FROM PUBLIC,anon,authenticated;
COMMENT ON FUNCTION public.upsert_operational_task(uuid,text,text,text,text,text,text,text,uuid,timestamptz,jsonb,boolean) IS
  'Internal idempotent source-task upsert; preserves manager cancellation markers and cancellation state across source reconciliation.';
CREATE OR REPLACE FUNCTION public.cancel_operational_task(
  p_task_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_task public.ai_tasks%ROWTYPE;
  v_reason text := pg_catalog.btrim(coalesce(p_reason,''));
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to cancel tasks';
  END IF;

  IF p_task_id IS NULL OR v_reason='' OR pg_catalog.length(v_reason)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='task ID and a cancellation reason of 1 to 1000 characters are required';
  END IF;

  SELECT t.*
  INTO v_task
  FROM public.ai_tasks t
  WHERE t.id=p_task_id
    AND t.organization_id=v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='task is unavailable for this organization';
  END IF;

  IF v_task.status IN ('completed','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='only open tasks can be cancelled';
  END IF;

  UPDATE public.ai_tasks
  SET status='cancelled',
      completed_at=NULL,
      completed_by=NULL,
      resolution_note=v_reason,
      task_payload=coalesce(task_payload,'{}'::jsonb) || jsonb_build_object(
        'manager_cancellation',
        jsonb_build_object('reason',v_reason,'cancelled_at',now(),'cancelled_by',v_actor)
      ),
      updated_at=now()
  WHERE id=v_task.id
    AND organization_id=v_org;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_org,v_actor,'operational_task.cancelled','ai_task',v_task.id,
    jsonb_build_object('status',v_task.status,'assigned_to',v_task.assigned_to),
    jsonb_build_object('status','cancelled','assigned_to',v_task.assigned_to,'cancellation_reason',v_reason)
  );

  RETURN jsonb_build_object(
    'id',v_task.id,
    'status','cancelled',
    'cancellation_reason',v_reason
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.cancel_operational_task(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.cancel_operational_task(uuid,text) TO authenticated;
COMMENT ON FUNCTION public.cancel_operational_task(uuid,text) IS
  'Manager-only same-tenant cancellation of open tasks with mandatory persisted reason and audit event; source reconciliation preserves the cancellation until manager reopen.';

-- SOURCE: 20261105113000_operational_task_bulk_assignment.sql
CREATE OR REPLACE FUNCTION public.assign_operational_tasks(
  p_task_ids uuid[],
  p_assigned_to uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_assignee_roles text[];
  v_task public.ai_tasks%ROWTYPE;
  v_requested integer;
  v_processed integer := 0;
  v_changed integer := 0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required for bulk task assignment';
  END IF;

  IF p_task_ids IS NULL
     OR cardinality(p_task_ids) < 1
     OR cardinality(p_task_ids) > 100
     OR array_position(p_task_ids,NULL) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='select between 1 and 100 valid task IDs';
  END IF;

  SELECT count(DISTINCT task_id)::integer
  INTO v_requested
  FROM pg_catalog.unnest(p_task_ids) AS selected(task_id);

  IF v_requested <> cardinality(p_task_ids) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='duplicate task IDs are not allowed';
  END IF;

  IF p_assigned_to IS NOT NULL THEN
    SELECT coalesce(array_agg(r.role),'{}'::text[])
    INTO v_assignee_roles
    FROM public.profiles p
    LEFT JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.id=p_assigned_to
      AND p.organization_id=v_org
      AND p.is_active
      AND p.auth_user_id IS NOT NULL;

    IF cardinality(coalesce(v_assignee_roles,'{}'::text[]))=0 THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='assignee must be an active user in this organization';
    END IF;
  END IF;

  -- Deterministic lock ordering reduces deadlocks. Any later validation error rolls
  -- the complete function transaction back; no partial batch is committed.
  FOR v_task IN
    SELECT t.*
    FROM public.ai_tasks t
    WHERE t.id = ANY(p_task_ids)
      AND t.organization_id = v_org
    ORDER BY t.id
    FOR UPDATE
  LOOP
    v_processed := v_processed + 1;

    IF v_task.status IN ('completed','cancelled') THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='all selected tasks must be open';
    END IF;

    IF p_assigned_to IS NOT NULL THEN
      IF v_task.task_role='accountant'
         AND NOT (v_assignee_roles && ARRAY['admin','manager','accountant']::text[]) THEN
        RAISE EXCEPTION USING ERRCODE='22023',
          MESSAGE='selected accountant tasks require an accountant or manager assignee';
      ELSIF v_task.task_role='management'
         AND NOT (v_assignee_roles && ARRAY['admin','manager']::text[]) THEN
        RAISE EXCEPTION USING ERRCODE='22023',
          MESSAGE='selected management tasks require a manager assignee';
      ELSIF v_task.task_role NOT IN ('accountant','management')
         AND NOT (v_assignee_roles && ARRAY['admin','manager','staff']::text[]) THEN
        RAISE EXCEPTION USING ERRCODE='22023',
          MESSAGE='selected operational tasks require an active staff assignee';
      END IF;
    END IF;

    IF v_task.assigned_to IS DISTINCT FROM p_assigned_to THEN
      UPDATE public.ai_tasks
      SET assigned_to=p_assigned_to,
          updated_at=now()
      WHERE id=v_task.id
        AND organization_id=v_org;

      INSERT INTO public.audit_logs(
        organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
      )
      VALUES(
        v_org,v_actor,'operational_task.assignee_changed','ai_task',v_task.id,
        jsonb_build_object(
          'assigned_to',v_task.assigned_to,
          'task_role',v_task.task_role,
          'status',v_task.status,
          'batch',true
        ),
        jsonb_build_object(
          'assigned_to',p_assigned_to,
          'task_role',v_task.task_role,
          'status',v_task.status,
          'batch',true
        )
      );
      v_changed := v_changed + 1;
    END IF;
  END LOOP;

  IF v_processed <> v_requested THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='one or more selected tasks are unavailable for this organization';
  END IF;

  RETURN jsonb_build_object(
    'processed_count',v_processed,
    'changed_count',v_changed,
    'assigned_to',p_assigned_to
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.assign_operational_tasks(uuid[],uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.assign_operational_tasks(uuid[],uuid) TO authenticated;
COMMENT ON FUNCTION public.assign_operational_tasks(uuid[],uuid) IS
  'Atomic manager-only same-tenant reassignment/unassignment of up to 100 open tasks. Locks deterministically, validates every role, and records one audit event per changed task.';

-- SOURCE: 20261105114000_operational_task_reopen_cancel.sql
CREATE OR REPLACE FUNCTION public.update_operational_task_status(
  p_task_id uuid,
  p_status text,
  p_resolution_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_task public.ai_tasks%ROWTYPE;
  v_old_status text;
  v_is_manager boolean:=public.operational_tasks_can_manage();
  v_roles text[];
  v_note text:=nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_resolution_note,'')),1000),'');
  v_payload jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='authenticated operational profile required';
  END IF;
  IF p_status IS NULL OR p_status NOT IN ('pending','in_progress','completed','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported task status';
  END IF;
  SELECT coalesce(array_agg(r.role),'{}'::text[]) INTO v_roles
  FROM public.profiles p LEFT JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active AND p.organization_id=v_org;
  IF cardinality(coalesce(v_roles,'{}'::text[]))=0 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active profile and organization required';
  END IF;

  SELECT t.* INTO v_task
  FROM public.ai_tasks t
  WHERE t.id=p_task_id AND t.organization_id=v_org
  FOR UPDATE;

  IF NOT FOUND OR NOT public.can_view_operational_task_role(v_task.task_role) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task is unavailable for this role or organization';
  END IF;
  IF v_task.assigned_to IS NOT NULL AND v_task.assigned_to<>v_actor AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task is assigned to another user';
  END IF;
  IF v_task.status IN ('completed','cancelled') AND p_status NOT IN (v_task.status,'pending') AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may reopen a closed task';
  END IF;
  IF v_task.status='completed' AND p_status<>'completed' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may reopen a completed task';
  END IF;
  IF v_task.status='cancelled' AND p_status<>'cancelled' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may reopen a cancelled task';
  END IF;
  IF p_status='cancelled' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may cancel a task';
  END IF;

  v_old_status:=v_task.status;
  v_payload:=coalesce(v_task.task_payload,'{}'::jsonb);
  IF v_old_status='cancelled' AND p_status='pending' AND v_payload ? 'manager_cancellation' THEN
    v_payload:=v_payload - 'manager_cancellation';
  END IF;

  UPDATE public.ai_tasks SET
    status=p_status,
    assigned_to=CASE WHEN p_status='in_progress' THEN coalesce(assigned_to,v_actor) ELSE assigned_to END,
    completed_at=CASE WHEN p_status='completed' THEN coalesce(completed_at,now()) ELSE NULL END,
    completed_by=CASE WHEN p_status='completed' THEN v_actor ELSE NULL END,
    resolution_note=CASE WHEN p_status='completed' THEN coalesce(v_note,resolution_note) ELSE NULL END,
    task_payload=v_payload,
    updated_at=now()
  WHERE id=v_task.id
    AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'operational_task.status_changed','ai_task',v_task.id,
    jsonb_build_object('status',v_old_status,'manager_cancellation',v_task.task_payload->'manager_cancellation'),
    jsonb_build_object('status',p_status,'assigned_to',CASE WHEN p_status='in_progress' THEN coalesce(v_task.assigned_to,v_actor) ELSE v_task.assigned_to END,'resolution_note',v_note,
      'manager_cancellation_cleared',v_old_status='cancelled' AND p_status='pending'));

  RETURN jsonb_build_object(
    'id',v_task.id,
    'status',p_status,
    'assigned_to',CASE WHEN p_status='in_progress' THEN coalesce(v_task.assigned_to,v_actor) ELSE v_task.assigned_to END,
    'cancellation_marker_cleared',v_old_status='cancelled' AND p_status='pending' AND (v_task.task_payload ? 'manager_cancellation')
  );
END;
$function$;

-- SOURCE: 20261105115000_operational_task_bulk_details_update.sql
CREATE OR REPLACE FUNCTION public.update_operational_tasks_details(
  p_task_ids uuid[],
  p_priority text,
  p_due_at timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_task public.ai_tasks%ROWTYPE;
  v_requested integer;
  v_processed integer := 0;
  v_changed integer := 0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required for bulk task editing';
  END IF;

  IF p_task_ids IS NULL
     OR cardinality(p_task_ids) < 1
     OR cardinality(p_task_ids) > 100
     OR array_position(p_task_ids,NULL) IS NOT NULL
     OR p_priority IS NULL
     OR p_priority NOT IN ('low','medium','high','critical') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='select 1 to 100 tasks and a supported priority';
  END IF;

  SELECT count(DISTINCT task_id)::integer
  INTO v_requested
  FROM pg_catalog.unnest(p_task_ids) AS selected(task_id);

  IF v_requested <> cardinality(p_task_ids) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='duplicate task IDs are not allowed';
  END IF;

  FOR v_task IN
    SELECT t.*
    FROM public.ai_tasks t
    WHERE t.id = ANY(p_task_ids)
      AND t.organization_id = v_org
    ORDER BY t.id
    FOR UPDATE
  LOOP
    v_processed := v_processed + 1;

    IF v_task.status IN ('completed','cancelled') THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='all selected tasks must be open';
    END IF;

    IF v_task.priority IS DISTINCT FROM p_priority
       OR v_task.due_at IS DISTINCT FROM p_due_at THEN
      UPDATE public.ai_tasks
      SET priority=p_priority,
          due_at=p_due_at,
          task_payload=coalesce(task_payload,'{}'::jsonb) || jsonb_build_object(
            'manager_overrides',jsonb_build_object(
              'priority',p_priority,
              'due_at',p_due_at,
              'updated_at',now(),
              'updated_by',v_actor,
              'batch',true
            )
          ),
          updated_at=now()
      WHERE id=v_task.id
        AND organization_id=v_org;

      INSERT INTO public.audit_logs(
        organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
      )
      VALUES(
        v_org,v_actor,'operational_task.details_changed','ai_task',v_task.id,
        jsonb_build_object(
          'priority',v_task.priority,
          'due_at',v_task.due_at,
          'batch',true
        ),
        jsonb_build_object(
          'priority',p_priority,
          'due_at',p_due_at,
          'batch',true
        )
      );
      v_changed := v_changed + 1;
    END IF;
  END LOOP;

  IF v_processed <> v_requested THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='one or more selected tasks are unavailable for this organization';
  END IF;

  RETURN jsonb_build_object(
    'processed_count',v_processed,
    'changed_count',v_changed,
    'priority',p_priority,
    'due_at',p_due_at
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.update_operational_tasks_details(uuid[],text,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_operational_tasks_details(uuid[],text,timestamptz) TO authenticated;
COMMENT ON FUNCTION public.update_operational_tasks_details(uuid[],text,timestamptz) IS
  'Atomic manager-only priority and due-date update for up to 100 same-tenant open tasks; deterministic row locks, manager override persistence and one audit event per changed task.';

-- SOURCE: 20261105120000_operational_task_assignment_notifications.sql
CREATE TABLE IF NOT EXISTS public.notifications (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  profile_id uuid REFERENCES public.profiles(id) ON DELETE CASCADE,
  title text NOT NULL,
  body text,
  type text NOT NULL DEFAULT 'info',
  is_read boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."notifications" TO service_role;
ALTER TABLE public.notifications
  ADD COLUMN IF NOT EXISTS id uuid DEFAULT gen_random_uuid(),
  ADD COLUMN IF NOT EXISTS organization_id uuid,
  ADD COLUMN IF NOT EXISTS profile_id uuid,
  ADD COLUMN IF NOT EXISTS title text,
  ADD COLUMN IF NOT EXISTS body text,
  ADD COLUMN IF NOT EXISTS type text DEFAULT 'info',
  ADD COLUMN IF NOT EXISTS is_read boolean DEFAULT false,
  ADD COLUMN IF NOT EXISTS created_at timestamptz DEFAULT now();
UPDATE public.notifications
SET id=gen_random_uuid()
WHERE id IS NULL;
ALTER TABLE public.notifications
  ALTER COLUMN id SET DEFAULT gen_random_uuid(),
  ALTER COLUMN id SET NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS notifications_id_uidx
  ON public.notifications(id);
CREATE INDEX IF NOT EXISTS notifications_profile_unread_created_idx
  ON public.notifications(organization_id,profile_id,is_read,created_at DESC);
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS notifications_read_current_profile ON public.notifications;
CREATE POLICY notifications_read_current_profile
  ON public.notifications
  FOR SELECT
  TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND (profile_id IS NULL OR profile_id=public.current_profile_id())
  );
DROP POLICY IF EXISTS notifications_update_current_profile ON public.notifications;
CREATE POLICY notifications_update_current_profile
  ON public.notifications
  FOR UPDATE
  TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND (profile_id IS NULL OR profile_id=public.current_profile_id())
  )
  WITH CHECK (
    organization_id=public.current_organization_id()
    AND (profile_id IS NULL OR profile_id=public.current_profile_id())
  );
REVOKE SELECT,INSERT,UPDATE,DELETE ON public.notifications FROM PUBLIC,anon,authenticated;
GRANT SELECT (id,organization_id,profile_id,title,body,type,is_read,created_at)
  ON public.notifications TO authenticated;
GRANT UPDATE (is_read) ON public.notifications TO authenticated;
DROP POLICY IF EXISTS notifications_tenant_scope_guard ON public.notifications;
CREATE POLICY notifications_tenant_scope_guard
  ON public.notifications
  AS RESTRICTIVE
  FOR ALL
  TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND (profile_id IS NULL OR profile_id=public.current_profile_id())
  )
  WITH CHECK (
    organization_id=public.current_organization_id()
    AND (profile_id IS NULL OR profile_id=public.current_profile_id())
  );
CREATE OR REPLACE FUNCTION public.notify_operational_task_assignee()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_role_label text;
  v_title text;
BEGIN
  IF NEW.assigned_to IS NULL THEN
    RETURN NEW;
  END IF;

  IF TG_OP='UPDATE' AND NEW.assigned_to IS NOT DISTINCT FROM OLD.assigned_to THEN
    RETURN NEW;
  END IF;

  v_role_label:=CASE NEW.task_role
    WHEN 'sales' THEN 'المبيعات'
    WHEN 'accountant' THEN 'المحاسبة والتحصيل'
    WHEN 'warehouse' THEN 'المخزن'
    WHEN 'purchasing' THEN 'المشتريات'
    WHEN 'management' THEN 'الإدارة'
    ELSE 'العمليات'
  END;

  v_title:='مهمة تشغيلية جديدة: '||pg_catalog.left(NEW.title,140);

  INSERT INTO public.notifications(
    organization_id,profile_id,title,body,type,is_read
  )
  VALUES(
    NEW.organization_id,
    NEW.assigned_to,
    v_title,
    'أُسندت إليك مهمة ضمن دور '||v_role_label||'. افتح مركز المهام للاطلاع على التفاصيل وتسجيل نتيجة التنفيذ.',
    'info',
    false
  );

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.notify_operational_task_assignee() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS operational_task_assignee_notification ON public.ai_tasks;
CREATE TRIGGER operational_task_assignee_notification
AFTER INSERT OR UPDATE OF assigned_to
ON public.ai_tasks
FOR EACH ROW
EXECUTE FUNCTION public.notify_operational_task_assignee();
COMMENT ON FUNCTION public.notify_operational_task_assignee() IS
  'Creates one tenant-scoped in-app notification only when an operational task is newly assigned or its assignee changes; identical assignment replay creates no notification.';

-- SOURCE: 20261105130000_customer_interaction_history.sql
CREATE TABLE IF NOT EXISTS public.customer_interactions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  recorded_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL CHECK (pg_catalog.length(idempotency_key) BETWEEN 16 AND 128),
  interaction_type text NOT NULL CHECK (
    interaction_type IN ('call','visit','whatsapp','email','meeting','note','other')
  ),
  subject text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(subject)) BETWEEN 1 AND 200),
  details text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(details)) BETWEEN 1 AND 4000),
  interaction_at timestamptz NOT NULL DEFAULT now(),
  next_follow_up_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."customer_interactions" TO service_role;
CREATE INDEX IF NOT EXISTS customer_interactions_customer_history_idx
  ON public.customer_interactions(organization_id,customer_id,interaction_at DESC,created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS customer_interactions_org_idempotency_uidx
  ON public.customer_interactions(organization_id,idempotency_key);
ALTER TABLE public.customer_interactions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.customer_interactions FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.record_customer_interaction(
  p_customer_id uuid,
  p_idempotency_key text,
  p_interaction_type text,
  p_subject text,
  p_details text,
  p_interaction_at timestamptz DEFAULT NULL,
  p_next_follow_up_at timestamptz DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_customer_id uuid;
  v_customer_name text;
  v_existing public.customer_interactions%ROWTYPE;
  v_id uuid;
  v_type text:=coalesce(p_interaction_type,'');
  v_subject text:=pg_catalog.btrim(coalesce(p_subject,''));
  v_details text:=pg_catalog.btrim(coalesce(p_details,''));
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_interaction_at timestamptz;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       WHERE p.id=v_actor
         AND p.auth_user_id=auth.uid()
         AND p.organization_id=v_org
         AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active staff permission is required to record a customer interaction';
  END IF;

  IF p_customer_id IS NULL
     OR p_idempotency_key IS NULL
     OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$'
     OR v_type NOT IN ('call','visit','whatsapp','email','meeting','note','other')
     OR v_subject=''
     OR pg_catalog.length(v_subject)>200
     OR v_details=''
     OR pg_catalog.length(v_details)>4000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer interaction type, key, subject or details are invalid';
  END IF;

  SELECT c.id,c.business_name
  INTO v_customer_id,v_customer_name
  FROM public.customers c
  WHERE c.id=p_customer_id
    AND c.organization_id=v_org
  FOR KEY SHARE;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer is unavailable for the active organization';
  END IF;

  -- A committed replay returns its saved row before checking whether the original
  -- follow-up date is now in the past. Changed input under the same key is rejected.
  SELECT i.*
  INTO v_existing
  FROM public.customer_interactions i
  WHERE i.organization_id=v_org
    AND i.idempotency_key=p_idempotency_key;

  IF FOUND THEN
    IF v_existing.customer_id IS DISTINCT FROM v_customer_id
       OR v_existing.recorded_by IS DISTINCT FROM v_actor
       OR v_existing.interaction_type IS DISTINCT FROM v_type
       OR v_existing.subject IS DISTINCT FROM v_subject
       OR v_existing.details IS DISTINCT FROM v_details
       OR v_existing.next_follow_up_at IS DISTINCT FROM p_next_follow_up_at
       OR (p_interaction_at IS NOT NULL AND v_existing.interaction_at IS DISTINCT FROM p_interaction_at) THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='customer interaction idempotency key was already used with different input';
    END IF;
    RETURN v_existing.id;
  END IF;

  v_interaction_at:=coalesce(p_interaction_at,v_now);

  IF v_interaction_at>v_now+interval '5 minutes' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='an interaction cannot be recorded with a future occurrence time';
  END IF;

  IF p_next_follow_up_at IS NOT NULL AND p_next_follow_up_at<=v_now THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='next follow-up must be scheduled in the future';
  END IF;

  INSERT INTO public.customer_interactions(
    organization_id,customer_id,recorded_by,idempotency_key,interaction_type,
    subject,details,interaction_at,next_follow_up_at
  )
  VALUES(
    v_org,v_customer_id,v_actor,p_idempotency_key,v_type,v_subject,v_details,
    v_interaction_at,p_next_follow_up_at
  )
  ON CONFLICT (organization_id,idempotency_key) DO NOTHING
  RETURNING id INTO v_id;

  IF v_id IS NULL THEN
    -- Another request with the same key committed while this transaction was running.
    SELECT i.*
    INTO v_existing
    FROM public.customer_interactions i
    WHERE i.organization_id=v_org
      AND i.idempotency_key=p_idempotency_key;

    IF NOT FOUND
       OR v_existing.customer_id IS DISTINCT FROM v_customer_id
       OR v_existing.recorded_by IS DISTINCT FROM v_actor
       OR v_existing.interaction_type IS DISTINCT FROM v_type
       OR v_existing.subject IS DISTINCT FROM v_subject
       OR v_existing.details IS DISTINCT FROM v_details
       OR v_existing.next_follow_up_at IS DISTINCT FROM p_next_follow_up_at
       OR (p_interaction_at IS NOT NULL AND v_existing.interaction_at IS DISTINCT FROM p_interaction_at) THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='customer interaction idempotency key was already used with different input';
    END IF;

    RETURN v_existing.id;
  END IF;

  -- A scheduled next contact becomes one idempotent sales task in the role queue.
  IF p_next_follow_up_at IS NOT NULL THEN
    PERFORM public.upsert_operational_task(
      v_org,
      'متابعة العميل: '||coalesce(nullif(pg_catalog.btrim(v_customer_name),''),'عميل'),
      'موعد متابعة ناتج من سجل التواصل: '||v_subject||E'\n'||pg_catalog.left(v_details,1200),
      'sales',
      'medium',
      'customer_follow_up',
      'customer-follow-up:'||v_id::text,
      'customer_interactions',
      v_id,
      p_next_follow_up_at,
      jsonb_build_object(
        'customer_id',v_customer_id,
        'interaction_id',v_id,
        'interaction_type',v_type,
        'subject',v_subject,
        'next_follow_up_at',p_next_follow_up_at
      ),
      false
    );
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,new_value
  )
  VALUES(
    v_org,v_actor,'customer.interaction_recorded','customer_interaction',v_id,
    jsonb_build_object(
      'customer_id',v_customer_id,
      'interaction_type',v_type,
      'subject',v_subject,
      'interaction_at',v_interaction_at,
      'next_follow_up_at',p_next_follow_up_at
    )
  );

  RETURN v_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.record_customer_interaction(uuid,text,text,text,text,timestamptz,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_customer_interaction(uuid,text,text,text,text,timestamptz,timestamptz) TO authenticated;
COMMENT ON FUNCTION public.record_customer_interaction(uuid,text,text,text,text,timestamptz,timestamptz) IS
  'Idempotent append-only staff customer interaction record scoped to the active organization; records actor and audit evidence without changing commercial or financial state.';
CREATE OR REPLACE FUNCTION public.get_customer_interaction_history(
  p_customer_id uuid,
  p_limit integer DEFAULT 50
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_limit integer:=greatest(1,least(coalesce(p_limit,50),100));
  v_customer_id uuid;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       WHERE p.id=v_actor
         AND p.auth_user_id=auth.uid()
         AND p.organization_id=v_org
         AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active staff permission is required to read customer interaction history';
  END IF;

  SELECT c.id
  INTO v_customer_id
  FROM public.customers c
  WHERE c.id=p_customer_id
    AND c.organization_id=v_org;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer is unavailable for the active organization';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id',history.id,
        'interaction_type',history.interaction_type,
        'subject',history.subject,
        'details',history.details,
        'interaction_at',history.interaction_at,
        'next_follow_up_at',history.next_follow_up_at,
        'created_at',history.created_at,
        'recorded_by_name',coalesce(nullif(pg_catalog.btrim(profile.full_name),''),'موظف')
      )
      ORDER BY history.interaction_at DESC,history.created_at DESC,history.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM (
    SELECT i.id,i.recorded_by,i.interaction_type,i.subject,i.details,
           i.interaction_at,i.next_follow_up_at,i.created_at
    FROM public.customer_interactions i
    WHERE i.organization_id=v_org
      AND i.customer_id=v_customer_id
    ORDER BY i.interaction_at DESC,i.created_at DESC,i.id DESC
    LIMIT v_limit
  ) history
  LEFT JOIN public.profiles profile ON profile.id=history.recorded_by;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_interaction_history(uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_interaction_history(uuid,integer) TO authenticated;
COMMENT ON FUNCTION public.get_customer_interaction_history(uuid,integer) IS
  'Returns the latest bounded customer interaction history and recorder display names for the active staff organization only.';

-- SOURCE: 20261105130100_operational_task_role_queue_notifications.sql
ALTER TABLE public.notifications
  ADD COLUMN IF NOT EXISTS dedupe_key text;
CREATE UNIQUE INDEX IF NOT EXISTS notifications_org_dedupe_key_uidx
  ON public.notifications(organization_id, dedupe_key)
  WHERE dedupe_key IS NOT NULL;
CREATE OR REPLACE FUNCTION public.notify_operational_task_assignee()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_role_label text;
  v_title text;
  v_body text;
  v_event text;
  v_dedupe_prefix text;
BEGIN
  IF NEW.status IN ('completed','cancelled') THEN
    RETURN NEW;
  END IF;

  IF TG_OP='INSERT' THEN
    IF NEW.assigned_to IS NULL THEN
      -- System/source tasks are reconciled in batches. Do not broadcast them to every
      -- staff member; a later explicit assignment or queue return remains notifiable.
      IF NEW.source_event_key IS NOT NULL THEN
        RETURN NEW;
      END IF;
      v_event:='queue_created';
    ELSE
      v_event:='assigned';
    END IF;
  ELSE
    IF NEW.assigned_to IS NOT DISTINCT FROM OLD.assigned_to THEN
      RETURN NEW;
    END IF;

    IF NEW.assigned_to IS NULL THEN
      v_event:='queue_returned';
    ELSIF OLD.assigned_to IS NULL AND NEW.status='in_progress' THEN
      v_event:='claimed';
    ELSIF OLD.assigned_to IS NULL THEN
      v_event:='assigned';
    ELSE
      v_event:='reassigned';
    END IF;
  END IF;

  v_role_label:=CASE NEW.task_role
    WHEN 'sales' THEN 'المبيعات'
    WHEN 'accountant' THEN 'المحاسبة والتحصيل'
    WHEN 'warehouse' THEN 'المخزن'
    WHEN 'purchasing' THEN 'المشتريات'
    WHEN 'management' THEN 'الإدارة'
    ELSE 'العمليات'
  END;

  v_title:=CASE v_event
    WHEN 'queue_created' THEN 'مهمة جديدة في طابور '||v_role_label||': '
    WHEN 'queue_returned' THEN 'أُعيدت مهمة إلى طابور '||v_role_label||': '
    WHEN 'claimed' THEN 'استلم موظف مهمة من طابور '||v_role_label||': '
    WHEN 'assigned' THEN 'مهمة تشغيلية أُسندت إليك: '
    ELSE 'أُعيد إسناد مهمة تشغيلية إليك: '
  END||pg_catalog.left(NEW.title,120);

  v_body:=CASE v_event
    WHEN 'queue_created' THEN 'أُنشئت مهمة جديدة ضمن طابور دورك. افتح مركز المهام لاستلامها أو مراجعة تفاصيلها.'
    WHEN 'queue_returned' THEN 'أعاد المدير المهمة إلى طابور الدور بعد إزالة الإسناد الفردي. افتح مركز المهام لاستلامها.'
    WHEN 'claimed' THEN 'استلم أحد أعضاء الدور هذه المهمة وبدأ تنفيذها. افتح مركز المهام لمتابعة حالتها.'
    WHEN 'assigned' THEN 'أُسندت إليك مهمة ضمن دور '||v_role_label||'. افتح مركز المهام للاطلاع على التفاصيل وتسجيل نتيجة التنفيذ.'
    ELSE 'أُعيد إسناد المهمة إليك ضمن دور '||v_role_label||'. افتح مركز المهام للاطلاع على التفاصيل.'
  END;

  v_dedupe_prefix:='operational-task:'||NEW.id::text||':'||v_event||':';

  IF NEW.assigned_to IS NOT NULL THEN
    INSERT INTO public.notifications(
      organization_id,profile_id,title,body,type,is_read,dedupe_key
    )
    VALUES(
      NEW.organization_id,NEW.assigned_to,v_title,v_body,'info',false,
      v_dedupe_prefix||NEW.assigned_to::text
    )
    ON CONFLICT (organization_id,dedupe_key)
      WHERE dedupe_key IS NOT NULL
    DO NOTHING;
  ELSE
    -- Role-to-profile routing mirrors the server's operational-task visibility:
    -- accountant lane -> accountant + manager/admin; management -> manager/admin;
    -- other operational lanes -> active staff + manager/admin.
    INSERT INTO public.notifications(
      organization_id,profile_id,title,body,type,is_read,dedupe_key
    )
    SELECT
      NEW.organization_id,p.id,v_title,v_body,'info',false,
      v_dedupe_prefix||p.id::text
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.organization_id=NEW.organization_id
      AND p.is_active
      AND p.auth_user_id IS NOT NULL
      AND CASE NEW.task_role
        WHEN 'accountant' THEN r.role IN ('accountant','manager','admin')
        WHEN 'management' THEN r.role IN ('manager','admin')
        ELSE r.role IN ('staff','manager','admin')
      END
    GROUP BY p.id
    ON CONFLICT (organization_id,dedupe_key)
      WHERE dedupe_key IS NOT NULL
    DO NOTHING;
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.notify_operational_task_assignee() FROM PUBLIC,anon,authenticated;
COMMENT ON FUNCTION public.notify_operational_task_assignee() IS
  'Tenant-scoped, recipient-specific operational task notifications for assigned, reassigned, first self-claimed, manually queued and explicitly returned tasks. Deduplicated per task/event/profile; source-event queue creation is suppressed to prevent reconciliation spam.';

-- SOURCE: 20261105140000_customer_interaction_followup_tasks.sql
CREATE OR REPLACE FUNCTION public.create_customer_interaction_follow_up_task()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_customer_label text;
  v_task_id uuid;
BEGIN
  IF NEW.next_follow_up_at IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT coalesce(
    nullif(pg_catalog.btrim(c.business_name),''),
    nullif(pg_catalog.btrim(c.customer_code),''),
    'العميل'
  )
  INTO v_customer_label
  FROM public.customers c
  WHERE c.id=NEW.customer_id
    AND c.organization_id=NEW.organization_id;

  IF v_customer_label IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='23503',
      MESSAGE='customer interaction follow-up has no tenant-owned customer';
  END IF;

  v_task_id:=public.upsert_operational_task(
    NEW.organization_id,
    'متابعة العميل: '||pg_catalog.left(v_customer_label,120),
    'موعد متابعة مسجل في Customer 360. الموضوع: '||
      pg_catalog.left(NEW.subject,160)||
      '. راجع سجل التواصل قبل تنفيذ المتابعة.',
    'operations',
    'medium',
    'customer_follow_up',
    'customer-follow-up:'||NEW.id::text,
    'customer_interactions',
    NEW.id,
    NEW.next_follow_up_at,
    pg_catalog.jsonb_build_object(
      'customer_id',NEW.customer_id,
      'interaction_id',NEW.id,
      'interaction_type',NEW.interaction_type,
      'subject',NEW.subject,
      'next_follow_up_at',NEW.next_follow_up_at,
      'recorded_by',NEW.recorded_by,
      'follow_up_source','customer_360'
    ),
    false
  );

  -- The employee who recorded the interaction owns the next follow-up by default.
  -- Managers can later reassign it through the existing audited task command.
  UPDATE public.ai_tasks
  SET assigned_to=NEW.recorded_by,
      updated_at=now()
  WHERE id=v_task_id
    AND organization_id=NEW.organization_id
    AND status IN ('pending','in_progress')
    AND assigned_to IS DISTINCT FROM NEW.recorded_by;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_interaction_follow_up_task() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_interaction_follow_up_task ON public.customer_interactions;
CREATE TRIGGER customer_interaction_follow_up_task
AFTER INSERT ON public.customer_interactions
FOR EACH ROW
EXECUTE FUNCTION public.create_customer_interaction_follow_up_task();
COMMENT ON FUNCTION public.create_customer_interaction_follow_up_task() IS
  'Creates one operations task for each customer interaction with a scheduled next follow-up, assigns it to the recording employee, sets the due time and reuses the task notification trigger. No follow-up date means no task.';

-- SOURCE: 20261105150000_operational_source_event_notifications.sql
CREATE OR REPLACE FUNCTION public.notify_operational_task_assignee()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_role_label text;
  v_title text;
  v_body text;
  v_event text;
  v_dedupe_prefix text;
BEGIN
  IF NEW.status IN ('completed','cancelled') THEN
    RETURN NEW;
  END IF;

  IF TG_OP='INSERT' THEN
    IF NEW.assigned_to IS NULL THEN
      v_event:=CASE
        WHEN NEW.source_event_key IS NULL THEN 'queue_created'
        ELSE 'source_created'
      END;
    ELSE
      v_event:='assigned';
    END IF;
  ELSE
    IF NEW.assigned_to IS NOT DISTINCT FROM OLD.assigned_to THEN
      RETURN NEW;
    END IF;
    IF NEW.assigned_to IS NULL THEN
      v_event:='queue_returned';
    ELSIF OLD.assigned_to IS NULL AND NEW.status='in_progress' THEN
      v_event:='claimed';
    ELSIF OLD.assigned_to IS NULL THEN
      v_event:='assigned';
    ELSE
      v_event:='reassigned';
    END IF;
  END IF;

  v_role_label:=CASE NEW.task_role
    WHEN 'sales' THEN 'المبيعات'
    WHEN 'accountant' THEN 'المحاسبة والتحصيل'
    WHEN 'warehouse' THEN 'المخزن'
    WHEN 'purchasing' THEN 'المشتريات'
    WHEN 'management' THEN 'الإدارة'
    ELSE 'العمليات'
  END;

  v_title:=CASE v_event
    WHEN 'queue_created' THEN 'مهمة جديدة في طابور '||v_role_label||': '
    WHEN 'source_created' THEN 'حدث تشغيلي يتطلب إجراءً — '||v_role_label||': '
    WHEN 'queue_returned' THEN 'أُعيدت مهمة إلى طابور '||v_role_label||': '
    WHEN 'claimed' THEN 'استلم موظف مهمة من طابور '||v_role_label||': '
    WHEN 'assigned' THEN 'مهمة تشغيلية أُسندت إليك: '
    ELSE 'أُعيد إسناد مهمة تشغيلية إليك: '
  END||pg_catalog.left(NEW.title,120);

  v_body:=CASE v_event
    WHEN 'queue_created' THEN 'أُنشئت مهمة جديدة ضمن طابور دورك. افتح مركز المهام لاستلامها أو مراجعة تفاصيلها.'
    WHEN 'source_created' THEN 'سُجل حدث فعلي في النظام وأنشئت له مهمة ضمن دورك. افتح مركز المهام لمراجعة المصدر والموعد والإجراء المطلوب.'
    WHEN 'queue_returned' THEN 'أعاد المدير المهمة إلى طابور الدور بعد إزالة الإسناد الفردي. افتح مركز المهام لاستلامها.'
    WHEN 'claimed' THEN 'استلم أحد أعضاء الدور هذه المهمة وبدأ تنفيذها. افتح مركز المهام لمتابعة حالتها.'
    WHEN 'assigned' THEN 'أُسندت إليك مهمة ضمن دور '||v_role_label||'. افتح مركز المهام للاطلاع على التفاصيل وتسجيل نتيجة التنفيذ.'
    ELSE 'أُعيد إسناد المهمة إليك ضمن دور '||v_role_label||'. افتح مركز المهام للاطلاع على التفاصيل.'
  END;

  v_dedupe_prefix:='operational-task:'||NEW.id::text||':'||v_event||':';

  IF NEW.assigned_to IS NOT NULL THEN
    INSERT INTO public.notifications(
      organization_id,profile_id,title,body,type,is_read,dedupe_key
    )
    VALUES(
      NEW.organization_id,NEW.assigned_to,v_title,v_body,'info',false,
      v_dedupe_prefix||NEW.assigned_to::text
    )
    ON CONFLICT (organization_id,dedupe_key)
      WHERE dedupe_key IS NOT NULL
    DO NOTHING;
  ELSE
    INSERT INTO public.notifications(
      organization_id,profile_id,title,body,type,is_read,dedupe_key
    )
    SELECT
      NEW.organization_id,p.id,v_title,v_body,'info',false,
      v_dedupe_prefix||p.id::text
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.organization_id=NEW.organization_id
      AND p.is_active
      AND p.auth_user_id IS NOT NULL
      AND CASE NEW.task_role
        WHEN 'accountant' THEN r.role IN ('accountant','manager','admin')
        WHEN 'management' THEN r.role IN ('manager','admin')
        WHEN 'sales' THEN r.role IN ('sales','staff','manager','admin')
        WHEN 'warehouse' THEN r.role IN ('warehouse','staff','manager','admin')
        WHEN 'purchasing' THEN r.role IN ('purchasing','staff','manager','admin')
        ELSE r.role IN ('operations','staff','manager','admin')
      END
    GROUP BY p.id
    ON CONFLICT (organization_id,dedupe_key)
      WHERE dedupe_key IS NOT NULL
    DO NOTHING;
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.notify_operational_task_assignee() FROM PUBLIC,anon,authenticated;
COMMENT ON FUNCTION public.notify_operational_task_assignee() IS
  'Creates recipient-specific tenant notifications for newly inserted source-event tasks and explicit queue/assignment transitions. One notification per task/event/profile; source reconciliation updates do not re-trigger INSERT notifications, and no-op assignments are ignored.';

-- SOURCE: 20261105160000_operational_notification_destinations.sql
ALTER TABLE public.notifications
  ADD COLUMN IF NOT EXISTS entity_type text,
  ADD COLUMN IF NOT EXISTS entity_id uuid;
CREATE INDEX IF NOT EXISTS notifications_entity_destination_idx
  ON public.notifications(organization_id,entity_type,entity_id,created_at DESC)
  WHERE entity_type IS NOT NULL AND entity_id IS NOT NULL;
GRANT SELECT (entity_type,entity_id) ON public.notifications TO authenticated;
CREATE OR REPLACE FUNCTION public.link_operational_task_notifications()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  UPDATE public.notifications
  SET entity_type='ai_task',
      entity_id=NEW.id
  WHERE organization_id=NEW.organization_id
    AND dedupe_key LIKE 'operational-task:'||NEW.id::text||':%'
    AND (entity_type IS DISTINCT FROM 'ai_task' OR entity_id IS DISTINCT FROM NEW.id);
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.link_operational_task_notifications() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS zz_operational_task_notification_destination ON public.ai_tasks;
CREATE TRIGGER zz_operational_task_notification_destination
AFTER INSERT OR UPDATE OF assigned_to
ON public.ai_tasks
FOR EACH ROW
EXECUTE FUNCTION public.link_operational_task_notifications();
COMMENT ON FUNCTION public.link_operational_task_notifications() IS
  'Attaches a typed ai_task destination to notifications created by the preceding operational-task notification trigger; it performs no client-visible write and uses the same organization/task id.';

-- SOURCE: 20261105170000_customer_interaction_followup_lifecycle.sql
CREATE TABLE IF NOT EXISTS public.customer_interaction_follow_up_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  interaction_id uuid NOT NULL REFERENCES public.customer_interactions(id) ON DELETE RESTRICT,
  task_id uuid NOT NULL REFERENCES public.ai_tasks(id) ON DELETE RESTRICT,
  actor_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key text NOT NULL CHECK (pg_catalog.length(idempotency_key) BETWEEN 16 AND 128),
  action text NOT NULL CHECK (action IN ('rescheduled','cancelled')),
  old_due_at timestamptz,
  new_due_at timestamptz,
  reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT customer_interaction_follow_up_event_action_check CHECK (
    (action='rescheduled' AND new_due_at IS NOT NULL)
    OR
    (action='cancelled' AND new_due_at IS NULL
      AND pg_catalog.length(pg_catalog.btrim(coalesce(reason,''))) BETWEEN 1 AND 500)
  )
);
GRANT ALL ON TABLE public."customer_interaction_follow_up_events" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS customer_interaction_follow_up_events_idempotency_uidx
  ON public.customer_interaction_follow_up_events(organization_id,idempotency_key);
CREATE INDEX IF NOT EXISTS customer_interaction_follow_up_events_history_idx
  ON public.customer_interaction_follow_up_events(organization_id,interaction_id,created_at DESC);
ALTER TABLE public.customer_interaction_follow_up_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.customer_interaction_follow_up_events FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_interaction_follow_up_task()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_customer_label text;
  v_task_id uuid;
BEGIN
  IF NEW.next_follow_up_at IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT coalesce(
    nullif(pg_catalog.btrim(c.business_name),''),
    nullif(pg_catalog.btrim(c.customer_code),''),
    'العميل'
  )
  INTO v_customer_label
  FROM public.customers c
  WHERE c.id=NEW.customer_id
    AND c.organization_id=NEW.organization_id;

  IF v_customer_label IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='23503',
      MESSAGE='customer interaction follow-up has no tenant-owned customer';
  END IF;

  v_task_id:=public.upsert_operational_task(
    NEW.organization_id,
    'متابعة العميل: '||pg_catalog.left(v_customer_label,120),
    'موعد متابعة مسجل في Customer 360. الموضوع: '||
      pg_catalog.left(NEW.subject,160)||
      '. راجع سجل التواصل قبل تنفيذ المتابعة.',
    'sales',
    'medium',
    'customer_follow_up',
    'customer-follow-up:'||NEW.id::text,
    'customer_interactions',
    NEW.id,
    NEW.next_follow_up_at,
    pg_catalog.jsonb_build_object(
      'customer_id',NEW.customer_id,
      'interaction_id',NEW.id,
      'interaction_type',NEW.interaction_type,
      'subject',NEW.subject,
      'next_follow_up_at',NEW.next_follow_up_at,
      'recorded_by',NEW.recorded_by,
      'follow_up_source','customer_360'
    ),
    false
  );

  UPDATE public.ai_tasks
  SET task_role='sales',
      assigned_to=NEW.recorded_by,
      updated_at=now()
  WHERE id=v_task_id
    AND organization_id=NEW.organization_id
    AND status IN ('pending','in_progress')
    AND (task_role IS DISTINCT FROM 'sales'
      OR assigned_to IS DISTINCT FROM NEW.recorded_by);

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_interaction_follow_up_task() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_interaction_follow_up_task ON public.customer_interactions;
CREATE TRIGGER customer_interaction_follow_up_task
AFTER INSERT ON public.customer_interactions
FOR EACH ROW
EXECUTE FUNCTION public.create_customer_interaction_follow_up_task();
COMMENT ON FUNCTION public.create_customer_interaction_follow_up_task() IS
  'Creates one idempotent Customer 360 follow-up task in the sales queue, assigns the recording employee and preserves the immutable interaction as the source record.';
CREATE OR REPLACE FUNCTION public.manage_customer_interaction_follow_up(
  p_interaction_id uuid,
  p_action text,
  p_new_due_at timestamptz DEFAULT NULL,
  p_reason text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_interaction public.customer_interactions%ROWTYPE;
  v_task public.ai_tasks%ROWTYPE;
  v_existing public.customer_interaction_follow_up_events%ROWTYPE;
  v_event_id uuid;
  v_reason text:=nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
  v_action text:=coalesce(p_action,'');
  v_event_action text;
  v_now timestamptz:=pg_catalog.clock_timestamp();
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage()
     OR NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       WHERE p.id=v_actor
         AND p.auth_user_id=auth.uid()
         AND p.organization_id=v_org
         AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active organization manager permission is required to manage customer follow-ups';
  END IF;

  IF p_interaction_id IS NULL
     OR p_idempotency_key IS NULL
     OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$'
     OR v_action NOT IN ('reschedule','cancel')
     OR (v_action='reschedule' AND (p_new_due_at IS NULL OR p_new_due_at<=v_now))
     OR (v_action='cancel' AND (p_new_due_at IS NOT NULL OR v_reason IS NULL OR pg_catalog.length(v_reason)>500))
     OR (v_action='reschedule' AND v_reason IS NOT NULL AND pg_catalog.length(v_reason)>500) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='follow-up action, idempotency key, future due time or cancellation reason is invalid';
  END IF;

  v_event_action:=CASE WHEN v_action='reschedule' THEN 'rescheduled' ELSE 'cancelled' END;

  -- Serialize retries for the same tenant/key before reading or mutating the task.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':'||p_idempotency_key,0)
  );

  SELECT e.*
  INTO v_existing
  FROM public.customer_interaction_follow_up_events e
  WHERE e.organization_id=v_org
    AND e.idempotency_key=p_idempotency_key;

  IF FOUND THEN
    IF v_existing.interaction_id IS DISTINCT FROM p_interaction_id
       OR v_existing.actor_id IS DISTINCT FROM v_actor
       OR v_existing.action IS DISTINCT FROM v_event_action
       OR v_existing.new_due_at IS DISTINCT FROM p_new_due_at
       OR v_existing.reason IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='customer follow-up idempotency key was already used with different input';
    END IF;

    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing.id,
      'interaction_id',v_existing.interaction_id,
      'task_id',v_existing.task_id,
      'action',v_existing.action,
      'old_due_at',v_existing.old_due_at,
      'new_due_at',v_existing.new_due_at,
      'created_at',v_existing.created_at,
      'replayed',true
    );
  END IF;

  SELECT i.*
  INTO v_interaction
  FROM public.customer_interactions i
  WHERE i.id=p_interaction_id
    AND i.organization_id=v_org
  FOR KEY SHARE;

  IF NOT FOUND OR v_interaction.next_follow_up_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='scheduled customer interaction follow-up is unavailable for this organization';
  END IF;

  SELECT t.*
  INTO v_task
  FROM public.ai_tasks t
  WHERE t.organization_id=v_org
    AND t.task_type='customer_follow_up'
    AND t.source_entity_type='customer_interactions'
    AND t.source_entity_id=v_interaction.id
    AND t.source_event_key='customer-follow-up:'||v_interaction.id::text
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='the operational task for this customer follow-up was not found';
  END IF;

  IF v_task.status NOT IN ('pending','in_progress') THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='only an open customer follow-up task can be rescheduled or cancelled';
  END IF;

  IF v_action='reschedule' AND p_new_due_at IS NOT DISTINCT FROM v_task.due_at THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='the new follow-up due time must differ from the current due time';
  END IF;

  IF v_action='reschedule' THEN
    UPDATE public.ai_tasks
    SET due_at=p_new_due_at,
        task_role='sales',
        task_payload=coalesce(task_payload,'{}'::jsonb) ||
          pg_catalog.jsonb_build_object(
            'manager_overrides',
            (CASE
              WHEN pg_catalog.jsonb_typeof(task_payload->'manager_overrides')='object'
                THEN task_payload->'manager_overrides'
              ELSE '{}'::jsonb
            END) ||
            pg_catalog.jsonb_build_object(
              'due_at',p_new_due_at,
              'updated_at',v_now,
              'updated_by',v_actor,
              'follow_up_action','rescheduled'
            ) ||
            CASE WHEN v_reason IS NOT NULL
              THEN pg_catalog.jsonb_build_object('change_reason',v_reason)
              ELSE '{}'::jsonb
            END
          ),
        updated_at=v_now
    WHERE id=v_task.id
      AND organization_id=v_org;
  ELSE
    UPDATE public.ai_tasks
    SET status='cancelled',
        completed_at=NULL,
        completed_by=NULL,
        resolution_note=v_reason,
        task_role='sales',
        task_payload=coalesce(task_payload,'{}'::jsonb) ||
          pg_catalog.jsonb_build_object(
            'manager_cancellation',
            pg_catalog.jsonb_build_object(
              'reason',v_reason,
              'cancelled_at',v_now,
              'cancelled_by',v_actor,
              'source','customer_360_follow_up'
            )
          ),
        updated_at=v_now
    WHERE id=v_task.id
      AND organization_id=v_org;
  END IF;

  INSERT INTO public.customer_interaction_follow_up_events(
    organization_id,interaction_id,task_id,actor_id,idempotency_key,
    action,old_due_at,new_due_at,reason
  )
  VALUES(
    v_org,v_interaction.id,v_task.id,v_actor,p_idempotency_key,
    v_event_action,v_task.due_at,
    CASE WHEN v_action='reschedule' THEN p_new_due_at ELSE NULL END,
    v_reason
  )
  RETURNING id INTO v_event_id;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_org,v_actor,
    CASE WHEN v_action='reschedule'
      THEN 'customer_interaction_follow_up.rescheduled'
      ELSE 'customer_interaction_follow_up.cancelled' END,
    'customer_interaction_follow_up',v_interaction.id,
    pg_catalog.jsonb_build_object(
      'task_id',v_task.id,
      'status',v_task.status,
      'due_at',v_task.due_at,
      'task_role',v_task.task_role
    ),
    pg_catalog.jsonb_build_object(
      'event_id',v_event_id,
      'task_id',v_task.id,
      'action',v_event_action,
      'status',CASE WHEN v_action='cancel' THEN 'cancelled' ELSE v_task.status END,
      'due_at',CASE WHEN v_action='reschedule' THEN p_new_due_at ELSE v_task.due_at END,
      'reason',v_reason,
      'task_role','sales'
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'id',v_event_id,
    'interaction_id',v_interaction.id,
    'task_id',v_task.id,
    'action',v_event_action,
    'old_due_at',v_task.due_at,
    'new_due_at',CASE WHEN v_action='reschedule' THEN p_new_due_at ELSE NULL END,
    'created_at',v_now,
    'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.manage_customer_interaction_follow_up(uuid,text,timestamptz,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.manage_customer_interaction_follow_up(uuid,text,timestamptz,text,text) TO authenticated;
COMMENT ON FUNCTION public.manage_customer_interaction_follow_up(uuid,text,timestamptz,text,text) IS
  'Manager-only tenant-scoped reschedule/cancel command for open Customer 360 follow-up tasks; the interaction remains immutable, task due-date overrides survive source reconciliation, cancellation requires a reason, and command retries are idempotent.';
CREATE OR REPLACE FUNCTION public.get_customer_interaction_history(
  p_customer_id uuid,
  p_limit integer DEFAULT 50
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_limit integer:=greatest(1,least(coalesce(p_limit,50),100));
  v_customer_id uuid;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       WHERE p.id=v_actor
         AND p.auth_user_id=auth.uid()
         AND p.organization_id=v_org
         AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active staff permission is required to read customer interaction history';
  END IF;

  SELECT c.id
  INTO v_customer_id
  FROM public.customers c
  WHERE c.id=p_customer_id
    AND c.organization_id=v_org;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer is unavailable for the active organization';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id',history.id,
        'interaction_type',history.interaction_type,
        'subject',history.subject,
        'details',history.details,
        'interaction_at',history.interaction_at,
        'next_follow_up_at',history.next_follow_up_at,
        'created_at',history.created_at,
        'recorded_by_name',coalesce(nullif(pg_catalog.btrim(profile.full_name),''),'موظف'),
        'follow_up_task_id',follow_up.id,
        'follow_up_due_at',follow_up.due_at,
        'follow_up_status',follow_up.status,
        'follow_up_cancellation_reason',follow_up.task_payload->'manager_cancellation'->>'reason',
        'follow_up_updated_at',follow_up.updated_at
      )
      ORDER BY history.interaction_at DESC,history.created_at DESC,history.id DESC
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM (
    SELECT i.id,i.recorded_by,i.interaction_type,i.subject,i.details,
           i.interaction_at,i.next_follow_up_at,i.created_at
    FROM public.customer_interactions i
    WHERE i.organization_id=v_org
      AND i.customer_id=v_customer_id
    ORDER BY i.interaction_at DESC,i.created_at DESC,i.id DESC
    LIMIT v_limit
  ) history
  LEFT JOIN public.profiles profile ON profile.id=history.recorded_by
  LEFT JOIN LATERAL (
    SELECT t.id,t.due_at,t.status,t.task_payload,t.updated_at
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND t.task_type='customer_follow_up'
      AND t.source_entity_type='customer_interactions'
      AND t.source_entity_id=history.id
      AND t.source_event_key='customer-follow-up:'||history.id::text
    ORDER BY t.created_at DESC,t.id DESC
    LIMIT 1
  ) follow_up ON true;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_interaction_history(uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_interaction_history(uuid,integer) TO authenticated;
COMMENT ON FUNCTION public.get_customer_interaction_history(uuid,integer) IS
  'Returns the latest bounded Customer 360 interactions and their current linked follow-up task state, due time and cancellation reason for the active staff organization only.';

-- SOURCE: 20261105170100_customer_order_lifecycle_notifications.sql
CREATE OR REPLACE FUNCTION public.notify_customer_order_lifecycle()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_event_key text;
  v_order_label text;
  v_status_label text;
  v_title text;
  v_body text;
  v_notification_type text;
BEGIN
  IF TG_OP='UPDATE' AND NEW.status IS NOT DISTINCT FROM OLD.status THEN
    RETURN NEW;
  END IF;

  IF TG_OP='INSERT' THEN
    -- Drafts are not customer-facing orders. Notify when they enter the real order workflow.
    IF NEW.status NOT IN ('new','pending','received','reviewing') THEN
      RETURN NEW;
    END IF;
    v_event_key:='created';
  ELSE
    v_event_key:='status:'||coalesce(OLD.status,'none')||'->'||coalesce(NEW.status,'none');
  END IF;

  v_order_label:=coalesce(
    nullif(pg_catalog.btrim(to_jsonb(NEW)->>'order_code'),''),
    nullif(pg_catalog.btrim(to_jsonb(NEW)->>'order_number'),''),
    NEW.id::text
  );

  v_status_label:=CASE NEW.status
    WHEN 'new' THEN 'جديد'
    WHEN 'pending' THEN 'بانتظار المراجعة'
    WHEN 'received' THEN 'تم الاستلام'
    WHEN 'reviewing' THEN 'قيد المراجعة'
    WHEN 'approved' THEN 'معتمد'
    WHEN 'confirmed' THEN 'معتمد'
    WHEN 'preparing' THEN 'قيد التجهيز'
    WHEN 'processing' THEN 'قيد التجهيز'
    WHEN 'prepared' THEN 'تم التجهيز'
    WHEN 'dispatched' THEN 'تم الشحن'
    WHEN 'shipped' THEN 'تم الشحن'
    WHEN 'delivered' THEN 'تم التسليم'
    WHEN 'invoiced' THEN 'صدرت الفاتورة'
    WHEN 'returned' THEN 'أُعيد للمراجعة'
    WHEN 'cancelled' THEN 'ملغي'
    WHEN 'rejected' THEN 'مرفوض'
    ELSE NEW.status
  END;

  v_title:=CASE WHEN v_event_key='created'
    THEN 'تم استلام طلبك: '||v_order_label
    ELSE 'تحديث طلبك: '||v_order_label
  END;
  v_body:='الحالة الحالية للطلب: '||v_status_label||'. افتح تفاصيل الطلب لمراجعة التحديث.';
  v_notification_type:=CASE
    WHEN NEW.status IN ('delivered','invoiced') THEN 'success'
    WHEN NEW.status IN ('cancelled','rejected','returned') THEN 'warning'
    ELSE 'info'
  END;

  WITH customer_record AS (
    SELECT c.id,c.organization_id,c.profile_id
    FROM public.customers c
    WHERE c.id=NEW.customer_id
      AND c.organization_id=NEW.organization_id
      AND c.status='approved'
  ),
  recipients AS (
    -- All active company members, including buyer, finance and viewer roles.
    SELECT m.profile_id
    FROM public.customer_company_memberships m
    JOIN customer_record c
      ON c.id=m.customer_id AND c.organization_id=m.organization_id
    JOIN public.profiles p
      ON p.id=m.profile_id
     AND p.organization_id=m.organization_id
     AND p.is_active
     AND p.auth_user_id IS NOT NULL
    WHERE m.status='active'

    UNION

    -- Legacy one-profile customer accounts remain supported.
    SELECT p.id
    FROM customer_record c
    JOIN public.profiles p
      ON p.id=c.profile_id
     AND p.organization_id=c.organization_id
     AND p.is_active
     AND p.auth_user_id IS NOT NULL
    WHERE c.profile_id IS NOT NULL
  )
  INSERT INTO public.notifications(
    organization_id,profile_id,title,body,type,is_read,dedupe_key,entity_type,entity_id
  )
  SELECT
    NEW.organization_id,
    recipients.profile_id,
    v_title,
    v_body,
    v_notification_type,
    false,
    'customer-order:'||NEW.id::text||':'||v_event_key||':'||recipients.profile_id::text,
    'order',
    NEW.id
  FROM recipients
  ON CONFLICT (organization_id,dedupe_key)
    WHERE dedupe_key IS NOT NULL
  DO NOTHING;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.notify_customer_order_lifecycle() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_order_lifecycle_notification ON public.orders;
CREATE TRIGGER customer_order_lifecycle_notification
AFTER INSERT OR UPDATE OF status
ON public.orders
FOR EACH ROW
EXECUTE FUNCTION public.notify_customer_order_lifecycle();
COMMENT ON FUNCTION public.notify_customer_order_lifecycle() IS
  'Delivers deduplicated customer order lifecycle notifications to active same-organization customer company members or the legacy linked customer profile. Only order identity and status are exposed; every notification points to its order detail route.';

-- SOURCE: 20261105180000_customer_retention_aggregate.sql
CREATE OR REPLACE FUNCTION public.get_customer_retention_aggregate(
  p_period_days integer DEFAULT 90,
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
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_as_of timestamptz:=coalesce(p_as_of,pg_catalog.clock_timestamp());
  v_as_of_date date;
  v_period_from date;
  v_previous_from date;
  v_period jsonb;
  v_previous_period jsonb;
  v_population_count bigint;
  v_population_evidence_id text;
  v_evidence jsonb:='[]'::jsonb;
  v_customers jsonb:='[]'::jsonb;
  v_warnings jsonb:='[]'::jsonb;
  v_rows_returned integer:=0;
  v_coverage_status text:='VERIFIED';
  v_completeness text:='COMPLETE';
  v_quality text:='ACCEPTABLE';
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active staff permission is required for customer retention analytics';
  END IF;

  IF p_period_days NOT IN (30,60,90,180,365) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer retention period must be 30, 60, 90, 180 or 365 days';
  END IF;

  IF v_as_of IS NULL OR v_as_of>v_now+interval '5 minutes'
     OR v_as_of<v_now-interval '5 minutes' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer retention as-of time must represent the current snapshot';
  END IF;

  v_as_of_date:=(v_as_of AT TIME ZONE 'UTC')::date;
  v_period_from:=v_as_of_date-(p_period_days-1);
  v_previous_from:=v_period_from-p_period_days;
  v_period:=pg_catalog.jsonb_build_object('from',v_period_from::text,'to',v_as_of_date::text);
  v_previous_period:=pg_catalog.jsonb_build_object('from',v_previous_from::text,'to',(v_period_from-1)::text);
  v_population_evidence_id:='customer-retention-population:'||pg_catalog.to_char(v_as_of AT TIME ZONE 'UTC','YYYYMMDDHH24MISSMS');

  SELECT pg_catalog.count(*)::bigint
    INTO v_population_count
    FROM public.customers c
   WHERE c.organization_id=v_org;

  -- Hard bound: never publish a partial sample as a full retention population.
  IF v_population_count>5000 THEN
    v_coverage_status:='UNVERIFIED';
    v_completeness:='PARTIAL';
    v_quality:='WARNINGS';
    v_warnings:=pg_catalog.jsonb_build_array('CUSTOMER_POPULATION_EXCEEDS_5000_COMPLETE_REPORT_BOUND');
  ELSE
    WITH customer_order_facts AS (
      SELECT
        c.id,
        pg_catalog.count(o.id) FILTER (
          WHERE o.created_at >= (v_period_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
        )::bigint AS current_orders,
        pg_catalog.count(o.id) FILTER (
          WHERE o.created_at >= (v_previous_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < (v_period_from::timestamp AT TIME ZONE 'UTC')
        )::bigint AS previous_orders,
        pg_catalog.max(o.created_at) AS last_order_at
      FROM public.customers c
      LEFT JOIN public.orders o
        ON o.organization_id=c.organization_id
       AND o.customer_id=c.id
       AND o.created_at<=v_as_of
       AND pg_catalog.lower(coalesce(o.status,'')) NOT IN ('cancelled','canceled','rejected','void')
      WHERE c.organization_id=v_org
      GROUP BY c.id
    ),
    customer_payloads AS (
      SELECT
        f.id,
        'customer-retention:'||f.id::text AS evidence_id,
        pg_catalog.jsonb_build_object(
          'customerRef',f.id::text,
          'ordersCurrentPeriod',pg_catalog.jsonb_build_object(
            'id','metric:customer-retention:current:'||f.id::text,
            'key','customer.orders.current_period',
            'value',f.current_orders,
            'unit','COUNT',
            'status','VERIFIED',
            'completeness','COMPLETE',
            'quality','ACCEPTABLE',
            'period',v_period,
            'asOf',v_as_of,
            'lineage',pg_catalog.jsonb_build_object(
              'evidenceIds',pg_catalog.jsonb_build_array('customer-retention:'||f.id::text),
              'calculatedAt',v_now,
              'formulaId','nasr1.customer-orders-count.current',
              'formulaVersion','1',
              'transformations',pg_catalog.jsonb_build_array('count same-tenant non-cancelled orders in current inclusive UTC period')
            ),
            'warnings','[]'::jsonb
          ),
          'ordersPreviousPeriod',pg_catalog.jsonb_build_object(
            'id','metric:customer-retention:previous:'||f.id::text,
            'key','customer.orders.previous_period',
            'value',f.previous_orders,
            'unit','COUNT',
            'status','VERIFIED',
            'completeness','COMPLETE',
            'quality','ACCEPTABLE',
            'period',v_previous_period,
            'asOf',v_as_of,
            'lineage',pg_catalog.jsonb_build_object(
              'evidenceIds',pg_catalog.jsonb_build_array('customer-retention:'||f.id::text),
              'calculatedAt',v_now,
              'formulaId','nasr1.customer-orders-count.previous',
              'formulaVersion','1',
              'transformations',pg_catalog.jsonb_build_array('count same-tenant non-cancelled orders in preceding equal-length UTC period')
            ),
            'warnings','[]'::jsonb
          ),
          'lastOrderAt',f.last_order_at
        ) AS customer_payload,
        pg_catalog.jsonb_build_object(
          'id','customer-retention:'||f.id::text,
          'source',pg_catalog.jsonb_build_object(
            'kind','RPC',
            'name','analytics.full_customer_retention',
            'recordId',f.id::text,
            'version','v1'
          ),
          'sourceTimestamp',v_as_of,
          'asOf',v_as_of,
          'period',NULL,
          'status','VERIFIED',
          'completeness','COMPLETE',
          'quality','ACCEPTABLE',
          'warnings','[]'::jsonb
        ) AS evidence_payload
      FROM customer_order_facts f
    )
    SELECT
      coalesce(pg_catalog.jsonb_agg(cp.customer_payload ORDER BY cp.id),'[]'::jsonb),
      coalesce(pg_catalog.jsonb_agg(cp.evidence_payload ORDER BY cp.id),'[]'::jsonb),
      pg_catalog.count(*)::integer
    INTO v_customers,v_evidence,v_rows_returned
    FROM customer_payloads cp;
  END IF;

  v_evidence:=pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object(
      'id',v_population_evidence_id,
      'source',pg_catalog.jsonb_build_object(
        'kind','RPC',
        'name','analytics.full_customer_retention.population',
        'version','v1'
      ),
      'sourceTimestamp',v_as_of,
      'asOf',v_as_of,
      'period',v_period,
      'status',CASE WHEN v_coverage_status='VERIFIED' THEN 'VERIFIED' ELSE 'UNVERIFIED' END,
      'completeness',v_completeness,
      'quality',v_quality,
      'warnings',v_warnings
    )
  )||v_evidence;

  RETURN pg_catalog.jsonb_build_object(
    'id','customer-retention:'||pg_catalog.to_char(v_as_of AT TIME ZONE 'UTC','YYYYMMDDHH24MISSMS'),
    'asOf',v_as_of,
    'period',v_period,
    'previousPeriod',v_previous_period,
    'coverage',pg_catalog.jsonb_build_object(
      'status',v_coverage_status,
      'completeness',v_completeness,
      'quality',v_quality,
      'expectedCustomerCount',v_population_count,
      'returnedCustomerCount',v_rows_returned,
      'expectedSalesRecordCount',0,
      'returnedSalesRecordCount',0,
      'truncated',v_population_count>5000,
      'evidenceIds',pg_catalog.jsonb_build_array(v_population_evidence_id)
    ),
    'customers',v_customers,
    'salesByCurrency','[]'::jsonb,
    'evidenceRecords',v_evidence,
    'sourceTables',pg_catalog.jsonb_build_array('customers','orders'),
    'sideEffects','NONE',
    'warnings',v_warnings
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_retention_aggregate(integer,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_retention_aggregate(integer,timestamptz) TO authenticated;
COMMENT ON FUNCTION public.get_customer_retention_aggregate(integer,timestamptz) IS
  'Read-only same-tenant, full-customer-population evidence for the deterministic customer retention engine. Returns order counts and activity timestamps only; no balances, invoices, unit prices or other-tier price data. Above 5,000 customers the full report is withheld rather than publishing a truncated cohort.';

-- SOURCE: 20261105190000_customer_service_cases.sql
CREATE TABLE IF NOT EXISTS public.customer_service_cases (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  case_code text NOT NULL,
  idempotency_key text NOT NULL CHECK (pg_catalog.length(idempotency_key) BETWEEN 16 AND 128),
  case_type text NOT NULL CHECK (case_type IN ('complaint','inquiry','service_request','delivery_issue','other')),
  subject text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(subject)) BETWEEN 1 AND 200),
  description text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(description)) BETWEEN 1 AND 4000),
  priority text NOT NULL DEFAULT 'medium' CHECK (priority IN ('low','medium','high','urgent')),
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','in_progress','waiting_customer','resolved','closed')),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  resolution_note text,
  resolved_at timestamptz,
  closed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,case_code),
  UNIQUE (organization_id,idempotency_key)
);
GRANT ALL ON TABLE public."customer_service_cases" TO service_role;
CREATE INDEX IF NOT EXISTS customer_service_cases_customer_history_idx
  ON public.customer_service_cases(organization_id,customer_id,created_at DESC);
CREATE INDEX IF NOT EXISTS customer_service_cases_work_queue_idx
  ON public.customer_service_cases(organization_id,status,priority,updated_at DESC);
CREATE TABLE IF NOT EXISTS public.customer_service_case_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  case_id uuid NOT NULL REFERENCES public.customer_service_cases(id) ON DELETE RESTRICT,
  actor_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  event_type text NOT NULL CHECK (event_type IN ('opened','status_changed','priority_changed','note_added','resolved','closed','reopened')),
  old_value jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (pg_catalog.jsonb_typeof(old_value)='object'),
  new_value jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (pg_catalog.jsonb_typeof(new_value)='object'),
  note text,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."customer_service_case_events" TO service_role;
CREATE INDEX IF NOT EXISTS customer_service_case_events_history_idx
  ON public.customer_service_case_events(organization_id,case_id,created_at DESC);
ALTER TABLE public.customer_service_cases ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_service_case_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.customer_service_cases FROM PUBLIC,anon,authenticated;
REVOKE ALL ON public.customer_service_case_events FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_service_case(
  p_customer_id uuid,
  p_idempotency_key text,
  p_case_type text,
  p_subject text,
  p_description text,
  p_priority text DEFAULT 'medium'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_existing public.customer_service_cases%ROWTYPE;
  v_case_id uuid;
  v_case_code text;
  v_task_id uuid;
  v_subject text:=pg_catalog.btrim(coalesce(p_subject,''));
  v_description text:=pg_catalog.btrim(coalesce(p_description,''));
  v_type text:=coalesce(p_case_type,'');
  v_priority text:=coalesce(p_priority,'medium');
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff permission is required to open a customer case';
  END IF;

  IF p_customer_id IS NULL
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$'
     OR v_type NOT IN ('complaint','inquiry','service_request','delivery_issue','other')
     OR v_priority NOT IN ('low','medium','high','urgent')
     OR v_subject='' OR pg_catalog.length(v_subject)>200
     OR v_description='' OR pg_catalog.length(v_description)>4000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer case type, priority, subject, description or request key is invalid';
  END IF;

  PERFORM 1 FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org
   FOR KEY SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer is unavailable for the active organization';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':'||p_idempotency_key,0)
  );

  SELECT cs.* INTO v_existing
    FROM public.customer_service_cases cs
   WHERE cs.organization_id=v_org AND cs.idempotency_key=p_idempotency_key;
  IF FOUND THEN
    IF v_existing.customer_id IS DISTINCT FROM p_customer_id
       OR v_existing.created_by IS DISTINCT FROM v_actor
       OR v_existing.case_type IS DISTINCT FROM v_type
       OR v_existing.subject IS DISTINCT FROM v_subject
       OR v_existing.description IS DISTINCT FROM v_description
       OR v_existing.priority IS DISTINCT FROM v_priority THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='customer case idempotency key was already used with different input';
    END IF;
    SELECT t.id INTO v_task_id FROM public.ai_tasks t
     WHERE t.organization_id=v_org
       AND t.source_event_key='customer-service-case:'||v_existing.id::text
     LIMIT 1;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing.id,'case_code',v_existing.case_code,'task_id',v_task_id,'replayed',true
    );
  END IF;

  v_case_code:='CASE-'||pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(gen_random_uuid()::text,'-',''),1,10));
  INSERT INTO public.customer_service_cases(
    organization_id,customer_id,case_code,idempotency_key,case_type,subject,description,priority,created_by
  )
  VALUES(v_org,p_customer_id,v_case_code,p_idempotency_key,v_type,v_subject,v_description,v_priority,v_actor)
  RETURNING id INTO v_case_id;

  v_task_id:=public.upsert_operational_task(
    v_org,
    'معالجة حالة العميل: '||v_case_code,
    'حالة دعم عميل. الموضوع: '||pg_catalog.left(v_subject,180)||E'\n'||pg_catalog.left(v_description,900),
    'sales',
    CASE v_priority WHEN 'urgent' THEN 'critical' WHEN 'high' THEN 'high' WHEN 'low' THEN 'low' ELSE 'medium' END,
    'customer_service_case',
    'customer-service-case:'||v_case_id::text,
    'customer_service_cases',
    v_case_id,
    NULL,
    pg_catalog.jsonb_build_object(
      'customer_id',p_customer_id,
      'case_id',v_case_id,
      'case_code',v_case_code,
      'case_type',v_type,
      'priority',v_priority,
      'status','open'
    ),
    false
  );

  INSERT INTO public.customer_service_case_events(
    organization_id,case_id,actor_id,event_type,old_value,new_value,note
  )
  VALUES(
    v_org,v_case_id,v_actor,'opened','{}'::jsonb,
    pg_catalog.jsonb_build_object('case_code',v_case_code,'case_type',v_type,'priority',v_priority,'status','open'),
    v_description
  );

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,new_value
  )
  VALUES(
    v_org,v_actor,'customer_service_case.opened','customer_service_case',v_case_id,
    pg_catalog.jsonb_build_object('case_code',v_case_code,'customer_id',p_customer_id,'case_type',v_type,'priority',v_priority,'task_id',v_task_id)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id',v_case_id,'case_code',v_case_code,'task_id',v_task_id,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_service_case(uuid,text,text,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_service_case(uuid,text,text,text,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_service_cases(
  p_customer_id uuid,
  p_limit integer DEFAULT 50
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_limit integer:=greatest(1,least(coalesce(p_limit,50),100));
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff permission is required to read customer cases';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.customers c
     WHERE c.id=p_customer_id AND c.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer is unavailable for the active organization';
  END IF;

  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id',case_row.id,
      'case_code',case_row.case_code,
      'case_type',case_row.case_type,
      'subject',case_row.subject,
      'description',case_row.description,
      'priority',case_row.priority,
      'status',case_row.status,
      'created_at',case_row.created_at,
      'updated_at',case_row.updated_at,
      'created_by_name',coalesce(nullif(pg_catalog.btrim(creator.full_name),''),'موظف'),
      'resolution_note',case_row.resolution_note,
      'resolved_at',case_row.resolved_at,
      'closed_at',case_row.closed_at,
      'task_id',task.id,
      'assigned_to_name',coalesce(nullif(pg_catalog.btrim(assignee.full_name),''),'غير مسند'),
      'events',case_row.events
    ) ORDER BY case_row.created_at DESC,case_row.id DESC
  ),'[]'::jsonb)
  INTO v_result
  FROM (
    SELECT cs.*,
      (
        SELECT coalesce(pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'id',event.id,
            'event_type',event.event_type,
            'note',event.note,
            'old_value',event.old_value,
            'new_value',event.new_value,
            'actor_name',coalesce(nullif(pg_catalog.btrim(actor.full_name),''),'موظف'),
            'created_at',event.created_at
          ) ORDER BY event.created_at DESC,event.id DESC
        ),'[]'::jsonb)
        FROM (
          SELECT e.* FROM public.customer_service_case_events e
           WHERE e.organization_id=v_org AND e.case_id=cs.id
           ORDER BY e.created_at DESC,e.id DESC
           LIMIT 10
        ) event
        LEFT JOIN public.profiles actor ON actor.id=event.actor_id
      ) AS events
    FROM public.customer_service_cases cs
    WHERE cs.organization_id=v_org AND cs.customer_id=p_customer_id
    ORDER BY cs.created_at DESC,cs.id DESC
    LIMIT v_limit
  ) case_row
  LEFT JOIN public.profiles creator ON creator.id=case_row.created_by
  LEFT JOIN LATERAL (
    SELECT t.id,t.assigned_to FROM public.ai_tasks t
     WHERE t.organization_id=v_org
       AND t.source_event_key='customer-service-case:'||case_row.id::text
     ORDER BY t.created_at DESC,t.id DESC
     LIMIT 1
  ) task ON true
  LEFT JOIN public.profiles assignee ON assignee.id=task.assigned_to;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_service_cases(uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_service_cases(uuid,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.update_customer_service_case(
  p_case_id uuid,
  p_status text DEFAULT NULL,
  p_priority text DEFAULT NULL,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_case public.customer_service_cases%ROWTYPE;
  v_new_status text;
  v_new_priority text;
  v_note text:=nullif(pg_catalog.btrim(coalesce(p_note,'')),'');
  v_task_id uuid;
  v_old_status text;
  v_old_priority text;
  v_is_manager boolean:=public.operational_tasks_can_manage();
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff permission is required to update a customer case';
  END IF;

  IF p_case_id IS NULL
     OR (p_status IS NOT NULL AND p_status NOT IN ('open','in_progress','waiting_customer','resolved','closed'))
     OR (p_priority IS NOT NULL AND p_priority NOT IN ('low','medium','high','urgent'))
     OR (p_priority IS NOT NULL AND NOT v_is_manager)
     OR (p_status IS NULL AND p_priority IS NULL AND v_note IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer case update fields or manager permission are invalid';
  END IF;

  SELECT cs.* INTO v_case
    FROM public.customer_service_cases cs
   WHERE cs.id=p_case_id AND cs.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer case is unavailable for the active organization';
  END IF;

  v_old_status:=v_case.status;
  v_old_priority:=v_case.priority;
  v_new_status:=coalesce(p_status,v_old_status);
  v_new_priority:=coalesce(p_priority,v_old_priority);

  IF v_new_status IN ('resolved','closed') AND v_note IS NULL
     AND v_case.status NOT IN ('resolved','closed') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='a resolution note is required before resolving or closing a customer case';
  END IF;

  IF v_case.status='closed' AND v_new_status<>'closed' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='manager permission is required to reopen a closed customer case';
  END IF;

  UPDATE public.customer_service_cases
  SET status=v_new_status,
      priority=v_new_priority,
      resolution_note=CASE WHEN v_new_status IN ('resolved','closed') THEN coalesce(v_note,resolution_note)
                           WHEN v_new_status IN ('open','in_progress','waiting_customer') THEN NULL
                           ELSE resolution_note END,
      resolved_at=CASE WHEN v_new_status='resolved' THEN coalesce(resolved_at,now())
                       WHEN v_new_status IN ('open','in_progress','waiting_customer') THEN NULL
                       ELSE resolved_at END,
      closed_at=CASE WHEN v_new_status='closed' THEN coalesce(closed_at,now())
                     WHEN v_new_status<>'closed' THEN NULL
                     ELSE closed_at END,
      updated_at=now()
  WHERE id=v_case.id AND organization_id=v_org;

  IF v_old_status IS DISTINCT FROM v_new_status THEN
    INSERT INTO public.customer_service_case_events(
      organization_id,case_id,actor_id,event_type,old_value,new_value,note
    )
    VALUES(
      v_org,v_case.id,v_actor,
      CASE WHEN v_new_status='resolved' THEN 'resolved'
           WHEN v_new_status='closed' THEN 'closed'
           WHEN v_old_status IN ('resolved','closed') THEN 'reopened'
           ELSE 'status_changed' END,
      pg_catalog.jsonb_build_object('status',v_old_status),
      pg_catalog.jsonb_build_object('status',v_new_status),
      v_note
    );
  END IF;

  IF v_old_priority IS DISTINCT FROM v_new_priority THEN
    INSERT INTO public.customer_service_case_events(
      organization_id,case_id,actor_id,event_type,old_value,new_value,note
    )
    VALUES(
      v_org,v_case.id,v_actor,'priority_changed',
      pg_catalog.jsonb_build_object('priority',v_old_priority),
      pg_catalog.jsonb_build_object('priority',v_new_priority),
      v_note
    );
  END IF;

  IF v_note IS NOT NULL AND v_old_status IS NOT DISTINCT FROM v_new_status
     AND v_old_priority IS NOT DISTINCT FROM v_new_priority THEN
    INSERT INTO public.customer_service_case_events(
      organization_id,case_id,actor_id,event_type,old_value,new_value,note
    )
    VALUES(v_org,v_case.id,v_actor,'note_added','{}'::jsonb,'{}'::jsonb,v_note);
  END IF;

  SELECT t.id INTO v_task_id
    FROM public.ai_tasks t
   WHERE t.organization_id=v_org
     AND t.source_event_key='customer-service-case:'||v_case.id::text
   LIMIT 1;

  IF v_new_status IN ('resolved','closed') THEN
    UPDATE public.ai_tasks
       SET status='completed',
           completed_at=coalesce(completed_at,now()),
           completed_by=v_actor,
           resolution_note=coalesce(v_note,resolution_note),
           updated_at=now()
     WHERE organization_id=v_org
       AND source_event_key='customer-service-case:'||v_case.id::text
       AND status IN ('pending','in_progress');
  ELSE
    SELECT public.upsert_operational_task(
      v_org,
      'معالجة حالة العميل: '||v_case.case_code,
      'حالة دعم عميل. الموضوع: '||pg_catalog.left(v_case.subject,180)||E'\n'||pg_catalog.left(v_case.description,900),
      'sales',
      CASE v_new_priority WHEN 'urgent' THEN 'critical' WHEN 'high' THEN 'high' WHEN 'low' THEN 'low' ELSE 'medium' END,
      'customer_service_case',
      'customer-service-case:'||v_case.id::text,
      'customer_service_cases',
      v_case.id,
      NULL,
      pg_catalog.jsonb_build_object(
        'customer_id',v_case.customer_id,
        'case_id',v_case.id,
        'case_code',v_case.case_code,
        'case_type',v_case.case_type,
        'priority',v_new_priority,
        'status',v_new_status
      ),
      v_old_status IN ('resolved','closed')
    ) INTO v_task_id;
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES(
    v_org,v_actor,'customer_service_case.updated','customer_service_case',v_case.id,
    pg_catalog.jsonb_build_object('status',v_old_status,'priority',v_old_priority,'resolution_note',v_case.resolution_note),
    pg_catalog.jsonb_build_object('status',v_new_status,'priority',v_new_priority,'note',v_note,'task_id',v_task_id)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id',v_case.id,'case_code',v_case.case_code,'status',v_new_status,'priority',v_new_priority,'task_id',v_task_id
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.update_customer_service_case(uuid,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_customer_service_case(uuid,text,text,text) TO authenticated;
COMMENT ON TABLE public.customer_service_cases IS
  'Tenant-scoped customer complaint/inquiry/service-case workflow. Mutations are performed by authenticated RPC commands and every change is recorded in append-only case events and audit_logs.';
COMMENT ON TABLE public.customer_service_case_events IS
  'Append-only event history for customer service cases; direct browser mutation is denied.';

-- SOURCE: 20261105200000_customer_service_case_sla.sql
ALTER TABLE public.customer_service_cases
  ADD COLUMN IF NOT EXISTS response_due_at timestamptz,
  ADD COLUMN IF NOT EXISTS resolution_due_at timestamptz,
  ADD COLUMN IF NOT EXISTS first_response_at timestamptz,
  ADD COLUMN IF NOT EXISTS escalated_at timestamptz,
  ADD COLUMN IF NOT EXISTS escalation_level integer NOT NULL DEFAULT 0;
ALTER TABLE public.customer_service_cases
  DROP CONSTRAINT IF EXISTS customer_service_cases_escalation_level_check;
ALTER TABLE public.customer_service_cases
  ADD CONSTRAINT customer_service_cases_escalation_level_check CHECK (escalation_level BETWEEN 0 AND 10);
CREATE INDEX IF NOT EXISTS customer_service_cases_sla_queue_idx
  ON public.customer_service_cases(organization_id,status,response_due_at,resolution_due_at)
  WHERE status NOT IN ('resolved','closed');
CREATE TABLE IF NOT EXISTS public.customer_service_sla_policies (
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  priority text NOT NULL CHECK (priority IN ('low','medium','high','urgent')),
  first_response_minutes integer NOT NULL CHECK (first_response_minutes BETWEEN 5 AND 43200),
  resolution_minutes integer NOT NULL CHECK (resolution_minutes BETWEEN 5 AND 43200),
  updated_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id,priority),
  CHECK (first_response_minutes <= resolution_minutes)
);
GRANT ALL ON TABLE public."customer_service_sla_policies" TO service_role;
ALTER TABLE public.customer_service_sla_policies ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.customer_service_sla_policies FROM PUBLIC,anon,authenticated;
ALTER TABLE public.customer_service_case_events
  DROP CONSTRAINT IF EXISTS customer_service_case_events_event_type_check;
ALTER TABLE public.customer_service_case_events
  ADD CONSTRAINT customer_service_case_events_event_type_check
  CHECK (event_type IN ('opened','status_changed','priority_changed','note_added','resolved','closed','reopened','assigned','sla_updated','escalated'));
CREATE OR REPLACE FUNCTION public.apply_customer_service_case_sla()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_response integer; v_resolution integer;
BEGIN
  SELECT first_response_minutes,resolution_minutes INTO v_response,v_resolution
    FROM public.customer_service_sla_policies
   WHERE organization_id=NEW.organization_id AND priority=NEW.priority;
  IF NOT FOUND THEN
    CASE NEW.priority
      WHEN 'urgent' THEN v_response:=15; v_resolution:=240;
      WHEN 'high' THEN v_response:=60; v_resolution:=1440;
      WHEN 'medium' THEN v_response:=240; v_resolution:=4320;
      ELSE v_response:=480; v_resolution:=10080;
    END CASE;
  END IF;
  NEW.response_due_at:=coalesce(NEW.response_due_at,now()+pg_catalog.make_interval(mins=>v_response));
  NEW.resolution_due_at:=coalesce(NEW.resolution_due_at,now()+pg_catalog.make_interval(mins=>v_resolution));
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.apply_customer_service_case_sla() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_service_case_sla_defaults ON public.customer_service_cases;
CREATE TRIGGER customer_service_case_sla_defaults BEFORE INSERT ON public.customer_service_cases
FOR EACH ROW EXECUTE FUNCTION public.apply_customer_service_case_sla();
CREATE OR REPLACE FUNCTION public.capture_customer_service_first_response()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
BEGIN
  IF OLD.first_response_at IS NULL AND NEW.status IN ('in_progress','waiting_customer','resolved','closed') THEN
    NEW.first_response_at:=now();
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.capture_customer_service_first_response() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_service_case_first_response ON public.customer_service_cases;
CREATE TRIGGER customer_service_case_first_response BEFORE UPDATE OF status ON public.customer_service_cases
FOR EACH ROW EXECUTE FUNCTION public.capture_customer_service_first_response();
CREATE OR REPLACE FUNCTION public.seed_customer_service_task_deadline()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_case_id uuid; v_deadline timestamptz;
BEGIN
  IF NEW.source_event_key LIKE 'customer-service-case:%' THEN
    BEGIN
      v_case_id:=pg_catalog.substr(NEW.source_event_key,23)::uuid;
    EXCEPTION WHEN invalid_text_representation THEN RETURN NEW;
    END;
    SELECT resolution_due_at INTO v_deadline FROM public.customer_service_cases
     WHERE id=v_case_id AND organization_id=NEW.organization_id;
    IF v_deadline IS NOT NULL THEN
      NEW.due_at:=coalesce(NEW.due_at,v_deadline);
      NEW.task_payload:=coalesce(NEW.task_payload,'{}'::jsonb)
        || pg_catalog.jsonb_build_object('manager_overrides',
          coalesce(NEW.task_payload->'manager_overrides','{}'::jsonb)
          || pg_catalog.jsonb_build_object('due_at',coalesce(NEW.due_at,v_deadline),'source','customer_service_case_sla','updated_at',now()));
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.seed_customer_service_task_deadline() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_service_case_task_deadline_seed ON public.ai_tasks;
CREATE TRIGGER customer_service_case_task_deadline_seed BEFORE INSERT ON public.ai_tasks
FOR EACH ROW EXECUTE FUNCTION public.seed_customer_service_task_deadline();
UPDATE public.customer_service_cases cs
SET response_due_at=coalesce(cs.response_due_at,cs.created_at+pg_catalog.make_interval(mins=>coalesce(
      (SELECT p.first_response_minutes FROM public.customer_service_sla_policies p
        WHERE p.organization_id=cs.organization_id AND p.priority=cs.priority),
      CASE cs.priority WHEN 'urgent' THEN 15 WHEN 'high' THEN 60 WHEN 'medium' THEN 240 ELSE 480 END))),
    resolution_due_at=coalesce(cs.resolution_due_at,cs.created_at+pg_catalog.make_interval(mins=>coalesce(
      (SELECT p.resolution_minutes FROM public.customer_service_sla_policies p
        WHERE p.organization_id=cs.organization_id AND p.priority=cs.priority),
      CASE cs.priority WHEN 'urgent' THEN 240 WHEN 'high' THEN 1440 WHEN 'medium' THEN 4320 ELSE 10080 END)))
WHERE cs.response_due_at IS NULL OR cs.resolution_due_at IS NULL;
UPDATE public.ai_tasks t
SET due_at=cs.resolution_due_at,
    task_payload=coalesce(t.task_payload,'{}'::jsonb)||pg_catalog.jsonb_build_object(
      'manager_overrides',
      coalesce(t.task_payload->'manager_overrides','{}'::jsonb)
      ||pg_catalog.jsonb_build_object('due_at',cs.resolution_due_at,'source','customer_service_case_sla','updated_at',now())
    )
FROM public.customer_service_cases cs
WHERE t.organization_id=cs.organization_id
  AND t.source_event_key='customer-service-case:'||cs.id::text
  AND t.due_at IS NULL AND cs.resolution_due_at IS NOT NULL;
CREATE OR REPLACE FUNCTION public.get_customer_service_case_operations(p_customer_id uuid,p_limit integer DEFAULT 50)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid:=public.current_organization_id();
        v_limit integer:=greatest(1,least(coalesce(p_limit,50),100)); v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.organization_id=v_org AND p.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active same-organization staff permission is required to read customer case operations';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.customers c WHERE c.id=p_customer_id AND c.organization_id=v_org) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer is unavailable for the active organization';
  END IF;
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'case_id',c.id,'response_due_at',c.response_due_at,'resolution_due_at',c.resolution_due_at,
    'first_response_at',c.first_response_at,'escalated_at',c.escalated_at,'escalation_level',c.escalation_level,
    'task_id',t.id,'assigned_to_id',t.assigned_to,'task_due_at',t.due_at,
    'can_manage',public.operational_tasks_can_manage()
  ) ORDER BY c.created_at DESC,c.id DESC),'[]'::jsonb)
  INTO v_result
  FROM (SELECT cs.id,cs.created_at,cs.response_due_at,cs.resolution_due_at,cs.first_response_at,cs.escalated_at,cs.escalation_level
        FROM public.customer_service_cases cs WHERE cs.organization_id=v_org AND cs.customer_id=p_customer_id
        ORDER BY cs.created_at DESC,cs.id DESC LIMIT v_limit) c
  LEFT JOIN LATERAL (
    SELECT x.id,x.assigned_to,x.due_at FROM public.ai_tasks x
    WHERE x.organization_id=v_org AND x.source_event_key='customer-service-case:'||c.id::text
    ORDER BY x.created_at DESC,x.id DESC LIMIT 1
  ) t ON true;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_service_case_operations(uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_service_case_operations(uuid,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_service_sla_policies()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid:=public.current_organization_id(); v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage()
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.organization_id=v_org AND p.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='manager permission is required to configure customer service SLA policies';
  END IF;
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'priority',d.priority,'first_response_minutes',coalesce(s.first_response_minutes,d.response_minutes),
    'resolution_minutes',coalesce(s.resolution_minutes,d.resolution_minutes),'configured',s.priority IS NOT NULL
  ) ORDER BY CASE d.priority WHEN 'urgent' THEN 1 WHEN 'high' THEN 2 WHEN 'medium' THEN 3 ELSE 4 END),'[]'::jsonb)
  INTO v_result
  FROM (VALUES ('urgent'::text,15,240),('high'::text,60,1440),('medium'::text,240,4320),('low'::text,480,10080))
       d(priority,response_minutes,resolution_minutes)
  LEFT JOIN public.customer_service_sla_policies s ON s.organization_id=v_org AND s.priority=d.priority;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_service_sla_policies() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_service_sla_policies() TO authenticated;
CREATE OR REPLACE FUNCTION public.set_customer_service_sla_policy(p_priority text,p_first_response_minutes integer,p_resolution_minutes integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id(); v_org uuid:=public.current_organization_id(); v_old public.customer_service_sla_policies%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage()
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.organization_id=v_org AND p.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='manager permission is required to change customer service SLA policies';
  END IF;
  IF p_priority IS NULL OR p_priority NOT IN ('low','medium','high','urgent')
     OR p_first_response_minutes IS NULL OR p_resolution_minutes IS NULL
     OR p_first_response_minutes NOT BETWEEN 5 AND 43200 OR p_resolution_minutes NOT BETWEEN 5 AND 43200
     OR p_first_response_minutes>p_resolution_minutes THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='SLA minutes must be between 5 and 43200 and response must precede resolution';
  END IF;
  SELECT * INTO v_old FROM public.customer_service_sla_policies WHERE organization_id=v_org AND priority=p_priority FOR UPDATE;
  INSERT INTO public.customer_service_sla_policies(organization_id,priority,first_response_minutes,resolution_minutes,updated_by,updated_at)
  VALUES(v_org,p_priority,p_first_response_minutes,p_resolution_minutes,v_actor,now())
  ON CONFLICT(organization_id,priority) DO UPDATE SET
    first_response_minutes=EXCLUDED.first_response_minutes,resolution_minutes=EXCLUDED.resolution_minutes,
    updated_by=EXCLUDED.updated_by,updated_at=EXCLUDED.updated_at;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'customer_service_sla.policy_changed','customer_service_sla_policy',NULL,
    CASE WHEN v_old.priority IS NULL THEN '{}'::jsonb ELSE pg_catalog.jsonb_build_object('priority',v_old.priority,'first_response_minutes',v_old.first_response_minutes,'resolution_minutes',v_old.resolution_minutes) END,
    pg_catalog.jsonb_build_object('priority',p_priority,'first_response_minutes',p_first_response_minutes,'resolution_minutes',p_resolution_minutes));
  RETURN pg_catalog.jsonb_build_object('priority',p_priority,'first_response_minutes',p_first_response_minutes,'resolution_minutes',p_resolution_minutes,'configured',true);
END;
$function$;
REVOKE ALL ON FUNCTION public.set_customer_service_sla_policy(text,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.set_customer_service_sla_policy(text,integer,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.manage_customer_service_case_operations(
  p_case_id uuid,p_assigned_to uuid,p_response_due_at timestamptz,p_resolution_due_at timestamptz,
  p_escalate boolean DEFAULT false,p_note text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid:=public.current_organization_id();
  v_case public.customer_service_cases%ROWTYPE; v_task public.ai_tasks%ROWTYPE;
  v_note text:=nullif(pg_catalog.btrim(coalesce(p_note,'')),'');
  v_assigned_changed boolean; v_deadlines_changed boolean; v_new_level integer;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage()
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.organization_id=v_org AND p.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='manager permission is required to assign, schedule or escalate customer cases';
  END IF;
  IF p_case_id IS NULL OR p_response_due_at IS NULL OR p_resolution_due_at IS NULL
     OR p_response_due_at>p_resolution_due_at
     OR (p_escalate AND (v_note IS NULL OR pg_catalog.length(v_note)>1000))
     OR (NOT p_escalate AND v_note IS NOT NULL AND pg_catalog.length(v_note)>1000) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='case deadlines or escalation note are invalid';
  END IF;
  SELECT * INTO v_case FROM public.customer_service_cases WHERE id=p_case_id AND organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer case is unavailable for the active organization'; END IF;
  IF v_case.status IN ('resolved','closed') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='completed customer cases cannot be reassigned or escalated'; END IF;
  SELECT * INTO v_task FROM public.ai_tasks WHERE organization_id=v_org AND source_event_key='customer-service-case:'||v_case.id::text FOR UPDATE;
  IF NOT FOUND OR v_task.status IN ('completed','cancelled') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='the linked open operational task is unavailable'; END IF;

  v_assigned_changed:=v_task.assigned_to IS DISTINCT FROM p_assigned_to;
  v_deadlines_changed:=v_case.response_due_at IS DISTINCT FROM p_response_due_at OR v_case.resolution_due_at IS DISTINCT FROM p_resolution_due_at;
  IF v_deadlines_changed AND p_resolution_due_at<=now() THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a rescheduled resolution deadline must be in the future';
  END IF;

  -- Canonical manager task assignment validates the same-tenant active role and uses the existing notification trigger.
  PERFORM public.assign_operational_task(v_task.id,p_assigned_to);

  UPDATE public.ai_tasks SET due_at=p_resolution_due_at,
    task_payload=coalesce(task_payload,'{}'::jsonb)||pg_catalog.jsonb_build_object('manager_overrides',
      coalesce(task_payload->'manager_overrides','{}'::jsonb)||pg_catalog.jsonb_build_object(
        'due_at',p_resolution_due_at,'updated_at',now(),'updated_by',v_actor,'source','customer_service_case_sla')),
    updated_at=CASE WHEN due_at IS DISTINCT FROM p_resolution_due_at THEN now() ELSE updated_at END
  WHERE id=v_task.id AND organization_id=v_org;

  v_new_level:=CASE WHEN p_escalate THEN least(v_case.escalation_level+1,10) ELSE v_case.escalation_level END;
  UPDATE public.customer_service_cases SET response_due_at=p_response_due_at,resolution_due_at=p_resolution_due_at,
    escalation_level=v_new_level,escalated_at=CASE WHEN p_escalate THEN now() ELSE escalated_at END,
    updated_at=CASE WHEN v_deadlines_changed OR p_escalate THEN now() ELSE updated_at END
  WHERE id=v_case.id AND organization_id=v_org;

  IF v_assigned_changed THEN
    INSERT INTO public.customer_service_case_events(organization_id,case_id,actor_id,event_type,old_value,new_value,note)
    VALUES(v_org,v_case.id,v_actor,'assigned',pg_catalog.jsonb_build_object('assigned_to',v_task.assigned_to),
      pg_catalog.jsonb_build_object('assigned_to',p_assigned_to),v_note);
  END IF;
  IF v_deadlines_changed THEN
    INSERT INTO public.customer_service_case_events(organization_id,case_id,actor_id,event_type,old_value,new_value,note)
    VALUES(v_org,v_case.id,v_actor,'sla_updated',
      pg_catalog.jsonb_build_object('response_due_at',v_case.response_due_at,'resolution_due_at',v_case.resolution_due_at),
      pg_catalog.jsonb_build_object('response_due_at',p_response_due_at,'resolution_due_at',p_resolution_due_at),v_note);
    IF p_assigned_to IS NOT NULL THEN
      INSERT INTO public.notifications(organization_id,profile_id,title,body,type,is_read)
      VALUES(v_org,p_assigned_to,'تحديث مواعيد حالة العميل: '||v_case.case_code,
        'حدّث المدير مواعيد الاستجابة والمعالجة. موعد المعالجة: '||
        pg_catalog.to_char(p_resolution_due_at AT TIME ZONE 'UTC','YYYY-MM-DD HH24:MI')||' UTC.','info',false);
    END IF;
  END IF;
  IF p_escalate THEN
    INSERT INTO public.customer_service_case_events(organization_id,case_id,actor_id,event_type,old_value,new_value,note)
    VALUES(v_org,v_case.id,v_actor,'escalated',
      pg_catalog.jsonb_build_object('escalation_level',v_case.escalation_level),
      pg_catalog.jsonb_build_object('escalation_level',v_new_level,'escalated_at',now()),v_note);
    INSERT INTO public.notifications(organization_id,profile_id,title,body,type,is_read)
    SELECT DISTINCT v_org,p.id,'تصعيد حالة عميل: '||v_case.case_code,
      'صعّد المدير حالة العميل "'||pg_catalog.left(v_case.subject,120)||'". سبب التصعيد: '||pg_catalog.left(v_note,700),
      'warning',false
    FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL
      AND r.role IN ('admin','manager') AND p.id<>v_actor;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES(v_org,v_actor,'customer_service_case.escalated','customer_service_case',v_case.id,
      pg_catalog.jsonb_build_object('escalation_level',v_case.escalation_level),
      pg_catalog.jsonb_build_object('escalation_level',v_new_level,'note',v_note));
  END IF;
  IF v_assigned_changed OR v_deadlines_changed THEN
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES(v_org,v_actor,'customer_service_case.operations_updated','customer_service_case',v_case.id,
      pg_catalog.jsonb_build_object('assigned_to',v_task.assigned_to,'response_due_at',v_case.response_due_at,'resolution_due_at',v_case.resolution_due_at),
      pg_catalog.jsonb_build_object('assigned_to',p_assigned_to,'response_due_at',p_response_due_at,'resolution_due_at',p_resolution_due_at));
  END IF;
  RETURN pg_catalog.jsonb_build_object('id',v_case.id,'case_code',v_case.case_code,'task_id',v_task.id,
    'assigned_to',p_assigned_to,'response_due_at',p_response_due_at,'resolution_due_at',p_resolution_due_at,
    'escalation_level',v_new_level,'escalated',p_escalate);
END;
$function$;
REVOKE ALL ON FUNCTION public.manage_customer_service_case_operations(uuid,uuid,timestamptz,timestamptz,boolean,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.manage_customer_service_case_operations(uuid,uuid,timestamptz,timestamptz,boolean,text) TO authenticated;
COMMENT ON TABLE public.customer_service_sla_policies IS
  'Tenant-scoped manager-configurable first-response and resolution targets by priority. Existing case deadlines are immutable snapshots unless explicitly rescheduled.';
COMMENT ON FUNCTION public.manage_customer_service_case_operations(uuid,uuid,timestamptz,timestamptz,boolean,text) IS
  'Manager-only assignment/SLA/escalation command. Reuses assign_operational_task and its assignment notifications; syncs resolution deadline to the linked task and persists its manager override.';

-- SOURCE: 20261105210000_customer_service_desk.sql
CREATE OR REPLACE FUNCTION public.get_customer_service_work_queue(
  p_status text DEFAULT 'active',
  p_priority text DEFAULT NULL,
  p_assignment_filter text DEFAULT 'all',
  p_overdue_only boolean DEFAULT false,
  p_search text DEFAULT NULL,
  p_after_created_at timestamptz DEFAULT NULL,
  p_after_id uuid DEFAULT NULL,
  p_limit integer DEFAULT 50
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_limit integer:=greatest(1,least(coalesce(p_limit,50),100));
  v_search text:=pg_catalog.btrim(coalesce(p_search,''));
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff permission is required to read the customer service desk';
  END IF;

  IF p_status IS NULL OR p_status NOT IN ('active','all','open','in_progress','waiting_customer','resolved','closed')
     OR (p_priority IS NOT NULL AND p_priority NOT IN ('low','medium','high','urgent'))
     OR p_assignment_filter IS NULL OR p_assignment_filter NOT IN ('all','assigned','unassigned')
     OR (p_after_created_at IS NULL) IS DISTINCT FROM (p_after_id IS NULL)
     OR pg_catalog.length(v_search)>160 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer service queue filter or cursor is invalid';
  END IF;

  WITH filtered AS (
    SELECT
      cs.id AS case_id,
      cs.customer_id,
      c.business_name AS customer_name,
      c.customer_code,
      cs.case_code,
      cs.case_type,
      cs.subject,
      cs.description,
      cs.priority,
      cs.status,
      cs.created_at,
      cs.updated_at,
      cs.response_due_at,
      cs.resolution_due_at,
      cs.first_response_at,
      cs.escalated_at,
      cs.escalation_level,
      creator.full_name AS created_by_name,
      task.id AS task_id,
      task.assigned_to AS assigned_to_id,
      assignee.full_name AS assigned_to_name,
      task.due_at AS task_due_at
    FROM public.customer_service_cases cs
    JOIN public.customers c
      ON c.id=cs.customer_id AND c.organization_id=v_org
    LEFT JOIN public.profiles creator
      ON creator.id=cs.created_by AND creator.organization_id=v_org
    LEFT JOIN LATERAL (
      SELECT t.id,t.assigned_to,t.due_at
      FROM public.ai_tasks t
      WHERE t.organization_id=v_org
        AND t.source_event_key='customer-service-case:'||cs.id::text
      ORDER BY t.created_at DESC,t.id DESC
      LIMIT 1
    ) task ON true
    LEFT JOIN public.profiles assignee
      ON assignee.id=task.assigned_to AND assignee.organization_id=v_org
    WHERE cs.organization_id=v_org
      AND (p_status='all'
        OR (p_status='active' AND cs.status NOT IN ('resolved','closed'))
        OR cs.status=p_status)
      AND (p_priority IS NULL OR cs.priority=p_priority)
      AND (p_assignment_filter='all'
        OR (p_assignment_filter='assigned' AND task.assigned_to IS NOT NULL)
        OR (p_assignment_filter='unassigned' AND task.assigned_to IS NULL))
      AND (NOT coalesce(p_overdue_only,false)
        OR (cs.status NOT IN ('resolved','closed') AND (
          (cs.first_response_at IS NULL AND cs.response_due_at<now())
          OR cs.resolution_due_at<now()
        )))
      AND (v_search='' OR
        cs.case_code ILIKE '%'||v_search||'%' OR
        cs.subject ILIKE '%'||v_search||'%' OR
        c.business_name ILIKE '%'||v_search||'%' OR
        c.customer_code ILIKE '%'||v_search||'%')
      AND (p_after_created_at IS NULL OR (cs.created_at,cs.id)<(p_after_created_at,p_after_id))
  ),
  page_plus_one AS (
    SELECT * FROM filtered
    ORDER BY created_at DESC,case_id DESC
    LIMIT v_limit+1
  ),
  page AS (
    SELECT * FROM page_plus_one
    ORDER BY created_at DESC,case_id DESC
    LIMIT v_limit
  ),
  page_meta AS (
    SELECT count(*)>v_limit AS has_more FROM page_plus_one
  ),
  next_cursor AS (
    SELECT created_at,case_id
    FROM page
    ORDER BY created_at ASC,case_id ASC
    LIMIT 1
  ),
  summary AS (
    SELECT
      count(*) FILTER (WHERE cs.status NOT IN ('resolved','closed'))::integer AS open_count,
      count(*) FILTER (WHERE cs.status NOT IN ('resolved','closed')
        AND cs.first_response_at IS NULL AND cs.response_due_at<now())::integer AS response_overdue_count,
      count(*) FILTER (WHERE cs.status NOT IN ('resolved','closed')
        AND cs.resolution_due_at<now())::integer AS resolution_overdue_count,
      count(*) FILTER (WHERE cs.status NOT IN ('resolved','closed')
        AND task.assigned_to IS NULL)::integer AS unassigned_count,
      count(*) FILTER (WHERE cs.status NOT IN ('resolved','closed') AND cs.priority='urgent')::integer AS urgent_count,
      count(*) FILTER (WHERE cs.status NOT IN ('resolved','closed') AND cs.priority='high')::integer AS high_count
    FROM public.customer_service_cases cs
    LEFT JOIN LATERAL (
      SELECT t.assigned_to FROM public.ai_tasks t
      WHERE t.organization_id=v_org
        AND t.source_event_key='customer-service-case:'||cs.id::text
      ORDER BY t.created_at DESC,t.id DESC LIMIT 1
    ) task ON true
    WHERE cs.organization_id=v_org
  )
  SELECT pg_catalog.jsonb_build_object(
    'items',coalesce((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'case_id',p.case_id,
        'customer_id',p.customer_id,
        'customer_name',coalesce(nullif(pg_catalog.btrim(p.customer_name),''),'عميل'),
        'customer_code',coalesce(p.customer_code,''),
        'case_code',p.case_code,
        'case_type',p.case_type,
        'subject',p.subject,
        'description',p.description,
        'priority',p.priority,
        'status',p.status,
        'created_at',p.created_at,
        'updated_at',p.updated_at,
        'response_due_at',p.response_due_at,
        'resolution_due_at',p.resolution_due_at,
        'first_response_at',p.first_response_at,
        'escalated_at',p.escalated_at,
        'escalation_level',p.escalation_level,
        'created_by_name',coalesce(nullif(pg_catalog.btrim(p.created_by_name),''),'موظف'),
        'task_id',p.task_id,
        'assigned_to_id',p.assigned_to_id,
        'assigned_to_name',coalesce(nullif(pg_catalog.btrim(p.assigned_to_name),''),'غير مسند'),
        'task_due_at',p.task_due_at
      ) ORDER BY p.created_at DESC,p.case_id DESC)
      FROM page p
    ),'[]'::jsonb),
    'has_more',(SELECT has_more FROM page_meta),
    'next_cursor',CASE WHEN (SELECT has_more FROM page_meta) THEN
      (SELECT pg_catalog.jsonb_build_object('created_at',created_at,'id',case_id) FROM next_cursor)
      ELSE NULL END,
    'summary',(SELECT pg_catalog.jsonb_build_object(
      'open_count',open_count,
      'response_overdue_count',response_overdue_count,
      'resolution_overdue_count',resolution_overdue_count,
      'unassigned_count',unassigned_count,
      'urgent_count',urgent_count,
      'high_count',high_count
    ) FROM summary)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_service_work_queue(text,text,text,boolean,text,timestamptz,uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_service_work_queue(text,text,text,boolean,text,timestamptz,uuid,integer) TO authenticated;
COMMENT ON FUNCTION public.get_customer_service_work_queue(text,text,text,boolean,text,timestamptz,uuid,integer) IS
  'Keyset-paginated same-tenant customer service desk. Returns case/task/customer operational data and tenant-wide overdue/unassigned counts; no finance or pricing fields.';

-- SOURCE: 20261105220000_customer_service_portal.sql
CREATE OR REPLACE FUNCTION public.current_customer_can(p_capability text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_customer uuid:=public.current_customer_id();
  v_role text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_customer IS NULL THEN RETURN false; END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
     WHERE p.id=v_profile AND p.auth_user_id=auth.uid()
       AND p.is_active AND p.organization_id=public.current_organization_id()
  ) THEN RETURN false; END IF;
  IF EXISTS (
    SELECT 1 FROM public.customers c
     WHERE c.id=v_customer AND c.profile_id=v_profile
       AND c.organization_id=public.current_organization_id()
  ) THEN RETURN true; END IF;

  SELECT m.member_role INTO v_role
    FROM public.customer_company_memberships m
   WHERE m.profile_id=v_profile AND m.customer_id=v_customer
     AND m.organization_id=public.current_organization_id()
     AND m.status='active';

  IF v_role IS NULL THEN RETURN false; END IF;
  RETURN CASE v_role
    WHEN 'buyer' THEN p_capability IN (
      'catalog.read','orders.read','orders.create','quotes.read','quotes.manage',
      'reorder.manage','addresses.read','addresses.manage','contacts.read','contacts.manage',
      'service.cases.read','service.cases.reply'
    )
    WHEN 'finance' THEN p_capability IN (
      'orders.read','invoices.read','statement.read','payments.read','contacts.read',
      'service.cases.read'
    )
    WHEN 'viewer' THEN p_capability IN (
      'catalog.read','orders.read','contacts.read','service.cases.read'
    )
    ELSE false
  END;
END;
$function$;
REVOKE ALL ON FUNCTION public.current_customer_can(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_customer_can(text) TO authenticated;
CREATE TABLE IF NOT EXISTS public.customer_service_case_messages (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  case_id uuid NOT NULL REFERENCES public.customer_service_cases(id) ON DELETE RESTRICT,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  author_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  author_side text NOT NULL CHECK (author_side IN ('customer','staff')),
  message text NOT NULL CHECK (
    pg_catalog.length(pg_catalog.btrim(message)) BETWEEN 1 AND 2000
  ),
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."customer_service_case_messages" TO service_role;
CREATE INDEX IF NOT EXISTS customer_service_case_messages_thread_idx
  ON public.customer_service_case_messages(organization_id,case_id,created_at,id);
CREATE INDEX IF NOT EXISTS customer_service_case_messages_customer_idx
  ON public.customer_service_case_messages(organization_id,customer_id,created_at DESC);
ALTER TABLE public.customer_service_case_messages ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.customer_service_case_messages FROM PUBLIC,anon,authenticated;
ALTER TABLE public.customer_service_case_events
  DROP CONSTRAINT IF EXISTS customer_service_case_events_event_type_check;
ALTER TABLE public.customer_service_case_events
  ADD CONSTRAINT customer_service_case_events_event_type_check
  CHECK (event_type IN (
    'opened','status_changed','priority_changed','note_added','resolved','closed','reopened',
    'assigned','sla_updated','escalated','customer_message_received','staff_reply_sent'
  ));
CREATE OR REPLACE FUNCTION public.capture_customer_service_first_response()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  IF public.is_staff()
     AND OLD.first_response_at IS NULL
     AND NEW.status IN ('in_progress','waiting_customer','resolved','closed') THEN
    NEW.first_response_at:=now();
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.capture_customer_service_first_response() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_service_case(
  p_customer_id uuid,
  p_idempotency_key text,
  p_case_type text,
  p_subject text,
  p_description text,
  p_priority text DEFAULT 'medium'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_customer_id uuid;
  v_is_staff boolean:=public.is_staff();
  v_existing public.customer_service_cases%ROWTYPE;
  v_case_id uuid;
  v_case_code text;
  v_task_id uuid;
  v_subject text:=pg_catalog.btrim(coalesce(p_subject,''));
  v_description text:=pg_catalog.btrim(coalesce(p_description,''));
  v_type text:=coalesce(p_case_type,'');
  v_priority text:=coalesce(p_priority,'medium');
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active authenticated profile required to open a customer case';
  END IF;

  IF v_is_staff THEN
    v_customer_id:=p_customer_id;
  ELSE
    v_customer_id:=public.current_customer_id();
    IF v_customer_id IS NULL
       OR v_customer_id IS DISTINCT FROM p_customer_id
       OR NOT public.current_customer_can('service.cases.reply')
       OR NOT EXISTS (
         SELECT 1 FROM public.user_roles r
          WHERE r.profile_id=v_actor AND r.role='customer'
       ) THEN
      RAISE EXCEPTION USING ERRCODE='42501',
        MESSAGE='active customer buyer permission is required to open a case for this company';
    END IF;
    -- Serialize against company membership revocation, then re-evaluate the caller's company scope.
    PERFORM 1 FROM public.customers c
     WHERE c.id=v_customer_id AND c.organization_id=v_org AND c.status='approved'
     FOR KEY SHARE;
    IF NOT FOUND OR public.current_customer_id() IS DISTINCT FROM v_customer_id THEN
      RAISE EXCEPTION USING ERRCODE='42501',
        MESSAGE='customer company membership is no longer active';
    END IF;
  END IF;

  IF v_customer_id IS NULL
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$'
     OR v_type NOT IN ('complaint','inquiry','service_request','delivery_issue','other')
     OR v_priority NOT IN ('low','medium','high','urgent')
     OR v_subject='' OR pg_catalog.length(v_subject)>200
     OR v_description='' OR pg_catalog.length(v_description)>4000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer case type, priority, subject, description or request key is invalid';
  END IF;

  PERFORM 1 FROM public.customers c
   WHERE c.id=v_customer_id AND c.organization_id=v_org
   FOR KEY SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer is unavailable for the active organization';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':'||p_idempotency_key,0)
  );
  SELECT cs.* INTO v_existing
    FROM public.customer_service_cases cs
   WHERE cs.organization_id=v_org AND cs.idempotency_key=p_idempotency_key;
  IF FOUND THEN
    IF v_existing.customer_id IS DISTINCT FROM v_customer_id
       OR v_existing.created_by IS DISTINCT FROM v_actor
       OR v_existing.case_type IS DISTINCT FROM v_type
       OR v_existing.subject IS DISTINCT FROM v_subject
       OR v_existing.description IS DISTINCT FROM v_description
       OR v_existing.priority IS DISTINCT FROM v_priority THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='customer case idempotency key was already used with different input';
    END IF;
    SELECT t.id INTO v_task_id FROM public.ai_tasks t
     WHERE t.organization_id=v_org
       AND t.source_event_key='customer-service-case:'||v_existing.id::text
     LIMIT 1;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing.id,'case_code',v_existing.case_code,'task_id',v_task_id,'replayed',true
    );
  END IF;

  v_case_code:='CASE-'||pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(gen_random_uuid()::text,'-',''),1,10));
  INSERT INTO public.customer_service_cases(
    organization_id,customer_id,case_code,idempotency_key,case_type,subject,description,priority,created_by
  )
  VALUES(v_org,v_customer_id,v_case_code,p_idempotency_key,v_type,v_subject,v_description,v_priority,v_actor)
  RETURNING id INTO v_case_id;

  v_task_id:=public.upsert_operational_task(
    v_org,
    'معالجة حالة العميل: '||v_case_code,
    'حالة دعم عميل. الموضوع: '||pg_catalog.left(v_subject,180)||E'\n'||pg_catalog.left(v_description,900),
    'sales',
    CASE v_priority WHEN 'urgent' THEN 'critical' WHEN 'high' THEN 'high' WHEN 'low' THEN 'low' ELSE 'medium' END,
    'customer_service_case',
    'customer-service-case:'||v_case_id::text,
    'customer_service_cases',
    v_case_id,
    NULL,
    pg_catalog.jsonb_build_object(
      'customer_id',v_customer_id,'case_id',v_case_id,'case_code',v_case_code,
      'case_type',v_type,'priority',v_priority,'status','open'
    ),
    false
  );

  INSERT INTO public.customer_service_case_events(
    organization_id,case_id,actor_id,event_type,old_value,new_value,note
  )
  VALUES(
    v_org,v_case_id,v_actor,'opened','{}'::jsonb,
    pg_catalog.jsonb_build_object('case_code',v_case_code,'case_type',v_type,'priority',v_priority,'status','open'),
    v_description
  );

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(
    v_org,v_actor,'customer_service_case.opened','customer_service_case',v_case_id,
    pg_catalog.jsonb_build_object('case_code',v_case_code,'customer_id',v_customer_id,'case_type',v_type,'priority',v_priority,'task_id',v_task_id,'channel',CASE WHEN v_is_staff THEN 'staff' ELSE 'customer' END)
  );

  IF NOT v_is_staff THEN
    INSERT INTO public.notifications(organization_id,profile_id,title,body,type,is_read)
    SELECT DISTINCT v_org,p.id,
      'حالة خدمة عملاء جديدة: '||v_case_code,
      'سجّل العميل حالة "'||pg_catalog.left(v_subject,120)||'" وتحتاج إلى المتابعة.',
      'info',false
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL
      AND r.role IN ('admin','manager');
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id',v_case_id,'case_code',v_case_code,'task_id',v_task_id,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_service_case(uuid,text,text,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_service_case(uuid,text,text,text,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.get_my_customer_service_cases(p_limit integer DEFAULT 50)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_customer uuid:=public.current_customer_id();
  v_limit integer:=greatest(1,least(coalesce(p_limit,50),100));
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR public.is_staff()
     OR NOT public.current_customer_can('service.cases.read')
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     )
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role='customer') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer membership with case-read permission is required';
  END IF;

  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id',cs.id,'case_code',cs.case_code,'case_type',cs.case_type,
      'subject',cs.subject,'description',cs.description,'priority',cs.priority,
      'status',cs.status,'created_at',cs.created_at,'updated_at',cs.updated_at,
      'response_due_at',cs.response_due_at,'resolution_due_at',cs.resolution_due_at,
      'first_response_at',cs.first_response_at,'resolved_at',cs.resolved_at,'closed_at',cs.closed_at,
      'messages',(
        SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
          'id',message_row.id,'message',message_row.message,'author_side',message_row.author_side,
          'author_name',coalesce(nullif(pg_catalog.btrim(author.full_name),''),CASE WHEN message_row.author_side='staff' THEN 'فريق الأغبري' ELSE 'عضو الشركة' END),
          'created_at',message_row.created_at
        ) ORDER BY message_row.created_at,message_row.id),'[]'::jsonb)
        FROM (
          SELECT m.id,m.message,m.author_side,m.author_profile_id,m.created_at
          FROM public.customer_service_case_messages m
          WHERE m.organization_id=v_org AND m.case_id=cs.id AND m.customer_id=v_customer
          ORDER BY m.created_at DESC,m.id DESC LIMIT 50
        ) message_row
        LEFT JOIN public.profiles author ON author.id=message_row.author_profile_id
      )
    ) ORDER BY cs.created_at DESC,cs.id DESC
  ),'[]'::jsonb)
  INTO v_result
  FROM (
    SELECT c.* FROM public.customer_service_cases c
    WHERE c.organization_id=v_org AND c.customer_id=v_customer
    ORDER BY c.created_at DESC,c.id DESC LIMIT v_limit
  ) cs;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_my_customer_service_cases(integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_my_customer_service_cases(integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.add_my_customer_service_case_message(p_case_id uuid,p_message text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_customer uuid:=public.current_customer_id();
  v_message text:=pg_catalog.btrim(coalesce(p_message,''));
  v_case public.customer_service_cases%ROWTYPE;
  v_message_id uuid;
  v_new_status text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR public.is_staff()
     OR NOT public.current_customer_can('service.cases.reply')
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     )
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role='customer') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer buyer permission is required to reply to a case';
  END IF;
  IF p_case_id IS NULL OR v_message='' OR pg_catalog.length(v_message)>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='case message must contain between 1 and 2000 characters';
  END IF;

  -- Serialize against company/member revocation, then re-check the active customer context.
  PERFORM 1 FROM public.customers c
   WHERE c.id=v_customer AND c.organization_id=v_org AND c.status='approved'
   FOR KEY SHARE;
  IF NOT FOUND OR public.current_customer_id() IS DISTINCT FROM v_customer THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer company membership is no longer active';
  END IF;

  SELECT cs.* INTO v_case FROM public.customer_service_cases cs
   WHERE cs.id=p_case_id AND cs.organization_id=v_org AND cs.customer_id=v_customer
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='case is unavailable for the active customer company';
  END IF;
  IF v_case.status IN ('resolved','closed') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='completed case cannot receive replies; open a new service case';
  END IF;

  INSERT INTO public.customer_service_case_messages(
    organization_id,case_id,customer_id,author_profile_id,author_side,message
  )
  VALUES(v_org,v_case.id,v_customer,v_actor,'customer',v_message)
  RETURNING id INTO v_message_id;

  v_new_status:=CASE WHEN v_case.status='waiting_customer' THEN 'in_progress' ELSE v_case.status END;
  UPDATE public.customer_service_cases
     SET status=v_new_status,updated_at=now()
   WHERE id=v_case.id AND organization_id=v_org;

  INSERT INTO public.customer_service_case_events(
    organization_id,case_id,actor_id,event_type,old_value,new_value,note
  )
  VALUES(
    v_org,v_case.id,v_actor,'customer_message_received',
    pg_catalog.jsonb_build_object('status',v_case.status),
    pg_catalog.jsonb_build_object('status',v_new_status,'message_id',v_message_id),
    NULL
  );

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(
    v_org,v_actor,'customer_service_case.customer_reply','customer_service_case',v_case.id,
    pg_catalog.jsonb_build_object('status',v_case.status),
    pg_catalog.jsonb_build_object('status',v_new_status,'message_id',v_message_id)
  );

  INSERT INTO public.notifications(organization_id,profile_id,title,body,type,is_read)
  SELECT DISTINCT v_org,p.id,
    'رد عميل على الحالة: '||v_case.case_code,
    'أضاف العميل ردًا جديدًا على الحالة "'||pg_catalog.left(v_case.subject,120)||'".',
    'info',false
  FROM public.profiles p
  JOIN public.user_roles r ON r.profile_id=p.id
  LEFT JOIN LATERAL (
    SELECT t.assigned_to FROM public.ai_tasks t
    WHERE t.organization_id=v_org AND t.source_event_key='customer-service-case:'||v_case.id::text
    ORDER BY t.created_at DESC,t.id DESC LIMIT 1
  ) task ON true
  WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL
    AND (p.id=task.assigned_to OR r.role IN ('admin','manager'));

  RETURN pg_catalog.jsonb_build_object(
    'id',v_message_id,'case_id',v_case.id,'case_code',v_case.case_code,
    'status',v_new_status,'created_at',now()
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.add_my_customer_service_case_message(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.add_my_customer_service_case_message(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_service_case_messages(p_case_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff permission is required to read case correspondence';
  END IF;
  IF p_case_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.customer_service_cases c
     WHERE c.id=p_case_id AND c.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer case is unavailable for the active organization';
  END IF;

  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',m.id,'message',m.message,'author_side',m.author_side,
    'author_name',coalesce(nullif(pg_catalog.btrim(p.full_name),''),CASE WHEN m.author_side='staff' THEN 'فريق الأغبري' ELSE 'عميل' END),
    'created_at',m.created_at
  ) ORDER BY m.created_at,m.id),'[]'::jsonb)
  INTO v_result
  FROM (
    SELECT x.* FROM public.customer_service_case_messages x
    WHERE x.organization_id=v_org AND x.case_id=p_case_id
    ORDER BY x.created_at DESC,x.id DESC LIMIT 100
  ) m
  LEFT JOIN public.profiles p ON p.id=m.author_profile_id;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_service_case_messages(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_customer_service_case_messages(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.add_customer_service_case_staff_message(p_case_id uuid,p_message text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_message text:=pg_catalog.btrim(coalesce(p_message,''));
  v_case public.customer_service_cases%ROWTYPE;
  v_message_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff permission is required to reply to a customer';
  END IF;
  IF p_case_id IS NULL OR v_message='' OR pg_catalog.length(v_message)>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='customer reply must contain between 1 and 2000 characters';
  END IF;

  SELECT cs.* INTO v_case FROM public.customer_service_cases cs
   WHERE cs.id=p_case_id AND cs.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer case is unavailable for the active organization';
  END IF;
  IF v_case.status IN ('resolved','closed') THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='completed case cannot receive a staff reply';
  END IF;

  INSERT INTO public.customer_service_case_messages(
    organization_id,case_id,customer_id,author_profile_id,author_side,message
  )
  VALUES(v_org,v_case.id,v_case.customer_id,v_actor,'staff',v_message)
  RETURNING id INTO v_message_id;

  UPDATE public.customer_service_cases
     SET status='waiting_customer',updated_at=now()
   WHERE id=v_case.id AND organization_id=v_org;

  INSERT INTO public.customer_service_case_events(
    organization_id,case_id,actor_id,event_type,old_value,new_value,note
  )
  VALUES(
    v_org,v_case.id,v_actor,'staff_reply_sent',
    pg_catalog.jsonb_build_object('status',v_case.status),
    pg_catalog.jsonb_build_object('status','waiting_customer','message_id',v_message_id),
    NULL
  );

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(
    v_org,v_actor,'customer_service_case.staff_reply','customer_service_case',v_case.id,
    pg_catalog.jsonb_build_object('status',v_case.status),
    pg_catalog.jsonb_build_object('status','waiting_customer','message_id',v_message_id)
  );

  INSERT INTO public.notifications(organization_id,profile_id,title,body,type,is_read)
  SELECT DISTINCT v_org,p.id,
    'رد فريق الأغبري على الحالة: '||v_case.case_code,
    'أضاف فريق الأغبري ردًا جديدًا على الحالة "'||pg_catalog.left(v_case.subject,120)||'". افتح مركز خدمة العملاء لقراءة الرد.',
    'info',false
  FROM public.profiles p
  JOIN public.user_roles r ON r.profile_id=p.id
  LEFT JOIN public.customer_company_memberships m
    ON m.profile_id=p.id AND m.customer_id=v_case.customer_id
   AND m.organization_id=v_org AND m.status='active'
  WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL
    AND r.role='customer'
    AND (p.id=(SELECT c.profile_id FROM public.customers c WHERE c.id=v_case.customer_id AND c.organization_id=v_org)
         OR m.id IS NOT NULL);

  RETURN pg_catalog.jsonb_build_object(
    'id',v_message_id,'case_id',v_case.id,'case_code',v_case.case_code,
    'status','waiting_customer','created_at',now()
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.add_customer_service_case_staff_message(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.add_customer_service_case_staff_message(uuid,text) TO authenticated;
COMMENT ON TABLE public.customer_service_case_messages IS
  'Customer-visible, append-only correspondence only. Internal manager notes, events, assignment, escalation and finance metadata remain in separate staff-only records.';
COMMENT ON FUNCTION public.get_my_customer_service_cases(integer) IS
  'Returns only the authenticated customer company own service cases and public correspondence. Internal notes, staff timeline, assignee and escalation data are excluded.';
NOTIFY pgrst, 'reload schema';
