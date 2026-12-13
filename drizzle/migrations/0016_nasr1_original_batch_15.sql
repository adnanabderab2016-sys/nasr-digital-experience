-- SOURCE: 20261117250000_finance_bank_match_exact_retry.sql
CREATE OR REPLACE FUNCTION public.match_finance_bank_statement_line(
  p_statement_id uuid,
  p_statement_line_id uuid,
  p_journal_entry_id uuid,
  p_journal_line_number integer
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_statement public.finance_bank_statements%ROWTYPE;
  v_line public.finance_bank_statement_lines%ROWTYPE;
  v_account_id uuid;
  v_debit numeric(18,2);
  v_credit numeric(18,2);
  v_entry_date date;
  v_status text;
  v_line_count integer;
  v_debit_total numeric(18,2);
  v_credit_total numeric(18,2);
  v_match public.finance_bank_statement_line_matches%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to match a bank statement line';
  END IF;

  SELECT s.* INTO v_statement
  FROM public.finance_bank_statements s
  WHERE s.id=p_statement_id AND s.organization_id=v_org
  FOR UPDATE;
  SELECT l.* INTO v_line
  FROM public.finance_bank_statement_lines l
  WHERE l.id=p_statement_line_id AND l.organization_id=v_org AND l.statement_id=p_statement_id
  FOR UPDATE;
  IF v_statement.id IS NULL OR v_line.id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='bank statement line is not available in this organization';
  END IF;

  -- Serialize all attempts to consume the same posted ledger line, including attempts
  -- arriving from different statements or browser sessions.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      'finance-bank-match:'||v_org::text||':'||p_journal_entry_id::text||':'||p_journal_line_number::text,
      0
    )
  );

  -- A lost response followed by the exact same command returns the committed match.
  -- No audit or match row is inserted on this path, even after the statement is closed.
  SELECT m.* INTO v_match
  FROM public.finance_bank_statement_line_matches m
  WHERE m.organization_id=v_org AND m.statement_line_id=v_line.id
  FOR UPDATE;
  IF FOUND THEN
    IF v_match.journal_entry_id=p_journal_entry_id
       AND v_match.journal_line_number=p_journal_line_number THEN
      RETURN jsonb_build_object('match_id',v_match.id,'matched',true,'replayed',true);
    END IF;
    RAISE EXCEPTION USING ERRCODE='23505',
      MESSAGE='bank statement line is already matched to a different ledger line';
  END IF;

  IF EXISTS(
    SELECT 1 FROM public.finance_bank_statement_voids v
    WHERE v.organization_id=v_org AND v.statement_id=v_statement.id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='voided bank statement is closed';
  END IF;
  IF EXISTS(
    SELECT 1 FROM public.finance_bank_statement_reconciliation_runs r
    WHERE r.organization_id=v_org AND r.statement_id=v_statement.id AND r.outcome='VERIFIED'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='verified bank statement is immutable and closed';
  END IF;

  SELECT m.accounting_account_id INTO v_account_id
  FROM public.purchase_supplier_payment_settlement_accounts m
  WHERE m.id=v_statement.settlement_account_mapping_id
    AND m.organization_id=v_org AND m.is_active;
  SELECT l.debit,l.credit,e.entry_date,e.status
    INTO v_debit,v_credit,v_entry_date,v_status
  FROM public.accounting_journal_lines l
  JOIN public.accounting_journal_entries e
    ON e.id=l.journal_entry_id AND e.organization_id=l.organization_id
  WHERE l.organization_id=v_org AND l.journal_entry_id=p_journal_entry_id
    AND l.line_number=p_journal_line_number AND l.account_id=v_account_id;
  IF NOT FOUND OR v_status<>'posted'
     OR v_entry_date NOT BETWEEN v_statement.period_from AND v_statement.period_to
     OR NOT (
       (v_line.signed_amount>0 AND v_debit=v_line.signed_amount AND v_credit=0)
       OR
       (v_line.signed_amount<0 AND v_credit=abs(v_line.signed_amount) AND v_debit=0)
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='bank statement line must match one same-account posted GL line for the exact signed amount and period';
  END IF;

  SELECT count(*)::integer,coalesce(sum(l.debit),0)::numeric(18,2),
         coalesce(sum(l.credit),0)::numeric(18,2)
    INTO v_line_count,v_debit_total,v_credit_total
  FROM public.accounting_journal_lines l
  WHERE l.organization_id=v_org AND l.journal_entry_id=p_journal_entry_id;
  IF v_line_count<2 OR v_debit_total<>v_credit_total THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='matched general-ledger journal is not balanced';
  END IF;

  IF EXISTS(
    SELECT 1
    FROM public.finance_bank_statement_line_matches prior_match
    JOIN public.finance_bank_statement_lines prior_line
      ON prior_line.organization_id=prior_match.organization_id
     AND prior_line.id=prior_match.statement_line_id
    JOIN public.finance_bank_statements prior_statement
      ON prior_statement.organization_id=prior_line.organization_id
     AND prior_statement.id=prior_line.statement_id
    WHERE prior_match.organization_id=v_org
      AND prior_match.journal_entry_id=p_journal_entry_id
      AND prior_match.journal_line_number=p_journal_line_number
      AND prior_line.id<>v_line.id
      AND NOT EXISTS(
        SELECT 1 FROM public.finance_bank_statement_voids v
        WHERE v.organization_id=prior_statement.organization_id
          AND v.statement_id=prior_statement.id
      )
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',
      MESSAGE='posted general-ledger line is already matched to an active bank statement';
  END IF;

  INSERT INTO public.finance_bank_statement_line_matches(
    organization_id,statement_line_id,journal_entry_id,journal_line_number,matched_by_profile_id
  ) VALUES(v_org,v_line.id,p_journal_entry_id,p_journal_line_number,v_actor)
  RETURNING * INTO v_match;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES(
    v_org,v_actor,'finance.bank_statement_line_matched',
    'finance_bank_statement_line_match',v_match.id,'{}'::jsonb,
    jsonb_build_object(
      'statement_id',v_statement.id,'statement_line_id',v_line.id,
      'journal_entry_id',p_journal_entry_id,
      'journal_line_number',p_journal_line_number,
      'signed_amount',v_line.signed_amount
    )
  );
  RETURN jsonb_build_object('match_id',v_match.id,'matched',true,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.match_finance_bank_statement_line(uuid,uuid,uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.match_finance_bank_statement_line(uuid,uuid,uuid,integer) TO authenticated;
COMMENT ON FUNCTION public.match_finance_bank_statement_line(uuid,uuid,uuid,integer) IS
  'Matches one tenant-scoped bank statement line to one posted general-ledger line. Exact retries replay the original match without duplicate match or audit rows; advisory locking prevents one GL line being consumed by concurrent matches.';

-- SOURCE: 20261118000000_repair_executive_analytics_rpc_schema_drift.sql
CREATE OR REPLACE FUNCTION public.fetch_product_performance_growth_aggregate(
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
  v_org uuid:=public.current_organization_id();
  v_now timestamptz:=pg_catalog.clock_timestamp();
  v_as_of timestamptz:=coalesce(p_as_of,pg_catalog.clock_timestamp());
  v_as_of_date date;
  v_current_from date;
  v_baseline_from date;
  v_current_period jsonb;
  v_baseline_period jsonb;
  v_total_count integer:=0;
  v_returned_count integer:=0;
  v_uncomparable_unit_count integer:=0;
  v_rows jsonb:='[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.is_staff()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.organization_id=v_org
          AND p.auth_user_id=auth.uid() AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization staff permission required for product performance analytics';
  END IF;

  IF p_period_days NOT IN (30,60,90,180,365) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='product performance period must be 30, 60, 90, 180 or 365 days';
  END IF;

  IF v_as_of IS NULL OR v_as_of>v_now+interval '5 minutes'
     OR v_as_of<v_now-interval '5 minutes' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='product performance as-of time must represent the current snapshot';
  END IF;

  v_as_of_date:=(v_as_of AT TIME ZONE 'UTC')::date;
  v_current_from:=v_as_of_date-(p_period_days-1);
  v_baseline_from:=v_current_from-p_period_days;
  v_current_period:=pg_catalog.jsonb_build_object(
    'from',v_current_from::text,'to',v_as_of_date::text
  );
  v_baseline_period:=pg_catalog.jsonb_build_object(
    'from',v_baseline_from::text,'to',(v_current_from-1)::text
  );

  WITH product_unit_facts AS (
    SELECT
      p.id AS product_id,
      p.name AS product_name,
      pg_catalog.btrim(p.unit) AS product_unit,
      pg_catalog.btrim(oi.unit_snapshot) AS order_unit,
      coalesce(
        pg_catalog.sum(oi.quantity) FILTER (
          WHERE o.created_at >= (v_current_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
            AND o.created_at<=v_as_of
        ),0
      )::numeric AS current_quantity,
      coalesce(
        pg_catalog.count(DISTINCT o.id) FILTER (
          WHERE o.created_at >= (v_current_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
            AND o.created_at<=v_as_of
        ),0
      )::integer AS current_order_count,
      coalesce(
        pg_catalog.sum(oi.quantity) FILTER (
          WHERE o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < (v_current_from::timestamp AT TIME ZONE 'UTC')
        ),0
      )::numeric AS baseline_quantity,
      coalesce(
        pg_catalog.count(DISTINCT o.id) FILTER (
          WHERE o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
            AND o.created_at < (v_current_from::timestamp AT TIME ZONE 'UTC')
        ),0
      )::integer AS baseline_order_count
    FROM public.order_items oi
    JOIN public.orders o
      ON o.id=oi.order_id
     AND o.organization_id=v_org
     AND o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
     AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
     AND o.created_at<=v_as_of
     AND o.status IN ('confirmed','processing','shipped','delivered')
    JOIN public.products p
      ON p.id=oi.product_id
     AND p.organization_id=v_org
     AND p.status='active'
    WHERE oi.product_id IS NOT NULL
      AND oi.quantity>0
      AND pg_catalog.char_length(pg_catalog.btrim(coalesce(oi.unit_snapshot,''))) BETWEEN 1 AND 80
    GROUP BY p.id,p.name,p.unit,pg_catalog.btrim(oi.unit_snapshot)
  ),
  product_unit_counts AS (
    SELECT f.product_id,pg_catalog.count(*)::integer AS unit_variant_count
      FROM product_unit_facts f
     GROUP BY f.product_id
  ),
  eligible AS (
    SELECT f.*,
           u.unit_variant_count,
           (u.unit_variant_count=1 AND f.product_unit=f.order_unit) AS unit_comparable,
           'product-performance:'||f.product_id::text||':'||
             pg_catalog.md5(f.order_unit) AS evidence_id
      FROM product_unit_facts f
      JOIN product_unit_counts u ON u.product_id=f.product_id
  )
  SELECT
    pg_catalog.count(*)::integer,
    coalesce(pg_catalog.count(*) FILTER (WHERE NOT e.unit_comparable),0)::integer
    INTO v_total_count,v_uncomparable_unit_count
    FROM eligible e;

  WITH product_unit_facts AS (
    SELECT
      p.id AS product_id,
      p.name AS product_name,
      pg_catalog.btrim(p.unit) AS product_unit,
      pg_catalog.btrim(oi.unit_snapshot) AS order_unit,
      coalesce(pg_catalog.sum(oi.quantity) FILTER (
        WHERE o.created_at >= (v_current_from::timestamp AT TIME ZONE 'UTC')
          AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
          AND o.created_at<=v_as_of
      ),0)::numeric AS current_quantity,
      coalesce(pg_catalog.count(DISTINCT o.id) FILTER (
        WHERE o.created_at >= (v_current_from::timestamp AT TIME ZONE 'UTC')
          AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
          AND o.created_at<=v_as_of
      ),0)::integer AS current_order_count,
      coalesce(pg_catalog.sum(oi.quantity) FILTER (
        WHERE o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
          AND o.created_at < (v_current_from::timestamp AT TIME ZONE 'UTC')
      ),0)::numeric AS baseline_quantity,
      coalesce(pg_catalog.count(DISTINCT o.id) FILTER (
        WHERE o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
          AND o.created_at < (v_current_from::timestamp AT TIME ZONE 'UTC')
      ),0)::integer AS baseline_order_count
    FROM public.order_items oi
    JOIN public.orders o
      ON o.id=oi.order_id AND o.organization_id=v_org
     AND o.created_at >= (v_baseline_from::timestamp AT TIME ZONE 'UTC')
     AND o.created_at < ((v_as_of_date+1)::timestamp AT TIME ZONE 'UTC')
     AND o.created_at<=v_as_of
     AND o.status IN ('confirmed','processing','shipped','delivered')
    JOIN public.products p
      ON p.id=oi.product_id AND p.organization_id=v_org AND p.status='active'
    WHERE oi.product_id IS NOT NULL AND oi.quantity>0
      AND pg_catalog.char_length(pg_catalog.btrim(coalesce(oi.unit_snapshot,''))) BETWEEN 1 AND 80
    GROUP BY p.id,p.name,p.unit,pg_catalog.btrim(oi.unit_snapshot)
  ),
  product_unit_counts AS (
    SELECT f.product_id,pg_catalog.count(*)::integer AS unit_variant_count
      FROM product_unit_facts f GROUP BY f.product_id
  ),
  eligible AS (
    SELECT f.*,
           u.unit_variant_count,
           (u.unit_variant_count=1 AND f.product_unit=f.order_unit) AS unit_comparable,
           'product-performance:'||f.product_id::text||':'||
             pg_catalog.md5(f.order_unit) AS evidence_id
      FROM product_unit_facts f
      JOIN product_unit_counts u ON u.product_id=f.product_id
  )
  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'evidenceId',e.evidence_id,
      'productRef',e.product_id::text,
      'productLabel',e.product_name,
      'unitOfMeasure',e.order_unit,
      'unitComparable',e.unit_comparable,
      'currentQuantity',e.current_quantity,
      'currentOrderCount',e.current_order_count,
      'baselineQuantity',e.baseline_quantity,
      'baselineOrderCount',e.baseline_order_count
    )
    ORDER BY (e.current_order_count+e.baseline_order_count) DESC,e.product_id,e.order_unit
  ),'[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT * FROM eligible
     ORDER BY (current_order_count+baseline_order_count) DESC,product_id,order_unit
     LIMIT 2000
  ) e;

  v_returned_count:=jsonb_array_length(v_rows);

  RETURN pg_catalog.jsonb_build_object(
    'asOf',v_as_of,
    'period',v_current_period,
    'baselinePeriod',v_baseline_period,
    'status',CASE WHEN v_total_count=0 THEN 'EMPTY'
                  WHEN v_total_count<=2000 AND v_uncomparable_unit_count=0 THEN 'VERIFIED'
                  ELSE 'PARTIAL' END,
    'totalCount',v_total_count,
    'returnedCount',v_returned_count,
    'uncomparableUnitCount',v_uncomparable_unit_count,
    'completePopulation',(v_total_count<=2000 AND v_uncomparable_unit_count=0),
    'products',v_rows,
    'sourceTables',pg_catalog.jsonb_build_array('orders','order_items','products'),
    'sideEffects','NONE'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_product_performance_growth_aggregate(integer,timestamptz)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_product_performance_growth_aggregate(integer,timestamptz)
  TO authenticated;
COMMENT ON FUNCTION public.fetch_product_performance_growth_aggregate(integer,timestamptz) IS
  'Read-only same-tenant product order-quantity performance for equal-length UTC current/baseline periods. Reads the persisted order_items.unit_snapshot contract; no customer, price or order-level data is returned.';
CREATE OR REPLACE FUNCTION public.fetch_executive_receivable_customer_aging()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_now timestamptz := pg_catalog.transaction_timestamp();
  v_today date;
  v_items jsonb := '[]'::jsonb;
  v_total_groups integer := 0;
  v_unresolved integer := 0;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for customer receivable ageing';
  END IF;
  v_today := (v_now AT TIME ZONE 'UTC')::date;

  SELECT pg_catalog.count(*)::integer INTO v_unresolved
    FROM public.customer_invoices i
    LEFT JOIN public.customers c
      ON c.id=i.customer_id AND c.organization_id=i.organization_id
   WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid') AND i.issued_at<=v_now
     AND i.total_amount>coalesce((
       SELECT pg_catalog.sum(p.amount) FROM public.customer_payments p
        WHERE p.organization_id=v_org AND p.invoice_id=i.id AND p.paid_at<=v_now
     ),0)
     AND (pg_catalog.upper(coalesce(i.currency,'')) !~ '^[A-Z]{3}$'
       OR nullif(pg_catalog.btrim(coalesce(coalesce(nullif(pg_catalog.btrim(c.business_name),''),nullif(pg_catalog.btrim(c.contact_name),'')),'')),'') IS NULL OR i.due_at IS NULL);

  WITH paid AS (
    SELECT p.invoice_id,pg_catalog.sum(p.amount)::numeric(18,2) AS paid_amount,
           pg_catalog.array_agg('customer-payment:'||p.id::text ORDER BY p.paid_at,p.id) AS payment_evidence
      FROM public.customer_payments p
     WHERE p.organization_id=v_org AND p.paid_at<=v_now
     GROUP BY p.invoice_id
  ),
  balances AS (
    SELECT i.id,nullif(pg_catalog.btrim(coalesce(coalesce(nullif(pg_catalog.btrim(c.business_name),''),nullif(pg_catalog.btrim(c.contact_name),'')),'')),'') AS customer_name,
           pg_catalog.upper(coalesce(i.currency,'')) AS currency,i.due_at,
           greatest(i.total_amount-coalesce(p.paid_amount,0),0)::numeric(18,2) AS outstanding,
           coalesce(p.paid_amount,0)::numeric(18,2) AS paid_amount,
           coalesce(p.payment_evidence,ARRAY[]::text[]) AS payment_evidence,
           CASE
             WHEN i.due_at IS NULL THEN 'UNKNOWN_DUE_DATE'
             WHEN (i.due_at AT TIME ZONE 'UTC')::date>=v_today THEN 'NOT_DUE'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=30 THEN 'OVERDUE_1_30'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=60 THEN 'OVERDUE_31_60'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=90 THEN 'OVERDUE_61_90'
             ELSE 'OVERDUE_90_PLUS'
           END AS aging_bucket,
           CASE WHEN i.due_at IS NULL THEN NULL ELSE greatest(v_today-(i.due_at AT TIME ZONE 'UTC')::date,0) END AS age_days
      FROM public.customer_invoices i LEFT JOIN paid p ON p.invoice_id=i.id
      LEFT JOIN public.customers c ON c.id=i.customer_id AND c.organization_id=i.organization_id
     WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid')
       AND i.issued_at<=v_now AND i.total_amount>coalesce(p.paid_amount,0)
  ),
  valid_balances AS (SELECT * FROM balances WHERE currency ~ '^[A-Z]{3}$'),
  bucket_totals AS (
    SELECT b.customer_name,b.currency,b.aging_bucket,
           pg_catalog.count(*)::integer AS invoice_count,
           pg_catalog.sum(b.outstanding)::numeric(18,2) AS amount,
           pg_catalog.count(*) FILTER(WHERE b.paid_amount>0)::integer AS partially_paid_count,
           max(b.age_days)::integer AS oldest_age_days,
           (pg_catalog.array_agg('customer-invoice:'||b.id::text ORDER BY b.id))[1:25] AS invoice_evidence,
           coalesce((
             SELECT (pg_catalog.array_agg(DISTINCT x.evidence_id ORDER BY x.evidence_id))[1:25]
               FROM valid_balances vb
               CROSS JOIN LATERAL pg_catalog.unnest(vb.payment_evidence) AS x(evidence_id)
              WHERE vb.customer_name IS NOT DISTINCT FROM b.customer_name
                AND vb.currency=b.currency AND vb.aging_bucket=b.aging_bucket
           ),ARRAY[]::text[]) AS payment_evidence
      FROM valid_balances b GROUP BY b.customer_name,b.currency,b.aging_bucket
  ),
  customer_totals AS (
    SELECT b.customer_name,b.currency,pg_catalog.sum(b.amount)::numeric(18,2) AS total_outstanding,
           coalesce(pg_catalog.sum(b.amount) FILTER(WHERE b.aging_bucket LIKE 'OVERDUE_%'),0)::numeric(18,2) AS overdue_amount,
           pg_catalog.sum(b.invoice_count)::integer AS invoice_count,
           pg_catalog.sum(b.partially_paid_count)::integer AS partially_paid_count,
           max(b.oldest_age_days)::integer AS oldest_age_days,
           pg_catalog.bool_or(b.aging_bucket='UNKNOWN_DUE_DATE') AS has_unknown_due_date
      FROM bucket_totals b GROUP BY b.customer_name,b.currency
  )
  SELECT pg_catalog.count(*)::integer INTO v_total_groups FROM customer_totals;

  WITH paid AS (
    SELECT p.invoice_id,pg_catalog.sum(p.amount)::numeric(18,2) AS paid_amount,
           pg_catalog.array_agg('customer-payment:'||p.id::text ORDER BY p.paid_at,p.id) AS payment_evidence
      FROM public.customer_payments p
     WHERE p.organization_id=v_org AND p.paid_at<=v_now GROUP BY p.invoice_id
  ),
  balances AS (
    SELECT i.id,nullif(pg_catalog.btrim(coalesce(coalesce(nullif(pg_catalog.btrim(c.business_name),''),nullif(pg_catalog.btrim(c.contact_name),'')),'')),'') AS customer_name,
           pg_catalog.upper(coalesce(i.currency,'')) AS currency,i.due_at,
           greatest(i.total_amount-coalesce(p.paid_amount,0),0)::numeric(18,2) AS outstanding,
           coalesce(p.paid_amount,0)::numeric(18,2) AS paid_amount,
           coalesce(p.payment_evidence,ARRAY[]::text[]) AS payment_evidence,
           CASE
             WHEN i.due_at IS NULL THEN 'UNKNOWN_DUE_DATE'
             WHEN (i.due_at AT TIME ZONE 'UTC')::date>=v_today THEN 'NOT_DUE'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=30 THEN 'OVERDUE_1_30'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=60 THEN 'OVERDUE_31_60'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=90 THEN 'OVERDUE_61_90'
             ELSE 'OVERDUE_90_PLUS'
           END AS aging_bucket,
           CASE WHEN i.due_at IS NULL THEN NULL ELSE greatest(v_today-(i.due_at AT TIME ZONE 'UTC')::date,0) END AS age_days
      FROM public.customer_invoices i LEFT JOIN paid p ON p.invoice_id=i.id
      LEFT JOIN public.customers c ON c.id=i.customer_id AND c.organization_id=i.organization_id
     WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid')
       AND i.issued_at<=v_now AND i.total_amount>coalesce(p.paid_amount,0)
  ),
  valid_balances AS (SELECT * FROM balances WHERE currency ~ '^[A-Z]{3}$'),
  bucket_totals AS (
    SELECT b.customer_name,b.currency,b.aging_bucket,
           pg_catalog.count(*)::integer AS invoice_count,pg_catalog.sum(b.outstanding)::numeric(18,2) AS amount,
           pg_catalog.count(*) FILTER(WHERE b.paid_amount>0)::integer AS partially_paid_count,
           max(b.age_days)::integer AS oldest_age_days,
           (pg_catalog.array_agg('customer-invoice:'||b.id::text ORDER BY b.id))[1:25] AS invoice_evidence,
           coalesce((
             SELECT (pg_catalog.array_agg(DISTINCT x.evidence_id ORDER BY x.evidence_id))[1:25]
               FROM valid_balances vb
               CROSS JOIN LATERAL pg_catalog.unnest(vb.payment_evidence) AS x(evidence_id)
              WHERE vb.customer_name IS NOT DISTINCT FROM b.customer_name
                AND vb.currency=b.currency AND vb.aging_bucket=b.aging_bucket
           ),ARRAY[]::text[]) AS payment_evidence
      FROM valid_balances b GROUP BY b.customer_name,b.currency,b.aging_bucket
  ),
  customer_totals AS (
    SELECT b.customer_name,b.currency,pg_catalog.sum(b.amount)::numeric(18,2) AS total_outstanding,
           coalesce(pg_catalog.sum(b.amount) FILTER(WHERE b.aging_bucket LIKE 'OVERDUE_%'),0)::numeric(18,2) AS overdue_amount,
           pg_catalog.sum(b.invoice_count)::integer AS invoice_count,
           pg_catalog.sum(b.partially_paid_count)::integer AS partially_paid_count,
           max(b.oldest_age_days)::integer AS oldest_age_days,
           pg_catalog.bool_or(b.aging_bucket='UNKNOWN_DUE_DATE') AS has_unknown_due_date
      FROM bucket_totals b GROUP BY b.customer_name,b.currency
  )
  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'customerName',coalesce(t.customer_name,'عميل غير محدد'),
      'customerNameStatus',CASE WHEN t.customer_name IS NULL THEN 'NEEDS_REVIEW' ELSE 'VERIFIED' END,
      'currency',t.currency,'totalOutstanding',t.total_outstanding::text,
      'overdueAmount',t.overdue_amount::text,'invoiceCount',t.invoice_count,
      'partiallyPaidCount',t.partially_paid_count,'oldestAgeDays',t.oldest_age_days,
      'status',CASE WHEN t.customer_name IS NULL OR t.has_unknown_due_date THEN 'NEEDS_REVIEW' ELSE 'VERIFIED' END,
      'agingBuckets',(
        SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
          'bucket',b.aging_bucket,'amount',b.amount::text,'invoiceCount',b.invoice_count,
          'partiallyPaidCount',b.partially_paid_count,'oldestAgeDays',b.oldest_age_days,
          'evidenceIds',to_jsonb(b.invoice_evidence||b.payment_evidence)
        ) ORDER BY CASE b.aging_bucket
          WHEN 'NOT_DUE' THEN 0 WHEN 'OVERDUE_1_30' THEN 1 WHEN 'OVERDUE_31_60' THEN 2
          WHEN 'OVERDUE_61_90' THEN 3 WHEN 'OVERDUE_90_PLUS' THEN 4 ELSE 5 END),'[]'::jsonb)
          FROM bucket_totals b WHERE b.customer_name IS NOT DISTINCT FROM t.customer_name AND b.currency=t.currency
      ),
      'asOf',v_now,'formulaId','receivables.customer-invoice-aging','formulaVersion','1.0.0',
      'calculatedAt',v_now,
      'warnings',CASE WHEN t.customer_name IS NULL THEN pg_catalog.jsonb_build_array('اسم العميل غير مثبت في مستند الفاتورة.')
        WHEN t.has_unknown_due_date THEN pg_catalog.jsonb_build_array('توجد فواتير مفتوحة بلا تاريخ استحقاق؛ عُرضت ضمن غير محدد.')
        ELSE '[]'::jsonb END
    ) ORDER BY t.currency,coalesce(t.overdue_amount,0) DESC,coalesce(t.customer_name,'')
  ),'[]'::jsonb) INTO v_items
    FROM (SELECT * FROM customer_totals
          ORDER BY currency,coalesce(overdue_amount,0) DESC,coalesce(customer_name,'')
          LIMIT 2000) t;

  RETURN pg_catalog.jsonb_build_object(
    'status',CASE WHEN v_unresolved>0 OR v_total_groups>2000 THEN 'PARTIAL' ELSE 'VERIFIED' END,
    'asOf',v_now,'totalGroups',v_total_groups,'returnedGroups',pg_catalog.jsonb_array_length(v_items),
    'unresolvedRows',v_unresolved,'complete',v_unresolved=0 AND v_total_groups<=2000,
    'formulaId','receivables.customer-invoice-aging','formulaVersion','1.0.0',
    'items',v_items,
    'warnings',CASE WHEN v_unresolved>0 OR v_total_groups>2000
      THEN pg_catalog.jsonb_build_array('توجد ذمم غير مكتملة أو تجاوز عدد مجموعات العملاء الحد المعروض؛ التغطية جزئية.')
      ELSE '[]'::jsonb END
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_executive_receivable_customer_aging()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_executive_receivable_customer_aging()
  TO authenticated;
COMMENT ON FUNCTION public.fetch_executive_receivable_customer_aging() IS
  'Read-only same-tenant customer receivable ageing. Customer display names are resolved through customer_invoices.customer_id joined to customers on both id and organization_id; invoice amounts and payment evidence remain source-backed.';
NOTIFY pgrst, 'reload schema';

-- SOURCE: 20261120050000_customer_shopping_lists.sql
CREATE TABLE IF NOT EXISTS public.customer_shopping_lists (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  owner_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  name text NOT NULL CHECK (name = pg_catalog.btrim(name) AND pg_catalog.char_length(name) BETWEEN 2 AND 100),
  category text NOT NULL DEFAULT 'custom'
    CHECK (category IN ('ramadan','monthly_sales','warehouse','quick_order','custom')),
  is_draft boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','archived')),
  recurrence text NOT NULL DEFAULT 'none' CHECK (recurrence IN ('none','weekly','monthly')),
  next_run_on date,
  timezone text NOT NULL DEFAULT 'Asia/Aden' CHECK (timezone = 'Asia/Aden'),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CHECK (
    (recurrence = 'none' AND next_run_on IS NULL)
    OR (recurrence IN ('weekly','monthly') AND next_run_on IS NOT NULL AND is_draft = false AND status = 'active')
  ),
  UNIQUE (id, organization_id, customer_id)
);
GRANT ALL ON TABLE public."customer_shopping_lists" TO service_role;
CREATE INDEX IF NOT EXISTS customer_shopping_lists_owner_updated_idx
  ON public.customer_shopping_lists(organization_id, customer_id, owner_profile_id, updated_at DESC);
CREATE INDEX IF NOT EXISTS customer_shopping_lists_recurrence_due_idx
  ON public.customer_shopping_lists(organization_id, next_run_on)
  WHERE recurrence <> 'none' AND status = 'active' AND is_draft = false;
CREATE TABLE IF NOT EXISTS public.customer_shopping_list_items (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  list_id uuid NOT NULL,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  quantity integer NOT NULL CHECK (quantity BETWEEN 1 AND 10000),
  unit_name text NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(unit_name)) BETWEEN 1 AND 40),
  base_units_per_unit integer NOT NULL CHECK (base_units_per_unit BETWEEN 1 AND 1000000),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  FOREIGN KEY (list_id, organization_id, customer_id)
    REFERENCES public.customer_shopping_lists(id, organization_id, customer_id) ON DELETE CASCADE,
  UNIQUE (list_id, product_id),
  CHECK (quantity::bigint * base_units_per_unit::bigint BETWEEN 1 AND 10000)
);
GRANT ALL ON TABLE public."customer_shopping_list_items" TO service_role;
CREATE INDEX IF NOT EXISTS customer_shopping_list_items_scope_idx
  ON public.customer_shopping_list_items(organization_id, customer_id, list_id);
CREATE TABLE IF NOT EXISTS public.customer_shopping_list_shares (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  list_id uuid NOT NULL,
  member_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  access_level text NOT NULL CHECK (access_level IN ('view','edit')),
  shared_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  FOREIGN KEY (list_id, organization_id, customer_id)
    REFERENCES public.customer_shopping_lists(id, organization_id, customer_id) ON DELETE CASCADE,
  UNIQUE (list_id, member_profile_id)
);
GRANT ALL ON TABLE public."customer_shopping_list_shares" TO service_role;
CREATE INDEX IF NOT EXISTS customer_shopping_list_shares_member_idx
  ON public.customer_shopping_list_shares(organization_id, customer_id, member_profile_id);
CREATE TABLE IF NOT EXISTS public.customer_shopping_list_runs (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  list_id uuid NOT NULL,
  due_on date,
  status text NOT NULL DEFAULT 'review_required'
    CHECK (status IN ('review_required','cart_loaded','cancelled')),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  cart_loaded_at timestamptz,
  FOREIGN KEY (list_id, organization_id, customer_id)
    REFERENCES public.customer_shopping_lists(id, organization_id, customer_id) ON DELETE CASCADE
);
GRANT ALL ON TABLE public."customer_shopping_list_runs" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS customer_shopping_list_runs_schedule_once_idx
  ON public.customer_shopping_list_runs(list_id, due_on) WHERE due_on IS NOT NULL;
CREATE INDEX IF NOT EXISTS customer_shopping_list_runs_review_idx
  ON public.customer_shopping_list_runs(organization_id, customer_id, status, created_at DESC);
CREATE TABLE IF NOT EXISTS public.customer_shopping_list_run_items (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  run_id uuid NOT NULL REFERENCES public.customer_shopping_list_runs(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  product_name_snapshot text NOT NULL,
  item_code_snapshot text NOT NULL,
  base_unit_snapshot text NOT NULL,
  quantity integer NOT NULL CHECK (quantity BETWEEN 1 AND 10000),
  unit_name text NOT NULL CHECK (pg_catalog.char_length(pg_catalog.btrim(unit_name)) BETWEEN 1 AND 40),
  base_units_per_unit integer NOT NULL CHECK (base_units_per_unit BETWEEN 1 AND 1000000),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  UNIQUE (run_id, product_id),
  CHECK (quantity::bigint * base_units_per_unit::bigint BETWEEN 1 AND 10000)
);
GRANT ALL ON TABLE public."customer_shopping_list_run_items" TO service_role;
CREATE INDEX IF NOT EXISTS customer_shopping_list_run_items_scope_idx
  ON public.customer_shopping_list_run_items(organization_id, customer_id, run_id);
ALTER TABLE public.customer_shopping_lists ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_shopping_list_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_shopping_list_shares ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_shopping_list_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_shopping_list_run_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE
  public.customer_shopping_lists,
  public.customer_shopping_list_items,
  public.customer_shopping_list_shares,
  public.customer_shopping_list_runs,
  public.customer_shopping_list_run_items
FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE
  public.customer_shopping_lists,
  public.customer_shopping_list_items,
  public.customer_shopping_list_shares,
  public.customer_shopping_list_runs,
  public.customer_shopping_list_run_items
TO service_role;
CREATE OR REPLACE FUNCTION public.customer_shopping_list_can_access(
  p_list_id uuid,
  p_require_edit boolean DEFAULT false
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR v_customer IS NULL THEN
    RETURN false;
  END IF;
  RETURN EXISTS (
    SELECT 1
      FROM public.customer_shopping_lists AS l
      JOIN public.customers AS c
        ON c.id = l.customer_id
       AND c.organization_id = l.organization_id
     WHERE l.id = p_list_id
       AND l.organization_id = v_org
       AND l.customer_id = v_customer
       AND l.status = 'active'
       AND (
         l.owner_profile_id = v_profile
         OR l.created_by_profile_id = v_profile
         OR EXISTS (
           SELECT 1
             FROM public.customer_shopping_list_shares AS s
             JOIN public.customer_company_memberships AS m
               ON m.profile_id = s.member_profile_id
              AND m.customer_id = s.customer_id
              AND m.organization_id = s.organization_id
              AND m.status = 'active'
            WHERE s.list_id = l.id
              AND s.organization_id = v_org
              AND s.customer_id = v_customer
              AND s.member_profile_id = v_profile
              AND (NOT p_require_edit OR s.access_level = 'edit')
         )
       )
       AND (NOT p_require_edit OR public.current_customer_can('reorder.manage'))
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.customer_shopping_list_can_access(uuid,boolean) FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.materialize_due_customer_shopping_list_runs()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
  v_locked_customer uuid;
  v_list record;
  v_due date;
  v_next date;
  v_run_id uuid;
  v_created integer := 0;
  v_local_today date := (pg_catalog.now() AT TIME ZONE 'Asia/Aden')::date;
  v_iteration integer;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR NOT public.current_customer_can('reorder.manage') THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active customer buyer or owner permission is required to materialize recurring shopping lists';
  END IF;

  SELECT c.id INTO v_locked_customer
    FROM public.customers AS c
   WHERE c.id = v_customer AND c.organization_id = v_org
   FOR SHARE;
  IF v_locked_customer IS NULL OR public.current_customer_id() IS DISTINCT FROM v_customer
     OR NOT public.current_customer_can('reorder.manage') THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'company membership is no longer active for recurring shopping lists';
  END IF;

  FOR v_list IN
    SELECT l.*
      FROM public.customer_shopping_lists AS l
     WHERE l.organization_id = v_org
       AND l.customer_id = v_customer
       AND l.status = 'active'
       AND l.is_draft = false
       AND l.recurrence IN ('weekly','monthly')
       AND l.next_run_on <= v_local_today
     ORDER BY l.next_run_on, l.id
     FOR UPDATE SKIP LOCKED
     LIMIT 100
  LOOP
    v_due := v_list.next_run_on;
    FOR v_iteration IN 1..12 LOOP
      EXIT WHEN v_due IS NULL OR v_due > v_local_today;
      v_run_id := NULL;
      INSERT INTO public.customer_shopping_list_runs(
        organization_id, customer_id, list_id, due_on, status, created_by_profile_id
      )
      VALUES (v_org, v_customer, v_list.id, v_due, 'review_required', v_profile)
      ON CONFLICT (list_id, due_on) WHERE due_on IS NOT NULL DO NOTHING
      RETURNING id INTO v_run_id;

      IF v_run_id IS NOT NULL THEN
        INSERT INTO public.customer_shopping_list_run_items(
          organization_id, customer_id, run_id, product_id,
          product_name_snapshot, item_code_snapshot, base_unit_snapshot,
          quantity, unit_name, base_units_per_unit
        )
        SELECT v_org, v_customer, v_run_id, i.product_id,
               p.name, p.item_code, p.unit,
               i.quantity, i.unit_name, i.base_units_per_unit
          FROM public.customer_shopping_list_items AS i
          JOIN public.products AS p
            ON p.id = i.product_id
           AND p.organization_id = v_org
         WHERE i.list_id = v_list.id
         ORDER BY i.product_id;
        INSERT INTO public.audit_logs(
          organization_id, actor_id, action, entity_type, entity_id, new_value
        ) VALUES (
          v_org, v_profile, 'customer.shopping_list.recurrence_due',
          'customer_shopping_list_run', v_run_id,
          pg_catalog.jsonb_build_object('list_id',v_list.id,'due_on',v_due,'recurrence',v_list.recurrence)
        );
        v_created := v_created + 1;
      END IF;

      v_next := CASE v_list.recurrence
        WHEN 'weekly' THEN v_due + 7
        WHEN 'monthly' THEN (v_due + interval '1 month')::date
        ELSE NULL
      END;
      v_due := v_next;
    END LOOP;

    UPDATE public.customer_shopping_lists
       SET next_run_on = v_due, updated_at = pg_catalog.now()
     WHERE id = v_list.id AND organization_id = v_org;
  END LOOP;

  RETURN pg_catalog.jsonb_build_object('created_runs',v_created,'local_date',v_local_today);
END;
$function$;
REVOKE ALL ON FUNCTION public.materialize_due_customer_shopping_list_runs() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.materialize_due_customer_shopping_list_runs() TO authenticated;
CREATE OR REPLACE FUNCTION public.list_customer_shopping_lists()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
  v_locked_customer uuid;
  v_lists jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id = v_profile AND p.auth_user_id = auth.uid()
          AND p.is_active AND p.organization_id = v_org
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active customer profile required to read shopping lists';
  END IF;

  SELECT c.id INTO v_locked_customer
    FROM public.customers AS c
   WHERE c.id = v_customer AND c.organization_id = v_org
   FOR SHARE;
  IF v_locked_customer IS NULL OR public.current_customer_id() IS DISTINCT FROM v_customer THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'company membership is no longer active for shopping lists';
  END IF;

  IF public.current_customer_can('reorder.manage') THEN
    PERFORM public.materialize_due_customer_shopping_list_runs();
  END IF;

  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id', l.id,
      'name', l.name,
      'category', l.category,
      'is_draft', l.is_draft,
      'status', l.status,
      'recurrence', l.recurrence,
      'next_run_on', l.next_run_on,
      'timezone', l.timezone,
      'created_at', l.created_at,
      'updated_at', l.updated_at,
      'created_by_profile_id', l.created_by_profile_id,
      'can_edit', public.customer_shopping_list_can_access(l.id,true),
      'items', (
        SELECT coalesce(pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'product_id', i.product_id,
            'product_name', p.name,
            'item_code', p.item_code,
            'base_unit', p.unit,
            'quantity', i.quantity,
            'unit_name', i.unit_name,
            'base_units_per_unit', i.base_units_per_unit
          ) ORDER BY p.name, i.product_id
        ), '[]'::jsonb)
          FROM public.customer_shopping_list_items AS i
          JOIN public.products AS p ON p.id = i.product_id AND p.organization_id = v_org
         WHERE i.list_id = l.id
      ),
      'shares', CASE WHEN l.owner_profile_id = v_profile THEN (
        SELECT coalesce(pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object(
            'member_profile_id', s.member_profile_id,
            'access_level', s.access_level,
            'updated_at', s.updated_at
          ) ORDER BY s.updated_at DESC
        ), '[]'::jsonb)
          FROM public.customer_shopping_list_shares AS s
          JOIN public.customer_company_memberships AS m
            ON m.profile_id = s.member_profile_id
           AND m.customer_id = s.customer_id
           AND m.organization_id = s.organization_id
           AND m.status = 'active'
         WHERE s.list_id = l.id
      ) ELSE '[]'::jsonb END,
      'runs', (
        SELECT coalesce(pg_catalog.jsonb_agg(
          pg_catalog.jsonb_build_object('id', r.id,'due_on',r.due_on,'status',r.status,'created_at',r.created_at)
          ORDER BY r.created_at DESC
        ), '[]'::jsonb)
          FROM public.customer_shopping_list_runs AS r
         WHERE r.list_id = l.id AND r.status = 'review_required'
      )
    ) ORDER BY l.updated_at DESC, l.id
  ), '[]'::jsonb)
    INTO v_lists
    FROM public.customer_shopping_lists AS l
   WHERE l.organization_id = v_org
     AND l.customer_id = v_customer
     AND l.status = 'active'
     AND (
       l.owner_profile_id = v_profile
       OR l.created_by_profile_id = v_profile
       OR EXISTS (
         SELECT 1 FROM public.customer_shopping_list_shares s
         JOIN public.customer_company_memberships m
           ON m.profile_id = s.member_profile_id
          AND m.customer_id = s.customer_id
          AND m.organization_id = s.organization_id
          AND m.status = 'active'
         WHERE s.list_id = l.id AND s.member_profile_id = v_profile
       )
       OR EXISTS (
         SELECT 1 FROM public.customers c
          WHERE c.id = v_customer AND c.profile_id = v_profile
       )
     );

  RETURN coalesce(v_lists, '[]'::jsonb);
END;
$function$;
REVOKE ALL ON FUNCTION public.list_customer_shopping_lists() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_customer_shopping_lists() TO authenticated;
CREATE OR REPLACE FUNCTION public.save_customer_shopping_list(
  p_list_id uuid,
  p_name text,
  p_category text,
  p_is_draft boolean,
  p_recurrence text,
  p_next_run_on date,
  p_items jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
  v_owner uuid;
  v_locked_customer uuid;
  v_list_id uuid;
  v_line jsonb;
  v_product_id uuid;
  v_quantity integer;
  v_unit_name text;
  v_factor integer;
  v_base_quantity bigint;
  v_product record;
  v_seen uuid[] := ARRAY[]::uuid[];
  v_items jsonb := '[]'::jsonb;
  v_recurrence text := coalesce(p_recurrence,'none');
  v_category text := coalesce(p_category,'custom');
  v_name text := pg_catalog.btrim(coalesce(p_name,''));
  v_audit_action text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR NOT public.current_customer_can('reorder.manage')
     OR p_is_draft IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active customer buyer or owner permission is required to save shopping lists';
  END IF;
  IF pg_catalog.char_length(v_name) < 2 OR pg_catalog.char_length(v_name) > 100
     OR v_category NOT IN ('ramadan','monthly_sales','warehouse','quick_order','custom')
     OR v_recurrence NOT IN ('none','weekly','monthly')
     OR p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_items) < 1 OR pg_catalog.jsonb_array_length(p_items) > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'shopping list name, type, recurrence or item count is invalid';
  END IF;
  IF p_is_draft OR v_recurrence = 'none' THEN
    v_recurrence := 'none';
    p_next_run_on := NULL;
  ELSIF p_next_run_on IS NULL OR p_next_run_on < (pg_catalog.now() AT TIME ZONE 'Asia/Aden')::date THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'recurring shopping list requires a current or future local due date';
  END IF;

  SELECT c.id, c.profile_id INTO v_locked_customer, v_owner
    FROM public.customers AS c
   WHERE c.id = v_customer AND c.organization_id = v_org
   FOR SHARE;
  IF v_locked_customer IS NULL OR public.current_customer_id() IS DISTINCT FROM v_customer
     OR NOT public.current_customer_can('reorder.manage') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'company membership is no longer active for shopping list changes';
  END IF;

  IF p_list_id IS NULL THEN
    INSERT INTO public.customer_shopping_lists(
      organization_id, customer_id, owner_profile_id, created_by_profile_id,
      name, category, is_draft, recurrence, next_run_on
    ) VALUES (
      v_org, v_customer, v_owner, v_profile, v_name, v_category,
      p_is_draft, v_recurrence, p_next_run_on
    ) RETURNING id INTO v_list_id;
    v_audit_action := 'customer.shopping_list.created';
  ELSE
    IF NOT public.customer_shopping_list_can_access(p_list_id,true) THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'shopping list edit permission is required';
    END IF;
    UPDATE public.customer_shopping_lists
       SET name = v_name, category = v_category, is_draft = p_is_draft,
           recurrence = v_recurrence, next_run_on = p_next_run_on,
           updated_at = pg_catalog.now()
     WHERE id = p_list_id AND organization_id = v_org AND customer_id = v_customer
     RETURNING id INTO v_list_id;
    IF v_list_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'shopping list was not found';
    END IF;
    v_audit_action := 'customer.shopping_list.updated';
  END IF;

  FOR v_line IN SELECT entry.value FROM pg_catalog.jsonb_array_elements(p_items) AS entry(value)
  LOOP
    IF pg_catalog.jsonb_typeof(v_line) IS DISTINCT FROM 'object'
       OR (v_line - ARRAY['product_id','quantity','unit_name','base_units_per_unit']::text[]) <> '{}'::jsonb
       OR NOT (v_line ? 'product_id') OR NOT (v_line ? 'quantity')
       OR NOT (v_line ? 'unit_name') OR NOT (v_line ? 'base_units_per_unit') THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'shopping list line must contain only product_id, quantity, unit_name and base_units_per_unit';
    END IF;
    BEGIN
      v_product_id := (v_line->>'product_id')::uuid;
      IF (v_line->>'quantity') !~ '^[0-9]{1,5}$'
         OR (v_line->>'base_units_per_unit') !~ '^[0-9]{1,7}$' THEN
        RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'shopping list quantity or unit factor is malformed';
      END IF;
      v_quantity := (v_line->>'quantity')::integer;
      v_factor := (v_line->>'base_units_per_unit')::integer;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'shopping list product, quantity or unit factor is malformed';
    END;
    v_unit_name := pg_catalog.btrim(coalesce(v_line->>'unit_name',''));
    v_base_quantity := v_quantity::bigint * v_factor::bigint;
    IF v_product_id IS NULL OR v_quantity < 1 OR v_quantity > 10000
       OR v_factor < 1 OR v_factor > 1000000 OR v_base_quantity < 1 OR v_base_quantity > 10000
       OR v_unit_name = '' OR pg_catalog.char_length(v_unit_name) > 40
       OR v_product_id = ANY(v_seen) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'shopping list quantity, unit or product identity is invalid';
    END IF;
    v_seen := pg_catalog.array_append(v_seen, v_product_id);

    SELECT p.id, p.unit, p.name, p.item_code, p.status, p.organization_id
      INTO v_product
      FROM public.products AS p
     WHERE p.id = v_product_id AND p.organization_id = v_org
     FOR SHARE;
    IF NOT FOUND OR v_product.status <> 'active' THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'a selected product is inactive or outside the current company catalog';
    END IF;

    IF NOT (
      (v_unit_name = v_product.unit AND v_factor = 1)
      OR EXISTS (
        SELECT 1 FROM public.product_unit_conversions AS u
         WHERE u.organization_id = v_org
           AND u.product_id = v_product_id
           AND u.unit_name = v_unit_name
           AND u.base_units_per_unit = v_factor
      )
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'selected unit conversion changed; reload the product units before saving';
    END IF;
    PERFORM public.assert_product_order_quantity(v_product_id, v_org, v_base_quantity::numeric);
    v_items := v_items || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'product_id',v_product_id,'quantity',v_quantity,'unit_name',v_unit_name,'base_units_per_unit',v_factor
    ));
  END LOOP;

  DELETE FROM public.customer_shopping_list_items
   WHERE list_id = v_list_id AND organization_id = v_org AND customer_id = v_customer;
  INSERT INTO public.customer_shopping_list_items(
    organization_id,customer_id,list_id,product_id,quantity,unit_name,base_units_per_unit
  )
  SELECT v_org,v_customer,v_list_id,
         (item->>'product_id')::uuid,(item->>'quantity')::integer,
         item->>'unit_name',(item->>'base_units_per_unit')::integer
    FROM pg_catalog.jsonb_array_elements(v_items) AS item;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,new_value
  ) VALUES (
    v_org,v_profile,v_audit_action,'customer_shopping_list',v_list_id,
    pg_catalog.jsonb_build_object('name',v_name,'category',v_category,'is_draft',p_is_draft,
      'recurrence',v_recurrence,'next_run_on',p_next_run_on,'item_count',pg_catalog.jsonb_array_length(v_items))
  );

  RETURN v_list_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.save_customer_shopping_list(uuid,text,text,boolean,text,date,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_customer_shopping_list(uuid,text,text,boolean,text,date,jsonb) TO authenticated;
CREATE OR REPLACE FUNCTION public.share_customer_shopping_list(
  p_list_id uuid,
  p_member_profile_id uuid,
  p_access_level text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
  v_locked_customer uuid;
  v_owner uuid;
  v_member_role text;
  v_list_name text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR p_member_profile_id IS NULL OR p_member_profile_id = v_profile
     OR p_access_level NOT IN ('view','edit') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'valid owner, list and recipient are required to share a shopping list';
  END IF;
  SELECT c.id,c.profile_id INTO v_locked_customer,v_owner
    FROM public.customers c
   WHERE c.id = v_customer AND c.organization_id = v_org
   FOR SHARE;
  IF v_locked_customer IS NULL OR v_owner IS DISTINCT FROM v_profile
     OR public.current_customer_id() IS DISTINCT FROM v_customer THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'only the active company owner can share shopping lists';
  END IF;
  SELECT m.member_role INTO v_member_role
    FROM public.customer_company_memberships m
   WHERE m.profile_id = p_member_profile_id
     AND m.customer_id = v_customer
     AND m.organization_id = v_org
     AND m.status = 'active';
  IF v_member_role IS NULL OR (p_access_level = 'edit' AND v_member_role <> 'buyer') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'recipient must be an active company member with the required role';
  END IF;
  SELECT l.name INTO v_list_name
    FROM public.customer_shopping_lists l
   WHERE l.id = p_list_id AND l.customer_id = v_customer AND l.organization_id = v_org
     AND l.owner_profile_id = v_profile AND l.status = 'active'
   FOR UPDATE;
  IF v_list_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'only a company owner may share an owned active shopping list';
  END IF;

  INSERT INTO public.customer_shopping_list_shares(
    organization_id,customer_id,list_id,member_profile_id,access_level,shared_by_profile_id
  ) VALUES(v_org,v_customer,p_list_id,p_member_profile_id,p_access_level,v_profile)
  ON CONFLICT (list_id,member_profile_id)
  DO UPDATE SET access_level = EXCLUDED.access_level,
                shared_by_profile_id = EXCLUDED.shared_by_profile_id,
                updated_at = pg_catalog.now();

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,new_value
  ) VALUES (
    v_org,v_profile,'customer.shopping_list.shared','customer_shopping_list',p_list_id,
    pg_catalog.jsonb_build_object('member_profile_id',p_member_profile_id,'access_level',p_access_level)
  );
  RETURN true;
END;
$function$;
REVOKE ALL ON FUNCTION public.share_customer_shopping_list(uuid,uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.share_customer_shopping_list(uuid,uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.remove_customer_shopping_list_share(
  p_list_id uuid,
  p_member_profile_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
  v_owner uuid;
  v_deleted integer;
BEGIN
  SELECT c.profile_id INTO v_owner
    FROM public.customers c
   WHERE c.id = v_customer AND c.organization_id = v_org
   FOR SHARE;
  IF auth.uid() IS NULL OR v_owner IS DISTINCT FROM v_profile
     OR public.current_customer_id() IS DISTINCT FROM v_customer THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'only the active company owner can remove shopping list shares';
  END IF;
  DELETE FROM public.customer_shopping_list_shares
   WHERE list_id = p_list_id
     AND member_profile_id = p_member_profile_id
     AND organization_id = v_org
     AND customer_id = v_customer;
  GET DIAGNOSTICS v_deleted = ROW_COUNT;
  IF v_deleted = 0 THEN RETURN false; END IF;
  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,new_value
  ) VALUES (
    v_org,v_profile,'customer.shopping_list.share_removed','customer_shopping_list',p_list_id,
    pg_catalog.jsonb_build_object('member_profile_id',p_member_profile_id)
  );
  RETURN true;
END;
$function$;
REVOKE ALL ON FUNCTION public.remove_customer_shopping_list_share(uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.remove_customer_shopping_list_share(uuid,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_shopping_list_run(p_list_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
  v_locked_customer uuid;
  v_run_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR NOT public.current_customer_can('orders.create')
     OR NOT public.customer_shopping_list_can_access(p_list_id,true) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active buyer permission is required to prepare a shopping list for cart review';
  END IF;
  SELECT c.id INTO v_locked_customer
    FROM public.customers c
   WHERE c.id = v_customer AND c.organization_id = v_org
   FOR SHARE;
  IF v_locked_customer IS NULL OR public.current_customer_id() IS DISTINCT FROM v_customer
     OR NOT public.current_customer_can('orders.create')
     OR NOT public.customer_shopping_list_can_access(p_list_id,true) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'company membership is no longer active for shopping list review';
  END IF;

  INSERT INTO public.customer_shopping_list_runs(
    organization_id,customer_id,list_id,due_on,status,created_by_profile_id
  ) VALUES(v_org,v_customer,p_list_id,NULL,'review_required',v_profile)
  RETURNING id INTO v_run_id;

  INSERT INTO public.customer_shopping_list_run_items(
    organization_id,customer_id,run_id,product_id,
    product_name_snapshot,item_code_snapshot,base_unit_snapshot,
    quantity,unit_name,base_units_per_unit
  )
  SELECT v_org,v_customer,v_run_id,i.product_id,p.name,p.item_code,p.unit,
         i.quantity,i.unit_name,i.base_units_per_unit
    FROM public.customer_shopping_list_items i
    JOIN public.products p ON p.id = i.product_id AND p.organization_id = v_org
   WHERE i.list_id = p_list_id
   ORDER BY p.name,i.product_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'shopping list has no active product lines to review';
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,new_value
  ) VALUES (
    v_org,v_profile,'customer.shopping_list.review_requested',
    'customer_shopping_list_run',v_run_id,
    pg_catalog.jsonb_build_object('list_id',p_list_id,'source','manual')
  );
  RETURN v_run_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.create_customer_shopping_list_run(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_customer_shopping_list_run(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.review_customer_shopping_list_run(p_run_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
  v_run record;
  v_items jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR NOT public.current_customer_can('catalog.read') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active customer catalog access is required to review shopping lists';
  END IF;
  SELECT r.id,r.list_id,r.due_on,r.status,l.name
    INTO v_run
    FROM public.customer_shopping_list_runs r
    JOIN public.customer_shopping_lists l ON l.id = r.list_id
   WHERE r.id = p_run_id AND r.organization_id = v_org AND r.customer_id = v_customer
     AND (l.owner_profile_id = v_profile OR l.created_by_profile_id = v_profile
       OR EXISTS (
         SELECT 1 FROM public.customer_shopping_list_shares s
         JOIN public.customer_company_memberships m
           ON m.profile_id=s.member_profile_id AND m.customer_id=s.customer_id
          AND m.organization_id=s.organization_id AND m.status='active'
         WHERE s.list_id=l.id AND s.member_profile_id=v_profile
       )
       OR EXISTS(SELECT 1 FROM public.customers c WHERE c.id=v_customer AND c.profile_id=v_profile));
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'shopping list run is outside the active customer scope';
  END IF;

  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'product_id',i.product_id,'product_name',i.product_name_snapshot,
      'item_code',i.item_code_snapshot,'base_unit',i.base_unit_snapshot,
      'quantity',i.quantity,'unit_name',i.unit_name,
      'base_units_per_unit',i.base_units_per_unit
    ) ORDER BY i.product_name_snapshot,i.product_id
  ),'[]'::jsonb)
    INTO v_items
    FROM public.customer_shopping_list_run_items i
   WHERE i.run_id = p_run_id AND i.organization_id=v_org AND i.customer_id=v_customer;

  RETURN pg_catalog.jsonb_build_object(
    'id',v_run.id,'list_id',v_run.list_id,'list_name',v_run.name,
    'due_on',v_run.due_on,'status',v_run.status,'items',v_items
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.review_customer_shopping_list_run(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.review_customer_shopping_list_run(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.apply_customer_shopping_list_run_to_cart(p_run_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer uuid := public.current_customer_id();
  v_locked_customer uuid;
  v_warehouse uuid;
  v_run record;
  v_context jsonb;
  v_cart jsonb;
  v_combined jsonb;
  v_pricing jsonb;
  v_line record;
  v_available numeric;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_org IS NULL OR v_customer IS NULL
     OR NOT public.current_customer_can('orders.create') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active buyer permission is required to load a reviewed shopping list into the cart';
  END IF;
  SELECT c.id INTO v_locked_customer
    FROM public.customers c
   WHERE c.id=v_customer AND c.organization_id=v_org
   FOR SHARE;
  IF v_locked_customer IS NULL OR public.current_customer_id() IS DISTINCT FROM v_customer
     OR NOT public.current_customer_can('orders.create') THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'company membership is no longer active for cart loading';
  END IF;

  SELECT r.id,r.list_id,r.status,l.status AS list_status
    INTO v_run
    FROM public.customer_shopping_list_runs r
    JOIN public.customer_shopping_lists l ON l.id=r.list_id
   WHERE r.id=p_run_id AND r.organization_id=v_org AND r.customer_id=v_customer
     AND (l.owner_profile_id=v_profile OR l.created_by_profile_id=v_profile
       OR EXISTS(SELECT 1 FROM public.customer_shopping_list_shares s
         JOIN public.customer_company_memberships m ON m.profile_id=s.member_profile_id
          AND m.customer_id=s.customer_id AND m.organization_id=s.organization_id AND m.status='active'
         WHERE s.list_id=l.id AND s.member_profile_id=v_profile AND s.access_level='edit')
       OR EXISTS(SELECT 1 FROM public.customers c WHERE c.id=v_customer AND c.profile_id=v_profile))
   FOR UPDATE OF r;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'shopping list run was not found in the current company scope';
  END IF;
  IF v_run.status <> 'review_required' OR v_run.list_status <> 'active' THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'shopping list run was already loaded, cancelled or is no longer available';
  END IF;

  v_context := public.get_current_tenant_context();
  v_warehouse := NULLIF(v_context->>'warehouse_id','')::uuid;
  IF v_warehouse IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'current warehouse is not configured; stock availability cannot be verified';
  END IF;

  -- Serialize unit/product edits and existing cart syncs for the duration of this transaction.
  PERFORM 1
    FROM public.products p
    JOIN public.customer_shopping_list_run_items i
      ON i.product_id=p.id AND i.organization_id=p.organization_id
   WHERE i.run_id=p_run_id AND i.customer_id=v_customer
   ORDER BY p.id
   FOR SHARE OF p;
  PERFORM 1
    FROM public.product_unit_conversions u
    JOIN public.customer_shopping_list_run_items i
      ON i.product_id=u.product_id AND i.organization_id=u.organization_id
     AND i.unit_name=u.unit_name AND i.base_units_per_unit=u.base_units_per_unit
   WHERE i.run_id=p_run_id AND i.customer_id=v_customer
   ORDER BY u.product_id
   FOR SHARE OF u;

  IF EXISTS (
    SELECT 1
      FROM public.customer_shopping_list_run_items i
      JOIN public.products p ON p.id=i.product_id AND p.organization_id=v_org
     WHERE i.run_id=p_run_id
       AND NOT (
         (i.unit_name=p.unit AND i.base_units_per_unit=1)
         OR EXISTS (
           SELECT 1 FROM public.product_unit_conversions u
            WHERE u.organization_id=v_org
              AND u.product_id=i.product_id
              AND u.unit_name=i.unit_name
              AND u.base_units_per_unit=i.base_units_per_unit
         )
       )
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='one or more saved package conversions changed since this list was prepared; update the list before loading it';
  END IF;

  -- Create-or-lock the profile cart before reading it. The same partial unique key
  -- serializes the first concurrent cart creation as well as subsequent cart syncs.
  INSERT INTO public.customer_carts(organization_id,profile_id,status)
  VALUES(v_org,v_profile,'active')
  ON CONFLICT (organization_id,profile_id) WHERE status='active' DO NOTHING;
  PERFORM 1
    FROM public.customer_carts c
   WHERE c.organization_id=v_org AND c.profile_id=v_profile AND c.status='active'
   FOR UPDATE;
  v_cart := public.get_customer_cart();
  WITH requested AS (
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           (entry.value->>'quantity')::integer AS quantity
      FROM pg_catalog.jsonb_array_elements(coalesce(v_cart->'items','[]'::jsonb)) AS entry(value)
    UNION ALL
    SELECT i.product_id, i.quantity * i.base_units_per_unit
      FROM public.customer_shopping_list_run_items i
     WHERE i.run_id=p_run_id AND i.organization_id=v_org AND i.customer_id=v_customer
  ),
  combined AS (
    SELECT product_id, pg_catalog.sum(quantity)::integer AS quantity
      FROM requested GROUP BY product_id
  )
  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object('product_id',product_id,'quantity',quantity)
    ORDER BY product_id
  ),'[]'::jsonb)
    INTO v_combined
    FROM combined;

  IF pg_catalog.jsonb_array_length(v_combined)=0 OR pg_catalog.jsonb_array_length(v_combined)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='combined cart must contain between 1 and 100 unique product lines';
  END IF;

  FOR v_line IN
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           (entry.value->>'quantity')::integer AS quantity
      FROM pg_catalog.jsonb_array_elements(v_combined) AS entry(value)
  LOOP
    IF v_line.quantity < 1 OR v_line.quantity > 10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='combined cart quantity is outside the supported range';
    END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.products p
       WHERE p.id=v_line.product_id AND p.organization_id=v_org AND p.status='active'
    ) THEN
      RAISE EXCEPTION USING ERRCODE='P0002',
        MESSAGE='one or more reviewed products are no longer active in the company catalog; cart was not changed';
    END IF;
    PERFORM public.assert_product_order_quantity(v_line.product_id,v_org,v_line.quantity::numeric);
    SELECT ib.quantity_available INTO v_available
      FROM public.inventory_balances ib
      JOIN public.warehouses w ON w.id=ib.warehouse_id
       AND w.organization_id=v_org AND w.is_active=true
     WHERE ib.product_id=v_line.product_id AND ib.warehouse_id=v_warehouse
     FOR SHARE OF ib;
    IF NOT FOUND OR v_available IS NULL OR v_available < v_line.quantity THEN
      RAISE EXCEPTION USING ERRCODE='P0002',
        MESSAGE='stock is missing or insufficient for one or more products; cart was not changed';
    END IF;
  END LOOP;

  v_pricing := public.preview_customer_order_pricing(v_combined,'cart');
  v_cart := public.sync_customer_cart(v_combined);
  UPDATE public.customer_shopping_list_runs
     SET status='cart_loaded',cart_loaded_at=pg_catalog.now()
   WHERE id=p_run_id AND organization_id=v_org AND customer_id=v_customer
     AND status='review_required';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='shopping list run was applied concurrently; reload the cart';
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,new_value
  ) VALUES (
    v_org,v_profile,'customer.shopping_list.run_loaded_to_cart',
    'customer_shopping_list_run',p_run_id,
    pg_catalog.jsonb_build_object('list_id',v_run.list_id,'line_count',pg_catalog.jsonb_array_length(v_combined))
  );

  RETURN pg_catalog.jsonb_build_object(
    'status','cart_loaded','cart',v_cart,'pricing',v_pricing,
    'requires_checkout_confirmation',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.apply_customer_shopping_list_run_to_cart(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.apply_customer_shopping_list_run_to_cart(uuid) TO authenticated;
COMMENT ON TABLE public.customer_shopping_lists IS
  'Tenant/customer-scoped saved shopping lists. Prices and inventory are not stored; all list edits use guarded RPCs.';
COMMENT ON TABLE public.customer_shopping_list_shares IS
  'Company member list shares; reads re-check active membership and share permission at each RPC call.';
COMMENT ON TABLE public.customer_shopping_list_runs IS
  'Recurring and manual shopping-list review snapshots. A run never creates an order; one atomic RPC can load it into the current cart exactly once after fresh stock and price validation.';
COMMENT ON FUNCTION public.materialize_due_customer_shopping_list_runs() IS
  'Materializes each due weekly/monthly period at most once on the next authorized owner/buyer list read; if the due date passes while nobody opens the list, the next access materializes every missed period up to the bounded catch-up limit. This is review-only lazy evaluation, not a background cron job; it stores no prices and never submits an order, checks out a cart, or posts inventory/finance.';
COMMENT ON FUNCTION public.save_customer_shopping_list(uuid,text,text,boolean,text,date,jsonb) IS
  'Validates active company scope, unique product ids, exact catalog unit-conversion factors and server-side order quantity policies before replacing list rows. The client supplies no price, inventory balance, discount or order status.';
COMMENT ON FUNCTION public.apply_customer_shopping_list_run_to_cart(uuid) IS
  'Atomically rechecks active membership, list run state, exact unit conversions, order quantities, selected-warehouse availability and current server price preview, then syncs cart and marks the run loaded. Never places an order or posts finance/inventory movements.';

-- SOURCE: 20261120060000_customer_shopping_lists_background_scheduler.sql
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;
GRANT USAGE ON SCHEMA cron TO postgres;
GRANT EXECUTE ON FUNCTION cron.schedule(text,text,text) TO postgres;
GRANT EXECUTE ON FUNCTION cron.unschedule(bigint) TO postgres;
CREATE TABLE IF NOT EXISTS public.customer_shopping_list_scheduler_state (
  singleton_id boolean PRIMARY KEY DEFAULT true CHECK (singleton_id = true),
  last_organization_id uuid,
  last_customer_id uuid,
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CHECK ((last_organization_id IS NULL) = (last_customer_id IS NULL))
);
GRANT ALL ON TABLE public."customer_shopping_list_scheduler_state" TO service_role;
ALTER TABLE public.customer_shopping_list_scheduler_state OWNER TO postgres;
REVOKE ALL ON TABLE public.customer_shopping_list_scheduler_state FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT,INSERT,UPDATE,DELETE ON TABLE public.customer_shopping_list_scheduler_state TO postgres;
INSERT INTO public.customer_shopping_list_scheduler_state(singleton_id)
VALUES(true) ON CONFLICT(singleton_id) DO NOTHING;
CREATE OR REPLACE FUNCTION public.run_due_customer_shopping_list_scheduler()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_customer record;
  v_result jsonb;
  v_processed integer := 0;
  v_created integer := 0;
  v_today date := (pg_catalog.now() AT TIME ZONE 'Asia/Aden')::date;
  v_start_organization uuid;
  v_start_customer uuid;
  v_last_organization uuid;
  v_last_customer uuid;
  v_previous_profile text := pg_catalog.current_setting('app.profile_id',true);
  v_previous_organization text := pg_catalog.current_setting('app.organization_id',true);
  v_previous_subject text := pg_catalog.current_setting('request.jwt.claim.sub',true);
BEGIN
  IF session_user <> 'postgres' THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='recurring shopping-list scheduler is restricted to the postgres cron session';
  END IF;

  -- Serialize cron invocations and rotate the starting tenant after each bounded batch.
  INSERT INTO public.customer_shopping_list_scheduler_state(singleton_id)
  VALUES(true) ON CONFLICT(singleton_id) DO NOTHING;
  SELECT last_organization_id,last_customer_id
    INTO v_start_organization,v_start_customer
    FROM public.customer_shopping_list_scheduler_state
   WHERE singleton_id=true
   FOR UPDATE;
  v_last_organization:=v_start_organization;
  v_last_customer:=v_start_customer;

  FOR v_customer IN
    WITH due_customers AS (
      SELECT DISTINCT l.organization_id,l.customer_id,c.profile_id,p.auth_user_id
        FROM public.customer_shopping_lists AS l
        JOIN public.customers AS c
          ON c.id=l.customer_id
         AND c.organization_id=l.organization_id
         AND c.status='approved'
        JOIN public.profiles AS p
          ON p.id=c.profile_id
         AND p.organization_id=l.organization_id
         AND p.is_active=true
         AND p.auth_user_id IS NOT NULL
       WHERE l.status='active'
         AND l.is_draft=false
         AND l.recurrence IN ('weekly','monthly')
         AND l.next_run_on<=v_today
    )
    SELECT *
      FROM due_customers
     ORDER BY
       CASE
         WHEN v_start_organization IS NULL
           OR (organization_id,customer_id) > (v_start_organization,v_start_customer)
         THEN 0 ELSE 1
       END,
       organization_id,customer_id
     LIMIT 100
  LOOP
    -- Advance the cursor even when a former owner no longer has reorder.manage;
    -- a blocked tenant must not starve other companies in later batches.
    v_last_organization:=v_customer.organization_id;
    v_last_customer:=v_customer.customer_id;

    -- Reuse the verified company-owner identity; the delegated materializer rechecks
    -- active membership, organization, customer and reorder.manage capability.
    PERFORM pg_catalog.set_config('app.profile_id',v_customer.profile_id::text,true);
    PERFORM pg_catalog.set_config('app.organization_id',v_customer.organization_id::text,true);
    PERFORM pg_catalog.set_config('request.jwt.claim.sub',v_customer.auth_user_id::text,true);

    IF public.current_customer_id() IS DISTINCT FROM v_customer.customer_id
       OR NOT public.current_customer_can('reorder.manage') THEN
      CONTINUE;
    END IF;

    v_result := public.materialize_due_customer_shopping_list_runs();
    v_created := v_created + COALESCE((v_result->>'created_runs')::integer,0);
    v_processed := v_processed + 1;
  END LOOP;

  UPDATE public.customer_shopping_list_scheduler_state
     SET last_organization_id=v_last_organization,
         last_customer_id=v_last_customer,
         updated_at=pg_catalog.now()
   WHERE singleton_id=true;

  PERFORM pg_catalog.set_config('app.profile_id',COALESCE(v_previous_profile,''),true);
  PERFORM pg_catalog.set_config('app.organization_id',COALESCE(v_previous_organization,''),true);
  PERFORM pg_catalog.set_config('request.jwt.claim.sub',COALESCE(v_previous_subject,''),true);

  RETURN pg_catalog.jsonb_build_object(
    'processed_customers',v_processed,
    'created_runs',v_created,
    'local_date',v_today,
    'batch_limit',100
  );
END
$function$;
ALTER FUNCTION public.run_due_customer_shopping_list_scheduler() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.run_due_customer_shopping_list_scheduler() FROM PUBLIC,anon,authenticated,service_role;
GRANT EXECUTE ON FUNCTION public.run_due_customer_shopping_list_scheduler() TO postgres;
COMMENT ON FUNCTION public.run_due_customer_shopping_list_scheduler() IS
  'Postgres-only pg_cron worker every five minutes. Materializes due weekly/monthly review snapshots across active approved companies using each company owner identity and the existing authorization-checked materializer. A locked persistent cursor rotates 100-customer batches to prevent tenant starvation, including when an earlier tenant remains blocked or has more than 100 due lists. Never submits an order, loads a cart, reserves stock or stores prices.';

-- SOURCE: 20261120070000_storefront_product_facts_and_relations.sql
CREATE TABLE IF NOT EXISTS public.product_brands (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  name text NOT NULL CHECK (length(btrim(name)) BETWEEN 1 AND 120),
  name_en text CHECK (name_en IS NULL OR length(btrim(name_en)) <= 120),
  is_active boolean NOT NULL DEFAULT true,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, organization_id)
);
GRANT ALL ON TABLE public."product_brands" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS product_brands_org_name_uidx
  ON public.product_brands (organization_id, lower(btrim(name)));
CREATE INDEX IF NOT EXISTS product_brands_active_lookup_idx
  ON public.product_brands (organization_id, is_active, lower(name));
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS brand_id uuid;
CREATE UNIQUE INDEX IF NOT EXISTS products_id_organization_uidx
  ON public.products (id, organization_id);
DO $block$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid = 'public.products'::regclass
      AND conname = 'products_brand_organization_fk'
  ) THEN
    ALTER TABLE public.products
      ADD CONSTRAINT products_brand_organization_fk
      FOREIGN KEY (brand_id, organization_id)
      REFERENCES public.product_brands (id, organization_id)
      ON DELETE RESTRICT;
  END IF;
END
$block$;
CREATE INDEX IF NOT EXISTS products_brand_id_idx
  ON public.products (organization_id, brand_id)
  WHERE brand_id IS NOT NULL;
CREATE TABLE IF NOT EXISTS public.product_storefront_details (
  product_id uuid PRIMARY KEY,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  country_of_origin_code text,
  origin_verified_at timestamptz,
  origin_verified_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  specifications jsonb NOT NULL DEFAULT '[]'::jsonb,
  specifications_verified_at timestamptz,
  specifications_verified_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  package_size_value numeric(14,3),
  package_size_unit text,
  carton_unit_name text,
  packaging_verified_at timestamptz,
  packaging_verified_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT product_storefront_details_tenant_product_fk
    FOREIGN KEY (product_id, organization_id)
    REFERENCES public.products (id, organization_id)
    ON DELETE CASCADE,
  CONSTRAINT product_storefront_origin_code_check
    CHECK (country_of_origin_code IS NULL OR country_of_origin_code ~ '^[A-Z]{2}$'),
  CONSTRAINT product_storefront_origin_verified_check
    CHECK (origin_verified_at IS NULL OR country_of_origin_code IS NOT NULL),
  CONSTRAINT product_storefront_specs_array_check
    CHECK (pg_catalog.jsonb_typeof(specifications) = 'array'
      AND pg_catalog.jsonb_array_length(specifications) <= 50),
  CONSTRAINT product_storefront_package_pair_check
    CHECK ((package_size_value IS NULL AND package_size_unit IS NULL)
      OR (package_size_value > 0 AND package_size_unit IS NOT NULL
        AND length(btrim(package_size_unit)) BETWEEN 1 AND 40)),
  CONSTRAINT product_storefront_package_size_check
    CHECK (package_size_value IS NULL OR
      (package_size_value::text NOT IN ('NaN', 'Infinity', '-Infinity')
        AND package_size_value > 0 AND package_size_value <= 1000000)),
  CONSTRAINT product_storefront_carton_name_check
    CHECK (carton_unit_name IS NULL OR length(btrim(carton_unit_name)) BETWEEN 1 AND 40),
  CONSTRAINT product_storefront_packaging_verified_check
    CHECK (packaging_verified_at IS NULL OR
      package_size_value IS NOT NULL OR carton_unit_name IS NOT NULL)
);
GRANT ALL ON TABLE public."product_storefront_details" TO service_role;
CREATE INDEX IF NOT EXISTS product_storefront_details_org_idx
  ON public.product_storefront_details (organization_id, product_id);
CREATE TABLE IF NOT EXISTS public.product_storefront_relations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  source_product_id uuid NOT NULL,
  target_product_id uuid NOT NULL,
  relation_type text NOT NULL CHECK (relation_type IN ('alternative', 'complementary')),
  is_published boolean NOT NULL DEFAULT false,
  sort_order integer NOT NULL DEFAULT 0 CHECK (sort_order BETWEEN 0 AND 100000),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT product_storefront_relations_not_self_check
    CHECK (source_product_id <> target_product_id),
  CONSTRAINT product_storefront_relations_source_tenant_fk
    FOREIGN KEY (source_product_id, organization_id)
    REFERENCES public.products (id, organization_id)
    ON DELETE CASCADE,
  CONSTRAINT product_storefront_relations_target_tenant_fk
    FOREIGN KEY (target_product_id, organization_id)
    REFERENCES public.products (id, organization_id)
    ON DELETE CASCADE,
  UNIQUE (organization_id, source_product_id, target_product_id, relation_type)
);
GRANT ALL ON TABLE public."product_storefront_relations" TO service_role;
CREATE INDEX IF NOT EXISTS product_storefront_relations_public_lookup_idx
  ON public.product_storefront_relations
    (organization_id, source_product_id, relation_type, sort_order)
  WHERE is_published = true;
ALTER TABLE public.product_brands ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_storefront_details ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.product_storefront_relations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.product_brands FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.product_storefront_details FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.product_storefront_relations FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.product_brands TO service_role;
GRANT ALL ON TABLE public.product_storefront_details TO service_role;
GRANT ALL ON TABLE public.product_storefront_relations TO service_role;
CREATE OR REPLACE FUNCTION public.get_admin_storefront_product_details(p_product_id uuid)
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
  v_alternatives jsonb;
  v_complements jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       WHERE p.id = v_actor AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org AND p.is_active = true
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
       WHERE r.profile_id = v_actor AND r.role IN ('admin', 'manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required';
  END IF;

  IF p_product_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = p_product_id AND p.organization_id = v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'product not found in organization';
  END IF;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'target_product_id', r.target_product_id,
        'is_published', r.is_published,
        'sort_order', r.sort_order
      )
      ORDER BY r.sort_order, t.name, r.target_product_id
    ), '[]'::jsonb
  )
  INTO v_alternatives
  FROM public.product_storefront_relations r
  JOIN public.products t
    ON t.id = r.target_product_id AND t.organization_id = r.organization_id
  WHERE r.organization_id = v_org
    AND r.source_product_id = p_product_id
    AND r.relation_type = 'alternative';

  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'target_product_id', r.target_product_id,
        'is_published', r.is_published,
        'sort_order', r.sort_order
      )
      ORDER BY r.sort_order, t.name, r.target_product_id
    ), '[]'::jsonb
  )
  INTO v_complements
  FROM public.product_storefront_relations r
  JOIN public.products t
    ON t.id = r.target_product_id AND t.organization_id = r.organization_id
  WHERE r.organization_id = v_org
    AND r.source_product_id = p_product_id
    AND r.relation_type = 'complementary';

  SELECT pg_catalog.jsonb_build_object(
    'product_id', p.id,
    'brand_name', b.name,
    'brand_name_en', b.name_en,
    'country_of_origin_code', d.country_of_origin_code,
    'origin_verified', d.origin_verified_at IS NOT NULL,
    'specifications', COALESCE(d.specifications, '[]'::jsonb),
    'specifications_verified', d.specifications_verified_at IS NOT NULL,
    'package_size_value', d.package_size_value,
    'package_size_unit', d.package_size_unit,
    'carton_unit_name', d.carton_unit_name,
    'packaging_verified', d.packaging_verified_at IS NOT NULL,
    'alternatives', COALESCE(v_alternatives, '[]'::jsonb),
    'complements', COALESCE(v_complements, '[]'::jsonb)
  )
  INTO v_result
  FROM public.products p
  LEFT JOIN public.product_brands b
    ON b.id = p.brand_id AND b.organization_id = p.organization_id
  LEFT JOIN public.product_storefront_details d
    ON d.product_id = p.id AND d.organization_id = p.organization_id
  WHERE p.id = p_product_id AND p.organization_id = v_org;

  RETURN COALESCE(v_result, pg_catalog.jsonb_build_object(
    'product_id', p_product_id,
    'brand_name', NULL,
    'brand_name_en', NULL,
    'country_of_origin_code', NULL,
    'origin_verified', false,
    'specifications', '[]'::jsonb,
    'specifications_verified', false,
    'package_size_value', NULL,
    'package_size_unit', NULL,
    'carton_unit_name', NULL,
    'packaging_verified', false,
    'alternatives', '[]'::jsonb,
    'complements', '[]'::jsonb
  ));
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
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_product_status text;
  v_brand_name text;
  v_brand_name_en text;
  v_brand_id uuid;
  v_origin_code text;
  v_spec jsonb;
  v_spec_name text;
  v_spec_value text;
  v_spec_unit text;
  v_spec_names text[] := ARRAY[]::text[];
  v_normalized_specs jsonb := '[]'::jsonb;
  v_relation jsonb;
  v_target_id uuid;
  v_relation_type text;
  v_is_published boolean;
  v_seen_relations text[] := ARRAY[]::text[];
  v_normalized_relations jsonb := '[]'::jsonb;
  v_relation_key text;
  v_sort_order integer := 0;
  v_carton_unit_name text;
  v_old_value jsonb;
  v_new_value jsonb;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_units_per_carton integer;
  v_brand_changed boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1
       FROM public.profiles p
       WHERE p.id = v_actor AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org AND p.is_active = true
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
       WHERE r.profile_id = v_actor AND r.role IN ('admin', 'manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required';
  END IF;

  IF p_product_id IS NULL
     OR p_specifications IS NULL
     OR pg_catalog.jsonb_typeof(p_specifications) IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_specifications) > 50
     OR p_relations IS NULL
     OR pg_catalog.jsonb_typeof(p_relations) IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_relations) > 40
     OR p_origin_verified IS NULL
     OR p_specifications_verified IS NULL
     OR p_packaging_verified IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'invalid product details payload';
  END IF;

  SELECT p.status
    INTO v_product_status
  FROM public.products p
  WHERE p.id = p_product_id AND p.organization_id = v_org
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'product is not available in the active organization';
  END IF;

  v_brand_name := NULLIF(pg_catalog.btrim(p_brand_name), '');
  v_brand_name_en := NULLIF(pg_catalog.btrim(p_brand_name_en), '');
  IF v_brand_name IS NOT NULL AND pg_catalog.char_length(v_brand_name) > 120 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'brand name is too long';
  END IF;
  IF v_brand_name_en IS NOT NULL AND pg_catalog.char_length(v_brand_name_en) > 120 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'English brand name is too long';
  END IF;
  IF v_brand_name IS NULL AND v_brand_name_en IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'brand English name requires a brand name';
  END IF;

  IF v_brand_name IS NOT NULL THEN
    INSERT INTO public.product_brands (
      organization_id, name, name_en, is_active, created_by, created_at, updated_at
    ) VALUES (
      v_org, v_brand_name, v_brand_name_en, true, v_actor, v_now, v_now
    )
    ON CONFLICT (organization_id, (lower(btrim(name))))
    DO UPDATE SET
      name_en = COALESCE(EXCLUDED.name_en, public.product_brands.name_en),
      is_active = true,
      updated_at = EXCLUDED.updated_at;

    SELECT b.id INTO v_brand_id
    FROM public.product_brands b
    WHERE b.organization_id = v_org
      AND lower(btrim(b.name)) = lower(v_brand_name)
      AND b.is_active = true
    FOR UPDATE;
    IF v_brand_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '40001',
        MESSAGE = 'brand changed while product details were being saved';
    END IF;
  END IF;

  v_origin_code := NULLIF(pg_catalog.upper(pg_catalog.btrim(p_country_of_origin_code)), '');
  IF v_origin_code IS NOT NULL AND v_origin_code !~ '^[A-Z]{2}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'country of origin must be a two-letter ISO country code';
  END IF;
  IF p_origin_verified AND v_origin_code IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'a country code is required before verifying origin';
  END IF;

  FOR v_spec IN
    SELECT value FROM pg_catalog.jsonb_array_elements(p_specifications)
  LOOP
    IF pg_catalog.jsonb_typeof(v_spec) IS DISTINCT FROM 'object'
       OR EXISTS (
         SELECT 1
         FROM pg_catalog.jsonb_object_keys(v_spec) AS k(key_name)
         WHERE key_name NOT IN ('name', 'value', 'unit')
       )
       OR pg_catalog.jsonb_typeof(v_spec->'name') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(v_spec->'value') IS DISTINCT FROM 'string'
       OR (v_spec ? 'unit' AND pg_catalog.jsonb_typeof(v_spec->'unit') NOT IN ('string', 'null')) THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'each product specification requires only name, value and optional unit';
    END IF;

    v_spec_name := pg_catalog.btrim(v_spec->>'name');
    v_spec_value := pg_catalog.btrim(v_spec->>'value');
    v_spec_unit := NULLIF(pg_catalog.btrim(v_spec->>'unit'), '');
    IF v_spec_name = '' OR pg_catalog.char_length(v_spec_name) > 60
       OR v_spec_value = '' OR pg_catalog.char_length(v_spec_value) > 200
       OR (v_spec_unit IS NOT NULL AND pg_catalog.char_length(v_spec_unit) > 40) THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'product specification name, value or unit is outside the supported range';
    END IF;
    IF lower(v_spec_name) = ANY(v_spec_names) THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'product specification names must be unique';
    END IF;
    v_spec_names := pg_catalog.array_append(v_spec_names, lower(v_spec_name));
    v_normalized_specs := v_normalized_specs || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'name', v_spec_name,
        'value', v_spec_value,
        'unit', v_spec_unit
      )
    );
  END LOOP;

  IF p_specifications_verified AND pg_catalog.jsonb_array_length(v_normalized_specs) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'at least one specification is required before verifying specifications';
  END IF;

  IF p_package_size_value IS NULL AND p_package_size_unit IS NOT NULL
     OR p_package_size_value IS NOT NULL AND p_package_size_unit IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'package size value and unit must be provided together';
  END IF;
  IF p_package_size_value IS NOT NULL AND (
       p_package_size_value::text IN ('NaN', 'Infinity', '-Infinity')
       OR p_package_size_value <= 0 OR p_package_size_value > 1000000
       OR p_package_size_value <> pg_catalog.round(p_package_size_value, 3)
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'package size must be a positive finite value up to one million';
  END IF;
  IF p_package_size_unit IS NOT NULL
     AND pg_catalog.char_length(pg_catalog.btrim(p_package_size_unit)) NOT BETWEEN 1 AND 40 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'package size unit is outside the supported range';
  END IF;

  v_carton_unit_name := NULLIF(pg_catalog.btrim(p_carton_unit_name), '');
  v_units_per_carton := NULL;
  IF v_carton_unit_name IS NOT NULL THEN
    SELECT u.base_units_per_unit
      INTO v_units_per_carton
    FROM public.product_unit_conversions u
    WHERE u.organization_id = v_org
      AND u.product_id = p_product_id
      AND lower(u.unit_name) = lower(v_carton_unit_name);
    IF v_units_per_carton IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'carton unit must match a saved product unit conversion';
    END IF;
  END IF;
  IF p_packaging_verified
     AND p_package_size_value IS NULL
     AND v_carton_unit_name IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'package size or a saved carton unit is required before verifying packaging';
  END IF;

  FOR v_relation IN
    SELECT value FROM pg_catalog.jsonb_array_elements(p_relations)
  LOOP
    IF pg_catalog.jsonb_typeof(v_relation) IS DISTINCT FROM 'object'
       OR EXISTS (
         SELECT 1
         FROM pg_catalog.jsonb_object_keys(v_relation) AS k(key_name)
         WHERE key_name NOT IN ('target_product_id', 'relation_type', 'is_published')
       )
       OR pg_catalog.jsonb_typeof(v_relation->'target_product_id') IS DISTINCT FROM 'string'
       OR pg_catalog.jsonb_typeof(v_relation->'relation_type') IS DISTINCT FROM 'string'
       OR (v_relation ? 'is_published'
         AND pg_catalog.jsonb_typeof(v_relation->'is_published') IS DISTINCT FROM 'boolean') THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'each product relation requires a target id, relation type and optional published flag';
    END IF;

    BEGIN
      v_target_id := (v_relation->>'target_product_id')::uuid;
    EXCEPTION WHEN invalid_text_representation THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'product relation target id is invalid';
    END;

    v_relation_type := v_relation->>'relation_type';
    v_is_published := COALESCE((v_relation->>'is_published')::boolean, false);
    IF v_target_id = p_product_id
       OR v_relation_type NOT IN ('alternative', 'complementary') THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'product relation target or type is invalid';
    END IF;
    v_relation_key := v_target_id::text || ':' || v_relation_type;
    IF v_relation_key = ANY(v_seen_relations) THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'duplicate product relation';
    END IF;
    v_seen_relations := pg_catalog.array_append(v_seen_relations, v_relation_key);

    IF NOT EXISTS (
      SELECT 1 FROM public.products target
      WHERE target.id = v_target_id AND target.organization_id = v_org
        AND (NOT v_is_published OR target.status = 'active')
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'published recommendations must target an active product in the same organization';
    END IF;
    IF v_is_published AND v_product_status <> 'active' THEN
      RAISE EXCEPTION USING ERRCODE = '22023',
        MESSAGE = 'inactive products cannot publish recommendations';
    END IF;

    v_normalized_relations := v_normalized_relations || pg_catalog.jsonb_build_array(
      pg_catalog.jsonb_build_object(
        'target_product_id', v_target_id,
        'relation_type', v_relation_type,
        'is_published', v_is_published,
        'sort_order', v_sort_order
      )
    );
    v_sort_order := v_sort_order + 1;
  END LOOP;

  SELECT pg_catalog.jsonb_build_object(
    'brand_id', p.brand_id,
    'details', COALESCE((
      SELECT pg_catalog.jsonb_build_object(
        'country_of_origin_code', d.country_of_origin_code,
        'origin_verified', d.origin_verified_at IS NOT NULL,
        'specifications', d.specifications,
        'specifications_verified', d.specifications_verified_at IS NOT NULL,
        'package_size_value', d.package_size_value,
        'package_size_unit', d.package_size_unit,
        'carton_unit_name', d.carton_unit_name,
        'packaging_verified', d.packaging_verified_at IS NOT NULL
      )
      FROM public.product_storefront_details d
      WHERE d.product_id = p.id AND d.organization_id = v_org
    ), '{}'::jsonb),
    'relations', COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'target_product_id', r.target_product_id,
          'relation_type', r.relation_type,
          'is_published', r.is_published,
          'sort_order', r.sort_order
        ) ORDER BY r.relation_type, r.sort_order, r.target_product_id
      )
      FROM public.product_storefront_relations r
      WHERE r.organization_id = v_org AND r.source_product_id = p.id
    ), '[]'::jsonb)
  )
  INTO v_old_value
  FROM public.products p
  WHERE p.id = p_product_id AND p.organization_id = v_org;

  INSERT INTO public.product_storefront_details (
    product_id, organization_id,
    country_of_origin_code, origin_verified_at, origin_verified_by,
    specifications, specifications_verified_at, specifications_verified_by,
    package_size_value, package_size_unit, carton_unit_name,
    packaging_verified_at, packaging_verified_by, created_at, updated_at
  ) VALUES (
    p_product_id, v_org,
    v_origin_code,
    CASE WHEN p_origin_verified THEN v_now ELSE NULL END,
    CASE WHEN p_origin_verified THEN v_actor ELSE NULL END,
    v_normalized_specs,
    CASE WHEN p_specifications_verified THEN v_now ELSE NULL END,
    CASE WHEN p_specifications_verified THEN v_actor ELSE NULL END,
    p_package_size_value,
    NULLIF(pg_catalog.btrim(p_package_size_unit), ''),
    v_carton_unit_name,
    CASE WHEN p_packaging_verified THEN v_now ELSE NULL END,
    CASE WHEN p_packaging_verified THEN v_actor ELSE NULL END,
    v_now, v_now
  )
  ON CONFLICT (product_id)
  DO UPDATE SET
    country_of_origin_code = EXCLUDED.country_of_origin_code,
    origin_verified_at = EXCLUDED.origin_verified_at,
    origin_verified_by = EXCLUDED.origin_verified_by,
    specifications = EXCLUDED.specifications,
    specifications_verified_at = EXCLUDED.specifications_verified_at,
    specifications_verified_by = EXCLUDED.specifications_verified_by,
    package_size_value = EXCLUDED.package_size_value,
    package_size_unit = EXCLUDED.package_size_unit,
    carton_unit_name = EXCLUDED.carton_unit_name,
    packaging_verified_at = EXCLUDED.packaging_verified_at,
    packaging_verified_by = EXCLUDED.packaging_verified_by,
    updated_at = EXCLUDED.updated_at;

  UPDATE public.products p
     SET brand_id = v_brand_id,
         updated_at = v_now
   WHERE p.id = p_product_id AND p.organization_id = v_org;

  DELETE FROM public.product_storefront_relations r
   WHERE r.organization_id = v_org AND r.source_product_id = p_product_id;

  INSERT INTO public.product_storefront_relations (
    organization_id, source_product_id, target_product_id, relation_type,
    is_published, sort_order, created_by, updated_by, created_at, updated_at
  )
  SELECT
    v_org, p_product_id,
    (item->>'target_product_id')::uuid,
    item->>'relation_type',
    (item->>'is_published')::boolean,
    (item->>'sort_order')::integer,
    v_actor, v_actor, v_now, v_now
  FROM pg_catalog.jsonb_array_elements(v_normalized_relations) item;

  SELECT pg_catalog.jsonb_build_object(
    'brand_id', p.brand_id,
    'details', pg_catalog.jsonb_build_object(
      'country_of_origin_code', d.country_of_origin_code,
      'origin_verified', d.origin_verified_at IS NOT NULL,
      'specifications', d.specifications,
      'specifications_verified', d.specifications_verified_at IS NOT NULL,
      'package_size_value', d.package_size_value,
      'package_size_unit', d.package_size_unit,
      'carton_unit_name', d.carton_unit_name,
      'packaging_verified', d.packaging_verified_at IS NOT NULL
    ),
    'relations', COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'target_product_id', r.target_product_id,
          'relation_type', r.relation_type,
          'is_published', r.is_published,
          'sort_order', r.sort_order
        ) ORDER BY r.relation_type, r.sort_order, r.target_product_id
      )
      FROM public.product_storefront_relations r
      WHERE r.organization_id = v_org AND r.source_product_id = p.id
    ), '[]'::jsonb)
  )
  INTO v_new_value
  FROM public.products p
  JOIN public.product_storefront_details d
    ON d.product_id = p.id AND d.organization_id = p.organization_id
  WHERE p.id = p_product_id AND p.organization_id = v_org;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_actor, 'catalog.product_storefront_details_saved',
    'product', p_product_id, v_old_value, v_new_value
  );

  RETURN pg_catalog.jsonb_build_object(
    'product_id', p_product_id,
    'brand_id', v_brand_id,
    'relations_saved', pg_catalog.jsonb_array_length(v_normalized_relations),
    'changed', true
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_admin_storefront_product_details(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_storefront_product_details(uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.save_admin_storefront_product_details(uuid,text,text,text,boolean,jsonb,boolean,numeric,text,text,boolean,jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.save_admin_storefront_product_details(uuid,text,text,text,boolean,jsonb,boolean,numeric,text,text,boolean,jsonb) TO authenticated;
CREATE OR REPLACE FUNCTION public.save_admin_catalog_product_with_storefront_details(
  p_product_id uuid,
  p_catalog_payload jsonb,
  p_storefront_details jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = ''
AS $function$
DECLARE
  v_product jsonb;
  v_details jsonb;
  v_saved_product_id uuid;
BEGIN
  IF p_catalog_payload IS NULL
     OR pg_catalog.jsonb_typeof(p_catalog_payload) IS DISTINCT FROM 'object'
     OR p_storefront_details IS NULL
     OR pg_catalog.jsonb_typeof(p_storefront_details) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog and storefront detail objects are required';
  END IF;

  v_product := public.save_admin_product_with_metadata(p_product_id, p_catalog_payload);
  v_saved_product_id := NULLIF(v_product->>'id', '')::uuid;
  IF v_saved_product_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'catalog save did not return a product identity';
  END IF;

  v_details := public.save_admin_storefront_product_details(
    v_saved_product_id,
    NULLIF(p_storefront_details->>'brand_name', ''),
    NULLIF(p_storefront_details->>'brand_name_en', ''),
    NULLIF(p_storefront_details->>'country_of_origin_code', ''),
    COALESCE((p_storefront_details->>'origin_verified')::boolean, false),
    COALESCE(p_storefront_details->'specifications', '[]'::jsonb),
    COALESCE((p_storefront_details->>'specifications_verified')::boolean, false),
    NULLIF(p_storefront_details->>'package_size_value', '')::numeric,
    NULLIF(p_storefront_details->>'package_size_unit', ''),
    NULLIF(p_storefront_details->>'carton_unit_name', ''),
    COALESCE((p_storefront_details->>'packaging_verified')::boolean, false),
    COALESCE(p_storefront_details->'relations', '[]'::jsonb)
  );

  RETURN pg_catalog.jsonb_build_object(
    'product', v_product,
    'storefront_details', v_details
  );
END
$function$;
REVOKE ALL ON FUNCTION public.save_admin_catalog_product_with_storefront_details(uuid, jsonb, jsonb)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.save_admin_catalog_product_with_storefront_details(uuid, jsonb, jsonb)
  TO authenticated;
COMMENT ON FUNCTION public.save_admin_catalog_product_with_storefront_details(uuid, jsonb, jsonb) IS
  'Atomically saves the standard admin product fields and its tenant-scoped brand, verified facts, packaging and explicit recommendations. Both underlying commands enforce their own admin/manager role and tenant checks; any failure rolls back the complete RPC transaction.';
DROP FUNCTION public.get_storefront_catalog_page(text, uuid, integer, integer, boolean);
CREATE FUNCTION public.get_storefront_catalog_page(
  p_search text DEFAULT NULL,
  p_category_id uuid DEFAULT NULL,
  p_page integer DEFAULT 1,
  p_page_size integer DEFAULT 24,
  p_available_only boolean DEFAULT false,
  p_brand_id uuid DEFAULT NULL,
  p_unit text DEFAULT NULL,
  p_price_displayable_only boolean DEFAULT false,
  p_product_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_context jsonb;
  v_organization_id uuid;
  v_warehouse_id uuid;
  v_is_staff boolean := false;
  v_can_view_internal_price boolean := false;
  v_show_customer_price boolean := true;
  v_price_displayable boolean := false;
  v_search text;
  v_search_compact text;
  v_unit text;
  v_page integer := COALESCE(p_page, 1);
  v_page_size integer := COALESCE(p_page_size, 24);
  v_offset integer;
  v_total_count bigint := 0;
  v_items jsonb := '[]'::jsonb;
  v_brand_options jsonb := '[]'::jsonb;
  v_unit_options jsonb := '[]'::jsonb;
BEGIN
  IF v_page < 1 OR v_page > 100000
     OR v_page_size < 1 OR v_page_size > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog page must be 1..100000 and page size 1..100';
  END IF;
  IF pg_catalog.length(COALESCE(p_search, '')) > 120 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog search is limited to 120 characters';
  END IF;
  IF p_available_only IS NULL OR p_price_displayable_only IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog boolean filters must be explicit';
  END IF;
  IF p_unit IS NOT NULL AND pg_catalog.length(pg_catalog.btrim(p_unit)) NOT BETWEEN 1 AND 40 THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog unit filter is outside the supported range';
  END IF;

  IF auth.uid() IS NULL THEN
    v_context := public.get_public_storefront_context();
  ELSE
    v_context := public.get_current_tenant_context();
  END IF;

  v_organization_id := NULLIF(v_context->>'organization_id', '')::uuid;
  v_warehouse_id := NULLIF(v_context->>'warehouse_id', '')::uuid;
  v_is_staff := COALESCE(NULLIF(v_context->>'is_staff', '')::boolean, false);
  v_can_view_internal_price := COALESCE(
    NULLIF(v_context->>'can_view_internal_product_prices', '')::boolean, false
  );

  IF v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.organizations o
    WHERE o.id = v_organization_id AND o.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active storefront organization is required';
  END IF;

  SELECT CASE
    WHEN pg_catalog.jsonb_typeof(s.value) = 'boolean'
      THEN (s.value #>> '{}')::boolean
    ELSE true
  END
  INTO v_show_customer_price
  FROM public.admin_settings s
  WHERE s.organization_id = v_organization_id
    AND s.key = 'show_price_on_cards';
  v_show_customer_price := COALESCE(v_show_customer_price, true);

  -- This is derived from the caller's effective visibility policy, not from the
  -- existence or amount of any product/tier price row. Counts cannot reveal another tier.
  v_price_displayable := CASE
    WHEN v_is_staff THEN v_can_view_internal_price
    ELSE v_show_customer_price
  END;

  v_search := pg_catalog.btrim(public.normalize_storefront_catalog_search(p_search));
  v_search_compact := pg_catalog.regexp_replace(v_search, '[[:space:]]+', '', 'g');
  v_unit := NULLIF(pg_catalog.lower(pg_catalog.btrim(p_unit)), '');
  v_offset := (v_page - 1) * v_page_size;

  -- Filter choices come from every active product in this tenant, not the current page.
  -- They never include an inactive brand, a product from another tenant, or internal values.
  SELECT COALESCE(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object('id', f.id, 'name', f.name, 'name_en', f.name_en)
      ORDER BY f.name, f.id
    ),
    '[]'::jsonb
  )
  INTO v_brand_options
  FROM (
    SELECT DISTINCT b.id, b.name, b.name_en
    FROM public.product_brands b
    JOIN public.products p
      ON p.brand_id = b.id
     AND p.organization_id = b.organization_id
     AND p.status = 'active'
    WHERE b.organization_id = v_organization_id
      AND b.is_active = true
  ) f;

  SELECT COALESCE(
    pg_catalog.jsonb_agg(u.unit_name ORDER BY pg_catalog.lower(u.unit_name), u.unit_name),
    '[]'::jsonb
  )
  INTO v_unit_options
  FROM (
    SELECT DISTINCT pg_catalog.btrim(p.unit) AS unit_name
    FROM public.products p
    WHERE p.organization_id = v_organization_id
      AND p.status = 'active'
      AND pg_catalog.btrim(p.unit) <> ''
    UNION
    SELECT DISTINCT pg_catalog.btrim(c.unit_name) AS unit_name
    FROM public.product_unit_conversions c
    JOIN public.products p
      ON p.id = c.product_id
     AND p.organization_id = c.organization_id
    WHERE p.organization_id = v_organization_id
      AND p.status = 'active'
      AND pg_catalog.btrim(c.unit_name) <> ''
  ) u;

  WITH matched AS MATERIALIZED (
    SELECT
      p.id, p.organization_id, p.category_id, p.brand_id,
      b.name AS brand_name, b.name_en AS brand_name_en,
      p.name, p.name_en, p.item_code, p.sku, p.barcode, p.description,
      p.unit, p.image_url, p.status, p.created_at, p.updated_at,
      p.min_order_quantity, p.order_quantity_multiple,
      p.is_featured, p.sort_order,
      d.country_of_origin_code,
      d.origin_verified_at,
      d.specifications,
      d.specifications_verified_at,
      d.package_size_value,
      d.package_size_unit,
      d.carton_unit_name,
      d.packaging_verified_at,
      carton.base_units_per_unit AS units_per_carton,
      COALESCE(inv.quantity_available, 0)::numeric AS quantity_available
    FROM public.products p
    LEFT JOIN public.product_brands b
      ON b.id = p.brand_id
     AND b.organization_id = p.organization_id
     AND b.is_active = true
    LEFT JOIN public.product_storefront_details d
      ON d.product_id = p.id
     AND d.organization_id = p.organization_id
    LEFT JOIN LATERAL (
      SELECT u.base_units_per_unit
      FROM public.product_unit_conversions u
      WHERE u.organization_id = p.organization_id
        AND u.product_id = p.id
        AND d.carton_unit_name IS NOT NULL
        AND lower(u.unit_name) = lower(d.carton_unit_name)
      LIMIT 1
    ) carton ON true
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
      AND (p_product_id IS NULL OR p.id = p_product_id)
      AND (p_category_id IS NULL OR p.category_id = p_category_id)
      AND (p_brand_id IS NULL OR (
        p.brand_id = p_brand_id
        AND b.id IS NOT NULL
      ))
      AND (v_unit IS NULL OR lower(p.unit) = v_unit OR EXISTS (
        SELECT 1
        FROM public.product_unit_conversions u
        WHERE u.organization_id = p.organization_id
          AND u.product_id = p.id
          AND lower(u.unit_name) = v_unit
      ))
      AND (NOT p_price_displayable_only OR v_price_displayable)
      AND (NOT p_available_only OR (
        v_warehouse_id IS NOT NULL
        AND COALESCE(inv.quantity_available, 0) > 0
      ))
      AND (
        v_search = ''
        OR pg_catalog.regexp_replace(
          public.normalize_storefront_catalog_search(p.item_code),
          '[[:space:]]+', '', 'g'
        ) LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(
          public.normalize_storefront_catalog_search(COALESCE(p.sku, '')),
          '[[:space:]]+', '', 'g'
        ) LIKE v_search_compact || '%'
        OR pg_catalog.regexp_replace(
          public.normalize_storefront_catalog_search(COALESCE(p.barcode, '')),
          '[[:space:]]+', '', 'g'
        ) LIKE v_search_compact || '%'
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
                  public.normalize_storefront_catalog_search(COALESCE(p.name_en, '')),
                  '[[:space:]]+'
                ) AS n(token)
                WHERE public.storefront_catalog_token_matches(n.token, q.token)
              )
              OR EXISTS (
                SELECT 1
                FROM pg_catalog.regexp_split_to_table(
                  public.normalize_storefront_catalog_search(COALESCE(p.description, '')),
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
    COALESCE(
      (
        SELECT pg_catalog.jsonb_agg(
          (
            pg_catalog.jsonb_build_object(
              'id', r.id,
              'category_id', r.category_id,
              'brand_id', r.brand_id,
              'brand', CASE WHEN r.brand_name IS NOT NULL THEN
                pg_catalog.jsonb_build_object(
                  'id', r.brand_id,
                  'name', r.brand_name,
                  'name_en', r.brand_name_en
                )
                ELSE NULL
              END,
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
              'updated_at', GREATEST(r.updated_at, COALESCE(r.updated_at, r.created_at)),
              'country_of_origin_code',
                CASE WHEN r.origin_verified_at IS NOT NULL THEN r.country_of_origin_code ELSE NULL END,
              'specifications',
                CASE WHEN r.specifications_verified_at IS NOT NULL
                  THEN COALESCE(r.specifications, '[]'::jsonb)
                  ELSE '[]'::jsonb
                END,
              'packaging',
                CASE WHEN r.packaging_verified_at IS NOT NULL THEN
                  pg_catalog.jsonb_build_object(
                    'package_size_value', r.package_size_value,
                    'package_size_unit', r.package_size_unit,
                    'carton_unit_name', r.carton_unit_name,
                    'units_per_carton', r.units_per_carton
                  )
                  ELSE NULL
                END,
              'alternatives', COALESCE((
                SELECT pg_catalog.jsonb_agg(
                  pg_catalog.jsonb_build_object(
                    'id', rel.target_id,
                    'name', rel.name,
                    'item_code', rel.item_code,
                    'unit', rel.unit,
                    'image_url', rel.image_url,
                    'brand_name', rel.brand_name
                  )
                  ORDER BY rel.sort_order, rel.name, rel.target_id
                )
                FROM (
                  SELECT
                    t.id AS target_id, t.name, t.item_code, t.unit, t.image_url,
                    b2.name AS brand_name, rs.sort_order
                  FROM public.product_storefront_relations rs
                  JOIN public.products t
                    ON t.id = rs.target_product_id
                   AND t.organization_id = rs.organization_id
                   AND t.status = 'active'
                  LEFT JOIN public.product_brands b2
                    ON b2.id = t.brand_id
                   AND b2.organization_id = t.organization_id
                   AND b2.is_active = true
                  WHERE rs.organization_id = r.organization_id
                    AND rs.source_product_id = r.id
                    AND rs.relation_type = 'alternative'
                    AND rs.is_published = true
                  ORDER BY rs.sort_order, t.name, t.id
                  LIMIT 8
                ) rel
              ), '[]'::jsonb),
              'complements', COALESCE((
                SELECT pg_catalog.jsonb_agg(
                  pg_catalog.jsonb_build_object(
                    'id', rel.target_id,
                    'name', rel.name,
                    'item_code', rel.item_code,
                    'unit', rel.unit,
                    'image_url', rel.image_url,
                    'brand_name', rel.brand_name
                  )
                  ORDER BY rel.sort_order, rel.name, rel.target_id
                )
                FROM (
                  SELECT
                    t.id AS target_id, t.name, t.item_code, t.unit, t.image_url,
                    b2.name AS brand_name, rs.sort_order
                  FROM public.product_storefront_relations rs
                  JOIN public.products t
                    ON t.id = rs.target_product_id
                   AND t.organization_id = rs.organization_id
                   AND t.status = 'active'
                  LEFT JOIN public.product_brands b2
                    ON b2.id = t.brand_id
                   AND b2.organization_id = t.organization_id
                   AND b2.is_active = true
                  WHERE rs.organization_id = r.organization_id
                    AND rs.source_product_id = r.id
                    AND rs.relation_type = 'complementary'
                    AND rs.is_published = true
                  ORDER BY rs.sort_order, t.name, t.id
                  LIMIT 8
                ) rel
              ), '[]'::jsonb),
              'display_price', CASE
                WHEN v_price_displayable THEN prices.unit_price
                ELSE NULL::numeric(15,2)
              END,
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
    'filters', pg_catalog.jsonb_build_object(
      'brands', v_brand_options,
      'units', v_unit_options
    ),
    'items', v_items
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_catalog_page(
  text, uuid, integer, integer, boolean, uuid, text, boolean, uuid
) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_storefront_catalog_page(
  text, uuid, integer, integer, boolean, uuid, text, boolean, uuid
) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_catalog_page(
  text, uuid, integer, integer, boolean, uuid, text, boolean, uuid
) IS
  'Tenant-scoped storefront catalogue. Brand, base/alternate unit and price-display filters are conjunctive server-side filters before count and pagination. Price display filtering derives only from the caller policy, not hidden tier-price existence. Only verified brand/specification/origin/packaging facts and published same-tenant alternatives/complements are projected.';
NOTIFY pgrst, 'reload schema';

-- SOURCE: 20261120113000_decision_memory_chosen_option_assignment.sql
DO $patch_save_decision_memory$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text)'
  );
  v_before text;
  v_after text;
  v_anchor text := '  IF v_chosen_option_id IS NOT NULL AND NOT EXISTS (';
  v_replacement text :=
    '  v_chosen_option_id := nullif(pg_catalog.btrim(p_snapshot->>''chosenOptionId''), '''');'
    || pg_catalog.chr(10) ||
    '  IF v_chosen_option_id IS NOT NULL AND NOT EXISTS (';
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION 'save_decision_memory_snapshot(uuid,integer,jsonb,text,text) is required before the chosen-option patch';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);

  IF pg_catalog.strpos(v_before, 'v_chosen_option_id := nullif') = 0 THEN
    v_after := pg_catalog.replace(v_before, v_anchor, v_replacement);
    IF v_after = v_before THEN
      RAISE EXCEPTION 'could not locate the chosen-option validation anchor in save_decision_memory_snapshot';
    END IF;
    EXECUTE v_after;
  END IF;

  IF pg_catalog.strpos(
    pg_catalog.pg_get_functiondef(v_signature),
    'v_chosen_option_id := nullif'
  ) = 0 THEN
    RAISE EXCEPTION 'chosenOptionId was not assigned into the normalized decision-memory snapshot';
  END IF;
END
$patch_save_decision_memory$;

-- SOURCE: 20261120120000_stock_count_line_warehouse_scope_entry.sql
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
  v_old_counted_quantity numeric(15,3);
  v_old_counted_by uuid;
  v_old_counted_at timestamptz;
  v_now timestamptz := pg_catalog.clock_timestamp();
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
     OR p_session_id IS NULL THEN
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

  IF v_session.status <> 'open' THEN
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

  v_old_counted_quantity := v_line.counted_quantity;
  v_old_counted_by := v_line.counted_by;
  v_old_counted_at := v_line.counted_at;

  UPDATE public.stock_count_lines
     SET counted_quantity = p_counted_quantity,
         variance = p_counted_quantity - v_line.expected_quantity,
         counted_by = v_actor,
         counted_at = v_now
   WHERE id = v_line.id
  RETURNING * INTO v_line;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_actor, 'inventory.stock_count.line_counted', 'stock_count_line', v_line.id,
    CASE WHEN v_old_counted_quantity IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'counted_quantity', v_old_counted_quantity,
      'counted_by', v_old_counted_by,
      'counted_at', v_old_counted_at
    ) END,
    pg_catalog.jsonb_build_object(
      'session_id', v_session.id,
      'product_id', p_product_id,
      'counted_quantity', v_line.counted_quantity,
      'counted_by', v_actor,
      'counted_at', v_now
    )
  );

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
  'Updates a draft count line only after active tenant identity, an open tenant-owned session, and inventory.count.enter permission for the exact session warehouse; stores the counter and appends one immutable old/new count audit event in the same transaction.';

-- SOURCE: 20261120121000_decision_memory_snapshot_read_after_write.sql
ALTER FUNCTION public._decision_memory_snapshot(uuid, uuid) VOLATILE;
DO $assert_read_after_write_volatility$
DECLARE
  v_volatility "char";
BEGIN
  SELECT p.provolatile
    INTO v_volatility
    FROM pg_catalog.pg_proc p
   WHERE p.oid='public._decision_memory_snapshot(uuid,uuid)'::regprocedure;

  IF v_volatility IS DISTINCT FROM 'v'::"char" THEN
    RAISE EXCEPTION 'decision memory snapshot readback must use VOLATILE snapshot semantics';
  END IF;
END
$assert_read_after_write_volatility$;
COMMENT ON FUNCTION public._decision_memory_snapshot(uuid, uuid) IS
  'Read-only source-backed decision memory projection. VOLATILE is required so a call nested in save_decision_memory_snapshot can see the row inserted earlier in the same SQL statement and resolve its verified evidence with a fresh command snapshot.';

-- SOURCE: 20261120121500_decision_memory_projection_narrow_failures.sql
DO $narrow_snapshot_projection_exceptions$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public._decision_memory_snapshot(uuid,uuid)'
  );
  v_definition text;
  v_patched text;
  v_anchor text := 'EXCEPTION WHEN OTHERS THEN';
  v_replacement text := 'EXCEPTION WHEN invalid_datetime_format OR datetime_field_overflow THEN';
  v_count integer;
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION '_decision_memory_snapshot(uuid,uuid) must exist before narrowing its projection error handling';
  END IF;

  v_definition := pg_catalog.pg_get_functiondef(v_signature);
  v_count := (
    pg_catalog.length(v_definition) -
    pg_catalog.length(pg_catalog.replace(v_definition, v_anchor, ''))
  ) / pg_catalog.length(v_anchor);

  IF v_count = 0 THEN
    -- Idempotent replay: accept only the exact narrowed handler.
    IF pg_catalog.strpos(v_definition, v_replacement) > 0 THEN
      RETURN;
    END IF;
    RAISE EXCEPTION 'could not locate the broad exception handler in _decision_memory_snapshot';
  ELSIF v_count <> 1 THEN
    RAISE EXCEPTION 'expected one broad snapshot projection exception handler, found %', v_count;
  END IF;

  v_patched := pg_catalog.replace(v_definition, v_anchor, v_replacement);
  EXECUTE v_patched;

  IF pg_catalog.strpos(
    pg_catalog.pg_get_functiondef(v_signature),
    v_replacement
  ) = 0 THEN
    RAISE EXCEPTION 'snapshot projection exception handling was not narrowed';
  END IF;
END
$narrow_snapshot_projection_exceptions$;
COMMENT ON FUNCTION public._decision_memory_snapshot(uuid,uuid) IS
  'Source-backed decision memory projection. Uses VOLATILE read-after-write semantics; only invalid datetime input is withheld. Unexpected SQL/runtime defects propagate instead of silently erasing actualMetric.';

-- SOURCE: 20261120122000_stock_count_finalization_resource_maker_checker.sql
CREATE OR REPLACE FUNCTION public.complete_stock_count(p_session_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
 v_actor uuid := public.current_profile_id(); v_org uuid; v_session public.stock_count_sessions%ROWTYPE;
 v_line public.stock_count_lines%ROWTYPE; v_balance public.inventory_balances%ROWTYPE;
 v_finalize_decision jsonb;
 v_delta numeric(15,3); v_available numeric(15,3); v_adjusted_lines integer := 0;
 v_positive numeric(20,3) := 0; v_negative numeric(20,3) := 0; v_line_count integer := 0; v_counted_lines integer := 0;
BEGIN
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR p_session_id IS NULL THEN
  -- A missing session identifier is an authorization-boundary failure: do not
  -- distinguish missing/closed sessions before the caller has a resource identity.
  RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated stock-count reviewer, active organization and session identity are required';
 END IF;
 SELECT s.* INTO v_session FROM public.stock_count_sessions s
  WHERE s.id=p_session_id AND s.organization_id=v_org FOR UPDATE;
 IF NOT FOUND OR v_session.status<>'open' THEN
  RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock count is not open';
 END IF;
 -- Finalization is warehouse-scoped; resolve the saved session before checking
 -- the reviewer's active grant and assignment for this exact warehouse.
 v_finalize_decision:=public.current_authorization_decision(
  'inventory.count.finalize',v_session.warehouse_id
 );
 IF v_finalize_decision->>'decision' IS DISTINCT FROM 'REQUIRES_APPROVAL'
    OR v_finalize_decision->>'approval_mode' IS DISTINCT FROM 'maker_checker'
    OR coalesce((v_finalize_decision->>'separation_of_duties')::boolean,false) IS DISTINCT FROM true
    OR v_session.started_by IS NULL
    OR v_actor=v_session.started_by THEN
  RAISE EXCEPTION USING ERRCODE='42501',
   MESSAGE='stock-count finalization requires an assigned independent maker-checker reviewer';
 END IF;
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
 'Atomically finalizes a warehouse-scoped stock-count snapshot only through an independently assigned maker-checker reviewer; locks stock writers and the complete balance set, rejects stale snapshots/reservation conflicts, and persists movements and audit.';

-- SOURCE: 20261120123000_decision_memory_return_persisted_snapshot.sql
DO $patch_decision_memory_command_return$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text)'
  );
  v_before text;
  v_after text;
  v_declaration_anchor text := '  v_outcome_state text;';
  v_declaration_replacement text := '  v_outcome_state text;' || pg_catalog.chr(10)
    || '  v_measured_outcome jsonb;' || pg_catalog.chr(10)
    || '  v_actual_metric jsonb := NULL;' || pg_catalog.chr(10)
    || '  v_actual_as_of timestamptz;' || pg_catalog.chr(10)
    || '  v_actual_period jsonb;' || pg_catalog.chr(10)
    || '  v_actual_evidence_ids text[];' || pg_catalog.chr(10)
    || '  v_actual_resolved jsonb;' || pg_catalog.chr(10)
    || '  v_actual_evidence_records jsonb := ''[]''::jsonb;';
  v_select_anchor text := '  SELECT o.created_at, o.state' || pg_catalog.chr(10)
    || '    INTO v_outcome_created_at, v_outcome_state' || pg_catalog.chr(10)
    || '    FROM public.decision_outcomes o';
  v_select_replacement text := '  SELECT o.created_at, o.state, o.measured_outcome' || pg_catalog.chr(10)
    || '    INTO v_outcome_created_at, v_outcome_state, v_measured_outcome' || pg_catalog.chr(10)
    || '    FROM public.decision_outcomes o';
  v_return_anchor text := '  v_result := pg_catalog.jsonb_build_object(' || pg_catalog.chr(10)
    || '    ''ok'',true,' || pg_catalog.chr(10)
    || '    ''duplicate'',false,' || pg_catalog.chr(10)
    || '    ''snapshot'',public._decision_memory_snapshot(v_org,p_decision_outcome_id)' || pg_catalog.chr(10)
    || '  );';
  v_return_replacement text;
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION 'save_decision_memory_snapshot(uuid,integer,jsonb,text,text) must exist before the return-contract patch';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after, v_declaration_replacement) = 0 THEN
    IF pg_catalog.strpos(v_after, v_declaration_anchor) = 0 THEN
      RAISE EXCEPTION 'decision-memory command declaration anchor is missing';
    END IF;
    v_after := pg_catalog.replace(v_after, v_declaration_anchor, v_declaration_replacement);
  END IF;

  IF pg_catalog.strpos(v_after, v_select_replacement) = 0 THEN
    IF pg_catalog.strpos(v_after, v_select_anchor) = 0 THEN
      RAISE EXCEPTION 'decision-memory outcome measurement anchor is missing';
    END IF;
    v_after := pg_catalog.replace(v_after, v_select_anchor, v_select_replacement);
  END IF;

  v_return_replacement :=
    '  v_actual_metric := NULL;' || pg_catalog.chr(10)
    || '  v_actual_evidence_records := ''[]''::jsonb;' || pg_catalog.chr(10)
    || '  IF v_measured_outcome IS NOT NULL' || pg_catalog.chr(10)
    || '     AND pg_catalog.jsonb_typeof(v_measured_outcome) = ''object''' || pg_catalog.chr(10)
    || '     AND pg_catalog.jsonb_typeof(v_measured_outcome->''evidenceIds'') = ''array''' || pg_catalog.chr(10)
    || '     AND pg_catalog.jsonb_typeof(v_measured_outcome->''period'') = ''object''' || pg_catalog.chr(10)
    || '     AND v_measured_outcome->>''status'' = ''VERIFIED''' || pg_catalog.chr(10)
    || '     AND v_measured_outcome->>''completeness'' = ''COMPLETE''' || pg_catalog.chr(10)
    || '     AND v_measured_outcome->>''quality'' = ''ACCEPTABLE'' THEN' || pg_catalog.chr(10)
    || '    BEGIN' || pg_catalog.chr(10)
    || '      v_actual_as_of := (v_measured_outcome->>''asOf'')::timestamptz;' || pg_catalog.chr(10)
    || '      v_actual_period := v_measured_outcome->''period'';' || pg_catalog.chr(10)
    || '      v_actual_evidence_ids := ARRAY(' || pg_catalog.chr(10)
    || '        SELECT e.value #>> ''{}''' || pg_catalog.chr(10)
    || '          FROM pg_catalog.jsonb_array_elements(v_measured_outcome->''evidenceIds'') e(value)' || pg_catalog.chr(10)
    || '      );' || pg_catalog.chr(10)
    || '      IF v_actual_as_of IS NOT NULL' || pg_catalog.chr(10)
    || '         AND pg_catalog.cardinality(v_actual_evidence_ids) > 0' || pg_catalog.chr(10)
    || '         AND pg_catalog.cardinality(v_actual_evidence_ids) = (' || pg_catalog.chr(10)
    || '           SELECT pg_catalog.count(DISTINCT x)::integer' || pg_catalog.chr(10)
    || '             FROM pg_catalog.unnest(v_actual_evidence_ids) x' || pg_catalog.chr(10)
    || '         ) THEN' || pg_catalog.chr(10)
    || '        v_actual_resolved := public._decision_memory_resolve_evidence(' || pg_catalog.chr(10)
    || '          v_org, v_actual_evidence_ids, ''dmactual:'' || v_snapshot_id::text,' || pg_catalog.chr(10)
    || '          v_actual_period, v_actual_as_of' || pg_catalog.chr(10)
    || '        );' || pg_catalog.chr(10)
    || '        IF pg_catalog.jsonb_typeof(v_actual_resolved->''ids'') = ''array''' || pg_catalog.chr(10)
    || '           AND pg_catalog.jsonb_array_length(v_actual_resolved->''ids'') = pg_catalog.cardinality(v_actual_evidence_ids) THEN' || pg_catalog.chr(10)
    || '          v_actual_metric := pg_catalog.jsonb_build_object(' || pg_catalog.chr(10)
    || '            ''id'', ''decision-actual:'' || p_decision_outcome_id::text,' || pg_catalog.chr(10)
    || '            ''key'', v_measured_outcome->>''metricKey'',' || pg_catalog.chr(10)
    || '            ''value'', v_measured_outcome->''value'',' || pg_catalog.chr(10)
    || '            ''unit'', v_measured_outcome->>''unit'',' || pg_catalog.chr(10)
    || '            ''currency'', v_measured_outcome->>''currency'',' || pg_catalog.chr(10)
    || '            ''status'', v_measured_outcome->>''status'',' || pg_catalog.chr(10)
    || '            ''completeness'', v_measured_outcome->>''completeness'',' || pg_catalog.chr(10)
    || '            ''quality'', v_measured_outcome->>''quality'',' || pg_catalog.chr(10)
    || '            ''period'', v_actual_period,' || pg_catalog.chr(10)
    || '            ''asOf'', v_actual_as_of,' || pg_catalog.chr(10)
    || '            ''lineage'', pg_catalog.jsonb_build_object(' || pg_catalog.chr(10)
    || '              ''evidenceIds'', v_actual_resolved->''ids'',' || pg_catalog.chr(10)
    || '              ''calculatedAt'', v_measured_outcome->>''measuredAt'',' || pg_catalog.chr(10)
    || '              ''formulaId'', v_measured_outcome->>''formulaId'',' || pg_catalog.chr(10)
    || '              ''formulaVersion'', v_measured_outcome->>''formulaVersion'',' || pg_catalog.chr(10)
    || '              ''transformations'', pg_catalog.jsonb_build_array(''server-validated decision outcome measurement'')' || pg_catalog.chr(10)
    || '            ),' || pg_catalog.chr(10)
    || '            ''warnings'', ''[]''::jsonb' || pg_catalog.chr(10)
    || '          );' || pg_catalog.chr(10)
    || '          v_actual_evidence_records := coalesce(v_actual_resolved->''records'', ''[]''::jsonb);' || pg_catalog.chr(10)
    || '        END IF;' || pg_catalog.chr(10)
    || '      END IF;' || pg_catalog.chr(10)
    || '    EXCEPTION' || pg_catalog.chr(10)
    || '      WHEN invalid_datetime_format OR datetime_field_overflow THEN' || pg_catalog.chr(10)
    || '        v_actual_metric := NULL;' || pg_catalog.chr(10)
    || '        v_actual_evidence_records := ''[]''::jsonb;' || pg_catalog.chr(10)
    || '    END;' || pg_catalog.chr(10)
    || '  END IF;' || pg_catalog.chr(10)
    || pg_catalog.chr(10)
    || '  -- The snapshot payload and identity are taken from the row just inserted.' || pg_catalog.chr(10)
    || '  -- Source-backed actuals are computed from the already-read terminal outcome.' || pg_catalog.chr(10)
    || '  v_result := pg_catalog.jsonb_build_object(' || pg_catalog.chr(10)
    || '    ''ok'', true,' || pg_catalog.chr(10)
    || '    ''duplicate'', false,' || pg_catalog.chr(10)
    || '    ''snapshot'', coalesce(v_payload, ''{}''::jsonb) || pg_catalog.jsonb_build_object(' || pg_catalog.chr(10)
    || '      ''id'', v_snapshot_id::text,' || pg_catalog.chr(10)
    || '      ''decisionId'', p_decision_outcome_id::text,' || pg_catalog.chr(10)
    || '      ''version'', v_current_version + 1,' || pg_catalog.chr(10)
    || '      ''capturedAt'', v_now,' || pg_catalog.chr(10)
    || '      ''actualMetric'', v_actual_metric,' || pg_catalog.chr(10)
    || '      ''evidenceRecords'', coalesce(v_payload->''evidenceRecords'', ''[]''::jsonb) || v_actual_evidence_records' || pg_catalog.chr(10)
    || '    )' || pg_catalog.chr(10)
    || '  );';

  IF pg_catalog.strpos(v_after, v_return_replacement) = 0 THEN
    IF pg_catalog.strpos(v_after, v_return_anchor) = 0 THEN
      RAISE EXCEPTION 'decision-memory command return anchor is missing';
    END IF;
    v_after := pg_catalog.replace(v_after, v_return_anchor, v_return_replacement);
  END IF;

  IF pg_catalog.strpos(v_after, v_declaration_replacement) = 0
     OR pg_catalog.strpos(v_after, v_select_replacement) = 0
     OR pg_catalog.strpos(v_after, v_return_replacement) = 0 THEN
    RAISE EXCEPTION 'decision-memory persisted return contract was not installed';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;
END
$patch_decision_memory_command_return$;

-- SOURCE: 20261120130000_decision_memory_explicit_snapshot_presence.sql
DO $patch_decision_memory_snapshot_presence$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public._decision_memory_snapshot(uuid,uuid)'
  );
  v_before text;
  v_after text;
  v_found_anchor text := '  IF NOT FOUND THEN' || pg_catalog.chr(10)
    || '    RETURN NULL;' || pg_catalog.chr(10)
    || '  END IF;';
  v_found_replacement text := '  IF v_snapshot_id IS NULL THEN' || pg_catalog.chr(10)
    || '    RETURN NULL;' || pg_catalog.chr(10)
    || '  END IF;';
  v_payload_anchor text := 'v_result := v_payload || pg_catalog.jsonb_build_object(';
  v_payload_replacement text := 'v_result := coalesce(v_payload, ''{}''::jsonb) || pg_catalog.jsonb_build_object(';
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION '_decision_memory_snapshot(uuid,uuid) must exist before the presence guard patch';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after,v_found_replacement)=0 THEN
    v_after := pg_catalog.replace(v_after,v_found_anchor,v_found_replacement);
  END IF;
  IF v_after=v_before AND pg_catalog.strpos(v_after,v_found_replacement)=0 THEN
    RAISE EXCEPTION 'could not replace the implicit snapshot FOUND guard';
  END IF;

  IF pg_catalog.strpos(v_after,v_payload_replacement)=0 THEN
    v_after := pg_catalog.replace(v_after,v_payload_anchor,v_payload_replacement);
  END IF;

  IF pg_catalog.strpos(v_after,v_found_replacement)=0
     OR pg_catalog.strpos(v_after,v_payload_replacement)=0 THEN
    RAISE EXCEPTION 'decision-memory snapshot presence/JSON guards were not installed';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;

  ALTER FUNCTION public._decision_memory_snapshot(uuid,uuid) VOLATILE;
END
$patch_decision_memory_snapshot_presence$;

-- SOURCE: 20261120133000_stock_count_cancel_resource_scope.sql
UPDATE public.authorization_capabilities
   SET scope_kind='warehouse',
       approval_mode='none',
       separation_of_duties=false,
       state_requirements=coalesce(state_requirements,'{}'::jsonb)
         || '{"requires_active_warehouse_assignment":true,"requires_reason":true,"required_status":"open","does_not_move_stock":true}'::jsonb,
       updated_at=statement_timestamp()
 WHERE capability_key='inventory.count.cancel';
DO $assert_stock_count_cancel_contract$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.authorization_capabilities
     WHERE capability_key='inventory.count.cancel'
       AND scope_kind='warehouse'
       AND approval_mode='none'
       AND separation_of_duties=false
       AND coalesce((state_requirements->>'requires_active_warehouse_assignment')::boolean,false)
       AND coalesce((state_requirements->>'requires_reason')::boolean,false)
       AND coalesce((state_requirements->>'does_not_move_stock')::boolean,false)
  ) THEN
    RAISE EXCEPTION 'inventory.count.cancel must remain a warehouse-scoped, non-finalizing capability';
  END IF;
END
$assert_stock_count_cancel_contract$;
DELETE FROM public.authorization_role_capabilities
 WHERE capability_key='inventory.count.cancel'
   AND role NOT IN ('admin','manager');
INSERT INTO public.authorization_role_capabilities(role,capability_key,grant_source)
VALUES
  ('admin','inventory.count.cancel','authorization-v2:stock-count-cancellation'),
  ('manager','inventory.count.cancel','authorization-v2:stock-count-cancellation')
ON CONFLICT(role,capability_key) DO NOTHING;
CREATE OR REPLACE FUNCTION public.cancel_stock_count(
  p_session_id uuid,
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
  v_session public.stock_count_sessions%ROWTYPE;
  v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason, '')), '');
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'active authenticated stock-count organization is required';
  END IF;

  -- Eligibility preflight only: this checks that the caller has an active
  -- role grant and no explicit profile denial. It deliberately does NOT
  -- authorize cancellation; the exact warehouse decision is still required
  -- after the tenant-owned session is resolved below.
  IF NOT EXISTS (
       SELECT 1
         FROM public.authorization_capabilities c
         JOIN public.authorization_role_capabilities rc
           ON rc.capability_key = c.capability_key
         JOIN public.user_roles ur
           ON ur.role = rc.role
          AND ur.profile_id = v_actor
        WHERE c.capability_key = 'inventory.count.cancel'
          AND c.is_active = true
          AND c.scope_kind = 'warehouse'
          AND rc.valid_from <= statement_timestamp()
          AND (rc.expires_at IS NULL OR rc.expires_at > statement_timestamp())
     )
     OR EXISTS (
       SELECT 1
         FROM public.authorization_profile_denials d
        WHERE d.organization_id = v_org
          AND d.profile_id = v_actor
          AND d.capability_key = 'inventory.count.cancel'
          AND d.is_active = true
          AND (d.expires_at IS NULL OR d.expires_at > statement_timestamp())
     ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'active inventory.count.cancel role eligibility is required';
  END IF;

  IF p_session_id IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'stock-count session is required';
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

  -- Cancellation is not finalization: it is an independently granted,
  -- warehouse-scoped operation and does not require maker-checker approval.
  IF NOT public.current_actor_has_capability(
    'inventory.count.cancel',
    v_session.warehouse_id
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'inventory.count.cancel capability and assigned warehouse are required';
  END IF;

  IF v_session.status IS DISTINCT FROM 'open' THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'stock count is not open';
  END IF;

  IF v_reason IS NULL OR pg_catalog.char_length(v_reason) > 1000 THEN
    RAISE EXCEPTION USING
      ERRCODE = '22023',
      MESSAGE = 'stock-count cancellation requires a reason between 1 and 1000 characters';
  END IF;

  UPDATE public.stock_count_sessions
     SET status = 'cancelled',
         cancelled_by = v_actor,
         cancelled_at = pg_catalog.now(),
         cancellation_reason = v_reason
   WHERE id = v_session.id;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_actor, 'inventory.stock_count.cancelled', 'stock_count_session', v_session.id,
    pg_catalog.jsonb_build_object('status', 'open', 'warehouse_id', v_session.warehouse_id),
    pg_catalog.jsonb_build_object('status', 'cancelled', 'reason', v_reason)
  );

  RETURN pg_catalog.jsonb_build_object(
    'session_id', v_session.id,
    'status', 'cancelled',
    'reason', v_reason,
    'cancelled_by', v_actor,
    'warehouse_id', v_session.warehouse_id
  );
END
$function$;
REVOKE ALL ON FUNCTION public.cancel_stock_count(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_stock_count(uuid, text) TO authenticated;
COMMENT ON FUNCTION public.cancel_stock_count(uuid, text) IS
  'Atomically cancels an open stock-count draft only for an active profile explicitly assigned inventory.count.cancel in that exact tenant warehouse; cancellation is independent from inventory.count.finalize and never creates stock movements.';

-- SOURCE: 20261120134500_decision_memory_split_snapshot_lookup.sql
DO $repair_snapshot_projection_lookup$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public._decision_memory_snapshot(uuid,uuid)'
  );
  v_before text;
  v_after text;
  v_return_anchor text := '  RETURN v_result;';
  v_return_notice text := '  RAISE NOTICE ''decision-memory return value type=% value=%'', pg_catalog.jsonb_typeof(v_result), pg_catalog.left(v_result::text,1000);' || pg_catalog.chr(10)
    || '  RETURN v_result;';
  v_joined_select text := $old$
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
$old$;
  v_separate_select text := $new$
  SELECT s.id, s.version, s.captured_at, s.payload
    INTO v_snapshot_id, v_version, v_captured_at, v_payload
    FROM public.decision_memory_snapshots s
   WHERE s.organization_id = p_organization_id
     AND s.decision_outcome_id = p_decision_outcome_id
   ORDER BY s.version DESC
   LIMIT 1;

  RAISE NOTICE 'decision-memory snapshot lookup org=% outcome=% snapshot_id=% visible_rows=%',
    p_organization_id, p_decision_outcome_id, v_snapshot_id,
    (SELECT pg_catalog.count(*) FROM public.decision_memory_snapshots s
      WHERE s.organization_id = p_organization_id
        AND s.decision_outcome_id = p_decision_outcome_id);

  IF v_snapshot_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT o.measured_outcome
    INTO v_measured
    FROM public.decision_outcomes o
   WHERE o.id = p_decision_outcome_id
     AND o.organization_id = p_organization_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23503',
      MESSAGE = 'decision-memory snapshot has no same-organization outcome';
  END IF;
$new$;
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION '_decision_memory_snapshot(uuid,uuid) is required before the lookup repair';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after, v_separate_select) = 0 THEN
    IF pg_catalog.strpos(v_after, v_joined_select) = 0 THEN
      RAISE EXCEPTION 'expected same-tenant snapshot/outcome join was not found; refusing an unsafe rewrite';
    END IF;
    v_after := pg_catalog.replace(v_after, v_joined_select, v_separate_select);
  END IF;

  IF pg_catalog.strpos(v_after, v_separate_select) = 0
     OR pg_catalog.strpos(v_after, 'IF v_snapshot_id IS NULL THEN') = 0
     OR pg_catalog.strpos(v_after, 'decision-memory snapshot has no same-organization outcome') = 0 THEN
    RAISE EXCEPTION 'decision-memory split lookup contract was not installed';
  END IF;

  IF pg_catalog.strpos(v_after, v_return_notice) = 0 THEN
    IF pg_catalog.strpos(v_after, v_return_anchor) = 0 THEN
      RAISE EXCEPTION 'decision-memory return anchor was not found';
    END IF;
    v_after := pg_catalog.replace(v_after, v_return_anchor, v_return_notice);
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;

  ALTER FUNCTION public._decision_memory_snapshot(uuid,uuid) VOLATILE;
  REVOKE ALL ON FUNCTION public._decision_memory_snapshot(uuid,uuid) FROM PUBLIC, anon, authenticated;
  GRANT EXECUTE ON FUNCTION public._decision_memory_snapshot(uuid,uuid) TO postgres;
END
$repair_snapshot_projection_lookup$;
COMMENT ON FUNCTION public._decision_memory_snapshot(uuid,uuid) IS
  'Returns the latest immutable same-tenant decision-memory row by primary key, then separately reads its same-tenant measured outcome. Verified actualMetric requires complete acceptable measurement and fully resolved source evidence. VOLATILE supports read-after-write; no client grant or weakened RLS boundary is introduced.';

-- SOURCE: 20261120140000_decision_memory_positional_snapshot_identity.sql
DO $patch_decision_memory_positional_identity$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public._decision_memory_snapshot(uuid,uuid)'
  );
  v_before text;
  v_after text;
  v_marker text := 'AS $function$';
  v_marker_position integer;
  v_body text;
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION '_decision_memory_snapshot(uuid,uuid) must exist before binding its identity inputs';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_marker_position := pg_catalog.strpos(v_before,v_marker);
  IF v_marker_position=0 THEN
    RAISE EXCEPTION 'could not locate the decision-memory function body';
  END IF;

  v_body := pg_catalog.substr(v_before,v_marker_position+pg_catalog.length(v_marker));
  v_body := pg_catalog.replace(v_body,'p_organization_id','$1');
  v_body := pg_catalog.replace(v_body,'p_decision_outcome_id','$2');
  v_after := pg_catalog.substr(v_before,1,v_marker_position+pg_catalog.length(v_marker)-1) || v_body;

  IF pg_catalog.strpos(v_body,'s.organization_id = $1')=0
     OR pg_catalog.strpos(v_body,'s.decision_outcome_id = $2')=0
     OR pg_catalog.strpos(v_body,'o.id = $2')=0
     OR pg_catalog.strpos(v_body,'o.organization_id = $1')=0
     OR pg_catalog.strpos(v_body,'p_organization_id')>0
     OR pg_catalog.strpos(v_body,'p_decision_outcome_id')>0 THEN
    RAISE EXCEPTION 'positional same-tenant snapshot identity binding is incomplete';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;

  ALTER FUNCTION public._decision_memory_snapshot(uuid,uuid) VOLATILE;
END
$patch_decision_memory_positional_identity$;
COMMENT ON FUNCTION public._decision_memory_snapshot(uuid,uuid) IS
  'Returns the latest immutable same-tenant decision-memory row by its primary key, then loads same-tenant measured outcome using positional function inputs. Verified actualMetric requires complete acceptable measurement and fully resolved source evidence. VOLATILE supports read-after-write; no client grant or weakened RLS boundary is introduced.';

-- SOURCE: 20261120141000_decision_memory_snapshot_return_invariants.sql
DO $assert_decision_memory_snapshot_return_invariants$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public._decision_memory_snapshot(uuid,uuid)'
  );
  v_before text;
  v_after text;
  v_guard text := '  IF v_snapshot_id IS NULL THEN' || pg_catalog.chr(10)
    || '    RETURN NULL;' || pg_catalog.chr(10)
    || '  END IF;';
  v_first_guard integer;
  v_second_relative integer;
  v_second_guard integer;
  v_outcome_guard text := '  IF NOT FOUND THEN' || pg_catalog.chr(10)
    || '    RAISE EXCEPTION USING' || pg_catalog.chr(10)
    || '      ERRCODE = ''23503'',' || pg_catalog.chr(10)
    || '      MESSAGE = ''decision-memory snapshot has no same-organization outcome'';' || pg_catalog.chr(10)
    || '  END IF;';
  v_identity_guard text := '  IF v_snapshot_id IS NULL THEN' || pg_catalog.chr(10)
    || '    RAISE EXCEPTION USING' || pg_catalog.chr(10)
    || '      ERRCODE = ''23503'',' || pg_catalog.chr(10)
    || '      MESSAGE = ''decision-memory snapshot identity disappeared after same-tenant outcome lookup'';' || pg_catalog.chr(10)
    || '  END IF;';
  v_return_anchor text := '  RETURN v_result;';
  v_return_replacement text := '  IF v_result IS NULL THEN' || pg_catalog.chr(10)
    || '    RAISE EXCEPTION USING' || pg_catalog.chr(10)
    || '      ERRCODE = ''22004'',' || pg_catalog.chr(10)
    || '      MESSAGE = ''decision-memory snapshot projection unexpectedly produced NULL'';' || pg_catalog.chr(10)
    || '  END IF;' || pg_catalog.chr(10)
    || '  RETURN v_result;';
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION '_decision_memory_snapshot(uuid,uuid) is required before return-invariant patch';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after,v_identity_guard)>0 THEN
    -- Idempotent replay only accepts the complete invariant form.
    IF pg_catalog.strpos(v_after,v_return_replacement)=0 THEN
      RAISE EXCEPTION 'snapshot identity guard exists but final non-null return guard is missing';
    END IF;
    RETURN;
  END IF;

  v_first_guard := pg_catalog.strpos(v_after,v_guard);
  IF v_first_guard=0 THEN
    RAISE EXCEPTION 'expected the first snapshot NULL guard';
  END IF;
  v_second_relative := pg_catalog.strpos(
    pg_catalog.substr(v_after,v_first_guard+pg_catalog.length(v_guard)),
    v_guard
  );
  IF v_second_relative=0 THEN
    RAISE EXCEPTION 'expected the second post-outcome snapshot NULL guard exactly once';
  END IF;
  v_second_guard := v_first_guard+pg_catalog.length(v_guard)+v_second_relative-1;

  IF pg_catalog.strpos(
    pg_catalog.substr(v_after,1,v_second_guard-1),
    v_outcome_guard
  )=0 THEN
    RAISE EXCEPTION 'the second snapshot guard is not immediately downstream of the same-tenant outcome guard';
  END IF;

  v_after := pg_catalog.substr(v_after,1,v_second_guard-1)
    || v_identity_guard
    || pg_catalog.substr(v_after,v_second_guard+pg_catalog.length(v_guard));

  IF pg_catalog.strpos(v_after,v_return_replacement)=0 THEN
    IF pg_catalog.strpos(v_after,v_return_anchor)=0 THEN
      RAISE EXCEPTION 'decision-memory return anchor is missing';
    END IF;
    v_after := pg_catalog.replace(v_after,v_return_anchor,v_return_replacement);
  END IF;

  IF pg_catalog.strpos(v_after,v_identity_guard)=0
     OR pg_catalog.strpos(v_after,v_return_replacement)=0 THEN
    RAISE EXCEPTION 'decision-memory non-null projection invariants were not installed';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;

  ALTER FUNCTION public._decision_memory_snapshot(uuid,uuid) VOLATILE;
END
$assert_decision_memory_snapshot_return_invariants$;
COMMENT ON FUNCTION public._decision_memory_snapshot(uuid,uuid) IS
  'Returns NULL only when the requested snapshot primary key is absent. Once a same-tenant snapshot is found, disappearance of its identity or a NULL constructed projection raises an integrity exception instead of silently withholding the entire snapshot. Verified actualMetric still requires complete acceptable measurement and fully resolved tenant-owned source evidence.';

-- SOURCE: 20261120142000_decision_memory_snapshot_projection_rebuild.sql
CREATE OR REPLACE FUNCTION public._decision_memory_snapshot(
  p_organization_id uuid,
  p_decision_outcome_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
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
  v_actual_as_of timestamptz;
  v_actual_period jsonb;
  v_evidence_ids text[];
  v_resolved jsonb;
  v_actual_metric jsonb;
BEGIN
  -- The immutable snapshot is selected by both tenant and outcome identity.
  -- Its primary key, not FOUND state from a later query, is the existence signal.
  SELECT s.id, s.version, s.captured_at, s.payload
    INTO v_snapshot_id, v_version, v_captured_at, v_payload
    FROM public.decision_memory_snapshots AS s
   WHERE s.organization_id = p_organization_id
     AND s.decision_outcome_id = p_decision_outcome_id
   ORDER BY s.version DESC
   LIMIT 1;

  IF v_snapshot_id IS NULL THEN
    RETURN NULL;
  END IF;

  -- Resolve the measurement separately under the same organization boundary.
  SELECT o.measured_outcome
    INTO v_measured
    FROM public.decision_outcomes AS o
   WHERE o.id = p_decision_outcome_id
     AND o.organization_id = p_organization_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING
      ERRCODE = '23503',
      MESSAGE = 'decision-memory snapshot has no same-organization outcome';
  END IF;

  v_result := coalesce(v_payload, '{}'::jsonb) || pg_catalog.jsonb_build_object(
    'id', v_snapshot_id::text,
    'decisionId', p_decision_outcome_id::text,
    'version', v_version,
    'capturedAt', v_captured_at,
    'actualMetric', NULL
  );

  -- A source-backed actual is exposed only when the terminal measurement is
  -- explicitly verified, complete, acceptable and every evidence ID resolves
  -- to a same-tenant source record at or before the measurement's as-of time.
  IF v_measured IS NOT NULL
     AND pg_catalog.jsonb_typeof(v_measured) = 'object'
     AND pg_catalog.jsonb_typeof(v_measured->'evidenceIds') = 'array'
     AND pg_catalog.jsonb_typeof(v_measured->'period') = 'object'
     AND v_measured->>'status' = 'VERIFIED'
     AND v_measured->>'completeness' = 'COMPLETE'
     AND v_measured->>'quality' = 'ACCEPTABLE'
     AND nullif(v_measured->>'metricKey','') IS NOT NULL THEN
    BEGIN
      v_actual_as_of := (v_measured->>'asOf')::timestamptz;
      v_actual_period := v_measured->'period';
      v_evidence_ids := ARRAY(
        SELECT e.value #>> '{}'
          FROM pg_catalog.jsonb_array_elements(v_measured->'evidenceIds') AS e(value)
      );

      IF v_actual_as_of IS NOT NULL
         AND pg_catalog.cardinality(v_evidence_ids) > 0
         AND pg_catalog.cardinality(v_evidence_ids) = (
           SELECT pg_catalog.count(DISTINCT x)::integer
             FROM pg_catalog.unnest(v_evidence_ids) AS x
         ) THEN
        v_resolved := public._decision_memory_resolve_evidence(
          p_organization_id,
          v_evidence_ids,
          'dmactual:' || v_snapshot_id::text,
          v_actual_period,
          v_actual_as_of
        );

        IF pg_catalog.jsonb_typeof(v_resolved->'ids') = 'array'
           AND pg_catalog.jsonb_typeof(v_resolved->'records') = 'array'
           AND pg_catalog.jsonb_array_length(v_resolved->'ids') = pg_catalog.cardinality(v_evidence_ids)
           AND pg_catalog.jsonb_array_length(v_resolved->'records') = pg_catalog.cardinality(v_evidence_ids) THEN
          v_actual_metric := pg_catalog.jsonb_build_object(
            'id', 'decision-actual:' || p_decision_outcome_id::text,
            'key', v_measured->>'metricKey',
            'value', v_measured->'value',
            'unit', v_measured->>'unit',
            'currency', v_measured->>'currency',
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
              'transformations', pg_catalog.jsonb_build_array(
                'server-validated decision outcome measurement'
              )
            ),
            'warnings', '[]'::jsonb
          );

          -- Merge both calculated fields into the existing snapshot object atomically.
          -- Parenthesize the -> extraction: PostgreSQL otherwise groups the JSONB || operator
          -- with the extraction operator before selecting the records key.
          -- This avoids a second jsonb_set call turning the entire projection SQL NULL.
          v_result := v_result || pg_catalog.jsonb_build_object(
            'actualMetric', v_actual_metric,
            'evidenceRecords',
              (CASE
                WHEN pg_catalog.jsonb_typeof(v_result->'evidenceRecords') = 'array'
                  THEN v_result->'evidenceRecords'
                ELSE '[]'::jsonb
              END) || (v_resolved->'records')
          );
        END IF;
      END IF;
    EXCEPTION
      WHEN invalid_datetime_format OR datetime_field_overflow THEN
        -- Invalid timestamps remain withheld; unexpected SQL/runtime errors propagate.
        v_result := pg_catalog.jsonb_set(
          v_result, '{actualMetric}', 'null'::jsonb, true
        );
    END;
  END IF;

  IF v_result IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '22004',
      MESSAGE = 'decision-memory snapshot projection unexpectedly produced NULL';
  END IF;

  RETURN v_result;
END
$function$;
ALTER FUNCTION public._decision_memory_snapshot(uuid,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public._decision_memory_snapshot(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public._decision_memory_snapshot(uuid,uuid) TO postgres;
COMMENT ON FUNCTION public._decision_memory_snapshot(uuid,uuid) IS
  'Reads the latest immutable decision-memory snapshot by tenant and outcome key, then independently loads the same-tenant measured outcome. Returns source-backed actualMetric only for verified complete acceptable measurements whose full evidence set resolves to same-tenant source records no later than asOf. VOLATILE supports read-after-write; execution remains internal to postgres-owned security-definer command functions.';
DO $assert_snapshot_projection_contract$
DECLARE
  v_definition text := pg_catalog.pg_get_functiondef(
    'public._decision_memory_snapshot(uuid,uuid)'::regprocedure
  );
  v_provolatile "char";
  v_prosecdef boolean;
  v_owner text;
BEGIN
  SELECT p.provolatile,p.prosecdef,pg_catalog.pg_get_userbyid(p.proowner)
    INTO v_provolatile,v_prosecdef,v_owner
    FROM pg_catalog.pg_proc AS p
   WHERE p.oid='public._decision_memory_snapshot(uuid,uuid)'::regprocedure;

  IF v_provolatile IS DISTINCT FROM 'v'::"char"
     OR v_prosecdef IS DISTINCT FROM true
     OR v_owner IS DISTINCT FROM 'postgres'
     OR pg_catalog.strpos(v_definition,'s.organization_id = p_organization_id')=0
     OR pg_catalog.strpos(v_definition,'o.organization_id = p_organization_id')=0
     OR pg_catalog.strpos(v_definition,'VERIFIED')=0
     OR pg_catalog.strpos(v_definition,'_decision_memory_resolve_evidence')=0 THEN
    RAISE EXCEPTION 'decision-memory snapshot projection security/source contract is incomplete';
  END IF;
END
$assert_snapshot_projection_contract$;

-- SOURCE: 20261120143000_decision_memory_evidence_records_array_guard.sql
DO $normalize_decision_memory_evidence_records$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text)'
  );
  v_before text;
  v_after text;
  v_old_evidence_assignment text :=
    'coalesce(v_payload->''evidenceRecords'', ''[]''::jsonb) || v_actual_evidence_records';
  v_new_evidence_assignment text :=
    '(CASE WHEN pg_catalog.jsonb_typeof(v_payload->''evidenceRecords'') = ''array'' '
    || 'THEN v_payload->''evidenceRecords'' ELSE ''[]''::jsonb END) || v_actual_evidence_records';
  v_old_resolver_guard text :=
    'IF pg_catalog.jsonb_typeof(v_actual_resolved->''ids'') = ''array'''
    || pg_catalog.chr(10)
    || '           AND pg_catalog.jsonb_array_length(v_actual_resolved->''ids'') = pg_catalog.cardinality(v_actual_evidence_ids) THEN';
  v_new_resolver_guard text :=
    'IF pg_catalog.jsonb_typeof(v_actual_resolved->''ids'') = ''array'''
    || pg_catalog.chr(10)
    || '           AND pg_catalog.jsonb_array_length(v_actual_resolved->''ids'') = pg_catalog.cardinality(v_actual_evidence_ids)'
    || pg_catalog.chr(10)
    || '           AND pg_catalog.jsonb_typeof(v_actual_resolved->''records'') = ''array'''
    || pg_catalog.chr(10)
    || '           AND pg_catalog.jsonb_array_length(v_actual_resolved->''records'') = pg_catalog.cardinality(v_actual_evidence_ids) THEN';
  v_old_record_assignment text :=
    'v_actual_evidence_records := coalesce(v_actual_resolved->''records'', ''[]''::jsonb);';
  v_new_record_assignment text :=
    'v_actual_evidence_records := v_actual_resolved->''records'';';
  v_owner text;
  v_security_definer boolean;
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION 'save_decision_memory_snapshot(uuid,integer,jsonb,text,text) is required';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after,v_new_evidence_assignment)=0 THEN
    IF pg_catalog.strpos(v_after,v_old_evidence_assignment)=0 THEN
      RAISE EXCEPTION 'expected nullable evidenceRecords payload merge was not found';
    END IF;
    v_after := pg_catalog.replace(v_after,v_old_evidence_assignment,v_new_evidence_assignment);
  END IF;

  IF pg_catalog.strpos(v_after,v_new_resolver_guard)=0 THEN
    IF pg_catalog.strpos(v_after,v_old_resolver_guard)=0 THEN
      RAISE EXCEPTION 'expected source evidence resolver guard was not found';
    END IF;
    v_after := pg_catalog.replace(v_after,v_old_resolver_guard,v_new_resolver_guard);
  END IF;

  IF pg_catalog.strpos(v_after,v_new_record_assignment)=0 THEN
    IF pg_catalog.strpos(v_after,v_old_record_assignment)=0 THEN
      RAISE EXCEPTION 'expected resolved evidence-record assignment was not found';
    END IF;
    v_after := pg_catalog.replace(v_after,v_old_record_assignment,v_new_record_assignment);
  END IF;

  IF pg_catalog.strpos(v_after,v_new_evidence_assignment)=0
     OR pg_catalog.strpos(v_after,v_new_resolver_guard)=0
     OR pg_catalog.strpos(v_after,v_new_record_assignment)=0 THEN
    RAISE EXCEPTION 'decision-memory evidenceRecords array normalization was not fully installed';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;

  SELECT pg_catalog.pg_get_userbyid(p.proowner),p.prosecdef
    INTO v_owner,v_security_definer
    FROM pg_catalog.pg_proc AS p
   WHERE p.oid=v_signature;

  IF v_owner IS DISTINCT FROM 'postgres'
     OR v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'decision-memory save command owner/security boundary changed unexpectedly';
  END IF;
END
$normalize_decision_memory_evidence_records$;
DO $normalize_decision_memory_snapshot_projection_array$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public._decision_memory_snapshot(uuid,uuid)'
  );
  v_before text;
  v_after text;
  v_old_anchor text :=
    '    ''capturedAt'', v_captured_at,' || pg_catalog.chr(10)
    || '    ''actualMetric'', NULL' || pg_catalog.chr(10)
    || '  );';
  v_new_anchor text :=
    '    ''capturedAt'', v_captured_at,' || pg_catalog.chr(10)
    || '    ''actualMetric'', NULL,' || pg_catalog.chr(10)
    || '    ''evidenceRecords'',' || pg_catalog.chr(10)
    || '    CASE' || pg_catalog.chr(10)
    || '      WHEN pg_catalog.jsonb_typeof(v_payload->''evidenceRecords'') = ''array''' || pg_catalog.chr(10)
    || '        THEN v_payload->''evidenceRecords''' || pg_catalog.chr(10)
    || '      ELSE ''[]''::jsonb' || pg_catalog.chr(10)
    || '    END' || pg_catalog.chr(10)
    || '  );';
  v_owner text;
  v_security_definer boolean;
  v_volatility "char";
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION '_decision_memory_snapshot(uuid,uuid) is required';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after,v_new_anchor)=0 THEN
    IF pg_catalog.strpos(v_after,v_old_anchor)=0 THEN
      RAISE EXCEPTION 'snapshot payload evidenceRecords initializer was not found';
    END IF;
    v_after := pg_catalog.replace(v_after,v_old_anchor,v_new_anchor);
  END IF;

  IF pg_catalog.strpos(v_after,v_new_anchor)=0 THEN
    RAISE EXCEPTION 'snapshot evidenceRecords array initializer was not installed';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;

  SELECT pg_catalog.pg_get_userbyid(p.proowner),p.prosecdef,p.provolatile
    INTO v_owner,v_security_definer,v_volatility
    FROM pg_catalog.pg_proc AS p
   WHERE p.oid=v_signature;

  IF v_owner IS DISTINCT FROM 'postgres'
     OR v_security_definer IS DISTINCT FROM true
     OR v_volatility IS DISTINCT FROM 'v'::"char" THEN
    RAISE EXCEPTION 'snapshot projection owner, security-definer, or volatility contract changed';
  END IF;
END
$normalize_decision_memory_snapshot_projection_array$;
COMMENT ON FUNCTION public._decision_memory_snapshot(uuid,uuid) IS
  'Reads the latest immutable same-tenant decision-memory snapshot and source-backed measurement. The inherited evidenceRecords payload is normalized to a JSON array before any projection branch runs; source-backed records are appended only after complete same-tenant evidence resolution.';
COMMENT ON FUNCTION public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text) IS
  'Saves the immutable validated decision-memory payload and returns the source-backed actual metric with a guaranteed JSON-array evidenceRecords field. A JSON literal null in a prior payload is normalized to an empty array before appending resolved same-tenant evidence; source evidence must resolve completely. Existing SECURITY DEFINER owner and ACL boundary are preserved.';

-- SOURCE: 20261120144000_decision_memory_preserve_expected_evidence.sql
DO $preserve_expected_decision_memory_evidence$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text)'
  );
  v_before text;
  v_after text;
  v_reset_block text :=
    '  v_evidence_records := ''[]''::jsonb;' || pg_catalog.chr(10)
    || '  FOR v_item IN SELECT f.value FROM pg_catalog.jsonb_array_elements(p_snapshot->''facts'') f(value)';
  v_preserved_block text :=
    '  -- Preserve expectedMetric evidence resolved above; append fact evidence below.' || pg_catalog.chr(10)
    || '  FOR v_item IN SELECT f.value FROM pg_catalog.jsonb_array_elements(p_snapshot->''facts'') f(value)';
  v_old_expected_append text :=
    'v_evidence_records := v_evidence_records || v_expected_resolved->''records'';';
  v_expected_append text :=
    'v_evidence_records := v_evidence_records || (v_expected_resolved->''records'');';
  v_fact_append text :=
    'v_evidence_records := v_evidence_records || (v_resolved->''records'');';
  v_owner text;
  v_security_definer boolean;
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION 'save_decision_memory_snapshot(uuid,integer,jsonb,text,text) is required';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after,v_preserved_block)=0 THEN
    IF pg_catalog.strpos(v_after,v_reset_block)=0 THEN
      RAISE EXCEPTION 'expected evidence accumulator reset before fact processing was not found';
    END IF;
    v_after := pg_catalog.replace(v_after,v_reset_block,v_preserved_block);
  END IF;

  -- Parenthesize JSONB extraction: -> and || are equal-precedence,
  -- left-associative PostgreSQL operators.
  IF pg_catalog.strpos(v_after,v_expected_append)=0 THEN
    IF pg_catalog.strpos(v_after,v_old_expected_append)=0 THEN
      RAISE EXCEPTION 'expected metric evidence append expression was not found';
    END IF;
    v_after := pg_catalog.replace(v_after,v_old_expected_append,v_expected_append);
  END IF;

  IF pg_catalog.strpos(v_after,v_reset_block)>0
     OR pg_catalog.strpos(v_after,v_preserved_block)=0
     OR pg_catalog.strpos(v_after,v_old_expected_append)>0
     OR pg_catalog.strpos(v_after,v_expected_append)=0
     OR pg_catalog.strpos(v_after,v_fact_append)=0 THEN
    RAISE EXCEPTION 'expected and fact evidence are not both preserved by the decision-memory save command';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;

  SELECT pg_catalog.pg_get_userbyid(p.proowner),p.prosecdef
    INTO v_owner,v_security_definer
    FROM pg_catalog.pg_proc AS p
   WHERE p.oid=v_signature;

  IF v_owner IS DISTINCT FROM 'postgres'
     OR v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'decision-memory save command owner/security boundary changed unexpectedly';
  END IF;
END
$preserve_expected_decision_memory_evidence$;
DO $guard_decision_memory_source_evidence_arrays$
DECLARE
  v_signature regprocedure := pg_catalog.to_regprocedure(
    'public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text)'
  );
  v_before text;
  v_after text;
  v_old_expected_guard text :=
    '    IF pg_catalog.jsonb_array_length(v_expected_resolved->''ids'') <> pg_catalog.cardinality(v_expected_ids) THEN' || pg_catalog.chr(10)
    || '      RAISE EXCEPTION USING ERRCODE = ''42501'', MESSAGE = ''expected metric source set is incomplete or outside the active organization'';' || pg_catalog.chr(10)
    || '    END IF;';
  v_new_expected_guard text :=
    '    IF pg_catalog.jsonb_typeof(v_expected_resolved->''ids'') IS DISTINCT FROM ''array''' || pg_catalog.chr(10)
    || '       OR pg_catalog.jsonb_typeof(v_expected_resolved->''records'') IS DISTINCT FROM ''array'' THEN' || pg_catalog.chr(10)
    || '      RAISE EXCEPTION USING ERRCODE = ''42501'', MESSAGE = ''expected metric source resolver returned invalid evidence arrays'';' || pg_catalog.chr(10)
    || '    END IF;' || pg_catalog.chr(10)
    || '    IF pg_catalog.jsonb_array_length(v_expected_resolved->''ids'') <> pg_catalog.cardinality(v_expected_ids)' || pg_catalog.chr(10)
    || '       OR pg_catalog.jsonb_array_length(v_expected_resolved->''records'') <> pg_catalog.cardinality(v_expected_ids) THEN' || pg_catalog.chr(10)
    || '      RAISE EXCEPTION USING ERRCODE = ''42501'', MESSAGE = ''expected metric source set is incomplete or outside the active organization'';' || pg_catalog.chr(10)
    || '    END IF;';
  v_old_fact_guard text :=
    '    IF pg_catalog.jsonb_array_length(v_resolved->''ids'') <> pg_catalog.cardinality(v_statement_evidence) THEN' || pg_catalog.chr(10)
    || '      RAISE EXCEPTION USING ERRCODE = ''42501'', MESSAGE = ''one or more fact evidence records are missing, future-dated or outside the active organization'';' || pg_catalog.chr(10)
    || '    END IF;';
  v_new_fact_guard text :=
    '    IF pg_catalog.jsonb_typeof(v_resolved->''ids'') IS DISTINCT FROM ''array''' || pg_catalog.chr(10)
    || '       OR pg_catalog.jsonb_typeof(v_resolved->''records'') IS DISTINCT FROM ''array'' THEN' || pg_catalog.chr(10)
    || '      RAISE EXCEPTION USING ERRCODE = ''42501'', MESSAGE = ''fact evidence resolver returned invalid evidence arrays'';' || pg_catalog.chr(10)
    || '    END IF;' || pg_catalog.chr(10)
    || '    IF pg_catalog.jsonb_array_length(v_resolved->''ids'') <> pg_catalog.cardinality(v_statement_evidence)' || pg_catalog.chr(10)
    || '       OR pg_catalog.jsonb_array_length(v_resolved->''records'') <> pg_catalog.cardinality(v_statement_evidence) THEN' || pg_catalog.chr(10)
    || '      RAISE EXCEPTION USING ERRCODE = ''42501'', MESSAGE = ''one or more fact evidence records are missing, future-dated or outside the active organization'';' || pg_catalog.chr(10)
    || '    END IF;';
  v_owner text;
  v_security_definer boolean;
BEGIN
  IF v_signature IS NULL THEN
    RAISE EXCEPTION 'save_decision_memory_snapshot(uuid,integer,jsonb,text,text) is required';
  END IF;

  v_before := pg_catalog.pg_get_functiondef(v_signature);
  v_after := v_before;

  IF pg_catalog.strpos(v_after,v_new_expected_guard)=0 THEN
    IF pg_catalog.strpos(v_after,v_old_expected_guard)=0 THEN
      RAISE EXCEPTION 'expected metric evidence resolver guard was not found';
    END IF;
    v_after := pg_catalog.replace(v_after,v_old_expected_guard,v_new_expected_guard);
  END IF;

  IF pg_catalog.strpos(v_after,v_new_fact_guard)=0 THEN
    IF pg_catalog.strpos(v_after,v_old_fact_guard)=0 THEN
      RAISE EXCEPTION 'fact evidence resolver guard was not found';
    END IF;
    v_after := pg_catalog.replace(v_after,v_old_fact_guard,v_new_fact_guard);
  END IF;

  IF pg_catalog.strpos(v_after,v_old_expected_guard)>0
     OR pg_catalog.strpos(v_after,v_old_fact_guard)>0
     OR pg_catalog.strpos(v_after,v_new_expected_guard)=0
     OR pg_catalog.strpos(v_after,v_new_fact_guard)=0
     OR pg_catalog.strpos(v_after,'v_evidence_records := v_evidence_records || (v_expected_resolved->''records'');')=0
     OR pg_catalog.strpos(v_after,'v_evidence_records := v_evidence_records || (v_resolved->''records'');')=0 THEN
    RAISE EXCEPTION 'decision-memory source evidence array and append invariants were not installed';
  END IF;

  IF v_after IS DISTINCT FROM v_before THEN
    EXECUTE v_after;
  END IF;

  SELECT pg_catalog.pg_get_userbyid(p.proowner),p.prosecdef
    INTO v_owner,v_security_definer
    FROM pg_catalog.pg_proc AS p
   WHERE p.oid=v_signature;

  IF v_owner IS DISTINCT FROM 'postgres'
     OR v_security_definer IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'decision-memory save command owner/security boundary changed unexpectedly';
  END IF;
END
$guard_decision_memory_source_evidence_arrays$;
COMMENT ON FUNCTION public.save_decision_memory_snapshot(uuid,integer,jsonb,text,text) IS
  'Preserves expectedMetric source evidence and appends fact and measured-outcome evidence to the same immutable snapshot. All records remain server-resolved and tenant-scoped; the postgres-owned SECURITY DEFINER command and existing grants are retained.';

-- SOURCE: 20261120145000_executive_receivable_customer_identity_reassert.sql
CREATE OR REPLACE FUNCTION public.fetch_executive_receivable_customer_aging()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_now timestamptz := pg_catalog.transaction_timestamp();
  v_today date;
  v_items jsonb := '[]'::jsonb;
  v_total_groups integer := 0;
  v_unresolved integer := 0;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for customer receivable ageing';
  END IF;
  v_today := (v_now AT TIME ZONE 'UTC')::date;

  -- Posted credits reduce receivables only when the full source identity and currency reconcile.
  -- A malformed posted source must fail closed rather than disappear from the report.
  IF EXISTS (
    SELECT 1
      FROM public.customer_return_credit_memos cm
      LEFT JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
     WHERE cm.organization_id=v_org
       AND cm.status='posted'
       AND (
         ci.id IS NULL
         OR ci.customer_id IS DISTINCT FROM cm.customer_id
         OR ci.currency IS DISTINCT FROM cm.currency
       )
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='posted credit memo source, customer or currency does not reconcile to the receivables invoice';
  END IF;

  SELECT pg_catalog.count(*)::integer INTO v_unresolved
    FROM public.customer_invoices i
   WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid') AND i.issued_at<=v_now
     AND i.total_amount>coalesce((
       SELECT pg_catalog.sum(p.amount) FROM public.customer_payments p
        WHERE p.organization_id=v_org AND p.invoice_id=i.id AND p.paid_at<=v_now
     ),0)+coalesce((
       SELECT pg_catalog.sum(cm.total_amount) FROM public.customer_return_credit_memos cm
        WHERE cm.organization_id=v_org AND cm.invoice_id=i.id AND cm.customer_id=i.customer_id
          AND cm.status='posted' AND cm.posted_at<=v_now AND cm.currency=i.currency
     ),0)
     AND (pg_catalog.upper(coalesce(i.currency,'')) !~ '^[A-Z]{3}$'
       OR NOT EXISTS (SELECT 1 FROM public.customers owner_customer
         WHERE owner_customer.id=i.customer_id AND owner_customer.organization_id=i.organization_id
           AND coalesce(nullif(pg_catalog.btrim(owner_customer.business_name),''),nullif(pg_catalog.btrim(owner_customer.contact_name),'')) IS NOT NULL) OR i.due_at IS NULL);

  WITH paid AS (
    SELECT p.invoice_id,pg_catalog.sum(p.amount)::numeric(18,2) AS paid_amount,
           pg_catalog.array_agg('customer-payment:'||p.id::text ORDER BY p.paid_at,p.id) AS payment_evidence
      FROM public.customer_payments p
     WHERE p.organization_id=v_org AND p.paid_at<=v_now
     GROUP BY p.invoice_id
  ),
  credits AS (
    SELECT cm.invoice_id,
           pg_catalog.sum(cm.total_amount)::numeric(18,2) AS credited_amount,
           pg_catalog.array_agg('customer-return-credit-memo:'||cm.id::text ORDER BY cm.id) AS credit_evidence
      FROM public.customer_return_credit_memos cm
      JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
       AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org
       AND cm.status='posted'
       AND cm.posted_at<=v_now
       AND cm.currency=ci.currency
     GROUP BY cm.invoice_id
  ),
  balances AS (
    SELECT i.id,i.customer_id,coalesce(nullif(pg_catalog.btrim(owner_customer.business_name),''),nullif(pg_catalog.btrim(owner_customer.contact_name),'')) AS customer_name,
           pg_catalog.upper(coalesce(i.currency,'')) AS currency,i.due_at,
           greatest(i.total_amount-coalesce(p.paid_amount,0)-coalesce(c.credited_amount,0),0)::numeric(18,2) AS outstanding,
           coalesce(p.paid_amount,0)::numeric(18,2) AS paid_amount,
           coalesce(p.payment_evidence,ARRAY[]::text[]) AS payment_evidence,
           coalesce(c.credit_evidence,ARRAY[]::text[]) AS credit_evidence,
           CASE
             WHEN i.due_at IS NULL THEN 'UNKNOWN_DUE_DATE'
             WHEN (i.due_at AT TIME ZONE 'UTC')::date>=v_today THEN 'NOT_DUE'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=30 THEN 'OVERDUE_1_30'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=60 THEN 'OVERDUE_31_60'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=90 THEN 'OVERDUE_61_90'
             ELSE 'OVERDUE_90_PLUS'
           END AS aging_bucket,
           CASE WHEN i.due_at IS NULL THEN NULL ELSE greatest(v_today-(i.due_at AT TIME ZONE 'UTC')::date,0) END AS age_days
      FROM public.customer_invoices i
      JOIN public.customers owner_customer ON owner_customer.id=i.customer_id AND owner_customer.organization_id=i.organization_id
      LEFT JOIN paid p ON p.invoice_id=i.id
      LEFT JOIN credits c ON c.invoice_id=i.id
     WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid')
       AND i.issued_at<=v_now AND i.total_amount>coalesce(p.paid_amount,0)+coalesce(c.credited_amount,0)
  ),
  valid_balances AS (SELECT * FROM balances WHERE currency ~ '^[A-Z]{3}$'),
  bucket_totals AS (
    SELECT b.customer_id,b.currency,b.aging_bucket,pg_catalog.max(b.customer_name) AS customer_name,
           pg_catalog.count(*)::integer AS invoice_count,
           pg_catalog.sum(b.outstanding)::numeric(18,2) AS amount,
           pg_catalog.count(*) FILTER(WHERE b.paid_amount>0)::integer AS partially_paid_count,
           max(b.age_days)::integer AS oldest_age_days,
           (pg_catalog.array_agg('customer-invoice:'||b.id::text ORDER BY b.id))[1:25] AS invoice_evidence,
           coalesce((
             SELECT (pg_catalog.array_agg(DISTINCT x.evidence_id ORDER BY x.evidence_id))[1:25]
               FROM valid_balances vb
               CROSS JOIN LATERAL pg_catalog.unnest(vb.payment_evidence) AS x(evidence_id)
              WHERE vb.customer_id=b.customer_id
                AND vb.currency=b.currency AND vb.aging_bucket=b.aging_bucket
           ),ARRAY[]::text[]) AS payment_evidence,
           coalesce((
             SELECT (pg_catalog.array_agg(DISTINCT x.evidence_id ORDER BY x.evidence_id))[1:25]
               FROM valid_balances vb
               CROSS JOIN LATERAL pg_catalog.unnest(vb.credit_evidence) AS x(evidence_id)
              WHERE vb.customer_id=b.customer_id
                AND vb.currency=b.currency AND vb.aging_bucket=b.aging_bucket
           ),ARRAY[]::text[]) AS credit_evidence
      FROM valid_balances b GROUP BY b.customer_id,b.currency,b.aging_bucket
  ),
  customer_totals AS (
    SELECT b.customer_id,pg_catalog.max(b.customer_name) AS customer_name,b.currency,pg_catalog.sum(b.amount)::numeric(18,2) AS total_outstanding,
           coalesce(pg_catalog.sum(b.amount) FILTER(WHERE b.aging_bucket LIKE 'OVERDUE_%'),0)::numeric(18,2) AS overdue_amount,
           pg_catalog.sum(b.invoice_count)::integer AS invoice_count,
           pg_catalog.sum(b.partially_paid_count)::integer AS partially_paid_count,
           max(b.oldest_age_days)::integer AS oldest_age_days,
           pg_catalog.bool_or(b.aging_bucket='UNKNOWN_DUE_DATE') AS has_unknown_due_date
      FROM bucket_totals b GROUP BY b.customer_id,b.currency
  )
  SELECT pg_catalog.count(*)::integer INTO v_total_groups FROM customer_totals;

  WITH paid AS (
    SELECT p.invoice_id,pg_catalog.sum(p.amount)::numeric(18,2) AS paid_amount,
           pg_catalog.array_agg('customer-payment:'||p.id::text ORDER BY p.paid_at,p.id) AS payment_evidence
      FROM public.customer_payments p
     WHERE p.organization_id=v_org AND p.paid_at<=v_now GROUP BY p.invoice_id
  ),
  credits AS (
    SELECT cm.invoice_id,
           pg_catalog.sum(cm.total_amount)::numeric(18,2) AS credited_amount,
           pg_catalog.array_agg('customer-return-credit-memo:'||cm.id::text ORDER BY cm.id) AS credit_evidence
      FROM public.customer_return_credit_memos cm
      JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
       AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org
       AND cm.status='posted'
       AND cm.posted_at<=v_now
       AND cm.currency=ci.currency
     GROUP BY cm.invoice_id
  ),
  balances AS (
    SELECT i.id,i.customer_id,coalesce(nullif(pg_catalog.btrim(owner_customer.business_name),''),nullif(pg_catalog.btrim(owner_customer.contact_name),'')) AS customer_name,
           pg_catalog.upper(coalesce(i.currency,'')) AS currency,i.due_at,
           greatest(i.total_amount-coalesce(p.paid_amount,0)-coalesce(c.credited_amount,0),0)::numeric(18,2) AS outstanding,
           coalesce(p.paid_amount,0)::numeric(18,2) AS paid_amount,
           coalesce(p.payment_evidence,ARRAY[]::text[]) AS payment_evidence,
           coalesce(c.credit_evidence,ARRAY[]::text[]) AS credit_evidence,
           CASE
             WHEN i.due_at IS NULL THEN 'UNKNOWN_DUE_DATE'
             WHEN (i.due_at AT TIME ZONE 'UTC')::date>=v_today THEN 'NOT_DUE'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=30 THEN 'OVERDUE_1_30'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=60 THEN 'OVERDUE_31_60'
             WHEN v_today-(i.due_at AT TIME ZONE 'UTC')::date<=90 THEN 'OVERDUE_61_90'
             ELSE 'OVERDUE_90_PLUS'
           END AS aging_bucket,
           CASE WHEN i.due_at IS NULL THEN NULL ELSE greatest(v_today-(i.due_at AT TIME ZONE 'UTC')::date,0) END AS age_days
      FROM public.customer_invoices i
      JOIN public.customers owner_customer ON owner_customer.id=i.customer_id AND owner_customer.organization_id=i.organization_id
      LEFT JOIN paid p ON p.invoice_id=i.id
      LEFT JOIN credits c ON c.invoice_id=i.id
     WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid')
       AND i.issued_at<=v_now AND i.total_amount>coalesce(p.paid_amount,0)+coalesce(c.credited_amount,0)
  ),
  valid_balances AS (SELECT * FROM balances WHERE currency ~ '^[A-Z]{3}$'),
  bucket_totals AS (
    SELECT b.customer_id,b.currency,b.aging_bucket,pg_catalog.max(b.customer_name) AS customer_name,
           pg_catalog.count(*)::integer AS invoice_count,pg_catalog.sum(b.outstanding)::numeric(18,2) AS amount,
           pg_catalog.count(*) FILTER(WHERE b.paid_amount>0)::integer AS partially_paid_count,
           max(b.age_days)::integer AS oldest_age_days,
           (pg_catalog.array_agg('customer-invoice:'||b.id::text ORDER BY b.id))[1:25] AS invoice_evidence,
           coalesce((
             SELECT (pg_catalog.array_agg(DISTINCT x.evidence_id ORDER BY x.evidence_id))[1:25]
               FROM valid_balances vb
               CROSS JOIN LATERAL pg_catalog.unnest(vb.payment_evidence) AS x(evidence_id)
              WHERE vb.customer_id=b.customer_id
                AND vb.currency=b.currency AND vb.aging_bucket=b.aging_bucket
           ),ARRAY[]::text[]) AS payment_evidence,
           coalesce((
             SELECT (pg_catalog.array_agg(DISTINCT x.evidence_id ORDER BY x.evidence_id))[1:25]
               FROM valid_balances vb
               CROSS JOIN LATERAL pg_catalog.unnest(vb.credit_evidence) AS x(evidence_id)
              WHERE vb.customer_id=b.customer_id
                AND vb.currency=b.currency AND vb.aging_bucket=b.aging_bucket
           ),ARRAY[]::text[]) AS credit_evidence
      FROM valid_balances b GROUP BY b.customer_id,b.currency,b.aging_bucket
  ),
  customer_totals AS (
    SELECT b.customer_id,pg_catalog.max(b.customer_name) AS customer_name,b.currency,pg_catalog.sum(b.amount)::numeric(18,2) AS total_outstanding,
           coalesce(pg_catalog.sum(b.amount) FILTER(WHERE b.aging_bucket LIKE 'OVERDUE_%'),0)::numeric(18,2) AS overdue_amount,
           pg_catalog.sum(b.invoice_count)::integer AS invoice_count,
           pg_catalog.sum(b.partially_paid_count)::integer AS partially_paid_count,
           max(b.oldest_age_days)::integer AS oldest_age_days,
           pg_catalog.bool_or(b.aging_bucket='UNKNOWN_DUE_DATE') AS has_unknown_due_date
      FROM bucket_totals b GROUP BY b.customer_id,b.currency
  )
  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'customerId',t.customer_id,
      'customerName',coalesce(t.customer_name,'عميل غير محدد'),
      'customerNameStatus',CASE WHEN t.customer_name IS NULL THEN 'NEEDS_REVIEW' ELSE 'VERIFIED' END,
      'currency',t.currency,'totalOutstanding',t.total_outstanding::text,
      'overdueAmount',t.overdue_amount::text,'invoiceCount',t.invoice_count,
      'partiallyPaidCount',t.partially_paid_count,'oldestAgeDays',t.oldest_age_days,
      'status',CASE WHEN t.customer_name IS NULL OR t.has_unknown_due_date THEN 'NEEDS_REVIEW' ELSE 'VERIFIED' END,
      'agingBuckets',(
        SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
          'bucket',b.aging_bucket,'amount',b.amount::text,'invoiceCount',b.invoice_count,
          'partiallyPaidCount',b.partially_paid_count,'oldestAgeDays',b.oldest_age_days,
          'evidenceIds',to_jsonb(b.invoice_evidence||b.payment_evidence||b.credit_evidence)
        ) ORDER BY CASE b.aging_bucket
          WHEN 'NOT_DUE' THEN 0 WHEN 'OVERDUE_1_30' THEN 1 WHEN 'OVERDUE_31_60' THEN 2
          WHEN 'OVERDUE_61_90' THEN 3 WHEN 'OVERDUE_90_PLUS' THEN 4 ELSE 5 END),'[]'::jsonb)
          FROM bucket_totals b WHERE b.customer_id=t.customer_id AND b.currency=t.currency
      ),
      'asOf',v_now,'formulaId','receivables.customer-invoice-aging','formulaVersion','1.0.0',
      'calculatedAt',v_now,
      'warnings',CASE WHEN t.customer_name IS NULL THEN pg_catalog.jsonb_build_array('اسم العميل غير مثبت في مستند الفاتورة.')
        WHEN t.has_unknown_due_date THEN pg_catalog.jsonb_build_array('توجد فواتير مفتوحة بلا تاريخ استحقاق؛ عُرضت ضمن غير محدد.')
        ELSE '[]'::jsonb END
    ) ORDER BY t.currency,coalesce(t.overdue_amount,0) DESC,coalesce(t.customer_name,''),t.customer_id
  ),'[]'::jsonb) INTO v_items
    FROM (SELECT * FROM customer_totals
          ORDER BY currency,coalesce(overdue_amount,0) DESC,coalesce(customer_name,''),customer_id
          LIMIT 2000) t;

  RETURN pg_catalog.jsonb_build_object(
    'status',CASE WHEN v_unresolved>0 OR v_total_groups>2000 THEN 'PARTIAL' ELSE 'VERIFIED' END,
    'asOf',v_now,'totalGroups',v_total_groups,'returnedGroups',pg_catalog.jsonb_array_length(v_items),
    'unresolvedRows',v_unresolved,'complete',v_unresolved=0 AND v_total_groups<=2000,
    'formulaId','receivables.customer-invoice-aging','formulaVersion','1.0.0',
    'items',v_items,
    'warnings',CASE WHEN v_unresolved>0 OR v_total_groups>2000
      THEN pg_catalog.jsonb_build_array('توجد ذمم غير مكتملة أو تجاوز عدد مجموعات العملاء الحد المعروض؛ التغطية جزئية.')
      ELSE '[]'::jsonb END
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_executive_receivable_customer_aging() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_executive_receivable_customer_aging() TO authenticated;
NOTIFY pgrst, 'reload schema';

-- SOURCE: 20261120146000_price_grid_actual_tier_reassert.sql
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
REVOKE ALL ON FUNCTION public.save_product_price_grid(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_product_price_grid(jsonb) TO authenticated;
COMMENT ON FUNCTION public.save_product_price_grid(jsonb) IS
  'Atomic tenant-bound price-grid write over products.base_price and product_prices tier rows. Uses optimistic snapshots, row locks, all-or-nothing rollback, active pricing.edit_draft capability and append-only audit.';
DO $price_grid_contract$
DECLARE
  v_definition text;
BEGIN
  SELECT pg_catalog.pg_get_functiondef('public.save_product_price_grid(jsonb)'::regprocedure)
    INTO v_definition;
  IF v_definition NOT LIKE '%public.product_prices%'
     OR v_definition ~ 'p\.price_wholesale_of_wholesale|p\.price_wholesale|p\.price_retail'
     OR v_definition NOT LIKE '%pricing.edit_draft%' THEN
    RAISE EXCEPTION USING ERRCODE='55000',
      MESSAGE='price-grid writer contract must use product_prices and pricing.edit_draft, never retired products tier columns';
  END IF;
END
$price_grid_contract$;

-- SOURCE: 20261120150000_customer_return_credit_memo_reversal_maker_checker_v2.sql
ALTER TABLE public.accounting_return_credit_memo_reversals
  ALTER COLUMN reversed_at DROP NOT NULL,
  ALTER COLUMN reversed_at DROP DEFAULT,
  ADD COLUMN IF NOT EXISTS posted_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  ADD COLUMN IF NOT EXISTS posted_at timestamptz;
UPDATE public.accounting_return_credit_memo_reversals r
   SET posted_by_profile_id=m.reversed_by_profile_id,
       posted_at=m.reversed_at,
       reversed_at=m.reversed_at
  FROM public.customer_return_credit_memos m
 WHERE m.organization_id=r.organization_id
   AND m.id=r.credit_memo_id
   AND m.status='reversed'
   AND r.posted_by_profile_id IS NULL;
ALTER TABLE public.accounting_return_credit_memo_reversals
  ADD CONSTRAINT accounting_return_credit_memo_reversals_checker_pair_guard
  CHECK (
    (posted_by_profile_id IS NULL AND posted_at IS NULL AND reversed_at IS NULL)
    OR
    (posted_by_profile_id IS NOT NULL AND posted_at IS NOT NULL AND reversed_at IS NOT NULL)
  );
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
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('finance.journal.reverse') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance.journal.reverse capability required to prepare a return credit memo reversal';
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
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='this return credit memo already has an immutable reversal request';
    END IF;
    SELECT e.* INTO v_reversal FROM public.accounting_journal_entries e
     WHERE e.id=v_existing.reversal_journal_entry_id AND e.organization_id=v_org;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='recorded reversal journal is missing';
    END IF;
    IF v_memo.status='reversed' AND v_reversal.status='posted'
       AND v_existing.posted_by_profile_id IS NOT NULL
       AND v_existing.reversed_at IS NOT NULL THEN
      RETURN pg_catalog.jsonb_build_object(
        'credit_memo_id',v_memo.id,'memo_number',v_memo.memo_number,'status','reversed',
        'original_journal_entry_id',v_existing.original_journal_entry_id,
        'reversal_journal_entry_id',v_reversal.id,'reversal_journal_entry_number',v_reversal.entry_number::text,
        'reversal_status',v_reversal.status,'reason',v_existing.reason,'replayed',true
      );
    END IF;
    IF v_memo.status='posted' AND v_reversal.status='draft'
       AND v_existing.posted_by_profile_id IS NULL
       AND v_existing.posted_at IS NULL AND v_existing.reversed_at IS NULL THEN
      RETURN pg_catalog.jsonb_build_object(
        'credit_memo_id',v_memo.id,'memo_number',v_memo.memo_number,'status','reversal_pending',
        'original_journal_entry_id',v_existing.original_journal_entry_id,
        'reversal_journal_entry_id',v_reversal.id,'reversal_journal_entry_number',v_reversal.entry_number::text,
        'reversal_status',v_reversal.status,'reason',v_existing.reason,'replayed',true
      );
    END IF;
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='recorded reversal state does not reconcile with its source memo';
  END IF;

  IF v_memo.status<>'posted' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='only a posted return credit memo can begin reversal; void unposted drafts separately';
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
  IF v_original.created_by_profile_id IS NULL
     OR v_original.created_by_profile_id IS NOT DISTINCT FROM v_actor
     OR v_original.posted_by_profile_id IS NULL
     OR v_original.posted_by_profile_id IS NOT DISTINCT FROM v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='reversal maker must differ from the original journal creator and poster';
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
    v_org,(pg_catalog.now() AT TIME ZONE 'UTC')::date,'مسودة عكس إشعار دائن '||v_memo.memo_number,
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

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'accounting.customer_return_credit_memo_reversal_draft_created','customer_return_credit_memo',v_memo.id,
    pg_catalog.jsonb_build_object('status','posted','original_journal_entry_id',v_original.id),
    pg_catalog.jsonb_build_object('status','reversal_pending','reversal_journal_entry_id',v_reversal.id,
      'reversal_entry_number',v_reversal.entry_number::text,'reason',v_reason,'source_amount',v_memo.total_amount::text,
      'currency',v_memo.currency,'requires_independent_checker',true));
  RETURN pg_catalog.jsonb_build_object(
    'credit_memo_id',v_memo.id,'memo_number',v_memo.memo_number,'status','reversal_pending',
    'original_journal_entry_id',v_original.id,'reversal_journal_entry_id',v_reversal.id,
    'reversal_journal_entry_number',v_reversal.entry_number::text,'reversal_status','draft',
    'reason',v_reason,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.reverse_customer_return_credit_memo(uuid,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.reverse_customer_return_credit_memo(uuid,text,uuid) TO authenticated;
COMMENT ON FUNCTION public.reverse_customer_return_credit_memo(uuid,text,uuid) IS
  'Prepares one immutable source-linked counter-entry draft for a posted return credit memo. The maker differs from the original journal creator and poster; an independent finance checker must post it. No cash refund or stock movement is created.';
CREATE OR REPLACE FUNCTION public.post_customer_return_credit_memo_reversal(p_credit_memo_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_memo public.customer_return_credit_memos%ROWTYPE;
  v_link public.accounting_return_credit_memo_reversals%ROWTYPE;
  v_source public.accounting_return_credit_memo_postings%ROWTYPE;
  v_original public.accounting_journal_entries%ROWTYPE;
  v_reversal public.accounting_journal_entries%ROWTYPE;
  v_post_result jsonb;
  v_original_line_count integer;
  v_reversal_line_count integer;
  v_debit numeric(15,2);
  v_credit numeric(15,2);
  v_now timestamptz:=pg_catalog.now();
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('finance.journal.post') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance.journal.post capability required to post a return credit memo reversal';
  END IF;
  IF p_credit_memo_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo id is required';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':return-credit-memo-reversal:'||p_credit_memo_id::text,0)
  );
  SELECT m.* INTO v_memo FROM public.customer_return_credit_memos m
   WHERE m.id=p_credit_memo_id AND m.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='return credit memo not found in this organization';
  END IF;
  SELECT r.* INTO v_link FROM public.accounting_return_credit_memo_reversals r
   WHERE r.organization_id=v_org AND r.credit_memo_id=v_memo.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='no prepared return credit memo reversal exists';
  END IF;
  SELECT e.* INTO v_reversal FROM public.accounting_journal_entries e
   WHERE e.id=v_link.reversal_journal_entry_id AND e.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='prepared reversal journal is missing';
  END IF;

  IF v_memo.status='reversed' THEN
    IF v_reversal.status<>'posted' OR v_link.posted_by_profile_id IS NULL
       OR v_link.posted_at IS NULL OR v_link.reversed_at IS NULL
       OR v_memo.reversal_journal_entry_id IS DISTINCT FROM v_reversal.id THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='completed reversal evidence is inconsistent; manual reconciliation required';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'credit_memo_id',v_memo.id,'memo_number',v_memo.memo_number,'status','reversed',
      'original_journal_entry_id',v_link.original_journal_entry_id,
      'reversal_journal_entry_id',v_reversal.id,'reversal_journal_entry_number',v_reversal.entry_number::text,
      'reversal_status','posted','reason',v_link.reason,'replayed',true
    );
  END IF;
  IF v_memo.status<>'posted' OR v_reversal.status<>'draft'
     OR v_link.posted_by_profile_id IS NOT NULL OR v_link.posted_at IS NOT NULL OR v_link.reversed_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='return credit memo reversal is not awaiting an independent checker';
  END IF;
  IF v_link.created_by_profile_id IS NULL
     OR v_link.created_by_profile_id IS NOT DISTINCT FROM v_actor
     OR v_reversal.created_by_profile_id IS DISTINCT FROM v_link.created_by_profile_id THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='reversal posting requires a checker different from the reversal maker';
  END IF;

  SELECT sp.* INTO v_source FROM public.accounting_return_credit_memo_postings sp
   WHERE sp.organization_id=v_org AND sp.credit_memo_id=v_memo.id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='credit memo is missing its authoritative accounting source link';
  END IF;
  SELECT e.* INTO v_original FROM public.accounting_journal_entries e
   WHERE e.id=v_link.original_journal_entry_id AND e.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_original.id IS DISTINCT FROM v_source.journal_entry_id
     OR v_original.status<>'posted'
     OR v_original.source_type<>'customer_return_credit_memo'
     OR v_original.source_reference IS DISTINCT FROM v_memo.id::text
     OR v_original.created_by_profile_id IS NOT DISTINCT FROM v_link.created_by_profile_id
     OR v_original.posted_by_profile_id IS NOT DISTINCT FROM v_link.created_by_profile_id
     OR v_source.source_amount IS DISTINCT FROM v_memo.total_amount
     OR v_source.source_currency IS DISTINCT FROM v_memo.currency
     OR v_source.payload_fingerprint IS DISTINCT FROM v_memo.payload_fingerprint
     OR v_original.idempotency_key IS DISTINCT FROM v_source.idempotency_key
     OR v_reversal.source_type<>'adjustment'
     OR v_reversal.source_reference IS DISTINCT FROM 'customer-return-credit-memo-reversal:'||v_memo.id::text
     OR v_reversal.idempotency_key IS DISTINCT FROM v_link.idempotency_key
     OR v_reversal.payload_fingerprint IS DISTINCT FROM v_link.payload_fingerprint THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original credit memo and reversal source links do not reconcile';
  END IF;

  SELECT count(*)::integer,COALESCE(sum(l.debit),0)::numeric(15,2),COALESCE(sum(l.credit),0)::numeric(15,2)
    INTO v_original_line_count,v_debit,v_credit
    FROM public.accounting_journal_lines l
   WHERE l.organization_id=v_org AND l.journal_entry_id=v_original.id;
  IF v_original_line_count<2 OR v_debit<=0 OR v_debit<>v_credit
     OR v_debit IS DISTINCT FROM v_memo.total_amount OR v_credit IS DISTINCT FROM v_memo.total_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='original credit memo journal is not balanced to its source amount';
  END IF;
  SELECT count(*)::integer INTO v_reversal_line_count
    FROM public.accounting_journal_lines l
   WHERE l.organization_id=v_org AND l.journal_entry_id=v_reversal.id;
  IF v_reversal_line_count<>v_original_line_count
     OR EXISTS (
       SELECT 1
         FROM public.accounting_journal_lines original_line
         LEFT JOIN public.accounting_journal_lines reversal_line
           ON reversal_line.organization_id=original_line.organization_id
          AND reversal_line.journal_entry_id=v_reversal.id
          AND reversal_line.line_number=original_line.line_number
        WHERE original_line.organization_id=v_org AND original_line.journal_entry_id=v_original.id
          AND (reversal_line.journal_entry_id IS NULL
            OR reversal_line.account_id IS DISTINCT FROM original_line.account_id
            OR reversal_line.debit IS DISTINCT FROM original_line.credit
            OR reversal_line.credit IS DISTINCT FROM original_line.debit)
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='reversal journal lines are not an exact mirror of the original source journal';
  END IF;

  v_post_result:=public.post_general_journal_entry(v_reversal.id);
  IF pg_catalog.jsonb_typeof(v_post_result) IS DISTINCT FROM 'object'
     OR v_post_result->>'status' IS DISTINCT FROM 'posted' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ledger did not confirm independent reversal journal posting';
  END IF;

  UPDATE public.accounting_return_credit_memo_reversals
     SET posted_by_profile_id=v_actor,posted_at=v_now,reversed_at=v_now
   WHERE id=v_link.id AND organization_id=v_org
     AND posted_by_profile_id IS NULL AND posted_at IS NULL AND reversed_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='reversal checker state changed before commit; safely retry';
  END IF;
  UPDATE public.customer_return_credit_memos
     SET status='reversed',reversed_by_profile_id=v_actor,reversed_at=v_now,
         reversal_reason=v_link.reason,reversal_journal_entry_id=v_reversal.id
   WHERE id=v_memo.id AND organization_id=v_org AND status='posted';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='credit memo changed before reversal commit; safely retry';
  END IF;
  UPDATE public.customers
     SET current_balance=COALESCE(current_balance,0)+v_memo.total_amount,updated_at=v_now
   WHERE id=v_memo.customer_id AND organization_id=v_org;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='customer balance source could not be updated; reversal transaction rolled back';
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'accounting.customer_return_credit_memo_reversed','customer_return_credit_memo',v_memo.id,
    pg_catalog.jsonb_build_object('status','posted','journal_entry_id',v_original.id,'total_amount',v_memo.total_amount::text),
    pg_catalog.jsonb_build_object('status','reversed','reversal_journal_entry_id',v_reversal.id,
      'reversal_entry_number',v_reversal.entry_number::text,'reversal_maker_profile_id',v_link.created_by_profile_id,
      'reversal_checker_profile_id',v_actor,'reason',v_link.reason,'total_amount',v_memo.total_amount::text,'currency',v_memo.currency));
  RETURN pg_catalog.jsonb_build_object(
    'credit_memo_id',v_memo.id,'memo_number',v_memo.memo_number,'status','reversed',
    'original_journal_entry_id',v_original.id,'reversal_journal_entry_id',v_reversal.id,
    'reversal_journal_entry_number',v_reversal.entry_number::text,'reversal_status','posted',
    'reason',v_link.reason,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.post_customer_return_credit_memo_reversal(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.post_customer_return_credit_memo_reversal(uuid) TO authenticated;
COMMENT ON FUNCTION public.post_customer_return_credit_memo_reversal(uuid) IS
  'Posts a prepared return-credit-memo reversal only through a distinct finance.journal.post checker; verifies exact inverse lines, closes the memo and restores receivables once. No cash refund or stock movement.';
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
          'reversed_at',COALESCE(m.reversed_at,rev.reversed_at),
          'reversal_reason',COALESCE(m.reversal_reason,rev.reason),
          'reversal_journal_status',rj.status,
          'reversal_created_at',rev.created_at,
          'reversal_posted_at',rev.posted_at,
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

-- SOURCE: 20261120151000_finance_statement_line_exact_retry_closed_statement.sql
CREATE OR REPLACE FUNCTION public.record_finance_bank_statement_line(
  p_statement_id uuid,
  p_line_number integer,
  p_transaction_date date,
  p_external_reference text,
  p_description text,
  p_signed_amount numeric,
  p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_statement public.finance_bank_statements%ROWTYPE;
  v_existing public.finance_bank_statement_lines%ROWTYPE;
  v_row public.finance_bank_statement_lines%ROWTYPE;
  v_fingerprint text;
  v_line_count integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to record bank statement lines';
  END IF;
  SELECT s.* INTO v_statement FROM public.finance_bank_statements s
  WHERE s.id=p_statement_id AND s.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='bank statement is not available in this organization'; END IF;
  IF p_line_number IS NULL OR p_line_number NOT BETWEEN 1 AND 10000
     OR p_transaction_date IS NULL OR p_transaction_date NOT BETWEEN v_statement.period_from AND v_statement.period_to
     OR p_description IS NULL OR char_length(btrim(p_description)) NOT BETWEEN 2 AND 500
     OR p_external_reference IS NOT NULL AND char_length(p_external_reference)>160
     OR p_signed_amount IS NULL OR p_signed_amount=0
     OR p_signed_amount<>pg_catalog.trunc(p_signed_amount,2)
     OR p_signed_amount<=-10000000000000000 OR p_signed_amount>=10000000000000000
     OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='bank statement line is invalid';
  END IF;
  -- Serialize the idempotency key across statements and sessions. An exact retry
  -- must return the original committed row even after a statement has closed.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      'finance-bank-line-idem:'||v_org::text||':'||p_idempotency_key::text,0
    )
  );
  v_fingerprint:=md5(jsonb_build_object(
    'statement',p_statement_id,'line',p_line_number,'date',p_transaction_date,'reference',p_external_reference,
    'description',btrim(p_description),'amount',p_signed_amount
  )::text);
  SELECT l.* INTO v_existing FROM public.finance_bank_statement_lines l
  WHERE l.organization_id=v_org AND l.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint=v_fingerprint THEN
      RETURN jsonb_build_object('line_id',v_existing.id,'replayed',true);
    END IF;
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='bank statement line idempotency key conflicts with a different payload';
  END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_voids v
    WHERE v.organization_id=v_org AND v.statement_id=v_statement.id) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='voided bank statement is closed';
  END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_reconciliation_runs r
    WHERE r.organization_id=v_org AND r.statement_id=v_statement.id AND r.outcome='VERIFIED') THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='verified bank statement is immutable and closed';
  END IF;
  SELECT count(*)::integer INTO v_line_count FROM public.finance_bank_statement_lines l
  WHERE l.organization_id=v_org AND l.statement_id=v_statement.id;
  IF v_line_count>=10000 THEN RAISE EXCEPTION USING ERRCODE='54000',MESSAGE='bank statement line limit reached'; END IF;
  INSERT INTO public.finance_bank_statement_lines(
    organization_id,statement_id,line_number,transaction_date,external_reference,description,signed_amount,
    idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES(v_org,v_statement.id,p_line_number,p_transaction_date,nullif(btrim(coalesce(p_external_reference,'')),''),btrim(p_description),
    p_signed_amount,p_idempotency_key,v_fingerprint,v_actor)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.bank_statement_line_recorded','finance_bank_statement_line',v_row.id,'{}'::jsonb,
    jsonb_build_object('statement_id',v_row.statement_id,'line_number',v_row.line_number,'transaction_date',v_row.transaction_date,
      'reference',v_row.external_reference,'signed_amount',v_row.signed_amount));
  RETURN jsonb_build_object('line_id',v_row.id,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.record_finance_bank_statement_line(uuid,integer,date,text,text,numeric,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_finance_bank_statement_line(uuid,integer,date,text,text,numeric,uuid) TO authenticated;

-- SOURCE: 20261120152000_finance_opening_balance_exact_retry.sql
CREATE OR REPLACE FUNCTION public.submit_finance_cash_opening_balance(
  p_settlement_account_mapping_id uuid,
  p_evidence_id uuid,
  p_as_of_date date,
  p_opening_balance numeric,
  p_idempotency_key uuid
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_mapping public.purchase_supplier_payment_settlement_accounts%ROWTYPE;
  v_evidence public.finance_cash_account_evidence%ROWTYPE;
  v_fingerprint text;
  v_existing public.finance_cash_opening_balance_proposals%ROWTYPE;
  v_row public.finance_cash_opening_balance_proposals%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to submit an opening balance';
  END IF;

  IF p_settlement_account_mapping_id IS NULL OR p_evidence_id IS NULL OR p_as_of_date IS NULL
     OR p_as_of_date>(statement_timestamp() AT TIME ZONE 'UTC')::date
     OR p_opening_balance IS NULL
     OR p_opening_balance<>pg_catalog.trunc(p_opening_balance,2)
     OR p_opening_balance<=-10000000000000000
     OR p_opening_balance>=10000000000000000
     OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='opening balance submission is invalid';
  END IF;

  -- Serialize one request identity per organization. This lets a retry return the
  -- original proposal even after its account mapping has been disabled.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      v_org::text||':finance-opening-balance:'||p_idempotency_key::text,0
    )
  );

  SELECT p.* INTO v_existing
    FROM public.finance_cash_opening_balance_proposals p
   WHERE p.organization_id=v_org AND p.idempotency_key=p_idempotency_key
   FOR UPDATE;

  IF FOUND THEN
    v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
      'mapping',p_settlement_account_mapping_id,
      'evidence',p_evidence_id,
      'date',p_as_of_date,
      'amount',p_opening_balance,
      'currency',v_existing.currency
    )::text);

    IF v_existing.payload_fingerprint=v_fingerprint
       AND v_existing.settlement_account_mapping_id=p_settlement_account_mapping_id
       AND v_existing.evidence_id=p_evidence_id
       AND v_existing.as_of_date=p_as_of_date
       AND v_existing.opening_balance=p_opening_balance THEN
      RETURN pg_catalog.jsonb_build_object('proposal_id',v_existing.id,'replayed',true);
    END IF;

    RAISE EXCEPTION USING ERRCODE='23505',
      MESSAGE='opening balance idempotency key conflicts with another payload';
  END IF;

  SELECT m.* INTO v_mapping
    FROM public.purchase_supplier_payment_settlement_accounts m
   WHERE m.id=p_settlement_account_mapping_id
     AND m.organization_id=v_org
     AND m.is_active
   FOR SHARE;

  SELECT e.* INTO v_evidence
    FROM public.finance_cash_account_evidence e
   WHERE e.id=p_evidence_id
     AND e.organization_id=v_org
     AND e.settlement_account_mapping_id=p_settlement_account_mapping_id
     AND e.evidence_kind IN ('opening_balance','cash_count')
   FOR SHARE;

  IF v_mapping.id IS NULL OR v_evidence.id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='same-tenant opening evidence and active account mapping are required';
  END IF;

  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_object(
    'mapping',p_settlement_account_mapping_id,
    'evidence',p_evidence_id,
    'date',p_as_of_date,
    'amount',p_opening_balance,
    'currency',v_mapping.currency
  )::text);

  INSERT INTO public.finance_cash_opening_balance_proposals(
    organization_id,settlement_account_mapping_id,evidence_id,as_of_date,
    opening_balance,currency,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES(
    v_org,p_settlement_account_mapping_id,p_evidence_id,p_as_of_date,
    p_opening_balance,v_mapping.currency,p_idempotency_key,v_fingerprint,v_actor
  )
  RETURNING * INTO v_row;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES(
    v_org,v_actor,'finance.cash_opening_balance_submitted',
    'finance_cash_opening_balance_proposal',v_row.id,'{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'mapping_id',v_row.settlement_account_mapping_id,
      'as_of_date',v_row.as_of_date,
      'amount',v_row.opening_balance,
      'currency',v_row.currency,
      'evidence_id',v_row.evidence_id
    )
  );

  RETURN pg_catalog.jsonb_build_object('proposal_id',v_row.id,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.submit_finance_cash_opening_balance(uuid,uuid,date,numeric,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.submit_finance_cash_opening_balance(uuid,uuid,date,numeric,uuid) TO authenticated;
COMMENT ON FUNCTION public.submit_finance_cash_opening_balance(uuid,uuid,date,numeric,uuid) IS
  'Creates a source-backed same-tenant opening-balance proposal. Exact idempotent retries return the original proposal before mutable account/evidence state is revalidated; new writes still require an active account mapping and same-account evidence. It never posts a journal entry.';

-- SOURCE: 20261120153000_staff_product_freshness_projection.sql
DROP FUNCTION public.fetch_staff_catalog_products(uuid);
CREATE FUNCTION public.fetch_staff_catalog_products(p_product_id uuid DEFAULT NULL)
RETURNS TABLE(
  id uuid,
  category_id uuid,
  name text,
  name_en text,
  item_code text,
  sku text,
  barcode text,
  description text,
  unit text,
  status text,
  image_url text,
  created_at timestamptz,
  updated_at timestamptz,
  min_order_quantity integer,
  order_quantity_multiple integer,
  min_stock numeric,
  is_featured boolean,
  sort_order integer
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff role required for safe product catalog';
  END IF;

  SELECT p.organization_id
    INTO v_organization_id
    FROM public.profiles p
   WHERE p.id=public.current_profile_id()
     AND p.auth_user_id=auth.uid()
     AND p.is_active=true
     AND EXISTS (
       SELECT 1
       FROM public.user_roles r
       WHERE r.profile_id=p.id AND r.role IN ('admin','manager','staff')
     )
   ORDER BY p.created_at,p.id
   LIMIT 1;

  IF v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff role and organization required for safe product catalog';
  END IF;

  RETURN QUERY
    SELECT
      p.id,
      p.category_id,
      p.name::text,
      p.name_en::text,
      p.item_code::text,
      p.sku::text,
      p.barcode::text,
      p.description::text,
      p.unit::text,
      p.status::text,
      p.image_url::text,
      p.created_at,
      p.updated_at,
      p.min_order_quantity,
      p.order_quantity_multiple,
      p.min_stock::numeric,
      p.is_featured,
      p.sort_order::integer
    FROM public.products p
    WHERE p.organization_id=v_organization_id
      AND (p_product_id IS NULL OR p.id=p_product_id)
    ORDER BY p.name,p.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_staff_catalog_products(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_catalog_products(uuid) TO authenticated;
COMMENT ON FUNCTION public.fetch_staff_catalog_products(uuid) IS
  'Returns tenant-scoped operational product fields plus persisted updated_at. Omits base price, tier prices, cost and margins.';
NOTIFY pgrst, 'reload schema';
