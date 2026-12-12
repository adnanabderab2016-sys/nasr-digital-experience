-- SOURCE: 20261105221000_customer_service_portal_entrypoints.sql
CREATE OR REPLACE FUNCTION public.get_my_customer_service_portal_context()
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
  v_name text;
  v_reply boolean;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role='customer'
     )
     OR NOT public.current_customer_can('service.cases.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active customer account with service case read permission is required';
  END IF;

  SELECT c.business_name INTO v_name FROM public.customers c
   WHERE c.id=v_customer AND c.organization_id=v_org AND c.status='approved';
  IF v_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='approved customer company is required to access service cases';
  END IF;
  v_reply:=public.current_customer_can('service.cases.reply');

  RETURN pg_catalog.jsonb_build_object(
    'customer_id',v_customer,
    'company_name',v_name,
    'can_read',true,
    'can_reply',v_reply,
    'can_create',v_reply
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_my_customer_service_portal_context() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_my_customer_service_portal_context() TO authenticated;
CREATE OR REPLACE FUNCTION public.create_my_customer_service_case(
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
  v_customer uuid:=public.current_customer_id();
BEGIN
  IF v_customer IS NULL OR public.is_staff()
     OR NOT public.current_customer_can('service.cases.reply') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='customer buyer permission is required to create a service case';
  END IF;
  RETURN public.create_customer_service_case(
    v_customer,p_idempotency_key,p_case_type,p_subject,p_description,p_priority
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_my_customer_service_case(text,text,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_my_customer_service_case(text,text,text,text,text) TO authenticated;
COMMENT ON FUNCTION public.get_my_customer_service_portal_context() IS
  'Returns current authenticated customer company context and permitted case capabilities without accepting a customer identifier from the browser.';
COMMENT ON FUNCTION public.create_my_customer_service_case(text,text,text,text,text) IS
  'Creates a customer service case for the caller current_customer_id only; customer identity is derived server-side.';

-- SOURCE: 20261105222000_customer_service_portal_notifications.sql
CREATE OR REPLACE FUNCTION public.notify_customer_service_portal_case_updates()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_staff_reply boolean;
BEGIN
  IF NOT public.is_staff() THEN RETURN NEW; END IF;
  v_staff_reply:=EXISTS(
    SELECT 1 FROM public.customer_service_case_messages m
    WHERE m.organization_id=NEW.organization_id AND m.case_id=NEW.id
      AND m.author_side='staff' AND m.created_at>=transaction_timestamp()
  );

  IF OLD.status IS DISTINCT FROM NEW.status AND NOT v_staff_reply THEN
    INSERT INTO public.notifications(organization_id,profile_id,title,body,type,is_read,entity_type,entity_id)
    SELECT DISTINCT NEW.organization_id,p.id,
      'تحديث حالة الخدمة: '||NEW.case_code,
      'تم تحديث حالة طلب الخدمة "'||pg_catalog.left(NEW.subject,120)||'" إلى '||
      CASE NEW.status WHEN 'open' THEN 'مفتوحة' WHEN 'in_progress' THEN 'قيد المعالجة'
        WHEN 'waiting_customer' THEN 'بانتظار رد العميل' WHEN 'resolved' THEN 'تم الحل'
        WHEN 'closed' THEN 'مغلقة' ELSE 'محدثة' END||
      '. افتح مركز خدمة العملاء لعرض التفاصيل والمراسلات.',
      'info',false,'customer_service_case',NEW.id
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id AND r.role='customer'
    JOIN public.customers c ON c.id=NEW.customer_id AND c.organization_id=NEW.organization_id
    LEFT JOIN public.customer_company_memberships m ON m.profile_id=p.id AND m.customer_id=NEW.customer_id
      AND m.organization_id=NEW.organization_id AND m.status='active'
      AND m.member_role IN ('buyer','finance','viewer')
    WHERE p.organization_id=NEW.organization_id AND p.is_active AND p.auth_user_id IS NOT NULL
      AND (p.id=c.profile_id OR m.id IS NOT NULL);
  END IF;

  IF OLD.response_due_at IS DISTINCT FROM NEW.response_due_at
     OR OLD.resolution_due_at IS DISTINCT FROM NEW.resolution_due_at THEN
    INSERT INTO public.notifications(organization_id,profile_id,title,body,type,is_read,entity_type,entity_id)
    SELECT DISTINCT NEW.organization_id,p.id,
      'تحديث موعد خدمة العملاء: '||NEW.case_code,
      'تم تعديل الموعد المستهدف للاستجابة أو الحل للحالة "'||
      pg_catalog.left(NEW.subject,120)||'". افتح مركز خدمة العملاء لمراجعة الموعد الجديد.',
      'info',false,'customer_service_case',NEW.id
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id AND r.role='customer'
    JOIN public.customers c ON c.id=NEW.customer_id AND c.organization_id=NEW.organization_id
    LEFT JOIN public.customer_company_memberships m ON m.profile_id=p.id AND m.customer_id=NEW.customer_id
      AND m.organization_id=NEW.organization_id AND m.status='active'
      AND m.member_role IN ('buyer','finance','viewer')
    WHERE p.organization_id=NEW.organization_id AND p.is_active AND p.auth_user_id IS NOT NULL
      AND (p.id=c.profile_id OR m.id IS NOT NULL);
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.notify_customer_service_portal_case_updates() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_service_portal_case_notifications ON public.customer_service_cases;
CREATE TRIGGER customer_service_portal_case_notifications
AFTER UPDATE OF status,response_due_at,resolution_due_at ON public.customer_service_cases
FOR EACH ROW WHEN (
 OLD.status IS DISTINCT FROM NEW.status OR OLD.response_due_at IS DISTINCT FROM NEW.response_due_at
 OR OLD.resolution_due_at IS DISTINCT FROM NEW.resolution_due_at
) EXECUTE FUNCTION public.notify_customer_service_portal_case_updates();
CREATE OR REPLACE FUNCTION public.link_customer_service_case_message_notification()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_code text; v_case_id uuid;
BEGIN
 IF NEW.entity_type IS NOT NULL OR NEW.entity_id IS NOT NULL THEN RETURN NEW; END IF;
 IF pg_catalog.left(NEW.title,pg_catalog.length('رد فريق الأغبري على الحالة: '))='رد فريق الأغبري على الحالة: ' THEN
  v_code:=pg_catalog.substr(NEW.title,pg_catalog.length('رد فريق الأغبري على الحالة: ')+1);
 ELSIF pg_catalog.left(NEW.title,pg_catalog.length('رد عميل على الحالة: '))='رد عميل على الحالة: ' THEN
  v_code:=pg_catalog.substr(NEW.title,pg_catalog.length('رد عميل على الحالة: ')+1);
 ELSE RETURN NEW; END IF;
 SELECT id INTO v_case_id FROM public.customer_service_cases
  WHERE organization_id=NEW.organization_id AND case_code=v_code LIMIT 1;
 IF v_case_id IS NOT NULL THEN
  UPDATE public.notifications SET entity_type='customer_service_case',entity_id=v_case_id WHERE id=NEW.id;
 END IF;
 RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.link_customer_service_case_message_notification() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS link_customer_service_case_message_notification ON public.notifications;
CREATE TRIGGER link_customer_service_case_message_notification
AFTER INSERT ON public.notifications FOR EACH ROW
WHEN (NEW.entity_type IS NULL AND NEW.entity_id IS NULL)
EXECUTE FUNCTION public.link_customer_service_case_message_notification();
COMMENT ON FUNCTION public.notify_customer_service_portal_case_updates() IS
 'Notifies active buyer, finance and viewer contacts about customer-safe case status and SLA deadline changes; never exposes assignment or internal escalation data.';

-- SOURCE: 20261105230000_intelligence_replenishment_open_purchase_orders.sql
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
  v_incoming_unit_mismatch_rows integer;
  v_incoming_quantity numeric(18,3);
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

    -- Confirmed supplier commitments reduce replenishment need before another order is suggested.
    -- Draft, cancelled and fully received orders are deliberately excluded; UOM changes fail closed.
    SELECT
      (pg_catalog.count(*) FILTER (WHERE poi.unit_snapshot IS DISTINCT FROM v_product.unit))::integer,
      coalesce(pg_catalog.sum(poi.quantity_ordered-poi.quantity_received)
        FILTER (WHERE poi.unit_snapshot IS NOT DISTINCT FROM v_product.unit),0)::numeric(18,3),
      pg_catalog.max(po.updated_at)
      INTO v_incoming_unit_mismatch_rows,v_incoming_quantity,v_incoming_updated_at
      FROM public.purchase_order_items poi
      JOIN public.purchase_orders po ON po.id=poi.purchase_order_id AND po.organization_id=poi.organization_id
     WHERE poi.organization_id=v_org AND poi.product_id=v_product.id
       AND po.status IN ('submitted','partially_received') AND po.submitted_at IS NOT NULL
       AND po.submitted_at<=p_as_of AND po.updated_at<=p_as_of AND poi.created_at<=p_as_of
       AND poi.quantity_ordered>poi.quantity_received;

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
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','orders.completed_sales_quantity','recordId',v_product.id::text,'version','v1'),
        'sourceTimestamp',p_as_of,'asOf',p_as_of,'period',v_period,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      ),
      pg_catalog.jsonb_build_object(
        'id',v_incoming_evidence_id,
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','purchase_orders.remaining_quantity','recordId',v_product.id::text,'version','v1'),
        'sourceTimestamp',coalesce(v_incoming_updated_at,p_as_of),'asOf',p_as_of,'period',NULL,
        'status',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
        'completeness',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'COMPLETE' ELSE 'PARTIAL' END,
        'quality',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
        'warnings',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('OPEN_PURCHASE_ORDER_UNIT_MISMATCH') END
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
        'calculatedAt',p_as_of,'formulaId','inventory.open-purchase-order-commitments','formulaVersion','1',
        'transformations',pg_catalog.jsonb_build_array('sum remaining quantities for same-organization submitted/partially received orders; exclude draft, cancelled and fully received; require matching product unit snapshot')),
      'warnings',CASE WHEN v_incoming_unit_mismatch_rows=0 THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('OPEN_PURCHASE_ORDER_UNIT_MISMATCH') END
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
  'Complete tenant-scoped inventory evidence. Movement coverage and sales quantities come from full same-organization scans; current ATP/reorder values require persisted balances; supplier lead time is quantity-weighted from actual submitted-to-received purchase records. Cost exposure and average historical inventory remain unavailable until source records exist.';

-- SOURCE: 20261105231000_supplier_quote_comparison.sql
CREATE TABLE public.purchase_supplier_quotes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  supplier_id uuid NOT NULL REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  quote_number text NOT NULL,
  supplier_reference text,
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  valid_until date,
  delivery_days integer CHECK (delivery_days IS NULL OR delivery_days BETWEEN 0 AND 3650),
  payment_terms text,
  notes text,
  status text NOT NULL DEFAULT 'received' CHECK (status IN ('received','awarded')),
  purchase_order_id uuid,
  idempotency_key text NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,supplier_id,quote_number),
  UNIQUE (organization_id,purchase_order_id),
  FOREIGN KEY (purchase_order_id)
    REFERENCES public.purchase_orders(id) ON DELETE RESTRICT,
  CHECK (pg_catalog.char_length(pg_catalog.btrim(quote_number)) BETWEEN 1 AND 80),
  CHECK (supplier_reference IS NULL OR pg_catalog.char_length(supplier_reference) <= 120),
  CHECK (payment_terms IS NULL OR pg_catalog.char_length(payment_terms) <= 1000),
  CHECK (notes IS NULL OR pg_catalog.char_length(notes) <= 2000)
);
GRANT ALL ON TABLE public."purchase_supplier_quotes" TO service_role;
CREATE TABLE public.purchase_supplier_quote_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  quote_id uuid NOT NULL REFERENCES public.purchase_supplier_quotes(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  item_code_snapshot text NOT NULL,
  product_name_snapshot text NOT NULL,
  unit_snapshot text,
  quantity_quoted numeric(15,3) NOT NULL CHECK (quantity_quoted > 0),
  unit_cost numeric(15,2) NOT NULL CHECK (unit_cost >= 0),
  line_total numeric(15,2) NOT NULL CHECK (line_total >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (quote_id,product_id),
  FOREIGN KEY (quote_id)
    REFERENCES public.purchase_supplier_quotes(id) ON DELETE RESTRICT,
  CHECK (pg_catalog.round(quantity_quoted,3)=quantity_quoted),
  CHECK (pg_catalog.round(unit_cost,2)=unit_cost),
  CHECK (pg_catalog.round(line_total,2)=line_total)
);
GRANT ALL ON TABLE public."purchase_supplier_quote_items" TO service_role;
CREATE INDEX purchase_supplier_quotes_inbox_idx
  ON public.purchase_supplier_quotes(organization_id,created_at DESC,id DESC);
CREATE INDEX purchase_supplier_quote_items_product_idx
  ON public.purchase_supplier_quote_items(organization_id,product_id,quote_id);
ALTER TABLE public.purchase_supplier_quotes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_quote_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.purchase_supplier_quotes,public.purchase_supplier_quote_items FROM PUBLIC,anon,authenticated;
GRANT ALL ON TABLE public.purchase_supplier_quotes,public.purchase_supplier_quote_items TO service_role;
CREATE OR REPLACE FUNCTION public.purchase_supplier_quote_detail(p_quote_id uuid)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'id',q.id,
    'supplier_id',q.supplier_id,
    'supplier_name',s.name,
    'supplier_code',s.supplier_code,
    'quote_number',q.quote_number,
    'supplier_reference',q.supplier_reference,
    'currency',q.currency,
    'valid_until',q.valid_until,
    'delivery_days',q.delivery_days,
    'payment_terms',q.payment_terms,
    'notes',q.notes,
    'status',CASE WHEN q.status='received' AND q.valid_until<current_date THEN 'expired' ELSE q.status END,
    'purchase_order_id',q.purchase_order_id,
    'created_at',q.created_at,
    'updated_at',q.updated_at,
    'items',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',i.id,
        'product_id',i.product_id,
        'item_code',i.item_code_snapshot,
        'product_name',i.product_name_snapshot,
        'unit',i.unit_snapshot,
        'quantity_quoted',i.quantity_quoted,
        'unit_cost',i.unit_cost,
        'line_total',i.line_total
      ) ORDER BY i.product_name_snapshot,i.item_code_snapshot,i.id)
      FROM public.purchase_supplier_quote_items i
      WHERE i.organization_id=q.organization_id AND i.quote_id=q.id
    ),'[]'::jsonb)
  )
  FROM public.purchase_supplier_quotes q
  JOIN public.suppliers s ON s.id=q.supplier_id AND s.organization_id=q.organization_id
  WHERE q.id=p_quote_id;
$function$;
REVOKE ALL ON FUNCTION public.purchase_supplier_quote_detail(uuid) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_quotes()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_org uuid;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required for supplier quote comparison';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization required for supplier quote comparison';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(public.purchase_supplier_quote_detail(q.id)
    ORDER BY q.created_at DESC,q.id DESC),'[]'::jsonb)
    INTO v_result
    FROM (
      SELECT id,created_at
        FROM public.purchase_supplier_quotes
       WHERE organization_id=v_org
       ORDER BY created_at DESC,id DESC
       LIMIT 200
    ) q;
  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_quotes() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_quotes() TO authenticated;
CREATE OR REPLACE FUNCTION public.create_purchase_supplier_quote(
  p_supplier_id uuid,
  p_quote_number text,
  p_supplier_reference text,
  p_valid_until date,
  p_delivery_days integer,
  p_payment_terms text,
  p_notes text,
  p_lines jsonb,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_currency text;
  v_line jsonb;
  v_product public.products%ROWTYPE;
  v_product_id uuid;
  v_quantity numeric;
  v_unit_cost numeric;
  v_line_total numeric;
  v_count integer:=0;
  v_quote_id uuid;
  v_fingerprint text;
  v_existing public.purchase_supplier_quotes%ROWTYPE;
  v_quote_number text:=pg_catalog.btrim(COALESCE(p_quote_number,''));
  v_supplier_reference text:=NULLIF(pg_catalog.btrim(COALESCE(p_supplier_reference,'')),'');
  v_payment_terms text:=NULLIF(pg_catalog.btrim(COALESCE(p_payment_terms,'')),'');
  v_notes text:=NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),'');
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to record supplier quotes';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization required';
  END IF;
  SELECT o.currency INTO v_currency FROM public.organizations o WHERE o.id=v_org;
  IF v_currency IS NULL OR v_currency !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='organization base currency is not configured';
  END IF;
  IF p_supplier_id IS NULL OR v_quote_number='' OR pg_catalog.char_length(v_quote_number)>80
     OR (v_supplier_reference IS NOT NULL AND pg_catalog.char_length(v_supplier_reference)>120)
     OR (v_payment_terms IS NOT NULL AND pg_catalog.char_length(v_payment_terms)>1000)
     OR (v_notes IS NOT NULL AND pg_catalog.char_length(v_notes)>2000)
     OR (p_delivery_days IS NOT NULL AND p_delivery_days NOT BETWEEN 0 AND 3650) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier quote header fields are invalid';
  END IF;
  IF p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid supplier quote idempotency key';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array'
     OR pg_catalog.jsonb_array_length(p_lines)<1 OR pg_catalog.jsonb_array_length(p_lines)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier quote must contain between 1 and 100 product lines';
  END IF;
  PERFORM 1 FROM public.suppliers s
   WHERE s.id=p_supplier_id AND s.organization_id=v_org AND s.status='active'
   FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active supplier is not available in this organization';
  END IF;

  v_fingerprint:=pg_catalog.md5(
    p_supplier_id::text||'|'||v_quote_number||'|'||COALESCE(v_supplier_reference,'')||'|'||
    COALESCE(p_valid_until::text,'')||'|'||COALESCE(p_delivery_days::text,'')||'|'||
    COALESCE(v_payment_terms,'')||'|'||COALESCE(v_notes,'')||'|'||p_lines::text
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':supplier-quote:'||p_idempotency_key,0)
  );
  SELECT q.* INTO v_existing
    FROM public.purchase_supplier_quotes q
   WHERE q.organization_id=v_org AND q.idempotency_key=p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier quote idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'supplier_quote',public.purchase_supplier_quote_detail(v_existing.id),
      'idempotent_replay',true
    );
  END IF;

  INSERT INTO public.purchase_supplier_quotes(
    organization_id,supplier_id,quote_number,supplier_reference,currency,valid_until,
    delivery_days,payment_terms,notes,idempotency_key,payload_fingerprint,created_by
  ) VALUES(
    v_org,p_supplier_id,v_quote_number,v_supplier_reference,v_currency,p_valid_until,
    p_delivery_days,v_payment_terms,v_notes,p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING id INTO v_quote_id;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    IF pg_catalog.jsonb_typeof(v_line)<>'object'
       OR pg_catalog.jsonb_typeof(v_line->'product_id')<>'string'
       OR pg_catalog.jsonb_typeof(v_line->'quantity')<>'number'
       OR pg_catalog.jsonb_typeof(v_line->'unit_cost')<>'number' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each quote line requires product_id, quantity and unit_cost';
    END IF;
    v_product_id:=(v_line->>'product_id')::uuid;
    v_quantity:=(v_line->>'quantity')::numeric;
    v_unit_cost:=(v_line->>'unit_cost')::numeric;
    IF v_quantity<=0 OR v_quantity>999999999999.999 OR pg_catalog.round(v_quantity,3)<>v_quantity
       OR v_unit_cost<0 OR v_unit_cost>9999999999999.99 OR pg_catalog.round(v_unit_cost,2)<>v_unit_cost THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='quoted quantity or unit cost is outside supported precision';
    END IF;
    IF EXISTS(
      SELECT 1 FROM public.purchase_supplier_quote_items i
       WHERE i.quote_id=v_quote_id AND i.product_id=v_product_id
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='duplicate product in supplier quote';
    END IF;
    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active'
     FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='quoted product is unavailable in the active organization';
    END IF;
    IF v_quantity*v_unit_cost>9999999999999.99 THEN
      RAISE EXCEPTION USING ERRCODE='22003',MESSAGE='quoted line total exceeds supported precision';
    END IF;
    v_line_total:=(v_quantity*v_unit_cost)::numeric(15,2);
    INSERT INTO public.purchase_supplier_quote_items(
      organization_id,quote_id,product_id,item_code_snapshot,product_name_snapshot,unit_snapshot,
      quantity_quoted,unit_cost,line_total
    ) VALUES(
      v_org,v_quote_id,v_product.id,v_product.item_code,v_product.name,v_product.unit,
      v_quantity,v_unit_cost,v_line_total
    );
    v_count:=v_count+1;
  END LOOP;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'supplier_quote.recorded','purchase_supplier_quote',v_quote_id,
    pg_catalog.jsonb_build_object('quote_number',v_quote_number,'supplier_id',p_supplier_id,
      'currency',v_currency,'line_count',v_count,'valid_until',p_valid_until,'delivery_days',p_delivery_days));
  RETURN pg_catalog.jsonb_build_object(
    'supplier_quote',public.purchase_supplier_quote_detail(v_quote_id),
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_purchase_supplier_quote(uuid,text,text,date,integer,text,text,jsonb,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_supplier_quote(uuid,text,text,date,integer,text,text,jsonb,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.award_purchase_supplier_quote(
  p_quote_id uuid,
  p_warehouse_id uuid,
  p_notes text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_currency text;
  v_quote public.purchase_supplier_quotes%ROWTYPE;
  v_lines jsonb;
  v_order_result jsonb;
  v_po_id uuid;
  v_notes text;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to award supplier quotes';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization required';
  END IF;
  SELECT q.* INTO v_quote
    FROM public.purchase_supplier_quotes q
   WHERE q.id=p_quote_id AND q.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier quote is not available in this organization';
  END IF;
  IF v_quote.purchase_order_id IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'supplier_quote',public.purchase_supplier_quote_detail(v_quote.id),
      'purchase_order',public.purchase_order_detail(v_quote.purchase_order_id),
      'idempotent_replay',true
    );
  END IF;
  IF v_quote.status<>'received' OR (v_quote.valid_until IS NOT NULL AND v_quote.valid_until<current_date) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a current, unawarded supplier quote can be converted to a purchase order';
  END IF;
  SELECT o.currency INTO v_currency FROM public.organizations o WHERE o.id=v_org;
  IF v_quote.currency IS DISTINCT FROM v_currency THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier quote currency no longer matches organization base currency';
  END IF;
  IF p_warehouse_id IS NULL OR (p_notes IS NOT NULL AND pg_catalog.char_length(pg_catalog.btrim(p_notes))>1900) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='purchase order destination or notes are invalid';
  END IF;
  SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'product_id',i.product_id,'quantity',i.quantity_quoted,'unit_cost',i.unit_cost
  ) ORDER BY i.product_name_snapshot,i.item_code_snapshot,i.id)
  INTO v_lines
  FROM public.purchase_supplier_quote_items i
  WHERE i.organization_id=v_org AND i.quote_id=v_quote.id;
  IF v_lines IS NULL OR pg_catalog.jsonb_array_length(v_lines)=0 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier quote has no product lines';
  END IF;
  v_notes:=pg_catalog.left(
    pg_catalog.concat_ws(E'\n','مصدر أمر الشراء: عرض المورد '||v_quote.quote_number,
      NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),'')),
    2000
  );
  v_order_result:=public.create_purchase_order(
    v_quote.supplier_id,p_warehouse_id,v_lines,v_notes,
    'supplier-quote-'||pg_catalog.replace(v_quote.id::text,'-','')
  );
  v_po_id:=(v_order_result#>>'{purchase_order,id}')::uuid;
  UPDATE public.purchase_supplier_quotes
     SET status='awarded',purchase_order_id=v_po_id,updated_at=now()
   WHERE id=v_quote.id AND organization_id=v_org;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'supplier_quote.awarded','purchase_supplier_quote',v_quote.id,
    pg_catalog.jsonb_build_object('status','received','purchase_order_id',NULL),
    pg_catalog.jsonb_build_object('status','awarded','purchase_order_id',v_po_id));
  RETURN pg_catalog.jsonb_build_object(
    'supplier_quote',public.purchase_supplier_quote_detail(v_quote.id),
    'purchase_order',public.purchase_order_detail(v_po_id),
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.award_purchase_supplier_quote(uuid,uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.award_purchase_supplier_quote(uuid,uuid,text) TO authenticated;
COMMENT ON TABLE public.purchase_supplier_quotes IS
  'Manager-only supplier offers entered in the organization base currency, with validity, delivery and payment terms; award creates one canonical purchase order.';
COMMENT ON FUNCTION public.award_purchase_supplier_quote(uuid,uuid,text) IS
  'Atomically converts a current same-tenant supplier quote into the existing idempotent draft purchase order; it does not submit the PO, receive stock or post a journal.';

-- SOURCE: 20261105232000_supplier_return_processing.sql
CREATE SEQUENCE IF NOT EXISTS public.purchase_supplier_return_number_seq;
CREATE TABLE public.purchase_supplier_returns (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  source_receipt_id uuid NOT NULL REFERENCES public.purchase_receipts(id) ON DELETE RESTRICT,
  purchase_order_id uuid NOT NULL REFERENCES public.purchase_orders(id) ON DELETE RESTRICT,
  supplier_id uuid NOT NULL REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  return_number text NOT NULL,
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','posted')),
  reason text NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(reason)) BETWEEN 3 AND 1000),
  notes text,
  total_cost numeric(15,2),
  idempotency_key text NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  posted_by uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  posted_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,return_number),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,id),
  CHECK ((status='posted' AND posted_by IS NOT NULL AND posted_at IS NOT NULL)
      OR (status='draft' AND posted_by IS NULL AND posted_at IS NULL)),
  CHECK (notes IS NULL OR pg_catalog.char_length(notes)<=2000)
);
GRANT ALL ON TABLE public."purchase_supplier_returns" TO service_role;
CREATE TABLE public.purchase_supplier_return_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  return_id uuid NOT NULL REFERENCES public.purchase_supplier_returns(id) ON DELETE RESTRICT,
  source_receipt_item_id uuid NOT NULL REFERENCES public.purchase_receipt_items(id) ON DELETE RESTRICT,
  purchase_order_item_id uuid NOT NULL REFERENCES public.purchase_order_items(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  item_code_snapshot text NOT NULL,
  product_name_snapshot text NOT NULL,
  unit_snapshot text,
  source_received_quantity numeric(15,3) NOT NULL CHECK (source_received_quantity>0),
  quantity_returned numeric(15,3) NOT NULL CHECK (quantity_returned>0),
  unit_cost numeric(15,2),
  line_total numeric(15,2),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (return_id,source_receipt_item_id),
  FOREIGN KEY (organization_id,return_id)
    REFERENCES public.purchase_supplier_returns(organization_id,id) ON DELETE RESTRICT,
  CHECK (quantity_returned<=source_received_quantity),
  CHECK (unit_cost IS NULL OR (unit_cost>=0 AND pg_catalog.round(unit_cost,2)=unit_cost)),
  CHECK (line_total IS NULL OR (line_total>=0 AND pg_catalog.round(line_total,2)=line_total))
);
GRANT ALL ON TABLE public."purchase_supplier_return_items" TO service_role;
CREATE INDEX purchase_supplier_returns_inbox_idx
  ON public.purchase_supplier_returns(organization_id,status,created_at DESC,id DESC);
CREATE INDEX purchase_supplier_return_items_source_idx
  ON public.purchase_supplier_return_items(organization_id,source_receipt_item_id,return_id);
ALTER TABLE public.purchase_supplier_returns ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_return_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.purchase_supplier_returns,public.purchase_supplier_return_items FROM PUBLIC,anon,authenticated;
GRANT ALL ON TABLE public.purchase_supplier_returns,public.purchase_supplier_return_items TO service_role;
REVOKE ALL ON SEQUENCE public.purchase_supplier_return_number_seq FROM PUBLIC,anon,authenticated;
GRANT USAGE,SELECT,UPDATE ON SEQUENCE public.purchase_supplier_return_number_seq TO service_role;
CREATE OR REPLACE FUNCTION public.purchase_supplier_return_detail(p_return_id uuid)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'id',r.id,
    'return_number',r.return_number,
    'source_receipt_id',r.source_receipt_id,
    'source_receipt_number',pr.receipt_number,
    'purchase_order_id',r.purchase_order_id,
    'purchase_order_number',po.purchase_order_number,
    'supplier_id',r.supplier_id,
    'supplier_name',s.name,
    'warehouse_id',r.warehouse_id,
    'warehouse_name',w.name,
    'currency',r.currency,
    'status',r.status,
    'reason',r.reason,
    'notes',r.notes,
    'total_cost',r.total_cost,
    'created_at',r.created_at,
    'posted_at',r.posted_at,
    'posted_by',r.posted_by,
    'items',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',i.id,
        'source_receipt_item_id',i.source_receipt_item_id,
        'product_id',i.product_id,
        'item_code',i.item_code_snapshot,
        'product_name',i.product_name_snapshot,
        'unit',i.unit_snapshot,
        'source_received_quantity',i.source_received_quantity,
        'quantity_returned',i.quantity_returned,
        'unit_cost',i.unit_cost,
        'line_total',i.line_total
      ) ORDER BY i.product_name_snapshot,i.item_code_snapshot,i.id)
      FROM public.purchase_supplier_return_items i
      WHERE i.organization_id=r.organization_id AND i.return_id=r.id
    ),'[]'::jsonb)
  )
  FROM public.purchase_supplier_returns r
  JOIN public.purchase_receipts pr ON pr.id=r.source_receipt_id AND pr.organization_id=r.organization_id
  JOIN public.purchase_orders po ON po.id=r.purchase_order_id AND po.organization_id=r.organization_id
  JOIN public.suppliers s ON s.id=r.supplier_id AND s.organization_id=r.organization_id
  JOIN public.warehouses w ON w.id=r.warehouse_id AND w.organization_id=r.organization_id
  WHERE r.id=p_return_id;
$function$;
REVOKE ALL ON FUNCTION public.purchase_supplier_return_detail(uuid) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_returns()
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_org uuid;
  v_receipts jsonb;
  v_returns jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required for supplier returns';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization required for supplier returns';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',listed.id,
    'receipt_number',listed.receipt_number,
    'purchase_order_id',listed.purchase_order_id,
    'purchase_order_number',listed.purchase_order_number,
    'supplier_id',listed.supplier_id,
    'supplier_name',listed.supplier_name,
    'warehouse_id',listed.warehouse_id,
    'warehouse_name',listed.warehouse_name,
    'received_at',listed.received_at,
    'currency',listed.currency,
    'items',listed.items
  ) ORDER BY listed.received_at DESC,listed.id DESC),'[]'::jsonb)
  INTO v_receipts
  FROM (
    SELECT
      r.id,r.receipt_number,r.purchase_order_id,po.purchase_order_number,
      po.supplier_id,s.name AS supplier_name,r.warehouse_id,w.name AS warehouse_name,
      r.received_at,o.currency,
      COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
          'receipt_item_id',x.receipt_item_id,
          'product_id',x.product_id,
          'item_code',x.item_code,
          'product_name',x.product_name,
          'unit',x.unit,
          'quantity_received',x.quantity_received,
          'already_returned',x.already_returned,
          'remaining_quantity',x.remaining_quantity,
          'unit_cost',x.unit_cost,
          'line_total',x.line_total
        ) ORDER BY x.product_name,x.item_code,x.receipt_item_id)
        FROM (
          SELECT
            pri.id AS receipt_item_id,pri.product_id,poi.item_code_snapshot AS item_code,
            poi.product_name_snapshot AS product_name,poi.unit_snapshot AS unit,
            pri.quantity_received,
            COALESCE(returned.returned_quantity,0)::numeric(15,3) AS already_returned,
            (pri.quantity_received-COALESCE(returned.returned_quantity,0))::numeric(15,3) AS remaining_quantity,
            pri.unit_cost,pri.line_total
          FROM public.purchase_receipt_items pri
          JOIN public.purchase_order_items poi
            ON poi.id=pri.purchase_order_item_id AND poi.organization_id=pri.organization_id
          LEFT JOIN LATERAL (
            SELECT pg_catalog.sum(ri.quantity_returned)::numeric(15,3) AS returned_quantity
            FROM public.purchase_supplier_return_items ri
            JOIN public.purchase_supplier_returns sr
              ON sr.id=ri.return_id AND sr.organization_id=ri.organization_id
            WHERE ri.organization_id=v_org AND ri.source_receipt_item_id=pri.id AND sr.status='posted'
          ) returned ON true
          WHERE pri.organization_id=v_org AND pri.receipt_id=r.id
            AND pri.quantity_received>COALESCE(returned.returned_quantity,0)
        ) x
      ),'[]'::jsonb) AS items
    FROM public.purchase_receipts r
    JOIN public.purchase_orders po ON po.id=r.purchase_order_id AND po.organization_id=r.organization_id
    JOIN public.suppliers s ON s.id=po.supplier_id AND s.organization_id=po.organization_id
    JOIN public.warehouses w ON w.id=r.warehouse_id AND w.organization_id=r.organization_id
    JOIN public.organizations o ON o.id=r.organization_id
    WHERE r.organization_id=v_org
      AND EXISTS (
        SELECT 1
        FROM public.purchase_receipt_items pri
        WHERE pri.organization_id=v_org AND pri.receipt_id=r.id
          AND pri.quantity_received>COALESCE((
            SELECT pg_catalog.sum(ri.quantity_returned)
            FROM public.purchase_supplier_return_items ri
            JOIN public.purchase_supplier_returns sr
              ON sr.id=ri.return_id AND sr.organization_id=ri.organization_id
            WHERE ri.organization_id=v_org AND ri.source_receipt_item_id=pri.id AND sr.status='posted'
          ),0)
      )
    ORDER BY r.received_at DESC,r.id DESC
    LIMIT 100
  ) listed;

  SELECT COALESCE(pg_catalog.jsonb_agg(public.purchase_supplier_return_detail(r.id)
    ORDER BY r.created_at DESC,r.id DESC),'[]'::jsonb)
    INTO v_returns
  FROM (
    SELECT id,created_at
      FROM public.purchase_supplier_returns
     WHERE organization_id=v_org
     ORDER BY created_at DESC,id DESC
     LIMIT 100
  ) r;

  RETURN pg_catalog.jsonb_build_object('receipts',v_receipts,'returns',v_returns);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_returns() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_returns() TO authenticated;
CREATE OR REPLACE FUNCTION public.create_purchase_supplier_return(
  p_receipt_id uuid,
  p_lines jsonb,
  p_reason text,
  p_notes text,
  p_idempotency_key text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_currency text;
  v_receipt public.purchase_receipts%ROWTYPE;
  v_po public.purchase_orders%ROWTYPE;
  v_line jsonb;
  v_item public.purchase_receipt_items%ROWTYPE;
  v_product public.products%ROWTYPE;
  v_item_id uuid;
  v_qty numeric;
  v_returned numeric(15,3);
  v_line_total numeric;
  v_total numeric:=0;
  v_costs_complete boolean:=true;
  v_count integer:=0;
  v_return_id uuid;
  v_return_number text;
  v_fingerprint text;
  v_existing public.purchase_supplier_returns%ROWTYPE;
  v_reason text:=pg_catalog.btrim(COALESCE(p_reason,''));
  v_notes text:=NULLIF(pg_catalog.btrim(COALESCE(p_notes,'')),'');
  v_seen uuid[]:=ARRAY[]::uuid[];
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to create supplier returns';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization required';
  END IF;
  IF p_receipt_id IS NULL OR pg_catalog.char_length(v_reason)<3 OR pg_catalog.char_length(v_reason)>1000
     OR (v_notes IS NOT NULL AND pg_catalog.char_length(v_notes)>2000)
     OR p_idempotency_key IS NULL OR p_idempotency_key !~ '^[A-Za-z0-9_-]{16,128}$'
     OR p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array'
     OR pg_catalog.jsonb_array_length(p_lines)<1 OR pg_catalog.jsonb_array_length(p_lines)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier return header or line payload is invalid';
  END IF;
  v_fingerprint:=pg_catalog.md5(p_receipt_id::text||'|'||v_reason||'|'||COALESCE(v_notes,'')||'|'||p_lines::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':supplier-return:'||p_idempotency_key,0)
  );
  SELECT r.* INTO v_existing
    FROM public.purchase_supplier_returns r
   WHERE r.organization_id=v_org AND r.idempotency_key=p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier return idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'supplier_return',public.purchase_supplier_return_detail(v_existing.id),
      'idempotent_replay',true
    );
  END IF;

  SELECT * INTO v_receipt
    FROM public.purchase_receipts
   WHERE id=p_receipt_id AND organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='source purchase receipt is not available in this organization';
  END IF;
  SELECT * INTO v_po
    FROM public.purchase_orders
   WHERE id=v_receipt.purchase_order_id AND organization_id=v_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='source purchase order is not available in this organization';
  END IF;
  SELECT o.currency INTO v_currency FROM public.organizations o WHERE o.id=v_org;
  IF v_currency IS NULL OR v_currency !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='organization base currency is not configured';
  END IF;

  INSERT INTO public.purchase_supplier_returns(
    organization_id,source_receipt_id,purchase_order_id,supplier_id,warehouse_id,
    return_number,currency,status,reason,notes,idempotency_key,payload_fingerprint,created_by
  ) VALUES(
    v_org,v_receipt.id,v_po.id,v_po.supplier_id,v_receipt.warehouse_id,
    'SR-'||pg_catalog.to_char(pg_catalog.now(),'YYYYMMDD')||'-'||
      pg_catalog.lpad(pg_catalog.nextval('public.purchase_supplier_return_number_seq'::regclass)::text,6,'0'),
    v_currency,'draft',v_reason,v_notes,p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING id,return_number INTO v_return_id,v_return_number;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    IF pg_catalog.jsonb_typeof(v_line)<>'object'
       OR pg_catalog.jsonb_typeof(v_line->'receipt_item_id')<>'string'
       OR pg_catalog.jsonb_typeof(v_line->'quantity')<>'number' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each supplier return line requires receipt_item_id and numeric quantity';
    END IF;
    v_item_id:=(v_line->>'receipt_item_id')::uuid;
    v_qty:=(v_line->>'quantity')::numeric;
    IF v_qty<=0 OR v_qty>999999999999.999 OR pg_catalog.round(v_qty,3)<>v_qty THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier return quantity must be positive with at most three decimals';
    END IF;
    IF v_item_id=ANY(v_seen) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='duplicate purchase receipt item in supplier return';
    END IF;
    v_seen:=pg_catalog.array_append(v_seen,v_item_id);

    SELECT pri.* INTO v_item
      FROM public.purchase_receipt_items pri
     WHERE pri.id=v_item_id AND pri.receipt_id=v_receipt.id AND pri.organization_id=v_org
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier return line is not part of the selected source receipt';
    END IF;
    SELECT COALESCE(pg_catalog.sum(ri.quantity_returned),0)::numeric(15,3) INTO v_returned
      FROM public.purchase_supplier_return_items ri
      JOIN public.purchase_supplier_returns sr
        ON sr.id=ri.return_id AND sr.organization_id=ri.organization_id
     WHERE ri.organization_id=v_org AND ri.source_receipt_item_id=v_item.id AND sr.status='posted';
    IF v_qty>v_item.quantity_received-v_returned THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier return quantity exceeds the receipt quantity still returnable';
    END IF;
    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id=v_item.product_id AND p.organization_id=v_org;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='source product is not available in this organization';
    END IF;
    IF v_item.unit_cost IS NULL THEN
      v_costs_complete:=false;
      v_line_total:=NULL;
    ELSE
      IF v_qty*v_item.unit_cost>9999999999999.99 THEN
        RAISE EXCEPTION USING ERRCODE='22003',MESSAGE='supplier return line cost exceeds supported precision';
      END IF;
      v_line_total:=(v_qty*v_item.unit_cost)::numeric(15,2);
      v_total:=v_total+v_line_total;
      IF v_total>9999999999999.99 THEN
        RAISE EXCEPTION USING ERRCODE='22003',MESSAGE='supplier return total exceeds supported precision';
      END IF;
    END IF;
    INSERT INTO public.purchase_supplier_return_items(
      organization_id,return_id,source_receipt_item_id,purchase_order_item_id,product_id,
      item_code_snapshot,product_name_snapshot,unit_snapshot,source_received_quantity,
      quantity_returned,unit_cost,line_total
    ) VALUES(
      v_org,v_return_id,v_item.id,v_item.purchase_order_item_id,v_item.product_id,
      v_product.item_code,v_product.name,v_product.unit,v_item.quantity_received,
      v_qty,v_item.unit_cost,v_line_total
    );
    v_count:=v_count+1;
  END LOOP;

  UPDATE public.purchase_supplier_returns
     SET total_cost=CASE WHEN v_costs_complete THEN v_total ELSE NULL END,updated_at=now()
   WHERE id=v_return_id AND organization_id=v_org;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'supplier_return.created','purchase_supplier_return',v_return_id,
    pg_catalog.jsonb_build_object('return_number',v_return_number,'source_receipt_id',v_receipt.id,
      'purchase_order_id',v_po.id,'supplier_id',v_po.supplier_id,'warehouse_id',v_receipt.warehouse_id,
      'line_count',v_count,'total_cost',CASE WHEN v_costs_complete THEN v_total ELSE NULL END,
      'currency',v_currency,'reason',v_reason));
  RETURN pg_catalog.jsonb_build_object(
    'supplier_return',public.purchase_supplier_return_detail(v_return_id),
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.create_purchase_supplier_return(uuid,jsonb,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_purchase_supplier_return(uuid,jsonb,text,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.post_purchase_supplier_return(p_return_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_return public.purchase_supplier_returns%ROWTYPE;
  v_source_receipt public.purchase_receipts%ROWTYPE;
  v_item public.purchase_supplier_return_items%ROWTYPE;
  v_source_item public.purchase_receipt_items%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_returned numeric(15,3);
  v_new_available numeric(15,3);
  v_total_lines integer:=0;
  v_posting_task uuid;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required to post supplier returns';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  SELECT r.* INTO v_return
    FROM public.purchase_supplier_returns r
   WHERE r.id=p_return_id AND r.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier return is not available in this organization';
  END IF;
  IF v_return.status='posted' THEN
    RETURN pg_catalog.jsonb_build_object(
      'supplier_return',public.purchase_supplier_return_detail(v_return.id),
      'idempotent_replay',true
    );
  END IF;
  SELECT pr.* INTO v_source_receipt
    FROM public.purchase_receipts pr
   WHERE pr.id=v_return.source_receipt_id AND pr.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='source purchase receipt is not available in this organization';
  END IF;

  FOR v_item IN
    SELECT i.* FROM public.purchase_supplier_return_items i
     WHERE i.organization_id=v_org AND i.return_id=v_return.id
     ORDER BY i.product_id,i.source_receipt_item_id
     FOR UPDATE
  LOOP
    SELECT pri.* INTO v_source_item
      FROM public.purchase_receipt_items pri
     WHERE pri.id=v_item.source_receipt_item_id
       AND pri.receipt_id=v_return.source_receipt_id
       AND pri.organization_id=v_org
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier return source receipt line is unavailable';
    END IF;
    SELECT COALESCE(pg_catalog.sum(ri.quantity_returned),0)::numeric(15,3)
      INTO v_returned
      FROM public.purchase_supplier_return_items ri
      JOIN public.purchase_supplier_returns sr
        ON sr.id=ri.return_id AND sr.organization_id=ri.organization_id
     WHERE ri.organization_id=v_org AND ri.source_receipt_item_id=v_source_item.id AND sr.status='posted';
    IF v_item.quantity_returned>v_source_item.quantity_received-v_returned THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier return exceeds the remaining quantity on its source receipt line';
    END IF;

    SELECT ib.* INTO v_balance
      FROM public.inventory_balances ib
     WHERE ib.product_id=v_item.product_id AND ib.warehouse_id=v_return.warehouse_id
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='no current inventory balance exists for supplier return';
    END IF;
    IF v_balance.quantity_available<v_item.quantity_returned THEN
      RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='available stock is insufficient; reserved stock cannot be returned';
    END IF;
    UPDATE public.inventory_balances
       SET quantity_on_hand=quantity_on_hand-v_item.quantity_returned,
           last_movement_at=now(),updated_at=now()
     WHERE id=v_balance.id
     RETURNING quantity_available INTO v_new_available;
    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,balance_after,
      reference_type,reference_id,reason,created_by
    ) VALUES(
      v_item.product_id,v_return.warehouse_id,'supplier_return',-v_item.quantity_returned,
      v_new_available,'purchase_supplier_return',v_return.id,
      'مرتجع مورد '||v_return.return_number||' — إيصال '||
        (SELECT pr.receipt_number FROM public.purchase_receipts pr WHERE pr.id=v_return.source_receipt_id),
      v_actor
    );
    v_total_lines:=v_total_lines+1;
  END LOOP;

  UPDATE public.purchase_supplier_returns
     SET status='posted',posted_by=v_actor,posted_at=now(),updated_at=now()
   WHERE id=v_return.id AND organization_id=v_org;

  IF v_return.total_cost IS NULL THEN
    v_posting_task:=public.upsert_operational_task(
      v_org,
      'مراجعة تكلفة مرتجع المورد '||v_return.return_number,
      'نُفذ مرتجع مخزون فعلي من إيصال مصدره، لكن تكلفة المصدر غير مكتملة. طابق مستند المورد الأصلي قبل اعتماد أي إشعار دائن أو قيد.',
      'purchasing','high','supplier_return_cost_review',
      'supplier-return-cost-review:'||v_return.id::text,
      'purchase_supplier_returns',v_return.id,NULL,
      pg_catalog.jsonb_build_object('return_number',v_return.return_number,'source_receipt_id',v_return.source_receipt_id,
        'supplier_id',v_return.supplier_id,'requires_source_cost',true),false
    );
  ELSE
    v_posting_task:=public.upsert_operational_task(
      v_org,
      'مراجعة الإشعار الدائن لمرتجع المورد '||v_return.return_number,
      'سُجل مرتجع مخزون فعلي بتكلفة مصدرية محفوظة. على المحاسب مطابقة إشعار المورد الدائن والمراجعة ثم استخدام مسار القيود المعتمد؛ لا يوجد قيد تلقائي.',
      'accountant','medium','supplier_return_credit_review',
      'supplier-return-credit:'||v_return.id::text,
      'purchase_supplier_returns',v_return.id,NULL,
      pg_catalog.jsonb_build_object('return_number',v_return.return_number,'source_receipt_id',v_return.source_receipt_id,
        'supplier_id',v_return.supplier_id,'source_amount',v_return.total_cost,
        'source_currency',v_return.currency,'requires_supplier_credit_note',true),false
    );
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'supplier_return.posted','purchase_supplier_return',v_return.id,
    pg_catalog.jsonb_build_object('status','draft'),
    pg_catalog.jsonb_build_object('status','posted','return_number',v_return.return_number,
      'source_receipt_id',v_return.source_receipt_id,'supplier_id',v_return.supplier_id,
      'warehouse_id',v_return.warehouse_id,'currency',v_return.currency,
      'total_cost',v_return.total_cost,'movement_lines',v_total_lines,'finance_task_id',v_posting_task));
  RETURN pg_catalog.jsonb_build_object(
    'supplier_return',public.purchase_supplier_return_detail(v_return.id),
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.post_purchase_supplier_return(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.post_purchase_supplier_return(uuid) TO authenticated;
COMMENT ON TABLE public.purchase_supplier_returns IS
  'Tenant-scoped supplier return documents linked to original physical purchase receipts; posted returns atomically reduce unreserved stock and require separate accounting credit-note review.';
COMMENT ON FUNCTION public.post_purchase_supplier_return(uuid) IS
  'Posts one draft supplier return against its original receipt, revalidates aggregate returnable quantity under source locks, rejects reserved/unavailable stock, writes negative supplier_return movements and creates a finance follow-up task without posting a journal.';

-- SOURCE: 20261105233000_supplier_credit_note_matching.sql
ALTER TABLE public.accounting_journal_entries
  DROP CONSTRAINT IF EXISTS accounting_journal_entries_source_type_check;
ALTER TABLE public.accounting_journal_entries
  ADD CONSTRAINT accounting_journal_entries_source_type_check
  CHECK (source_type IN (
    'manual','adjustment','invoice','payment','cash_expense',
    'purchase_receipt','purchase_supplier_credit_note','onyx_import'
  ));
CREATE TABLE public.purchase_supplier_credit_notes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  supplier_return_id uuid NOT NULL,
  supplier_id uuid NOT NULL REFERENCES public.suppliers(id) ON DELETE RESTRICT,
  supplier_credit_note_number text NOT NULL,
  issued_on date NOT NULL,
  actual_amount numeric(18,2) NOT NULL CHECK (actual_amount > 0 AND actual_amount < 10000000000000000),
  source_amount numeric(18,2) NOT NULL CHECK (source_amount > 0 AND source_amount < 10000000000000000),
  variance_amount numeric(18,2) NOT NULL,
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  status text NOT NULL CHECK (status IN (
    'exact_match','variance_pending','variance_approved','variance_rejected','journal_draft_created'
  )),
  variance_review_reason text,
  variance_reviewed_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  variance_reviewed_at timestamptz,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,supplier_id,supplier_credit_note_number),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,id),
  FOREIGN KEY (organization_id,supplier_return_id)
    REFERENCES public.purchase_supplier_returns(organization_id,id) ON DELETE RESTRICT,
  CHECK (pg_catalog.char_length(pg_catalog.btrim(supplier_credit_note_number)) BETWEEN 1 AND 80),
  CHECK (variance_amount = actual_amount - source_amount),
  CHECK (
    (status IN ('exact_match','journal_draft_created') AND variance_amount = 0)
    OR (status IN ('variance_pending','variance_approved','variance_rejected','journal_draft_created') AND variance_amount <> 0)
  ),
  CHECK (
    (status IN ('variance_approved','variance_rejected') AND variance_reviewed_by_profile_id IS NOT NULL
      AND variance_reviewed_at IS NOT NULL AND pg_catalog.char_length(pg_catalog.btrim(COALESCE(variance_review_reason,''))) BETWEEN 3 AND 500)
    OR (status NOT IN ('variance_approved','variance_rejected') AND variance_reviewed_by_profile_id IS NULL
      AND variance_reviewed_at IS NULL AND variance_review_reason IS NULL)
    OR (status='journal_draft_created' AND variance_amount<>0 AND variance_reviewed_by_profile_id IS NOT NULL
      AND variance_reviewed_at IS NOT NULL AND pg_catalog.char_length(pg_catalog.btrim(COALESCE(variance_review_reason,''))) BETWEEN 3 AND 500)
  )
);
GRANT ALL ON TABLE public."purchase_supplier_credit_notes" TO service_role;
CREATE TABLE public.purchase_supplier_credit_note_review_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  credit_note_id uuid NOT NULL,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN (
    'recorded_exact_match','recorded_variance_pending','variance_approved',
    'variance_rejected','journal_draft_created'
  )),
  reason text,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,credit_note_id)
    REFERENCES public.purchase_supplier_credit_notes(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."purchase_supplier_credit_note_review_events" TO service_role;
CREATE TABLE public.purchase_supplier_credit_note_accounting_drafts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  credit_note_id uuid NOT NULL,
  supplier_return_id uuid NOT NULL,
  source_receipt_id uuid NOT NULL REFERENCES public.purchase_receipts(id) ON DELETE RESTRICT,
  source_journal_entry_id uuid NOT NULL,
  journal_entry_id uuid NOT NULL,
  inventory_account_id uuid NOT NULL,
  payable_account_id uuid NOT NULL,
  variance_account_id uuid,
  source_amount numeric(18,2) NOT NULL CHECK (source_amount > 0),
  actual_amount numeric(18,2) NOT NULL CHECK (actual_amount > 0),
  variance_amount numeric(18,2) NOT NULL,
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,credit_note_id)
    REFERENCES public.purchase_supplier_credit_notes(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,supplier_return_id)
    REFERENCES public.purchase_supplier_returns(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,source_journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,inventory_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,payable_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,variance_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  UNIQUE (organization_id,credit_note_id),
  UNIQUE (organization_id,journal_entry_id),
  UNIQUE (organization_id,idempotency_key),
  CHECK (inventory_account_id <> payable_account_id),
  CHECK (variance_amount = actual_amount - source_amount),
  CHECK ((variance_amount = 0 AND variance_account_id IS NULL)
      OR (variance_amount <> 0 AND variance_account_id IS NOT NULL))
);
GRANT ALL ON TABLE public."purchase_supplier_credit_note_accounting_drafts" TO service_role;
CREATE INDEX purchase_supplier_credit_notes_status_idx
  ON public.purchase_supplier_credit_notes(organization_id,status,created_at DESC,id DESC);
CREATE UNIQUE INDEX purchase_supplier_credit_notes_one_active_per_return_idx
  ON public.purchase_supplier_credit_notes(organization_id,supplier_return_id)
  WHERE status IN ('exact_match','variance_pending','variance_approved','journal_draft_created');
CREATE INDEX purchase_supplier_credit_note_reviews_history_idx
  ON public.purchase_supplier_credit_note_review_events(organization_id,credit_note_id,created_at,id);
CREATE INDEX purchase_supplier_credit_note_drafts_return_idx
  ON public.purchase_supplier_credit_note_accounting_drafts(organization_id,supplier_return_id,created_at DESC);
ALTER TABLE public.purchase_supplier_credit_notes ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_credit_note_review_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_credit_note_accounting_drafts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.purchase_supplier_credit_notes,
  public.purchase_supplier_credit_note_review_events,
  public.purchase_supplier_credit_note_accounting_drafts FROM PUBLIC,anon,authenticated;
GRANT ALL ON TABLE public.purchase_supplier_credit_notes,
  public.purchase_supplier_credit_note_review_events,
  public.purchase_supplier_credit_note_accounting_drafts TO service_role;
CREATE OR REPLACE FUNCTION public.guard_purchase_supplier_credit_note_source()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  IF ROW(
    OLD.organization_id,OLD.supplier_return_id,OLD.supplier_id,OLD.supplier_credit_note_number,
    OLD.issued_on,OLD.actual_amount,OLD.source_amount,OLD.variance_amount,OLD.currency,
    OLD.idempotency_key,OLD.payload_fingerprint,OLD.created_by_profile_id,OLD.created_at
  ) IS DISTINCT FROM ROW(
    NEW.organization_id,NEW.supplier_return_id,NEW.supplier_id,NEW.supplier_credit_note_number,
    NEW.issued_on,NEW.actual_amount,NEW.source_amount,NEW.variance_amount,NEW.currency,
    NEW.idempotency_key,NEW.payload_fingerprint,NEW.created_by_profile_id,NEW.created_at
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier credit note source evidence is immutable';
  END IF;
  IF OLD.status='journal_draft_created' AND NEW.status IS DISTINCT FROM OLD.status THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier credit note with a journal draft cannot change review state';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE TRIGGER purchase_supplier_credit_note_source_guard
  BEFORE UPDATE ON public.purchase_supplier_credit_notes
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_credit_note_source();
CREATE OR REPLACE FUNCTION public.guard_purchase_supplier_credit_note_review_event()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier credit note review history is append-only';
END;
$function$;
CREATE TRIGGER purchase_supplier_credit_note_review_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_credit_note_review_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_credit_note_review_event();
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_credit_note_workspace()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_accounts jsonb;
  v_returns jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for supplier credit note matching';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',a.id,'code',a.code,'name',a.name,'account_type',a.account_type,'is_active',a.is_active
  ) ORDER BY a.code),'[]'::jsonb)
  INTO v_accounts
  FROM public.accounting_accounts a
  WHERE a.organization_id=v_org AND a.is_active
    AND a.account_type IN ('asset','liability','expense','revenue');

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.to_jsonb(q) ORDER BY q.posted_at DESC,q.return_id DESC),'[]'::jsonb)
    INTO v_returns
  FROM (
    SELECT
      sr.id AS return_id,
      sr.return_number,
      sr.source_receipt_id,
      pr.receipt_number AS source_receipt_number,
      po.purchase_order_number,
      sr.supplier_id,
      s.name AS supplier_name,
      sr.posted_at,
      sr.total_cost AS source_amount,
      sr.currency,
      note.id AS credit_note_id,
      note.supplier_credit_note_number,
      note.issued_on AS credit_note_issued_on,
      note.actual_amount,
      note.variance_amount,
      note.status AS credit_note_status,
      note.variance_review_reason,
      COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
          'credit_note_number',history_note.supplier_credit_note_number,
          'action',review_event.action,
          'reason',review_event.reason,
          'created_at',review_event.created_at
        ) ORDER BY review_event.created_at,review_event.id)
        FROM public.purchase_supplier_credit_notes history_note
        JOIN public.purchase_supplier_credit_note_review_events review_event
          ON review_event.organization_id=history_note.organization_id
         AND review_event.credit_note_id=history_note.id
        WHERE history_note.organization_id=sr.organization_id
          AND history_note.supplier_return_id=sr.id
      ),'[]'::jsonb) AS credit_note_history,
      source_journal.id AS source_journal_entry_id,
      source_journal.entry_number::text AS source_journal_entry_number,
      source_journal.status AS source_journal_status,
      receipt_posting.inventory_account_id,
      receipt_posting.payable_account_id,
      draft.journal_entry_id,
      draft_journal.entry_number::text AS journal_entry_number,
      draft_journal.status AS journal_status,
      draft.variance_account_id
    FROM public.purchase_supplier_returns sr
    JOIN public.purchase_receipts pr
      ON pr.id=sr.source_receipt_id AND pr.organization_id=sr.organization_id
    JOIN public.purchase_orders po
      ON po.id=sr.purchase_order_id AND po.organization_id=sr.organization_id
    JOIN public.suppliers s
      ON s.id=sr.supplier_id AND s.organization_id=sr.organization_id
    LEFT JOIN LATERAL (
      SELECT n.*
        FROM public.purchase_supplier_credit_notes n
       WHERE n.organization_id=sr.organization_id AND n.supplier_return_id=sr.id
         AND n.status<>'variance_rejected'
       ORDER BY n.created_at DESC,n.id DESC
       LIMIT 1
    ) note ON true
    LEFT JOIN public.purchase_receipt_accounting_postings receipt_posting
      ON receipt_posting.organization_id=sr.organization_id AND receipt_posting.receipt_id=sr.source_receipt_id
    LEFT JOIN public.accounting_journal_entries source_journal
      ON source_journal.organization_id=receipt_posting.organization_id
     AND source_journal.id=receipt_posting.journal_entry_id
    LEFT JOIN public.purchase_supplier_credit_note_accounting_drafts draft
      ON draft.organization_id=sr.organization_id AND draft.credit_note_id=note.id
    LEFT JOIN public.accounting_journal_entries draft_journal
      ON draft_journal.organization_id=draft.organization_id AND draft_journal.id=draft.journal_entry_id
    WHERE sr.organization_id=v_org AND sr.status='posted'
    ORDER BY sr.posted_at DESC,sr.id DESC
    LIMIT 100
  ) q;

  RETURN pg_catalog.jsonb_build_object('accounts',v_accounts,'returns',v_returns);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_credit_note_workspace() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_credit_note_workspace() TO authenticated;
CREATE OR REPLACE FUNCTION public.record_purchase_supplier_credit_note(
  p_return_id uuid,
  p_supplier_credit_note_number text,
  p_issued_on date,
  p_actual_amount numeric,
  p_currency text,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_return public.purchase_supplier_returns%ROWTYPE;
  v_existing public.purchase_supplier_credit_notes%ROWTYPE;
  v_number text:=pg_catalog.btrim(COALESCE(p_supplier_credit_note_number,''));
  v_variance numeric(18,2);
  v_status text;
  v_fingerprint text;
  v_note_id uuid;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to record a supplier credit note';
  END IF;
  IF p_return_id IS NULL OR p_idempotency_key IS NULL OR v_number=''
     OR pg_catalog.char_length(v_number)>80 OR p_issued_on IS NULL OR p_issued_on>current_date
     OR p_actual_amount IS NULL OR p_actual_amount<=0 OR p_actual_amount>=10000000000000000
     OR pg_catalog.round(p_actual_amount,2)<>p_actual_amount
     OR p_currency IS NULL OR p_currency !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier credit note number, date, amount, currency and idempotency key are required';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':supplier-credit-note:'||p_idempotency_key::text,0)
  );
  SELECT n.* INTO v_existing
    FROM public.purchase_supplier_credit_notes n
   WHERE n.organization_id=v_org AND n.idempotency_key=p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
      'return_id',p_return_id,'number',v_number,'issued_on',p_issued_on,
      'amount',p_actual_amount::text,'currency',p_currency
    )::text);
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier credit note idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'credit_note_id',v_existing.id,'status',v_existing.status,'actual_amount',v_existing.actual_amount,
      'source_amount',v_existing.source_amount,'variance_amount',v_existing.variance_amount,'replayed',true
    );
  END IF;

  SELECT r.* INTO v_return
    FROM public.purchase_supplier_returns r
   WHERE r.id=p_return_id AND r.organization_id=v_org AND r.status='posted'
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a posted supplier return in this organization can be matched';
  END IF;
  IF v_return.total_cost IS NULL OR v_return.total_cost<=0 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source return cost is incomplete; complete source-cost review before credit-note matching';
  END IF;
  IF p_currency IS DISTINCT FROM v_return.currency THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier credit note currency must exactly match the posted return currency; FX is not inferred';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.purchase_supplier_credit_notes n
     WHERE n.organization_id=v_org AND n.supplier_return_id=v_return.id
       AND n.status<>'variance_rejected'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='this supplier return already has a recorded credit note';
  END IF;

  v_variance:=(p_actual_amount-v_return.total_cost)::numeric(18,2);
  v_status:=CASE WHEN v_variance=0 THEN 'exact_match' ELSE 'variance_pending' END;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'return_id',v_return.id,'number',v_number,'issued_on',p_issued_on,
    'amount',p_actual_amount::text,'currency',p_currency
  )::text);

  INSERT INTO public.purchase_supplier_credit_notes(
    organization_id,supplier_return_id,supplier_id,supplier_credit_note_number,issued_on,
    actual_amount,source_amount,variance_amount,currency,status,idempotency_key,
    payload_fingerprint,created_by_profile_id
  ) VALUES(
    v_org,v_return.id,v_return.supplier_id,v_number,p_issued_on,
    p_actual_amount,v_return.total_cost,v_variance,p_currency,v_status,p_idempotency_key,
    v_fingerprint,v_actor
  ) RETURNING id INTO v_note_id;

  INSERT INTO public.purchase_supplier_credit_note_review_events(
    organization_id,credit_note_id,actor_profile_id,action,reason,details
  ) VALUES(
    v_org,v_note_id,v_actor,
    CASE WHEN v_variance=0 THEN 'recorded_exact_match' ELSE 'recorded_variance_pending' END,
    CASE WHEN v_variance=0 THEN 'Exact amount match to the posted source return.' ELSE 'Amount variance requires an explicit finance decision.' END,
    pg_catalog.jsonb_build_object(
      'supplier_return_id',v_return.id,'return_number',v_return.return_number,
      'supplier_id',v_return.supplier_id,'supplier_credit_note_number',v_number,
      'issued_on',p_issued_on,'source_amount',v_return.total_cost,
      'actual_amount',p_actual_amount,'variance_amount',v_variance,'currency',p_currency
    )
  );

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'supplier_credit_note.recorded','purchase_supplier_credit_note',v_note_id,
    '{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'supplier_return_id',v_return.id,'supplier_credit_note_number',v_number,
      'issued_on',p_issued_on,'source_amount',v_return.total_cost,
      'actual_amount',p_actual_amount,'variance_amount',v_variance,'currency',p_currency,'status',v_status
    ));

  RETURN pg_catalog.jsonb_build_object(
    'credit_note_id',v_note_id,'status',v_status,'actual_amount',p_actual_amount,
    'source_amount',v_return.total_cost,'variance_amount',v_variance,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.record_purchase_supplier_credit_note(uuid,text,date,numeric,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_purchase_supplier_credit_note(uuid,text,date,numeric,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.review_purchase_supplier_credit_note_variance(
  p_credit_note_id uuid,
  p_approve boolean,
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
  v_note public.purchase_supplier_credit_notes%ROWTYPE;
  v_next_status text;
  v_reason text:=pg_catalog.btrim(COALESCE(p_reason,''));
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to review supplier credit note variance';
  END IF;
  IF p_credit_note_id IS NULL OR p_approve IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='variance decision and a 3 to 500 character reason are required';
  END IF;

  SELECT n.* INTO v_note
    FROM public.purchase_supplier_credit_notes n
   WHERE n.id=p_credit_note_id AND n.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier credit note is not available in this organization';
  END IF;

  v_next_status:=CASE WHEN p_approve THEN 'variance_approved' ELSE 'variance_rejected' END;
  IF v_note.status IN ('variance_approved','variance_rejected') THEN
    IF v_note.status=v_next_status AND v_note.variance_review_reason=v_reason THEN
      RETURN pg_catalog.jsonb_build_object('credit_note_id',v_note.id,'status',v_note.status,'replayed',true);
    END IF;
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier credit note variance already has a different final decision';
  END IF;
  IF v_note.status<>'variance_pending' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a pending supplier credit note variance can be reviewed';
  END IF;
  UPDATE public.purchase_supplier_credit_notes
     SET status=v_next_status,variance_review_reason=v_reason,
         variance_reviewed_by_profile_id=v_actor,variance_reviewed_at=pg_catalog.now(),updated_at=pg_catalog.now()
   WHERE id=v_note.id AND organization_id=v_org;

  INSERT INTO public.purchase_supplier_credit_note_review_events(
    organization_id,credit_note_id,actor_profile_id,action,reason,details
  ) VALUES(
    v_org,v_note.id,v_actor,
    CASE WHEN p_approve THEN 'variance_approved' ELSE 'variance_rejected' END,
    v_reason,
    pg_catalog.jsonb_build_object(
      'source_amount',v_note.source_amount,'actual_amount',v_note.actual_amount,
      'variance_amount',v_note.variance_amount,'currency',v_note.currency,
      'decision',v_next_status
    )
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'supplier_credit_note.variance_reviewed','purchase_supplier_credit_note',v_note.id,
    pg_catalog.jsonb_build_object('status','variance_pending'),
    pg_catalog.jsonb_build_object('status',v_next_status,'variance_amount',v_note.variance_amount,
      'review_reason',v_reason,'reviewed_by',v_actor));

  RETURN pg_catalog.jsonb_build_object('credit_note_id',v_note.id,'status',v_next_status,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.review_purchase_supplier_credit_note_variance(uuid,boolean,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.review_purchase_supplier_credit_note_variance(uuid,boolean,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.prepare_purchase_supplier_credit_note_journal_draft(
  p_credit_note_id uuid,
  p_variance_account_id uuid,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_note public.purchase_supplier_credit_notes%ROWTYPE;
  v_return public.purchase_supplier_returns%ROWTYPE;
  v_receipt_posting public.purchase_receipt_accounting_postings%ROWTYPE;
  v_source_journal public.accounting_journal_entries%ROWTYPE;
  v_existing_draft public.purchase_supplier_credit_note_accounting_drafts%ROWTYPE;
  v_journal public.accounting_journal_entries%ROWTYPE;
  v_inventory_type text;
  v_payable_type text;
  v_variance_type text;
  v_line_count integer;
  v_source_inventory_debit numeric(18,2);
  v_source_payable_credit numeric(18,2);
  v_source_debit_total numeric(18,2);
  v_source_credit_total numeric(18,2);
  v_variance numeric(18,2);
  v_required_variance_type text;
  v_fingerprint text;
  v_description text;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to prepare supplier credit note journal';
  END IF;
  IF p_credit_note_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit note and journal idempotency key are required';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':supplier-credit-note-draft:'||p_credit_note_id::text,0)
  );
  SELECT n.* INTO v_note
    FROM public.purchase_supplier_credit_notes n
   WHERE n.id=p_credit_note_id AND n.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier credit note is not available in this organization';
  END IF;

  SELECT d.* INTO v_existing_draft
    FROM public.purchase_supplier_credit_note_accounting_drafts d
   WHERE d.organization_id=v_org AND d.credit_note_id=v_note.id
   FOR UPDATE;
  IF FOUND THEN
    SELECT j.* INTO v_journal
      FROM public.accounting_journal_entries j
     WHERE j.organization_id=v_org AND j.id=v_existing_draft.journal_entry_id;
    RETURN pg_catalog.jsonb_build_object(
      'credit_note_id',v_note.id,'journal_entry_id',v_journal.id,
      'journal_entry_number',v_journal.entry_number::text,'status',v_journal.status,'replayed',true
    );
  END IF;

  IF v_note.status NOT IN ('exact_match','variance_approved') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier credit note must exactly match or have an approved variance before journal draft creation';
  END IF;
  IF v_note.currency<>'YER' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier credit note journal supports YER only; no FX conversion is applied';
  END IF;

  SELECT r.* INTO v_return
    FROM public.purchase_supplier_returns r
   WHERE r.id=v_note.supplier_return_id AND r.organization_id=v_org AND r.status='posted'
   FOR UPDATE;
  IF NOT FOUND OR v_return.supplier_id IS DISTINCT FROM v_note.supplier_id
     OR v_return.total_cost IS DISTINCT FROM v_note.source_amount
     OR v_return.currency IS DISTINCT FROM v_note.currency THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier return source no longer matches the immutable credit note evidence';
  END IF;

  SELECT p.* INTO v_receipt_posting
    FROM public.purchase_receipt_accounting_postings p
   WHERE p.organization_id=v_org AND p.receipt_id=v_return.source_receipt_id
   FOR UPDATE;
  IF NOT FOUND OR v_receipt_posting.source_currency IS DISTINCT FROM v_note.currency THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source purchase receipt has no matching approved accounting mapping';
  END IF;

  SELECT j.* INTO v_source_journal
    FROM public.accounting_journal_entries j
   WHERE j.organization_id=v_org AND j.id=v_receipt_posting.journal_entry_id
   FOR UPDATE;
  IF NOT FOUND OR v_source_journal.status<>'posted' OR v_source_journal.source_type<>'purchase_receipt'
     OR v_source_journal.source_reference IS DISTINCT FROM (
       SELECT pr.receipt_number FROM public.purchase_receipts pr
        WHERE pr.id=v_return.source_receipt_id AND pr.organization_id=v_org
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original source receipt journal must exist, reference the same receipt and be posted before credit-note handoff';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.accounting_journal_reversals reversal
     WHERE reversal.organization_id=v_org
       AND reversal.original_journal_entry_id=v_source_journal.id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original source receipt journal has a reversal record; credit-note accounting handoff is blocked for reconciliation';
  END IF;

  SELECT a.account_type INTO v_inventory_type
    FROM public.accounting_accounts a
   WHERE a.id=v_receipt_posting.inventory_account_id AND a.organization_id=v_org AND a.is_active;
  SELECT a.account_type INTO v_payable_type
    FROM public.accounting_accounts a
   WHERE a.id=v_receipt_posting.payable_account_id AND a.organization_id=v_org AND a.is_active;
  IF v_inventory_type IS DISTINCT FROM 'asset' OR v_payable_type IS DISTINCT FROM 'liability' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original receipt inventory/payable account mapping is no longer active or valid';
  END IF;

  SELECT
    pg_catalog.count(*)::integer,
    COALESCE(pg_catalog.sum(l.debit) FILTER (WHERE l.account_id=v_receipt_posting.inventory_account_id),0)::numeric(18,2),
    COALESCE(pg_catalog.sum(l.credit) FILTER (WHERE l.account_id=v_receipt_posting.payable_account_id),0)::numeric(18,2),
    COALESCE(pg_catalog.sum(l.debit),0)::numeric(18,2),
    COALESCE(pg_catalog.sum(l.credit),0)::numeric(18,2)
  INTO v_line_count,v_source_inventory_debit,v_source_payable_credit,v_source_debit_total,v_source_credit_total
  FROM public.accounting_journal_lines l
  WHERE l.organization_id=v_org AND l.journal_entry_id=v_source_journal.id;
  IF v_line_count<>2 OR v_source_debit_total<>v_receipt_posting.source_amount
     OR v_source_credit_total<>v_receipt_posting.source_amount
     OR v_source_inventory_debit<>v_receipt_posting.source_amount
     OR v_source_payable_credit<>v_receipt_posting.source_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original receipt journal lines no longer prove the stored inventory/payable account mapping';
  END IF;

  v_variance:=v_note.variance_amount;
  v_required_variance_type:=CASE WHEN v_variance>0 THEN 'revenue' WHEN v_variance<0 THEN 'expense' ELSE NULL END;
  IF v_variance=0 THEN
    IF p_variance_account_id IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='variance account must be omitted when the supplier credit note exactly matches source cost';
    END IF;
  ELSE
    SELECT a.account_type INTO v_variance_type
      FROM public.accounting_accounts a
     WHERE a.id=p_variance_account_id AND a.organization_id=v_org AND a.is_active;
    IF v_variance_type IS DISTINCT FROM v_required_variance_type THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='variance account must be an active '||v_required_variance_type||' account in this organization';
    END IF;
  END IF;

  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'credit_note_id',v_note.id,'return_id',v_return.id,'source_receipt_id',v_return.source_receipt_id,
    'source_journal_entry_id',v_source_journal.id,'source_amount',v_note.source_amount::text,
    'actual_amount',v_note.actual_amount::text,'variance_amount',v_variance::text,
    'currency',v_note.currency,'inventory_account_id',v_receipt_posting.inventory_account_id,
    'payable_account_id',v_receipt_posting.payable_account_id,'variance_account_id',p_variance_account_id
  )::text);
  IF EXISTS (
    SELECT 1 FROM public.accounting_journal_entries j
     WHERE j.organization_id=v_org AND j.idempotency_key=p_idempotency_key
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used';
  END IF;

  v_description:=pg_catalog.left(
    'إشعار دائن مورد '||v_note.supplier_credit_note_number||' مقابل مرتجع '||v_return.return_number,240
  );
  INSERT INTO public.accounting_journal_entries(
    organization_id,entry_date,description,source_type,source_reference,status,
    idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES(
    v_org,v_note.issued_on,v_description,'purchase_supplier_credit_note',
    v_note.supplier_credit_note_number,'draft',p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_journal;

  INSERT INTO public.accounting_journal_lines(
    organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
  ) VALUES(
    v_org,v_journal.id,1,v_receipt_posting.payable_account_id,v_note.actual_amount,0,
    'تخفيض التزام المورد حسب إشعار الدائن '||v_note.supplier_credit_note_number
  ),(
    v_org,v_journal.id,2,v_receipt_posting.inventory_account_id,0,v_note.source_amount,
    'عكس تكلفة المخزون المرتجع '||v_return.return_number
  );
  IF v_variance>0 THEN
    INSERT INTO public.accounting_journal_lines(
      organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
    ) VALUES(
      v_org,v_journal.id,3,p_variance_account_id,0,v_variance,
      'فرق إشعار دائن أعلى من تكلفة المرتجع — اعتماد المحاسب'
    );
  ELSIF v_variance<0 THEN
    INSERT INTO public.accounting_journal_lines(
      organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
    ) VALUES(
      v_org,v_journal.id,3,p_variance_account_id,pg_catalog.abs(v_variance),0,
      'فرق إشعار دائن أقل من تكلفة المرتجع — اعتماد المحاسب'
    );
  END IF;

  INSERT INTO public.purchase_supplier_credit_note_accounting_drafts(
    organization_id,credit_note_id,supplier_return_id,source_receipt_id,
    source_journal_entry_id,journal_entry_id,inventory_account_id,payable_account_id,
    variance_account_id,source_amount,actual_amount,variance_amount,currency,
    idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES(
    v_org,v_note.id,v_return.id,v_return.source_receipt_id,
    v_source_journal.id,v_journal.id,v_receipt_posting.inventory_account_id,
    v_receipt_posting.payable_account_id,p_variance_account_id,v_note.source_amount,
    v_note.actual_amount,v_variance,v_note.currency,p_idempotency_key,v_fingerprint,v_actor
  );

  UPDATE public.purchase_supplier_credit_notes
     SET status='journal_draft_created',updated_at=pg_catalog.now()
   WHERE id=v_note.id AND organization_id=v_org;

  INSERT INTO public.purchase_supplier_credit_note_review_events(
    organization_id,credit_note_id,actor_profile_id,action,reason,details
  ) VALUES(
    v_org,v_note.id,v_actor,'journal_draft_created',
    'Created a balanced draft only; posting remains a separate accountant action.',
    pg_catalog.jsonb_build_object(
      'journal_entry_id',v_journal.id,'journal_entry_number',v_journal.entry_number::text,
      'source_journal_entry_id',v_source_journal.id,'source_journal_entry_number',v_source_journal.entry_number::text,
      'source_amount',v_note.source_amount,'actual_amount',v_note.actual_amount,
      'variance_amount',v_variance,'currency',v_note.currency,
      'inventory_account_id',v_receipt_posting.inventory_account_id,
      'payable_account_id',v_receipt_posting.payable_account_id,'variance_account_id',p_variance_account_id
    )
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'supplier_credit_note.journal_draft_created','purchase_supplier_credit_note',v_note.id,
    pg_catalog.jsonb_build_object('status',v_note.status),
    pg_catalog.jsonb_build_object(
      'status','journal_draft_created','journal_entry_id',v_journal.id,
      'journal_entry_number',v_journal.entry_number::text,'source_journal_entry_id',v_source_journal.id,
      'variance_amount',v_variance,'currency',v_note.currency
    ));

  RETURN pg_catalog.jsonb_build_object(
    'credit_note_id',v_note.id,'journal_entry_id',v_journal.id,
    'journal_entry_number',v_journal.entry_number::text,'status',v_journal.status,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.prepare_purchase_supplier_credit_note_journal_draft(uuid,uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.prepare_purchase_supplier_credit_note_journal_draft(uuid,uuid,uuid) TO authenticated;
COMMENT ON TABLE public.purchase_supplier_credit_notes IS
  'Immutable supplier credit-note source evidence matched one-to-one to a posted supplier return; variances require an explicit finance decision.';
COMMENT ON TABLE public.purchase_supplier_credit_note_review_events IS
  'Append-only audit history for supplier credit-note recording, variance decisions and accounting draft creation.';
COMMENT ON TABLE public.purchase_supplier_credit_note_accounting_drafts IS
  'Controlled draft handoff linking a supplier credit note to the posted source receipt journal and its proven account mapping. Drafts are never auto-posted.';
COMMENT ON FUNCTION public.prepare_purchase_supplier_credit_note_journal_draft(uuid,uuid,uuid) IS
  'Creates one balanced draft only after exact/approved amount matching, posted source receipt journal verification and account mapping proof; never posts the new journal or infers FX.';

-- SOURCE: 20261105234000_supplier_account_activity_statement.sql
CREATE OR REPLACE FUNCTION public.fetch_supplier_account_activity(
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL,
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
  v_result jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for supplier account activity';
  END IF;
  IF (p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to)
     OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier account activity date range or pagination is invalid';
  END IF;

  WITH activity AS MATERIALIZED (
    SELECT
      e.id AS journal_entry_id,
      e.entry_number::text AS journal_entry_number,
      e.entry_date,
      e.description,
      'purchase_receipt'::text AS source_type,
      'إيصال استلام '||r.receipt_number AS document_reference,
      r.receipt_number AS receipt_number,
      po.purchase_order_number,
      s.id AS supplier_id,
      s.name AS supplier_name,
      posting.source_currency AS currency,
      account.id AS payable_account_id,
      account.code AS payable_account_code,
      account.name AS payable_account_name,
      source_lines.payable_debit AS debit,
      source_lines.payable_credit AS credit
    FROM public.purchase_receipt_accounting_postings posting
    JOIN public.purchase_receipts r
      ON r.id=posting.receipt_id AND r.organization_id=posting.organization_id
    JOIN public.purchase_orders po
      ON po.id=r.purchase_order_id AND po.organization_id=r.organization_id
    JOIN public.suppliers s
      ON s.id=po.supplier_id AND s.organization_id=po.organization_id
    JOIN public.accounting_journal_entries e
      ON e.id=posting.journal_entry_id AND e.organization_id=posting.organization_id
    JOIN LATERAL (
      SELECT
        pg_catalog.count(*)::integer AS line_count,
        COALESCE(pg_catalog.sum(source_line.debit),0)::numeric(18,2) AS debit_total,
        COALESCE(pg_catalog.sum(source_line.credit),0)::numeric(18,2) AS credit_total,
        COALESCE(pg_catalog.sum(source_line.debit) FILTER (WHERE source_line.account_id=posting.payable_account_id),0)::numeric(18,2) AS payable_debit,
        COALESCE(pg_catalog.sum(source_line.credit) FILTER (WHERE source_line.account_id=posting.payable_account_id),0)::numeric(18,2) AS payable_credit
      FROM public.accounting_journal_lines source_line
      WHERE source_line.organization_id=e.organization_id AND source_line.journal_entry_id=e.id
    ) source_lines ON source_lines.line_count=2
      AND source_lines.debit_total=posting.source_amount
      AND source_lines.credit_total=posting.source_amount
      AND source_lines.payable_debit=0
      AND source_lines.payable_credit=posting.source_amount
    JOIN public.accounting_accounts account
      ON account.id=posting.payable_account_id AND account.organization_id=posting.organization_id
     AND account.is_active AND account.account_type='liability'
    WHERE posting.organization_id=v_org
      AND e.status='posted' AND e.source_type='purchase_receipt'
      AND e.source_reference=r.receipt_number
      AND (p_from IS NULL OR e.entry_date>=p_from)
      AND (p_to IS NULL OR e.entry_date<=p_to)
      AND NOT EXISTS (
        SELECT 1 FROM public.accounting_journal_reversals reversal
         WHERE reversal.organization_id=v_org
           AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id)
      )

    UNION ALL

    SELECT
      e.id AS journal_entry_id,
      e.entry_number::text AS journal_entry_number,
      e.entry_date,
      e.description,
      'purchase_supplier_credit_note'::text AS source_type,
      'إشعار دائن '||note.supplier_credit_note_number||' مقابل مرتجع '||sr.return_number AS document_reference,
      receipt.receipt_number,
      po.purchase_order_number,
      supplier.id AS supplier_id,
      supplier.name AS supplier_name,
      draft.currency,
      account.id AS payable_account_id,
      account.code AS payable_account_code,
      account.name AS payable_account_name,
      note_lines.payable_debit AS debit,
      note_lines.payable_credit AS credit
    FROM public.purchase_supplier_credit_note_accounting_drafts draft
    JOIN public.purchase_supplier_credit_notes note
      ON note.id=draft.credit_note_id AND note.organization_id=draft.organization_id
    JOIN public.purchase_supplier_returns sr
      ON sr.id=draft.supplier_return_id AND sr.organization_id=draft.organization_id
     AND sr.status='posted'
    JOIN public.purchase_receipts receipt
      ON receipt.id=draft.source_receipt_id AND receipt.organization_id=draft.organization_id
    JOIN public.purchase_orders po
      ON po.id=sr.purchase_order_id AND po.organization_id=sr.organization_id
    JOIN public.suppliers supplier
      ON supplier.id=sr.supplier_id AND supplier.organization_id=sr.organization_id
     AND supplier.id=note.supplier_id
    JOIN public.accounting_journal_entries source_journal
      ON source_journal.id=draft.source_journal_entry_id
     AND source_journal.organization_id=draft.organization_id
     AND source_journal.status='posted' AND source_journal.source_type='purchase_receipt'
     AND source_journal.source_reference=receipt.receipt_number
    JOIN public.accounting_journal_entries e
      ON e.id=draft.journal_entry_id AND e.organization_id=draft.organization_id
     AND e.status='posted' AND e.source_type='purchase_supplier_credit_note'
     AND e.source_reference=note.supplier_credit_note_number
    JOIN LATERAL (
      SELECT
        pg_catalog.count(*)::integer AS line_count,
        COALESCE(pg_catalog.sum(note_line.debit),0)::numeric(18,2) AS debit_total,
        COALESCE(pg_catalog.sum(note_line.credit),0)::numeric(18,2) AS credit_total,
        COALESCE(pg_catalog.sum(note_line.debit) FILTER (WHERE note_line.account_id=draft.payable_account_id),0)::numeric(18,2) AS payable_debit,
        COALESCE(pg_catalog.sum(note_line.credit) FILTER (WHERE note_line.account_id=draft.payable_account_id),0)::numeric(18,2) AS payable_credit
      FROM public.accounting_journal_lines note_line
      WHERE note_line.organization_id=e.organization_id AND note_line.journal_entry_id=e.id
    ) note_lines ON note_lines.line_count BETWEEN 2 AND 3
      AND note_lines.debit_total=draft.actual_amount
      AND note_lines.credit_total=draft.actual_amount
      AND note_lines.payable_debit=draft.actual_amount
      AND note_lines.payable_credit=0
    JOIN public.accounting_accounts account
      ON account.id=draft.payable_account_id AND account.organization_id=draft.organization_id
     AND account.is_active AND account.account_type='liability'
    WHERE draft.organization_id=v_org
      AND note.status='journal_draft_created'
      AND (p_from IS NULL OR e.entry_date>=p_from)
      AND (p_to IS NULL OR e.entry_date<=p_to)
      AND NOT EXISTS (
        SELECT 1 FROM public.accounting_journal_reversals source_reversal
         WHERE source_reversal.organization_id=v_org
           AND (source_reversal.original_journal_entry_id=source_journal.id
             OR source_reversal.reversal_journal_entry_id=source_journal.id)
      )
      AND NOT EXISTS (
        SELECT 1 FROM public.accounting_journal_reversals note_reversal
         WHERE note_reversal.organization_id=v_org
           AND (note_reversal.original_journal_entry_id=e.id
             OR note_reversal.reversal_journal_entry_id=e.id)
      )
  ),
  supplier_totals AS (
    SELECT
      supplier_id,supplier_name,currency,
      pg_catalog.count(*)::integer AS activity_count,
      pg_catalog.sum(debit)::numeric(18,2) AS debit_total,
      pg_catalog.sum(credit)::numeric(18,2) AS credit_total,
      (pg_catalog.sum(credit)-pg_catalog.sum(debit))::numeric(18,2) AS net_credit_movement,
      pg_catalog.max(entry_date) AS last_activity_date
    FROM activity
    GROUP BY supplier_id,supplier_name,currency
  ),
  currency_totals AS (
    SELECT
      currency,
      pg_catalog.sum(debit)::numeric(18,2) AS debit_total,
      pg_catalog.sum(credit)::numeric(18,2) AS credit_total,
      (pg_catalog.sum(credit)-pg_catalog.sum(debit))::numeric(18,2) AS net_credit_movement,
      pg_catalog.count(*)::integer AS activity_count
    FROM activity
    GROUP BY currency
  ),
  entry_page AS (
    SELECT * FROM activity
    ORDER BY entry_date DESC,journal_entry_number DESC,journal_entry_id DESC
    LIMIT p_limit OFFSET p_offset
  )
  SELECT pg_catalog.jsonb_build_object(
    'suppliers',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(s)
        ORDER BY s.supplier_name,s.currency)
      FROM supplier_totals s
    ),'[]'::jsonb),
    'currency_totals',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(c) ORDER BY c.currency)
      FROM currency_totals c
    ),'[]'::jsonb),
    'entries',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(p)
        ORDER BY p.entry_date DESC,p.journal_entry_number DESC,p.journal_entry_id DESC)
      FROM entry_page p
    ),'[]'::jsonb),
    'entry_count',(SELECT pg_catalog.count(*)::integer FROM activity),
    'limit',p_limit,
    'offset',p_offset,
    'has_more',(SELECT pg_catalog.count(*) FROM activity)>p_offset+p_limit,
    'as_of_date',current_date,
    'settlement_included',false
  ) INTO v_result;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_supplier_account_activity(date,date,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_supplier_account_activity(date,date,integer,integer) TO authenticated;
COMMENT ON FUNCTION public.fetch_supplier_account_activity(date,date,integer,integer) IS
  'Read-only finance-role supplier activity derived only from source-linked POSTED purchase-receipt and supplier-credit-note journals, with per-currency totals. Excludes drafts, void/reversed journals and unlinked payable rows. Does not claim payment settlement or final payable balances.';

-- SOURCE: 20261105235000_supplier_payment_settlement.sql
CREATE UNIQUE INDEX IF NOT EXISTS purchase_supplier_payment_supplier_org_id_uq
  ON public.suppliers(organization_id,id);
CREATE UNIQUE INDEX IF NOT EXISTS purchase_supplier_payment_receipt_org_id_uq
  ON public.purchase_receipts(organization_id,id);
ALTER TABLE public.accounting_journal_entries
  DROP CONSTRAINT IF EXISTS accounting_journal_entries_source_type_check;
ALTER TABLE public.accounting_journal_entries
  ADD CONSTRAINT accounting_journal_entries_source_type_check
  CHECK (source_type IN (
    'manual','adjustment','invoice','payment','cash_expense',
    'purchase_receipt','purchase_supplier_credit_note','purchase_supplier_payment','onyx_import'
  ));
CREATE TABLE public.purchase_supplier_payment_settlement_accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  accounting_account_id uuid NOT NULL,
  settlement_kind text NOT NULL CHECK (settlement_kind IN ('cash','bank')),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  display_name text NOT NULL CHECK (char_length(btrim(display_name)) BETWEEN 2 AND 120),
  is_active boolean NOT NULL DEFAULT true,
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,accounting_account_id,currency),
  FOREIGN KEY (organization_id,accounting_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."purchase_supplier_payment_settlement_accounts" TO service_role;
CREATE TABLE public.purchase_supplier_payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  payment_number bigint GENERATED ALWAYS AS IDENTITY,
  supplier_id uuid NOT NULL,
  payment_date date NOT NULL,
  amount numeric(18,2) NOT NULL CHECK (amount > 0 AND amount < 10000000000000000),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  payment_method text NOT NULL CHECK (payment_method IN ('cash','bank_transfer','cheque')),
  payment_reference text NOT NULL CHECK (char_length(btrim(payment_reference)) BETWEEN 3 AND 200),
  settlement_account_mapping_id uuid NOT NULL,
  settlement_account_id uuid NOT NULL,
  payable_account_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'recorded' CHECK (status IN ('recorded','journal_draft_created','void')),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  voided_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  voided_at timestamptz,
  void_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,payment_number),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,id),
  FOREIGN KEY (organization_id,supplier_id)
    REFERENCES public.suppliers(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,settlement_account_mapping_id)
    REFERENCES public.purchase_supplier_payment_settlement_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,settlement_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,payable_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  CHECK (
    (status IN ('recorded','journal_draft_created')
      AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL)
    OR
    (status='void' AND voided_by_profile_id IS NOT NULL AND voided_at IS NOT NULL
      AND char_length(btrim(coalesce(void_reason,''))) BETWEEN 5 AND 500)
  )
);
GRANT ALL ON TABLE public."purchase_supplier_payments" TO service_role;
CREATE TABLE public.purchase_supplier_payment_allocations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  payment_id uuid NOT NULL,
  receipt_id uuid NOT NULL,
  source_journal_entry_id uuid NOT NULL,
  payable_account_id uuid NOT NULL,
  allocated_amount numeric(18,2) NOT NULL CHECK (allocated_amount > 0 AND allocated_amount < 10000000000000000),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,payment_id)
    REFERENCES public.purchase_supplier_payments(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,receipt_id)
    REFERENCES public.purchase_receipts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,source_journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,payable_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  UNIQUE (organization_id,payment_id,receipt_id)
);
GRANT ALL ON TABLE public."purchase_supplier_payment_allocations" TO service_role;
CREATE TABLE public.purchase_supplier_payment_accounting_drafts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  payment_id uuid NOT NULL,
  journal_entry_id uuid NOT NULL,
  payable_account_id uuid NOT NULL,
  settlement_account_id uuid NOT NULL,
  source_amount numeric(18,2) NOT NULL CHECK (source_amount > 0 AND source_amount < 10000000000000000),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,payment_id)
    REFERENCES public.purchase_supplier_payments(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,payable_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,settlement_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  UNIQUE (organization_id,payment_id),
  UNIQUE (organization_id,journal_entry_id),
  UNIQUE (organization_id,idempotency_key),
  CHECK (payable_account_id <> settlement_account_id)
);
GRANT ALL ON TABLE public."purchase_supplier_payment_accounting_drafts" TO service_role;
CREATE TABLE public.purchase_supplier_payment_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  payment_id uuid NOT NULL,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN ('recorded','journal_draft_created','voided')),
  reason text,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,payment_id)
    REFERENCES public.purchase_supplier_payments(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."purchase_supplier_payment_events" TO service_role;
CREATE TABLE public.purchase_supplier_payment_reconciliation_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  payment_id uuid NOT NULL,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN ('matched','exception')),
  evidence_type text NOT NULL CHECK (evidence_type IN ('bank_statement_line','cash_voucher','cheque_clearance')),
  evidence_reference text NOT NULL CHECK (char_length(btrim(evidence_reference)) BETWEEN 3 AND 200),
  observed_amount numeric(18,2) NOT NULL CHECK (observed_amount >= 0 AND observed_amount < 10000000000000000),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  reason text,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,payment_id)
    REFERENCES public.purchase_supplier_payments(organization_id,id) ON DELETE RESTRICT,
  UNIQUE (organization_id,idempotency_key),
  CHECK (
    (action='matched' AND reason IS NULL)
    OR (action='exception' AND char_length(btrim(coalesce(reason,''))) BETWEEN 3 AND 500)
  )
);
GRANT ALL ON TABLE public."purchase_supplier_payment_reconciliation_events" TO service_role;
CREATE INDEX purchase_supplier_payments_supplier_date_idx
  ON public.purchase_supplier_payments(organization_id,supplier_id,currency,payment_date DESC,payment_number DESC);
CREATE INDEX purchase_supplier_payment_allocations_receipt_idx
  ON public.purchase_supplier_payment_allocations(organization_id,receipt_id,payment_id);
CREATE INDEX purchase_supplier_payment_reconciliation_history_idx
  ON public.purchase_supplier_payment_reconciliation_events(organization_id,payment_id,created_at DESC,id DESC);
ALTER TABLE public.purchase_supplier_payment_settlement_accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_payment_allocations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_payment_accounting_drafts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_payment_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_payment_reconciliation_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY purchase_supplier_payment_settlement_accounts_finance_read
  ON public.purchase_supplier_payment_settlement_accounts FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY purchase_supplier_payments_finance_read
  ON public.purchase_supplier_payments FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY purchase_supplier_payment_allocations_finance_read
  ON public.purchase_supplier_payment_allocations FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY purchase_supplier_payment_drafts_finance_read
  ON public.purchase_supplier_payment_accounting_drafts FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY purchase_supplier_payment_events_finance_read
  ON public.purchase_supplier_payment_events FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY purchase_supplier_payment_reconciliation_finance_read
  ON public.purchase_supplier_payment_reconciliation_events FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
GRANT SELECT ON public.purchase_supplier_payment_settlement_accounts,
  public.purchase_supplier_payments,public.purchase_supplier_payment_allocations,
  public.purchase_supplier_payment_accounting_drafts,public.purchase_supplier_payment_events,
  public.purchase_supplier_payment_reconciliation_events TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.purchase_supplier_payment_settlement_accounts,
  public.purchase_supplier_payments,public.purchase_supplier_payment_allocations,
  public.purchase_supplier_payment_accounting_drafts,public.purchase_supplier_payment_events,
  public.purchase_supplier_payment_reconciliation_events FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_purchase_supplier_payment_source()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  IF ROW(
    OLD.organization_id,OLD.supplier_id,OLD.payment_date,OLD.amount,OLD.currency,OLD.payment_method,
    OLD.payment_reference,OLD.settlement_account_mapping_id,OLD.settlement_account_id,OLD.payable_account_id,
    OLD.idempotency_key,OLD.payload_fingerprint,OLD.created_by_profile_id,OLD.created_at
  ) IS DISTINCT FROM ROW(
    NEW.organization_id,NEW.supplier_id,NEW.payment_date,NEW.amount,NEW.currency,NEW.payment_method,
    NEW.payment_reference,NEW.settlement_account_mapping_id,NEW.settlement_account_id,NEW.payable_account_id,
    NEW.idempotency_key,NEW.payload_fingerprint,NEW.created_by_profile_id,NEW.created_at
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier payment source evidence is immutable';
  END IF;
  IF OLD.status<>'recorded' AND NEW.status IS DISTINCT FROM OLD.status THEN
    IF NOT (OLD.status='journal_draft_created' AND NEW.status='void') THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier payment lifecycle transition is immutable';
    END IF;
  END IF;
  IF NEW.status='void' THEN
    IF NEW.voided_by_profile_id IS NULL OR NEW.voided_at IS NULL
       OR char_length(btrim(coalesce(NEW.void_reason,''))) NOT BETWEEN 5 AND 500 THEN
      RAISE EXCEPTION USING ERRCODE='23514',MESSAGE='supplier payment void requires actor, timestamp and reason';
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.purchase_supplier_payment_accounting_drafts d
      JOIN public.accounting_journal_entries j
        ON j.organization_id=d.organization_id AND j.id=d.journal_entry_id
      WHERE d.organization_id=OLD.organization_id AND d.payment_id=OLD.id
        AND j.status<>'void'
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier payment journal must be void before the source payment can be voided';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
CREATE TRIGGER purchase_supplier_payment_source_guard
  BEFORE UPDATE ON public.purchase_supplier_payments
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_payment_source();
CREATE OR REPLACE FUNCTION public.guard_purchase_supplier_payment_immutable()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier payment source history is append-only';
END;
$function$;
CREATE TRIGGER purchase_supplier_payment_allocation_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_payment_allocations
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_payment_immutable();
CREATE TRIGGER purchase_supplier_payment_events_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_payment_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_payment_immutable();
CREATE TRIGGER purchase_supplier_payment_reconciliation_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_payment_reconciliation_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_payment_immutable();
CREATE TRIGGER purchase_supplier_payment_drafts_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_payment_accounting_drafts
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_payment_immutable();
CREATE OR REPLACE FUNCTION public.supplier_payment_open_receipts(
  p_organization_id uuid,
  p_supplier_id uuid DEFAULT NULL,
  p_currency text DEFAULT NULL
)
RETURNS TABLE (
  receipt_id uuid,
  receipt_number text,
  purchase_order_number text,
  supplier_id uuid,
  supplier_name text,
  currency text,
  receipt_date date,
  source_journal_entry_id uuid,
  source_journal_entry_number text,
  payable_account_id uuid,
  payable_account_code text,
  payable_account_name text,
  source_amount numeric,
  credit_note_total numeric,
  reserved_payment_total numeric,
  posted_payment_total numeric,
  outstanding_payable numeric,
  available_to_allocate numeric
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
WITH verified_receipts AS (
  SELECT
    r.id AS receipt_id,r.receipt_number,po.purchase_order_number,s.id AS supplier_id,s.name AS supplier_name,
    posting.source_currency AS currency,e.entry_date AS receipt_date,e.id AS source_journal_entry_id,
    e.entry_number::text AS source_journal_entry_number,posting.payable_account_id,
    payable.code AS payable_account_code,payable.name AS payable_account_name,posting.source_amount
  FROM public.purchase_receipt_accounting_postings posting
  JOIN public.purchase_receipts r
    ON r.id=posting.receipt_id AND r.organization_id=posting.organization_id
  JOIN public.purchase_orders po
    ON po.id=r.purchase_order_id AND po.organization_id=r.organization_id
  JOIN public.suppliers s
    ON s.id=po.supplier_id AND s.organization_id=po.organization_id
  JOIN public.accounting_journal_entries e
    ON e.id=posting.journal_entry_id AND e.organization_id=posting.organization_id
  JOIN LATERAL (
    SELECT
      count(*)::integer AS line_count,
      coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
      coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
      coalesce(sum(l.debit) FILTER (WHERE l.account_id=posting.inventory_account_id),0)::numeric(18,2) AS inventory_debit,
      coalesce(sum(l.credit) FILTER (WHERE l.account_id=posting.payable_account_id),0)::numeric(18,2) AS payable_credit
    FROM public.accounting_journal_lines l
    WHERE l.organization_id=e.organization_id AND l.journal_entry_id=e.id
  ) lines ON lines.line_count=2 AND lines.debit_total=posting.source_amount
      AND lines.credit_total=posting.source_amount AND lines.inventory_debit=posting.source_amount
      AND lines.payable_credit=posting.source_amount
  JOIN public.accounting_accounts payable
    ON payable.id=posting.payable_account_id AND payable.organization_id=posting.organization_id
   AND payable.is_active AND payable.account_type='liability'
  JOIN public.accounting_accounts inventory
    ON inventory.id=posting.inventory_account_id AND inventory.organization_id=posting.organization_id
   AND inventory.is_active AND inventory.account_type='asset'
  WHERE posting.organization_id=p_organization_id
    AND e.status='posted' AND e.source_type='purchase_receipt'
    AND e.source_reference=r.receipt_number
    AND (p_supplier_id IS NULL OR s.id=p_supplier_id)
    AND (p_currency IS NULL OR posting.source_currency=p_currency)
    AND NOT EXISTS (
      SELECT 1 FROM public.accounting_journal_reversals reversal
      WHERE reversal.organization_id=posting.organization_id
        AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id)
    )
),
verified_credit_notes AS (
  SELECT d.source_receipt_id,coalesce(sum(note.actual_amount),0)::numeric(18,2) AS credit_total
  FROM public.purchase_supplier_credit_note_accounting_drafts d
  JOIN public.purchase_supplier_credit_notes note
    ON note.id=d.credit_note_id AND note.organization_id=d.organization_id
  JOIN public.purchase_supplier_returns sr
    ON sr.id=d.supplier_return_id AND sr.organization_id=d.organization_id AND sr.status='posted'
  JOIN verified_receipts vr
    ON vr.receipt_id=d.source_receipt_id AND vr.source_journal_entry_id=d.source_journal_entry_id
   AND vr.payable_account_id=d.payable_account_id AND vr.supplier_id=note.supplier_id
   AND vr.currency=d.currency
  JOIN public.accounting_journal_entries source_journal
    ON source_journal.id=d.source_journal_entry_id AND source_journal.organization_id=d.organization_id
   AND source_journal.status='posted' AND source_journal.source_type='purchase_receipt'
   AND source_journal.source_reference=vr.receipt_number
  JOIN public.accounting_journal_entries e
    ON e.id=d.journal_entry_id AND e.organization_id=d.organization_id
   AND e.status='posted' AND e.source_type='purchase_supplier_credit_note'
   AND e.source_reference=note.supplier_credit_note_number
  JOIN LATERAL (
    SELECT
      count(*)::integer AS line_count,
      coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
      coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
      coalesce(sum(l.debit) FILTER (WHERE l.account_id=d.payable_account_id),0)::numeric(18,2) AS payable_debit
    FROM public.accounting_journal_lines l
    WHERE l.organization_id=e.organization_id AND l.journal_entry_id=e.id
  ) lines ON lines.line_count BETWEEN 2 AND 3 AND lines.debit_total=d.actual_amount
      AND lines.credit_total=d.actual_amount AND lines.payable_debit=d.actual_amount
  WHERE d.organization_id=p_organization_id AND note.status='journal_draft_created'
    AND note.actual_amount=d.actual_amount AND note.currency=d.currency
    AND NOT EXISTS (
      SELECT 1 FROM public.accounting_journal_reversals reversal
      WHERE reversal.organization_id=d.organization_id
        AND (reversal.original_journal_entry_id=source_journal.id OR reversal.reversal_journal_entry_id=source_journal.id)
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.accounting_journal_reversals reversal
      WHERE reversal.organization_id=d.organization_id
        AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id)
    )
  GROUP BY d.source_receipt_id
),
valid_posted_payments AS (
  SELECT p.id AS payment_id
  FROM public.purchase_supplier_payments p
  JOIN public.purchase_supplier_payment_accounting_drafts d
    ON d.payment_id=p.id AND d.organization_id=p.organization_id
   AND d.payable_account_id=p.payable_account_id AND d.settlement_account_id=p.settlement_account_id
   AND d.source_amount=p.amount AND d.currency=p.currency
  JOIN public.accounting_journal_entries e
    ON e.id=d.journal_entry_id AND e.organization_id=d.organization_id
   AND e.status='posted' AND e.source_type='purchase_supplier_payment'
   AND e.source_reference=p.payment_number::text
  JOIN public.accounting_accounts payable
    ON payable.id=p.payable_account_id AND payable.organization_id=p.organization_id
   AND payable.is_active AND payable.account_type='liability'
  JOIN public.accounting_accounts settlement
    ON settlement.id=p.settlement_account_id AND settlement.organization_id=p.organization_id
   AND settlement.is_active AND settlement.account_type='asset'
  JOIN LATERAL (
    SELECT
      count(*)::integer AS line_count,
      coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
      coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
      coalesce(sum(l.debit) FILTER (WHERE l.account_id=p.payable_account_id),0)::numeric(18,2) AS payable_debit,
      coalesce(sum(l.credit) FILTER (WHERE l.account_id=p.settlement_account_id),0)::numeric(18,2) AS settlement_credit
    FROM public.accounting_journal_lines l
    WHERE l.organization_id=e.organization_id AND l.journal_entry_id=e.id
  ) lines ON lines.line_count=2 AND lines.debit_total=p.amount AND lines.credit_total=p.amount
      AND lines.payable_debit=p.amount AND lines.settlement_credit=p.amount
  WHERE p.organization_id=p_organization_id AND p.status='journal_draft_created'
    AND NOT EXISTS (
      SELECT 1 FROM public.accounting_journal_reversals reversal
      WHERE reversal.organization_id=p.organization_id
        AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id)
    )
    AND NOT EXISTS (
      SELECT 1
      FROM public.purchase_supplier_payment_allocations allocation
      WHERE allocation.organization_id=p.organization_id AND allocation.payment_id=p.id
        AND NOT EXISTS (
          SELECT 1 FROM verified_receipts vr
          WHERE vr.receipt_id=allocation.receipt_id
            AND vr.source_journal_entry_id=allocation.source_journal_entry_id
            AND vr.payable_account_id=allocation.payable_account_id
            AND vr.currency=allocation.currency
        )
    )
),
allocation_totals AS (
  SELECT
    allocation.receipt_id,
    coalesce(sum(allocation.allocated_amount) FILTER (WHERE p.status<>'void'),0)::numeric(18,2) AS reserved_total,
    coalesce(sum(allocation.allocated_amount) FILTER (WHERE p.status<>'void' AND valid.payment_id IS NOT NULL),0)::numeric(18,2) AS posted_total
  FROM public.purchase_supplier_payment_allocations allocation
  JOIN public.purchase_supplier_payments p
    ON p.id=allocation.payment_id AND p.organization_id=allocation.organization_id
  LEFT JOIN valid_posted_payments valid ON valid.payment_id=p.id
  WHERE allocation.organization_id=p_organization_id
  GROUP BY allocation.receipt_id
)
SELECT
  vr.receipt_id,vr.receipt_number,vr.purchase_order_number,vr.supplier_id,vr.supplier_name,
  vr.currency,vr.receipt_date,vr.source_journal_entry_id,vr.source_journal_entry_number,
  vr.payable_account_id,vr.payable_account_code,vr.payable_account_name,vr.source_amount,
  coalesce(credit.credit_total,0)::numeric(18,2),
  coalesce(allocation.reserved_total,0)::numeric(18,2),
  coalesce(allocation.posted_total,0)::numeric(18,2),
  (vr.source_amount-coalesce(credit.credit_total,0)-coalesce(allocation.posted_total,0))::numeric(18,2),
  (vr.source_amount-coalesce(credit.credit_total,0)-coalesce(allocation.reserved_total,0))::numeric(18,2)
FROM verified_receipts vr
LEFT JOIN verified_credit_notes credit ON credit.source_receipt_id=vr.receipt_id
LEFT JOIN allocation_totals allocation ON allocation.receipt_id=vr.receipt_id
WHERE (p_supplier_id IS NULL OR vr.supplier_id=p_supplier_id)
  AND (p_currency IS NULL OR vr.currency=p_currency)
$function$;
REVOKE ALL ON FUNCTION public.supplier_payment_open_receipts(uuid,uuid,text) FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.register_purchase_supplier_settlement_account(
  p_accounting_account_id uuid,
  p_settlement_kind text,
  p_currency text,
  p_display_name text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_kind text:=lower(btrim(coalesce(p_settlement_kind,'')));
  v_currency text:=upper(btrim(coalesce(p_currency,'')));
  v_name text:=btrim(coalesce(p_display_name,''));
  v_account public.accounting_accounts%ROWTYPE;
  v_mapping public.purchase_supplier_payment_settlement_accounts%ROWTYPE;
  v_created boolean:=false;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to register supplier settlement account';
  END IF;
  IF p_accounting_account_id IS NULL OR v_kind NOT IN ('cash','bank')
     OR v_currency !~ '^[A-Z]{3}$' OR char_length(v_name) NOT BETWEEN 2 AND 120 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid supplier settlement account configuration';
  END IF;
  SELECT a.* INTO v_account FROM public.accounting_accounts a
  WHERE a.id=p_accounting_account_id AND a.organization_id=v_org AND a.is_active
    AND a.account_type='asset' FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='settlement account must be an active asset account in this organization';
  END IF;

  INSERT INTO public.purchase_supplier_payment_settlement_accounts(
    organization_id,accounting_account_id,settlement_kind,currency,display_name,created_by_profile_id
  ) VALUES (v_org,v_account.id,v_kind,v_currency,v_name,v_actor)
  ON CONFLICT (organization_id,accounting_account_id,currency) DO NOTHING
  RETURNING * INTO v_mapping;
  v_created:=FOUND;
  IF NOT v_created THEN
    SELECT m.* INTO v_mapping FROM public.purchase_supplier_payment_settlement_accounts m
    WHERE m.organization_id=v_org AND m.accounting_account_id=v_account.id AND m.currency=v_currency
    FOR UPDATE;
    IF NOT FOUND OR v_mapping.settlement_kind IS DISTINCT FROM v_kind
       OR v_mapping.display_name IS DISTINCT FROM v_name THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='settlement account mapping already exists with a different configuration';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'settlement_account_id',v_mapping.id,'accounting_account_id',v_account.id,
      'settlement_kind',v_mapping.settlement_kind,'currency',v_mapping.currency,
      'display_name',v_mapping.display_name,'replayed',true
    );
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'supplier_payment.settlement_account_registered','supplier_payment_settlement_account',
    v_mapping.id,'{}'::jsonb,
    pg_catalog.jsonb_build_object('accounting_account_id',v_account.id,'account_code',v_account.code,
      'settlement_kind',v_kind,'currency',v_currency,'display_name',v_name));
  RETURN pg_catalog.jsonb_build_object(
    'settlement_account_id',v_mapping.id,'accounting_account_id',v_account.id,
    'settlement_kind',v_mapping.settlement_kind,'currency',v_mapping.currency,
    'display_name',v_mapping.display_name,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.register_purchase_supplier_settlement_account(uuid,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.register_purchase_supplier_settlement_account(uuid,text,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_payment_workspace(
  p_supplier_id uuid DEFAULT NULL,
  p_currency text DEFAULT NULL,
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
  v_currency text:=nullif(upper(btrim(coalesce(p_currency,''))),'');
  v_accounts jsonb;
  v_suppliers jsonb;
  v_receipts jsonb;
  v_payments jsonb;
  v_receipt_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for supplier payment workspace';
  END IF;
  IF (p_supplier_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.suppliers s WHERE s.id=p_supplier_id AND s.organization_id=v_org
      ))
     OR (v_currency IS NOT NULL AND v_currency !~ '^[A-Z]{3}$')
     OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment filter or pagination is invalid';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',m.id,'accounting_account_id',a.id,'account_code',a.code,'account_name',a.name,
    'settlement_kind',m.settlement_kind,'currency',m.currency,'display_name',m.display_name
  ) ORDER BY m.display_name,m.currency),'[]'::jsonb)
  INTO v_accounts
  FROM public.purchase_supplier_payment_settlement_accounts m
  JOIN public.accounting_accounts a
    ON a.id=m.accounting_account_id AND a.organization_id=m.organization_id
   AND a.is_active AND a.account_type='asset'
  WHERE m.organization_id=v_org AND m.is_active;

  SELECT coalesce(jsonb_agg(jsonb_build_object('id',s.id,'name',s.name) ORDER BY s.name),'[]'::jsonb)
  INTO v_suppliers FROM public.suppliers s WHERE s.organization_id=v_org;

  SELECT count(*)::integer INTO v_receipt_count
  FROM public.supplier_payment_open_receipts(v_org,p_supplier_id,v_currency);

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'receipt_id',q.receipt_id,'receipt_number',q.receipt_number,'purchase_order_number',q.purchase_order_number,
    'supplier_id',q.supplier_id,'supplier_name',q.supplier_name,'currency',q.currency,
    'receipt_date',q.receipt_date,'source_journal_entry_id',q.source_journal_entry_id,
    'source_journal_entry_number',q.source_journal_entry_number,'payable_account_id',q.payable_account_id,
    'payable_account_code',q.payable_account_code,'payable_account_name',q.payable_account_name,
    'source_amount',q.source_amount::text,'credit_note_total',q.credit_note_total::text,
    'reserved_payment_total',q.reserved_payment_total::text,'posted_payment_total',q.posted_payment_total::text,
    'outstanding_payable',q.outstanding_payable::text,'available_to_allocate',q.available_to_allocate::text
  ) ORDER BY q.receipt_date DESC,q.receipt_number DESC,q.receipt_id DESC),'[]'::jsonb)
  INTO v_receipts
  FROM (
    SELECT * FROM public.supplier_payment_open_receipts(v_org,p_supplier_id,v_currency)
    ORDER BY receipt_date DESC,receipt_number DESC,receipt_id DESC
    LIMIT p_limit OFFSET p_offset
  ) q;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'payment_id',p.id,'payment_number',p.payment_number::text,'supplier_id',p.supplier_id,
    'payment_date',p.payment_date,'amount',p.amount::text,'currency',p.currency,
    'payment_method',p.payment_method,'payment_reference',p.payment_reference,'status',p.status,
    'settlement_account_name',m.display_name,'payable_account_code',pa.code,
    'journal_entry_id',d.journal_entry_id,'journal_entry_number',j.entry_number::text,'journal_status',j.status,
    'reconciliation_status',latest.action,'reconciliation_reference',latest.evidence_reference
  ) ORDER BY p.payment_date DESC,p.payment_number DESC),'[]'::jsonb)
  INTO v_payments
  FROM (
    SELECT p.* FROM public.purchase_supplier_payments p
    WHERE p.organization_id=v_org AND (p_supplier_id IS NULL OR p.supplier_id=p_supplier_id)
      AND (v_currency IS NULL OR p.currency=v_currency)
    ORDER BY p.payment_date DESC,p.payment_number DESC LIMIT 100
  ) p
  JOIN public.purchase_supplier_payment_settlement_accounts m
    ON m.id=p.settlement_account_mapping_id AND m.organization_id=p.organization_id
  JOIN public.accounting_accounts pa
    ON pa.id=p.payable_account_id AND pa.organization_id=p.organization_id
  LEFT JOIN public.purchase_supplier_payment_accounting_drafts d
    ON d.payment_id=p.id AND d.organization_id=p.organization_id
  LEFT JOIN public.accounting_journal_entries j
    ON j.id=d.journal_entry_id AND j.organization_id=d.organization_id
  LEFT JOIN LATERAL (
    SELECT e.action,e.evidence_reference
    FROM public.purchase_supplier_payment_reconciliation_events e
    WHERE e.organization_id=p.organization_id AND e.payment_id=p.id
    ORDER BY e.created_at DESC,e.id DESC LIMIT 1
  ) latest ON true;

  RETURN pg_catalog.jsonb_build_object(
    'settlement_accounts',v_accounts,'suppliers',v_suppliers,'open_receipts',v_receipts,
    'receipt_count',v_receipt_count,'limit',p_limit,'offset',p_offset,
    'has_more',v_receipt_count>p_offset+p_limit,'payments',v_payments,
    'as_of_date',current_date
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_payment_workspace(uuid,text,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_payment_workspace(uuid,text,integer,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_purchase_supplier_payment(
  p_supplier_id uuid,
  p_payment_date date,
  p_amount numeric,
  p_currency text,
  p_payment_method text,
  p_settlement_account_mapping_id uuid,
  p_payment_reference text,
  p_allocations jsonb,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_currency text:=upper(btrim(coalesce(p_currency,'')));
  v_method text:=lower(btrim(coalesce(p_payment_method,'')));
  v_reference text:=btrim(coalesce(p_payment_reference,''));
  v_mapping public.purchase_supplier_payment_settlement_accounts%ROWTYPE;
  v_account public.accounting_accounts%ROWTYPE;
  v_supplier public.suppliers%ROWTYPE;
  v_payment public.purchase_supplier_payments%ROWTYPE;
  v_existing public.purchase_supplier_payments%ROWTYPE;
  v_item jsonb;
  v_receipt_id uuid;
  v_allocated_amount numeric(18,2);
  v_allocation_total numeric(18,2);
  v_allocation_count integer;
  v_unique_receipts integer;
  v_normalized_allocations jsonb;
  v_fingerprint text;
  v_payable_account_id uuid;
  v_open record;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to record supplier payment';
  END IF;
  IF p_supplier_id IS NULL OR p_payment_date IS NULL OR p_payment_date>current_date
     OR p_idempotency_key IS NULL OR p_settlement_account_mapping_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier, past-or-current payment date, settlement account and idempotency key are required';
  END IF;
  IF p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_amount<=0 OR p_amount>=10000000000000000 OR p_amount<>round(p_amount,2)
     OR v_currency !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment amount or currency is invalid';
  END IF;
  IF v_method NOT IN ('cash','bank_transfer','cheque')
     OR char_length(v_reference) NOT BETWEEN 3 AND 200 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment instrument and evidence reference are required';
  END IF;
  IF p_allocations IS NULL OR jsonb_typeof(p_allocations)<>'array'
     OR jsonb_array_length(p_allocations) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment requires between 1 and 100 receipt allocations';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_allocations) AS item(value) LOOP
    IF jsonb_typeof(v_item) IS DISTINCT FROM 'object'
       OR coalesce(v_item->>'receipt_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR coalesce(v_item->>'amount','') !~ '^(0|[1-9][0-9]{0,15})(\\.[0-9]{1,2})?$' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment allocation has an invalid receipt or exact amount';
    END IF;
    v_allocated_amount:=(v_item->>'amount')::numeric;
    IF v_allocated_amount<=0 OR v_allocated_amount>=10000000000000000 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment allocation amount must be positive and finite';
    END IF;
  END LOOP;

  SELECT jsonb_agg(jsonb_build_object('receipt_id',x.receipt_id::text,'amount',x.amount::text) ORDER BY x.receipt_id),
    count(*)::integer,count(DISTINCT x.receipt_id)::integer,coalesce(sum(x.amount),0)::numeric(18,2)
  INTO v_normalized_allocations,v_allocation_count,v_unique_receipts,v_allocation_total
  FROM (
    SELECT (item.value->>'receipt_id')::uuid AS receipt_id,(item.value->>'amount')::numeric(18,2) AS amount
    FROM jsonb_array_elements(p_allocations) AS item(value)
  ) x;
  IF v_allocation_count NOT BETWEEN 1 AND 100 OR v_unique_receipts<>v_allocation_count
     OR v_allocation_total<>p_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment allocations must be unique and sum exactly to the payment amount';
  END IF;
  v_fingerprint:=md5(jsonb_build_object(
    'supplier_id',p_supplier_id,'payment_date',p_payment_date,'amount',p_amount::text,
    'currency',v_currency,'payment_method',v_method,'settlement_account_mapping_id',p_settlement_account_mapping_id,
    'payment_reference',v_reference,'allocations',v_normalized_allocations
  )::text);

  SELECT p.* INTO v_existing FROM public.purchase_supplier_payments p
  WHERE p.organization_id=v_org AND p.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment idempotency key payload conflict';
    END IF;
    RETURN jsonb_build_object('payment_id',v_existing.id,'payment_number',v_existing.payment_number::text,
      'status',v_existing.status,'amount',v_existing.amount::text,'currency',v_existing.currency,'replayed',true);
  END IF;

  SELECT s.* INTO v_supplier FROM public.suppliers s
  WHERE s.id=p_supplier_id AND s.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier is not available in this organization';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_org::text||':supplier-payment:'||p_supplier_id::text,0));

  SELECT m.* INTO v_mapping
  FROM public.purchase_supplier_payment_settlement_accounts m
  JOIN public.accounting_accounts a
    ON a.id=m.accounting_account_id AND a.organization_id=m.organization_id
   AND a.is_active AND a.account_type='asset'
  WHERE m.id=p_settlement_account_mapping_id AND m.organization_id=v_org AND m.is_active
    AND m.currency=v_currency
    AND ((v_method='cash' AND m.settlement_kind='cash') OR (v_method IN ('bank_transfer','cheque') AND m.settlement_kind='bank'))
  FOR UPDATE OF m;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='selected cash or bank account is inactive, mismatched or not registered for this currency';
  END IF;
  SELECT a.* INTO v_account FROM public.accounting_accounts a
  WHERE a.id=v_mapping.accounting_account_id AND a.organization_id=v_org
    AND a.is_active AND a.account_type='asset' FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='settlement account is no longer an active asset account';
  END IF;

  PERFORM r.id
  FROM public.purchase_receipts r
  JOIN (
    SELECT DISTINCT (item.value->>'receipt_id')::uuid AS receipt_id
    FROM jsonb_array_elements(p_allocations) AS item(value)
  ) requested ON requested.receipt_id=r.id
  WHERE r.organization_id=v_org
  ORDER BY r.id
  FOR UPDATE OF r;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(v_normalized_allocations) AS item(value)
  LOOP
    v_receipt_id:=(v_item->>'receipt_id')::uuid;
    v_allocated_amount:=(v_item->>'amount')::numeric(18,2);
    SELECT o.* INTO v_open
    FROM public.supplier_payment_open_receipts(v_org,p_supplier_id,v_currency) o
    WHERE o.receipt_id=v_receipt_id;
    IF NOT FOUND OR v_open.available_to_allocate<0
       OR v_allocated_amount>v_open.available_to_allocate THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='one or more receipt balances are unavailable or insufficient for this supplier payment';
    END IF;
    IF v_payable_account_id IS NULL THEN
      v_payable_account_id:=v_open.payable_account_id;
    ELSIF v_payable_account_id IS DISTINCT FROM v_open.payable_account_id THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='split allocations by payable account; one supplier payment must use one payable ledger account';
    END IF;
  END LOOP;

  INSERT INTO public.purchase_supplier_payments(
    organization_id,supplier_id,payment_date,amount,currency,payment_method,payment_reference,
    settlement_account_mapping_id,settlement_account_id,payable_account_id,status,
    idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,p_supplier_id,p_payment_date,p_amount,v_currency,v_method,v_reference,
    v_mapping.id,v_account.id,v_payable_account_id,'recorded',
    p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_payment;

  FOR v_item IN
    SELECT value FROM jsonb_array_elements(v_normalized_allocations) AS item(value)
  LOOP
    v_receipt_id:=(v_item->>'receipt_id')::uuid;
    v_allocated_amount:=(v_item->>'amount')::numeric(18,2);
    SELECT o.* INTO v_open
    FROM public.supplier_payment_open_receipts(v_org,p_supplier_id,v_currency) o
    WHERE o.receipt_id=v_receipt_id;
    INSERT INTO public.purchase_supplier_payment_allocations(
      organization_id,payment_id,receipt_id,source_journal_entry_id,payable_account_id,allocated_amount,currency
    ) VALUES (
      v_org,v_payment.id,v_receipt_id,v_open.source_journal_entry_id,v_open.payable_account_id,v_allocated_amount,v_currency
    );
  END LOOP;

  INSERT INTO public.purchase_supplier_payment_events(organization_id,payment_id,actor_profile_id,action,details)
  VALUES (v_org,v_payment.id,v_actor,'recorded',jsonb_build_object(
    'payment_number',v_payment.payment_number::text,'amount',v_payment.amount::text,'currency',v_currency,
    'allocation_count',v_allocation_count,'settlement_account_id',v_account.id));
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'supplier_payment.recorded','supplier_payment',v_payment.id,'{}'::jsonb,
    jsonb_build_object('payment_number',v_payment.payment_number::text,'supplier_id',p_supplier_id,
      'amount',v_payment.amount::text,'currency',v_currency,'method',v_method,
      'payment_reference',v_reference,'allocation_count',v_allocation_count));
  RETURN jsonb_build_object('payment_id',v_payment.id,'payment_number',v_payment.payment_number::text,
    'status',v_payment.status,'amount',v_payment.amount::text,'currency',v_payment.currency,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.record_purchase_supplier_payment(uuid,date,numeric,text,text,uuid,text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_purchase_supplier_payment(uuid,date,numeric,text,text,uuid,text,jsonb,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.prepare_purchase_supplier_payment_journal_draft(
  p_payment_id uuid,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_payment public.purchase_supplier_payments%ROWTYPE;
  v_existing public.purchase_supplier_payment_accounting_drafts%ROWTYPE;
  v_journal public.accounting_journal_entries%ROWTYPE;
  v_reconciliation public.purchase_supplier_payment_reconciliation_events%ROWTYPE;
  v_expected_evidence_type text;
  v_open record;
  v_item record;
  v_allocated_total numeric(18,2):=0;
  v_fingerprint text;
  v_line_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to prepare supplier payment journal';
  END IF;
  IF p_payment_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment and journal idempotency key are required';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended(v_org::text||':supplier-payment-draft:'||p_payment_id::text,0));
  SELECT p.* INTO v_payment FROM public.purchase_supplier_payments p
  WHERE p.id=p_payment_id AND p.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier payment is not available in this organization';
  END IF;
  SELECT d.* INTO v_existing FROM public.purchase_supplier_payment_accounting_drafts d
  WHERE d.organization_id=v_org AND d.payment_id=v_payment.id;
  IF FOUND THEN
    SELECT j.* INTO v_journal FROM public.accounting_journal_entries j
    WHERE j.organization_id=v_org AND j.id=v_existing.journal_entry_id;
    RETURN jsonb_build_object('payment_id',v_payment.id,'journal_entry_id',v_journal.id,
      'journal_entry_number',v_journal.entry_number::text,'status',v_journal.status,'replayed',true);
  END IF;
  IF v_payment.status<>'recorded' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment must be recorded and not previously handed to the General Ledger';
  END IF;

  PERFORM r.id
  FROM public.purchase_receipts r
  JOIN public.purchase_supplier_payment_allocations a
    ON a.receipt_id=r.id AND a.organization_id=v_org AND a.payment_id=v_payment.id
  WHERE r.organization_id=v_org
  ORDER BY r.id
  FOR UPDATE OF r;

  FOR v_item IN
    SELECT a.receipt_id,a.source_journal_entry_id,a.payable_account_id,a.allocated_amount,a.currency
    FROM public.purchase_supplier_payment_allocations a
    WHERE a.organization_id=v_org AND a.payment_id=v_payment.id
    ORDER BY a.receipt_id
  LOOP
    SELECT o.* INTO v_open
    FROM public.supplier_payment_open_receipts(v_org,v_payment.supplier_id,v_payment.currency) o
    WHERE o.receipt_id=v_item.receipt_id;
    IF NOT FOUND OR v_open.available_to_allocate<0
       OR v_open.source_journal_entry_id IS DISTINCT FROM v_item.source_journal_entry_id
       OR v_open.payable_account_id IS DISTINCT FROM v_item.payable_account_id
       OR v_open.currency IS DISTINCT FROM v_item.currency THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment allocations no longer match verified posted receipt balances';
    END IF;
    v_allocated_total:=v_allocated_total+v_item.allocated_amount;
  END LOOP;
  IF v_allocated_total<>v_payment.amount OR v_allocated_total<=0 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment allocations do not equal the saved payment amount';
  END IF;

  -- A different finance actor must verify the exact instrument evidence before any liability-reducing journal is created.
  SELECT e.* INTO v_reconciliation
  FROM public.purchase_supplier_payment_reconciliation_events e
  WHERE e.organization_id=v_org AND e.payment_id=v_payment.id
  ORDER BY e.created_at DESC,e.id DESC
  LIMIT 1;
  v_expected_evidence_type := CASE
    WHEN v_payment.payment_method='cash' THEN 'cash_voucher'
    WHEN v_payment.payment_method='bank_transfer' THEN 'bank_statement_line'
    WHEN v_payment.payment_method='cheque' THEN 'cheque_clearance'
    ELSE NULL END;
  IF NOT FOUND OR v_reconciliation.action<>'matched'
     OR v_reconciliation.actor_profile_id=v_payment.created_by_profile_id
     OR v_reconciliation.observed_amount IS DISTINCT FROM v_payment.amount
     OR v_reconciliation.currency IS DISTINCT FROM v_payment.currency
     OR v_reconciliation.evidence_type IS DISTINCT FROM v_expected_evidence_type THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='a matching, independently reviewed settlement evidence event is required before journal handoff';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.accounting_accounts a
    WHERE a.id=v_payment.payable_account_id AND a.organization_id=v_org
      AND a.is_active AND a.account_type='liability'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.accounting_accounts a
    JOIN public.purchase_supplier_payment_settlement_accounts m
      ON m.accounting_account_id=a.id AND m.organization_id=a.organization_id
    WHERE m.id=v_payment.settlement_account_mapping_id AND m.organization_id=v_org
      AND m.is_active AND m.currency=v_payment.currency
      AND a.id=v_payment.settlement_account_id AND a.is_active AND a.account_type='asset'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payable or settlement account is inactive or invalid';
  END IF;

  SELECT count(DISTINCT a.receipt_id)::integer INTO v_line_count
  FROM public.purchase_supplier_payment_allocations a
  WHERE a.organization_id=v_org AND a.payment_id=v_payment.id;
  v_fingerprint:=md5(jsonb_build_object(
    'payment_id',v_payment.id,'amount',v_payment.amount::text,'currency',v_payment.currency,
    'payable_account_id',v_payment.payable_account_id,'settlement_account_id',v_payment.settlement_account_id,
    'allocations',(SELECT jsonb_agg(jsonb_build_object('receipt_id',a.receipt_id,'source_journal_entry_id',a.source_journal_entry_id,
       'allocated_amount',a.allocated_amount::text) ORDER BY a.receipt_id)
      FROM public.purchase_supplier_payment_allocations a
      WHERE a.organization_id=v_org AND a.payment_id=v_payment.id)
  )::text);
  IF EXISTS (SELECT 1 FROM public.accounting_journal_entries j
    WHERE j.organization_id=v_org AND j.idempotency_key=p_idempotency_key) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used';
  END IF;

  INSERT INTO public.accounting_journal_entries(
    organization_id,entry_date,description,source_type,source_reference,status,
    idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,v_payment.payment_date,
    left('سداد مورد رقم '||v_payment.payment_number::text,240),
    'purchase_supplier_payment',v_payment.payment_number::text,'draft',
    p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_journal;

  INSERT INTO public.accounting_journal_lines(
    organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
  ) VALUES (
    v_org,v_journal.id,1,v_payment.payable_account_id,v_payment.amount,0,
    'تخفيض ذمم المورد وفق سند السداد رقم '||v_payment.payment_number::text
  );
  INSERT INTO public.accounting_journal_lines(
    organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
  ) VALUES (
    v_org,v_journal.id,2,v_payment.settlement_account_id,0,v_payment.amount,
    'صرف من حساب التسوية وفق سند السداد رقم '||v_payment.payment_number::text
  );

  INSERT INTO public.purchase_supplier_payment_accounting_drafts(
    organization_id,payment_id,journal_entry_id,payable_account_id,settlement_account_id,
    source_amount,currency,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,v_payment.id,v_journal.id,v_payment.payable_account_id,v_payment.settlement_account_id,
    v_payment.amount,v_payment.currency,p_idempotency_key,v_fingerprint,v_actor
  );
  UPDATE public.purchase_supplier_payments SET status='journal_draft_created',updated_at=now()
  WHERE id=v_payment.id AND organization_id=v_org;
  INSERT INTO public.purchase_supplier_payment_events(organization_id,payment_id,actor_profile_id,action,details)
  VALUES (v_org,v_payment.id,v_actor,'journal_draft_created',jsonb_build_object(
    'journal_entry_id',v_journal.id,'journal_entry_number',v_journal.entry_number::text,
    'amount',v_payment.amount::text,'currency',v_payment.currency));
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'supplier_payment.journal_draft_created','supplier_payment',v_payment.id,
    jsonb_build_object('status','recorded'),
    jsonb_build_object('status','journal_draft_created','journal_entry_id',v_journal.id,
      'journal_entry_number',v_journal.entry_number::text));
  RETURN jsonb_build_object('payment_id',v_payment.id,'journal_entry_id',v_journal.id,
    'journal_entry_number',v_journal.entry_number::text,'status',v_journal.status,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.prepare_purchase_supplier_payment_journal_draft(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.prepare_purchase_supplier_payment_journal_draft(uuid,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.void_purchase_supplier_payment(
  p_payment_id uuid,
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
  v_reason text:=btrim(coalesce(p_reason,''));
  v_payment public.purchase_supplier_payments%ROWTYPE;
  v_journal_status text;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='administrator or manager permission required to void supplier payment';
  END IF;
  IF p_payment_id IS NULL OR char_length(v_reason) NOT BETWEEN 5 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment identifier and void reason are required';
  END IF;
  SELECT p.* INTO v_payment FROM public.purchase_supplier_payments p
  WHERE p.id=p_payment_id AND p.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier payment is not available in this organization';
  END IF;
  IF v_payment.status='void' THEN
    IF v_payment.void_reason IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='voided supplier payment reason is immutable';
    END IF;
    RETURN jsonb_build_object('payment_id',v_payment.id,'status','void','replayed',true);
  END IF;
  IF v_payment.status='journal_draft_created' THEN
    SELECT j.status INTO v_journal_status
    FROM public.purchase_supplier_payment_accounting_drafts d
    JOIN public.accounting_journal_entries j
      ON j.id=d.journal_entry_id AND j.organization_id=d.organization_id
    WHERE d.organization_id=v_org AND d.payment_id=v_payment.id;
    IF v_journal_status IS DISTINCT FROM 'void' THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='void the related General Ledger draft before voiding this supplier payment source';
    END IF;
  END IF;

  UPDATE public.purchase_supplier_payments SET status='void',voided_by_profile_id=v_actor,
    voided_at=now(),void_reason=v_reason,updated_at=now()
  WHERE id=v_payment.id AND organization_id=v_org;
  INSERT INTO public.purchase_supplier_payment_events(organization_id,payment_id,actor_profile_id,action,reason,details)
  VALUES (v_org,v_payment.id,v_actor,'voided',v_reason,jsonb_build_object('previous_status',v_payment.status));
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'supplier_payment.voided','supplier_payment',v_payment.id,
    jsonb_build_object('status',v_payment.status),
    jsonb_build_object('status','void','reason',v_reason,'voided_at',now()));
  RETURN jsonb_build_object('payment_id',v_payment.id,'status','void','replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.void_purchase_supplier_payment(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.void_purchase_supplier_payment(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.reconcile_purchase_supplier_payment(
  p_payment_id uuid,
  p_action text,
  p_evidence_type text,
  p_evidence_reference text,
  p_observed_amount numeric,
  p_currency text,
  p_reason text,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_payment public.purchase_supplier_payments%ROWTYPE;
  v_existing public.purchase_supplier_payment_reconciliation_events%ROWTYPE;
  v_action text:=lower(btrim(coalesce(p_action,'')));
  v_evidence_type text:=lower(btrim(coalesce(p_evidence_type,'')));
  v_reference text:=btrim(coalesce(p_evidence_reference,''));
  v_currency text:=upper(btrim(coalesce(p_currency,'')));
  v_reason text:=nullif(btrim(coalesce(p_reason,'')),'');
  v_fingerprint text;
  v_required_evidence text;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to reconcile supplier payment';
  END IF;
  IF p_payment_id IS NULL OR p_idempotency_key IS NULL
     OR v_action NOT IN ('matched','exception')
     OR char_length(v_reference) NOT BETWEEN 3 AND 200
     OR v_currency !~ '^[A-Z]{3}$'
     OR p_observed_amount IS NULL OR p_observed_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_observed_amount<0 OR p_observed_amount>=10000000000000000
     OR p_observed_amount<>round(p_observed_amount,2)
     OR (v_action='exception' AND char_length(coalesce(v_reason,'')) NOT BETWEEN 3 AND 500)
     OR (v_action='matched' AND v_reason IS NOT NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment reconciliation evidence is invalid';
  END IF;
  SELECT p.* INTO v_payment FROM public.purchase_supplier_payments p
  WHERE p.id=p_payment_id AND p.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier payment is not available in this organization';
  END IF;
  IF v_payment.created_by_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier payment reconciliation requires a different finance actor';
  END IF;
  v_required_evidence:=CASE
    WHEN v_payment.payment_method='cash' THEN 'cash_voucher'
    WHEN v_payment.payment_method='bank_transfer' THEN 'bank_statement_line'
    WHEN v_payment.payment_method='cheque' THEN 'cheque_clearance'
    ELSE NULL END;
  IF v_evidence_type IS DISTINCT FROM v_required_evidence THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reconciliation evidence type does not match the saved payment instrument';
  END IF;
  IF v_currency IS DISTINCT FROM v_payment.currency
     OR (v_action='matched' AND p_observed_amount IS DISTINCT FROM v_payment.amount) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='matched supplier payment amount and currency must equal the saved source payment';
  END IF;
  v_fingerprint:=md5(jsonb_build_object(
    'payment_id',v_payment.id,'action',v_action,'evidence_type',v_evidence_type,
    'evidence_reference',v_reference,'observed_amount',p_observed_amount::text,
    'currency',v_currency,'reason',v_reason
  )::text);
  SELECT e.* INTO v_existing FROM public.purchase_supplier_payment_reconciliation_events e
  WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payment reconciliation idempotency payload conflict';
    END IF;
    RETURN jsonb_build_object('payment_id',v_payment.id,'action',v_existing.action,
      'evidence_reference',v_existing.evidence_reference,'replayed',true);
  END IF;
  IF v_payment.status<>'recorded' THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='new reconciliation evidence must be recorded before the General Ledger handoff';
  END IF;

  INSERT INTO public.purchase_supplier_payment_reconciliation_events(
    organization_id,payment_id,actor_profile_id,action,evidence_type,evidence_reference,
    observed_amount,currency,reason,idempotency_key,payload_fingerprint
  ) VALUES (
    v_org,v_payment.id,v_actor,v_action,v_evidence_type,v_reference,
    p_observed_amount,v_currency,v_reason,p_idempotency_key,v_fingerprint
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (v_org,v_actor,'supplier_payment.reconciliation_'||v_action,'supplier_payment',v_payment.id,'{}'::jsonb,
    jsonb_build_object('evidence_type',v_evidence_type,'evidence_reference',v_reference,
      'observed_amount',p_observed_amount::text,'currency',v_currency,'reason',v_reason));
  RETURN jsonb_build_object('payment_id',v_payment.id,'action',v_action,
    'evidence_reference',v_reference,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.reconcile_purchase_supplier_payment(uuid,text,text,text,numeric,text,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.reconcile_purchase_supplier_payment(uuid,text,text,text,numeric,text,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_supplier_account_activity(
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL,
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
  v_result jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for supplier account activity';
  END IF;
  IF (p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to)
     OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier account activity date range or pagination is invalid';
  END IF;

  WITH activity AS MATERIALIZED (
    SELECT
      e.id AS journal_entry_id,e.entry_number::text AS journal_entry_number,e.entry_date,e.description,
      'purchase_receipt'::text AS source_type,'إيصال استلام '||r.receipt_number AS document_reference,
      r.receipt_number AS receipt_number,po.purchase_order_number,s.id AS supplier_id,s.name AS supplier_name,
      posting.source_currency AS currency,account.id AS payable_account_id,
      account.code AS payable_account_code,account.name AS payable_account_name,
      source_lines.payable_debit AS debit,source_lines.payable_credit AS credit
    FROM public.purchase_receipt_accounting_postings posting
    JOIN public.purchase_receipts r ON r.id=posting.receipt_id AND r.organization_id=posting.organization_id
    JOIN public.purchase_orders po ON po.id=r.purchase_order_id AND po.organization_id=r.organization_id
    JOIN public.suppliers s ON s.id=po.supplier_id AND s.organization_id=po.organization_id
    JOIN public.accounting_journal_entries e ON e.id=posting.journal_entry_id AND e.organization_id=posting.organization_id
    JOIN LATERAL (
      SELECT count(*)::integer AS line_count,
        coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
        coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
        coalesce(sum(l.debit) FILTER (WHERE l.account_id=posting.payable_account_id),0)::numeric(18,2) AS payable_debit,
        coalesce(sum(l.credit) FILTER (WHERE l.account_id=posting.payable_account_id),0)::numeric(18,2) AS payable_credit
      FROM public.accounting_journal_lines l
      WHERE l.organization_id=e.organization_id AND l.journal_entry_id=e.id
    ) source_lines ON source_lines.line_count=2 AND source_lines.debit_total=posting.source_amount
      AND source_lines.credit_total=posting.source_amount AND source_lines.payable_debit=0
      AND source_lines.payable_credit=posting.source_amount
    JOIN public.accounting_accounts account
      ON account.id=posting.payable_account_id AND account.organization_id=posting.organization_id
     AND account.is_active AND account.account_type='liability'
    WHERE posting.organization_id=v_org AND e.status='posted' AND e.source_type='purchase_receipt'
      AND e.source_reference=r.receipt_number
      AND (p_from IS NULL OR e.entry_date>=p_from) AND (p_to IS NULL OR e.entry_date<=p_to)
      AND NOT EXISTS (SELECT 1 FROM public.accounting_journal_reversals reversal
        WHERE reversal.organization_id=v_org
          AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id))

    UNION ALL

    SELECT
      e.id,e.entry_number::text,e.entry_date,e.description,
      'purchase_supplier_credit_note'::text,
      'إشعار دائن '||note.supplier_credit_note_number||' مقابل مرتجع '||sr.return_number,
      receipt.receipt_number,po.purchase_order_number,supplier.id,supplier.name,draft.currency,
      account.id,account.code,account.name,note_lines.payable_debit,note_lines.payable_credit
    FROM public.purchase_supplier_credit_note_accounting_drafts draft
    JOIN public.purchase_supplier_credit_notes note
      ON note.id=draft.credit_note_id AND note.organization_id=draft.organization_id
    JOIN public.purchase_supplier_returns sr
      ON sr.id=draft.supplier_return_id AND sr.organization_id=draft.organization_id AND sr.status='posted'
    JOIN public.purchase_receipts receipt
      ON receipt.id=draft.source_receipt_id AND receipt.organization_id=draft.organization_id
    JOIN public.purchase_orders po ON po.id=sr.purchase_order_id AND po.organization_id=sr.organization_id
    JOIN public.suppliers supplier ON supplier.id=sr.supplier_id AND supplier.organization_id=sr.organization_id
      AND supplier.id=note.supplier_id
    JOIN public.accounting_journal_entries source_journal
      ON source_journal.id=draft.source_journal_entry_id AND source_journal.organization_id=draft.organization_id
     AND source_journal.status='posted' AND source_journal.source_type='purchase_receipt'
     AND source_journal.source_reference=receipt.receipt_number
    JOIN public.accounting_journal_entries e
      ON e.id=draft.journal_entry_id AND e.organization_id=draft.organization_id
     AND e.status='posted' AND e.source_type='purchase_supplier_credit_note'
     AND e.source_reference=note.supplier_credit_note_number
    JOIN LATERAL (
      SELECT count(*)::integer AS line_count,
        coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
        coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
        coalesce(sum(l.debit) FILTER (WHERE l.account_id=draft.payable_account_id),0)::numeric(18,2) AS payable_debit,
        coalesce(sum(l.credit) FILTER (WHERE l.account_id=draft.payable_account_id),0)::numeric(18,2) AS payable_credit
      FROM public.accounting_journal_lines l
      WHERE l.organization_id=e.organization_id AND l.journal_entry_id=e.id
    ) note_lines ON note_lines.line_count BETWEEN 2 AND 3 AND note_lines.debit_total=draft.actual_amount
      AND note_lines.credit_total=draft.actual_amount AND note_lines.payable_debit=draft.actual_amount
      AND note_lines.payable_credit=0
    JOIN public.accounting_accounts account
      ON account.id=draft.payable_account_id AND account.organization_id=draft.organization_id
     AND account.is_active AND account.account_type='liability'
    WHERE draft.organization_id=v_org AND note.status='journal_draft_created'
      AND draft.currency=note.currency AND draft.actual_amount=note.actual_amount
      AND (p_from IS NULL OR e.entry_date>=p_from) AND (p_to IS NULL OR e.entry_date<=p_to)
      AND NOT EXISTS (SELECT 1 FROM public.accounting_journal_reversals reversal
        WHERE reversal.organization_id=v_org
          AND (reversal.original_journal_entry_id=source_journal.id OR reversal.reversal_journal_entry_id=source_journal.id))
      AND NOT EXISTS (SELECT 1 FROM public.accounting_journal_reversals reversal
        WHERE reversal.organization_id=v_org
          AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id))

    UNION ALL

    SELECT
      e.id,e.entry_number::text,e.entry_date,e.description,
      'purchase_supplier_payment'::text,
      'سند دفع مورد '||payment.payment_number::text||' · '||payment.payment_reference,
      '—'::text,'—'::text,s.id,s.name,payment.currency,account.id,account.code,account.name,
      payment.amount::numeric(18,2),0::numeric(18,2)
    FROM public.purchase_supplier_payment_accounting_drafts draft
    JOIN public.purchase_supplier_payments payment
      ON payment.id=draft.payment_id AND payment.organization_id=draft.organization_id
    JOIN public.suppliers s ON s.id=payment.supplier_id AND s.organization_id=payment.organization_id
    JOIN public.accounting_journal_entries e
      ON e.id=draft.journal_entry_id AND e.organization_id=draft.organization_id
     AND e.status='posted' AND e.source_type='purchase_supplier_payment'
     AND e.source_reference=payment.payment_number::text
    JOIN public.accounting_accounts account
      ON account.id=payment.payable_account_id AND account.organization_id=payment.organization_id
     AND account.is_active AND account.account_type='liability'
    JOIN LATERAL (
      SELECT count(*)::integer AS line_count,
        coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
        coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
        coalesce(sum(l.debit) FILTER (WHERE l.account_id=payment.payable_account_id),0)::numeric(18,2) AS payable_debit,
        coalesce(sum(l.credit) FILTER (WHERE l.account_id=payment.settlement_account_id),0)::numeric(18,2) AS settlement_credit
      FROM public.accounting_journal_lines l
      WHERE l.organization_id=e.organization_id AND l.journal_entry_id=e.id
    ) payment_lines ON payment_lines.line_count=2 AND payment_lines.debit_total=payment.amount
      AND payment_lines.credit_total=payment.amount AND payment_lines.payable_debit=payment.amount
      AND payment_lines.settlement_credit=payment.amount
    WHERE draft.organization_id=v_org AND payment.status='journal_draft_created'
      AND draft.payable_account_id=payment.payable_account_id
      AND draft.settlement_account_id=payment.settlement_account_id
      AND draft.source_amount=payment.amount AND draft.currency=payment.currency
      AND (p_from IS NULL OR e.entry_date>=p_from) AND (p_to IS NULL OR e.entry_date<=p_to)
      AND NOT EXISTS (SELECT 1 FROM public.accounting_journal_reversals reversal
        WHERE reversal.organization_id=v_org
          AND (reversal.original_journal_entry_id=e.id OR reversal.reversal_journal_entry_id=e.id))
      AND NOT EXISTS (
        SELECT 1 FROM public.purchase_supplier_payment_allocations allocation
        WHERE allocation.organization_id=v_org AND allocation.payment_id=payment.id
          AND NOT EXISTS (
            SELECT 1 FROM public.supplier_payment_open_receipts(v_org,payment.supplier_id,payment.currency) open_receipt
            WHERE open_receipt.receipt_id=allocation.receipt_id
              AND open_receipt.source_journal_entry_id=allocation.source_journal_entry_id
              AND open_receipt.payable_account_id=allocation.payable_account_id
          )
      )
  ),
  supplier_totals AS (
    SELECT supplier_id,supplier_name,currency,count(*)::integer AS activity_count,
      sum(debit)::numeric(18,2) AS debit_total,sum(credit)::numeric(18,2) AS credit_total,
      (sum(credit)-sum(debit))::numeric(18,2) AS net_credit_movement,
      max(entry_date) AS last_activity_date
    FROM activity GROUP BY supplier_id,supplier_name,currency
  ),
  source_counts AS (
    SELECT supplier.id AS supplier_id,posting.source_currency AS currency,count(*)::integer AS source_count
    FROM public.purchase_receipt_accounting_postings posting
    JOIN public.purchase_receipts receipt
      ON receipt.id=posting.receipt_id AND receipt.organization_id=posting.organization_id
    JOIN public.purchase_orders po ON po.id=receipt.purchase_order_id AND po.organization_id=receipt.organization_id
    JOIN public.suppliers supplier ON supplier.id=po.supplier_id AND supplier.organization_id=po.organization_id
    WHERE posting.organization_id=v_org
    GROUP BY supplier.id,posting.source_currency
  ),
  verified_balances AS (
    SELECT supplier_id,supplier_name,currency,count(*)::integer AS verified_count,
      sum(outstanding_payable)::numeric(18,2) AS remaining_payable,
      sum(reserved_payment_total-posted_payment_total)::numeric(18,2) AS pending_payment_amount,
      sum(available_to_allocate)::numeric(18,2) AS available_to_allocate
    FROM public.supplier_payment_open_receipts(v_org,NULL,NULL)
    GROUP BY supplier_id,supplier_name,currency
  ),
  supplier_balances AS (
    SELECT counts.supplier_id,counts.currency,counts.source_count,
      coalesce(balance.verified_count,0)::integer AS verified_count,
      counts.source_count=coalesce(balance.verified_count,0) AS balance_complete,
      CASE WHEN counts.source_count=coalesce(balance.verified_count,0) AND counts.source_count>0
        THEN balance.remaining_payable ELSE NULL END AS remaining_payable,
      CASE WHEN counts.source_count=coalesce(balance.verified_count,0) AND counts.source_count>0
        THEN balance.pending_payment_amount ELSE NULL END AS pending_payment_amount,
      CASE WHEN counts.source_count=coalesce(balance.verified_count,0) AND counts.source_count>0
        THEN balance.available_to_allocate ELSE NULL END AS available_to_allocate
    FROM source_counts counts
    LEFT JOIN verified_balances balance
      ON balance.supplier_id=counts.supplier_id AND balance.currency=counts.currency
  ),
  currency_balances AS (
    SELECT currency,sum(source_count)::integer AS source_count,sum(verified_count)::integer AS verified_count,
      CASE WHEN sum(source_count)=sum(verified_count) AND sum(source_count)>0
        THEN sum(remaining_payable)::numeric(18,2) ELSE NULL END AS remaining_payable,
      CASE WHEN sum(source_count)=sum(verified_count) AND sum(source_count)>0
        THEN sum(pending_payment_amount)::numeric(18,2) ELSE NULL END AS pending_payment_amount,
      CASE WHEN sum(source_count)=sum(verified_count) AND sum(source_count)>0
        THEN sum(available_to_allocate)::numeric(18,2) ELSE NULL END AS available_to_allocate
    FROM supplier_balances GROUP BY currency
  ),
  entry_page AS (
    SELECT * FROM activity
    ORDER BY entry_date DESC,journal_entry_number DESC,journal_entry_id DESC
    LIMIT p_limit OFFSET p_offset
  )
  SELECT jsonb_build_object(
    'suppliers',coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'supplier_id',t.supplier_id,'supplier_name',t.supplier_name,'currency',t.currency,
        'activity_count',t.activity_count,'debit_total',t.debit_total::text,'credit_total',t.credit_total::text,
        'net_credit_movement',t.net_credit_movement::text,'last_activity_date',t.last_activity_date,
        'remaining_payable',b.remaining_payable::text,'pending_payment_amount',b.pending_payment_amount::text,
        'available_to_allocate',b.available_to_allocate::text,'balance_complete',coalesce(b.balance_complete,false)
      ) ORDER BY t.supplier_name,t.currency)
      FROM supplier_totals t LEFT JOIN supplier_balances b
        ON b.supplier_id=t.supplier_id AND b.currency=t.currency
    ),'[]'::jsonb),
    'currency_totals',coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'currency',c.currency,'debit_total',c.debit_total::text,'credit_total',c.credit_total::text,
        'net_credit_movement',c.net_credit_movement::text,'activity_count',c.activity_count,
        'remaining_payable',b.remaining_payable::text,'pending_payment_amount',b.pending_payment_amount::text,
        'available_to_allocate',b.available_to_allocate::text,
        'balance_complete',(b.source_count=b.verified_count AND b.source_count>0)
      ) ORDER BY c.currency)
      FROM (
        SELECT currency,sum(debit)::numeric(18,2) AS debit_total,sum(credit)::numeric(18,2) AS credit_total,
          (sum(credit)-sum(debit))::numeric(18,2) AS net_credit_movement,count(*)::integer AS activity_count
        FROM activity GROUP BY currency
      ) c LEFT JOIN currency_balances b ON b.currency=c.currency
    ),'[]'::jsonb),
    'entries',coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'journal_entry_id',p.journal_entry_id,'journal_entry_number',p.journal_entry_number,
        'entry_date',p.entry_date,'description',p.description,'source_type',p.source_type,
        'document_reference',p.document_reference,'receipt_number',p.receipt_number,
        'purchase_order_number',p.purchase_order_number,'supplier_id',p.supplier_id,
        'supplier_name',p.supplier_name,'currency',p.currency,'payable_account_id',p.payable_account_id,
        'payable_account_code',p.payable_account_code,'payable_account_name',p.payable_account_name,
        'debit',p.debit::text,'credit',p.credit::text
      ) ORDER BY p.entry_date DESC,p.journal_entry_number DESC,p.journal_entry_id DESC)
      FROM entry_page p
    ),'[]'::jsonb),
    'entry_count',(SELECT count(*)::integer FROM activity),'limit',p_limit,'offset',p_offset,
    'has_more',(SELECT count(*) FROM activity)>p_offset+p_limit,
    'as_of_date',current_date,'settlement_included',true,
    'balance_scope','posted receipt, supplier credit-note and supplier-payment journals only; supplier invoices outside this source model are not included'
  ) INTO v_result;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_supplier_account_activity(date,date,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_supplier_account_activity(date,date,integer,integer) TO authenticated;
COMMENT ON FUNCTION public.fetch_supplier_account_activity(date,date,integer,integer) IS
  'Finance-only tenant-scoped supplier activity from verified POSTED receipt, supplier credit-note and supplier payment journals. Remaining payable is reported only when every receipt accounting posting for that supplier/currency is verified. Includes only receipt-linked source liabilities, not unrecorded supplier invoices or external bank-feed data.';

-- SOURCE: 20261105240000_supplier_invoice_three_way_matching.sql
CREATE UNIQUE INDEX IF NOT EXISTS purchase_supplier_invoice_purchase_order_org_id_uq
  ON public.purchase_orders(organization_id,id);
CREATE UNIQUE INDEX IF NOT EXISTS purchase_supplier_invoice_purchase_order_item_org_id_uq
  ON public.purchase_order_items(organization_id,id);
CREATE UNIQUE INDEX IF NOT EXISTS purchase_supplier_invoice_receipt_item_org_id_uq
  ON public.purchase_receipt_items(organization_id,id);
CREATE TABLE public.purchase_supplier_invoices (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  purchase_order_id uuid NOT NULL,
  supplier_id uuid NOT NULL,
  supplier_invoice_number text NOT NULL CHECK (char_length(btrim(supplier_invoice_number)) BETWEEN 1 AND 80),
  invoice_date date NOT NULL,
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  merchandise_subtotal numeric(18,2) NOT NULL CHECK (merchandise_subtotal > 0 AND merchandise_subtotal < 10000000000000000),
  tax_amount numeric(18,2) NOT NULL CHECK (tax_amount >= 0 AND tax_amount < 10000000000000000),
  invoice_total_amount numeric(18,2) NOT NULL CHECK (invoice_total_amount > 0 AND invoice_total_amount < 10000000000000000),
  expected_merchandise_subtotal numeric(18,2) NOT NULL CHECK (expected_merchandise_subtotal >= 0 AND expected_merchandise_subtotal < 10000000000000000),
  merchandise_variance_amount numeric(18,2) NOT NULL,
  match_status text NOT NULL CHECK (match_status IN ('matched','variance_pending','variance_approved','variance_rejected')),
  tax_accounting_status text NOT NULL CHECK (tax_accounting_status IN ('not_required','pending')),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  reviewed_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  reviewed_at timestamptz,
  review_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,idempotency_key),
  FOREIGN KEY (organization_id,purchase_order_id)
    REFERENCES public.purchase_orders(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,supplier_id)
    REFERENCES public.suppliers(organization_id,id) ON DELETE RESTRICT,
  CHECK (invoice_total_amount = merchandise_subtotal + tax_amount),
  CHECK (merchandise_variance_amount = merchandise_subtotal - expected_merchandise_subtotal),
  CHECK ((tax_amount=0 AND tax_accounting_status='not_required')
      OR (tax_amount>0 AND tax_accounting_status='pending')),
  CHECK (
    (match_status IN ('matched','variance_pending')
      AND reviewed_by_profile_id IS NULL AND reviewed_at IS NULL AND review_reason IS NULL)
    OR
    (match_status IN ('variance_approved','variance_rejected')
      AND reviewed_by_profile_id IS NOT NULL AND reviewed_at IS NOT NULL
      AND char_length(btrim(coalesce(review_reason,''))) BETWEEN 3 AND 500)
  )
);
GRANT ALL ON TABLE public."purchase_supplier_invoices" TO service_role;
CREATE UNIQUE INDEX purchase_supplier_invoices_supplier_number_uq
  ON public.purchase_supplier_invoices(organization_id,supplier_id,lower(supplier_invoice_number));
CREATE INDEX purchase_supplier_invoices_po_date_idx
  ON public.purchase_supplier_invoices(organization_id,purchase_order_id,invoice_date DESC,created_at DESC);
CREATE INDEX purchase_supplier_invoices_match_queue_idx
  ON public.purchase_supplier_invoices(organization_id,match_status,created_at DESC,id);
CREATE TABLE public.purchase_supplier_invoice_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  invoice_id uuid NOT NULL,
  receipt_id uuid NOT NULL,
  receipt_item_id uuid NOT NULL,
  purchase_order_item_id uuid NOT NULL,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  item_code_snapshot text NOT NULL,
  product_name_snapshot text NOT NULL,
  unit_snapshot text,
  source_received_quantity numeric(15,3) NOT NULL CHECK (source_received_quantity > 0),
  invoiced_quantity numeric(15,3) NOT NULL CHECK (invoiced_quantity > 0 AND invoiced_quantity <= source_received_quantity),
  ordered_unit_cost numeric(15,2) NOT NULL CHECK (ordered_unit_cost >= 0),
  received_unit_cost numeric(15,2) NOT NULL CHECK (received_unit_cost >= 0),
  invoiced_unit_cost numeric(15,2) NOT NULL CHECK (invoiced_unit_cost >= 0),
  expected_line_total numeric(18,2) NOT NULL CHECK (expected_line_total >= 0 AND expected_line_total < 10000000000000000),
  actual_line_total numeric(18,2) NOT NULL CHECK (actual_line_total >= 0 AND actual_line_total < 10000000000000000),
  price_match boolean NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,invoice_id)
    REFERENCES public.purchase_supplier_invoices(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,receipt_id)
    REFERENCES public.purchase_receipts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,receipt_item_id)
    REFERENCES public.purchase_receipt_items(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,purchase_order_item_id)
    REFERENCES public.purchase_order_items(organization_id,id) ON DELETE RESTRICT,
  UNIQUE (organization_id,invoice_id,receipt_item_id),
  CHECK (price_match = (
    invoiced_unit_cost=ordered_unit_cost
    AND ordered_unit_cost=received_unit_cost
    AND actual_line_total=expected_line_total
  ))
);
GRANT ALL ON TABLE public."purchase_supplier_invoice_lines" TO service_role;
CREATE INDEX purchase_supplier_invoice_lines_receipt_idx
  ON public.purchase_supplier_invoice_lines(organization_id,receipt_item_id,invoice_id);
CREATE INDEX purchase_supplier_invoice_lines_invoice_idx
  ON public.purchase_supplier_invoice_lines(organization_id,invoice_id,receipt_id);
CREATE TABLE public.purchase_supplier_invoice_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  invoice_id uuid NOT NULL,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  action text NOT NULL CHECK (action IN ('recorded_matched','recorded_variance_pending','variance_approved','variance_rejected')),
  reason text,
  details jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (organization_id,invoice_id)
    REFERENCES public.purchase_supplier_invoices(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."purchase_supplier_invoice_events" TO service_role;
CREATE INDEX purchase_supplier_invoice_events_history_idx
  ON public.purchase_supplier_invoice_events(organization_id,invoice_id,created_at,id);
ALTER TABLE public.purchase_supplier_invoices ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_invoice_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.purchase_supplier_invoice_events ENABLE ROW LEVEL SECURITY;
CREATE POLICY purchase_supplier_invoices_finance_read
  ON public.purchase_supplier_invoices FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY purchase_supplier_invoice_lines_finance_read
  ON public.purchase_supplier_invoice_lines FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY purchase_supplier_invoice_events_finance_read
  ON public.purchase_supplier_invoice_events FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
GRANT SELECT ON public.purchase_supplier_invoices,public.purchase_supplier_invoice_lines,
  public.purchase_supplier_invoice_events TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.purchase_supplier_invoices,public.purchase_supplier_invoice_lines,
  public.purchase_supplier_invoice_events FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_purchase_supplier_invoice_source()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  IF ROW(
    OLD.organization_id,OLD.purchase_order_id,OLD.supplier_id,OLD.supplier_invoice_number,
    OLD.invoice_date,OLD.currency,OLD.merchandise_subtotal,OLD.tax_amount,OLD.invoice_total_amount,
    OLD.expected_merchandise_subtotal,OLD.merchandise_variance_amount,OLD.tax_accounting_status,
    OLD.idempotency_key,OLD.payload_fingerprint,OLD.created_by_profile_id,OLD.created_at
  ) IS DISTINCT FROM ROW(
    NEW.organization_id,NEW.purchase_order_id,NEW.supplier_id,NEW.supplier_invoice_number,
    NEW.invoice_date,NEW.currency,NEW.merchandise_subtotal,NEW.tax_amount,NEW.invoice_total_amount,
    NEW.expected_merchandise_subtotal,NEW.merchandise_variance_amount,NEW.tax_accounting_status,
    NEW.idempotency_key,NEW.payload_fingerprint,NEW.created_by_profile_id,NEW.created_at
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice source evidence is immutable';
  END IF;
  IF OLD.match_status IS DISTINCT FROM NEW.match_status THEN
    IF OLD.match_status<>'variance_pending'
       OR NEW.match_status NOT IN ('variance_approved','variance_rejected')
       OR NEW.reviewed_by_profile_id IS NULL OR NEW.reviewed_at IS NULL
       OR char_length(btrim(coalesce(NEW.review_reason,''))) NOT BETWEEN 3 AND 500 THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice match status requires an explicit controlled variance decision';
    END IF;
  ELSIF ROW(OLD.reviewed_by_profile_id,OLD.reviewed_at,OLD.review_reason)
      IS DISTINCT FROM ROW(NEW.reviewed_by_profile_id,NEW.reviewed_at,NEW.review_reason) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice review evidence is immutable';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE TRIGGER purchase_supplier_invoice_source_guard
  BEFORE UPDATE ON public.purchase_supplier_invoices
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_invoice_source();
CREATE OR REPLACE FUNCTION public.guard_purchase_supplier_invoice_history()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice line and review history is append-only';
END;
$function$;
CREATE TRIGGER purchase_supplier_invoice_lines_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_invoice_lines
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_invoice_history();
CREATE TRIGGER purchase_supplier_invoice_events_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_invoice_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_invoice_history();
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_invoice_workspace(
  p_purchase_order_id uuid DEFAULT NULL,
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
  v_orders jsonb;
  v_receivable_lines jsonb;
  v_invoices jsonb;
  v_invoice_count integer;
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
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice filter or pagination is invalid';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',po.id,'purchase_order_number',po.purchase_order_number,'supplier_id',s.id,
    'supplier_name',s.name,'status',po.status,'currency',org.currency
  ) ORDER BY po.created_at DESC,po.purchase_order_number DESC),'[]'::jsonb)
  INTO v_orders
  FROM public.purchase_orders po
  JOIN public.suppliers s ON s.id=po.supplier_id
  JOIN public.organizations org ON org.id=po.organization_id
  WHERE po.organization_id=v_org AND po.status IN ('submitted','partially_received','received')
    AND (p_purchase_order_id IS NULL OR po.id=p_purchase_order_id)
    AND EXISTS (
      SELECT 1 FROM public.purchase_receipts r
      JOIN public.purchase_receipt_items ri ON ri.receipt_id=r.id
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
    JOIN public.suppliers s ON s.id=po.supplier_id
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
  WHERE i.organization_id=v_org
    AND (p_purchase_order_id IS NULL OR i.purchase_order_id=p_purchase_order_id);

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
    JOIN public.suppliers s ON s.id=i.supplier_id
    WHERE i.organization_id=v_org AND (p_purchase_order_id IS NULL OR i.purchase_order_id=p_purchase_order_id)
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
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_invoice_workspace(uuid,integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_invoice_workspace(uuid,integer,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_purchase_supplier_invoice(
  p_purchase_order_id uuid,
  p_supplier_invoice_number text,
  p_invoice_date date,
  p_merchandise_subtotal numeric,
  p_tax_amount numeric,
  p_invoice_total_amount numeric,
  p_lines jsonb,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_po public.purchase_orders%ROWTYPE;
  v_supplier public.suppliers%ROWTYPE;
  v_currency text;
  v_number text:=btrim(coalesce(p_supplier_invoice_number,''));
  v_item jsonb;
  v_receipt_item_id uuid;
  v_quantity numeric(15,3);
  v_invoice_unit_cost numeric(15,2);
  v_actual_line_total numeric(18,2);
  v_expected_line_total numeric(18,2);
  v_source record;
  v_previously_invoiced numeric(15,3);
  v_normalized_lines jsonb;
  v_line_count integer;
  v_unique_count integer;
  v_actual_subtotal numeric(18,2):=0;
  v_expected_subtotal numeric(18,2):=0;
  v_all_prices_match boolean:=true;
  v_match_status text;
  v_tax_accounting_status text;
  v_fingerprint text;
  v_existing public.purchase_supplier_invoices%ROWTYPE;
  v_invoice public.purchase_supplier_invoices%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to record supplier invoice';
  END IF;
  IF p_purchase_order_id IS NULL OR p_idempotency_key IS NULL
     OR v_number='' OR char_length(v_number)>80
     OR p_invoice_date IS NULL OR p_invoice_date>current_date
     OR p_merchandise_subtotal IS NULL OR p_merchandise_subtotal<=0
     OR p_merchandise_subtotal>=10000000000000000 OR p_merchandise_subtotal<>round(p_merchandise_subtotal,2)
     OR p_tax_amount IS NULL OR p_tax_amount<0 OR p_tax_amount>=10000000000000000
     OR p_tax_amount<>round(p_tax_amount,2)
     OR p_invoice_total_amount IS NULL OR p_invoice_total_amount<=0
     OR p_invoice_total_amount>=10000000000000000 OR p_invoice_total_amount<>round(p_invoice_total_amount,2)
     OR p_invoice_total_amount<>p_merchandise_subtotal+p_tax_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice number, date, merchandise subtotal, explicit tax and invoice total are required; total must equal subtotal plus tax';
  END IF;
  IF p_lines IS NULL OR jsonb_typeof(p_lines)<>'array'
     OR jsonb_array_length(p_lines) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice requires between 1 and 100 receipt lines';
  END IF;
  FOR v_item IN SELECT value FROM jsonb_array_elements(p_lines) AS item(value) LOOP
    IF jsonb_typeof(v_item) IS DISTINCT FROM 'object'
       OR coalesce(v_item->>'receipt_item_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
       OR coalesce(v_item->>'quantity','') !~ '^(0|[1-9][0-9]{0,11})(\.[0-9]{1,3})?$'
       OR coalesce(v_item->>'unit_cost','') !~ '^(0|[1-9][0-9]{0,12})(\.[0-9]{1,2})?$'
       OR coalesce(v_item->>'line_total','') !~ '^(0|[1-9][0-9]{0,15})(\.[0-9]{1,2})?$' THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice line requires receipt item, quantity, unit cost and line total with supported precision';
    END IF;
  END LOOP;
  SELECT jsonb_agg(jsonb_build_object(
    'receipt_item_id',line.receipt_item_id::text,
    'quantity',line.quantity::text,
    'unit_cost',line.unit_cost::text,
    'line_total',line.line_total::text
  ) ORDER BY line.receipt_item_id)
  INTO v_normalized_lines
  FROM (
    SELECT
      (item.value->>'receipt_item_id')::uuid AS receipt_item_id,
      (item.value->>'quantity')::numeric(15,3) AS quantity,
      (item.value->>'unit_cost')::numeric(15,2) AS unit_cost,
      (item.value->>'line_total')::numeric(18,2) AS line_total
    FROM jsonb_array_elements(p_lines) AS item(value)
  ) line;
  SELECT count(*)::integer,count(DISTINCT (item.value->>'receipt_item_id'))::integer
  INTO v_line_count,v_unique_count
  FROM jsonb_array_elements(v_normalized_lines) AS item(value);
  IF v_line_count NOT BETWEEN 1 AND 100 OR v_unique_count<>v_line_count THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each physical receipt line may appear only once in one supplier invoice';
  END IF;

  SELECT po.* INTO v_po FROM public.purchase_orders po
  WHERE po.id=p_purchase_order_id AND po.organization_id=v_org
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='purchase order is not available in this organization';
  END IF;
  IF v_po.status NOT IN ('submitted','partially_received','received') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice can only be matched to a submitted purchase order with physical receipts';
  END IF;
  SELECT s.* INTO v_supplier FROM public.suppliers s
  WHERE s.id=v_po.supplier_id AND s.organization_id=v_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='purchase order supplier is not available in this organization';
  END IF;
  SELECT o.currency INTO v_currency FROM public.organizations o WHERE o.id=v_org;
  IF v_currency IS NULL OR v_currency !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='organization base currency is unavailable; invoice matching cannot infer currency';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(v_org::text||':supplier-invoice-po:'||v_po.id::text,0));
  PERFORM pg_advisory_xact_lock(hashtextextended(v_org::text||':supplier-invoice-number:'||v_supplier.id::text||':'||lower(v_number),0));
  v_fingerprint:=md5(jsonb_build_object(
    'purchase_order_id',v_po.id,'supplier_id',v_supplier.id,'invoice_number',v_number,
    'invoice_date',p_invoice_date,'currency',v_currency,
    'merchandise_subtotal',p_merchandise_subtotal::text,'tax_amount',p_tax_amount::text,
    'invoice_total_amount',p_invoice_total_amount::text,'lines',v_normalized_lines
  )::text);

  SELECT i.* INTO v_existing FROM public.purchase_supplier_invoices i
  WHERE i.organization_id=v_org AND i.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice idempotency key payload conflict';
    END IF;
    RETURN jsonb_build_object(
      'invoice_id',v_existing.id,'supplier_invoice_number',v_existing.supplier_invoice_number,
      'match_status',v_existing.match_status,'tax_accounting_status',v_existing.tax_accounting_status,
      'currency',v_existing.currency,'merchandise_subtotal',v_existing.merchandise_subtotal::text,
      'tax_amount',v_existing.tax_amount::text,'invoice_total_amount',v_existing.invoice_total_amount::text,
      'expected_merchandise_subtotal',v_existing.expected_merchandise_subtotal::text,
      'merchandise_variance_amount',v_existing.merchandise_variance_amount::text,'replayed',true
    );
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.purchase_supplier_invoices i
    WHERE i.organization_id=v_org AND i.supplier_id=v_supplier.id
      AND lower(i.supplier_invoice_number)=lower(v_number)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='supplier invoice number has already been recorded for this supplier';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(v_normalized_lines) AS item(value) LOOP
    v_receipt_item_id:=(v_item->>'receipt_item_id')::uuid;
    v_quantity:=(v_item->>'quantity')::numeric(15,3);
    v_invoice_unit_cost:=(v_item->>'unit_cost')::numeric(15,2);
    v_actual_line_total:=(v_item->>'line_total')::numeric(18,2);
    IF v_quantity<=0 OR v_invoice_unit_cost<0 OR v_actual_line_total<0
       OR round(v_quantity*v_invoice_unit_cost,2)<>v_actual_line_total THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice line total must equal the exact quantity times invoiced unit cost';
    END IF;
    SELECT
      ri.id,ri.receipt_id,ri.purchase_order_item_id,ri.product_id,ri.quantity_received,
      ri.unit_cost AS received_unit_cost,ri.line_total AS received_line_total,
      r.receipt_number,poi.item_code_snapshot,poi.product_name_snapshot,poi.unit_snapshot,
      poi.unit_cost AS ordered_unit_cost
    INTO v_source
    FROM public.purchase_receipt_items ri
    JOIN public.purchase_receipts r ON r.id=ri.receipt_id AND r.organization_id=ri.organization_id
    JOIN public.purchase_order_items poi ON poi.id=ri.purchase_order_item_id AND poi.organization_id=ri.organization_id
    WHERE ri.id=v_receipt_item_id AND ri.organization_id=v_org
      AND r.purchase_order_id=v_po.id AND poi.purchase_order_id=v_po.id
    FOR UPDATE OF r,ri,poi;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='invoice line must reference a physical receipt line belonging to this purchase order';
    END IF;
    IF v_source.ordered_unit_cost IS NULL OR v_source.received_unit_cost IS NULL
       OR v_source.received_line_total IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source purchase-order or receipt cost is incomplete; complete source costing before three-way invoice matching';
    END IF;
    SELECT coalesce(sum(line.invoiced_quantity),0)::numeric(15,3)
    INTO v_previously_invoiced
    FROM public.purchase_supplier_invoice_lines line
    JOIN public.purchase_supplier_invoices invoice
      ON invoice.id=line.invoice_id AND invoice.organization_id=line.organization_id
    WHERE line.organization_id=v_org AND line.receipt_item_id=v_receipt_item_id
      AND invoice.match_status<>'variance_rejected';
    IF v_quantity>v_source.quantity_received-coalesce(v_previously_invoiced,0) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice quantity exceeds the not-yet-invoiced physical received quantity';
    END IF;

    v_expected_line_total:=round(v_quantity*v_source.ordered_unit_cost,2);
    v_actual_subtotal:=v_actual_subtotal+v_actual_line_total;
    v_expected_subtotal:=v_expected_subtotal+v_expected_line_total;
    IF v_invoice_unit_cost IS DISTINCT FROM v_source.ordered_unit_cost
       OR v_source.ordered_unit_cost IS DISTINCT FROM v_source.received_unit_cost
       OR v_actual_line_total IS DISTINCT FROM v_expected_line_total THEN
      v_all_prices_match:=false;
    END IF;
  END LOOP;

  IF v_actual_subtotal<>p_merchandise_subtotal THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice merchandise subtotal must equal the sum of its saved receipt-linked lines';
  END IF;
  v_match_status:=CASE WHEN v_all_prices_match THEN 'matched' ELSE 'variance_pending' END;
  v_tax_accounting_status:=CASE WHEN p_tax_amount=0 THEN 'not_required' ELSE 'pending' END;

  INSERT INTO public.purchase_supplier_invoices(
    organization_id,purchase_order_id,supplier_id,supplier_invoice_number,invoice_date,currency,
    merchandise_subtotal,tax_amount,invoice_total_amount,expected_merchandise_subtotal,
    merchandise_variance_amount,match_status,tax_accounting_status,idempotency_key,
    payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,v_po.id,v_supplier.id,v_number,p_invoice_date,v_currency,
    v_actual_subtotal,p_tax_amount,p_invoice_total_amount,v_expected_subtotal,
    v_actual_subtotal-v_expected_subtotal,v_match_status,v_tax_accounting_status,p_idempotency_key,
    v_fingerprint,v_actor
  ) RETURNING * INTO v_invoice;

  FOR v_item IN SELECT value FROM jsonb_array_elements(v_normalized_lines) AS item(value) LOOP
    v_receipt_item_id:=(v_item->>'receipt_item_id')::uuid;
    v_quantity:=(v_item->>'quantity')::numeric(15,3);
    v_invoice_unit_cost:=(v_item->>'unit_cost')::numeric(15,2);
    v_actual_line_total:=(v_item->>'line_total')::numeric(18,2);
    SELECT
      ri.id,ri.receipt_id,ri.purchase_order_item_id,ri.product_id,ri.quantity_received,
      ri.unit_cost AS received_unit_cost,
      poi.unit_cost AS ordered_unit_cost,
      poi.item_code_snapshot,poi.product_name_snapshot,poi.unit_snapshot
    INTO v_source
    FROM public.purchase_receipt_items ri
    JOIN public.purchase_order_items poi ON poi.id=ri.purchase_order_item_id AND poi.organization_id=ri.organization_id
    WHERE ri.id=v_receipt_item_id AND ri.organization_id=v_org
    FOR UPDATE OF ri,poi;
    v_expected_line_total:=round(v_quantity*v_source.ordered_unit_cost,2);
    INSERT INTO public.purchase_supplier_invoice_lines(
      organization_id,invoice_id,receipt_id,receipt_item_id,purchase_order_item_id,product_id,
      item_code_snapshot,product_name_snapshot,unit_snapshot,source_received_quantity,invoiced_quantity,
      ordered_unit_cost,received_unit_cost,invoiced_unit_cost,expected_line_total,actual_line_total,price_match
    ) VALUES (
      v_org,v_invoice.id,v_source.receipt_id,v_source.id,v_source.purchase_order_item_id,v_source.product_id,
      v_source.item_code_snapshot,v_source.product_name_snapshot,v_source.unit_snapshot,
      v_source.quantity_received,v_quantity,v_source.ordered_unit_cost,v_source.received_unit_cost,
      v_invoice_unit_cost,v_expected_line_total,v_actual_line_total,
      v_invoice_unit_cost=v_source.ordered_unit_cost AND v_source.ordered_unit_cost=v_source.received_unit_cost
        AND v_actual_line_total=v_expected_line_total
    );
  END LOOP;

  INSERT INTO public.purchase_supplier_invoice_events(
    organization_id,invoice_id,actor_profile_id,action,reason,details
  ) VALUES (
    v_org,v_invoice.id,v_actor,
    CASE WHEN v_match_status='matched' THEN 'recorded_matched' ELSE 'recorded_variance_pending' END,
    CASE WHEN v_match_status='matched' THEN 'Exact three-way quantity and unit-price match to the purchase order and physical receipt.' ELSE 'Source quantity is verified but one or more invoice prices differ; independent finance review is required.' END,
    jsonb_build_object(
      'purchase_order_number',v_po.purchase_order_number,'supplier_invoice_number',v_number,
      'line_count',v_line_count,'currency',v_currency,'merchandise_subtotal',v_actual_subtotal::text,
      'expected_merchandise_subtotal',v_expected_subtotal::text,'tax_amount',p_tax_amount::text,
      'invoice_total_amount',p_invoice_total_amount::text,'tax_accounting_status',v_tax_accounting_status
    )
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (
    v_org,v_actor,'supplier_invoice.recorded','purchase_supplier_invoice',v_invoice.id,'{}'::jsonb,
    jsonb_build_object(
      'purchase_order_id',v_po.id,'purchase_order_number',v_po.purchase_order_number,
      'supplier_id',v_supplier.id,'supplier_invoice_number',v_number,'invoice_date',p_invoice_date,
      'currency',v_currency,'merchandise_subtotal',v_actual_subtotal::text,
      'tax_amount',p_tax_amount::text,'invoice_total_amount',p_invoice_total_amount::text,
      'expected_merchandise_subtotal',v_expected_subtotal::text,
      'merchandise_variance_amount',(v_actual_subtotal-v_expected_subtotal)::text,'match_status',v_match_status
    )
  );

  RETURN jsonb_build_object(
    'invoice_id',v_invoice.id,'supplier_invoice_number',v_invoice.supplier_invoice_number,
    'match_status',v_invoice.match_status,'tax_accounting_status',v_invoice.tax_accounting_status,
    'currency',v_invoice.currency,'merchandise_subtotal',v_invoice.merchandise_subtotal::text,
    'tax_amount',v_invoice.tax_amount::text,'invoice_total_amount',v_invoice.invoice_total_amount::text,
    'expected_merchandise_subtotal',v_invoice.expected_merchandise_subtotal::text,
    'merchandise_variance_amount',v_invoice.merchandise_variance_amount::text,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.record_purchase_supplier_invoice(uuid,text,date,numeric,numeric,numeric,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_purchase_supplier_invoice(uuid,text,date,numeric,numeric,numeric,jsonb,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.review_purchase_supplier_invoice_variance(
  p_invoice_id uuid,
  p_approve boolean,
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
  v_invoice public.purchase_supplier_invoices%ROWTYPE;
  v_next_status text;
  v_reason text:=btrim(coalesce(p_reason,''));
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to review supplier invoice variance';
  END IF;
  IF p_invoice_id IS NULL OR p_approve IS NULL OR char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice decision and a 3 to 500 character reason are required';
  END IF;
  SELECT i.* INTO v_invoice FROM public.purchase_supplier_invoices i
  WHERE i.id=p_invoice_id AND i.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier invoice is not available in this organization';
  END IF;
  IF v_invoice.created_by_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier invoice variance review requires a different finance actor';
  END IF;
  v_next_status:=CASE WHEN p_approve THEN 'variance_approved' ELSE 'variance_rejected' END;
  IF v_invoice.match_status IN ('variance_approved','variance_rejected') THEN
    IF v_invoice.match_status=v_next_status AND v_invoice.review_reason=v_reason
       AND v_invoice.reviewed_by_profile_id=v_actor THEN
      RETURN jsonb_build_object('invoice_id',v_invoice.id,'match_status',v_invoice.match_status,'replayed',true);
    END IF;
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice variance already has a different final decision';
  END IF;
  IF v_invoice.match_status<>'variance_pending' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a pending supplier invoice price variance can be reviewed';
  END IF;
  UPDATE public.purchase_supplier_invoices
  SET match_status=v_next_status,reviewed_by_profile_id=v_actor,
    reviewed_at=now(),review_reason=v_reason,updated_at=now()
  WHERE id=v_invoice.id AND organization_id=v_org;
  INSERT INTO public.purchase_supplier_invoice_events(
    organization_id,invoice_id,actor_profile_id,action,reason,details
  ) VALUES (
    v_org,v_invoice.id,v_actor,
    CASE WHEN p_approve THEN 'variance_approved' ELSE 'variance_rejected' END,
    v_reason,
    jsonb_build_object('merchandise_variance_amount',v_invoice.merchandise_variance_amount::text,
      'expected_merchandise_subtotal',v_invoice.expected_merchandise_subtotal::text,
      'merchandise_subtotal',v_invoice.merchandise_subtotal::text,
      'currency',v_invoice.currency,'decision',v_next_status)
  );
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (
    v_org,v_actor,'supplier_invoice.variance_reviewed','purchase_supplier_invoice',v_invoice.id,
    jsonb_build_object('match_status','variance_pending'),
    jsonb_build_object('match_status',v_next_status,'review_reason',v_reason,'reviewed_by',v_actor)
  );
  RETURN jsonb_build_object('invoice_id',v_invoice.id,'match_status',v_next_status,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.review_purchase_supplier_invoice_variance(uuid,boolean,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.review_purchase_supplier_invoice_variance(uuid,boolean,text) TO authenticated;
COMMENT ON TABLE public.purchase_supplier_invoices IS
  'Immutable supplier invoice evidence tied to one purchase order and verified physical receipt lines. The goods receipt journal remains the payable source; this document is not a second payable posting.';
COMMENT ON FUNCTION public.record_purchase_supplier_invoice(uuid,text,date,numeric,numeric,numeric,jsonb,uuid) IS
  'Records an actual supplier invoice against received PO item lines with exact quantity and unit-price comparison. Tax is captured as invoice evidence but remains unmapped/unposted; no FX, inferred tax or duplicate liability journal.';
COMMENT ON FUNCTION public.review_purchase_supplier_invoice_variance(uuid,boolean,text) IS
  'Requires a different finance actor to approve/reject a source-backed invoice price variance; this review does not post or adjust the General Ledger.';

-- SOURCE: 20261105241000_supplier_finance_task_engine_bridge.sql
CREATE OR REPLACE FUNCTION public.operational_tasks_from_supplier_invoice_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_invoice public.purchase_supplier_invoices%ROWTYPE;
  v_po_number text;
  v_supplier_name text;
BEGIN
  SELECT i.*
  INTO v_invoice
  FROM public.purchase_supplier_invoices i
  WHERE i.id=NEW.invoice_id AND i.organization_id=NEW.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice task source is unavailable';
  END IF;

  SELECT po.purchase_order_number,s.name
  INTO v_po_number,v_supplier_name
  FROM public.purchase_orders po
  JOIN public.suppliers s
    ON s.id=v_invoice.supplier_id AND s.organization_id=v_invoice.organization_id
  WHERE po.id=v_invoice.purchase_order_id
    AND po.organization_id=v_invoice.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice purchase order or supplier source is unavailable';
  END IF;

  IF NEW.action='recorded_variance_pending' THEN
    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'مراجعة فرق فاتورة المورد '||v_invoice.supplier_invoice_number,
      'فاتورة المورد '||v_invoice.supplier_invoice_number||' للمورد '||v_supplier_name||
        ' لا تتطابق سعريًا مع أمر الشراء '||v_po_number||' والاستلام. الفرق المسجل: '||
        v_invoice.merchandise_variance_amount::text||' '||v_invoice.currency||
        '. يلزم مراجع مالي مختلف عن منشئ الفاتورة وتسجيل سبب القرار قبل اعتمادها.',
      'purchasing','high','supplier_invoice_price_variance',
      'supplier-invoice-variance:'||v_invoice.id::text,
      'purchase_supplier_invoices',v_invoice.id,NULL,
      jsonb_build_object(
        'supplier_invoice_id',v_invoice.id,
        'supplier_invoice_number',v_invoice.supplier_invoice_number,
        'supplier_id',v_invoice.supplier_id,
        'supplier_name',v_supplier_name,
        'purchase_order_id',v_invoice.purchase_order_id,
        'purchase_order_number',v_po_number,
        'match_status',v_invoice.match_status,
        'merchandise_variance_amount',v_invoice.merchandise_variance_amount::text,
        'currency',v_invoice.currency,
        'requires_independent_finance_review',true
      ),
      false
    );
  ELSIF NEW.action IN ('variance_approved','variance_rejected') THEN
    UPDATE public.ai_tasks
    SET status='completed',
        completed_at=coalesce(completed_at,now()),
        completed_by=NEW.actor_profile_id,
        resolution_note=CASE WHEN NEW.action='variance_approved'
          THEN 'اعتمد مراجع مالي مستقل فرق فاتورة المورد مع حفظ سبب القرار.'
          ELSE 'رفض مراجع مالي مستقل فرق فاتورة المورد؛ يلزم التعامل مع المستند المرفوض دون تعديل مصدره.'
        END,
        updated_at=now()
    WHERE organization_id=NEW.organization_id
      AND source_event_key='supplier-invoice-variance:'||v_invoice.id::text
      AND status IN ('pending','in_progress');

    IF NEW.action='variance_rejected' THEN
      PERFORM public.upsert_operational_task(
        NEW.organization_id,
        'معالجة فاتورة مورد مرفوضة '||v_invoice.supplier_invoice_number,
        'رُفض فرق فاتورة المورد '||v_invoice.supplier_invoice_number||
          ' للمورد '||v_supplier_name||'. احتفظ بالمستند الأصلي، ونسّق مع المورد لإصدار مستند صحيح أو إشعار دائن/مرتجع معتمد؛ لا تعدّل الفاتورة المصدرية ولا تنشئ قيدًا بديلًا تلقائيًا.',
        'purchasing','high','supplier_invoice_rejected_followup',
        'supplier-invoice-rejected:'||v_invoice.id::text,
        'purchase_supplier_invoices',v_invoice.id,NULL,
        jsonb_build_object(
          'supplier_invoice_id',v_invoice.id,
          'supplier_invoice_number',v_invoice.supplier_invoice_number,
          'supplier_name',v_supplier_name,
          'purchase_order_number',v_po_number,
          'review_actor_profile_id',NEW.actor_profile_id,
          'review_reason',NEW.reason,
          'currency',v_invoice.currency,
          'merchandise_variance_amount',v_invoice.merchandise_variance_amount::text
        ),
        false
      );
      UPDATE public.ai_tasks
      SET status='completed',completed_at=coalesce(completed_at,now()),
          completed_by=NEW.actor_profile_id,
          resolution_note='أُغلق طلب ربط الضريبة لأن الفاتورة المصدرية رُفضت؛ لا تُعتمد ضريبتها.',
          updated_at=now()
      WHERE organization_id=NEW.organization_id
        AND source_event_key='supplier-invoice-tax-review:'||v_invoice.id::text
        AND status IN ('pending','in_progress');
    END IF;
  END IF;

  IF NEW.action IN ('recorded_matched','variance_approved')
     AND v_invoice.tax_amount>0
     AND v_invoice.match_status IN ('matched','variance_approved') THEN
    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'تحديد المعالجة الضريبية لفاتورة المورد '||v_invoice.supplier_invoice_number,
      'ضريبة فاتورة المورد موثقة بقيمة '||v_invoice.tax_amount::text||' '||v_invoice.currency||
        ' لكنها غير مربوطة بحساب أو سياسة ضريبية معتمدة. راجع المستند وتصنيف الضريبة وحساب الأستاذ وفق سياسة المنشأة قبل أي مسودة قيد. لا تفترض معدلًا ضريبيًا ولا ترحّل الضريبة تلقائيًا.',
      'accountant','medium','supplier_invoice_tax_accounting_review',
      'supplier-invoice-tax-review:'||v_invoice.id::text,
      'purchase_supplier_invoices',v_invoice.id,NULL,
      jsonb_build_object(
        'supplier_invoice_id',v_invoice.id,
        'supplier_invoice_number',v_invoice.supplier_invoice_number,
        'supplier_name',v_supplier_name,
        'tax_amount',v_invoice.tax_amount::text,
        'currency',v_invoice.currency,
        'tax_accounting_status',v_invoice.tax_accounting_status,
        'requires_explicit_tax_policy_and_account_mapping',true
      ),
      false
    );
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.operational_tasks_from_supplier_invoice_event() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS operational_tasks_supplier_invoice_event ON public.purchase_supplier_invoice_events;
CREATE TRIGGER operational_tasks_supplier_invoice_event
AFTER INSERT ON public.purchase_supplier_invoice_events
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_supplier_invoice_event();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_supplier_payment_event()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_payment public.purchase_supplier_payments%ROWTYPE;
  v_supplier_name text;
  v_journal_number text;
BEGIN
  SELECT p.* INTO v_payment
  FROM public.purchase_supplier_payments p
  WHERE p.id=NEW.payment_id AND p.organization_id=NEW.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier payment task source is unavailable';
  END IF;

  SELECT s.name INTO v_supplier_name
  FROM public.suppliers s
  WHERE s.id=v_payment.supplier_id AND s.organization_id=v_payment.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier payment supplier source is unavailable';
  END IF;

  IF NEW.action='recorded' THEN
    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'مطابقة إثبات دفع المورد رقم '||v_payment.payment_number::text,
      'سُجل سند دفع للمورد '||v_supplier_name||' بقيمة '||v_payment.amount::text||' '||v_payment.currency||
        ' وبمرجع '||v_payment.payment_reference||
        '. تحقق من مستند الصرف الفعلي وسجّل المطابقة من مستخدم مالي مختلف عن منشئ السند قبل تسليمه للأستاذ العام.',
      'accountant','high','supplier_payment_reconciliation',
      'supplier-payment-workflow:'||v_payment.id::text,
      'purchase_supplier_payments',v_payment.id,NULL,
      jsonb_build_object(
        'supplier_payment_id',v_payment.id,
        'payment_number',v_payment.payment_number::text,
        'supplier_id',v_payment.supplier_id,
        'supplier_name',v_supplier_name,
        'amount',v_payment.amount::text,
        'currency',v_payment.currency,
        'payment_method',v_payment.payment_method,
        'payment_reference',v_payment.payment_reference,
        'requires_independent_reconciliation',true
      ),
      false
    );
  ELSIF NEW.action='journal_draft_created' THEN
    SELECT e.entry_number::text INTO v_journal_number
    FROM public.purchase_supplier_payment_accounting_drafts d
    JOIN public.accounting_journal_entries e
      ON e.id=d.journal_entry_id AND e.organization_id=d.organization_id
    WHERE d.organization_id=NEW.organization_id AND d.payment_id=v_payment.id;

    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'ترحيل مسودة سند دفع المورد رقم '||v_payment.payment_number::text,
      'أُنشئت مسودة القيد رقم '||coalesce(v_journal_number,'غير متاح')||
        ' لسند دفع المورد '||v_payment.payment_number::text||
        '. راجع طرفي القيد والعملة والمستند المصدر ثم رحّل عبر مسار الأستاذ العام المعتمد فقط.',
      'accountant','high','supplier_payment_general_ledger_posting',
      'supplier-payment-workflow:'||v_payment.id::text,
      'purchase_supplier_payments',v_payment.id,NULL,
      jsonb_build_object(
        'supplier_payment_id',v_payment.id,
        'payment_number',v_payment.payment_number::text,
        'journal_entry_number',v_journal_number,
        'amount',v_payment.amount::text,
        'currency',v_payment.currency,
        'journal_status','draft'
      ),
      false
    );
  ELSIF NEW.action='voided' THEN
    UPDATE public.ai_tasks
    SET status='completed',completed_at=coalesce(completed_at,now()),
        completed_by=NEW.actor_profile_id,
        resolution_note='أُلغي سند دفع المورد من المصدر مع حفظ أثر الإلغاء وسببه.',
        updated_at=now()
    WHERE organization_id=NEW.organization_id
      AND source_event_key='supplier-payment-workflow:'||v_payment.id::text
      AND status IN ('pending','in_progress');
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.operational_tasks_from_supplier_payment_event() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS operational_tasks_supplier_payment_event ON public.purchase_supplier_payment_events;
CREATE TRIGGER operational_tasks_supplier_payment_event
AFTER INSERT ON public.purchase_supplier_payment_events
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_supplier_payment_event();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_supplier_payment_reconciliation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_payment public.purchase_supplier_payments%ROWTYPE;
  v_supplier_name text;
  v_title text;
  v_description text;
  v_priority text;
  v_type text;
BEGIN
  SELECT p.* INTO v_payment
  FROM public.purchase_supplier_payments p
  WHERE p.id=NEW.payment_id AND p.organization_id=NEW.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier payment reconciliation task source is unavailable';
  END IF;

  SELECT s.name INTO v_supplier_name
  FROM public.suppliers s
  WHERE s.id=v_payment.supplier_id AND s.organization_id=v_payment.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier payment reconciliation supplier source is unavailable';
  END IF;

  IF NEW.action='exception' THEN
    v_title:='استثناء في مطابقة دفع المورد رقم '||v_payment.payment_number::text;
    v_description:='سند دفع المورد '||v_supplier_name||' بقيمة '||v_payment.amount::text||' '||v_payment.currency||
      ' لم يطابق مستند الصرف. السبب المسجل: '||coalesce(NEW.reason,'غير محدد')||
      '. راجع المرجع والمبلغ والعملة، ولا تنشئ مسودة قيد حتى تسجل أدلة مطابقة صحيحة من مراجع مستقل.';
    v_priority:='high';
    v_type:='supplier_payment_reconciliation_exception';
  ELSE
    v_title:='إعداد مسودة قيد دفع المورد رقم '||v_payment.payment_number::text;
    v_description:='تمت مطابقة مستند الصرف لسند المورد '||v_payment.payment_number::text||
      ' من مستخدم مالي مستقل. جهّز المسودة عبر أمر الخدمة ثم أحلها إلى الأستاذ العام للمراجعة والترحيل اليدوي.';
    v_priority:='medium';
    v_type:='supplier_payment_journal_handoff';
  END IF;

  PERFORM public.upsert_operational_task(
    NEW.organization_id,v_title,v_description,'accountant',v_priority,v_type,
    'supplier-payment-workflow:'||v_payment.id::text,
    'purchase_supplier_payments',v_payment.id,NULL,
    jsonb_build_object(
      'supplier_payment_id',v_payment.id,
      'payment_number',v_payment.payment_number::text,
      'supplier_name',v_supplier_name,
      'amount',v_payment.amount::text,
      'currency',v_payment.currency,
      'reconciliation_action',NEW.action,
      'evidence_type',NEW.evidence_type,
      'evidence_reference',NEW.evidence_reference,
      'observed_amount',NEW.observed_amount::text,
      'reason',NEW.reason,
      'independent_actor_profile_id',NEW.actor_profile_id
    ),
    false
  );
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.operational_tasks_from_supplier_payment_reconciliation() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS operational_tasks_supplier_payment_reconciliation_event ON public.purchase_supplier_payment_reconciliation_events;
CREATE TRIGGER operational_tasks_supplier_payment_reconciliation_event
AFTER INSERT ON public.purchase_supplier_payment_reconciliation_events
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_supplier_payment_reconciliation();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_supplier_payment_journal_status()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_payment public.purchase_supplier_payments%ROWTYPE;
  v_supplier_name text;
BEGIN
  IF OLD.status IS NOT DISTINCT FROM NEW.status
     OR NEW.source_type<>'purchase_supplier_payment'
     OR NEW.status NOT IN ('posted','void') THEN
    RETURN NEW;
  END IF;

  SELECT p.* INTO v_payment
  FROM public.purchase_supplier_payments p
  WHERE p.organization_id=NEW.organization_id
    AND p.payment_number::text=NEW.source_reference;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  SELECT s.name INTO v_supplier_name
  FROM public.suppliers s
  WHERE s.id=v_payment.supplier_id AND s.organization_id=v_payment.organization_id;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  IF NEW.status='posted' THEN
    UPDATE public.ai_tasks
    SET status='completed',completed_at=coalesce(completed_at,now()),
        completed_by=NULL,
        resolution_note='رُحّل قيد دفع المورد في الأستاذ العام بعد المطابقة والمراجعة.',
        updated_at=now()
    WHERE organization_id=NEW.organization_id
      AND source_event_key='supplier-payment-workflow:'||v_payment.id::text
      AND status IN ('pending','in_progress');
  ELSE
    PERFORM public.upsert_operational_task(
      NEW.organization_id,
      'معالجة سند دفع مورد بعد إلغاء قيد الأستاذ '||v_payment.payment_number::text,
      'أُلغي قيد الأستاذ المرتبط بسند دفع المورد '||v_payment.payment_number::text||
        ' بقيمة '||v_payment.amount::text||' '||v_payment.currency||
        '. راجع سبب الإلغاء، ثم ألغِ سند المصدر بصلاحية مدير/مسؤول لتحرير التخصيصات أو ابدأ دورة دفع جديدة. لا تعد استخدام القيد الملغى.',
      'management','high','supplier_payment_voided_journal',
      'supplier-payment-voided-journal:'||v_payment.id::text,
      'purchase_supplier_payments',v_payment.id,NULL,
      jsonb_build_object(
        'supplier_payment_id',v_payment.id,
        'payment_number',v_payment.payment_number::text,
        'journal_entry_id',NEW.id,
        'journal_entry_number',NEW.entry_number::text,
        'amount',v_payment.amount::text,
        'currency',v_payment.currency,
        'journal_status',NEW.status
      ),
      false
    );
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.operational_tasks_from_supplier_payment_journal_status() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS operational_tasks_supplier_payment_journal_status ON public.accounting_journal_entries;
CREATE TRIGGER operational_tasks_supplier_payment_journal_status
AFTER UPDATE OF status ON public.accounting_journal_entries
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_supplier_payment_journal_status();
COMMENT ON FUNCTION public.operational_tasks_from_supplier_invoice_event() IS
  'Creates deduplicated purchasing/finance tasks from real supplier invoice match, rejection and pending-tax events using the existing role-scoped operational task engine.';
COMMENT ON FUNCTION public.operational_tasks_from_supplier_payment_event() IS
  'Creates or closes one source-linked accountant task across supplier payment capture, draft handoff and source void transitions.';
COMMENT ON FUNCTION public.operational_tasks_from_supplier_payment_reconciliation() IS
  'Updates the same deduplicated supplier payment workflow task when independently reviewed cash/bank/cheque evidence matches or has an exception.';
COMMENT ON FUNCTION public.operational_tasks_from_supplier_payment_journal_status() IS
  'Closes supplier payment work after a posted journal and alerts management when its draft journal is voided, keeping source reservation visible.';

-- SOURCE: 20261105250000_supplier_invoice_evidence_attachments.sql
CREATE TABLE public.purchase_supplier_invoice_evidence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  invoice_id uuid NOT NULL,
  storage_path text NOT NULL UNIQUE,
  file_name text NOT NULL CHECK (
    char_length(btrim(file_name)) BETWEEN 1 AND 180
    AND file_name !~ '[[:cntrl:]/]'
    AND position(chr(92) in file_name) = 0
  ),
  mime_type text NOT NULL CHECK (mime_type IN (
    'application/pdf','image/jpeg','image/png','image/webp'
  )),
  byte_size bigint NOT NULL CHECK (byte_size BETWEEN 1 AND 10485760),
  content_sha256 text NOT NULL CHECK (content_sha256 ~ '^[0-9a-f]{64}$'),
  uploaded_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  FOREIGN KEY (organization_id,invoice_id)
    REFERENCES public.purchase_supplier_invoices(organization_id,id) ON DELETE RESTRICT,
  CHECK (storage_path ~ (
    '^' || invoice_id::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$'
  ))
);
GRANT ALL ON TABLE public."purchase_supplier_invoice_evidence" TO service_role;
CREATE INDEX purchase_supplier_invoice_evidence_invoice_idx
  ON public.purchase_supplier_invoice_evidence(organization_id,invoice_id,created_at,id);
ALTER TABLE public.purchase_supplier_invoice_evidence ENABLE ROW LEVEL SECURITY;
CREATE POLICY purchase_supplier_invoice_evidence_finance_read
  ON public.purchase_supplier_invoice_evidence FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
      WHERE p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
    )
  );
GRANT SELECT ON public.purchase_supplier_invoice_evidence TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.purchase_supplier_invoice_evidence FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_purchase_supplier_invoice_evidence()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice evidence is append-only';
END;
$function$;
CREATE TRIGGER purchase_supplier_invoice_evidence_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_invoice_evidence
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_invoice_evidence();
DROP POLICY IF EXISTS supplier_invoice_evidence_finance_read ON storage.objects;
CREATE POLICY supplier_invoice_evidence_finance_read
  ON storage.objects FOR SELECT TO authenticated
  USING (
    bucket_id = 'supplier-invoice-evidence'
    AND public.can_manage_finance()
    AND EXISTS (
      SELECT 1
      FROM public.purchase_supplier_invoices i
      JOIN public.profiles p ON p.organization_id = i.organization_id
      WHERE i.id::text = (storage.foldername(name))[1]
        AND p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
    )
  );
DROP POLICY IF EXISTS supplier_invoice_evidence_finance_upload ON storage.objects;
CREATE POLICY supplier_invoice_evidence_finance_upload
  ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (
    bucket_id = 'supplier-invoice-evidence'
    AND public.can_manage_finance()
    AND name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$'
    AND EXISTS (
      SELECT 1
      FROM public.purchase_supplier_invoices i
      JOIN public.profiles p ON p.organization_id = i.organization_id
      WHERE i.id::text = (storage.foldername(name))[1]
        AND p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
    )
  );
DROP POLICY IF EXISTS supplier_invoice_evidence_orphan_cleanup ON storage.objects;
CREATE POLICY supplier_invoice_evidence_orphan_cleanup
  ON storage.objects FOR DELETE TO authenticated
  USING (
    bucket_id = 'supplier-invoice-evidence'
    AND public.can_manage_finance()
    AND EXISTS (
      SELECT 1
      FROM public.purchase_supplier_invoices i
      JOIN public.profiles p ON p.organization_id = i.organization_id
      WHERE i.id::text = (storage.foldername(name))[1]
        AND p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
    )
    AND NOT EXISTS (
      SELECT 1 FROM public.purchase_supplier_invoice_evidence e
      WHERE e.storage_path = name
    )
  );
CREATE OR REPLACE FUNCTION public.record_purchase_supplier_invoice_evidence(
  p_invoice_id uuid,
  p_storage_path text,
  p_file_name text,
  p_mime_type text,
  p_byte_size bigint,
  p_content_sha256 text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_object_metadata jsonb;
  v_object_size bigint;
  v_existing public.purchase_supplier_invoice_evidence%ROWTYPE;
  v_row public.purchase_supplier_invoice_evidence%ROWTYPE;
  v_count integer;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to attach supplier invoice evidence';
  END IF;
  IF p_invoice_id IS NULL
     OR p_file_name IS NULL OR char_length(btrim(p_file_name)) NOT BETWEEN 1 AND 180
     OR p_file_name ~ '[[:cntrl:]/]' OR position(chr(92) in p_file_name) > 0
     OR p_mime_type NOT IN ('application/pdf','image/jpeg','image/png','image/webp')
     OR p_byte_size IS NULL OR p_byte_size NOT BETWEEN 1 AND 10485760
     OR p_content_sha256 IS NULL OR p_content_sha256 !~ '^[0-9a-f]{64}$'
     OR p_storage_path IS NULL
     OR p_storage_path !~ ('^' || p_invoice_id::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice evidence metadata or storage path is invalid';
  END IF;
  IF (p_mime_type='application/pdf' AND p_storage_path !~ '[.]pdf$')
     OR (p_mime_type='image/jpeg' AND p_storage_path !~ '[.]jpg$')
     OR (p_mime_type='image/png' AND p_storage_path !~ '[.]png$')
     OR (p_mime_type='image/webp' AND p_storage_path !~ '[.]webp$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice evidence extension does not match its MIME type';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('supplier-invoice-evidence:' || p_invoice_id::text));
  IF NOT EXISTS (
    SELECT 1 FROM public.purchase_supplier_invoices i
    WHERE i.id = p_invoice_id AND i.organization_id = v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier invoice is not available in this organization';
  END IF;

  SELECT o.metadata INTO v_object_metadata
  FROM storage.objects o
  WHERE o.bucket_id='supplier-invoice-evidence' AND o.name=p_storage_path;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='uploaded supplier invoice evidence object was not found';
  END IF;
  IF coalesce(v_object_metadata->>'size','') !~ '^\d+$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='uploaded supplier invoice evidence size metadata is invalid';
  END IF;
  v_object_size := (v_object_metadata->>'size')::bigint;
  IF v_object_size <> p_byte_size OR v_object_size NOT BETWEEN 1 AND 10485760 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='uploaded supplier invoice evidence size does not match its object';
  END IF;
  IF coalesce(v_object_metadata->>'mimetype',p_mime_type) <> p_mime_type THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='uploaded supplier invoice evidence MIME type does not match its object';
  END IF;

  SELECT e.* INTO v_existing
  FROM public.purchase_supplier_invoice_evidence e
  WHERE e.storage_path=p_storage_path;
  IF FOUND THEN
    IF v_existing.organization_id=v_org AND v_existing.invoice_id=p_invoice_id
       AND v_existing.file_name=btrim(p_file_name) AND v_existing.mime_type=p_mime_type
       AND v_existing.byte_size=p_byte_size AND v_existing.content_sha256=p_content_sha256 THEN
      RETURN jsonb_build_object(
        'id',v_existing.id,'invoice_id',v_existing.invoice_id,'storage_path',v_existing.storage_path,
        'file_name',v_existing.file_name,'mime_type',v_existing.mime_type,'byte_size',v_existing.byte_size,
        'content_sha256',v_existing.content_sha256,'uploaded_by_profile_id',v_existing.uploaded_by_profile_id,
        'created_at',v_existing.created_at,'replayed',true
      );
    END IF;
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='supplier invoice evidence path is already registered';
  END IF;

  SELECT count(*) INTO v_count
  FROM public.purchase_supplier_invoice_evidence e
  WHERE e.organization_id=v_org AND e.invoice_id=p_invoice_id;
  IF v_count >= 25 THEN
    RAISE EXCEPTION USING ERRCODE='54000',MESSAGE='supplier invoice evidence attachment limit reached';
  END IF;

  INSERT INTO public.purchase_supplier_invoice_evidence (
    organization_id,invoice_id,storage_path,file_name,mime_type,byte_size,
    content_sha256,uploaded_by_profile_id
  ) VALUES (
    v_org,p_invoice_id,p_storage_path,btrim(p_file_name),p_mime_type,p_byte_size,
    p_content_sha256,v_actor
  ) RETURNING * INTO v_row;

  RETURN jsonb_build_object(
    'id',v_row.id,'invoice_id',v_row.invoice_id,'storage_path',v_row.storage_path,
    'file_name',v_row.file_name,'mime_type',v_row.mime_type,'byte_size',v_row.byte_size,
    'content_sha256',v_row.content_sha256,'uploaded_by_profile_id',v_row.uploaded_by_profile_id,
    'created_at',v_row.created_at,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.record_purchase_supplier_invoice_evidence(uuid,text,text,text,bigint,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_purchase_supplier_invoice_evidence(uuid,text,text,text,bigint,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_invoice_evidence(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_items jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read supplier invoice evidence';
  END IF;
  IF p_invoice_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.purchase_supplier_invoices i
    WHERE i.id=p_invoice_id AND i.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier invoice is not available in this organization';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',e.id,'invoice_id',e.invoice_id,'storage_path',e.storage_path,'file_name',e.file_name,
    'mime_type',e.mime_type,'byte_size',e.byte_size,'content_sha256',e.content_sha256,
    'uploaded_by_profile_id',e.uploaded_by_profile_id,'created_at',e.created_at
  ) ORDER BY e.created_at DESC,e.id),'[]'::jsonb)
  INTO v_items
  FROM public.purchase_supplier_invoice_evidence e
  WHERE e.organization_id=v_org AND e.invoice_id=p_invoice_id;

  RETURN v_items;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_invoice_evidence(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_invoice_evidence(uuid) TO authenticated;

-- SOURCE: 20261105260000_supplier_invoice_accounting_handoff.sql
ALTER TABLE public.accounting_journal_entries
  DROP CONSTRAINT IF EXISTS accounting_journal_entries_source_type_check;
ALTER TABLE public.accounting_journal_entries
  ADD CONSTRAINT accounting_journal_entries_source_type_check
  CHECK (source_type IN (
    'manual','adjustment','invoice','payment','cash_expense',
    'purchase_receipt','purchase_supplier_credit_note',
    'purchase_supplier_payment','purchase_supplier_invoice','onyx_import'
  ));
CREATE TABLE public.purchase_supplier_invoice_accounting_drafts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  invoice_id uuid NOT NULL,
  handoff_sequence integer NOT NULL CHECK (handoff_sequence > 0),
  journal_entry_id uuid,
  source_payable_account_id uuid NOT NULL,
  tax_account_id uuid,
  merchandise_variance_account_id uuid,
  source_merchandise_amount numeric(18,2) NOT NULL CHECK (source_merchandise_amount >= 0),
  invoice_merchandise_subtotal numeric(18,2) NOT NULL CHECK (invoice_merchandise_subtotal > 0),
  invoice_tax_amount numeric(18,2) NOT NULL CHECK (invoice_tax_amount >= 0),
  invoice_total_amount numeric(18,2) NOT NULL CHECK (invoice_total_amount > 0),
  merchandise_variance_amount numeric(18,2) NOT NULL,
  net_adjustment_amount numeric(18,2) NOT NULL,
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  handoff_status text NOT NULL CHECK (handoff_status IN ('no_adjustment_required','journal_draft_created')),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,invoice_id,handoff_sequence),
  FOREIGN KEY (organization_id,invoice_id)
    REFERENCES public.purchase_supplier_invoices(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,source_payable_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,tax_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,merchandise_variance_account_id)
    REFERENCES public.accounting_accounts(organization_id,id) ON DELETE RESTRICT,
  CHECK (
    (handoff_status='no_adjustment_required' AND journal_entry_id IS NULL
      AND tax_account_id IS NULL AND merchandise_variance_account_id IS NULL
      AND invoice_tax_amount=0 AND merchandise_variance_amount=0 AND net_adjustment_amount=0)
    OR
    (handoff_status='journal_draft_created' AND journal_entry_id IS NOT NULL)
  ),
  CHECK (net_adjustment_amount = invoice_total_amount - source_merchandise_amount),
  CHECK (merchandise_variance_amount = invoice_merchandise_subtotal - source_merchandise_amount)
);
GRANT ALL ON TABLE public."purchase_supplier_invoice_accounting_drafts" TO service_role;
CREATE INDEX purchase_supplier_invoice_accounting_latest_idx
  ON public.purchase_supplier_invoice_accounting_drafts(organization_id,invoice_id,handoff_sequence DESC);
ALTER TABLE public.purchase_supplier_invoice_accounting_drafts ENABLE ROW LEVEL SECURITY;
CREATE POLICY purchase_supplier_invoice_accounting_finance_read
  ON public.purchase_supplier_invoice_accounting_drafts
  FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
GRANT SELECT ON public.purchase_supplier_invoice_accounting_drafts TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.purchase_supplier_invoice_accounting_drafts FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_purchase_supplier_invoice_accounting_immutable()
RETURNS trigger
LANGUAGE plpgsql
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',
    MESSAGE='supplier invoice accounting handoffs are append-only; create a new sequence after a void draft';
END;
$function$;
DROP TRIGGER IF EXISTS purchase_supplier_invoice_accounting_immutable
  ON public.purchase_supplier_invoice_accounting_drafts;
CREATE TRIGGER purchase_supplier_invoice_accounting_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_invoice_accounting_drafts
  FOR EACH ROW EXECUTE FUNCTION public.guard_purchase_supplier_invoice_accounting_immutable();
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_invoice_accounting_status(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_invoice public.purchase_supplier_invoices%ROWTYPE;
  v_latest public.purchase_supplier_invoice_accounting_drafts%ROWTYPE;
  v_journal public.accounting_journal_entries%ROWTYPE;
  v_source_amount numeric(18,2);
  v_variance numeric(18,2);
  v_accounting_status text:='not_prepared';
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read supplier invoice accounting status';
  END IF;
  SELECT i.* INTO v_invoice
    FROM public.purchase_supplier_invoices i
   WHERE i.id=p_invoice_id AND i.organization_id=v_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier invoice is not available in this organization';
  END IF;

  SELECT COALESCE(sum(round(l.invoiced_quantity*l.received_unit_cost,2)),0)::numeric(18,2)
    INTO v_source_amount
    FROM public.purchase_supplier_invoice_lines l
   WHERE l.organization_id=v_org AND l.invoice_id=v_invoice.id;
  v_variance:=v_invoice.merchandise_subtotal-v_source_amount;

  SELECT d.* INTO v_latest
    FROM public.purchase_supplier_invoice_accounting_drafts d
   WHERE d.organization_id=v_org AND d.invoice_id=v_invoice.id
   ORDER BY d.handoff_sequence DESC
   LIMIT 1;
  IF FOUND THEN
    IF v_latest.handoff_status='no_adjustment_required' THEN
      v_accounting_status:='no_adjustment_required';
    ELSE
      SELECT j.* INTO v_journal
        FROM public.accounting_journal_entries j
       WHERE j.organization_id=v_org AND j.id=v_latest.journal_entry_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice handoff journal is missing';
      ELSIF v_journal.status='void' THEN
        v_accounting_status:='journal_void';
      ELSIF EXISTS (
        SELECT 1 FROM public.accounting_journal_reversals r
         WHERE r.organization_id=v_org AND r.original_journal_entry_id=v_journal.id
      ) THEN
        v_accounting_status:='journal_reversed';
      ELSIF v_journal.status='posted' THEN
        v_accounting_status:='journal_posted';
      ELSE
        v_accounting_status:='journal_draft_created';
      END IF;
    END IF;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'invoice_id',v_invoice.id,
    'accounting_status',v_accounting_status,
    'currency',v_invoice.currency,
    'source_merchandise_amount',v_source_amount::text,
    'merchandise_variance_amount',v_variance::text,
    'tax_amount',v_invoice.tax_amount::text,
    'invoice_total_amount',v_invoice.invoice_total_amount::text,
    'handoff_sequence',CASE WHEN v_latest.id IS NULL THEN NULL ELSE v_latest.handoff_sequence END,
    'handoff_id',v_latest.id,
    'journal_entry_id',v_latest.journal_entry_id,
    'journal_entry_number',CASE WHEN v_journal.id IS NULL THEN NULL ELSE v_journal.entry_number::text END,
    'journal_status',v_journal.status,
    'source_payable_account_id',v_latest.source_payable_account_id,
    'tax_account_id',v_latest.tax_account_id,
    'merchandise_variance_account_id',v_latest.merchandise_variance_account_id,
    'created_by_profile_id',v_latest.created_by_profile_id,
    'created_at',v_latest.created_at
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_invoice_accounting_status(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_invoice_accounting_status(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.prepare_purchase_supplier_invoice_accounting_draft(
  p_invoice_id uuid,
  p_tax_account_id uuid,
  p_merchandise_variance_account_id uuid,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_invoice public.purchase_supplier_invoices%ROWTYPE;
  v_latest public.purchase_supplier_invoice_accounting_drafts%ROWTYPE;
  v_existing public.purchase_supplier_invoice_accounting_drafts%ROWTYPE;
  v_journal public.accounting_journal_entries%ROWTYPE;
  v_source record;
  v_receipt_count integer;
  v_posting_count integer;
  v_payable_account_id uuid;
  v_payable_type text;
  v_tax_type text;
  v_variance_type text;
  v_source_merchandise_amount numeric(18,2);
  v_merchandise_variance_amount numeric(18,2);
  v_net_adjustment_amount numeric(18,2);
  v_invoice_line_total numeric(18,2);
  v_expected_line_total numeric(18,2);
  v_fingerprint text;
  v_handoff_sequence integer;
  v_line_number integer:=1;
  v_journal_debit numeric(18,2);
  v_journal_credit numeric(18,2);
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for supplier invoice accounting handoff';
  END IF;
  IF p_invoice_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice and idempotency key are required';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':supplier-invoice-accounting:'||p_invoice_id::text,0)
  );
  SELECT i.* INTO v_invoice
    FROM public.purchase_supplier_invoices i
   WHERE i.id=p_invoice_id AND i.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier invoice is not available in this organization';
  END IF;
  IF v_invoice.match_status NOT IN ('matched','variance_approved') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice must be exactly matched or have its price variance independently approved before accounting handoff';
  END IF;
  IF v_invoice.created_by_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='invoice creator cannot prepare the accounting handoff; a different finance actor is required';
  END IF;
  IF v_invoice.currency<>'YER' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice accounting handoff currently supports YER only; no FX conversion or assumed account mapping is permitted';
  END IF;

  SELECT count(DISTINCT l.receipt_id)::integer
    INTO v_receipt_count
    FROM public.purchase_supplier_invoice_lines l
   WHERE l.organization_id=v_org AND l.invoice_id=v_invoice.id;
  IF v_receipt_count<1 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice has no physical receipt lines for accounting reconciliation';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM (
        SELECT DISTINCT l.receipt_id
          FROM public.purchase_supplier_invoice_lines l
         WHERE l.organization_id=v_org AND l.invoice_id=v_invoice.id
      ) source_receipts
      LEFT JOIN public.purchase_receipts r
        ON r.id=source_receipts.receipt_id AND r.organization_id=v_org
      LEFT JOIN public.purchase_receipt_accounting_postings p
        ON p.receipt_id=r.id AND p.organization_id=v_org
      LEFT JOIN public.accounting_journal_entries j
        ON j.id=p.journal_entry_id AND j.organization_id=v_org
     WHERE r.id IS NULL OR p.id IS NULL OR j.id IS NULL
        OR p.source_currency IS DISTINCT FROM v_invoice.currency
        OR j.status IS DISTINCT FROM 'posted'
        OR j.source_type IS DISTINCT FROM 'purchase_receipt'
        OR j.source_reference IS DISTINCT FROM r.receipt_number
        OR EXISTS (
          SELECT 1 FROM public.accounting_journal_reversals reversal
           WHERE reversal.organization_id=v_org AND reversal.original_journal_entry_id=j.id
        )
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='every source receipt must have a posted, unreversed goods-receipt journal in the invoice currency before supplier invoice accounting';
  END IF;

  SELECT count(DISTINCT p.receipt_id)::integer,
         count(DISTINCT p.payable_account_id)::integer,
         min(p.payable_account_id::text)::uuid
    INTO v_posting_count, v_receipt_count, v_payable_account_id
    FROM (
      SELECT DISTINCT l.receipt_id
        FROM public.purchase_supplier_invoice_lines l
       WHERE l.organization_id=v_org AND l.invoice_id=v_invoice.id
    ) source_receipts
    JOIN public.purchase_receipt_accounting_postings p
      ON p.receipt_id=source_receipts.receipt_id AND p.organization_id=v_org;
  IF v_posting_count<1 OR v_receipt_count<>1 OR v_payable_account_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='all source receipts in one supplier invoice must use the same mapped supplier payable account; no automatic account consolidation is allowed';
  END IF;

  FOR v_source IN
    SELECT r.id AS receipt_id,r.receipt_number,p.source_amount,p.source_currency,
           p.inventory_account_id,p.payable_account_id,j.id AS journal_entry_id
      FROM (
        SELECT DISTINCT l.receipt_id
          FROM public.purchase_supplier_invoice_lines l
         WHERE l.organization_id=v_org AND l.invoice_id=v_invoice.id
      ) source_receipts
      JOIN public.purchase_receipts r
        ON r.id=source_receipts.receipt_id AND r.organization_id=v_org
      JOIN public.purchase_receipt_accounting_postings p
        ON p.receipt_id=r.id AND p.organization_id=v_org
      JOIN public.accounting_journal_entries j
        ON j.id=p.journal_entry_id AND j.organization_id=v_org
     ORDER BY r.id
     FOR UPDATE OF r,p,j
  LOOP
    SELECT count(*)::integer,
           COALESCE(sum(l.debit),0)::numeric(18,2),
           COALESCE(sum(l.credit),0)::numeric(18,2),
           COALESCE(sum(l.debit) FILTER (WHERE l.account_id=v_source.inventory_account_id),0)::numeric(18,2),
           COALESCE(sum(l.credit) FILTER (WHERE l.account_id=v_source.payable_account_id),0)::numeric(18,2)
      INTO v_receipt_count,v_journal_debit,v_journal_credit,v_expected_line_total,v_invoice_line_total
      FROM public.accounting_journal_lines l
     WHERE l.organization_id=v_org AND l.journal_entry_id=v_source.journal_entry_id;
    IF v_receipt_count<>2
       OR v_journal_debit<>v_source.source_amount OR v_journal_credit<>v_source.source_amount
       OR v_expected_line_total<>v_source.source_amount OR v_invoice_line_total<>v_source.source_amount THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source goods-receipt journal no longer contains the exact two balanced inventory/payable lines recorded for its receipt';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.accounting_accounts a
       WHERE a.id=v_source.inventory_account_id AND a.organization_id=v_org
         AND a.is_active AND a.account_type='asset'
    ) OR NOT EXISTS (
      SELECT 1 FROM public.accounting_accounts a
       WHERE a.id=v_source.payable_account_id AND a.organization_id=v_org
         AND a.is_active AND a.account_type='liability'
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='source receipt inventory or payable mapping is no longer active or valid';
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1
      FROM public.purchase_supplier_invoice_lines line
      JOIN public.purchase_receipt_items source_item
        ON source_item.id=line.receipt_item_id AND source_item.organization_id=line.organization_id
      JOIN public.purchase_receipts receipt
        ON receipt.id=source_item.receipt_id AND receipt.organization_id=source_item.organization_id
      JOIN public.purchase_orders purchase_order
        ON purchase_order.id=receipt.purchase_order_id AND purchase_order.organization_id=receipt.organization_id
      JOIN public.purchase_order_items order_item
        ON order_item.id=source_item.purchase_order_item_id AND order_item.organization_id=source_item.organization_id
     WHERE line.organization_id=v_org AND line.invoice_id=v_invoice.id
       AND (line.receipt_id IS DISTINCT FROM receipt.id
         OR line.purchase_order_item_id IS DISTINCT FROM source_item.purchase_order_item_id
         OR line.source_received_quantity IS DISTINCT FROM source_item.quantity_received
         OR line.received_unit_cost IS DISTINCT FROM source_item.unit_cost
         OR line.ordered_unit_cost IS DISTINCT FROM order_item.unit_cost
         OR receipt.purchase_order_id IS DISTINCT FROM v_invoice.purchase_order_id
         OR purchase_order.supplier_id IS DISTINCT FROM v_invoice.supplier_id)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='saved supplier invoice line no longer matches its original purchase-order and physical receipt snapshot';
  END IF;

  SELECT COALESCE(sum(round(l.invoiced_quantity*l.received_unit_cost,2)),0)::numeric(18,2),
         COALESCE(sum(l.actual_line_total),0)::numeric(18,2)
    INTO v_source_merchandise_amount,v_invoice_line_total
    FROM public.purchase_supplier_invoice_lines l
   WHERE l.organization_id=v_org AND l.invoice_id=v_invoice.id;
  IF v_invoice_line_total<>v_invoice.merchandise_subtotal THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice saved line totals no longer reconcile to its merchandise subtotal';
  END IF;
  v_merchandise_variance_amount:=v_invoice.merchandise_subtotal-v_source_merchandise_amount;
  v_net_adjustment_amount:=v_invoice.invoice_total_amount-v_source_merchandise_amount;
  IF v_net_adjustment_amount<>v_invoice.tax_amount+v_merchandise_variance_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice tax and merchandise reconciliation do not balance against the source receipt cost';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM public.purchase_supplier_invoice_lines current_line
     WHERE current_line.organization_id=v_org AND current_line.invoice_id=v_invoice.id
       AND current_line.invoiced_quantity
         + COALESCE((
             SELECT sum(previous_line.invoiced_quantity)
               FROM public.purchase_supplier_invoice_lines previous_line
               JOIN public.purchase_supplier_invoices previous_invoice
                 ON previous_invoice.id=previous_line.invoice_id
                AND previous_invoice.organization_id=previous_line.organization_id
              WHERE previous_line.organization_id=v_org
                AND previous_line.receipt_item_id=current_line.receipt_item_id
                AND previous_line.invoice_id<>v_invoice.id
                AND previous_invoice.match_status<>'variance_rejected'
                AND previous_invoice.created_at<=v_invoice.created_at
           ),0)
         + COALESCE((
             SELECT sum(return_item.quantity_returned)
               FROM public.purchase_supplier_return_items return_item
               JOIN public.purchase_supplier_returns supplier_return
                 ON supplier_return.id=return_item.return_id
                AND supplier_return.organization_id=return_item.organization_id
              WHERE return_item.organization_id=v_org
                AND return_item.source_receipt_item_id=current_line.receipt_item_id
                AND supplier_return.status='posted'
                AND supplier_return.posted_at<=v_invoice.created_at
           ),0)
         > current_line.source_received_quantity
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invoice quantities overlap goods already returned to the supplier before the invoice was recorded; reconcile the source quantity before accounting';
  END IF;

  SELECT a.account_type INTO v_payable_type
    FROM public.accounting_accounts a
   WHERE a.id=v_payable_account_id AND a.organization_id=v_org AND a.is_active;
  IF v_payable_type IS DISTINCT FROM 'liability' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original receipt payable account must remain an active liability account';
  END IF;

  IF v_invoice.tax_amount=0 THEN
    IF p_tax_account_id IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='do not select a tax account when the supplier invoice contains no tax';
    END IF;
  ELSE
    SELECT a.account_type INTO v_tax_type
      FROM public.accounting_accounts a
     WHERE a.id=p_tax_account_id AND a.organization_id=v_org AND a.is_active
       AND a.account_type IN ('asset','expense');
    IF v_tax_type IS NULL OR p_tax_account_id=v_payable_account_id THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='an explicit active same-organization asset or expense account is required for the documented supplier tax';
    END IF;
    IF EXISTS (
      SELECT 1
        FROM public.purchase_receipt_accounting_postings source_posting
        JOIN public.purchase_supplier_invoice_lines invoice_line
          ON invoice_line.receipt_id=source_posting.receipt_id
         AND invoice_line.organization_id=source_posting.organization_id
       WHERE invoice_line.organization_id=v_org AND invoice_line.invoice_id=v_invoice.id
         AND source_posting.inventory_account_id=p_tax_account_id
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='tax account must be distinct from the original inventory account';
    END IF;
  END IF;

  IF v_merchandise_variance_amount=0 THEN
    IF p_merchandise_variance_account_id IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='do not select a variance account when invoice merchandise equals the source receipt cost';
    END IF;
  ELSE
    SELECT a.account_type INTO v_variance_type
      FROM public.accounting_accounts a
     WHERE a.id=p_merchandise_variance_account_id AND a.organization_id=v_org
       AND a.is_active AND a.account_type='expense';
    IF v_variance_type IS DISTINCT FROM 'expense'
       OR p_merchandise_variance_account_id=v_payable_account_id
       OR p_merchandise_variance_account_id IS NULL
       OR p_merchandise_variance_account_id=p_tax_account_id THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a separate active same-organization expense account is required for the supplier merchandise price variance';
    END IF;
  END IF;

  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'invoice_id',v_invoice.id,'source_merchandise_amount',v_source_merchandise_amount::text,
    'merchandise_subtotal',v_invoice.merchandise_subtotal::text,
    'tax_amount',v_invoice.tax_amount::text,'invoice_total_amount',v_invoice.invoice_total_amount::text,
    'currency',v_invoice.currency,'payable_account_id',v_payable_account_id,
    'tax_account_id',p_tax_account_id,'merchandise_variance_account_id',p_merchandise_variance_account_id
  )::text);

  SELECT d.* INTO v_existing
    FROM public.purchase_supplier_invoice_accounting_drafts d
   WHERE d.organization_id=v_org AND d.idempotency_key=p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice accounting idempotency key payload conflict';
    END IF;
    IF v_existing.journal_entry_id IS NULL THEN
      RETURN pg_catalog.jsonb_build_object(
        'invoice_id',v_invoice.id,'handoff_id',v_existing.id,
        'journal_entry_id',NULL,'handoff_sequence',v_existing.handoff_sequence,
        'accounting_status','no_adjustment_required','replayed',true
      );
    END IF;
    SELECT j.* INTO v_journal
      FROM public.accounting_journal_entries j
     WHERE j.organization_id=v_org AND j.id=v_existing.journal_entry_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice accounting handoff journal is missing';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'invoice_id',v_invoice.id,'handoff_id',v_existing.id,
      'journal_entry_id',v_existing.journal_entry_id,
      'journal_entry_number',v_journal.entry_number::text,
      'journal_status',v_journal.status,
      'handoff_sequence',v_existing.handoff_sequence,
      'accounting_status',CASE
        WHEN v_journal.status='void' THEN 'journal_void'
        WHEN EXISTS (SELECT 1 FROM public.accounting_journal_reversals reversal
          WHERE reversal.organization_id=v_org AND reversal.original_journal_entry_id=v_journal.id)
          THEN 'journal_reversed'
        WHEN v_journal.status='posted' THEN 'journal_posted'
        ELSE 'journal_draft_created' END,
      'replayed',true
    );
  END IF;

  SELECT d.* INTO v_latest
    FROM public.purchase_supplier_invoice_accounting_drafts d
   WHERE d.organization_id=v_org AND d.invoice_id=v_invoice.id
   ORDER BY d.handoff_sequence DESC
   LIMIT 1
   FOR UPDATE;
  IF FOUND THEN
    IF v_latest.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      IF v_latest.journal_entry_id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice was already reconciled without an adjustment; no second accounting handoff is permitted';
      END IF;
      SELECT j.* INTO v_journal
        FROM public.accounting_journal_entries j
       WHERE j.organization_id=v_org AND j.id=v_latest.journal_entry_id;
      IF v_journal.status IS DISTINCT FROM 'void' THEN
        RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice already has an active or posted accounting handoff; void its draft in the General Ledger before preparing a replacement';
      END IF;
    ELSE
      IF v_latest.journal_entry_id IS NULL THEN
        RETURN pg_catalog.jsonb_build_object(
          'invoice_id',v_invoice.id,'handoff_id',v_latest.id,'journal_entry_id',NULL,
          'handoff_sequence',v_latest.handoff_sequence,
          'accounting_status','no_adjustment_required','replayed',true
        );
      END IF;
      SELECT j.* INTO v_journal
        FROM public.accounting_journal_entries j
       WHERE j.organization_id=v_org AND j.id=v_latest.journal_entry_id;
      IF v_journal.status IS DISTINCT FROM 'void' THEN
        RETURN pg_catalog.jsonb_build_object(
          'invoice_id',v_invoice.id,'handoff_id',v_latest.id,
          'journal_entry_id',v_latest.journal_entry_id,
          'journal_entry_number',v_journal.entry_number::text,
          'journal_status',v_journal.status,
          'handoff_sequence',v_latest.handoff_sequence,
          'accounting_status',CASE
            WHEN EXISTS (SELECT 1 FROM public.accounting_journal_reversals reversal
              WHERE reversal.organization_id=v_org AND reversal.original_journal_entry_id=v_journal.id)
              THEN 'journal_reversed'
            WHEN v_journal.status='posted' THEN 'journal_posted'
            ELSE 'journal_draft_created' END,
          'replayed',true
        );
      END IF;
    END IF;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.accounting_journal_entries j
     WHERE j.organization_id=v_org AND j.idempotency_key=p_idempotency_key
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='journal idempotency key has already been used by another accounting entry';
  END IF;

  SELECT COALESCE(max(d.handoff_sequence),0)+1 INTO v_handoff_sequence
    FROM public.purchase_supplier_invoice_accounting_drafts d
   WHERE d.organization_id=v_org AND d.invoice_id=v_invoice.id;

  IF v_invoice.tax_amount=0 AND v_merchandise_variance_amount=0 THEN
    INSERT INTO public.purchase_supplier_invoice_accounting_drafts(
      organization_id,invoice_id,handoff_sequence,journal_entry_id,
      source_payable_account_id,tax_account_id,merchandise_variance_account_id,
      source_merchandise_amount,invoice_merchandise_subtotal,invoice_tax_amount,
      invoice_total_amount,merchandise_variance_amount,net_adjustment_amount,currency,
      handoff_status,idempotency_key,payload_fingerprint,created_by_profile_id
    ) VALUES (
      v_org,v_invoice.id,v_handoff_sequence,NULL,
      v_payable_account_id,NULL,NULL,
      v_source_merchandise_amount,v_invoice.merchandise_subtotal,v_invoice.tax_amount,
      v_invoice.invoice_total_amount,v_merchandise_variance_amount,v_net_adjustment_amount,
      v_invoice.currency,'no_adjustment_required',p_idempotency_key,v_fingerprint,v_actor
    ) RETURNING * INTO v_existing;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
    VALUES(v_org,v_actor,'supplier_invoice.accounting_reconciled','purchase_supplier_invoice',v_invoice.id,'{}'::jsonb,
      pg_catalog.jsonb_build_object('accounting_status','no_adjustment_required',
        'source_merchandise_amount',v_source_merchandise_amount::text,'currency',v_invoice.currency));
    RETURN pg_catalog.jsonb_build_object(
      'invoice_id',v_invoice.id,'handoff_id',v_existing.id,'journal_entry_id',NULL,
      'handoff_sequence',v_handoff_sequence,'accounting_status','no_adjustment_required','replayed',false
    );
  END IF;

  INSERT INTO public.accounting_journal_entries(
    organization_id,entry_date,description,source_type,source_reference,status,
    idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,v_invoice.invoice_date,
    pg_catalog.left('تسوية فاتورة المورد '||v_invoice.supplier_invoice_number||' مقابل تكلفة الاستلام المسجلة',240),
    'purchase_supplier_invoice',v_invoice.supplier_invoice_number,'draft',
    p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_journal;

  IF v_net_adjustment_amount>0 THEN
    INSERT INTO public.accounting_journal_lines(
      organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
    ) VALUES(v_org,v_journal.id,v_line_number,v_payable_account_id,0,v_net_adjustment_amount,
      'زيادة التزام المورد حسب فاتورته الفعلية بعد مطابقة إيصالات الاستلام');
    v_line_number:=v_line_number+1;
  ELSIF v_net_adjustment_amount<0 THEN
    INSERT INTO public.accounting_journal_lines(
      organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
    ) VALUES(v_org,v_journal.id,v_line_number,v_payable_account_id,pg_catalog.abs(v_net_adjustment_amount),0,
      'تخفيض التزام المورد إلى قيمة فاتورته الفعلية بعد مطابقة إيصالات الاستلام');
    v_line_number:=v_line_number+1;
  END IF;

  IF v_invoice.tax_amount>0 THEN
    INSERT INTO public.accounting_journal_lines(
      organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
    ) VALUES(v_org,v_journal.id,v_line_number,p_tax_account_id,v_invoice.tax_amount,0,
      'ضريبة فعلية موثقة في فاتورة المورد؛ تصنيف الحساب اختاره المحاسب');
    v_line_number:=v_line_number+1;
  END IF;

  IF v_merchandise_variance_amount>0 THEN
    INSERT INTO public.accounting_journal_lines(
      organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
    ) VALUES(v_org,v_journal.id,v_line_number,p_merchandise_variance_account_id,v_merchandise_variance_amount,0,
      'فرق تكلفة فاتورة المورد عن تكلفة إيصال الاستلام؛ حساب الفرق اختاره المحاسب');
    v_line_number:=v_line_number+1;
  ELSIF v_merchandise_variance_amount<0 THEN
    INSERT INTO public.accounting_journal_lines(
      organization_id,journal_entry_id,line_number,account_id,debit,credit,memo
    ) VALUES(v_org,v_journal.id,v_line_number,p_merchandise_variance_account_id,0,pg_catalog.abs(v_merchandise_variance_amount),
      'تخفيض تكلفة المورد عن تكلفة إيصال الاستلام؛ حساب الفرق اختاره المحاسب');
    v_line_number:=v_line_number+1;
  END IF;

  SELECT COALESCE(sum(l.debit),0)::numeric(18,2),COALESCE(sum(l.credit),0)::numeric(18,2)
    INTO v_journal_debit,v_journal_credit
    FROM public.accounting_journal_lines l
   WHERE l.organization_id=v_org AND l.journal_entry_id=v_journal.id;
  IF v_journal_debit<=0 OR v_journal_debit<>v_journal_credit THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice accounting draft is not balanced; transaction rolled back';
  END IF;

  INSERT INTO public.purchase_supplier_invoice_accounting_drafts(
    organization_id,invoice_id,handoff_sequence,journal_entry_id,
    source_payable_account_id,tax_account_id,merchandise_variance_account_id,
    source_merchandise_amount,invoice_merchandise_subtotal,invoice_tax_amount,
    invoice_total_amount,merchandise_variance_amount,net_adjustment_amount,currency,
    handoff_status,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES (
    v_org,v_invoice.id,v_handoff_sequence,v_journal.id,
    v_payable_account_id,p_tax_account_id,p_merchandise_variance_account_id,
    v_source_merchandise_amount,v_invoice.merchandise_subtotal,v_invoice.tax_amount,
    v_invoice.invoice_total_amount,v_merchandise_variance_amount,v_net_adjustment_amount,
    v_invoice.currency,'journal_draft_created',p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_existing;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'supplier_invoice.accounting_draft_created','purchase_supplier_invoice',v_invoice.id,'{}'::jsonb,
    pg_catalog.jsonb_build_object('accounting_status','journal_draft_created',
      'handoff_id',v_existing.id,'handoff_sequence',v_handoff_sequence,
      'journal_entry_id',v_journal.id,'journal_entry_number',v_journal.entry_number::text,
      'source_merchandise_amount',v_source_merchandise_amount::text,
      'invoice_merchandise_subtotal',v_invoice.merchandise_subtotal::text,
      'tax_amount',v_invoice.tax_amount::text,
      'merchandise_variance_amount',v_merchandise_variance_amount::text,
      'net_adjustment_amount',v_net_adjustment_amount::text,'currency',v_invoice.currency,
      'source_payable_account_id',v_payable_account_id,
      'tax_account_id',p_tax_account_id,
      'merchandise_variance_account_id',p_merchandise_variance_account_id));

  RETURN pg_catalog.jsonb_build_object(
    'invoice_id',v_invoice.id,'handoff_id',v_existing.id,
    'journal_entry_id',v_journal.id,'journal_entry_number',v_journal.entry_number::text,
    'journal_status',v_journal.status,'handoff_sequence',v_handoff_sequence,
    'accounting_status','journal_draft_created','replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.prepare_purchase_supplier_invoice_accounting_draft(uuid,uuid,uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.prepare_purchase_supplier_invoice_accounting_draft(uuid,uuid,uuid,uuid) TO authenticated;
COMMENT ON TABLE public.purchase_supplier_invoice_accounting_drafts IS
  'Append-only source reconciliation for supplier invoices. Reuses the original posted receipt payable account and preserves a single payable ledger; only balanced draft handoffs are created.';

-- SOURCE: 20261105270000_intelligence_decision_memory.sql
CREATE OR REPLACE FUNCTION public._deny_decision_memory_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'decision memory snapshots and events are append-only';
END;
$function$;
CREATE TABLE IF NOT EXISTS public.decision_memory_snapshots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  decision_outcome_id uuid NOT NULL REFERENCES public.decision_outcomes(id) ON DELETE RESTRICT,
  version integer NOT NULL CHECK (version > 0),
  captured_at timestamptz NOT NULL DEFAULT now(),
  as_of timestamptz NOT NULL,
  period_from date NOT NULL,
  period_to date NOT NULL,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id),
  actor_role text NOT NULL,
  reason text,
  payload jsonb NOT NULL CHECK (jsonb_typeof(payload) = 'object'),
  UNIQUE (organization_id, decision_outcome_id, version)
);
GRANT ALL ON TABLE public."decision_memory_snapshots" TO service_role;
CREATE INDEX IF NOT EXISTS decision_memory_snapshots_latest_idx
  ON public.decision_memory_snapshots(organization_id, decision_outcome_id, version DESC);
CREATE TABLE IF NOT EXISTS public.decision_memory_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  decision_outcome_id uuid NOT NULL REFERENCES public.decision_outcomes(id) ON DELETE RESTRICT,
  snapshot_id uuid NOT NULL REFERENCES public.decision_memory_snapshots(id) ON DELETE RESTRICT,
  event_type text NOT NULL CHECK (event_type IN ('CAPTURE', 'CORRECT')),
  version_from integer NOT NULL CHECK (version_from >= 0),
  version_to integer NOT NULL CHECK (version_to > 0),
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id),
  actor_role text NOT NULL,
  idempotency_key text NOT NULL CHECK (char_length(btrim(idempotency_key)) BETWEEN 1 AND 100),
  command_payload jsonb NOT NULL CHECK (jsonb_typeof(command_payload) = 'object'),
  result_snapshot jsonb NOT NULL CHECK (jsonb_typeof(result_snapshot) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, idempotency_key),
  UNIQUE (snapshot_id)
);
GRANT ALL ON TABLE public."decision_memory_events" TO service_role;
ALTER TABLE public.decision_memory_snapshots ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.decision_memory_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.decision_memory_snapshots, public.decision_memory_events FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON TABLE public.decision_memory_snapshots, public.decision_memory_events TO service_role;
REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.decision_memory_snapshots, public.decision_memory_events FROM service_role;
REVOKE ALL ON FUNCTION public._deny_decision_memory_mutation() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS decision_memory_snapshots_append_only ON public.decision_memory_snapshots;
CREATE TRIGGER decision_memory_snapshots_append_only
  BEFORE UPDATE OR DELETE ON public.decision_memory_snapshots
  FOR EACH ROW EXECUTE FUNCTION public._deny_decision_memory_mutation();
DROP TRIGGER IF EXISTS decision_memory_events_append_only ON public.decision_memory_events;
CREATE TRIGGER decision_memory_events_append_only
  BEFORE UPDATE OR DELETE ON public.decision_memory_events
  FOR EACH ROW EXECUTE FUNCTION public._deny_decision_memory_mutation();
CREATE OR REPLACE FUNCTION public._decision_memory_resolve_evidence(
  p_organization_id uuid,
  p_evidence_ids text[],
  p_namespace text,
  p_period jsonb,
  p_as_of timestamptz
)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  WITH requested AS (
    SELECT u.evidence_id, u.ordinality
      FROM pg_catalog.unnest(coalesce(p_evidence_ids, ARRAY[]::text[]))
        WITH ORDINALITY AS u(evidence_id, ordinality)
  ),
  resolved AS (
    SELECT r.evidence_id, r.ordinality,
           'customer_invoices'::text AS source_name,
           i.id::text AS record_id,
           i.issued_at AS source_timestamp,
           pg_catalog.upper(i.currency) AS currency
      FROM requested r
      JOIN public.customer_invoices i
        ON r.evidence_id = 'invoice:' || i.id::text
       AND i.organization_id = p_organization_id
    UNION ALL
    SELECT r.evidence_id, r.ordinality,
           'customer_payments'::text AS source_name,
           p.id::text AS record_id,
           p.paid_at AS source_timestamp,
           pg_catalog.upper(i.currency) AS currency
      FROM requested r
      JOIN public.customer_payments p
        ON r.evidence_id = 'payment:' || p.id::text
       AND p.organization_id = p_organization_id
      JOIN public.customer_invoices i
        ON i.id = p.invoice_id
       AND i.organization_id = p.organization_id
  )
  SELECT pg_catalog.jsonb_build_object(
    'ids',
    coalesce(
      pg_catalog.jsonb_agg(p_namespace || ':' || r.evidence_id ORDER BY r.ordinality),
      '[]'::jsonb
    ),
    'records',
    coalesce(
      pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id', p_namespace || ':' || r.evidence_id,
          'source', pg_catalog.jsonb_build_object(
            'kind', 'TABLE',
            'name', r.source_name,
            'recordId', r.record_id
          ),
          'sourceTimestamp', r.source_timestamp,
          'asOf', p_as_of,
          'period', p_period,
          'currency', r.currency,
          'status', 'VERIFIED',
          'completeness', 'COMPLETE',
          'quality', 'ACCEPTABLE',
          'warnings', '[]'::jsonb
        ) ORDER BY r.ordinality
      ),
      '[]'::jsonb
    )
  )
  FROM resolved r
  WHERE r.source_timestamp IS NOT NULL
    AND r.source_timestamp <= p_as_of;
$function$;
REVOKE ALL ON FUNCTION public._decision_memory_resolve_evidence(uuid, text[], text, jsonb, timestamptz)
  FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public._decision_memory_snapshot(
  p_organization_id uuid,
  p_decision_outcome_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_snapshot_id uuid;
  v_version integer;
  v_captured_at timestamptz;
  v_payload jsonb;
  v_measured jsonb;
  v_result jsonb;
  v_period jsonb;
  v_as_of timestamptz;
  v_actual_as_of timestamptz;
  v_actual_period jsonb;
  v_evidence_ids text[];
  v_resolved jsonb;
  v_actual_metric jsonb;
BEGIN
  SELECT s.id, s.version, s.captured_at, s.payload, o.measured_outcome
    INTO v_snapshot_id, v_version, v_captured_at, v_payload, v_measured
    FROM public.decision_memory_snapshots s
    JOIN public.decision_outcomes o
      ON o.id = s.decision_outcome_id
     AND o.organization_id = s.organization_id
   WHERE s.organization_id = p_organization_id
     AND s.decision_outcome_id = p_decision_outcome_id
   ORDER BY s.version DESC
   LIMIT 1;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  v_result := v_payload || pg_catalog.jsonb_build_object(
    'id', v_snapshot_id::text,
    'decisionId', p_decision_outcome_id::text,
    'version', v_version,
    'capturedAt', v_captured_at,
    'actualMetric', NULL
  );

  -- A source-backed measurement is projected from the existing terminal lifecycle
  -- event; the legacy numeric summary alone is never promoted to verified evidence.
  IF v_measured IS NOT NULL
     AND pg_catalog.jsonb_typeof(v_measured) = 'object'
     AND pg_catalog.jsonb_typeof(v_measured->'evidenceIds') = 'array'
     AND pg_catalog.jsonb_typeof(v_measured->'period') = 'object'
     AND v_measured->>'status' = 'VERIFIED'
     AND v_measured->>'completeness' = 'COMPLETE'
     AND v_measured->>'quality' = 'ACCEPTABLE' THEN
    BEGIN
      v_actual_as_of := (v_measured->>'asOf')::timestamptz;
      v_actual_period := v_measured->'period';
      v_evidence_ids := ARRAY(
        SELECT e.value #>> '{}'
          FROM pg_catalog.jsonb_array_elements(v_measured->'evidenceIds') e(value)
      );
      IF v_actual_as_of IS NOT NULL
         AND pg_catalog.cardinality(v_evidence_ids) > 0
         AND pg_catalog.cardinality(v_evidence_ids) = (
           SELECT pg_catalog.count(DISTINCT x)::integer
             FROM pg_catalog.unnest(v_evidence_ids) x
         ) THEN
        v_resolved := public._decision_memory_resolve_evidence(
          p_organization_id,
          v_evidence_ids,
          'dmactual:' || v_snapshot_id::text,
          v_actual_period,
          v_actual_as_of
        );
        IF pg_catalog.jsonb_array_length(v_resolved->'ids') = pg_catalog.cardinality(v_evidence_ids) THEN
          v_actual_metric := pg_catalog.jsonb_build_object(
            'id', 'decision-actual:' || p_decision_outcome_id::text,
            'key', v_measured->>'metricKey',
            'value', v_measured->'value',
            'unit', v_measured->>'unit',
            'currency', v_measured->'currency',
            'status', v_measured->>'status',
            'completeness', v_measured->>'completeness',
            'quality', v_measured->>'quality',
            'period', v_actual_period,
            'asOf', v_actual_as_of,
            'lineage', pg_catalog.jsonb_build_object(
              'evidenceIds', v_resolved->'ids',
              'calculatedAt', v_measured->>'measuredAt',
              'formulaId', v_measured->>'formulaId',
              'formulaVersion', v_measured->>'formulaVersion',
              'transformations', pg_catalog.jsonb_build_array('server-validated decision outcome measurement')
            ),
            'warnings', '[]'::jsonb
          );
          v_result := pg_catalog.jsonb_set(v_result, '{actualMetric}', v_actual_metric, true);
          v_result := pg_catalog.jsonb_set(
            v_result,
            '{evidenceRecords}',
            coalesce(v_result->'evidenceRecords', '[]'::jsonb) || v_resolved->'records',
            true
          );
        END IF;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      -- Malformed or no-longer-resolvable source evidence remains withheld.
      v_result := pg_catalog.jsonb_set(v_result, '{actualMetric}', 'null'::jsonb, true);
    END;
  END IF;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public._decision_memory_snapshot(uuid, uuid)
  FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.save_decision_memory_snapshot(
  p_decision_outcome_id uuid,
  p_expected_version integer,
  p_snapshot jsonb,
  p_reason text,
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
  v_outcome_created_at timestamptz;
  v_outcome_state text;
  v_current_version integer := 0;
  v_current_payload jsonb;
  v_snapshot_id uuid := pg_catalog.gen_random_uuid();
  v_now timestamptz := pg_catalog.now();
  v_as_of timestamptz;
  v_period_from date;
  v_period_to date;
  v_period jsonb;
  v_fact_ids text[] := ARRAY[]::text[];
  v_expected_ids text[];
  v_expected_resolved jsonb;
  v_expected_metric jsonb := NULL;
  v_expected_key text;
  v_expected_currency text;
  v_expected_total numeric(18,2);
  v_expected_invoice_count integer;
  v_unresolved integer;
  v_resolved jsonb;
  v_evidence_records jsonb := '[]'::jsonb;
  v_facts jsonb := '[]'::jsonb;
  v_opinions jsonb := '[]'::jsonb;
  v_hypotheses jsonb := '[]'::jsonb;
  v_item jsonb;
  v_statement_id text;
  v_statement_text text;
  v_statement_evidence text[];
  v_statement_kind text;
  v_array_name text;
  v_input_array jsonb;
  v_normalized_array jsonb;
  v_assumptions jsonb;
  v_alternatives jsonb;
  v_lessons jsonb;
  v_chosen_option_id text;
  v_review_disposition text;
  v_review_at timestamptz;
  v_action_taken text;
  v_problem text;
  v_payload jsonb;
  v_command_payload jsonb;
  v_existing_actor uuid;
  v_existing_payload jsonb;
  v_existing_result jsonb;
  v_corrections jsonb := '[]'::jsonb;
  v_correction jsonb;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'finance permission required for decision memory';
  END IF;

  SELECT p.id, p.organization_id, r.role
    INTO v_actor, v_org, v_role
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id = p.id
   WHERE p.auth_user_id = auth.uid()
     AND p.is_active
     AND r.role IN ('admin', 'manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;

  IF v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active finance organization required';
  END IF;

  IF p_decision_outcome_id IS NULL
     OR p_expected_version IS NULL OR p_expected_version NOT BETWEEN 0 AND 10000
     OR p_idempotency_key IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100
     OR p_snapshot IS NULL OR pg_catalog.jsonb_typeof(p_snapshot) IS DISTINCT FROM 'object'
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_object_keys(p_snapshot) k(key)
        WHERE k.key NOT IN (
          'asOf','period','problem','factsReviewed','facts','opinions','hypotheses',
          'assumptions','alternatives','chosenOptionId','assumptionsReviewed',
          'actionTaken','reviewDisposition','reviewAt','lessonsReviewed','lessons','expectedMetric'
        )
     )
     OR EXISTS (
       SELECT 1 FROM unnest(ARRAY[
         'asOf','period','problem','factsReviewed','facts','opinions','hypotheses',
         'assumptions','alternatives','chosenOptionId','assumptionsReviewed',
         'actionTaken','reviewDisposition','reviewAt','lessonsReviewed','lessons','expectedMetric'
       ]) required(key)
       WHERE NOT (p_snapshot ? required.key)
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision memory snapshot payload is invalid';
  END IF;

  v_command_payload := pg_catalog.jsonb_build_object(
    'decisionOutcomeId', p_decision_outcome_id::text,
    'expectedVersion', p_expected_version,
    'snapshot', p_snapshot,
    'reason', nullif(pg_catalog.btrim(coalesce(p_reason, '')), '')
  );
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':decision-memory:' || p_idempotency_key, 0)
  );

  SELECT e.actor_profile_id, e.command_payload, e.result_snapshot
    INTO v_existing_actor, v_existing_payload, v_existing_result
    FROM public.decision_memory_events e
   WHERE e.organization_id = v_org
     AND e.idempotency_key = p_idempotency_key;

  IF FOUND THEN
    IF v_existing_actor <> v_actor OR v_existing_payload IS DISTINCT FROM v_command_payload THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'decision memory idempotency payload conflict';
    END IF;
    RETURN v_existing_result || pg_catalog.jsonb_build_object('duplicate', true);
  END IF;

  SELECT o.created_at, o.state
    INTO v_outcome_created_at, v_outcome_state
    FROM public.decision_outcomes o
   WHERE o.organization_id = v_org
     AND o.id = p_decision_outcome_id
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'decision outcome is unavailable in the active organization';
  END IF;

  SELECT s.version, s.payload
    INTO v_current_version, v_current_payload
    FROM public.decision_memory_snapshots s
   WHERE s.organization_id = v_org
     AND s.decision_outcome_id = p_decision_outcome_id
   ORDER BY s.version DESC
   LIMIT 1
   FOR UPDATE;
  v_current_version := coalesce(v_current_version, 0);

  IF p_expected_version <> v_current_version THEN
    RAISE EXCEPTION USING ERRCODE = '40001', MESSAGE = 'decision memory version changed; reload before correction';
  END IF;
  IF v_current_version > 0 AND (
    p_reason IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_reason)) NOT BETWEEN 3 AND 2000
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'a correction reason of at least three characters is required';
  END IF;

  BEGIN
    v_as_of := (p_snapshot->>'asOf')::timestamptz;
    v_period_from := (p_snapshot->'period'->>'from')::date;
    v_period_to := (p_snapshot->'period'->>'to')::date;
    IF p_snapshot->>'reviewAt' IS NOT NULL AND p_snapshot->>'reviewAt' <> '' THEN
      v_review_at := (p_snapshot->>'reviewAt')::timestamptz;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision memory dates are invalid';
  END;
  IF pg_catalog.jsonb_typeof(p_snapshot->'period') IS DISTINCT FROM 'object'
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_object_keys(p_snapshot->'period') k(key)
        WHERE k.key NOT IN ('from','to')
     )
     OR v_as_of IS NULL OR v_as_of > v_now
     OR v_as_of > v_outcome_created_at
     OR v_period_from IS NULL OR v_period_to IS NULL
     OR v_period_from > v_period_to
     OR v_period_from < (v_as_of AT TIME ZONE 'UTC')::date
     OR v_period_to > ((v_as_of AT TIME ZONE 'UTC')::date + 90)
     OR pg_catalog.jsonb_typeof(p_snapshot->'factsReviewed') IS DISTINCT FROM 'boolean'
     OR pg_catalog.jsonb_typeof(p_snapshot->'facts') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_snapshot->'facts') > 100
     OR pg_catalog.jsonb_typeof(p_snapshot->'opinions') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_snapshot->'opinions') > 100
     OR pg_catalog.jsonb_typeof(p_snapshot->'hypotheses') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_snapshot->'hypotheses') > 100
     OR pg_catalog.jsonb_typeof(p_snapshot->'assumptions') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_snapshot->'assumptions') > 100
     OR pg_catalog.jsonb_typeof(p_snapshot->'alternatives') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_snapshot->'alternatives') > 50
     OR pg_catalog.jsonb_typeof(p_snapshot->'assumptionsReviewed') IS DISTINCT FROM 'boolean'
     OR pg_catalog.jsonb_typeof(p_snapshot->'lessonsReviewed') IS DISTINCT FROM 'boolean'
     OR pg_catalog.jsonb_typeof(p_snapshot->'lessons') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_snapshot->'lessons') > 100
     OR (p_snapshot->>'problem' IS NOT NULL AND pg_catalog.char_length(p_snapshot->>'problem') > 2000)
     OR (p_snapshot->>'actionTaken' IS NOT NULL AND pg_catalog.char_length(p_snapshot->>'actionTaken') > 2000)
     OR (v_outcome_state = 'MEASURED' AND p_snapshot->'lessonsReviewed' <> 'true'::jsonb) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision memory snapshot scope or field constraints are invalid';
  END IF;

  v_period := pg_catalog.jsonb_build_object('from', v_period_from::text, 'to', v_period_to::text);
  v_review_disposition := p_snapshot->>'reviewDisposition';
  IF v_review_disposition IS NULL OR v_review_disposition NOT IN ('SCHEDULED','NOT_SCHEDULED','NOT_REQUIRED') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision memory review disposition is required';
  END IF;
  IF v_review_disposition = 'SCHEDULED' THEN
    IF v_review_at IS NULL OR v_review_at < v_now THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'scheduled decision review must have a future date';
    END IF;
  ELSIF v_review_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'review date is only allowed for a scheduled review';
  END IF;

  -- The baseline is server-calculated from the complete same-tenant receivables source set.
  IF p_snapshot->'expectedMetric' IS NOT NULL AND p_snapshot->'expectedMetric' <> 'null'::jsonb THEN
    IF pg_catalog.jsonb_typeof(p_snapshot->'expectedMetric') IS DISTINCT FROM 'object'
       OR EXISTS (
         SELECT 1 FROM pg_catalog.jsonb_object_keys(p_snapshot->'expectedMetric') k(key)
          WHERE k.key NOT IN ('key','currency')
       ) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'expected metric request is invalid';
    END IF;
    v_expected_key := p_snapshot->'expectedMetric'->>'key';
    v_expected_currency := pg_catalog.upper(p_snapshot->'expectedMetric'->>'currency');
    IF v_expected_key IS NULL OR v_expected_key <> 'cashflow.expected_collections'
       OR v_expected_currency IS NULL OR v_expected_currency !~ '^[A-Z]{3}$'
 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'expected metric key or currency is invalid';
    END IF;

    SELECT pg_catalog.count(*)::integer
      INTO v_unresolved
      FROM public.customer_invoices i
     WHERE i.organization_id = v_org
       AND i.status IN ('issued','partially_paid')
       AND i.issued_at <= v_as_of
       AND pg_catalog.upper(i.currency) = v_expected_currency
       AND i.total_amount > coalesce((
         SELECT pg_catalog.sum(p.amount)
           FROM public.customer_payments p
          WHERE p.organization_id = v_org
            AND p.invoice_id = i.id
            AND p.paid_at <= v_as_of
       ),0)
       AND i.due_at IS NULL;
    IF v_unresolved > 0 THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'expected metric blocked by invoices with unresolved due dates';
    END IF;

    WITH paid AS (
      SELECT p.invoice_id,pg_catalog.sum(p.amount)::numeric(18,2) AS paid_amount
        FROM public.customer_payments p
       WHERE p.organization_id = v_org
         AND p.paid_at <= v_as_of
       GROUP BY p.invoice_id
    ),
    scoped AS (
      SELECT i.id,i.total_amount,coalesce(p.paid_amount,0) AS paid_amount
        FROM public.customer_invoices i
        LEFT JOIN paid p ON p.invoice_id = i.id
       WHERE i.organization_id = v_org
         AND i.status IN ('issued','partially_paid')
         AND i.issued_at <= v_as_of
         AND pg_catalog.upper(i.currency) = v_expected_currency
         AND (i.due_at AT TIME ZONE 'UTC')::date BETWEEN v_period_from AND v_period_to
         AND i.total_amount > coalesce(p.paid_amount,0)
    ),
    expected_ids AS (
      SELECT 'invoice:' || s.id::text AS evidence_id FROM scoped s
      UNION ALL
      SELECT 'payment:' || p.id::text
        FROM public.customer_payments p
        JOIN scoped s ON s.id = p.invoice_id
       WHERE p.organization_id = v_org
         AND p.paid_at <= v_as_of
    )
    SELECT
      (SELECT pg_catalog.array_agg(evidence_id ORDER BY evidence_id) FROM expected_ids),
      (SELECT pg_catalog.sum(GREATEST(total_amount-paid_amount,0))::numeric(18,2) FROM scoped),
      (SELECT pg_catalog.count(*)::integer FROM scoped)
      INTO v_expected_ids,v_expected_total,v_expected_invoice_count;

    IF coalesce(v_expected_invoice_count,0) = 0
       OR coalesce(pg_catalog.cardinality(v_expected_ids),0) = 0
       OR v_expected_total IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'expected metric has no complete source population in the selected period and currency';
    END IF;

    v_expected_resolved := public._decision_memory_resolve_evidence(
      v_org,v_expected_ids,'dmexpected:' || v_snapshot_id::text,v_period,v_as_of
    );
    IF pg_catalog.jsonb_array_length(v_expected_resolved->'ids') <> pg_catalog.cardinality(v_expected_ids) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'expected metric source set is incomplete or outside the active organization';
    END IF;
    v_expected_metric := pg_catalog.jsonb_build_object(
      'id','decision-expected:' || p_decision_outcome_id::text,
      'key',v_expected_key,
      'value',v_expected_total,
      'unit','CURRENCY',
      'currency',v_expected_currency,
      'status','VERIFIED',
      'completeness','COMPLETE',
      'quality','ACCEPTABLE',
      'period',v_period,
      'asOf',v_as_of,
      'lineage',pg_catalog.jsonb_build_object(
        'evidenceIds',v_expected_resolved->'ids',
        'calculatedAt',v_now,
        'formulaId','nasr1.receivables-outstanding',
        'formulaVersion','1',
        'transformations',pg_catalog.jsonb_build_array('complete same-tenant invoices minus payments as of decision timestamp')
      ),
      'warnings','[]'::jsonb
    );
    v_evidence_records := v_evidence_records || v_expected_resolved->'records';
  END IF;
  IF v_chosen_option_id IS NOT NULL AND NOT EXISTS (
    SELECT 1
      FROM pg_catalog.jsonb_array_elements(p_snapshot->'alternatives') a(value)
     WHERE a.value->>'id' = v_chosen_option_id
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'chosen option must reference a saved alternative';
  END IF;
  IF v_outcome_state <> 'REJECTED' AND v_chosen_option_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'a chosen alternative is required for this decision';
  END IF;

  -- Facts are accepted only with source IDs that resolve uniquely within this organization.
  FOR v_item IN SELECT f.value FROM pg_catalog.jsonb_array_elements(p_snapshot->'facts') f(value)
  LOOP
    v_statement_id := v_item->>'id';
    v_statement_text := v_item->>'text';
    IF pg_catalog.jsonb_typeof(v_item) IS DISTINCT FROM 'object'
       OR v_item->>'kind' <> 'FACT'
       OR v_statement_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(v_statement_id)) NOT BETWEEN 1 AND 100
       OR v_statement_text IS NULL OR pg_catalog.char_length(pg_catalog.btrim(v_statement_text)) NOT BETWEEN 1 AND 2000
       OR pg_catalog.jsonb_typeof(v_item->'evidenceIds') IS DISTINCT FROM 'array'
       OR pg_catalog.jsonb_array_length(v_item->'evidenceIds') NOT BETWEEN 1 AND 50
       OR EXISTS (
         SELECT 1 FROM pg_catalog.jsonb_array_elements(v_item->'evidenceIds') e(value)
          WHERE pg_catalog.jsonb_typeof(e.value) IS DISTINCT FROM 'string'
             OR (e.value #>> '{}') !~ '^(invoice|payment):[0-9a-fA-F-]{36}$'
       ) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'each fact requires a description and source invoice/payment evidence IDs';
    END IF;
    v_statement_evidence := ARRAY(
      SELECT e.value #>> '{}'
        FROM pg_catalog.jsonb_array_elements(v_item->'evidenceIds') e(value)
    );
    IF pg_catalog.cardinality(v_statement_evidence) <> (
      SELECT pg_catalog.count(DISTINCT x)::integer FROM pg_catalog.unnest(v_statement_evidence) x
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'fact evidence IDs must be unique';
    END IF;
    v_fact_ids := v_fact_ids || v_statement_evidence;
  END LOOP;
  IF EXISTS (
    SELECT 1
      FROM pg_catalog.jsonb_array_elements(p_snapshot->'facts') f(value)
     GROUP BY f.value->>'id'
    HAVING pg_catalog.count(*) > 1
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'fact statement IDs must be unique';
  END IF;

  v_evidence_records := '[]'::jsonb;
  FOR v_item IN SELECT f.value FROM pg_catalog.jsonb_array_elements(p_snapshot->'facts') f(value)
  LOOP
    v_statement_id := v_item->>'id';
    v_statement_evidence := ARRAY(
      SELECT e.value #>> '{}'
        FROM pg_catalog.jsonb_array_elements(v_item->'evidenceIds') e(value)
    );
    v_resolved := public._decision_memory_resolve_evidence(
      v_org, v_statement_evidence,
      'dmfact:' || v_snapshot_id::text || ':' || v_statement_id,
      v_period, v_as_of
    );
    IF pg_catalog.jsonb_array_length(v_resolved->'ids') <> pg_catalog.cardinality(v_statement_evidence) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'one or more fact evidence records are missing, future-dated or outside the active organization';
    END IF;
    v_facts := v_facts || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'id', v_statement_id,
        'kind', 'FACT',
        'text', pg_catalog.btrim(v_item->>'text'),
        'actorRole', v_role,
        'recordedAt', v_now,
        'evidenceIds', v_resolved->'ids',
        'sourceEvidenceIds', to_jsonb(v_statement_evidence)
      )
    );
    v_evidence_records := v_evidence_records || (v_resolved->'records');
  END LOOP;

  FOR v_array_name, v_statement_kind IN
    SELECT x.array_name, x.statement_kind
      FROM (VALUES ('opinions','OPINION'),('hypotheses','HYPOTHESIS')) x(array_name,statement_kind)
  LOOP
    v_input_array := p_snapshot->v_array_name;
    v_normalized_array := '[]'::jsonb;
    FOR v_item IN SELECT a.value FROM pg_catalog.jsonb_array_elements(v_input_array) a(value)
    LOOP
      v_statement_id := v_item->>'id';
      v_statement_text := v_item->>'text';
      IF pg_catalog.jsonb_typeof(v_item) IS DISTINCT FROM 'object'
         OR v_item->>'kind' <> v_statement_kind
         OR v_statement_id IS NULL OR pg_catalog.char_length(pg_catalog.btrim(v_statement_id)) NOT BETWEEN 1 AND 100
         OR v_statement_text IS NULL OR pg_catalog.char_length(pg_catalog.btrim(v_statement_text)) NOT BETWEEN 1 AND 2000 THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision memory opinion or hypothesis entry is invalid';
      END IF;
      v_normalized_array := v_normalized_array || pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id',v_statement_id,'kind',v_statement_kind,'text',pg_catalog.btrim(v_statement_text),
          'actorRole',v_role,'recordedAt',v_now,'evidenceIds','[]'::jsonb
        )
      );
    END LOOP;
    IF v_array_name = 'opinions' THEN v_opinions := v_normalized_array;
    ELSE v_hypotheses := v_normalized_array;
    END IF;
  END LOOP;

  FOR v_item IN SELECT a.value FROM pg_catalog.jsonb_array_elements(p_snapshot->'alternatives') a(value)
  LOOP
    IF pg_catalog.jsonb_typeof(v_item) IS DISTINCT FROM 'object'
       OR v_item->>'id' IS NULL OR pg_catalog.char_length(pg_catalog.btrim(v_item->>'id')) NOT BETWEEN 1 AND 100
       OR v_item->>'label' IS NULL OR pg_catalog.char_length(pg_catalog.btrim(v_item->>'label')) NOT BETWEEN 1 AND 300
       OR (v_item->>'rationale' IS NOT NULL AND pg_catalog.char_length(v_item->>'rationale') > 1000) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision memory alternative is invalid';
    END IF;
  END LOOP;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(p_snapshot->'alternatives') a(value)
     GROUP BY a.value->>'id' HAVING pg_catalog.count(*) > 1
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision alternative IDs must be unique';
  END IF;

  v_assumptions := p_snapshot->'assumptions';
  v_alternatives := coalesce((
    SELECT pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id',a.value->>'id',
        'label',pg_catalog.btrim(a.value->>'label'),
        'rationale',nullif(pg_catalog.btrim(coalesce(a.value->>'rationale','')),''),
        'evidenceIds','[]'::jsonb
      ) ORDER BY a.ordinality
    )
    FROM pg_catalog.jsonb_array_elements(p_snapshot->'alternatives') WITH ORDINALITY a(value,ordinality)
  ), '[]'::jsonb);
  v_lessons := p_snapshot->'lessons';
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(v_assumptions) x(value)
     WHERE pg_catalog.jsonb_typeof(x.value) IS DISTINCT FROM 'string'
        OR pg_catalog.char_length(x.value #>> '{}') > 2000
  ) OR EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(v_lessons) x(value)
     WHERE pg_catalog.jsonb_typeof(x.value) IS DISTINCT FROM 'string'
        OR pg_catalog.char_length(x.value #>> '{}') > 2000
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision memory assumptions or lessons are invalid';
  END IF;

  IF v_current_version > 0 AND p_snapshot = v_current_payload THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision memory has no changes to save';
  END IF;

  v_payload := pg_catalog.jsonb_build_object(
    'asOf',v_as_of,
    'period',v_period,
    'problem',nullif(pg_catalog.btrim(coalesce(p_snapshot->>'problem','')),''),
    'factsReviewed',(p_snapshot->'factsReviewed'),
    'facts',v_facts,
    'opinions',v_opinions,
    'hypotheses',v_hypotheses,
    'assumptions',v_assumptions,
    'alternatives',v_alternatives,
    'chosenOptionId',v_chosen_option_id,
    'assumptionsReviewed',(p_snapshot->'assumptionsReviewed'),
    'actionTaken',nullif(pg_catalog.btrim(coalesce(p_snapshot->>'actionTaken','')),''),
    'reviewDisposition',v_review_disposition,
    'reviewAt',CASE WHEN v_review_at IS NULL THEN NULL ELSE to_jsonb(v_review_at) END,
    'expectedMetric',v_expected_metric,
    'actualMetric',NULL,
    'lessonsReviewed',(p_snapshot->'lessonsReviewed'),
    'lessons',v_lessons,
    'evidenceRecords',v_evidence_records
  );

  IF v_current_version > 0 THEN
    v_corrections := coalesce(v_current_payload->'corrections','[]'::jsonb);
    v_correction := pg_catalog.jsonb_build_object(
      'id',pg_catalog.gen_random_uuid()::text,
      'fromVersion',v_current_version,
      'toVersion',v_current_version + 1,
      'recordedAt',v_now,
      'actorRole',v_role,
      'reason',pg_catalog.btrim(p_reason),
      'originalText',left(v_current_payload::text,4000),
      'correctedText',left(v_payload::text,4000),
      'evidenceIds','[]'::jsonb
    );
    v_corrections := v_corrections || pg_catalog.jsonb_build_array(v_correction);
    v_payload := pg_catalog.jsonb_set(v_payload,'{corrections}',v_corrections,true);
  ELSE
    v_payload := pg_catalog.jsonb_set(v_payload,'{corrections}','[]'::jsonb,true);
  END IF;

  INSERT INTO public.decision_memory_snapshots(
    id,organization_id,decision_outcome_id,version,captured_at,as_of,period_from,period_to,
    actor_profile_id,actor_role,reason,payload
  ) VALUES (
    v_snapshot_id,v_org,p_decision_outcome_id,v_current_version + 1,v_now,v_as_of,
    v_period_from,v_period_to,v_actor,v_role,
    CASE WHEN v_current_version=0 THEN NULL ELSE pg_catalog.btrim(p_reason) END,
    v_payload
  );

  v_result := pg_catalog.jsonb_build_object(
    'ok',true,
    'duplicate',false,
    'snapshot',public._decision_memory_snapshot(v_org,p_decision_outcome_id)
  );

  INSERT INTO public.decision_memory_events(
    organization_id,decision_outcome_id,snapshot_id,event_type,version_from,version_to,
    actor_profile_id,actor_role,idempotency_key,command_payload,result_snapshot
  ) VALUES (
    v_org,p_decision_outcome_id,v_snapshot_id,
    CASE WHEN v_current_version=0 THEN 'CAPTURE' ELSE 'CORRECT' END,
    v_current_version,v_current_version + 1,
    v_actor,v_role,p_idempotency_key,v_command_payload,v_result
  );

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    v_org,v_actor,
    CASE WHEN v_current_version=0 THEN 'decision_memory.captured' ELSE 'decision_memory.corrected' END,
    'decision_memory_snapshot',v_snapshot_id,
    CASE WHEN v_current_payload IS NULL THEN NULL ELSE v_current_payload END,
    v_payload
  );

  RETURN v_result;
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_decision_outcomes(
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
  IF NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'finance permission required to read decision outcomes';
  END IF;

  SELECT p.id,p.organization_id
    INTO v_actor,v_org
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id = p.id
   WHERE p.auth_user_id = auth.uid()
     AND p.is_active
     AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
   LIMIT 1;

  IF v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active finance organization required';
  END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100
     OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 5000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'decision outcome pagination is invalid';
  END IF;

  SELECT pg_catalog.count(*)::integer INTO v_total
    FROM public.decision_outcomes o
   WHERE o.organization_id = v_org;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      page.snapshot || pg_catalog.jsonb_build_object(
        'memorySnapshot',public._decision_memory_snapshot(v_org,page.id)
      )
      ORDER BY page.updated_at DESC,page.id DESC
    ),
    '[]'::jsonb
  )
    INTO v_items
    FROM (
      SELECT o.id,o.updated_at,public._decision_outcome_snapshot(v_org,o.id) AS snapshot
        FROM public.decision_outcomes o
       WHERE o.organization_id = v_org
       ORDER BY o.updated_at DESC,o.id DESC
       LIMIT p_limit OFFSET p_offset
    ) page;

  RETURN pg_catalog.jsonb_build_object(
    'items',v_items,'total',v_total,'limit',p_limit,'offset',p_offset
  );
END;
$function$;
REVOKE ALL ON FUNCTION public._decision_memory_resolve_evidence(uuid,text[],text,jsonb,timestamptz)
  FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public._decision_memory_snapshot(uuid,uuid)
  FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text)
  FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_decision_outcomes(integer,integer)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text)
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_decision_outcomes(integer,integer)
  TO authenticated;
COMMENT ON FUNCTION public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text) IS
  'Captures or corrects an immutable, versioned decision-memory record. Identity, role, tenant, capture time, fact source references, event and audit are server-derived and atomic.';
COMMENT ON FUNCTION public.fetch_decision_outcomes(integer,integer) IS
  'Returns tenant-scoped decision lifecycle records with the latest immutable memory snapshot and a source-backed actual MetricSnapshot when the lifecycle has a validated measurement.';

-- SOURCE: 20261106000000_device_session_keyset_pagination.sql
DROP FUNCTION IF EXISTS public.list_organization_sessions(integer);
CREATE FUNCTION public.list_organization_sessions(
  p_limit integer DEFAULT 50,
  p_after_activity_at timestamptz DEFAULT NULL,
  p_after_created_at timestamptz DEFAULT NULL,
  p_after_session_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_current_session uuid := public.current_auth_session_id();
  v_sessions jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_user_roles() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active organization administrator required to list sessions';
  END IF;

  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 201 THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='session page limit must be between 1 and 201';
  END IF;

  IF ((p_after_activity_at IS NULL) <> (p_after_created_at IS NULL))
     OR ((p_after_activity_at IS NULL) <> (p_after_session_id IS NULL)) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='all session page cursor fields must be supplied together';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles AS p
  WHERE p.id=v_actor
    AND p.auth_user_id=auth.uid()
    AND p.is_active=true
  LIMIT 1;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active administrator organization is required';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      session_row
      ORDER BY activity_at DESC, created_at DESC, session_id DESC
    ),
    '[]'::jsonb
  )
  INTO v_sessions
  FROM (
    SELECT
      s.id AS session_id,
      p.id AS profile_id,
      p.full_name AS display_name,
      p.email,
      s.created_at,
      coalesce(s.refreshed_at,s.updated_at,s.created_at) AS activity_at,
      s.not_after AS expires_at,
      s.user_agent,
      s.ip::text AS ip_address,
      s.id=v_current_session AS is_current_session,
      jsonb_build_object(
        'session_id',s.id,
        'profile_id',p.id,
        'display_name',p.full_name,
        'email',p.email,
        'created_at',s.created_at,
        'last_activity_at',coalesce(s.refreshed_at,s.updated_at,s.created_at),
        'expires_at',s.not_after,
        'user_agent',s.user_agent,
        'ip_address',s.ip::text,
        'is_current_session',s.id=v_current_session
      ) AS session_row
    FROM auth.sessions AS s
    JOIN public.profiles AS p ON p.auth_user_id=s.user_id
    WHERE p.organization_id=v_org
      AND p.is_active=true
      AND (s.not_after IS NULL OR s.not_after > pg_catalog.now())
      AND (
        p_after_session_id IS NULL
        OR ROW(
          coalesce(s.refreshed_at,s.updated_at,s.created_at),
          s.created_at,
          s.id
        ) < ROW(
          p_after_activity_at,
          p_after_created_at,
          p_after_session_id
        )
      )
    ORDER BY
      coalesce(s.refreshed_at,s.updated_at,s.created_at) DESC,
      s.created_at DESC,
      s.id DESC
    LIMIT p_limit
  ) AS scoped_sessions;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES (
    v_org,
    v_actor,
    'auth.sessions.viewed',
    'auth_session_collection',
    NULL,
    NULL,
    jsonb_build_object(
      'session_count',jsonb_array_length(v_sessions),
      'limit',p_limit,
      'cursor_applied',p_after_session_id IS NOT NULL
    )
  );

  RETURN v_sessions;
END
$function$;
REVOKE ALL ON FUNCTION public.list_organization_sessions(integer,timestamptz,timestamptz,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_organization_sessions(integer,timestamptz,timestamptz,uuid) TO authenticated;

-- SOURCE: 20261106001000_admin_product_complete_atomic_save.sql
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
  v_org uuid;
  v_core_payload jsonb;
  v_core_result jsonb;
  v_saved_product_id uuid;
  v_name_en text;
  v_is_featured boolean;
  v_sort_order integer;
  v_before jsonb;
  v_after jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active staff profile required for catalog product save';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles AS p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true
  LIMIT 1;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active organization membership required for catalog product save';
  END IF;

  IF p_payload IS NULL OR jsonb_typeof(p_payload) <> 'object' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='catalog product payload must be a JSON object';
  END IF;

  IF p_payload ? 'name_en' THEN
    IF jsonb_typeof(p_payload->'name_en') NOT IN ('string','null')
       OR length(coalesce(p_payload->>'name_en','')) > 240 THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='English product name must be at most 240 characters';
    END IF;
    v_name_en := nullif(btrim(p_payload->>'name_en'),'');
  END IF;

  IF p_payload ? 'is_featured' THEN
    IF jsonb_typeof(p_payload->'is_featured') <> 'boolean' THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='featured product flag must be boolean';
    END IF;
    v_is_featured := (p_payload->>'is_featured')::boolean;
  END IF;

  IF p_payload ? 'sort_order' THEN
    IF jsonb_typeof(p_payload->'sort_order') <> 'number'
       OR (p_payload->>'sort_order') !~ '^(0|[1-9][0-9]{0,5})$' THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='product display order must be an integer between 0 and 999999';
    END IF;
    v_sort_order := (p_payload->>'sort_order')::integer;
  END IF;

  -- Do not introduce a second product writer: retain the canonical command for
  -- all existing fields and its authorization/stock/price-tier validation.
  v_core_payload := p_payload - 'name_en' - 'is_featured' - 'sort_order';
  v_core_result := public.save_admin_catalog_product(p_product_id,v_core_payload);

  IF jsonb_typeof(v_core_result) <> 'object' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='catalog save returned an invalid result';
  END IF;

  v_saved_product_id := coalesce(
    nullif(v_core_result->>'product_id','')::uuid,
    nullif(v_core_result->>'id','')::uuid,
    nullif(v_core_result->>'productId','')::uuid
  );

  IF v_saved_product_id IS NULL AND p_product_id IS NOT NULL THEN
    v_saved_product_id := p_product_id;
  END IF;

  IF v_saved_product_id IS NULL THEN
    SELECT p.id INTO v_saved_product_id
    FROM public.products AS p
    WHERE p.organization_id=v_org
      AND p.item_code=nullif(v_core_payload->>'item_code','')
    ORDER BY p.created_at DESC,p.id DESC
    LIMIT 1
    FOR UPDATE;
  END IF;

  IF v_saved_product_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='catalog command completed without a resolvable product identifier';
  END IF;

  SELECT to_jsonb(p) INTO v_before
  FROM public.products AS p
  WHERE p.id=v_saved_product_id AND p.organization_id=v_org
  FOR UPDATE;

  IF v_before IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='saved product is outside the active organization';
  END IF;

  UPDATE public.products AS p
  SET
    name_en=CASE WHEN p_payload ? 'name_en' THEN v_name_en ELSE p.name_en END,
    is_featured=CASE WHEN p_payload ? 'is_featured' THEN v_is_featured ELSE p.is_featured END,
    sort_order=CASE WHEN p_payload ? 'sort_order' THEN v_sort_order ELSE p.sort_order END,
    updated_at=now()
  WHERE p.id=v_saved_product_id AND p.organization_id=v_org
  RETURNING to_jsonb(p) INTO v_after;

  IF v_after IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='catalog product metadata could not be persisted';
  END IF;

  IF (v_before->'name_en') IS DISTINCT FROM (v_after->'name_en')
     OR (v_before->'is_featured') IS DISTINCT FROM (v_after->'is_featured')
     OR (v_before->'sort_order') IS DISTINCT FROM (v_after->'sort_order') THEN
    INSERT INTO public.audit_logs(
      organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
    )
    VALUES (
      v_org,v_actor,'catalog.product.metadata_saved','product',v_saved_product_id,
      jsonb_build_object(
        'name_en',v_before->'name_en',
        'is_featured',v_before->'is_featured',
        'sort_order',v_before->'sort_order'
      ),
      jsonb_build_object(
        'name_en',v_after->'name_en',
        'is_featured',v_after->'is_featured',
        'sort_order',v_after->'sort_order'
      )
    );
  END IF;

  RETURN v_core_result || jsonb_build_object(
    'product_id',v_saved_product_id,
    'name_en',v_after->'name_en',
    'is_featured',v_after->'is_featured',
    'sort_order',v_after->'sort_order'
  );
END
$function$;
REVOKE ALL ON FUNCTION public.save_admin_product_with_metadata(uuid,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_admin_product_with_metadata(uuid,jsonb) TO authenticated;

-- SOURCE: 20261106010000_intelligence_shift_operations.sql
CREATE TABLE public.operational_shifts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  business_date date NOT NULL,
  shift_label text NOT NULL CHECK (char_length(btrim(shift_label)) BETWEEN 2 AND 80),
  organization_time_zone text NOT NULL CHECK (char_length(organization_time_zone) BETWEEN 1 AND 80),
  previous_shift_id uuid,
  owner_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  started_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  started_at timestamptz NOT NULL DEFAULT now(),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,business_date,shift_label),
  FOREIGN KEY (organization_id,previous_shift_id)
    REFERENCES public.operational_shifts(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."operational_shifts" TO service_role;
CREATE INDEX operational_shifts_day_idx
  ON public.operational_shifts(organization_id,business_date,started_at DESC);
CREATE TABLE public.operational_shift_cash_counts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  shift_id uuid NOT NULL,
  phase text NOT NULL CHECK (phase IN ('OPENING','CLOSING')),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  counted_amount numeric(18,2) NOT NULL CHECK (counted_amount >= 0 AND counted_amount < 10000000000000000),
  version integer NOT NULL CHECK (version >= 1),
  note text,
  correction_reason text,
  counted_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,shift_id,phase,currency,version),
  FOREIGN KEY (organization_id,shift_id)
    REFERENCES public.operational_shifts(organization_id,id) ON DELETE RESTRICT,
  CHECK (correction_reason IS NULL OR char_length(btrim(correction_reason)) BETWEEN 5 AND 500)
);
GRANT ALL ON TABLE public."operational_shift_cash_counts" TO service_role;
CREATE INDEX operational_shift_cash_latest_idx
  ON public.operational_shift_cash_counts(organization_id,shift_id,currency,phase,version DESC);
CREATE TABLE public.operational_shift_handover_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  previous_shift_id uuid NOT NULL,
  current_shift_id uuid NOT NULL,
  handover_id uuid,
  action text NOT NULL CHECK (action IN ('RECORDED','ACCEPTED')),
  outgoing_owner_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  incoming_owner_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  open_item_refs jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(open_item_refs)='array'),
  reason text,
  note text,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,idempotency_key),
  FOREIGN KEY (organization_id,previous_shift_id)
    REFERENCES public.operational_shifts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,current_shift_id)
    REFERENCES public.operational_shifts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,handover_id)
    REFERENCES public.operational_shift_handover_events(organization_id,id) ON DELETE RESTRICT,
  CHECK (
    (action='RECORDED' AND handover_id IS NULL
      AND previous_shift_id<>current_shift_id
      AND char_length(coalesce(reason,''))<=500
      AND char_length(coalesce(note,''))<=2000)
    OR
    (action='ACCEPTED' AND handover_id IS NOT NULL
      AND open_item_refs='[]'::jsonb AND reason IS NULL AND note IS NULL)
  )
);
GRANT ALL ON TABLE public."operational_shift_handover_events" TO service_role;
CREATE UNIQUE INDEX operational_shift_handover_one_acceptance_idx
  ON public.operational_shift_handover_events(organization_id,handover_id)
  WHERE action='ACCEPTED';
CREATE INDEX operational_shift_handover_chain_idx
  ON public.operational_shift_handover_events(organization_id,current_shift_id,created_at DESC);
CREATE TABLE public.operational_shift_workspace_snapshots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  shift_id uuid NOT NULL,
  snapshot_kind text NOT NULL CHECK (snapshot_kind IN ('OPENING','CLOSEOUT')),
  version integer NOT NULL CHECK (version>=1),
  payload jsonb NOT NULL CHECK (jsonb_typeof(payload)='object'),
  source_fingerprint text NOT NULL CHECK (source_fingerprint ~ '^[0-9a-f]{32}$'),
  captured_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  captured_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,shift_id,snapshot_kind,version),
  FOREIGN KEY (organization_id,shift_id)
    REFERENCES public.operational_shifts(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."operational_shift_workspace_snapshots" TO service_role;
CREATE INDEX operational_shift_snapshots_history_idx
  ON public.operational_shift_workspace_snapshots(organization_id,shift_id,snapshot_kind,version DESC);
ALTER TABLE public.operational_shifts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operational_shift_cash_counts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operational_shift_handover_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.operational_shift_workspace_snapshots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.operational_shifts,public.operational_shift_cash_counts,public.operational_shift_handover_events,
  public.operational_shift_workspace_snapshots FROM PUBLIC,anon,authenticated;
GRANT ALL ON public.operational_shifts,public.operational_shift_cash_counts,public.operational_shift_handover_events,
  public.operational_shift_workspace_snapshots TO service_role;
CREATE OR REPLACE FUNCTION public.reject_operational_shift_history_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION 'operational shift evidence is append-only' USING ERRCODE = '55000';
END;
$function$;
REVOKE ALL ON FUNCTION public.reject_operational_shift_history_mutation() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER operational_shift_cash_counts_append_only
  BEFORE UPDATE OR DELETE ON public.operational_shift_cash_counts
  FOR EACH ROW EXECUTE FUNCTION public.reject_operational_shift_history_mutation();
CREATE TRIGGER operational_shift_handover_events_append_only
  BEFORE UPDATE OR DELETE ON public.operational_shift_handover_events
  FOR EACH ROW EXECUTE FUNCTION public.reject_operational_shift_history_mutation();
CREATE TRIGGER operational_shift_snapshots_append_only
  BEFORE UPDATE OR DELETE ON public.operational_shift_workspace_snapshots
  FOR EACH ROW EXECUTE FUNCTION public.reject_operational_shift_history_mutation();
CREATE OR REPLACE FUNCTION public.start_operational_shift(
  p_business_date date,
  p_shift_label text,
  p_time_zone text,
  p_idempotency_key uuid,
  p_previous_shift_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_label text:=pg_catalog.btrim(coalesce(p_shift_label,''));
  v_zone text:=pg_catalog.btrim(coalesce(p_time_zone,''));
  v_fingerprint text;
  v_existing public.operational_shifts%ROWTYPE;
  v_previous uuid;
  v_shift public.operational_shifts%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT (public.is_staff() OR public.can_manage_finance()) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff or finance permission required to start a shift';
  END IF;
  IF p_business_date IS NULL OR p_idempotency_key IS NULL
     OR char_length(v_label) NOT BETWEEN 2 AND 80
     OR NOT EXISTS(SELECT 1 FROM pg_catalog.pg_timezone_names WHERE name=v_zone) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid business date, shift label, IANA time zone and idempotency key are required';
  END IF;

  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'business_date',p_business_date,'shift_label',v_label,'time_zone',v_zone,
    'previous_shift_id',p_previous_shift_id
  )::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':operational-shift:'||p_idempotency_key::text,0)
  );
  SELECT s.* INTO v_existing FROM public.operational_shifts s
    WHERE s.organization_id=v_org AND s.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='shift idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'shift_id',v_existing.id,'previous_shift_id',v_existing.previous_shift_id,
      'business_date',v_existing.business_date,'shift_label',v_existing.shift_label,
      'started_at',v_existing.started_at,'idempotent_replay',true
    );
  END IF;

  v_previous:=p_previous_shift_id;
  IF v_previous IS NULL THEN
    SELECT s.id INTO v_previous FROM public.operational_shifts s
      WHERE s.organization_id=v_org AND s.started_at<=pg_catalog.now()
      ORDER BY s.started_at DESC,s.id DESC LIMIT 1;
  ELSIF NOT EXISTS(
    SELECT 1 FROM public.operational_shifts s
      WHERE s.id=v_previous AND s.organization_id=v_org AND s.started_at<=pg_catalog.now()
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='previous shift is unavailable in this organization';
  END IF;

  INSERT INTO public.operational_shifts(
    organization_id,business_date,shift_label,organization_time_zone,previous_shift_id,
    owner_profile_id,started_by_profile_id,idempotency_key,payload_fingerprint
  ) VALUES (
    v_org,p_business_date,v_label,v_zone,v_previous,v_actor,v_actor,p_idempotency_key,v_fingerprint
  ) RETURNING * INTO v_shift;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'operational_shift.started','operational_shift',v_shift.id,
    pg_catalog.jsonb_build_object(
      'business_date',p_business_date,'shift_label',v_label,'time_zone',v_zone,
      'previous_shift_id',v_previous
    ));
  RETURN pg_catalog.jsonb_build_object(
    'shift_id',v_shift.id,'previous_shift_id',v_shift.previous_shift_id,
    'business_date',v_shift.business_date,'shift_label',v_shift.shift_label,
    'started_at',v_shift.started_at,'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.record_operational_shift_cash_count(
  p_shift_id uuid,
  p_phase text,
  p_currency text,
  p_counted_amount numeric,
  p_note text,
  p_correction_reason text,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_phase text:=pg_catalog.upper(pg_catalog.btrim(coalesce(p_phase,'')));
  v_currency text:=pg_catalog.upper(pg_catalog.btrim(coalesce(p_currency,'')));
  v_existing public.operational_shift_cash_counts%ROWTYPE;
  v_version integer;
  v_fingerprint text;
  v_count public.operational_shift_cash_counts%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to record a cash count';
  END IF;
  IF p_shift_id IS NULL OR p_idempotency_key IS NULL OR v_phase NOT IN ('OPENING','CLOSING')
     OR v_currency !~ '^[A-Z]{3}$' OR p_counted_amount IS NULL
     OR p_counted_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_counted_amount<0 OR p_counted_amount>=10000000000000000
     OR char_length(coalesce(p_note,''))>1000 OR char_length(coalesce(p_correction_reason,''))>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid shift, phase, ISO currency and nonnegative counted amount are required';
  END IF;
  IF NOT EXISTS(SELECT 1 FROM public.operational_shifts s WHERE s.id=p_shift_id AND s.organization_id=v_org) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='shift is unavailable in this organization';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'shift_id',p_shift_id,'phase',v_phase,'currency',v_currency,
    'counted_amount',p_counted_amount,'note',coalesce(p_note,''),
    'correction_reason',coalesce(p_correction_reason,'')
  )::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':shift-cash:'||p_idempotency_key::text,0)
  );
  SELECT c.* INTO v_existing FROM public.operational_shift_cash_counts c
    WHERE c.organization_id=v_org AND c.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash-count idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'cash_count_id',v_existing.id,'version',v_existing.version,
      'counted_at',v_existing.created_at,'idempotent_replay',true
    );
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':shift-cash-version:'||p_shift_id::text||':'||v_phase||':'||v_currency,0)
  );
  SELECT coalesce(max(c.version),0)+1 INTO v_version
    FROM public.operational_shift_cash_counts c
    WHERE c.organization_id=v_org AND c.shift_id=p_shift_id
      AND c.phase=v_phase AND c.currency=v_currency;
  IF v_version>1 AND char_length(pg_catalog.btrim(coalesce(p_correction_reason,'')))<5 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a correction requires a reason of at least five characters';
  END IF;

  INSERT INTO public.operational_shift_cash_counts(
    organization_id,shift_id,phase,currency,counted_amount,version,note,correction_reason,
    counted_by_profile_id,idempotency_key,payload_fingerprint
  ) VALUES (
    v_org,p_shift_id,v_phase,v_currency,round(p_counted_amount,2),v_version,
    nullif(pg_catalog.btrim(coalesce(p_note,'')),''),nullif(pg_catalog.btrim(coalesce(p_correction_reason,'')),''),
    v_actor,p_idempotency_key,v_fingerprint
  ) RETURNING * INTO v_count;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'operational_shift.cash_count_recorded','operational_shift_cash_count',v_count.id,
    pg_catalog.jsonb_build_object(
      'shift_id',p_shift_id,'phase',v_phase,'currency',v_currency,
      'counted_amount',v_count.counted_amount,'version',v_version,
      'correction_reason',v_count.correction_reason
    ));
  RETURN pg_catalog.jsonb_build_object(
    'cash_count_id',v_count.id,'version',v_count.version,
    'counted_at',v_count.created_at,'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.record_operational_shift_handover(
  p_current_shift_id uuid,
  p_open_item_refs jsonb,
  p_reason text,
  p_note text,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_current public.operational_shifts%ROWTYPE;
  v_previous public.operational_shifts%ROWTYPE;
  v_handover public.operational_shift_handover_events%ROWTYPE;
  v_ref text;
  v_fingerprint text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT (public.is_staff() OR public.can_manage_finance()) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff permission required to record a shift handover';
  END IF;
  IF p_current_shift_id IS NULL OR p_idempotency_key IS NULL
     OR p_open_item_refs IS NULL OR pg_catalog.jsonb_typeof(p_open_item_refs)<>'array'
     OR (CASE WHEN pg_catalog.jsonb_typeof(p_open_item_refs)='array' THEN pg_catalog.jsonb_array_length(p_open_item_refs)>200 ELSE true END)
     OR char_length(coalesce(p_reason,''))>500 OR char_length(coalesce(p_note,''))>2000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid shift handover payload is required';
  END IF;
  SELECT s.* INTO v_current FROM public.operational_shifts s
    WHERE s.id=p_current_shift_id AND s.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_current.previous_shift_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='current shift has no available previous shift to hand over from';
  END IF;
  SELECT s.* INTO v_previous FROM public.operational_shifts s
    WHERE s.id=v_current.previous_shift_id AND s.organization_id=v_org;
  IF NOT FOUND OR v_previous.owner_profile_id IS NULL OR v_current.owner_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='outgoing or incoming shift owner is unavailable';
  END IF;
  IF v_actor<>v_previous.owner_profile_id AND NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only the outgoing owner or a manager may record this handover';
  END IF;
  IF NOT EXISTS(
    SELECT 1 FROM public.profiles p
    WHERE p.id=v_current.owner_profile_id AND p.organization_id=v_org
      AND p.is_active AND p.auth_user_id IS NOT NULL
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='incoming shift owner is no longer an active user in this organization';
  END IF;
  IF EXISTS(
    SELECT 1 FROM pg_catalog.jsonb_array_elements(p_open_item_refs) AS item(value)
    WHERE pg_catalog.jsonb_typeof(item.value)<>'string'
       OR item.value#>>'{}' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
  ) OR (SELECT count(*) FROM pg_catalog.jsonb_array_elements_text(p_open_item_refs))
       <> (SELECT count(DISTINCT value) FROM pg_catalog.jsonb_array_elements_text(p_open_item_refs)) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='handover references must be unique source UUIDs';
  END IF;
  FOR v_ref IN SELECT value FROM pg_catalog.jsonb_array_elements_text(p_open_item_refs) LOOP
    IF NOT (
      EXISTS(SELECT 1 FROM public.ai_tasks t WHERE t.id=v_ref::uuid AND t.organization_id=v_org AND t.status IN ('pending','in_progress') AND public.can_view_operational_task_role(t.task_role))
      OR EXISTS(SELECT 1 FROM public.orders o WHERE o.id=v_ref::uuid AND o.organization_id=v_org AND o.status IN ('draft','pending','confirmed','processing','shipped')
        AND (o.created_at AT TIME ZONE v_current.organization_time_zone)::date=v_current.business_date)
      OR (public.can_manage_finance() AND EXISTS(SELECT 1 FROM public.customer_invoices i WHERE i.id=v_ref::uuid AND i.organization_id=v_org AND i.status IN ('issued','partially_paid')))
      OR EXISTS(SELECT 1 FROM public.inventory_balances ib
        JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
        JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org AND w.is_active
        WHERE ib.id=v_ref::uuid AND coalesce(ib.quantity_available,0)<=coalesce(ib.reorder_point,0))
      OR EXISTS(SELECT 1 FROM public.stock_count_lines line
        JOIN public.stock_count_sessions session ON session.id=line.session_id AND session.organization_id=line.organization_id
        WHERE line.id=v_ref::uuid AND line.organization_id=v_org AND session.status IN ('open','completed')
          AND line.variance IS NOT NULL AND line.variance<>0
          AND (session.started_at AT TIME ZONE v_current.organization_time_zone)::date=v_current.business_date)
      OR EXISTS(SELECT 1 FROM public.ai_alerts a WHERE a.id=v_ref::uuid AND a.organization_id=v_org AND NOT a.is_resolved)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='handover contains a missing, resolved or cross-organization source reference';
    END IF;
  END LOOP;

  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'current_shift_id',p_current_shift_id,'open_item_refs',p_open_item_refs,
    'reason',coalesce(p_reason,''),'note',coalesce(p_note,'')
  )::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':shift-handover:'||p_idempotency_key::text,0)
  );
  SELECT e.* INTO v_handover FROM public.operational_shift_handover_events e
    WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_handover.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='handover idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object('handover_id',v_handover.id,'recorded_at',v_handover.created_at,'idempotent_replay',true);
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':shift-handover-current:'||p_current_shift_id::text,0)
  );
  IF EXISTS(
    SELECT 1 FROM public.operational_shift_handover_events e
      WHERE e.organization_id=v_org AND e.current_shift_id=p_current_shift_id AND e.action='RECORDED'
  ) AND char_length(pg_catalog.btrim(coalesce(p_reason,'')))<5 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a replacement handover event requires a reason';
  END IF;

  INSERT INTO public.operational_shift_handover_events(
    organization_id,previous_shift_id,current_shift_id,action,
    outgoing_owner_profile_id,incoming_owner_profile_id,open_item_refs,reason,note,
    actor_profile_id,idempotency_key,payload_fingerprint
  ) VALUES(
    v_org,v_previous.id,v_current.id,'RECORDED',
    v_previous.owner_profile_id,v_current.owner_profile_id,p_open_item_refs,
    nullif(pg_catalog.btrim(coalesce(p_reason,'')),''),nullif(pg_catalog.btrim(coalesce(p_note,'')),''),
    v_actor,p_idempotency_key,v_fingerprint
  ) RETURNING * INTO v_handover;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'operational_shift.handover_recorded','operational_shift_handover',v_handover.id,
    pg_catalog.jsonb_build_object(
      'previous_shift_id',v_previous.id,'current_shift_id',v_current.id,
      'outgoing_owner_profile_id',v_previous.owner_profile_id,
      'incoming_owner_profile_id',v_current.owner_profile_id,
      'open_item_refs',p_open_item_refs,'reason',v_handover.reason
    ));
  RETURN pg_catalog.jsonb_build_object('handover_id',v_handover.id,'recorded_at',v_handover.created_at,'idempotent_replay',false);
END;
$function$;
CREATE OR REPLACE FUNCTION public.accept_operational_shift_handover(
  p_handover_id uuid,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_record public.operational_shift_handover_events%ROWTYPE;
  v_existing public.operational_shift_handover_events%ROWTYPE;
  v_fingerprint text;
  v_acceptance public.operational_shift_handover_events%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR p_handover_id IS NULL
     OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='authenticated active profile required to accept handover';
  END IF;
  SELECT e.* INTO v_record FROM public.operational_shift_handover_events e
    WHERE e.id=p_handover_id AND e.organization_id=v_org AND e.action='RECORDED' FOR UPDATE;
  IF NOT FOUND OR v_record.incoming_owner_profile_id<>v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only the assigned incoming shift owner may accept this handover';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object('handover_id',p_handover_id,'action','ACCEPTED')::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':shift-handover-accept:'||p_idempotency_key::text,0)
  );
  SELECT e.* INTO v_existing FROM public.operational_shift_handover_events e
    WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='handover acceptance idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object('handover_id',p_handover_id,'accepted_at',v_existing.created_at,'idempotent_replay',true);
  END IF;
  IF EXISTS(
    SELECT 1 FROM public.operational_shift_handover_events e
      WHERE e.organization_id=v_org AND e.handover_id=p_handover_id AND e.action='ACCEPTED'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='handover has already been accepted';
  END IF;

  INSERT INTO public.operational_shift_handover_events(
    organization_id,previous_shift_id,current_shift_id,handover_id,action,
    outgoing_owner_profile_id,incoming_owner_profile_id,open_item_refs,
    actor_profile_id,idempotency_key,payload_fingerprint
  ) VALUES(
    v_org,v_record.previous_shift_id,v_record.current_shift_id,v_record.id,'ACCEPTED',
    v_record.outgoing_owner_profile_id,v_record.incoming_owner_profile_id,'[]'::jsonb,
    v_actor,p_idempotency_key,v_fingerprint
  ) RETURNING * INTO v_acceptance;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'operational_shift.handover_accepted','operational_shift_handover',v_record.id,
    pg_catalog.jsonb_build_object('acceptance_event_id',v_acceptance.id,'current_shift_id',v_record.current_shift_id));
  RETURN pg_catalog.jsonb_build_object('handover_id',p_handover_id,'accepted_at',v_acceptance.created_at,'idempotent_replay',false);
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_operational_shift_workspace(
  p_business_date date,
  p_shift_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_shift public.operational_shifts%ROWTYPE;
  v_previous public.operational_shifts%ROWTYPE;
  v_as_of timestamptz:=pg_catalog.now();
  v_period jsonb;
  v_task_count integer:=0;
  v_order_count integer:=0;
  v_task_items jsonb:='[]'::jsonb;
  v_order_items jsonb:='[]'::jsonb;
  v_invoice_items jsonb:='[]'::jsonb;
  v_receipt_items jsonb:='[]'::jsonb;
  v_payment_items jsonb:='[]'::jsonb;
  v_inventory_items jsonb:='[]'::jsonb;
  v_alert_items jsonb:='[]'::jsonb;
  v_invoice_count integer:=0;
  v_receipt_count integer:=0;
  v_payment_count integer:=0;
  v_inventory_count integer:=0;
  v_alert_count integer:=0;
  v_can_finance boolean:=false;
  v_can_purchase boolean:=false;
  v_can_staff boolean:=false;
  v_items jsonb:='[]'::jsonb;
  v_coverage jsonb:='[]'::jsonb;
  v_evidence jsonb:='[]'::jsonb;
  v_cash_controls jsonb:='[]'::jsonb;
  v_handover jsonb;
  v_handover_record public.operational_shift_handover_events%ROWTYPE;
  v_accepted_at timestamptz;
  v_currency_count integer:=0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT (public.is_staff() OR public.can_manage_finance()) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff or finance permission required to read the shift workspace';
  END IF;
  IF p_business_date IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='business date is required';
  END IF;
  v_can_finance:=public.can_manage_finance();
  v_can_purchase:=public.purchase_orders_can_manage();
  v_can_staff:=public.is_staff();
  SELECT s.* INTO v_shift FROM public.operational_shifts s
    WHERE s.organization_id=v_org AND s.business_date=p_business_date
      AND (p_shift_id IS NULL OR s.id=p_shift_id)
    ORDER BY s.started_at DESC,s.id DESC LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='no operational shift exists for this date; start a shift first';
  END IF;

  v_period:=pg_catalog.jsonb_build_object('from',v_shift.business_date::text,'to',v_shift.business_date::text);

  SELECT count(*)::integer INTO v_task_count
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND t.status IN ('pending','in_progress')
      AND public.can_view_operational_task_role(t.task_role);
  SELECT coalesce(pg_catalog.jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb)
    INTO v_task_items
    FROM (
      SELECT pg_catalog.jsonb_build_object(
        'id','task:'||t.id::text,'sourceKey','TASKS','sourceRef',t.id::text,
        'title',t.title,'summary',t.description,
        'state',CASE WHEN t.status='in_progress' THEN 'IN_PROGRESS' ELSE 'OPEN' END,
        'severity',CASE WHEN t.priority='critical' THEN 'CRITICAL' WHEN t.priority='high' THEN 'WARNING' ELSE 'INFO' END,
        'updatedAt',coalesce(t.updated_at,t.created_at,v_as_of),
        'ownerProfileId',t.assigned_to,'dueAt',t.due_at,
        'amount',NULL,'currency',NULL,'evidenceIds',pg_catalog.jsonb_build_array('E_TASKS')
      ) AS row_value,coalesce(t.due_at,t.created_at) AS sort_key
      FROM public.ai_tasks t
      WHERE t.organization_id=v_org AND t.status IN ('pending','in_progress')
        AND public.can_view_operational_task_role(t.task_role)
      ORDER BY (t.priority='critical') DESC,(t.priority='high') DESC,
        coalesce(t.due_at,t.created_at) ASC,t.id
      LIMIT 60
    ) task_rows;

  SELECT count(*)::integer INTO v_order_count
    FROM public.orders o
    WHERE o.organization_id=v_org
      AND o.status IN ('draft','pending','confirmed','processing','shipped')
      AND (o.created_at AT TIME ZONE v_shift.organization_time_zone)::date=v_shift.business_date;
  SELECT coalesce(pg_catalog.jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb)
    INTO v_order_items
    FROM (
      SELECT pg_catalog.jsonb_build_object(
        'id','order:'||o.id::text,'sourceKey','ORDERS','sourceRef',o.id::text,
        'title','طلب '||o.order_number,'summary','حالة الطلب: '||o.status,
        'state',CASE WHEN o.status IN ('confirmed','processing','shipped') THEN 'IN_PROGRESS'
          WHEN o.status IN ('draft','pending') THEN 'OPEN' ELSE 'UNKNOWN' END,
        'severity',CASE WHEN o.status='pending' THEN 'WARNING' ELSE 'INFO' END,
        'updatedAt',coalesce(o.updated_at,o.created_at,v_as_of),
        'ownerProfileId',o.created_by,'dueAt',NULL,
        'amount',NULL,'currency',NULL,'evidenceIds',pg_catalog.jsonb_build_array('E_ORDERS')
      ) AS row_value,o.created_at AS sort_key
      FROM public.orders o
      WHERE o.organization_id=v_org
        AND o.status IN ('draft','pending','confirmed','processing','shipped')
        AND (o.created_at AT TIME ZONE v_shift.organization_time_zone)::date=v_shift.business_date
      ORDER BY o.created_at,o.id
      LIMIT 60
    ) order_rows;


  IF v_can_finance THEN
    SELECT count(*)::integer INTO v_invoice_count
      FROM public.customer_invoices i
      WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid');
    SELECT coalesce(pg_catalog.jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb)
      INTO v_invoice_items
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'id','invoice:'||i.id::text,'sourceKey','INVOICES','sourceRef',i.id::text,
          'title','فاتورة '||i.invoice_number,'summary','حالة الفاتورة: '||i.status,
          'state',CASE WHEN i.due_at IS NOT NULL AND i.due_at<v_as_of THEN 'BLOCKED' ELSE 'OPEN' END,
          'severity',CASE WHEN i.due_at IS NOT NULL AND i.due_at<v_as_of THEN 'CRITICAL' ELSE 'WARNING' END,
          'updatedAt',i.issued_at,'ownerProfileId',NULL,'dueAt',i.due_at,
          'amount',i.total_amount,'currency',i.currency,'evidenceIds',pg_catalog.jsonb_build_array('E_INVOICES')
        ) AS row_value,coalesce(i.due_at,i.issued_at) AS sort_key
        FROM public.customer_invoices i
        WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid')
        ORDER BY (i.due_at IS NOT NULL AND i.due_at<v_as_of) DESC,
          coalesce(i.due_at,i.issued_at),i.id
        LIMIT 60
      ) invoice_rows;

    SELECT count(*)::integer INTO v_payment_count
      FROM (
        SELECT cp.id
          FROM public.customer_payments cp
         WHERE cp.organization_id=v_org
           AND (cp.paid_at AT TIME ZONE v_shift.organization_time_zone)::date=v_shift.business_date
        UNION ALL
        SELECT sp.id
          FROM public.purchase_supplier_payments sp
         WHERE sp.organization_id=v_org AND sp.payment_date=v_shift.business_date AND sp.status<>'void'
      ) payment_sources;
    SELECT coalesce(pg_catalog.jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb)
      INTO v_payment_items
      FROM (
        SELECT row_value,sort_key FROM (
          SELECT pg_catalog.jsonb_build_object(
            'id','customer-payment:'||cp.id::text,'sourceKey','PAYMENTS','sourceRef',cp.id::text,
            'title','مقبوض عميل '||pg_catalog.left(cp.id::text,8),
            'summary','وسيلة الدفع: '||cp.payment_method,
            'state','RESOLVED','severity','INFO','updatedAt',cp.paid_at,
            'ownerProfileId',cp.created_by,'dueAt',NULL,
            'amount',cp.amount,'currency',i.currency,'evidenceIds',pg_catalog.jsonb_build_array('E_PAYMENTS')
          ) AS row_value,cp.paid_at AS sort_key
          FROM public.customer_payments cp
          JOIN public.customer_invoices i ON i.id=cp.invoice_id AND i.organization_id=cp.organization_id
          WHERE cp.organization_id=v_org
            AND (cp.paid_at AT TIME ZONE v_shift.organization_time_zone)::date=v_shift.business_date
          UNION ALL
          SELECT pg_catalog.jsonb_build_object(
            'id','supplier-payment:'||sp.id::text,'sourceKey','PAYMENTS','sourceRef',sp.id::text,
            'title','دفعة مورد '||sp.payment_number::text,
            'summary','وسيلة الدفع: '||sp.payment_method,
            'state','RESOLVED','severity','INFO',
            'updatedAt',(sp.payment_date::timestamp AT TIME ZONE v_shift.organization_time_zone),
            'ownerProfileId',sp.created_by_profile_id,'dueAt',NULL,
            'amount',sp.amount,'currency',sp.currency,'evidenceIds',pg_catalog.jsonb_build_array('E_PAYMENTS')
          ) AS row_value,(sp.payment_date::timestamp AT TIME ZONE v_shift.organization_time_zone) AS sort_key
          FROM public.purchase_supplier_payments sp
          WHERE sp.organization_id=v_org AND sp.payment_date=v_shift.business_date AND sp.status<>'void'
        ) payment_rows
        ORDER BY sort_key
        LIMIT 60
      ) payment_limited;
  END IF;

  IF v_can_purchase THEN
    SELECT count(*)::integer INTO v_receipt_count
      FROM public.purchase_receipts r
      WHERE r.organization_id=v_org
        AND (r.received_at AT TIME ZONE v_shift.organization_time_zone)::date=v_shift.business_date;
    SELECT coalesce(pg_catalog.jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb)
      INTO v_receipt_items
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'id','receipt:'||r.id::text,'sourceKey','RECEIPTS','sourceRef',r.id::text,
          'title','استلام '||r.receipt_number,'summary','استلام فعلي مسجل في المستودع.',
          'state','RESOLVED','severity','INFO','updatedAt',r.received_at,
          'ownerProfileId',r.received_by,'dueAt',NULL,
          'amount',NULL,'currency',NULL,'evidenceIds',pg_catalog.jsonb_build_array('E_RECEIPTS')
        ) AS row_value,r.received_at AS sort_key
        FROM public.purchase_receipts r
        WHERE r.organization_id=v_org
          AND (r.received_at AT TIME ZONE v_shift.organization_time_zone)::date=v_shift.business_date
        ORDER BY r.received_at,r.id
        LIMIT 60
      ) receipt_rows;
  END IF;

  IF v_can_staff THEN
    SELECT count(*)::integer INTO v_inventory_count
      FROM (
        SELECT ib.id
          FROM public.inventory_balances ib
          JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
          JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org AND w.is_active
         WHERE coalesce(ib.quantity_available,0)<=coalesce(ib.reorder_point,0)
        UNION ALL
        SELECT line.id
          FROM public.stock_count_lines line
          JOIN public.stock_count_sessions session
            ON session.id=line.session_id AND session.organization_id=line.organization_id
         WHERE line.organization_id=v_org AND session.status IN ('open','completed')
           AND line.variance IS NOT NULL AND line.variance<>0
           AND (session.started_at AT TIME ZONE v_shift.organization_time_zone)::date=v_shift.business_date
      ) inventory_sources;
    SELECT coalesce(pg_catalog.jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb)
      INTO v_inventory_items
      FROM (
        SELECT row_value,sort_key FROM (
          SELECT pg_catalog.jsonb_build_object(
            'id','stock:'||ib.id::text,'sourceKey','INVENTORY','sourceRef',ib.id::text,
            'title','مخزون منخفض: '||coalesce(p.item_code,p.name,ib.product_id::text),
            'summary','المتاح: '||coalesce(ib.quantity_available,0)::text||'؛ حد إعادة الطلب: '||coalesce(ib.reorder_point,0)::text,
            'state',CASE WHEN coalesce(ib.quantity_available,0)<=0 THEN 'BLOCKED' ELSE 'OPEN' END,
            'severity',CASE WHEN coalesce(ib.quantity_available,0)<=0 THEN 'CRITICAL' ELSE 'WARNING' END,
            'updatedAt',coalesce(ib.updated_at,ib.created_at,v_as_of),
            'ownerProfileId',NULL,'dueAt',NULL,'amount',NULL,'currency',NULL,
            'evidenceIds',pg_catalog.jsonb_build_array('E_INVENTORY')
          ) AS row_value,coalesce(ib.last_movement_at,ib.updated_at,ib.created_at) AS sort_key
          FROM public.inventory_balances ib
          JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
          JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org AND w.is_active
          WHERE coalesce(ib.quantity_available,0)<=coalesce(ib.reorder_point,0)
          UNION ALL
          SELECT pg_catalog.jsonb_build_object(
            'id','variance:'||line.id::text,'sourceKey','INVENTORY','sourceRef',line.id::text,
            'title','فرق جرد: '||coalesce(line.product_code,line.product_name,line.product_id::text),
            'summary','المتوقع: '||line.expected_quantity::text||'؛ المعدود: '||coalesce(line.counted_quantity,0)::text||'؛ الفرق: '||line.variance::text,
            'state','BLOCKED','severity','CRITICAL',
            'updatedAt',coalesce(line.completed_at,session.started_at,v_as_of),
            'ownerProfileId',session.started_by,'dueAt',NULL,'amount',NULL,'currency',NULL,
            'evidenceIds',pg_catalog.jsonb_build_array('E_INVENTORY')
          ) AS row_value,coalesce(line.completed_at,session.started_at) AS sort_key
          FROM public.stock_count_lines line
          JOIN public.stock_count_sessions session
            ON session.id=line.session_id AND session.organization_id=line.organization_id
          WHERE line.organization_id=v_org AND session.status IN ('open','completed')
            AND line.variance IS NOT NULL AND line.variance<>0
            AND (session.started_at AT TIME ZONE v_shift.organization_time_zone)::date=v_shift.business_date
        ) inventory_rows
        ORDER BY sort_key
        LIMIT 60
      ) inventory_limited;

    SELECT count(*)::integer INTO v_alert_count
      FROM public.ai_alerts a
      WHERE a.organization_id=v_org AND NOT a.is_resolved;
    SELECT coalesce(pg_catalog.jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb)
      INTO v_alert_items
      FROM (
        SELECT pg_catalog.jsonb_build_object(
          'id','alert:'||a.id::text,'sourceKey','REMINDERS','sourceRef',a.id::text,
          'title',a.title,'summary',a.body,
          'state','OPEN',
          'severity',CASE WHEN lower(a.severity)='critical' THEN 'CRITICAL'
            WHEN lower(a.severity)='warning' THEN 'WARNING' ELSE 'INFO' END,
          'updatedAt',a.created_at,'ownerProfileId',NULL,'dueAt',NULL,
          'amount',NULL,'currency',NULL,'evidenceIds',pg_catalog.jsonb_build_array('E_REMINDERS')
        ) AS row_value,a.created_at AS sort_key
        FROM public.ai_alerts a
        WHERE a.organization_id=v_org AND NOT a.is_resolved
        ORDER BY CASE lower(a.severity) WHEN 'critical' THEN 0 WHEN 'warning' THEN 1 ELSE 2 END,
          a.created_at,a.id
        LIMIT 60
      ) alert_rows;
  END IF;

  v_items:=v_task_items||v_order_items||v_invoice_items||v_receipt_items||
    v_payment_items||v_inventory_items||v_alert_items;

  IF v_shift.previous_shift_id IS NOT NULL THEN
    SELECT s.* INTO v_previous FROM public.operational_shifts s
      WHERE s.id=v_shift.previous_shift_id AND s.organization_id=v_org;
    SELECT e.* INTO v_handover_record
      FROM public.operational_shift_handover_events e
      WHERE e.organization_id=v_org AND e.previous_shift_id=v_shift.previous_shift_id
        AND e.current_shift_id=v_shift.id AND e.action='RECORDED'
      ORDER BY e.created_at DESC,e.id DESC LIMIT 1;
    IF FOUND THEN
      SELECT a.created_at INTO v_accepted_at
        FROM public.operational_shift_handover_events a
        WHERE a.organization_id=v_org AND a.handover_id=v_handover_record.id AND a.action='ACCEPTED'
        ORDER BY a.created_at DESC LIMIT 1;
    ELSE
      v_accepted_at:=NULL;
    END IF;
  END IF;

  v_evidence:=pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object(
      'id','E_TASKS','source',pg_catalog.jsonb_build_object('kind','TABLE','name','ai_tasks','recordId',v_shift.id::text),
      'sourceTimestamp',v_as_of,'asOf',v_as_of,'period',v_period,'status',CASE WHEN v_task_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
      'completeness',CASE WHEN v_task_count<=250 THEN 'COMPLETE' ELSE 'PARTIAL' END,
      'quality',CASE WHEN v_task_count<=250 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'warnings','[]'::jsonb
    ),
    pg_catalog.jsonb_build_object(
      'id','E_ORDERS','source',pg_catalog.jsonb_build_object('kind','TABLE','name','orders','recordId',v_shift.id::text),
      'sourceTimestamp',v_as_of,'asOf',v_as_of,'period',v_period,'status',CASE WHEN v_order_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
      'completeness',CASE WHEN v_order_count<=250 THEN 'COMPLETE' ELSE 'PARTIAL' END,
      'quality',CASE WHEN v_order_count<=250 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'warnings','[]'::jsonb
    )
  );


  IF v_can_finance THEN
    v_evidence:=v_evidence||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('id','E_INVOICES','source',pg_catalog.jsonb_build_object('kind','TABLE','name','customer_invoices','recordId',v_shift.id::text),'sourceTimestamp',v_as_of,'asOf',v_as_of,'period',v_period,'status',CASE WHEN v_invoice_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,'completeness',CASE WHEN v_invoice_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END,'quality',CASE WHEN v_invoice_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'warnings','[]'::jsonb),
      pg_catalog.jsonb_build_object('id','E_PAYMENTS','source',pg_catalog.jsonb_build_object('kind','TABLE','name','customer_payments+purchase_supplier_payments','recordId',v_shift.id::text),'sourceTimestamp',v_as_of,'asOf',v_as_of,'period',v_period,'status',CASE WHEN v_payment_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,'completeness',CASE WHEN v_payment_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END,'quality',CASE WHEN v_payment_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'warnings','[]'::jsonb)
    );
  END IF;
  IF v_can_purchase THEN
    v_evidence:=v_evidence||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('id','E_RECEIPTS','source',pg_catalog.jsonb_build_object('kind','TABLE','name','purchase_receipts','recordId',v_shift.id::text),'sourceTimestamp',v_as_of,'asOf',v_as_of,'period',v_period,'status',CASE WHEN v_receipt_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,'completeness',CASE WHEN v_receipt_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END,'quality',CASE WHEN v_receipt_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'warnings','[]'::jsonb)
    );
  END IF;
  IF v_can_staff THEN
    v_evidence:=v_evidence||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object('id','E_INVENTORY','source',pg_catalog.jsonb_build_object('kind','TABLE','name','inventory_balances+stock_count_lines','recordId',v_shift.id::text),'sourceTimestamp',v_as_of,'asOf',v_as_of,'period',v_period,'status',CASE WHEN v_inventory_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,'completeness',CASE WHEN v_inventory_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END,'quality',CASE WHEN v_inventory_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'warnings','[]'::jsonb),
      pg_catalog.jsonb_build_object('id','E_REMINDERS','source',pg_catalog.jsonb_build_object('kind','TABLE','name','ai_alerts','recordId',v_shift.id::text),'sourceTimestamp',v_as_of,'asOf',v_as_of,'period',v_period,'status',CASE WHEN v_alert_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,'completeness',CASE WHEN v_alert_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END,'quality',CASE WHEN v_alert_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'warnings','[]'::jsonb)
    );
  END IF;

  v_coverage:=pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object('key','CONNECTIVITY','status','UNAVAILABLE','completeness','UNKNOWN','quality','UNKNOWN','asOf',NULL,'period',NULL,'freshnessLimitMinutes',15,'expectedCount',NULL,'returnedCount',NULL,'completePopulation',false,'notApplicable',false,'closeCritical',false,'evidenceIds','[]'::jsonb,'message','مصدر فحص الاتصال والمزامنة غير مربوط بعد.'),
    pg_catalog.jsonb_build_object('key','TASKS','status',CASE WHEN v_task_count<=250 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,'completeness',CASE WHEN v_task_count<=250 THEN 'COMPLETE' ELSE 'PARTIAL' END,'quality',CASE WHEN v_task_count<=250 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'asOf',v_as_of,'period',v_period,'freshnessLimitMinutes',30,'expectedCount',v_task_count,'returnedCount',pg_catalog.jsonb_array_length(v_task_items),'completePopulation',v_task_count<=250,'notApplicable',false,'closeCritical',false,'evidenceIds',pg_catalog.jsonb_build_array('E_TASKS'),'message','سجلات صندوق المهام الفعلية ضمن نطاق الدور المصرح للمستخدم.'),
    pg_catalog.jsonb_build_object('key','ORDERS','status',CASE WHEN v_order_count<=250 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,'completeness',CASE WHEN v_order_count<=250 THEN 'COMPLETE' ELSE 'PARTIAL' END,'quality',CASE WHEN v_order_count<=250 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,'asOf',v_as_of,'period',v_period,'freshnessLimitMinutes',60,'expectedCount',v_order_count,'returnedCount',pg_catalog.jsonb_array_length(v_order_items),'completePopulation',v_order_count<=250,'notApplicable',false,'closeCritical',true,'evidenceIds',pg_catalog.jsonb_build_array('E_ORDERS'),'message','الطلبات المفتوحة المنشأة في تاريخ العمل وفق المنطقة الزمنية المسجلة للوردية.'),
    pg_catalog.jsonb_build_object('key','INVOICES','status',CASE WHEN v_can_finance THEN CASE WHEN v_invoice_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END ELSE 'UNAVAILABLE' END,'completeness',CASE WHEN v_can_finance THEN CASE WHEN v_invoice_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END ELSE 'UNKNOWN' END,'quality',CASE WHEN v_can_finance THEN CASE WHEN v_invoice_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END ELSE 'UNKNOWN' END,'asOf',CASE WHEN v_can_finance THEN v_as_of ELSE NULL END,'period',CASE WHEN v_can_finance THEN v_period ELSE NULL END,'freshnessLimitMinutes',60,'expectedCount',CASE WHEN v_can_finance THEN v_invoice_count ELSE NULL END,'returnedCount',CASE WHEN v_can_finance THEN pg_catalog.jsonb_array_length(v_invoice_items) ELSE NULL END,'completePopulation',v_can_finance AND v_invoice_count<=60,'notApplicable',false,'closeCritical',true,'evidenceIds',CASE WHEN v_can_finance THEN pg_catalog.jsonb_build_array('E_INVOICES') ELSE '[]'::jsonb END,'message',CASE WHEN v_can_finance THEN 'الفواتير الصادرة وغير المسددة من السجل المالي الفعلي.' ELSE 'مصدر الفواتير غير متاح لهذا الدور.' END),
    pg_catalog.jsonb_build_object('key','RECEIPTS','status',CASE WHEN v_can_purchase THEN CASE WHEN v_receipt_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END ELSE 'UNAVAILABLE' END,'completeness',CASE WHEN v_can_purchase THEN CASE WHEN v_receipt_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END ELSE 'UNKNOWN' END,'quality',CASE WHEN v_can_purchase THEN CASE WHEN v_receipt_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END ELSE 'UNKNOWN' END,'asOf',CASE WHEN v_can_purchase THEN v_as_of ELSE NULL END,'period',CASE WHEN v_can_purchase THEN v_period ELSE NULL END,'freshnessLimitMinutes',60,'expectedCount',CASE WHEN v_can_purchase THEN v_receipt_count ELSE NULL END,'returnedCount',CASE WHEN v_can_purchase THEN pg_catalog.jsonb_array_length(v_receipt_items) ELSE NULL END,'completePopulation',v_can_purchase AND v_receipt_count<=60,'notApplicable',false,'closeCritical',true,'evidenceIds',CASE WHEN v_can_purchase THEN pg_catalog.jsonb_build_array('E_RECEIPTS') ELSE '[]'::jsonb END,'message',CASE WHEN v_can_purchase THEN 'الاستلامات الفعلية المسجلة في يوم العمل.' ELSE 'مصدر الاستلامات غير متاح لهذا الدور.' END),
    pg_catalog.jsonb_build_object('key','PAYMENTS','status',CASE WHEN v_can_finance THEN CASE WHEN v_payment_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END ELSE 'UNAVAILABLE' END,'completeness',CASE WHEN v_can_finance THEN CASE WHEN v_payment_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END ELSE 'UNKNOWN' END,'quality',CASE WHEN v_can_finance THEN CASE WHEN v_payment_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END ELSE 'UNKNOWN' END,'asOf',CASE WHEN v_can_finance THEN v_as_of ELSE NULL END,'period',CASE WHEN v_can_finance THEN v_period ELSE NULL END,'freshnessLimitMinutes',15,'expectedCount',CASE WHEN v_can_finance THEN v_payment_count ELSE NULL END,'returnedCount',CASE WHEN v_can_finance THEN pg_catalog.jsonb_array_length(v_payment_items) ELSE NULL END,'completePopulation',v_can_finance AND v_payment_count<=60,'notApplicable',false,'closeCritical',true,'evidenceIds',CASE WHEN v_can_finance THEN pg_catalog.jsonb_build_array('E_PAYMENTS') ELSE '[]'::jsonb END,'message',CASE WHEN v_can_finance THEN 'حركات قبض العملاء ودفعات الموردين المسجلة في يوم العمل.' ELSE 'مصدر المقبوضات والمدفوعات غير متاح لهذا الدور.' END),
    pg_catalog.jsonb_build_object('key','CASH','status',CASE WHEN v_can_finance THEN 'VERIFIED' ELSE 'UNAVAILABLE' END,'completeness',CASE WHEN v_can_finance THEN 'COMPLETE' ELSE 'UNKNOWN' END,'quality',CASE WHEN v_can_finance THEN 'ACCEPTABLE' ELSE 'UNKNOWN' END,'asOf',CASE WHEN v_can_finance THEN v_as_of ELSE NULL END,'period',CASE WHEN v_can_finance THEN v_period ELSE NULL END,'freshnessLimitMinutes',60,'expectedCount',CASE WHEN v_can_finance THEN v_currency_count ELSE NULL END,'returnedCount',CASE WHEN v_can_finance THEN v_currency_count ELSE NULL END,'completePopulation',v_can_finance,'notApplicable',false,'closeCritical',true,'evidenceIds',CASE WHEN v_can_finance THEN pg_catalog.jsonb_build_array('E_CASH') ELSE '[]'::jsonb END,'message',CASE WHEN v_can_finance THEN 'مصدر العد النقدي يعرض القيود المسجلة فقط؛ لا يستنتج الرصيد المتوقع.' ELSE 'قراءة عهدة الصندوق تتطلب صلاحية مالية.' END),
    pg_catalog.jsonb_build_object('key','MOVEMENTS','status','UNAVAILABLE','completeness','UNKNOWN','quality','UNKNOWN','asOf',NULL,'period',NULL,'freshnessLimitMinutes',15,'expectedCount',NULL,'returnedCount',NULL,'completePopulation',false,'notApplicable',false,'closeCritical',true,'evidenceIds','[]'::jsonb,'message','حالة إرسال حركات المخزون إلى الأنظمة الأخرى غير مثبتة.'),
    pg_catalog.jsonb_build_object('key','DELIVERIES','status','UNAVAILABLE','completeness','UNKNOWN','quality','UNKNOWN','asOf',NULL,'period',NULL,'freshnessLimitMinutes',30,'expectedCount',NULL,'returnedCount',NULL,'completePopulation',false,'notApplicable',false,'closeCritical',true,'evidenceIds','[]'::jsonb,'message','مصدر تجهيزات التوصيل غير مربوط بعد.'),
    pg_catalog.jsonb_build_object('key','INVENTORY','status',CASE WHEN v_can_staff THEN CASE WHEN v_inventory_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END ELSE 'UNAVAILABLE' END,'completeness',CASE WHEN v_can_staff THEN CASE WHEN v_inventory_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END ELSE 'UNKNOWN' END,'quality',CASE WHEN v_can_staff THEN CASE WHEN v_inventory_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END ELSE 'UNKNOWN' END,'asOf',CASE WHEN v_can_staff THEN v_as_of ELSE NULL END,'period',CASE WHEN v_can_staff THEN v_period ELSE NULL END,'freshnessLimitMinutes',30,'expectedCount',CASE WHEN v_can_staff THEN v_inventory_count ELSE NULL END,'returnedCount',CASE WHEN v_can_staff THEN pg_catalog.jsonb_array_length(v_inventory_items) ELSE NULL END,'completePopulation',v_can_staff AND v_inventory_count<=60,'notApplicable',false,'closeCritical',true,'evidenceIds',CASE WHEN v_can_staff THEN pg_catalog.jsonb_build_array('E_INVENTORY') ELSE '[]'::jsonb END,'message',CASE WHEN v_can_staff THEN 'أرصدة إعادة الطلب وفروق الجرد المسجلة من السجلات الفعلية.' ELSE 'مصدر المخزون غير متاح لهذا الدور.' END),
    pg_catalog.jsonb_build_object('key','REMINDERS','status',CASE WHEN v_can_staff THEN CASE WHEN v_alert_count<=60 THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END ELSE 'UNAVAILABLE' END,'completeness',CASE WHEN v_can_staff THEN CASE WHEN v_alert_count<=60 THEN 'COMPLETE' ELSE 'PARTIAL' END ELSE 'UNKNOWN' END,'quality',CASE WHEN v_can_staff THEN CASE WHEN v_alert_count<=60 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END ELSE 'UNKNOWN' END,'asOf',CASE WHEN v_can_staff THEN v_as_of ELSE NULL END,'period',CASE WHEN v_can_staff THEN v_period ELSE NULL END,'freshnessLimitMinutes',30,'expectedCount',CASE WHEN v_can_staff THEN v_alert_count ELSE NULL END,'returnedCount',CASE WHEN v_can_staff THEN pg_catalog.jsonb_array_length(v_alert_items) ELSE NULL END,'completePopulation',v_can_staff AND v_alert_count<=60,'notApplicable',false,'closeCritical',false,'evidenceIds',CASE WHEN v_can_staff THEN pg_catalog.jsonb_build_array('E_REMINDERS') ELSE '[]'::jsonb END,'message',CASE WHEN v_can_staff THEN 'التنبيهات التشغيلية غير المحلولة من سجل التنبيهات.' ELSE 'مصدر التنبيهات غير متاح لهذا الدور.' END),
    pg_catalog.jsonb_build_object('key','HANDOVER','status',CASE WHEN v_shift.previous_shift_id IS NULL THEN 'VERIFIED' ELSE 'VERIFIED' END,'completeness','COMPLETE','quality','ACCEPTABLE','asOf',v_as_of,'period',v_period,'freshnessLimitMinutes',60,'expectedCount',CASE WHEN v_shift.previous_shift_id IS NULL THEN NULL ELSE 1 END,'returnedCount',CASE WHEN v_shift.previous_shift_id IS NULL THEN NULL WHEN v_handover_record.id IS NULL THEN 0 ELSE 1 END,'completePopulation',true,'notApplicable',v_shift.previous_shift_id IS NULL,'closeCritical',true,'evidenceIds',CASE WHEN v_shift.previous_shift_id IS NULL THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('E_HANDOVER') END,'message',CASE WHEN v_shift.previous_shift_id IS NULL THEN 'لا توجد وردية سابقة تتطلب التسليم.' ELSE 'حالة سجل تسليم الوردية السابقة.' END)
  );

  IF v_can_finance THEN
  WITH latest_counts AS (
    SELECT DISTINCT ON (c.currency,c.phase) c.*
      FROM public.operational_shift_cash_counts c
      WHERE c.organization_id=v_org AND c.shift_id=v_shift.id
      ORDER BY c.currency,c.phase,c.version DESC,c.created_at DESC
  ),
  cash_rows AS (
    SELECT currency,
      pg_catalog.max(created_at) AS source_as_of,
      pg_catalog.max(id::text) FILTER (WHERE phase='OPENING') AS opening_id,
      pg_catalog.max(counted_amount) FILTER (WHERE phase='OPENING') AS opening_amount,
      pg_catalog.max(id::text) FILTER (WHERE phase='CLOSING') AS closing_id,
      pg_catalog.max(counted_amount) FILTER (WHERE phase='CLOSING') AS closing_amount
    FROM latest_counts GROUP BY currency
  )
  SELECT count(*)::integer,
         coalesce(pg_catalog.jsonb_agg(
           pg_catalog.jsonb_build_object(
             'currency',currency,'sourceAsOf',source_as_of,
             'opening',pg_catalog.jsonb_build_object(
               'expected',NULL,'counted',opening_amount,'expectedEvidenceIds','[]'::jsonb,
               'countEvidenceIds',CASE WHEN opening_id IS NULL THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('E_CASH:'||opening_id) END,
               'notApplicable',false
             ),
             'closing',pg_catalog.jsonb_build_object(
               'expected',NULL,'counted',closing_amount,'expectedEvidenceIds','[]'::jsonb,
               'countEvidenceIds',CASE WHEN closing_id IS NULL THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('E_CASH:'||closing_id) END,
               'notApplicable',false
             )
           ) ORDER BY currency
         ),'[]'::jsonb)
    INTO v_currency_count,v_cash_controls
    FROM cash_rows;

  SELECT coalesce(v_evidence||pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id','E_CASH:'||c.id::text,
      'source',pg_catalog.jsonb_build_object('kind','TABLE','name','operational_shift_cash_counts','recordId',c.id::text),
      'sourceTimestamp',c.created_at,'asOf',v_as_of,'period',v_period,
      'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
    )
  ),v_evidence)
  INTO v_evidence
  FROM (
    SELECT DISTINCT ON (currency,phase) id,created_at,currency,phase,version
    FROM public.operational_shift_cash_counts
    WHERE organization_id=v_org AND shift_id=v_shift.id
    ORDER BY currency,phase,version DESC,created_at DESC
  ) c;
  END IF;


  IF v_shift.previous_shift_id IS NULL THEN
    v_handover:=pg_catalog.jsonb_build_object(
      'required',false,'previousShiftId',NULL,'currentShiftId',v_shift.id,
      'outgoingOwnerProfileId',NULL,'incomingOwnerProfileId',NULL,
      'recordedAt',NULL,'acceptedAt',NULL,'reason',NULL,'note',NULL,
      'openItemRefs','[]'::jsonb,'evidenceIds','[]'::jsonb
    );
  ELSE
    v_evidence:=v_evidence||pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'id','E_HANDOVER','source',pg_catalog.jsonb_build_object('kind','TABLE','name','operational_shift_handover_events','recordId',v_shift.id::text),
        'sourceTimestamp',coalesce(v_handover_record.created_at,v_as_of),'asOf',v_as_of,'period',v_period,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      )
    );
    v_handover:=pg_catalog.jsonb_build_object(
      'required',true,'previousShiftId',v_shift.previous_shift_id,'currentShiftId',v_shift.id,
      'outgoingOwnerProfileId',v_previous.owner_profile_id,
      'incomingOwnerProfileId',v_shift.owner_profile_id,
      'recordedAt',v_handover_record.created_at,'acceptedAt',v_accepted_at,
      'reason',v_handover_record.reason,'note',v_handover_record.note,
      'openItemRefs',coalesce(v_handover_record.open_item_refs,'[]'::jsonb),
      'evidenceIds',pg_catalog.jsonb_build_array('E_HANDOVER')
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id',v_shift.id,'shiftId',v_shift.id,'previousShiftId',v_shift.previous_shift_id,
    'shiftLabel',v_shift.shift_label,'businessDate',v_shift.business_date,
    'organizationTimeZone',v_shift.organization_time_zone,
    'asOf',v_as_of,'generatedAt',pg_catalog.now(),
    'currentOwnerProfileId',v_shift.owner_profile_id,
    'sourceCoverage',v_coverage,'items',v_items,
    'cashControls',v_cash_controls,'handover',v_handover,
    'evidenceRecords',v_evidence
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.capture_operational_shift_snapshot(
  p_shift_id uuid,
  p_snapshot_kind text,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_shift public.operational_shifts%ROWTYPE;
  v_kind text:=pg_catalog.upper(pg_catalog.btrim(coalesce(p_snapshot_kind,'')));
  v_payload jsonb;
  v_fingerprint text;
  v_existing public.operational_shift_workspace_snapshots%ROWTYPE;
  v_version integer;
  v_saved public.operational_shift_workspace_snapshots%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT (public.is_staff() OR public.can_manage_finance()) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff or finance permission required to save a shift snapshot';
  END IF;
  IF p_shift_id IS NULL OR p_idempotency_key IS NULL OR v_kind NOT IN ('OPENING','CLOSEOUT') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='shift, snapshot kind and idempotency key are required';
  END IF;
  SELECT s.* INTO v_shift FROM public.operational_shifts s
    WHERE s.id=p_shift_id AND s.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='shift is unavailable in this organization';
  END IF;
  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'shift_id',p_shift_id,'snapshot_kind',v_kind
  )::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':shift-snapshot-key:'||p_idempotency_key::text,0)
  );
  SELECT s.* INTO v_existing FROM public.operational_shift_workspace_snapshots s
    WHERE s.organization_id=v_org AND s.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='shift snapshot idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'snapshot_id',v_existing.id,'snapshot_kind',v_existing.snapshot_kind,
      'version',v_existing.version,'captured_at',v_existing.captured_at,'idempotent_replay',true
    );
  END IF;
  v_payload:=public.fetch_operational_shift_workspace(v_shift.business_date,v_shift.id);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':shift-snapshot-version:'||p_shift_id::text||':'||v_kind,0)
  );
  SELECT coalesce(max(s.version),0)+1 INTO v_version
    FROM public.operational_shift_workspace_snapshots s
    WHERE s.organization_id=v_org AND s.shift_id=p_shift_id AND s.snapshot_kind=v_kind;
  INSERT INTO public.operational_shift_workspace_snapshots(
    organization_id,shift_id,snapshot_kind,version,payload,source_fingerprint,
    captured_by_profile_id,idempotency_key,payload_fingerprint
  ) VALUES(
    v_org,p_shift_id,v_kind,v_version,v_payload,pg_catalog.md5(v_payload::text),
    v_actor,p_idempotency_key,v_fingerprint
  ) RETURNING * INTO v_saved;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'operational_shift.snapshot_captured','operational_shift_snapshot',v_saved.id,
    pg_catalog.jsonb_build_object('shift_id',p_shift_id,'snapshot_kind',v_kind,'version',v_version,'source_fingerprint',v_saved.source_fingerprint));
  RETURN pg_catalog.jsonb_build_object(
    'snapshot_id',v_saved.id,'snapshot_kind',v_saved.snapshot_kind,
    'version',v_saved.version,'captured_at',v_saved.captured_at,'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_operational_shift_snapshot(p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_org uuid:=public.current_organization_id();
  v_snapshot public.operational_shift_workspace_snapshots%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL
     OR NOT (public.is_staff() OR public.can_manage_finance()) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff or finance permission required to read a saved shift snapshot';
  END IF;
  SELECT s.* INTO v_snapshot FROM public.operational_shift_workspace_snapshots s
    WHERE s.id=p_snapshot_id AND s.organization_id=v_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='saved shift snapshot not found in this organization';
  END IF;
  IF EXISTS (
    SELECT 1
      FROM pg_catalog.jsonb_array_elements(coalesce(v_snapshot.payload->'sourceCoverage','[]'::jsonb)) AS coverage(value)
     WHERE coverage.value->>'key' IN ('CASH','INVOICES','PAYMENTS')
       AND coverage.value->>'status' IN ('VERIFIED','NEEDS_REVIEW','UNVERIFIED')
  ) AND NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read financial content in this shift snapshot';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'snapshot_id',v_snapshot.id,'snapshot_kind',v_snapshot.snapshot_kind,
    'version',v_snapshot.version,'captured_at',v_snapshot.captured_at,
    'source_fingerprint',v_snapshot.source_fingerprint,'payload',v_snapshot.payload
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.start_operational_shift(date,text,text,uuid,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.record_operational_shift_cash_count(uuid,text,text,numeric,text,text,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.record_operational_shift_handover(uuid,jsonb,text,text,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.accept_operational_shift_handover(uuid,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_operational_shift_workspace(date,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.capture_operational_shift_snapshot(uuid,text,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_operational_shift_snapshot(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.start_operational_shift(date,text,text,uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_operational_shift_cash_count(uuid,text,text,numeric,text,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_operational_shift_handover(uuid,jsonb,text,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.accept_operational_shift_handover(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_operational_shift_workspace(date,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.capture_operational_shift_snapshot(uuid,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_operational_shift_snapshot(uuid) TO authenticated;
COMMENT ON TABLE public.operational_shifts IS
  'Tenant-scoped shift identity and owner references; opened only through start_operational_shift.';
COMMENT ON TABLE public.operational_shift_cash_counts IS
  'Append-only, currency-isolated physical cash counts. Expected balances and approvals are never inferred.';
COMMENT ON TABLE public.operational_shift_handover_events IS
  'Append-only, source-validated shift handover and incoming-owner acceptance events.';
COMMENT ON TABLE public.operational_shift_workspace_snapshots IS
  'Immutable, versioned opening and operational closeout evidence snapshots; never posts accounting or stock movements.';
COMMENT ON FUNCTION public.fetch_operational_shift_workspace(date,uuid) IS
  'Returns an authenticated shift evidence DTO; unavailable source integrations remain explicitly unavailable.';

-- SOURCE: 20261106020000_intelligence_process_bottlenecks.sql
CREATE INDEX IF NOT EXISTS process_bottleneck_order_history_idx
  ON public.order_status_history(order_id,created_at,id);
CREATE INDEX IF NOT EXISTS process_bottleneck_task_audit_idx
  ON public.audit_logs(organization_id,entity_type,action,created_at,entity_id)
  WHERE entity_type='ai_task' AND action='operational_task.status_changed';
CREATE OR REPLACE FUNCTION public.fetch_process_bottleneck_snapshot(
  p_from date,
  p_to date,
  p_baseline_from date DEFAULT NULL,
  p_baseline_to date DEFAULT NULL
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
  v_as_of timestamptz:=pg_catalog.now();
  v_can_staff boolean:=public.is_staff();
  v_can_finance boolean:=public.can_manage_finance();
  v_can_purchase boolean:=public.purchase_orders_can_manage();
  v_metrics jsonb:='[]'::jsonb;
  v_counts jsonb:='{}'::jsonb;
  v_queues jsonb:='[]'::jsonb;
  v_coverage jsonb:='[]'::jsonb;
  v_reopened integer:=0;
  v_baseline jsonb;
  v_task_access boolean:=false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT (v_can_staff OR v_can_finance) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active staff or finance permission required to read process bottlenecks';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from>p_to OR p_to-p_from>90 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='current period must be valid and no longer than 91 inclusive days';
  END IF;
  IF (p_baseline_from IS NULL)<>(p_baseline_to IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='both baseline dates must be supplied together';
  END IF;
  IF p_baseline_from IS NOT NULL AND (
       p_baseline_from>p_baseline_to
       OR p_baseline_to>=p_from
       OR p_baseline_to-p_baseline_from<>p_to-p_from
       OR p_baseline_to-p_baseline_from>90
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='baseline must be a prior non-overlapping period of equal length';
  END IF;
  v_task_access:=v_can_staff OR EXISTS(
    SELECT 1 FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.id=v_actor AND p.organization_id=v_org AND p.is_active
      AND r.role='accountant'
  );

  WITH windows AS (
    SELECT 'CURRENT'::text AS window_key,
      (p_from::timestamp AT TIME ZONE 'UTC') AS range_start,
      ((p_to+1)::timestamp AT TIME ZONE 'UTC') AS range_end
    UNION ALL
    SELECT 'BASELINE'::text,
      (p_baseline_from::timestamp AT TIME ZONE 'UTC'),
      ((p_baseline_to+1)::timestamp AT TIME ZONE 'UTC')
    WHERE p_baseline_from IS NOT NULL
  ),
  order_history AS (
    SELECT o.id AS order_id,o.created_at,
      h.from_status,h.to_status,h.created_at AS ended_at,
      coalesce(
        lag(h.created_at) OVER (PARTITION BY h.order_id ORDER BY h.created_at,h.id),
        o.created_at
      ) AS started_at
    FROM public.orders o
    JOIN public.order_status_history h ON h.order_id=o.id
    WHERE v_can_staff AND o.organization_id=v_org
  ),
  payment_rollup AS (
    SELECT i.id AS invoice_id,i.organization_id,i.total_amount,
      sum(cp.amount) AS paid_amount,max(cp.paid_at) AS settled_at
    FROM public.customer_invoices i
    JOIN public.customer_payments cp
      ON cp.invoice_id=i.id AND cp.organization_id=i.organization_id
    WHERE v_can_finance AND i.organization_id=v_org
    GROUP BY i.id,i.organization_id,i.total_amount
  ),
  task_completion AS (
    SELECT t.id AS task_id,t.organization_id,t.created_at,
      coalesce(
        min(a.created_at) FILTER (WHERE a.new_value->>'status'='completed'),
        t.completed_at
      ) AS completed_at
    FROM public.ai_tasks t
    LEFT JOIN public.audit_logs a
      ON a.organization_id=t.organization_id
     AND a.entity_type='ai_task' AND a.entity_id=t.id
     AND a.action='operational_task.status_changed'
    WHERE v_task_access AND t.organization_id=v_org
      AND public.can_view_operational_task_role(t.task_role)
    GROUP BY t.id,t.organization_id,t.created_at,t.completed_at
  ),
  purchase_receipt AS (
    SELECT r.organization_id,r.purchase_order_id,min(r.received_at) AS first_received_at
    FROM public.purchase_receipts r
    WHERE v_can_purchase AND r.organization_id=v_org
    GROUP BY r.organization_id,r.purchase_order_id
  ),
  intervals AS (
    SELECT w.window_key,'ORDERS'::text AS process_key,
      coalesce(nullif(h.from_status,''),'CREATED')||' → '||h.to_status AS stage_key,
      'MIXED_OR_UNATTRIBUTED'::text AS wait_class,
      extract(epoch FROM (h.ended_at-h.started_at))::numeric AS duration_seconds,
      h.started_at,h.ended_at
    FROM order_history h
    JOIN windows w ON h.ended_at>=w.range_start AND h.ended_at<w.range_end
    WHERE v_can_staff AND h.started_at IS NOT NULL AND h.ended_at>=h.started_at

    UNION ALL
    SELECT w.window_key,'QUOTES','QUOTE_PREPARATION','INTERNAL_RESPONSE',
      extract(epoch FROM (q.quoted_at-q.created_at))::numeric,q.created_at,q.quoted_at
    FROM public.sales_quotes q
    JOIN windows w ON q.quoted_at>=w.range_start AND q.quoted_at<w.range_end
    WHERE v_can_staff AND q.organization_id=v_org AND q.quoted_at IS NOT NULL
      AND q.quoted_at>=q.created_at AND q.status IN ('quoted','accepted','rejected','expired')

    UNION ALL
    SELECT w.window_key,'PURCHASE','DRAFT_TO_SUBMISSION','INTERNAL_DRAFT_REVIEW',
      extract(epoch FROM (po.submitted_at-po.created_at))::numeric,po.created_at,po.submitted_at
    FROM public.purchase_orders po
    JOIN windows w ON po.submitted_at>=w.range_start AND po.submitted_at<w.range_end
    WHERE v_can_purchase AND po.organization_id=v_org AND po.submitted_at IS NOT NULL
      AND po.submitted_at>=po.created_at

    UNION ALL
    SELECT w.window_key,'PURCHASE','SUBMISSION_TO_FIRST_RECEIPT','MIXED_SUPPLIER_RECEIVING',
      extract(epoch FROM (pr.first_received_at-po.submitted_at))::numeric,po.submitted_at,pr.first_received_at
    FROM public.purchase_orders po
    JOIN purchase_receipt pr
      ON pr.organization_id=po.organization_id AND pr.purchase_order_id=po.id
    JOIN windows w ON pr.first_received_at>=w.range_start AND pr.first_received_at<w.range_end
    WHERE v_can_purchase AND po.organization_id=v_org AND po.submitted_at IS NOT NULL
      AND pr.first_received_at>=po.submitted_at

    UNION ALL
    SELECT w.window_key,'INVOICES','ISSUED_TO_FULL_SETTLEMENT','EXTERNAL_CUSTOMER_SETTLEMENT',
      extract(epoch FROM (pr.settled_at-i.issued_at))::numeric,i.issued_at,pr.settled_at
    FROM public.customer_invoices i
    JOIN payment_rollup pr
      ON pr.organization_id=i.organization_id AND pr.invoice_id=i.id
    JOIN windows w ON pr.settled_at>=w.range_start AND pr.settled_at<w.range_end
    WHERE v_can_finance AND i.organization_id=v_org AND i.status='paid'
      AND pr.paid_amount>=i.total_amount AND pr.settled_at>=i.issued_at

    UNION ALL
    SELECT w.window_key,'TASKS','CREATED_TO_FIRST_COMPLETION','INTERNAL_QUEUE_AND_WORK',
      extract(epoch FROM (tc.completed_at-tc.created_at))::numeric,tc.created_at,tc.completed_at
    FROM task_completion tc
    JOIN windows w ON tc.completed_at>=w.range_start AND tc.completed_at<w.range_end
    WHERE v_task_access AND tc.completed_at IS NOT NULL AND tc.completed_at>=tc.created_at
  ),
  stage_aggregate AS (
    SELECT i.window_key,i.process_key,i.stage_key,i.wait_class,count(*)::integer AS sample_count,
      round(avg(i.duration_seconds)::numeric/60,2) AS average_minutes,
      round((percentile_cont(0.5) WITHIN GROUP (ORDER BY i.duration_seconds))::numeric/60,2) AS median_minutes,
      round((percentile_cont(0.9) WITHIN GROUP (ORDER BY i.duration_seconds))::numeric/60,2) AS p90_minutes,
      min(i.ended_at) AS first_completed_at,max(i.ended_at) AS last_completed_at
    FROM intervals i
    WHERE i.duration_seconds>=0
    GROUP BY i.window_key,i.process_key,i.stage_key,i.wait_class
  ),
  source_aggregate AS (
    SELECT process_key,
      count(*) FILTER (WHERE window_key='CURRENT')::integer AS current_count
    FROM intervals
    GROUP BY process_key
  )
  SELECT
    coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'window',a.window_key,'processKey',a.process_key,'stageKey',a.stage_key,
        'waitClass',a.wait_class,'sampleCount',a.sample_count,
        'averageMinutes',a.average_minutes,'medianMinutes',a.median_minutes,'p90Minutes',a.p90_minutes,
        'firstCompletedAt',a.first_completed_at,'lastCompletedAt',a.last_completed_at
      ) ORDER BY a.window_key,a.median_minutes DESC,a.process_key,a.stage_key)
      FROM stage_aggregate a
    ),'[]'::jsonb),
    coalesce((
      SELECT jsonb_object_agg(s.process_key,s.current_count)
      FROM source_aggregate s
    ),'{}'::jsonb)
  INTO v_metrics,v_counts;

  WITH queue_rows AS (
    SELECT 'ORDERS'::text AS process_key,count(*)::integer AS open_count,min(o.created_at) AS oldest_at
    FROM public.orders o
    WHERE v_can_staff AND o.organization_id=v_org
      AND o.status IN ('draft','pending','confirmed','processing','shipped')
    UNION ALL
    SELECT 'QUOTES',count(*)::integer,min(q.created_at)
    FROM public.sales_quotes q
    WHERE v_can_staff AND q.organization_id=v_org AND q.status='requested'
    UNION ALL
    SELECT 'PURCHASE',count(*)::integer,min(po.created_at)
    FROM public.purchase_orders po
    WHERE v_can_purchase AND po.organization_id=v_org
      AND po.status IN ('draft','submitted','partially_received')
    UNION ALL
    SELECT 'INVOICES',count(*)::integer,min(i.issued_at)
    FROM public.customer_invoices i
    WHERE v_can_finance AND i.organization_id=v_org
      AND i.status IN ('issued','partially_paid')
    UNION ALL
    SELECT 'TASKS',count(*)::integer,min(t.created_at)
    FROM public.ai_tasks t
    WHERE v_task_access AND t.organization_id=v_org
      AND t.status IN ('pending','in_progress')
      AND public.can_view_operational_task_role(t.task_role)
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'processKey',q.process_key,'openCount',q.open_count,
    'oldestOpenedAt',q.oldest_at,
    'oldestAgeMinutes',CASE WHEN q.oldest_at IS NULL THEN NULL
      ELSE round(greatest(extract(epoch FROM (v_as_of-q.oldest_at)),0)::numeric/60,2) END,
    'asOf',v_as_of
  ) ORDER BY q.process_key),'[]'::jsonb)
  INTO v_queues
  FROM queue_rows q
  WHERE (q.process_key IN ('ORDERS','QUOTES') AND v_can_staff)
     OR (q.process_key='PURCHASE' AND v_can_purchase)
     OR (q.process_key='INVOICES' AND v_can_finance)
     OR (q.process_key='TASKS' AND v_task_access);

  IF v_task_access THEN
    SELECT count(*)::integer INTO v_reopened
    FROM public.audit_logs a
    WHERE a.organization_id=v_org AND a.entity_type='ai_task'
      AND a.action='operational_task.status_changed'
      AND a.old_value->>'status'='completed'
      AND a.new_value->>'status' IN ('pending','in_progress')
      AND a.created_at >= (p_from::timestamp AT TIME ZONE 'UTC')
      AND a.created_at < ((p_to+1)::timestamp AT TIME ZONE 'UTC')
      AND EXISTS (
        SELECT 1 FROM public.ai_tasks t
        WHERE t.id=a.entity_id AND t.organization_id=v_org
          AND public.can_view_operational_task_role(t.task_role)
      );
  ELSE
    v_reopened:=NULL;
  END IF;

  v_coverage:=jsonb_build_array(
    jsonb_build_object(
      'key','ORDERS','status',CASE WHEN v_can_staff THEN 'VERIFIED' ELSE 'UNAVAILABLE' END,
      'source','orders + order_status_history','asOf',CASE WHEN v_can_staff THEN v_as_of ELSE NULL END,
      'period',CASE WHEN v_can_staff THEN jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC') ELSE NULL END,
      'sampleCount',CASE WHEN v_can_staff THEN coalesce((v_counts->>'ORDERS')::integer,0) ELSE NULL END,
      'completePopulation',v_can_staff,
      'message',CASE WHEN v_can_staff THEN 'انتقالات حالة الطلبات المسجلة في سجل الحالات.' ELSE 'مصدر الطلبات غير متاح لهذا الدور.' END
    ),
    jsonb_build_object(
      'key','QUOTES','status',CASE WHEN v_can_staff THEN 'VERIFIED' ELSE 'UNAVAILABLE' END,
      'source','sales_quotes','asOf',CASE WHEN v_can_staff THEN v_as_of ELSE NULL END,
      'period',CASE WHEN v_can_staff THEN jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC') ELSE NULL END,
      'sampleCount',CASE WHEN v_can_staff THEN coalesce((v_counts->>'QUOTES')::integer,0) ELSE NULL END,
      'completePopulation',v_can_staff,
      'message',CASE WHEN v_can_staff THEN 'زمن استجابة عروض الأسعار المسجل.' ELSE 'مصدر عروض الأسعار غير متاح لهذا الدور.' END
    ),
    jsonb_build_object(
      'key','PURCHASE','status',CASE WHEN v_can_purchase THEN 'VERIFIED' ELSE 'UNAVAILABLE' END,
      'source','purchase_orders + purchase_receipts','asOf',CASE WHEN v_can_purchase THEN v_as_of ELSE NULL END,
      'period',CASE WHEN v_can_purchase THEN jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC') ELSE NULL END,
      'sampleCount',CASE WHEN v_can_purchase THEN coalesce((v_counts->>'PURCHASE')::integer,0) ELSE NULL END,
      'completePopulation',v_can_purchase,
      'message',CASE WHEN v_can_purchase THEN 'زمن مراجعة مسودة أمر الشراء وزمن الاستلام المختلط.' ELSE 'مصدر المشتريات يتطلب صلاحية إدارة الشراء.' END
    ),
    jsonb_build_object(
      'key','INVOICES','status',CASE WHEN v_can_finance THEN 'VERIFIED' ELSE 'UNAVAILABLE' END,
      'source','customer_invoices + customer_payments','asOf',CASE WHEN v_can_finance THEN v_as_of ELSE NULL END,
      'period',CASE WHEN v_can_finance THEN jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC') ELSE NULL END,
      'sampleCount',CASE WHEN v_can_finance THEN coalesce((v_counts->>'INVOICES')::integer,0) ELSE NULL END,
      'completePopulation',v_can_finance,
      'message',CASE WHEN v_can_finance THEN 'الفواتير المسددة بالكامل؛ زمن التحصيل الخارجي حتى آخر دفعة مسجلة.' ELSE 'مصدر التحصيل يتطلب صلاحية مالية.' END
    ),
    jsonb_build_object(
      'key','TASKS','status',CASE WHEN v_task_access THEN 'VERIFIED' ELSE 'UNAVAILABLE' END,
      'source','ai_tasks + audit_logs','asOf',CASE WHEN v_task_access THEN v_as_of ELSE NULL END,
      'period',CASE WHEN v_task_access THEN jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC') ELSE NULL END,
      'sampleCount',CASE WHEN v_task_access THEN coalesce((v_counts->>'TASKS')::integer,0) ELSE NULL END,
      'completePopulation',v_task_access,
      'message',CASE WHEN v_task_access THEN 'زمن إنشاء المهمة إلى أول إكمال مسجل؛ إعادة الفتح مستقلة.' ELSE 'مصدر المهام غير متاح لهذا الدور.' END
    )
  );

  v_baseline:=CASE WHEN p_baseline_from IS NULL THEN NULL
    ELSE jsonb_build_object('from',p_baseline_from,'to',p_baseline_to,'timeZone','UTC') END;

  RETURN jsonb_build_object(
    'asOf',v_as_of,
    'period',jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC'),
    'baselinePeriod',v_baseline,
    'metrics',v_metrics,
    'queues',v_queues,
    'sourceCoverage',v_coverage,
    'reopenedTasks',v_reopened
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_process_bottleneck_snapshot(date,date,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_process_bottleneck_snapshot(date,date,date,date) TO authenticated;
COMMENT ON FUNCTION public.fetch_process_bottleneck_snapshot(date,date,date,date) IS
  'Tenant-scoped process cycle-time aggregates from authoritative status timestamps; reports mixed waits as unattributed and accepts only equal-length prior comparison windows.';

-- SOURCE: 20261106030000_intelligence_commerce_policy_governance.sql
CREATE TABLE public.commerce_policy_registry (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  policy_key text NOT NULL CHECK (policy_key IN (
    'PRICING_RULE','PROMOTION','CUSTOMER_CREDIT','PRODUCT_ORDER_QUANTITY','INVENTORY_REORDER_POINT'
  )),
  source_table text NOT NULL CHECK (source_table IN (
    'pricing_rules','promotions','customers','products','inventory_balances'
  )),
  source_id uuid NOT NULL,
  policy_version integer NOT NULL CHECK (policy_version>=1),
  owner_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  effective_from timestamptz NOT NULL,
  effective_until timestamptz,
  conflict_priority integer NOT NULL CHECK (conflict_priority BETWEEN 1 AND 10000),
  business_rule text NOT NULL CHECK (char_length(btrim(business_rule)) BETWEEN 5 AND 1000),
  rationale text NOT NULL CHECK (char_length(btrim(rationale)) BETWEEN 5 AND 2000),
  test_examples jsonb NOT NULL CHECK (jsonb_typeof(test_examples)='array'),
  source_fingerprint text NOT NULL CHECK (source_fingerprint ~ '^[0-9a-f]{32}$'),
  request_fingerprint text NOT NULL CHECK (request_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  idempotency_key uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,idempotency_key),
  UNIQUE (organization_id,source_table,source_id,policy_version),
  CHECK (effective_until IS NULL OR effective_until>effective_from)
);
GRANT ALL ON TABLE public."commerce_policy_registry" TO service_role;
CREATE INDEX commerce_policy_registry_source_idx
  ON public.commerce_policy_registry(organization_id,source_table,source_id,policy_version DESC);
CREATE INDEX commerce_policy_registry_effective_idx
  ON public.commerce_policy_registry(organization_id,effective_from,effective_until);
CREATE TABLE public.commerce_policy_simulation_runs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  simulation_type text NOT NULL CHECK (simulation_type IN (
    'PROMOTION_PREVIEW','CUSTOMER_CREDIT','PRODUCT_ORDER_QUANTITY',
    'INVENTORY_REORDER_POINT','TASK_DEDUPLICATION'
  )),
  source_refs jsonb NOT NULL CHECK (jsonb_typeof(source_refs)='array'),
  input_fingerprint text NOT NULL CHECK (input_fingerprint ~ '^[0-9a-f]{32}$'),
  source_fingerprint text NOT NULL CHECK (source_fingerprint ~ '^[0-9a-f]{32}$'),
  outcome jsonb NOT NULL CHECK (jsonb_typeof(outcome)='object'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id)
);
GRANT ALL ON TABLE public."commerce_policy_simulation_runs" TO service_role;
CREATE INDEX commerce_policy_simulation_history_idx
  ON public.commerce_policy_simulation_runs(organization_id,simulation_type,created_at DESC);
ALTER TABLE public.commerce_policy_registry ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.commerce_policy_simulation_runs ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.commerce_policy_registry,public.commerce_policy_simulation_runs
  FROM PUBLIC,anon,authenticated;
GRANT ALL ON public.commerce_policy_registry,public.commerce_policy_simulation_runs TO service_role;
CREATE OR REPLACE FUNCTION public.reject_commerce_policy_history_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='commerce policy history is append-only';
END;
$function$;
REVOKE ALL ON FUNCTION public.reject_commerce_policy_history_mutation() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER commerce_policy_registry_append_only
  BEFORE UPDATE OR DELETE ON public.commerce_policy_registry
  FOR EACH ROW EXECUTE FUNCTION public.reject_commerce_policy_history_mutation();
CREATE TRIGGER commerce_policy_simulation_runs_append_only
  BEFORE UPDATE OR DELETE ON public.commerce_policy_simulation_runs
  FOR EACH ROW EXECUTE FUNCTION public.reject_commerce_policy_history_mutation();
CREATE OR REPLACE FUNCTION public.commerce_policy_source_snapshot(
  p_source_table text,
  p_source_id uuid,
  p_organization_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_snapshot jsonb;
BEGIN
  CASE p_source_table
    WHEN 'pricing_rules' THEN
      SELECT pg_catalog.to_jsonb(r) INTO v_snapshot
      FROM public.pricing_rules r
      WHERE r.id=p_source_id AND r.organization_id=p_organization_id;
    WHEN 'promotions' THEN
      SELECT pg_catalog.to_jsonb(p) INTO v_snapshot
      FROM public.promotions p
      WHERE p.id=p_source_id AND p.organization_id=p_organization_id;
    WHEN 'customers' THEN
      SELECT pg_catalog.jsonb_build_object(
        'id',c.id,'status',c.status,'tier',c.tier,
        'credit_limit',c.credit_limit,'current_balance',c.current_balance,
        'updated_at',c.updated_at
      ) INTO v_snapshot
      FROM public.customers c
      WHERE c.id=p_source_id AND c.organization_id=p_organization_id;
    WHEN 'products' THEN
      SELECT pg_catalog.jsonb_build_object(
        'id',p.id,'status',p.status,'category_id',p.category_id,
        'base_price',p.base_price,'cost_price',p.cost_price,
        'min_order_quantity',p.min_order_quantity,
        'order_quantity_multiple',p.order_quantity_multiple,
        'updated_at',p.updated_at
      ) INTO v_snapshot
      FROM public.products p
      WHERE p.id=p_source_id AND p.organization_id=p_organization_id;
    WHEN 'inventory_balances' THEN
      SELECT pg_catalog.jsonb_build_object(
        'id',ib.id,'product_id',ib.product_id,'warehouse_id',ib.warehouse_id,
        'quantity_available',ib.quantity_available,'reorder_point',ib.reorder_point,
        'last_movement_at',ib.last_movement_at,'updated_at',ib.updated_at
      ) INTO v_snapshot
      FROM public.inventory_balances ib
      JOIN public.products p ON p.id=ib.product_id AND p.organization_id=p_organization_id
      JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=p_organization_id
      WHERE ib.id=p_source_id;
    ELSE
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported commerce policy source table';
  END CASE;
  RETURN v_snapshot;
END;
$function$;
REVOKE ALL ON FUNCTION public.commerce_policy_source_snapshot(text,uuid,uuid) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.register_commerce_policy_metadata(
  p_source_table text,
  p_source_id uuid,
  p_owner_profile_id uuid,
  p_effective_from timestamptz,
  p_effective_until timestamptz,
  p_conflict_priority integer,
  p_business_rule text,
  p_rationale text,
  p_test_examples jsonb,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_key text;
  v_source jsonb;
  v_request_fingerprint text;
  v_existing public.commerce_policy_registry%ROWTYPE;
  v_version integer;
  v_latest_effective_from timestamptz;
  v_record public.commerce_policy_registry%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_pricing() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager permission required to govern commerce policies';
  END IF;
  IF p_source_table IS NULL OR p_source_table NOT IN ('pricing_rules','promotions','customers','products','inventory_balances')
     OR p_source_id IS NULL OR p_owner_profile_id IS NULL
     OR p_effective_from IS NULL OR p_idempotency_key IS NULL
     OR (p_effective_until IS NOT NULL AND p_effective_until<=p_effective_from)
     OR p_conflict_priority NOT BETWEEN 1 AND 10000
     OR char_length(btrim(coalesce(p_business_rule,''))) NOT BETWEEN 5 AND 1000
     OR char_length(btrim(coalesce(p_rationale,''))) NOT BETWEEN 5 AND 2000
     OR p_test_examples IS NULL OR pg_catalog.jsonb_typeof(p_test_examples)<>'array'
     OR pg_catalog.jsonb_array_length(p_test_examples)<1
     OR pg_catalog.jsonb_array_length(p_test_examples)>20
     OR pg_catalog.pg_column_size(p_test_examples)>24576 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='policy metadata contains invalid fields or limits';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(p_test_examples) e(value)
    WHERE pg_catalog.jsonb_typeof(e.value)<>'object'
       OR pg_catalog.pg_column_size(e.value)>4096
       OR (SELECT count(*) FROM pg_catalog.jsonb_object_keys(e.value))>12
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='each policy test example must be a bounded JSON object; executable SQL is not accepted';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
    WHERE p.id=p_owner_profile_id AND p.organization_id=v_org
      AND p.is_active AND p.auth_user_id IS NOT NULL
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='policy owner must be an active authenticated profile in this organization';
  END IF;

  v_key:=CASE p_source_table
    WHEN 'pricing_rules' THEN 'PRICING_RULE'
    WHEN 'promotions' THEN 'PROMOTION'
    WHEN 'customers' THEN 'CUSTOMER_CREDIT'
    WHEN 'products' THEN 'PRODUCT_ORDER_QUANTITY'
    WHEN 'inventory_balances' THEN 'INVENTORY_REORDER_POINT'
  END;
  v_source:=public.commerce_policy_source_snapshot(p_source_table,p_source_id,v_org);
  IF v_source IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='policy source record is unavailable in this organization';
  END IF;

  v_request_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'source_table',p_source_table,'source_id',p_source_id,
    'owner_profile_id',p_owner_profile_id,'effective_from',p_effective_from,
    'effective_until',p_effective_until,'conflict_priority',p_conflict_priority,
    'business_rule',btrim(p_business_rule),'rationale',btrim(p_rationale),
    'test_examples',p_test_examples
  )::text);
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':policy-key:'||p_idempotency_key::text,0)
  );
  SELECT r.* INTO v_existing FROM public.commerce_policy_registry r
    WHERE r.organization_id=v_org AND r.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.request_fingerprint IS DISTINCT FROM v_request_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='policy registry idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'policy_id',v_existing.id,'policy_key',v_existing.policy_key,
      'version',v_existing.policy_version,'source_fingerprint',v_existing.source_fingerprint,
      'created_at',v_existing.created_at,'idempotent_replay',true
    );
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':policy-source:'||p_source_table||':'||p_source_id::text,0)
  );
  SELECT coalesce(max(r.policy_version),0),max(r.effective_from)
    INTO v_version,v_latest_effective_from
  FROM public.commerce_policy_registry r
  WHERE r.organization_id=v_org AND r.source_table=p_source_table AND r.source_id=p_source_id;
  IF v_latest_effective_from IS NOT NULL AND p_effective_from<v_latest_effective_from THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a policy metadata version cannot be backdated before the latest registered version';
  END IF;
  v_version:=v_version+1;

  INSERT INTO public.commerce_policy_registry(
    organization_id,policy_key,source_table,source_id,policy_version,
    owner_profile_id,effective_from,effective_until,conflict_priority,
    business_rule,rationale,test_examples,source_fingerprint,request_fingerprint,
    created_by_profile_id,idempotency_key
  ) VALUES (
    v_org,v_key,p_source_table,p_source_id,v_version,
    p_owner_profile_id,p_effective_from,p_effective_until,p_conflict_priority,
    btrim(p_business_rule),btrim(p_rationale),p_test_examples,
    pg_catalog.md5(v_source::text),v_request_fingerprint,v_actor,p_idempotency_key
  ) RETURNING * INTO v_record;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'commerce_policy.metadata_registered','commerce_policy',v_record.id,
    pg_catalog.jsonb_build_object(
      'policy_key',v_key,'source_table',p_source_table,'source_id',p_source_id,
      'version',v_version,'owner_profile_id',p_owner_profile_id,
      'effective_from',p_effective_from,'effective_until',p_effective_until,
      'conflict_priority',p_conflict_priority,'source_fingerprint',v_record.source_fingerprint
    ));
  RETURN pg_catalog.jsonb_build_object(
    'policy_id',v_record.id,'policy_key',v_key,'version',v_version,
    'source_fingerprint',v_record.source_fingerprint,'created_at',v_record.created_at,
    'idempotent_replay',false
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_commerce_policy_catalog()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_rows jsonb;
  v_total integer;
  v_finance boolean:=public.can_manage_finance();
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_pricing() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager permission required to read commerce policy governance';
  END IF;
  SELECT count(*)::integer INTO v_total
  FROM public.commerce_policy_registry r WHERE r.organization_id=v_org;

  SELECT coalesce(pg_catalog.jsonb_agg(row_value ORDER BY created_at DESC,policy_key,source_id),'[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT r.created_at,r.policy_key,r.source_id,
      pg_catalog.jsonb_build_object(
        'id',r.id,'policyKey',r.policy_key,'sourceTable',r.source_table,'sourceId',r.source_id,
        'version',r.policy_version,'ownerProfileId',r.owner_profile_id,
        'effectiveFrom',r.effective_from,'effectiveUntil',r.effective_until,
        'conflictPriority',r.conflict_priority,'businessRule',r.business_rule,
        'rationale',r.rationale,'testExamples',r.test_examples,
        'sourceFingerprint',r.source_fingerprint,
        'sourceChanged',CASE WHEN current_source.snapshot IS NULL THEN true
          ELSE pg_catalog.md5(current_source.snapshot::text)<>r.source_fingerprint END,
        'currentSource',CASE WHEN r.policy_key='CUSTOMER_CREDIT' AND NOT v_finance
          THEN pg_catalog.jsonb_build_object('restricted',true)
          ELSE coalesce(current_source.snapshot,'{}'::jsonb) END,
        'lifecycle',CASE
          WHEN r.effective_until IS NOT NULL AND r.effective_until<=pg_catalog.now() THEN 'EXPIRED'
          WHEN r.effective_from>pg_catalog.now() THEN 'SCHEDULED'
          WHEN EXISTS (
            SELECT 1 FROM public.commerce_policy_registry newer
            WHERE newer.organization_id=r.organization_id
              AND newer.source_table=r.source_table AND newer.source_id=r.source_id
              AND newer.policy_version>r.policy_version
              AND newer.effective_from<=pg_catalog.now()
          ) THEN 'SUPERSEDED'
          ELSE 'EFFECTIVE' END,
        'createdAt',r.created_at
      ) AS row_value
    FROM public.commerce_policy_registry r
    CROSS JOIN LATERAL (
      SELECT public.commerce_policy_source_snapshot(r.source_table,r.source_id,v_org) AS snapshot
    ) current_source
    WHERE r.organization_id=v_org
    ORDER BY r.created_at DESC,r.policy_key,r.source_id
    LIMIT 200
  ) entries;
  RETURN pg_catalog.jsonb_build_object(
    'asOf',pg_catalog.now(),'totalCount',v_total,
    'returnedCount',pg_catalog.jsonb_array_length(v_rows),
    'completePopulation',v_total<=200,'items',v_rows
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.simulate_commerce_policy(
  p_simulation_type text,
  p_input jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_kind text:=pg_catalog.upper(pg_catalog.btrim(coalesce(p_simulation_type,'')));
  v_now timestamptz:=pg_catalog.now();
  v_input_fingerprint text;
  v_source_fingerprint text;
  v_source_refs jsonb:='[]'::jsonb;
  v_outcome jsonb;
  v_run public.commerce_policy_simulation_runs%ROWTYPE;
  v_product public.products%ROWTYPE;
  v_customer public.customers%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_quantity numeric;
  v_proposed integer;
  v_amount numeric;
  v_limit numeric;
  v_required numeric;
  v_usage numeric;
  v_current_promotion record;
  v_candidate_discount numeric;
  v_candidate_net numeric;
  v_tier text;
  v_overlap_count integer:=0;
  v_event_key text;
  v_entity_type text;
  v_entity_id uuid;
  v_task_role text;
  v_existing_task public.ai_tasks%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_pricing() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager permission required to simulate commerce policies';
  END IF;
  IF p_input IS NULL OR pg_catalog.jsonb_typeof(p_input)<>'object'
     OR pg_catalog.pg_column_size(p_input)>16384 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='simulation input must be a bounded JSON object';
  END IF;
  v_input_fingerprint:=pg_catalog.md5(p_input::text);
  v_source_fingerprint:=pg_catalog.md5(p_input::text);

  CASE v_kind
    WHEN 'PRODUCT_ORDER_QUANTITY' THEN
      BEGIN
        v_product.id:=(p_input->>'product_id')::uuid;
        v_quantity:=(p_input->>'quantity')::numeric;
      EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid product or quantity';
      END;
      IF v_product.id IS NULL OR v_quantity IS NULL OR v_quantity::text IN ('NaN','Infinity','-Infinity')
         OR v_quantity<>pg_catalog.trunc(v_quantity) OR v_quantity<1 OR v_quantity>10000 THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='quantity must be a whole number from 1 to 10000';
      END IF;
      SELECT p.* INTO v_product FROM public.products p
      WHERE p.id=v_product.id AND p.organization_id=v_org AND p.status='active';
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='product is unavailable in this organization'; END IF;
      v_required:=v_product.min_order_quantity+
        pg_catalog.ceil(greatest(v_quantity-v_product.min_order_quantity,0)/v_product.order_quantity_multiple)
          *v_product.order_quantity_multiple;
      v_outcome:=pg_catalog.jsonb_build_object(
        'simulationType',v_kind,'productId',v_product.id,'quantity',v_quantity,
        'minimumQuantity',v_product.min_order_quantity,'quantityMultiple',v_product.order_quantity_multiple,
        'allowed',v_quantity>=v_product.min_order_quantity
          AND pg_catalog.mod(v_quantity-v_product.min_order_quantity,v_product.order_quantity_multiple)=0,
        'nextAllowedQuantity',v_required,
        'noWrite',true,'source','products.min_order_quantity + products.order_quantity_multiple'
      );
      v_source_refs:=pg_catalog.jsonb_build_array(v_product.id);
      v_source_fingerprint:=pg_catalog.md5(public.commerce_policy_source_snapshot('products',v_product.id,v_org)::text);

    WHEN 'CUSTOMER_CREDIT' THEN
      IF NOT public.can_manage_finance() THEN
        RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to simulate customer credit';
      END IF;
      BEGIN
        v_customer.id:=(p_input->>'customer_id')::uuid;
        v_limit:=(p_input->>'proposed_credit_limit')::numeric;
        v_amount:=(p_input->>'proposed_order_amount')::numeric;
      EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid customer credit scenario';
      END;
      IF v_customer.id IS NULL OR v_limit IS NULL OR v_amount IS NULL
         OR v_limit::text IN ('NaN','Infinity','-Infinity') OR v_amount::text IN ('NaN','Infinity','-Infinity')
         OR v_limit<0 OR v_amount<=0 OR v_limit>999999999999999 THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit limit must be nonnegative and proposed order amount must be positive';
      END IF;
      SELECT c.* INTO v_customer FROM public.customers c
      WHERE c.id=v_customer.id AND c.organization_id=v_org FOR SHARE;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer is unavailable in this organization'; END IF;
      v_required:=coalesce(v_customer.current_balance,0)+v_amount;
      v_outcome:=pg_catalog.jsonb_build_object(
        'simulationType',v_kind,'customerId',v_customer.id,'customerStatus',v_customer.status,
        'currentBalance',coalesce(v_customer.current_balance,0),
        'proposedCreditLimit',v_limit,'proposedOrderAmount',v_amount,
        'balanceAfterProposedOrder',v_required,
        'availableAfterProposedOrder',v_limit-v_required,
        'allowed',v_customer.status='approved' AND v_limit>0 AND v_required<=v_limit,
        'rule','current_balance + proposed_order_amount <= proposed_credit_limit; customer must be approved',
        'noWrite',true,'source','customers.credit_limit + customers.current_balance'
      );
      v_source_refs:=pg_catalog.jsonb_build_array(v_customer.id);
      v_source_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
        'customer_id',v_customer.id,'status',v_customer.status,
        'credit_limit',v_customer.credit_limit,'current_balance',v_customer.current_balance
      )::text);

    WHEN 'INVENTORY_REORDER_POINT' THEN
      BEGIN
        v_product.id:=(p_input->>'product_id')::uuid;
        v_balance.id:=(p_input->>'inventory_balance_id')::uuid;
        v_proposed:=(p_input->>'proposed_reorder_point')::integer;
      EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid product, balance or reorder-point scenario';
      END;
      IF v_product.id IS NULL OR v_balance.id IS NULL OR v_proposed IS NULL OR v_proposed NOT BETWEEN 0 AND 1000000000 THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid product, inventory balance and reorder point are required';
      END IF;
      SELECT ib.* INTO v_balance FROM public.inventory_balances ib
      JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org
      JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org AND w.is_active
      WHERE ib.id=v_balance.id AND ib.product_id=v_product.id;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='inventory balance is unavailable in this organization'; END IF;
      SELECT coalesce(sum(-im.quantity),0) INTO v_usage
      FROM public.inventory_movements im
      WHERE im.product_id=v_product.id AND im.warehouse_id=v_balance.warehouse_id
        AND im.movement_type='sale' AND im.quantity<0
        AND im.created_at>=v_now-interval '30 days' AND im.created_at<=v_now;
      v_required:=v_usage/30;
      v_outcome:=pg_catalog.jsonb_build_object(
        'simulationType',v_kind,'productId',v_product.id,'inventoryBalanceId',v_balance.id,
        'warehouseId',v_balance.warehouse_id,'availableQuantity',v_balance.quantity_available,
        'currentReorderPoint',v_balance.reorder_point,'proposedReorderPoint',v_proposed,
        'currentTriggersReorder',v_balance.quantity_available<=coalesce(v_balance.reorder_point,0),
        'proposedTriggersReorder',v_balance.quantity_available<=v_proposed,
        'observedSaleQuantity30Days',v_usage,'observedAverageSalePerDay30Days',v_required,
        'estimatedDaysUntilProposedPoint',CASE WHEN v_required>0
          THEN round(greatest(v_balance.quantity_available-v_proposed,0)/v_required,2) ELSE NULL END,
        'usageWindowDays',30,'noWrite',true,
        'source','inventory_balances + inventory_movements(sale)'
      );
      v_source_refs:=pg_catalog.jsonb_build_array(v_product.id,v_balance.id);
      v_source_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
        'balance_id',v_balance.id,'available',v_balance.quantity_available,
        'reorder_point',v_balance.reorder_point,'sale_quantity_30d',v_usage
      )::text);

    WHEN 'PROMOTION_PREVIEW' THEN
      BEGIN
        v_product.id:=(p_input->>'product_id')::uuid;
        v_customer.id:=(p_input->>'customer_id')::uuid;
        v_quantity:=(p_input->>'quantity')::numeric;
        v_amount:=(p_input->>'candidate_discount_value')::numeric;
      EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid promotion preview inputs';
      END;
      IF v_product.id IS NULL OR v_customer.id IS NULL OR v_quantity IS NULL OR v_quantity<1
         OR v_quantity>10000 OR v_quantity<>pg_catalog.trunc(v_quantity)
         OR p_input->>'candidate_discount_type' IS NULL OR p_input->>'candidate_discount_type' NOT IN ('percentage','fixed')
         OR v_amount IS NULL OR v_amount<=0 OR v_amount>99999999.99
         OR (p_input->>'candidate_discount_type'='percentage' AND v_amount>100) THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='candidate promotion, product, customer or quantity is invalid';
      END IF;
      SELECT p.* INTO v_product FROM public.products p
      WHERE p.id=v_product.id AND p.organization_id=v_org AND p.status='active';
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='product is unavailable in this organization'; END IF;
      SELECT c.* INTO v_customer FROM public.customers c
      WHERE c.id=v_customer.id AND c.organization_id=v_org;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer is unavailable in this organization'; END IF;
      PERFORM public.assert_product_order_quantity(v_product.id,v_org,v_quantity);
      v_tier:=CASE WHEN v_customer.status='approved' THEN coalesce(nullif(v_customer.tier,''),'retail') ELSE 'retail' END;
      v_amount:=public.customer_product_unit_price(v_product.id,v_org,v_tier,v_quantity);
      SELECT * INTO v_current_promotion
      FROM public.resolve_active_promotion_price(v_product.id,v_org,v_amount);
      v_candidate_discount:=CASE WHEN p_input->>'candidate_discount_type'='percentage'
        THEN round(v_amount*((p_input->>'candidate_discount_value')::numeric)/100,2)
        ELSE round((p_input->>'candidate_discount_value')::numeric,2) END;
      v_candidate_discount:=least(greatest(v_candidate_discount,0),
        greatest(v_amount-greatest(coalesce(v_product.cost_price,0),0),0));
      SELECT count(*)::integer INTO v_overlap_count
      FROM public.promotions pr
      WHERE pr.organization_id=v_org AND pr.is_active=true
        AND pr.start_date<=current_date AND pr.end_date>=current_date
        AND (
          (coalesce(cardinality(pr.product_ids),0)=0 AND coalesce(cardinality(pr.category_ids),0)=0)
          OR v_product.id=ANY(coalesce(pr.product_ids,ARRAY[]::uuid[]))
          OR (v_product.category_id IS NOT NULL AND v_product.category_id=ANY(coalesce(pr.category_ids,ARRAY[]::uuid[])))
        );
      v_candidate_net:=round(v_amount-v_candidate_discount,2);
      v_outcome:=pg_catalog.jsonb_build_object(
        'simulationType',v_kind,'productId',v_product.id,'customerId',v_customer.id,
        'quantity',v_quantity,'tierUsed',v_tier,'grossUnitPrice',v_amount,
        'currentWinningPromotionId',v_current_promotion.promotion_id,
        'currentWinningPromotionTitle',v_current_promotion.promotion_title,
        'currentDiscountPerUnit',coalesce(v_current_promotion.discount_per_unit,0),
        'candidateDiscountType',p_input->>'candidate_discount_type',
        'candidateDiscountValue',p_input->>'candidate_discount_value',
        'candidateDiscountPerUnit',v_candidate_discount,
        'candidateNetUnitPrice',v_candidate_net,
        'candidateWouldWin',v_candidate_discount>coalesce(v_current_promotion.discount_per_unit,0),
        'overlappingActivePromotionCount',v_overlap_count,
        'combinePromotions',false,
        'conflictPriority','highest permitted discount wins; tie-break is the existing resolver creation-time/id order and requires review',
        'noWrite',true,'source','customer_product_unit_price + resolve_active_promotion_price'
      );
      v_source_refs:=pg_catalog.jsonb_build_array(v_product.id,v_customer.id);
      v_source_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
        'product_id',v_product.id,'base_price',v_product.base_price,'cost_price',v_product.cost_price,
        'customer_id',v_customer.id,'tier',v_tier,'gross_unit_price',v_amount,
        'winning_promotion_id',v_current_promotion.promotion_id,
        'winning_discount',v_current_promotion.discount_per_unit,
        'overlap_count',v_overlap_count
      )::text);

    WHEN 'TASK_DEDUPLICATION' THEN
      BEGIN
        v_entity_id:=(p_input->>'source_entity_id')::uuid;
      EXCEPTION WHEN invalid_text_representation THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid task source entity id';
      END;
      v_event_key:=btrim(coalesce(p_input->>'source_event_key',''));
      v_entity_type:=btrim(coalesce(p_input->>'source_entity_type',''));
      v_task_role:=btrim(coalesce(p_input->>'task_role',''));
      IF v_entity_id IS NULL OR v_event_key !~ '^[A-Za-z0-9:_-]{1,240}$'
         OR v_entity_type NOT IN ('orders','customers','products','sales_quotes','purchase_orders','customer_invoices','inventory_balances')
         OR v_task_role NOT IN ('sales','accountant','warehouse','purchasing','management','operations') THEN
        RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='valid task source key, entity type and role are required';
      END IF;
      IF NOT (
        CASE v_entity_type
          WHEN 'orders' THEN EXISTS(SELECT 1 FROM public.orders x WHERE x.id=v_entity_id AND x.organization_id=v_org)
          WHEN 'customers' THEN EXISTS(SELECT 1 FROM public.customers x WHERE x.id=v_entity_id AND x.organization_id=v_org)
          WHEN 'products' THEN EXISTS(SELECT 1 FROM public.products x WHERE x.id=v_entity_id AND x.organization_id=v_org)
          WHEN 'sales_quotes' THEN EXISTS(SELECT 1 FROM public.sales_quotes x WHERE x.id=v_entity_id AND x.organization_id=v_org)
          WHEN 'purchase_orders' THEN EXISTS(SELECT 1 FROM public.purchase_orders x WHERE x.id=v_entity_id AND x.organization_id=v_org)
          WHEN 'customer_invoices' THEN EXISTS(SELECT 1 FROM public.customer_invoices x WHERE x.id=v_entity_id AND x.organization_id=v_org)
          WHEN 'inventory_balances' THEN EXISTS(
            SELECT 1 FROM public.inventory_balances x
            JOIN public.products p ON p.id=x.product_id AND p.organization_id=v_org
            JOIN public.warehouses w ON w.id=x.warehouse_id AND w.organization_id=v_org
            WHERE x.id=v_entity_id
          )
          ELSE false
        END
      ) THEN
        RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task simulation source record is unavailable in this organization';
      END IF;
      SELECT t.id,t.title,t.status,t.task_role,t.source_event_key,t.source_entity_type,t.source_entity_id
        INTO v_existing_task
      FROM public.ai_tasks t
      WHERE t.organization_id=v_org AND t.source_entity_type=v_entity_type
        AND t.source_entity_id=v_entity_id AND t.task_role=v_task_role
        AND t.status IN ('pending','in_progress')
      ORDER BY t.created_at,t.id LIMIT 1;
      IF FOUND THEN
        v_outcome:=pg_catalog.jsonb_build_object(
          'simulationType',v_kind,'decision','SKIP_EQUIVALENT_OPEN_TASK',
          'existingTaskId',v_existing_task.id,'existingTaskStatus',v_existing_task.status,
          'existingTaskTitle',v_existing_task.title,'sourceEventKey',v_existing_task.source_event_key,
          'noWrite',true,'source','ai_tasks'
        );
      ELSE
        SELECT t.id,t.title,t.status,t.task_role,t.source_event_key,t.source_entity_type,t.source_entity_id
          INTO v_existing_task
        FROM public.ai_tasks t
        WHERE t.organization_id=v_org AND t.source_event_key=v_event_key
        ORDER BY t.created_at DESC,t.id DESC LIMIT 1;
        IF FOUND THEN
          v_outcome:=pg_catalog.jsonb_build_object(
            'simulationType',v_kind,
            'decision',CASE WHEN v_existing_task.status IN ('completed','cancelled')
              THEN 'SAME_EVENT_ALREADY_RESOLVED_REOPEN_WOULD_REQUIRE_EVENT_RULE'
              ELSE 'SAME_EVENT_KEY_ALREADY_EXISTS' END,
            'existingTaskId',v_existing_task.id,'existingTaskStatus',v_existing_task.status,
            'existingTaskTitle',v_existing_task.title,'sourceEventKey',v_event_key,
            'noWrite',true,'source','ai_tasks'
          );
        ELSE
          v_outcome:=pg_catalog.jsonb_build_object(
            'simulationType',v_kind,'decision','NO_EQUIVALENT_OPEN_TASK_FOUND',
            'sourceEventKey',v_event_key,'sourceEntityType',v_entity_type,
            'sourceEntityId',v_entity_id,'taskRole',v_task_role,
            'noWrite',true,'source','ai_tasks'
          );
        END IF;
      END IF;
      v_source_refs:=pg_catalog.jsonb_build_array(v_entity_id);
      v_source_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
        'source_event_key',v_event_key,'source_entity_type',v_entity_type,
        'source_entity_id',v_entity_id,'task_role',v_task_role,
        'existing_task_id',coalesce(v_existing_task.id,NULL),
        'existing_task_status',coalesce(v_existing_task.status,NULL)
      )::text);

    ELSE
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported typed commerce policy simulation';
  END CASE;

  INSERT INTO public.commerce_policy_simulation_runs(
    organization_id,simulation_type,source_refs,input_fingerprint,source_fingerprint,
    outcome,created_by_profile_id
  ) VALUES (
    v_org,v_kind,v_source_refs,v_input_fingerprint,v_source_fingerprint,v_outcome,v_actor
  ) RETURNING * INTO v_run;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'commerce_policy.simulation_recorded','commerce_policy_simulation',v_run.id,
    pg_catalog.jsonb_build_object('simulation_type',v_kind,'source_refs',v_source_refs,
      'input_fingerprint',v_input_fingerprint,'source_fingerprint',v_source_fingerprint,
      'no_write',true));
  RETURN pg_catalog.jsonb_build_object(
    'simulationId',v_run.id,'simulationType',v_kind,'asOf',v_run.created_at,
    'inputFingerprint',v_input_fingerprint,'sourceFingerprint',v_source_fingerprint,
    'outcome',v_outcome,'noWrite',true
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_commerce_policy_owners()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_org uuid:=public.current_organization_id();
  v_items jsonb;
  v_total integer;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.can_manage_pricing() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager permission required to select policy owners';
  END IF;
  SELECT count(*)::integer INTO v_total
  FROM public.profiles p
  WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL;
  SELECT coalesce(jsonb_agg(row_value ORDER BY display_name,profile_id),'[]'::jsonb)
  INTO v_items
  FROM (
    SELECT p.id AS profile_id,p.full_name AS display_name,
      jsonb_build_object('id',p.id,'name',p.full_name,
        'roles',coalesce((SELECT jsonb_agg(r.role ORDER BY r.role) FROM public.user_roles r WHERE r.profile_id=p.id),'[]'::jsonb)
      ) AS row_value
    FROM public.profiles p
    WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL
    ORDER BY p.full_name,p.id LIMIT 200
  ) owners;
  RETURN jsonb_build_object('items',v_items,'totalCount',v_total,
    'returnedCount',jsonb_array_length(v_items),'completePopulation',v_total<=200);
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_commerce_policy_sources(
  p_source_table text,
  p_search text DEFAULT NULL,
  p_limit integer DEFAULT 100
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_org uuid:=public.current_organization_id();
  v_search text:=nullif(btrim(coalesce(p_search,'')),'');
  v_items jsonb:='[]'::jsonb;
  v_total integer:=0;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.can_manage_pricing() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager permission required to select policy sources';
  END IF;
  IF p_source_table IS NULL OR p_source_table NOT IN
      ('pricing_rules','promotions','customers','products','inventory_balances')
     OR p_limit NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='policy source table or result limit is invalid';
  END IF;
  CASE p_source_table
    WHEN 'pricing_rules' THEN
      SELECT count(*)::integer INTO v_total FROM public.pricing_rules r
      WHERE r.organization_id=v_org
        AND (v_search IS NULL OR r.name ILIKE '%'||v_search||'%' OR r.id::text=v_search);
      SELECT coalesce(jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb) INTO v_items
      FROM (
        SELECT r.id AS sort_key,jsonb_build_object(
          'id',r.id,'label',r.name,'sourceTable',p_source_table,
          'status',CASE WHEN r.is_active THEN 'ACTIVE' ELSE 'INACTIVE' END,
          'detail',r.scope_type||' · الأولوية '||r.priority
        ) AS row_value
        FROM public.pricing_rules r
        WHERE r.organization_id=v_org
          AND (v_search IS NULL OR r.name ILIKE '%'||v_search||'%' OR r.id::text=v_search)
        ORDER BY r.updated_at DESC,r.id LIMIT p_limit
      ) x;
    WHEN 'promotions' THEN
      SELECT count(*)::integer INTO v_total FROM public.promotions p
      WHERE p.organization_id=v_org
        AND (v_search IS NULL OR p.title ILIKE '%'||v_search||'%' OR p.id::text=v_search);
      SELECT coalesce(jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb) INTO v_items
      FROM (
        SELECT p.id AS sort_key,jsonb_build_object(
          'id',p.id,'label',p.title,'sourceTable',p_source_table,
          'status',CASE WHEN p.is_active THEN 'ACTIVE' ELSE 'INACTIVE' END,
          'detail',p.discount_type||' · '||p.discount_value::text||' · '||p.start_date::text||' → '||p.end_date::text
        ) AS row_value
        FROM public.promotions p
        WHERE p.organization_id=v_org
          AND (v_search IS NULL OR p.title ILIKE '%'||v_search||'%' OR p.id::text=v_search)
        ORDER BY p.created_at DESC,p.id LIMIT p_limit
      ) x;
    WHEN 'customers' THEN
      SELECT count(*)::integer INTO v_total FROM public.customers c
      WHERE c.organization_id=v_org
        AND (v_search IS NULL OR c.business_name ILIKE '%'||v_search||'%' OR c.customer_code ILIKE '%'||v_search||'%' OR c.id::text=v_search);
      SELECT coalesce(jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb) INTO v_items
      FROM (
        SELECT c.id AS sort_key,jsonb_build_object(
          'id',c.id,'label',c.business_name,'sourceTable',p_source_table,
          'status',c.status,'detail','العميل '||c.customer_code||' · '||c.tier
        ) AS row_value
        FROM public.customers c
        WHERE c.organization_id=v_org
          AND (v_search IS NULL OR c.business_name ILIKE '%'||v_search||'%' OR c.customer_code ILIKE '%'||v_search||'%' OR c.id::text=v_search)
        ORDER BY c.business_name,c.id LIMIT p_limit
      ) x;
    WHEN 'products' THEN
      SELECT count(*)::integer INTO v_total FROM public.products p
      WHERE p.organization_id=v_org
        AND (v_search IS NULL OR p.name ILIKE '%'||v_search||'%' OR p.item_code ILIKE '%'||v_search||'%' OR p.id::text=v_search);
      SELECT coalesce(jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb) INTO v_items
      FROM (
        SELECT p.id AS sort_key,jsonb_build_object(
          'id',p.id,'label',p.name,'sourceTable',p_source_table,
          'status',p.status,'detail','الصنف '||p.item_code||' · أقل كمية '||p.min_order_quantity::text||' · المضاعف '||p.order_quantity_multiple::text
        ) AS row_value
        FROM public.products p
        WHERE p.organization_id=v_org
          AND (v_search IS NULL OR p.name ILIKE '%'||v_search||'%' OR p.item_code ILIKE '%'||v_search||'%' OR p.id::text=v_search)
        ORDER BY p.name,p.item_code,p.id LIMIT p_limit
      ) x;
    WHEN 'inventory_balances' THEN
      SELECT count(*)::integer INTO v_total FROM public.inventory_balances ib
      JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org
      JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org
      WHERE (v_search IS NULL OR p.name ILIKE '%'||v_search||'%' OR p.item_code ILIKE '%'||v_search||'%' OR w.name ILIKE '%'||v_search||'%' OR ib.id::text=v_search);
      SELECT coalesce(jsonb_agg(row_value ORDER BY sort_key),'[]'::jsonb) INTO v_items
      FROM (
        SELECT ib.id AS sort_key,jsonb_build_object(
          'id',ib.id,'label',p.name||' · '||w.name,'sourceTable',p_source_table,
          'status',CASE WHEN ib.quantity_available<=coalesce(ib.reorder_point,0) THEN 'REORDER' ELSE 'HEALTHY' END,
          'detail','المتاح '||ib.quantity_available::text||' · نقطة الطلب '||coalesce(ib.reorder_point,0)::text
        ) AS row_value
        FROM public.inventory_balances ib
        JOIN public.products p ON p.id=ib.product_id AND p.organization_id=v_org
        JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org
        WHERE (v_search IS NULL OR p.name ILIKE '%'||v_search||'%' OR p.item_code ILIKE '%'||v_search||'%' OR w.name ILIKE '%'||v_search||'%' OR ib.id::text=v_search)
        ORDER BY p.name,w.name,ib.id LIMIT p_limit
      ) x;
  END CASE;
  RETURN jsonb_build_object(
    'sourceTable',p_source_table,'items',v_items,'totalCount',v_total,
    'returnedCount',jsonb_array_length(v_items),'completePopulation',v_total<=p_limit,
    'asOf',now()
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.fetch_commerce_policy_simulation_history(
  p_simulation_type text DEFAULT NULL,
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
  v_items jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_pricing() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager permission required to read simulation history';
  END IF;
  IF p_limit NOT BETWEEN 1 AND 100 OR
     (p_simulation_type IS NOT NULL AND p_simulation_type NOT IN (
       'PROMOTION_PREVIEW','CUSTOMER_CREDIT','PRODUCT_ORDER_QUANTITY','INVENTORY_REORDER_POINT','TASK_DEDUPLICATION'
     )) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='simulation history filter is invalid';
  END IF;
  IF p_simulation_type='CUSTOMER_CREDIT' AND NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read customer credit simulation history';
  END IF;
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',r.id,'simulationType',r.simulation_type,'sourceRefs',r.source_refs,
    'inputFingerprint',r.input_fingerprint,'sourceFingerprint',r.source_fingerprint,
    'outcome',r.outcome,'createdAt',r.created_at
  ) ORDER BY r.created_at DESC,r.id),'[]'::jsonb)
  INTO v_items
  FROM (
    SELECT s.* FROM public.commerce_policy_simulation_runs s
    WHERE s.organization_id=v_org
      AND (p_simulation_type IS NULL OR s.simulation_type=p_simulation_type)
      AND (s.simulation_type<>'CUSTOMER_CREDIT' OR public.can_manage_finance())
    ORDER BY s.created_at DESC,s.id DESC LIMIT p_limit
  ) r;
  RETURN pg_catalog.jsonb_build_object('items',v_items,'returnedCount',pg_catalog.jsonb_array_length(v_items),'asOf',pg_catalog.now());
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_commerce_policy_owners() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_commerce_policy_sources(text,text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_commerce_policy_owners() TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_commerce_policy_sources(text,text,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.preview_commerce_policy_rollback(
  p_source_table text,
  p_source_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_entity_type text;
  v_action_prefix text;
  v_current jsonb;
  v_last_event public.audit_logs%ROWTYPE;
  v_can_restore boolean;
  v_workflow text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_pricing() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager permission required to preview policy rollback';
  END IF;
  IF p_source_table IS NULL OR p_source_id IS NULL OR p_source_table NOT IN ('pricing_rules','promotions') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='rollback preview is available only for audited pricing rules and promotions';
  END IF;
  v_entity_type:=CASE p_source_table WHEN 'pricing_rules' THEN 'pricing_rule' ELSE 'promotion' END;
  v_action_prefix:=CASE p_source_table WHEN 'pricing_rules' THEN 'pricing_rule.' ELSE 'promotion.' END;
  v_current:=public.commerce_policy_source_snapshot(p_source_table,p_source_id,v_org);
  IF v_current IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='policy source is unavailable in this organization';
  END IF;
  SELECT a.* INTO v_last_event FROM public.audit_logs a
  WHERE a.organization_id=v_org AND a.entity_type=v_entity_type
    AND a.entity_id=p_source_id AND a.action IN (v_action_prefix||'updated',v_action_prefix||'deleted')
    AND a.old_value IS NOT NULL
  ORDER BY a.created_at DESC,a.id DESC LIMIT 1;
  v_can_restore:=FOUND AND v_last_event.old_value IS NOT NULL
    AND v_last_event.old_value->>'organization_id'=v_org::text
    AND v_last_event.old_value->>'id'=p_source_id::text;
  v_workflow:=CASE p_source_table
    WHEN 'pricing_rules' THEN 'إعادة تطبيق القيم السابقة حصراً عبر مسار إدارة قواعد التسعير المعتمد والموافقات القائمة.'
    ELSE 'إعادة تطبيق القيم السابقة حصراً عبر save_promotion وصلاحية المدير/المسؤول وسجل التدقيق الأصلي.'
  END;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'commerce_policy.rollback_previewed','commerce_policy',p_source_id,
    pg_catalog.jsonb_build_object('source_table',p_source_table,'can_restore',coalesce(v_can_restore,false),
      'source_audit_event_id',CASE WHEN v_can_restore THEN v_last_event.id ELSE NULL END,'no_write',true));
  RETURN pg_catalog.jsonb_build_object(
    'sourceTable',p_source_table,'sourceId',p_source_id,
    'canRestore',coalesce(v_can_restore,false),
    'sourceAuditEventId',CASE WHEN v_can_restore THEN v_last_event.id ELSE NULL END,
    'sourceAuditAction',CASE WHEN v_can_restore THEN v_last_event.action ELSE NULL END,
    'sourceAuditAt',CASE WHEN v_can_restore THEN v_last_event.created_at ELSE NULL END,
    'currentValue',v_current,
    'previousValue',CASE WHEN v_can_restore THEN v_last_event.old_value ELSE NULL END,
    'requiredWorkflow',v_workflow,'requiresHumanApproval',true,'noWrite',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.register_commerce_policy_metadata(text,uuid,uuid,timestamptz,timestamptz,integer,text,text,jsonb,uuid) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_commerce_policy_catalog() FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.simulate_commerce_policy(text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.fetch_commerce_policy_simulation_history(text,integer) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.preview_commerce_policy_rollback(text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.preview_commerce_policy_rollback(text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.register_commerce_policy_metadata(text,uuid,uuid,timestamptz,timestamptz,integer,text,text,jsonb,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_commerce_policy_catalog() TO authenticated;
GRANT EXECUTE ON FUNCTION public.simulate_commerce_policy(text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.fetch_commerce_policy_simulation_history(text,integer) TO authenticated;
COMMENT ON TABLE public.commerce_policy_registry IS
  'Append-only governance metadata linked to existing source-of-truth policies; it does not duplicate or activate commercial rules.';
COMMENT ON TABLE public.commerce_policy_simulation_runs IS
  'Append-only evidence of typed, read-only commerce policy what-if simulations.';
COMMENT ON FUNCTION public.simulate_commerce_policy(text,jsonb) IS
  'Manager-authorized, tenant-scoped, allowlisted what-if scenarios. No SQL execution, rule activation, price write, credit mutation or stock write is permitted.';

-- SOURCE: 20261106040000_intelligence_supplier_performance.sql
CREATE OR REPLACE FUNCTION public.fetch_supplier_performance_snapshot(p_from date,p_to date,p_limit integer DEFAULT 100)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_org uuid; v_as_of timestamptz:=now(); v_total_suppliers integer:=0; v_suppliers jsonb:='[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT public.purchase_orders_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='admin or manager role required for supplier performance';
  END IF;
  v_org:=public.current_organization_id();
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active organization required'; END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from>p_to OR (p_to-p_from)>730 OR
     p_limit IS NULL OR p_limit<1 OR p_limit>200 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid supplier performance period or result limit';
  END IF;

  SELECT count(DISTINCT po.supplier_id)::integer INTO v_total_suppliers
  FROM public.purchase_orders po JOIN public.suppliers s
    ON s.id=po.supplier_id AND s.organization_id=po.organization_id
  WHERE po.organization_id=v_org AND po.status IN ('submitted','partially_received','received')
    AND po.submitted_at >= (p_from::timestamp AT TIME ZONE 'UTC')
    AND po.submitted_at < ((p_to+1)::timestamp AT TIME ZONE 'UTC');

  WITH order_facts AS MATERIALIZED (
    SELECT po.id,po.supplier_id,s.name AS supplier_name,s.supplier_code,po.purchase_order_number,po.status,
      po.submitted_at,COALESCE(li.line_count,0)::integer AS line_count,
      COALESCE(li.pending_line_count,0)::integer AS pending_line_count,
      COALESCE(li.ordered_quantity,0)::numeric AS ordered_quantity,
      COALESCE(li.received_quantity,0)::numeric AS received_quantity,
      COALESCE(rr.receipt_count,0)::integer AS receipt_count,rr.last_receipt_at,
      awarded_quote.delivery_days AS promised_delivery_days,
      (po.status='received' AND COALESCE(li.line_count,0)>0 AND COALESCE(li.ordered_quantity,0)>0
       AND COALESCE(li.received_quantity,0)>=COALESCE(li.ordered_quantity,0)
       AND rr.last_receipt_at IS NOT NULL AND rr.last_receipt_at>=po.submitted_at) AS is_completed
    FROM public.purchase_orders po JOIN public.suppliers s
      ON s.id=po.supplier_id AND s.organization_id=po.organization_id
    LEFT JOIN LATERAL (
      SELECT count(*)::integer AS line_count,
        count(*) FILTER(WHERE i.quantity_received<i.quantity_ordered)::integer AS pending_line_count,
        sum(i.quantity_ordered) AS ordered_quantity,sum(i.quantity_received) AS received_quantity
      FROM public.purchase_order_items i
      WHERE i.organization_id=po.organization_id AND i.purchase_order_id=po.id
    ) li ON true
    LEFT JOIN LATERAL (
      SELECT count(*)::integer AS receipt_count,max(r.received_at) AS last_receipt_at
      FROM public.purchase_receipts r
      WHERE r.organization_id=po.organization_id AND r.purchase_order_id=po.id
    ) rr ON true
    LEFT JOIN public.purchase_supplier_quotes awarded_quote
      ON awarded_quote.organization_id=po.organization_id AND awarded_quote.purchase_order_id=po.id AND awarded_quote.status='awarded'
    WHERE po.organization_id=v_org AND po.status IN ('submitted','partially_received','received')
      AND po.submitted_at >= (p_from::timestamp AT TIME ZONE 'UTC')
      AND po.submitted_at < ((p_to+1)::timestamp AT TIME ZONE 'UTC')
  ),
  measured_orders AS (
    SELECT f.*,
      CASE WHEN f.is_completed
        THEN round((extract(epoch FROM (f.last_receipt_at-f.submitted_at))/86400)::numeric,2) ELSE NULL END AS actual_lead_days,
      CASE WHEN f.is_completed AND f.promised_delivery_days IS NOT NULL
        THEN f.last_receipt_at<=f.submitted_at+make_interval(days=>f.promised_delivery_days) ELSE NULL END AS on_time
    FROM order_facts f
  ),
  supplier_aggregate AS (
    SELECT o.supplier_id,o.supplier_name,o.supplier_code,count(*)::integer AS purchase_order_count,
      count(*) FILTER(WHERE o.is_completed)::integer AS completed_order_count,
      count(*) FILTER(WHERE o.status IN ('submitted','partially_received'))::integer AS open_order_count,
      count(*) FILTER(WHERE o.status='received' AND NOT o.is_completed)::integer AS inconsistent_received_count,
      sum(CASE WHEN o.status IN ('submitted','partially_received') THEN o.pending_line_count ELSE 0 END)::integer AS backlog_line_count,
      count(o.actual_lead_days)::integer AS lead_time_sample_count,
      round(avg(o.actual_lead_days)::numeric,2) AS average_lead_days,
      round((percentile_cont(0.5) WITHIN GROUP(ORDER BY o.actual_lead_days::double precision))::numeric,2) AS median_lead_days,
      round((percentile_cont(0.9) WITHIN GROUP(ORDER BY o.actual_lead_days::double precision))::numeric,2) AS p90_lead_days,
      count(*) FILTER(WHERE o.on_time IS NOT NULL)::integer AS promised_delivery_sample_count,
      count(*) FILTER(WHERE o.on_time IS TRUE)::integer AS on_time_count,
      count(*) FILTER(WHERE o.is_completed AND o.promised_delivery_days IS NULL)::integer AS completed_without_promise_count,
      max(o.submitted_at) AS latest_submitted_at
    FROM measured_orders o GROUP BY o.supplier_id,o.supplier_name,o.supplier_code
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
    'supplierId',a.supplier_id,'supplierName',a.supplier_name,'supplierCode',a.supplier_code,
    'purchaseOrderCount',a.purchase_order_count,'completedOrderCount',a.completed_order_count,
    'openOrderCount',a.open_order_count,'inconsistentReceivedCount',a.inconsistent_received_count,
    'backlogLineCount',a.backlog_line_count,'leadTimeSampleCount',a.lead_time_sample_count,
    'averageLeadDays',a.average_lead_days,'medianLeadDays',a.median_lead_days,'p90LeadDays',a.p90_lead_days,
    'promisedDeliverySampleCount',a.promised_delivery_sample_count,'onTimeCount',a.on_time_count,
    'completedWithoutPromiseCount',a.completed_without_promise_count,
    'latestSubmittedAt',a.latest_submitted_at,'recentOrders',recent.items
  ) ORDER BY a.completed_order_count DESC,a.open_order_count DESC,a.supplier_name,a.supplier_id),'[]'::jsonb)
  INTO v_suppliers
  FROM (SELECT * FROM supplier_aggregate
        ORDER BY completed_order_count DESC,open_order_count DESC,supplier_name,supplier_id LIMIT p_limit) a
  CROSS JOIN LATERAL (
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
      'purchaseOrderId',x.id,'purchaseOrderNumber',x.purchase_order_number,'status',x.status,
      'submittedAt',x.submitted_at,'lastReceivedAt',x.last_receipt_at,
      'lineCount',x.line_count,'pendingLineCount',x.pending_line_count,'receiptCount',x.receipt_count,
      'actualLeadDays',x.actual_lead_days,'promisedDeliveryDays',x.promised_delivery_days,'onTime',x.on_time
    ) ORDER BY x.submitted_at DESC,x.id DESC),'[]'::jsonb) AS items
    FROM (SELECT m.* FROM measured_orders m WHERE m.supplier_id=a.supplier_id
          ORDER BY m.submitted_at DESC,m.id DESC LIMIT 5) x
  ) recent;

  RETURN jsonb_build_object('asOf',v_as_of,'period',jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC'),
    'source','purchase_orders + purchase_order_items + purchase_receipts + awarded supplier quote delivery terms',
    'totalSupplierCount',v_total_suppliers,'returnedSupplierCount',jsonb_array_length(v_suppliers),
    'resultLimit',p_limit,'completePopulation',(v_total_suppliers<=p_limit),'suppliers',v_suppliers);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_supplier_performance_snapshot(date,date,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_supplier_performance_snapshot(date,date,integer) TO authenticated;
COMMENT ON FUNCTION public.fetch_supplier_performance_snapshot(date,date,integer) IS
  'Read-only tenant-scoped supplier metrics. Lead time requires fully received orders; on-time requires awarded quote delivery days. No costs, balances, supplier score or mutations.';

-- SOURCE: 20261106050000_intelligence_task_reports.sql
CREATE OR REPLACE FUNCTION public.fetch_task_intelligence_report(
  p_report_kind text,
  p_from date,
  p_to date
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
  v_as_of timestamptz:=pg_catalog.now();
  v_today_utc date:=(pg_catalog.now() AT TIME ZONE 'UTC')::date;
  v_can_staff boolean:=public.is_staff();
  v_can_manage boolean:=public.operational_tasks_can_manage();
  v_task_access boolean:=false;
  v_visible_roles text[]:='{}'::text[];
  v_range_start timestamptz;
  v_range_end timestamptz;
  v_role_summaries jsonb:='[]'::jsonb;
  v_source_breakdown jsonb:='[]'::jsonb;
  v_weekly_trend jsonb:='[]'::jsonb;
  v_manager_risks jsonb:='[]'::jsonb;
  v_manager_risk_count integer:=NULL;
  v_visible_task_count integer:=0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active operational profile required';
  END IF;
  IF p_report_kind IS NULL OR p_report_kind NOT IN ('DAILY','WEEKLY','MONTHLY','MANAGER')
     OR p_from IS NULL OR p_to IS NULL OR p_from>p_to OR p_to>v_today_utc THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported task report window';
  END IF;
  IF (p_report_kind IN ('DAILY','MANAGER') AND p_from<>p_to) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='daily and manager reports require one report date';
  END IF;
  IF p_report_kind='WEEKLY' AND p_to-p_from<>6 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='weekly report requires exactly seven UTC calendar days';
  END IF;
  IF p_report_kind='MONTHLY' AND (
       extract(day FROM p_from)<>1
       OR date_trunc('month',p_to::timestamp)::date<>p_from
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='monthly report must be month-to-date within one calendar month';
  END IF;
  IF p_report_kind='MANAGER' AND NOT v_can_manage THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='manager permission required for task risk report';
  END IF;

  v_task_access:=v_can_staff OR v_can_manage OR EXISTS(
    SELECT 1
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
      AND p.is_active AND p.organization_id=v_org AND r.role='accountant'
  );
  SELECT coalesce(pg_catalog.array_agg(visible.role_name ORDER BY visible.role_name),'{}'::text[])
  INTO v_visible_roles
  FROM pg_catalog.unnest(ARRAY['sales','accountant','warehouse','purchasing','management','operations']::text[]) AS visible(role_name)
  WHERE public.can_view_operational_task_role(visible.role_name);

  IF NOT v_task_access OR pg_catalog.cardinality(v_visible_roles)=0 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task reporting is unavailable for this role';
  END IF;

  v_range_start:=p_from::timestamp AT TIME ZONE 'UTC';
  v_range_end:=(p_to+1)::timestamp AT TIME ZONE 'UTC';

  WITH visible_tasks AS MATERIALIZED (
    SELECT t.id,t.organization_id,t.title,t.task_type,t.task_role,t.priority,t.status,
      t.assigned_to,t.created_at,t.updated_at,t.completed_at,t.due_at,
      t.source_entity_type,t.source_entity_id
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND t.task_role=ANY(v_visible_roles)
      AND public.can_view_operational_task_role(t.task_role)
  ),
  task_status_events AS MATERIALIZED (
    SELECT a.entity_id AS task_id,a.created_at,
      a.old_value->>'status' AS old_status,a.new_value->>'status' AS new_status
    FROM public.audit_logs a
    JOIN visible_tasks t ON t.id=a.entity_id
    WHERE a.organization_id=v_org
      AND a.entity_type='ai_task'
      AND a.action='operational_task.status_changed'
  ),
  first_completion AS (
    SELECT e.task_id,min(e.created_at) AS first_completed_at
    FROM task_status_events e
    WHERE e.new_status='completed'
    GROUP BY e.task_id
  ),
  period_reopens AS (
    SELECT e.task_id,
      count(*) FILTER (
        WHERE e.old_status='completed' AND e.new_status IN ('pending','in_progress')
      )::integer AS reopen_event_count,
      min(e.created_at) FILTER (
        WHERE e.old_status='completed' AND e.new_status IN ('pending','in_progress')
      ) AS first_reopened_at
    FROM task_status_events e
    WHERE e.created_at>=v_range_start AND e.created_at<v_range_end
    GROUP BY e.task_id
  ),
  task_rows AS MATERIALIZED (
    SELECT t.*,
      coalesce(fc.first_completed_at,t.completed_at) AS first_completed_at,
      coalesce(pr.reopen_event_count,0) AS reopen_event_count,
      pr.first_reopened_at
    FROM visible_tasks t
    LEFT JOIN first_completion fc ON fc.task_id=t.id
    LEFT JOIN period_reopens pr ON pr.task_id=t.id
  ),
  role_aggregate AS (
    SELECT t.task_role,
      count(*) FILTER (
        WHERE t.created_at>=v_range_start AND t.created_at<v_range_end
      )::integer AS new_count,
      count(*) FILTER (
        WHERE t.status IN ('pending','in_progress')
      )::integer AS open_count,
      count(*) FILTER (
        WHERE t.status IN ('pending','in_progress') AND t.due_at<v_as_of
      )::integer AS overdue_open_count,
      count(*) FILTER (
        WHERE t.status IN ('pending','in_progress') AND t.priority IN ('high','critical')
      )::integer AS high_impact_open_count,
      count(*) FILTER (
        WHERE t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end
          AND t.first_completed_at>=t.created_at
      )::integer AS completed_count,
      count(*) FILTER (WHERE t.reopen_event_count>0)::integer AS reopened_task_count,
      coalesce(sum(t.reopen_event_count),0)::integer AS reopened_event_count,
      count(*) FILTER (
        WHERE t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end
          AND t.first_completed_at>=t.created_at
          AND t.first_reopened_at>t.first_completed_at
      )::integer AS reopened_after_first_completion_count,
      count(*) FILTER (
        WHERE t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end
          AND t.first_completed_at>=t.created_at
      )::integer AS resolved_task_count,
      round((avg(extract(epoch FROM (t.first_completed_at-t.created_at))/60.0) FILTER (
        WHERE t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end
          AND t.first_completed_at>=t.created_at
      ))::numeric,2) AS average_resolution_minutes
    FROM task_rows t
    GROUP BY t.task_role
  )
  SELECT
    coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'taskRole',roles.role_name,
        'newCount',coalesce(a.new_count,0),
        'openCount',coalesce(a.open_count,0),
        'overdueOpenCount',coalesce(a.overdue_open_count,0),
        'highImpactOpenCount',coalesce(a.high_impact_open_count,0),
        'completedCount',coalesce(a.completed_count,0),
        'reopenedTaskCount',coalesce(a.reopened_task_count,0),
        'reopenedEventCount',coalesce(a.reopened_event_count,0),
        'reopenRatePercent',CASE WHEN coalesce(a.resolved_task_count,0)>0
          THEN round(a.reopened_after_first_completion_count*100.0/a.resolved_task_count,2)
          ELSE NULL END,
        'resolvedTaskCount',coalesce(a.resolved_task_count,0),
        'averageResolutionMinutes',a.average_resolution_minutes,
        'waitingOnOtherPartyCount',NULL,
        'financialImpactAmount',NULL
      ) ORDER BY roles.role_name)
      FROM pg_catalog.unnest(v_visible_roles) AS roles(role_name)
      LEFT JOIN role_aggregate a ON a.task_role=roles.role_name
    ),'[]'::jsonb),
    coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'sourceKey',b.source_key,'taskRole',b.task_role,'priority',b.priority,
        'createdCount',b.created_count,'completedCount',b.completed_count,
        'reopenedEventCount',b.reopened_event_count,
        'reopenedTaskCount',b.reopened_task_count,
        'reopenRatePercent',CASE WHEN b.resolved_task_count>0
          THEN round(b.reopened_after_first_completion_count*100.0/b.resolved_task_count,2) ELSE NULL END,
        'resolvedTaskCount',b.resolved_task_count,
        'averageResolutionMinutes',b.average_resolution_minutes
      ) ORDER BY b.source_key,b.task_role,b.priority)
      FROM (
        SELECT coalesce(nullif(t.task_type,''),nullif(t.source_entity_type,''),'UNCLASSIFIED') AS source_key,
          t.task_role,t.priority,
          count(*) FILTER (
            WHERE t.created_at>=v_range_start AND t.created_at<v_range_end
          )::integer AS created_count,
          count(*) FILTER (
            WHERE t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end
              AND t.first_completed_at>=t.created_at
          )::integer AS completed_count,
          coalesce(sum(t.reopen_event_count),0)::integer AS reopened_event_count,
          count(*) FILTER (WHERE t.reopen_event_count>0)::integer AS reopened_task_count,
          count(*) FILTER (
            WHERE t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end
              AND t.first_completed_at>=t.created_at
              AND t.first_reopened_at>t.first_completed_at
          )::integer AS reopened_after_first_completion_count,
          count(*) FILTER (
            WHERE t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end
              AND t.first_completed_at>=t.created_at
          )::integer AS resolved_task_count,
          round((avg(extract(epoch FROM (t.first_completed_at-t.created_at))/60.0) FILTER (
            WHERE t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end
              AND t.first_completed_at>=t.created_at
          ))::numeric,2) AS average_resolution_minutes
        FROM task_rows t
        WHERE (t.created_at>=v_range_start AND t.created_at<v_range_end)
           OR (t.first_completed_at>=v_range_start AND t.first_completed_at<v_range_end)
           OR t.reopen_event_count>0
        GROUP BY coalesce(nullif(t.task_type,''),nullif(t.source_entity_type,''),'UNCLASSIFIED'),
          t.task_role,t.priority
      ) b
    ),'[]'::jsonb),
    coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'weekStart',w.week_start::date,
        'createdCount',(
          SELECT count(*)::integer FROM task_rows t
          WHERE t.created_at>=greatest(w.week_start::date,p_from)::timestamp AT TIME ZONE 'UTC'
            AND t.created_at<least((w.week_start::date+7),p_to+1)::timestamp AT TIME ZONE 'UTC'
        ),
        'completedCount',(
          SELECT count(*)::integer FROM task_rows t
          WHERE t.first_completed_at>=greatest(w.week_start::date,p_from)::timestamp AT TIME ZONE 'UTC'
            AND t.first_completed_at<least((w.week_start::date+7),p_to+1)::timestamp AT TIME ZONE 'UTC'
            AND t.first_completed_at>=t.created_at
        ),
        'averageResolutionMinutes',(
          SELECT round((avg(extract(epoch FROM (t.first_completed_at-t.created_at))/60.0))::numeric,2)
          FROM task_rows t
          WHERE t.first_completed_at>=greatest(w.week_start::date,p_from)::timestamp AT TIME ZONE 'UTC'
            AND t.first_completed_at<least((w.week_start::date+7),p_to+1)::timestamp AT TIME ZONE 'UTC'
            AND t.first_completed_at>=t.created_at
        ),
        'reopenedTaskCount',(
          SELECT count(*)::integer FROM task_rows t
          WHERE t.first_reopened_at>=greatest(w.week_start::date,p_from)::timestamp AT TIME ZONE 'UTC'
            AND t.first_reopened_at<least((w.week_start::date+7),p_to+1)::timestamp AT TIME ZONE 'UTC'
        ),
        'reopenedEventCount',(
          SELECT count(*)::integer FROM task_status_events e
          WHERE e.old_status='completed' AND e.new_status IN ('pending','in_progress')
            AND e.created_at>=greatest(w.week_start::date,p_from)::timestamp AT TIME ZONE 'UTC'
            AND e.created_at<least((w.week_start::date+7),p_to+1)::timestamp AT TIME ZONE 'UTC'
        )
      ) ORDER BY w.week_start)
      FROM (
        SELECT generate_series(
          date_trunc('week',p_from::timestamp),
          date_trunc('week',p_to::timestamp),
          interval '7 days'
        ) AS week_start
      ) w
    ),'[]'::jsonb),
    CASE WHEN v_can_manage THEN coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'id',r.id,'title',r.title,'taskType',r.task_type,
        'sourceEntityType',r.source_entity_type,'sourceEntityId',r.source_entity_id,
        'taskRole',r.task_role,'priority',r.priority,'status',r.status,
        'createdAt',r.created_at,'dueAt',r.due_at,
        'ageMinutes',round(greatest(extract(epoch FROM (v_as_of-r.created_at)),0)::numeric/60,2),
        'overdueMinutes',CASE WHEN r.due_at<v_as_of
          THEN round(extract(epoch FROM (v_as_of-r.due_at))::numeric/60,2) ELSE NULL END,
        'assignedProfileId',r.assigned_to,'isOverdue',coalesce(r.due_at<v_as_of,false),
        'delayReason',NULL,'requiredManagementDecision',NULL
      ) ORDER BY CASE r.priority WHEN 'critical' THEN 0 WHEN 'high' THEN 1 ELSE 2 END,
        r.due_at ASC NULLS LAST,r.created_at ASC)
      FROM (
        SELECT t.* FROM task_rows t
        WHERE t.status IN ('pending','in_progress') AND t.priority IN ('high','critical')
        ORDER BY CASE t.priority WHEN 'critical' THEN 0 WHEN 'high' THEN 1 ELSE 2 END,
          t.due_at ASC NULLS LAST,t.created_at ASC
        LIMIT 25
      ) r
    ),'[]'::jsonb) ELSE '[]'::jsonb END,
    (SELECT count(*)::integer FROM task_rows),
    CASE WHEN v_can_manage THEN (
      SELECT count(*)::integer FROM task_rows t
      WHERE t.status IN ('pending','in_progress') AND t.priority IN ('high','critical')
    ) ELSE NULL END
  INTO v_role_summaries,v_source_breakdown,v_weekly_trend,v_manager_risks,
    v_visible_task_count,v_manager_risk_count;

  RETURN jsonb_build_object(
    'status','VERIFIED',
    'reportKind',p_report_kind,
    'asOf',v_as_of,
    'period',jsonb_build_object('from',p_from,'to',p_to,'timeZone','UTC'),
    'scope',jsonb_build_object(
      'visibleRoles',to_jsonb(v_visible_roles),
      'completePopulation',true,
      'visibleTaskCount',v_visible_task_count,
      'managerViewAvailable',v_can_manage,
      'managerRiskTotalCount',v_manager_risk_count,
      'managerRiskReturnedCount',CASE WHEN v_can_manage THEN jsonb_array_length(v_manager_risks) ELSE NULL END,
      'managerRiskCompletePopulation',CASE WHEN v_can_manage THEN coalesce(v_manager_risk_count,0)<=25 ELSE false END
    ),
    'roleSummaries',v_role_summaries,
    'sourceBreakdown',v_source_breakdown,
    'weeklyTrend',v_weekly_trend,
    'managerRisks',v_manager_risks,
    'quality',jsonb_build_object(
      'reopenRateDefinition','distinct tasks first completed in the report window and reopened after that first completion within the same window / distinct tasks first completed in the report window',
      'waitingOnOtherPartyCount',NULL,
      'falseAlarmCount',NULL,
      'repeatedCauses',NULL,
      'improvementOutcomes',NULL,
      'employeeComparisonPerformed',false
    ),
    'limitations',jsonb_build_array(
      'الجديد هو عدد سجلات المهام المنشأة داخل الفترة؛ إعادة الفتح لا تُعد مهمة جديدة.',
      'الإكمال هو أول انتقال موثق إلى completed؛ إعادة الإكمال بعد إعادة الفتح لا تضاعف عدد المهام المكتملة.',
      'المتأخر هو سجل نشط له due_at سابق لوقت إعداد التقرير؛ لا يُستنتج موعد عند غيابه.',
      'زمن الحل هو المدة من created_at إلى أول إكمال موثق، ولا يُنسب إلى موظف.',
      'حالة انتظار طرف آخر وأسباب التأخير والإنذارات الكاذبة والأسباب المتكررة ونتائج التحسين ليست حقولاً موحدة في مصدر المهام الحالي؛ تُعرض غير متاحة.',
      'الأولوية high/critical تصنيف تشغيلي مسجل، وليست قيمة مالية أو قياس خسارة.',
      'معرّف المكلف ملف مستخدم داخلي؛ لم تُجر مقارنة أداء بين الموظفين.'
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_task_intelligence_report(text,date,date) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_task_intelligence_report(text,date,date) TO authenticated;
COMMENT ON FUNCTION public.fetch_task_intelligence_report(text,date,date) IS
  'Read-only tenant-scoped Section 58 task reports. Applies per-role task visibility, manager-only risk rows, UTC reporting windows, and explicit NULLs for unrecorded workflow quality fields.';

-- SOURCE: 20261106060000_intelligence_task_performance_scorecard.sql
CREATE OR REPLACE FUNCTION public.fetch_task_performance_scorecard()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_as_of timestamptz:=pg_catalog.now();
  v_can_staff boolean:=public.is_staff();
  v_can_manage boolean:=public.operational_tasks_can_manage();
  v_task_access boolean:=false;
  v_visible_roles text[]:='{}'::text[];
  v_visible_task_count bigint:=0;
  v_source_linked_count bigint:=0;
  v_idempotency_key_count bigint:=0;
  v_traceable_count bigint:=0;
  v_completed_count bigint:=0;
  v_resolution_sample_count bigint:=0;
  v_resolution_excluded_count bigint:=0;
  v_groups jsonb:='[]'::jsonb;
  v_reopen_event_count bigint:=0;
  v_reopened_task_count bigint:=0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active operational profile required';
  END IF;

  v_task_access:=v_can_staff OR v_can_manage OR EXISTS(
    SELECT 1
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
      AND p.is_active AND p.organization_id=v_org AND r.role='accountant'
  );

  SELECT coalesce(pg_catalog.array_agg(visible.role_name ORDER BY visible.role_name),'{}'::text[])
  INTO v_visible_roles
  FROM pg_catalog.unnest(ARRAY['sales','accountant','warehouse','purchasing','management','operations']::text[]) AS visible(role_name)
  WHERE public.can_view_operational_task_role(visible.role_name);

  IF NOT v_task_access OR pg_catalog.cardinality(v_visible_roles)=0 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task scorecard is unavailable for this role';
  END IF;

  WITH visible_tasks AS MATERIALIZED (
    SELECT t.id,t.task_type,t.task_role,t.status,t.created_at,t.completed_at,
      t.source_event_key,t.source_entity_type,t.source_entity_id
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND t.task_role=ANY(v_visible_roles)
      AND public.can_view_operational_task_role(t.task_role)
  )
  SELECT
    count(*),
    count(*) FILTER (
      WHERE nullif(pg_catalog.btrim(coalesce(source_entity_type,'')),'') IS NOT NULL
         OR source_entity_id IS NOT NULL
    ),
    count(*) FILTER (
      WHERE (
        nullif(pg_catalog.btrim(coalesce(source_entity_type,'')),'') IS NOT NULL
        OR source_entity_id IS NOT NULL
      ) AND nullif(pg_catalog.btrim(coalesce(source_event_key,'')),'') IS NOT NULL
    ),
    count(*) FILTER (
      WHERE nullif(pg_catalog.btrim(coalesce(source_entity_type,'')),'') IS NOT NULL
        AND source_entity_id IS NOT NULL
        AND nullif(pg_catalog.btrim(coalesce(source_event_key,'')),'') IS NOT NULL
    ),
    count(*) FILTER (WHERE status='completed'),
    count(*) FILTER (
      WHERE status='completed'
        AND created_at IS NOT NULL
        AND completed_at IS NOT NULL
        AND completed_at>=created_at
    ),
    count(*) FILTER (
      WHERE status='completed'
        AND (
          created_at IS NULL
          OR completed_at IS NULL
          OR completed_at<created_at
        )
    )
  INTO v_visible_task_count,v_source_linked_count,v_idempotency_key_count,
    v_traceable_count,v_completed_count,v_resolution_sample_count,v_resolution_excluded_count
  FROM visible_tasks;

  WITH visible_tasks AS MATERIALIZED (
    SELECT t.id,t.task_type,t.task_role,t.status,t.created_at,t.completed_at,
      t.source_event_key,t.source_entity_type,t.source_entity_id
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND t.task_role=ANY(v_visible_roles)
      AND public.can_view_operational_task_role(t.task_role)
  ),
  grouped AS (
    SELECT
      coalesce(nullif(pg_catalog.btrim(t.task_type),''),'UNCLASSIFIED') AS task_type,
      t.task_role,
      count(*) AS task_count,
      count(*) FILTER (WHERE t.status='completed') AS completed_count,
      count(*) FILTER (
        WHERE t.status='completed'
          AND t.created_at IS NOT NULL
          AND t.completed_at IS NOT NULL
          AND t.completed_at>=t.created_at
      ) AS resolution_sample_count,
      count(*) FILTER (
        WHERE t.status='completed'
          AND (
            t.created_at IS NULL
            OR t.completed_at IS NULL
            OR t.completed_at<t.created_at
          )
      ) AS resolution_excluded_count,
      percentile_cont(0.5) WITHIN GROUP (
        ORDER BY extract(epoch FROM (t.completed_at-t.created_at))/60.0
      ) FILTER (
        WHERE t.status='completed'
          AND t.created_at IS NOT NULL
          AND t.completed_at IS NOT NULL
          AND t.completed_at>=t.created_at
      ) AS median_resolution_minutes,
      percentile_cont(0.9) WITHIN GROUP (
        ORDER BY extract(epoch FROM (t.completed_at-t.created_at))/60.0
      ) FILTER (
        WHERE t.status='completed'
          AND t.created_at IS NOT NULL
          AND t.completed_at IS NOT NULL
          AND t.completed_at>=t.created_at
      ) AS p90_resolution_minutes,
      count(*) FILTER (
        WHERE nullif(pg_catalog.btrim(coalesce(t.source_entity_type,'')),'') IS NOT NULL
           OR t.source_entity_id IS NOT NULL
      ) AS source_linked_count,
      count(*) FILTER (
        WHERE (
          nullif(pg_catalog.btrim(coalesce(t.source_entity_type,'')),'') IS NOT NULL
          OR t.source_entity_id IS NOT NULL
        ) AND nullif(pg_catalog.btrim(coalesce(t.source_event_key,'')),'') IS NOT NULL
      ) AS idempotency_key_count,
      count(*) FILTER (
        WHERE nullif(pg_catalog.btrim(coalesce(t.source_entity_type,'')),'') IS NOT NULL
          AND t.source_entity_id IS NOT NULL
          AND nullif(pg_catalog.btrim(coalesce(t.source_event_key,'')),'') IS NOT NULL
      ) AS traceable_count
    FROM visible_tasks t
    GROUP BY coalesce(nullif(pg_catalog.btrim(t.task_type),''),'UNCLASSIFIED'),t.task_role
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'taskType',g.task_type,
    'taskRole',g.task_role,
    'taskCount',g.task_count,
    'completedCount',g.completed_count,
    'resolutionSampleCount',g.resolution_sample_count,
    'resolutionExcludedCount',g.resolution_excluded_count,
    'medianResolutionMinutes',CASE WHEN g.resolution_sample_count>0
      THEN round(g.median_resolution_minutes::numeric,2) ELSE NULL END,
    'p90ResolutionMinutes',CASE WHEN g.resolution_sample_count>0
      THEN round(g.p90_resolution_minutes::numeric,2) ELSE NULL END,
    'sourceLinkedTaskCount',g.source_linked_count,
    'idempotencyKeyCount',g.idempotency_key_count,
    'traceableTaskCount',g.traceable_count,
    'idempotencyKeyCoveragePercent',CASE WHEN g.source_linked_count>0
      THEN round(g.idempotency_key_count*100.0/g.source_linked_count,2) ELSE NULL END,
    'traceabilityCoveragePercent',CASE WHEN g.source_linked_count>0
      THEN round(g.traceable_count*100.0/g.source_linked_count,2) ELSE NULL END
  ) ORDER BY g.task_role,g.task_type),'[]'::jsonb)
  INTO v_groups
  FROM grouped g;

  -- This is a count of audit-observed reopens only. Some source-triggered task upserts
  -- reopen a task without writing this event, so this count is not a full-population metric.
  SELECT count(*),count(DISTINCT a.entity_id)
  INTO v_reopen_event_count,v_reopened_task_count
  FROM public.audit_logs a
  JOIN public.ai_tasks t
    ON t.id=a.entity_id
   AND t.organization_id=v_org
   AND t.task_role=ANY(v_visible_roles)
   AND public.can_view_operational_task_role(t.task_role)
  WHERE a.organization_id=v_org
    AND a.entity_type='ai_task'
    AND a.action='operational_task.status_changed'
    AND a.old_value->>'status'='completed'
    AND a.new_value->>'status' IN ('pending','in_progress');

  RETURN jsonb_build_object(
    'status',CASE WHEN v_visible_task_count=0 THEN 'EMPTY' ELSE 'READY' END,
    'asOf',v_as_of,
    'scope',jsonb_build_object(
      'visibleRoles',to_jsonb(v_visible_roles),
      'completePopulation',true,
      'visibleTaskCount',v_visible_task_count
    ),
    'coverage',jsonb_build_object(
      'sourceLinkedTaskCount',v_source_linked_count,
      'idempotencyKeyCount',v_idempotency_key_count,
      'traceableTaskCount',v_traceable_count,
      'idempotencyKeyCoveragePercent',CASE WHEN v_source_linked_count>0
        THEN round(v_idempotency_key_count*100.0/v_source_linked_count,2) ELSE NULL END,
      'traceabilityCoveragePercent',CASE WHEN v_source_linked_count>0
        THEN round(v_traceable_count*100.0/v_source_linked_count,2) ELSE NULL END
    ),
    'resolution',jsonb_build_object(
      'completedTaskCount',v_completed_count,
      'sampleCount',v_resolution_sample_count,
      'excludedCount',v_resolution_excluded_count
    ),
    'audit',jsonb_build_object(
      'observedReopenEventCount',v_reopen_event_count,
      'observedReopenedTaskCount',v_reopened_task_count,
      'completeness','PARTIAL',
      'reasonCode','AUTOMATIC_SOURCE_TRANSITIONS_ARE_NOT_ALL_AUDITED',
      'reopenRatePercent',NULL
    ),
    'groups',v_groups,
    'unavailableMetrics',jsonb_build_array(
      'REOPEN_RATE',
      'DUPLICATE_REPLAY_RATE',
      'ACTIONABILITY_RATE',
      'FALSE_ALARM_RATE',
      'REPEATED_CAUSE_RATE',
      'WAITING_ON_OTHER_PARTY',
      'IMPROVEMENT_OUTCOMES',
      'PRINT_SUCCESS_RATE',
      'EMPLOYEE_COMPARISON'
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_task_performance_scorecard() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_task_performance_scorecard() TO authenticated;
COMMENT ON FUNCTION public.fetch_task_performance_scorecard() IS
  'Read-only tenant-scoped task performance scorecard. Reports full visible ai_tasks population, source-key coverage and completion-time percentiles; audit-observed reopen events remain partial because source-triggered transitions are not all audited.';

-- SOURCE: 20261106070000_operational_task_status_audit_parity.sql
CREATE OR REPLACE FUNCTION public.audit_operational_task_status_transition()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
BEGIN
  IF OLD.status IS NOT DISTINCT FROM NEW.status THEN
    RETURN NEW;
  END IF;

  -- Legacy unscoped rows are outside the tenant-visible task population. Do not
  -- fabricate an organization or emit a cross-tenant audit row for them.
  IF NEW.organization_id IS NULL THEN
    RETURN NEW;
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  )
  VALUES(
    NEW.organization_id,
    v_actor,
    'operational_task.status_changed',
    'ai_task',
    NEW.id,
    pg_catalog.jsonb_build_object('status',OLD.status),
    pg_catalog.jsonb_build_object(
      'status',NEW.status,
      'actor_kind',CASE WHEN v_actor IS NULL THEN 'SYSTEM' ELSE 'USER' END
    ),
    pg_catalog.now()
  );

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.audit_operational_task_status_transition() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS ai_tasks_audit_status_transition ON public.ai_tasks;
CREATE TRIGGER ai_tasks_audit_status_transition
AFTER UPDATE OF status ON public.ai_tasks
FOR EACH ROW
WHEN (OLD.status IS DISTINCT FROM NEW.status)
EXECUTE FUNCTION public.audit_operational_task_status_transition();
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
  WHERE id=v_task.id AND organization_id=v_org;

  -- Status auditing is centralized in the ai_tasks AFTER UPDATE trigger.
  -- Do not insert a second explicit event here.
  RETURN jsonb_build_object(
    'id',v_task.id,
    'status',p_status,
    'assigned_to',CASE WHEN p_status='in_progress' THEN coalesce(v_task.assigned_to,v_actor) ELSE v_task.assigned_to END,
    'cancellation_marker_cleared',v_old_status='cancelled' AND p_status='pending' AND (v_task.task_payload ? 'manager_cancellation')
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.update_operational_task_status(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_operational_task_status(uuid,text,text) TO authenticated;
COMMENT ON FUNCTION public.audit_operational_task_status_transition() IS
  'Append one tenant-scoped operational_task.status_changed event for every real ai_tasks status transition, including automatic source-trigger changes; actor_id is NULL and actor_kind SYSTEM when no authenticated profile is present.';

-- SOURCE: 20261106080000_intelligence_task_reopen_audit_window.sql
CREATE TABLE IF NOT EXISTS public.operational_task_audit_settings (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton IS TRUE),
  coverage_started_at timestamptz NOT NULL
);
GRANT ALL ON TABLE public."operational_task_audit_settings" TO service_role;
ALTER TABLE public.operational_task_audit_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.operational_task_audit_settings FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.audit_operational_task_status_transition()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_candidate_actor uuid:=public.current_profile_id();
  v_actor uuid;
BEGIN
  IF OLD.status IS NOT DISTINCT FROM NEW.status THEN
    RETURN NEW;
  END IF;
  IF NEW.organization_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT p.id INTO v_actor
  FROM public.profiles p
  WHERE p.id=v_candidate_actor
    AND p.organization_id=NEW.organization_id
    AND p.is_active
    AND (auth.uid() IS NULL OR p.auth_user_id=auth.uid());

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  )
  VALUES(
    NEW.organization_id,
    v_actor,
    'operational_task.status_changed',
    'ai_task',
    NEW.id,
    pg_catalog.jsonb_build_object('status',OLD.status),
    pg_catalog.jsonb_build_object(
      'status',NEW.status,
      'actor_kind',CASE WHEN v_actor IS NULL THEN 'SYSTEM_OR_UNRESOLVED' ELSE 'USER' END
    ),
    pg_catalog.clock_timestamp()
  );

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.audit_operational_task_status_transition() FROM PUBLIC,anon,authenticated;
INSERT INTO public.operational_task_audit_settings(singleton,coverage_started_at)
VALUES(true,pg_catalog.clock_timestamp())
ON CONFLICT (singleton) DO NOTHING;
CREATE OR REPLACE FUNCTION public.fetch_task_performance_scorecard()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_as_of timestamptz:=pg_catalog.now();
  v_can_staff boolean:=public.is_staff();
  v_can_manage boolean:=public.operational_tasks_can_manage();
  v_task_access boolean:=false;
  v_visible_roles text[]:='{}'::text[];
  v_visible_task_count bigint:=0;
  v_source_linked_count bigint:=0;
  v_idempotency_key_count bigint:=0;
  v_traceable_count bigint:=0;
  v_completed_count bigint:=0;
  v_resolution_sample_count bigint:=0;
  v_resolution_excluded_count bigint:=0;
  v_groups jsonb:='[]'::jsonb;
  v_audit_started_at timestamptz;
  v_first_completed_task_count bigint:=0;
  v_reopen_event_count bigint:=0;
  v_reopened_task_count bigint:=0;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active operational profile required';
  END IF;

  v_task_access:=v_can_staff OR v_can_manage OR EXISTS(
    SELECT 1
    FROM public.profiles p
    JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
      AND p.is_active AND p.organization_id=v_org AND r.role='accountant'
  );

  SELECT coalesce(pg_catalog.array_agg(visible.role_name ORDER BY visible.role_name),'{}'::text[])
  INTO v_visible_roles
  FROM pg_catalog.unnest(ARRAY['sales','accountant','warehouse','purchasing','management','operations']::text[]) AS visible(role_name)
  WHERE public.can_view_operational_task_role(visible.role_name);

  IF NOT v_task_access OR pg_catalog.cardinality(v_visible_roles)=0 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task scorecard is unavailable for this role';
  END IF;

  WITH visible_tasks AS MATERIALIZED (
    SELECT t.id,t.task_type,t.task_role,t.status,t.created_at,t.completed_at,
      t.source_event_key,t.source_entity_type,t.source_entity_id
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND t.task_role=ANY(v_visible_roles)
      AND public.can_view_operational_task_role(t.task_role)
  )
  SELECT
    count(*),
    count(*) FILTER (
      WHERE nullif(pg_catalog.btrim(coalesce(source_entity_type,'')),'') IS NOT NULL
         OR source_entity_id IS NOT NULL
    ),
    count(*) FILTER (
      WHERE (
        nullif(pg_catalog.btrim(coalesce(source_entity_type,'')),'') IS NOT NULL
        OR source_entity_id IS NOT NULL
      ) AND nullif(pg_catalog.btrim(coalesce(source_event_key,'')),'') IS NOT NULL
    ),
    count(*) FILTER (
      WHERE nullif(pg_catalog.btrim(coalesce(source_entity_type,'')),'') IS NOT NULL
        AND source_entity_id IS NOT NULL
        AND nullif(pg_catalog.btrim(coalesce(source_event_key,'')),'') IS NOT NULL
    ),
    count(*) FILTER (WHERE status='completed'),
    count(*) FILTER (
      WHERE status='completed'
        AND created_at IS NOT NULL
        AND completed_at IS NOT NULL
        AND completed_at>=created_at
    ),
    count(*) FILTER (
      WHERE status='completed'
        AND (
          created_at IS NULL
          OR completed_at IS NULL
          OR completed_at<created_at
        )
    )
  INTO v_visible_task_count,v_source_linked_count,v_idempotency_key_count,
    v_traceable_count,v_completed_count,v_resolution_sample_count,v_resolution_excluded_count
  FROM visible_tasks;

  WITH visible_tasks AS MATERIALIZED (
    SELECT t.id,t.task_type,t.task_role,t.status,t.created_at,t.completed_at,
      t.source_event_key,t.source_entity_type,t.source_entity_id
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND t.task_role=ANY(v_visible_roles)
      AND public.can_view_operational_task_role(t.task_role)
  ),
  grouped AS (
    SELECT
      coalesce(nullif(pg_catalog.btrim(t.task_type),''),'UNCLASSIFIED') AS task_type,
      t.task_role,
      count(*) AS task_count,
      count(*) FILTER (WHERE t.status='completed') AS completed_count,
      count(*) FILTER (
        WHERE t.status='completed'
          AND t.created_at IS NOT NULL
          AND t.completed_at IS NOT NULL
          AND t.completed_at>=t.created_at
      ) AS resolution_sample_count,
      count(*) FILTER (
        WHERE t.status='completed'
          AND (
            t.created_at IS NULL
            OR t.completed_at IS NULL
            OR t.completed_at<t.created_at
          )
      ) AS resolution_excluded_count,
      percentile_cont(0.5) WITHIN GROUP (
        ORDER BY extract(epoch FROM (t.completed_at-t.created_at))/60.0
      ) FILTER (
        WHERE t.status='completed'
          AND t.created_at IS NOT NULL
          AND t.completed_at IS NOT NULL
          AND t.completed_at>=t.created_at
      ) AS median_resolution_minutes,
      percentile_cont(0.9) WITHIN GROUP (
        ORDER BY extract(epoch FROM (t.completed_at-t.created_at))/60.0
      ) FILTER (
        WHERE t.status='completed'
          AND t.created_at IS NOT NULL
          AND t.completed_at IS NOT NULL
          AND t.completed_at>=t.created_at
      ) AS p90_resolution_minutes,
      count(*) FILTER (
        WHERE nullif(pg_catalog.btrim(coalesce(t.source_entity_type,'')),'') IS NOT NULL
           OR t.source_entity_id IS NOT NULL
      ) AS source_linked_count,
      count(*) FILTER (
        WHERE (
          nullif(pg_catalog.btrim(coalesce(t.source_entity_type,'')),'') IS NOT NULL
          OR t.source_entity_id IS NOT NULL
        ) AND nullif(pg_catalog.btrim(coalesce(t.source_event_key,'')),'') IS NOT NULL
      ) AS idempotency_key_count,
      count(*) FILTER (
        WHERE nullif(pg_catalog.btrim(coalesce(t.source_entity_type,'')),'') IS NOT NULL
          AND t.source_entity_id IS NOT NULL
          AND nullif(pg_catalog.btrim(coalesce(t.source_event_key,'')),'') IS NOT NULL
      ) AS traceable_count
    FROM visible_tasks t
    GROUP BY coalesce(nullif(pg_catalog.btrim(t.task_type),''),'UNCLASSIFIED'),t.task_role
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'taskType',g.task_type,
    'taskRole',g.task_role,
    'taskCount',g.task_count,
    'completedCount',g.completed_count,
    'resolutionSampleCount',g.resolution_sample_count,
    'resolutionExcludedCount',g.resolution_excluded_count,
    'medianResolutionMinutes',CASE WHEN g.resolution_sample_count>0
      THEN round(g.median_resolution_minutes::numeric,2) ELSE NULL END,
    'p90ResolutionMinutes',CASE WHEN g.resolution_sample_count>0
      THEN round(g.p90_resolution_minutes::numeric,2) ELSE NULL END,
    'sourceLinkedTaskCount',g.source_linked_count,
    'idempotencyKeyCount',g.idempotency_key_count,
    'traceableTaskCount',g.traceable_count,
    'idempotencyKeyCoveragePercent',CASE WHEN g.source_linked_count>0
      THEN round(g.idempotency_key_count*100.0/g.source_linked_count,2) ELSE NULL END,
    'traceabilityCoveragePercent',CASE WHEN g.source_linked_count>0
      THEN round(g.traceable_count*100.0/g.source_linked_count,2) ELSE NULL END
  ) ORDER BY g.task_role,g.task_type),'[]'::jsonb)
  INTO v_groups
  FROM grouped g;

  -- This is a count of audit-observed reopens only. Some source-triggered task upserts
  -- reopen a task without writing this event, so this count is not a full-population metric.
  SELECT settings.coverage_started_at INTO v_audit_started_at
  FROM public.operational_task_audit_settings settings
  WHERE settings.singleton IS TRUE;
  IF v_audit_started_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='task audit coverage baseline is unavailable';
  END IF;

  WITH visible_tasks AS MATERIALIZED (
    SELECT t.id
    FROM public.ai_tasks t
    WHERE t.organization_id=v_org
      AND t.task_role=ANY(v_visible_roles)
      AND public.can_view_operational_task_role(t.task_role)
  ),
  status_events AS MATERIALIZED (
    SELECT a.entity_id,a.created_at,
      a.old_value->>'status' AS old_status,
      a.new_value->>'status' AS new_status
    FROM public.audit_logs a
    JOIN visible_tasks t ON t.id=a.entity_id
    WHERE a.organization_id=v_org
      AND a.entity_type='ai_task'
      AND a.action='operational_task.status_changed'
      AND a.created_at>=v_audit_started_at
  ),
  first_completions AS (
    SELECT e.entity_id,min(e.created_at) AS first_completed_at
    FROM status_events e
    WHERE e.new_status='completed'
    GROUP BY e.entity_id
  ),
  reopen_events AS (
    SELECT e.entity_id,e.created_at
    FROM status_events e
    JOIN first_completions first_done ON first_done.entity_id=e.entity_id
    WHERE e.old_status='completed'
      AND e.new_status IN ('pending','in_progress')
      AND e.created_at>first_done.first_completed_at
  ),
  reopened_tasks AS (
    SELECT e.entity_id,count(*) AS reopen_event_count
    FROM reopen_events e
    GROUP BY e.entity_id
  )
  SELECT
    (SELECT count(*) FROM first_completions),
    (SELECT count(*) FROM reopen_events),
    (SELECT count(*) FROM reopened_tasks)
  INTO v_first_completed_task_count,v_reopen_event_count,v_reopened_task_count;

  RETURN jsonb_build_object(
    'status',CASE WHEN v_visible_task_count=0 THEN 'EMPTY' ELSE 'READY' END,
    'asOf',v_as_of,
    'scope',jsonb_build_object(
      'visibleRoles',to_jsonb(v_visible_roles),
      'completePopulation',true,
      'visibleTaskCount',v_visible_task_count
    ),
    'coverage',jsonb_build_object(
      'sourceLinkedTaskCount',v_source_linked_count,
      'idempotencyKeyCount',v_idempotency_key_count,
      'traceableTaskCount',v_traceable_count,
      'idempotencyKeyCoveragePercent',CASE WHEN v_source_linked_count>0
        THEN round(v_idempotency_key_count*100.0/v_source_linked_count,2) ELSE NULL END,
      'traceabilityCoveragePercent',CASE WHEN v_source_linked_count>0
        THEN round(v_traceable_count*100.0/v_source_linked_count,2) ELSE NULL END
    ),
    'resolution',jsonb_build_object(
      'completedTaskCount',v_completed_count,
      'sampleCount',v_resolution_sample_count,
      'excludedCount',v_resolution_excluded_count
    ),
    'audit',jsonb_build_object(
      'reopenEventCount',v_reopen_event_count,
      'reopenedTaskCount',v_reopened_task_count,
      'firstCompletedTaskCount',v_first_completed_task_count,
      'windowStartedAt',v_audit_started_at,
      'completeness','WINDOW_COMPLETE',
      'reasonCode','COMPLETE_SINCE_AUDIT_ACTIVATION',
      'reopenRatePercent',CASE WHEN v_first_completed_task_count>0
        THEN round(v_reopened_task_count*100.0/v_first_completed_task_count,2) ELSE NULL END
    ),
    'groups',v_groups,
    'unavailableMetrics',jsonb_build_array(
      'DUPLICATE_REPLAY_RATE',
      'ACTIONABILITY_RATE',
      'FALSE_ALARM_RATE',
      'REPEATED_CAUSE_RATE',
      'WAITING_ON_OTHER_PARTY',
      'IMPROVEMENT_OUTCOMES',
      'PRINT_SUCCESS_RATE',
      'EMPLOYEE_COMPARISON'
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_task_performance_scorecard() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_task_performance_scorecard() TO authenticated;
COMMENT ON FUNCTION public.fetch_task_performance_scorecard() IS
  'Tenant-scoped task scorecard. Reopen rate and denominator are complete only for transitions captured after the immutable audit activation baseline; pre-baseline history is not reconstructed.';

-- SOURCE: 20261106081000_operational_task_audit_payload_and_boundary.sql
LOCK TABLE public.ai_tasks IN SHARE ROW EXCLUSIVE MODE;
CREATE OR REPLACE FUNCTION public.audit_operational_task_status_transition()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_candidate_actor uuid:=public.current_profile_id();
  v_actor uuid;
BEGIN
  IF OLD.status IS NOT DISTINCT FROM NEW.status THEN
    RETURN NEW;
  END IF;
  IF NEW.organization_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT p.id INTO v_actor
  FROM public.profiles p
  WHERE p.id=v_candidate_actor
    AND p.organization_id=NEW.organization_id
    AND p.is_active
    AND (auth.uid() IS NULL OR p.auth_user_id=auth.uid());

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  )
  VALUES(
    NEW.organization_id,
    v_actor,
    'operational_task.status_changed',
    'ai_task',
    NEW.id,
    pg_catalog.jsonb_build_object(
      'status',OLD.status,
      'manager_cancellation',OLD.task_payload->'manager_cancellation'
    ),
    pg_catalog.jsonb_build_object(
      'status',NEW.status,
      'assigned_to',NEW.assigned_to,
      'resolution_note',NEW.resolution_note,
      'manager_cancellation',NEW.task_payload->'manager_cancellation',
      'manager_cancellation_cleared',OLD.status='cancelled' AND NEW.status='pending',
      'actor_kind',CASE WHEN v_actor IS NULL THEN 'SYSTEM_OR_UNRESOLVED' ELSE 'USER' END
    ),
    pg_catalog.clock_timestamp()
  );

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.audit_operational_task_status_transition() FROM PUBLIC,anon,authenticated;
UPDATE public.operational_task_audit_settings
SET coverage_started_at=pg_catalog.clock_timestamp()
WHERE singleton IS TRUE;
DO $block$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.operational_task_audit_settings WHERE singleton IS TRUE
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='task audit baseline singleton is missing';
  END IF;
END
$block$;
COMMENT ON FUNCTION public.audit_operational_task_status_transition() IS
  'Append one tenant-scoped operational_task.status_changed event for each real ai_tasks status transition. Preserves assignment, resolution-note and manager-cancellation metadata. The installed baseline marks the complete observation window; pre-baseline history is excluded.';

-- SOURCE: 20261106082000_customer_order_pricing_preview_promotion_snapshots.sql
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
  v_original_unit_price numeric(15,2);
  v_unit_price numeric(15,2);
  v_discount_per_unit numeric(15,2) := 0;
  v_discount_amount numeric(15,2) := 0;
  v_line_total numeric(15,2);
  v_total numeric(15,2) := 0;
  v_discount_total numeric(15,2) := 0;
  v_promotion record;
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

    v_original_unit_price := public.customer_product_unit_price(v_item.product_id, v_org, v_tier, v_item.quantity);
    SELECT * INTO v_promotion
      FROM public.resolve_active_promotion_price(v_item.product_id, v_org, v_original_unit_price);
    v_unit_price := v_promotion.net_unit_price;
    v_discount_per_unit := coalesce(v_promotion.discount_per_unit, 0)::numeric(15,2);
    v_discount_amount := pg_catalog.round(v_discount_per_unit * v_item.quantity, 2);
    v_line_total := pg_catalog.round(v_unit_price * v_item.quantity, 2);
    v_items := v_items || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'product_id', v_item.product_id,
      'name', v_product.name,
      'item_code', v_product.item_code,
      'unit', v_product.unit,
      'quantity', v_item.quantity,
      'original_unit_price', v_original_unit_price,
      'discount_per_unit', v_discount_per_unit,
      'discount_amount', v_discount_amount,
      'promotion_title', v_promotion.promotion_title,
      'unit_price', v_unit_price,
      'line_total', v_line_total
    ));
    v_total := v_total + v_line_total;
    v_discount_total := v_discount_total + v_discount_amount;
    v_count := v_count + 1;
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'visible', true,
    'surface', p_surface,
    'items', v_items,
    'item_count', v_count,
    'currency', 'YER',
    'total_amount', v_total,
    'discount_total', v_discount_total,
    'promotion_pricing_version', 1,
    'customer_tier_visible', v_show_tier,
    'customer_tier_label', CASE WHEN v_show_tier THEN v_tier_label ELSE NULL END
  );
END
$function$;
REVOKE ALL ON FUNCTION public.preview_customer_order_pricing(jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.preview_customer_order_pricing(jsonb, text) TO authenticated;
COMMENT ON FUNCTION public.preview_customer_order_pricing(jsonb, text) IS
  'Tenant-scoped customer price preview. Applies the same active promotion and cost-floor resolver as order creation, returns immutable-preview discount fields only when the matching surface price policy allows monetary display, and retains company-member revocation locking.';
NOTIFY pgrst, 'reload schema';
