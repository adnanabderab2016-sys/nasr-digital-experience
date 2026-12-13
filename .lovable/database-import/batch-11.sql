-- SOURCE: 20261106233100_executive_liquidity_command_center.sql
CREATE OR REPLACE FUNCTION public.fetch_executive_liquidity_workspace(
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_role text;
  v_now timestamptz := statement_timestamp();
  v_today date := (statement_timestamp() AT TIME ZONE 'UTC')::date;
  v_from date := coalesce(p_from, (statement_timestamp() AT TIME ZONE 'UTC')::date - 89);
  v_to date := coalesce(p_to, (statement_timestamp() AT TIME ZONE 'UTC')::date);
  v_cash_counts jsonb := '[]'::jsonb;
  v_cash_accounts jsonb := '[]'::jsonb;
  v_cash_movements jsonb := '[]'::jsonb;
  v_supplier_payables jsonb := '[]'::jsonb;
  v_receivables jsonb := '[]'::jsonb;
  v_unclassified_cash_lines integer := 0;
  v_unlinked_cash_expenses integer := 0;
  v_unlinked_customer_payments integer := 0;
  v_unresolved_receivables integer := 0;
  v_warnings jsonb := '[]'::jsonb;
  v_completeness text := 'COMPLETE';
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
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'finance permission required for executive liquidity workspace';
  END IF;

  IF v_from IS NULL OR v_to IS NULL OR v_from > v_to OR v_to > v_today OR (v_to - v_from) > 365 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'actual cash movement period must be valid, not future, and at most 366 days';
  END IF;

  -- Latest immutable count per shift/currency/phase. These are shift cash counts, not bank balances
  -- and must never be summed across shifts as an organization-wide cash balance.
  WITH ranked AS (
    SELECT
      c.id, c.shift_id, c.phase, c.currency, c.counted_amount, c.version, c.created_at,
      s.business_date, s.shift_label, s.organization_time_zone,
      row_number() OVER (
        PARTITION BY c.shift_id, c.currency, c.phase
        ORDER BY c.version DESC, c.created_at DESC, c.id DESC
      ) AS version_rank
    FROM public.operational_shift_cash_counts c
    JOIN public.operational_shifts s
      ON s.id = c.shift_id AND s.organization_id = c.organization_id
    WHERE c.organization_id = v_org
      AND c.created_at <= v_now
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id', q.id::text,
    'shift_id', q.shift_id::text,
    'shift_label', q.shift_label,
    'business_date', q.business_date::text,
    'organization_time_zone', q.organization_time_zone,
    'phase', q.phase,
    'currency', q.currency,
    'counted_amount', q.counted_amount::text,
    'version', q.version,
    'source_timestamp', q.created_at,
    'status', 'VERIFIED',
    'source_name', 'operational_shift_cash_counts',
    'evidence_id', 'cash-count:' || q.id::text
  ) ORDER BY q.business_date DESC, q.created_at DESC, q.currency, q.phase), '[]'::jsonb)
    INTO v_cash_counts
  FROM (
    SELECT * FROM ranked WHERE version_rank = 1
    ORDER BY business_date DESC, created_at DESC, currency, phase
    LIMIT 200
  ) q;

  -- Only source-linked, posted and balanced cash/bank movements with an unambiguous source currency.
  -- Manual/legacy journals without a currency column are excluded and disclosed separately below.
  WITH customer_moves AS (
    SELECT
      sp.id AS posting_id,
      sp.source_id,
      sp.journal_entry_id,
      sp.settlement_account_id AS account_id,
      sp.source_currency AS currency,
      p.paid_at AS movement_at,
      (p.paid_at AT TIME ZONE 'UTC')::date AS movement_date,
      sp.source_amount AS amount,
      'INFLOW'::text AS direction,
      'customer_payment'::text AS source_kind,
      'customer-payment:' || sp.source_id::text AS evidence_id
    FROM public.accounting_customer_source_postings sp
    JOIN public.customer_payments p
      ON p.id = sp.source_id AND p.organization_id = sp.organization_id
    JOIN public.customer_invoices i
      ON i.id = p.invoice_id AND i.organization_id = p.organization_id
    JOIN public.accounting_journal_entries e
      ON e.id = sp.journal_entry_id AND e.organization_id = sp.organization_id
    JOIN LATERAL (
      SELECT
        count(*)::integer AS line_count,
        coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
        coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
        coalesce(sum(l.debit) FILTER (WHERE l.account_id = sp.settlement_account_id),0)::numeric(18,2) AS settlement_debit,
        coalesce(sum(l.credit) FILTER (WHERE l.account_id = sp.receivable_account_id),0)::numeric(18,2) AS receivable_credit
      FROM public.accounting_journal_lines l
      WHERE l.organization_id = e.organization_id AND l.journal_entry_id = e.id
    ) lines ON lines.line_count = 2
      AND lines.debit_total = sp.source_amount
      AND lines.credit_total = sp.source_amount
      AND lines.settlement_debit = sp.source_amount
      AND lines.receivable_credit = sp.source_amount
    WHERE sp.organization_id = v_org
      AND sp.source_type = 'customer_payment'
      AND sp.posting_kind = 'original'
      AND sp.source_currency = i.currency
      AND e.status = 'posted'
      AND e.source_type = 'payment'
      AND e.source_reference = p.id::text
      AND p.paid_at <= v_now
      AND NOT EXISTS (
        SELECT 1 FROM public.accounting_journal_reversals reversal
        WHERE reversal.organization_id = e.organization_id
          AND (reversal.original_journal_entry_id = e.id OR reversal.reversal_journal_entry_id = e.id)
      )
      AND NOT EXISTS (
        SELECT 1
        FROM public.accounting_customer_source_postings reverse_posting
        JOIN public.accounting_journal_entries reverse_journal
          ON reverse_journal.id = reverse_posting.journal_entry_id
         AND reverse_journal.organization_id = reverse_posting.organization_id
        WHERE reverse_posting.organization_id = sp.organization_id
          AND reverse_posting.source_type = 'customer_payment'
          AND reverse_posting.source_id = sp.source_id
          AND reverse_posting.posting_kind = 'reversal'
          AND reverse_journal.status = 'posted'
      )
  ),
  supplier_moves AS (
    SELECT
      d.id AS posting_id,
      p.id AS source_id,
      d.journal_entry_id,
      p.settlement_account_id AS account_id,
      p.currency,
      (p.payment_date::timestamp AT TIME ZONE 'UTC') AS movement_at,
      p.payment_date AS movement_date,
      p.amount,
      'OUTFLOW'::text AS direction,
      'supplier_payment'::text AS source_kind,
      'supplier-payment:' || p.id::text AS evidence_id
    FROM public.purchase_supplier_payment_accounting_drafts d
    JOIN public.purchase_supplier_payments p
      ON p.id = d.payment_id AND p.organization_id = d.organization_id
    JOIN public.accounting_journal_entries e
      ON e.id = d.journal_entry_id AND e.organization_id = d.organization_id
    JOIN LATERAL (
      SELECT
        count(*)::integer AS line_count,
        coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
        coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
        coalesce(sum(l.debit) FILTER (WHERE l.account_id = p.payable_account_id),0)::numeric(18,2) AS payable_debit,
        coalesce(sum(l.credit) FILTER (WHERE l.account_id = p.settlement_account_id),0)::numeric(18,2) AS settlement_credit
      FROM public.accounting_journal_lines l
      WHERE l.organization_id = e.organization_id AND l.journal_entry_id = e.id
    ) lines ON lines.line_count = 2
      AND lines.debit_total = p.amount
      AND lines.credit_total = p.amount
      AND lines.payable_debit = p.amount
      AND lines.settlement_credit = p.amount
    WHERE d.organization_id = v_org
      AND d.source_amount = p.amount
      AND d.currency = p.currency
      AND d.payable_account_id = p.payable_account_id
      AND d.settlement_account_id = p.settlement_account_id
      AND p.status = 'journal_draft_created'
      AND e.status = 'posted'
      AND e.source_type = 'purchase_supplier_payment'
      AND e.source_reference = p.payment_number::text
      AND e.entry_date <= v_today
      AND NOT EXISTS (
        SELECT 1 FROM public.accounting_journal_reversals reversal
        WHERE reversal.organization_id = e.organization_id
          AND (reversal.original_journal_entry_id = e.id OR reversal.reversal_journal_entry_id = e.id)
      )
  ),
  expense_moves AS (
    SELECT
      sp.id AS posting_id,
      ce.id AS source_id,
      sp.journal_entry_id,
      sp.settlement_account_id AS account_id,
      sp.source_currency AS currency,
      (ce.expense_date::timestamp AT TIME ZONE 'UTC') AS movement_at,
      ce.expense_date AS movement_date,
      sp.source_amount AS amount,
      'OUTFLOW'::text AS direction,
      'cash_expense'::text AS source_kind,
      'cash-expense:' || ce.id::text AS evidence_id
    FROM public.accounting_source_postings sp
    JOIN public.cash_expenses ce
      ON ce.id = sp.source_id AND ce.organization_id = sp.organization_id
    JOIN public.accounting_journal_entries e
      ON e.id = sp.journal_entry_id AND e.organization_id = sp.organization_id
    JOIN LATERAL (
      SELECT
        count(*)::integer AS line_count,
        coalesce(sum(l.debit),0)::numeric(18,2) AS debit_total,
        coalesce(sum(l.credit),0)::numeric(18,2) AS credit_total,
        coalesce(sum(l.debit) FILTER (WHERE l.account_id = sp.expense_account_id),0)::numeric(18,2) AS expense_debit,
        coalesce(sum(l.credit) FILTER (WHERE l.account_id = sp.settlement_account_id),0)::numeric(18,2) AS settlement_credit
      FROM public.accounting_journal_lines l
      WHERE l.organization_id = e.organization_id AND l.journal_entry_id = e.id
    ) lines ON lines.line_count = 2
      AND lines.debit_total = sp.source_amount
      AND lines.credit_total = sp.source_amount
      AND lines.expense_debit = sp.source_amount
      AND lines.settlement_credit = sp.source_amount
    WHERE sp.organization_id = v_org
      AND sp.source_type = 'cash_expense'
      AND sp.posting_kind = 'original'
      AND ce.status = 'posted'
      AND ce.amount = sp.source_amount
      AND ce.currency = sp.source_currency
      AND e.status = 'posted'
      AND e.source_type = 'cash_expense'
      AND e.source_reference = ce.id::text
      AND NOT EXISTS (
        SELECT 1 FROM public.accounting_journal_reversals reversal
        WHERE reversal.organization_id = e.organization_id
          AND (reversal.original_journal_entry_id = e.id OR reversal.reversal_journal_entry_id = e.id)
      )
      AND NOT EXISTS (
        SELECT 1
        FROM public.accounting_source_postings reverse_posting
        JOIN public.accounting_journal_entries reverse_journal
          ON reverse_journal.id = reverse_posting.journal_entry_id
         AND reverse_journal.organization_id = reverse_posting.organization_id
        WHERE reverse_posting.organization_id = sp.organization_id
          AND reverse_posting.source_type = 'cash_expense'
          AND reverse_posting.source_id = sp.source_id
          AND reverse_posting.posting_kind = 'reversal'
          AND reverse_journal.status = 'posted'
      )
  ),
  movement_rows AS (
    SELECT * FROM customer_moves
    UNION ALL
    SELECT * FROM supplier_moves
    UNION ALL
    SELECT * FROM expense_moves
  ),
  scoped_movements AS (
    SELECT *
    FROM movement_rows
    WHERE movement_date BETWEEN v_from AND v_to
  ),
  movement_totals AS (
    SELECT
      account_id,
      currency,
      coalesce(sum(amount) FILTER (WHERE direction = 'INFLOW'),0)::numeric(18,2) AS inflows,
      coalesce(sum(amount) FILTER (WHERE direction = 'OUTFLOW'),0)::numeric(18,2) AS outflows,
      (coalesce(sum(amount) FILTER (WHERE direction = 'INFLOW'),0)
       - coalesce(sum(amount) FILTER (WHERE direction = 'OUTFLOW'),0))::numeric(18,2) AS net_movement,
      count(*)::integer AS movement_count,
      max(movement_at) AS last_movement_at,
      (array_agg(DISTINCT evidence_id ORDER BY evidence_id))[1:25] AS evidence_ids,
      array_agg(DISTINCT source_kind ORDER BY source_kind) AS source_kinds
    FROM scoped_movements
    GROUP BY account_id, currency
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'account_id', t.account_id::text,
    'account_code', a.code,
    'account_name', a.name,
    'display_name', coalesce(m.display_name, a.name),
    'settlement_kind', coalesce(m.settlement_kind, 'unclassified'),
    'currency', t.currency,
    'period_from', v_from::text,
    'period_to', v_to::text,
    'as_of', v_now,
    'inflows', t.inflows::text,
    'outflows', t.outflows::text,
    'net_movement', t.net_movement::text,
    'movement_count', t.movement_count,
    'last_movement_at', t.last_movement_at,
    'source_kinds', to_jsonb(t.source_kinds),
    'evidence_ids', to_jsonb(t.evidence_ids),
    'status', 'NEEDS_REVIEW',
    'formula_id', 'cash.account-source-movements',
    'formula_version', '1.0.0',
    'calculated_at', v_now,
    'warnings', CASE WHEN m.settlement_kind IS NULL
      THEN jsonb_build_array('هذا الحساب غير مربوط بتصنيف صندوق/بنك معتمد. الحركة لا تمثل رصيد الحساب؛ لا يوجد رصيد افتتاحي/كشف بنك مطابق مثبت في المصدر.')
      ELSE jsonb_build_array('هذه حركة مصدرية للفترة وليست رصيد الحساب؛ لا يوجد رصيد افتتاحي/كشف بنك مطابق مثبت في المصدر.')
    END
  ) ORDER BY t.currency, a.code, t.account_id), '[]'::jsonb)
    INTO v_cash_movements
  FROM movement_totals t
  JOIN public.accounting_accounts a
    ON a.id = t.account_id AND a.organization_id = v_org
  LEFT JOIN LATERAL (
    SELECT m.display_name, m.settlement_kind
    FROM public.purchase_supplier_payment_settlement_accounts m
    WHERE m.organization_id = v_org
      AND m.accounting_account_id = t.account_id
      AND m.currency = t.currency
      AND m.is_active
    ORDER BY m.created_at DESC, m.id DESC
    LIMIT 1
  ) m ON true;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'account_id', q.account_id::text,
    'account_code', q.code,
    'account_name', q.name,
    'display_name', q.display_name,
    'settlement_kind', q.settlement_kind,
    'currency', q.currency,
    'balance', NULL,
    'balance_status', 'UNAVAILABLE',
    'movement_from', v_from::text,
    'movement_to', v_to::text,
    'as_of', v_now,
    'source_name', 'purchase_supplier_payment_settlement_accounts'
  ) ORDER BY q.currency, q.code, q.account_id), '[]'::jsonb)
    INTO v_cash_accounts
  FROM (
    SELECT DISTINCT ON (m.accounting_account_id, m.currency)
      m.accounting_account_id AS account_id, a.code, a.name,
      m.display_name, m.settlement_kind, m.currency
    FROM public.purchase_supplier_payment_settlement_accounts m
    JOIN public.accounting_accounts a
      ON a.id = m.accounting_account_id AND a.organization_id = m.organization_id
    WHERE m.organization_id = v_org AND m.is_active AND a.is_active
    ORDER BY m.accounting_account_id, m.currency, m.created_at DESC, m.id DESC
  ) q;

  -- Supplier payable = posted receipt journal less posted credit notes and independently verified,
  -- posted supplier-payment allocations. Reserved/draft payments are disclosed separately.
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'supplier_id', q.supplier_id::text,
    'supplier_name', q.supplier_name,
    'currency', q.currency,
    'receipt_count', q.receipt_count,
    'posted_payable', CASE WHEN q.invalid_rows > 0 THEN NULL ELSE q.posted_payable::text END,
    'reserved_payment_amount', q.reserved_payment_amount::text,
    'last_receipt_date', q.last_receipt_date::text,
    'as_of', v_now,
    'status', CASE WHEN q.invalid_rows > 0 THEN 'NEEDS_REVIEW' ELSE 'VERIFIED' END,
    'formula_id', 'supplier.posted-receipts-minus-posted-settlements',
    'formula_version', '1.0.0',
    'calculated_at', v_now,
    'evidence_ids', to_jsonb(q.evidence_ids),
    'due_date_status', 'SEE_VERIFIED_CASHFLOW_SCHEDULE',
    'warnings', CASE WHEN q.invalid_rows > 0
      THEN jsonb_build_array('توجد قيود مورد غير متطابقة؛ راجع المصدر قبل اعتماد الإجمالي.','تاريخ الاستحقاق الموثق يُحفظ في سجل أدلة مستقل ويُعرض عبر جدول التدفقات المستقبلية.')
      ELSE jsonb_build_array('الالتزام مثبت من إيصالات مستلمة وقيود مرحلة وتسويات مستقلة. يُراجع تاريخ الاستحقاق في جدول التدفقات المستقبلية ذي الدليل المستقل.')
    END
  ) ORDER BY q.currency, q.supplier_name, q.supplier_id), '[]'::jsonb)
    INTO v_supplier_payables
  FROM (
    SELECT
      r.supplier_id,
      r.supplier_name,
      r.currency,
      count(*)::integer AS receipt_count,
      sum(r.outstanding_payable)::numeric(18,2) AS posted_payable,
      sum(greatest(r.reserved_payment_total - r.posted_payment_total,0))::numeric(18,2) AS reserved_payment_amount,
      max(r.receipt_date) AS last_receipt_date,
      count(*) FILTER (WHERE r.outstanding_payable < 0 OR r.available_to_allocate < 0)::integer AS invalid_rows,
      (array_agg(DISTINCT 'supplier-receipt-journal:' || r.source_journal_entry_id::text ORDER BY 'supplier-receipt-journal:' || r.source_journal_entry_id::text))[1:25] AS evidence_ids
    FROM public.supplier_payment_open_receipts(v_org, NULL, NULL) r
    WHERE r.receipt_date <= v_today
    GROUP BY r.supplier_id, r.supplier_name, r.currency
  ) q;

  -- Customer receivables are reduced by recorded payments against the same invoice, including partial payments.
  -- Missing due dates/currencies are counted as unresolved rather than silently assigned to an aging bucket.
  WITH paid AS (
    SELECT p.invoice_id, sum(p.amount)::numeric(18,2) AS paid_amount,
           array_agg('customer-payment:' || p.id::text ORDER BY p.paid_at, p.id) AS payment_evidence
    FROM public.customer_payments p
    WHERE p.organization_id = v_org AND p.paid_at <= v_now
    GROUP BY p.invoice_id
  ),
  invoice_balances AS (
    SELECT
      i.id, i.currency, i.due_at,
      greatest(i.total_amount - coalesce(p.paid_amount,0),0)::numeric(18,2) AS outstanding,
      coalesce(p.paid_amount,0)::numeric(18,2) AS paid_amount,
      coalesce(p.payment_evidence,ARRAY[]::text[]) AS payment_evidence,
      CASE
        WHEN i.due_at IS NULL THEN 'UNKNOWN_DUE_DATE'
        WHEN (i.due_at AT TIME ZONE 'UTC')::date >= v_today THEN 'NOT_DUE'
        WHEN v_today - (i.due_at AT TIME ZONE 'UTC')::date <= 30 THEN 'OVERDUE_1_30'
        WHEN v_today - (i.due_at AT TIME ZONE 'UTC')::date <= 60 THEN 'OVERDUE_31_60'
        WHEN v_today - (i.due_at AT TIME ZONE 'UTC')::date <= 90 THEN 'OVERDUE_61_90'
        ELSE 'OVERDUE_90_PLUS'
      END AS aging_bucket
    FROM public.customer_invoices i
    LEFT JOIN paid p ON p.invoice_id = i.id
    WHERE i.organization_id = v_org
      AND i.status IN ('issued','partially_paid')
      AND i.issued_at <= v_now
      AND i.total_amount > coalesce(p.paid_amount,0)
  ),
  unresolved AS (
    SELECT count(*)::integer AS row_count
    FROM invoice_balances
    WHERE coalesce(currency,'') !~ '^[A-Z]{3}$'
       OR aging_bucket = 'UNKNOWN_DUE_DATE'
  ),
  valid_balances AS (
    SELECT *
    FROM invoice_balances
    WHERE currency ~ '^[A-Z]{3}$'
  ),
  bucket_totals AS (
    SELECT
      currency, aging_bucket,
      count(*)::integer AS invoice_count,
      sum(outstanding)::numeric(18,2) AS amount,
      count(*) FILTER (WHERE paid_amount > 0)::integer AS partially_paid_count,
      (array_agg('customer-invoice:' || id::text ORDER BY id))[1:25] AS invoice_evidence,
      coalesce((
        SELECT (array_agg(DISTINCT payment_rows.evidence_id ORDER BY payment_rows.evidence_id))[1:25]
        FROM valid_balances payment_balance
        CROSS JOIN LATERAL unnest(payment_balance.payment_evidence) AS payment_rows(evidence_id)
        WHERE payment_balance.currency = current_balance.currency
          AND payment_balance.aging_bucket = current_balance.aging_bucket
      ), ARRAY[]::text[]) AS payment_evidence
    FROM valid_balances current_balance
    GROUP BY currency, aging_bucket
  ),
  currency_totals AS (
    SELECT currency,
      sum(amount)::numeric(18,2) AS total_outstanding,
      sum(amount) FILTER (WHERE aging_bucket = 'NOT_DUE')::numeric(18,2) AS not_due_amount,
      sum(amount) FILTER (WHERE aging_bucket LIKE 'OVERDUE_%')::numeric(18,2) AS overdue_amount,
      sum(invoice_count)::integer AS invoice_count,
      sum(partially_paid_count)::integer AS partially_paid_count
    FROM bucket_totals
    GROUP BY currency
  )
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'currency', totals.currency,
    'total_outstanding', totals.total_outstanding::text,
    'not_due_amount', coalesce(totals.not_due_amount,0)::numeric(18,2)::text,
    'overdue_amount', coalesce(totals.overdue_amount,0)::numeric(18,2)::text,
    'invoice_count', totals.invoice_count,
    'partially_paid_count', totals.partially_paid_count,
    'aging_buckets', (
      SELECT coalesce(jsonb_agg(jsonb_build_object(
        'bucket', bucket.aging_bucket,
        'amount', bucket.amount::text,
        'invoice_count', bucket.invoice_count,
        'partially_paid_count', bucket.partially_paid_count,
        'evidence_ids', to_jsonb(bucket.invoice_evidence || bucket.payment_evidence)
      ) ORDER BY CASE bucket.aging_bucket
        WHEN 'NOT_DUE' THEN 0 WHEN 'OVERDUE_1_30' THEN 1 WHEN 'OVERDUE_31_60' THEN 2
        WHEN 'OVERDUE_61_90' THEN 3 ELSE 4 END), '[]'::jsonb)
      FROM bucket_totals bucket WHERE bucket.currency = totals.currency
    ),
    'as_of', v_now,
    'status', CASE WHEN (SELECT row_count FROM unresolved) > 0 THEN 'NEEDS_REVIEW' ELSE 'VERIFIED' END,
    'formula_id', 'receivables.invoice-balance-and-due-aging',
    'formula_version', '1.0.0',
    'calculated_at', v_now,
    'warnings', CASE WHEN (SELECT row_count FROM unresolved) > 0
      THEN jsonb_build_array('بعض الذمم المفتوحة بلا تاريخ استحقاق أو برمز عملة غير صالح؛ الإجمالي قد يكون جزئياً.')
      ELSE '[]'::jsonb
    END
  ) ORDER BY totals.currency), '[]'::jsonb)
    INTO v_receivables
  FROM currency_totals totals;

  -- Legacy/manual journals can affect cash accounts without currency attribution.
  -- Do not fold them into a currency total or present source-linked movement as a complete balance.
  SELECT count(*)::integer
    INTO v_unclassified_cash_lines
  FROM public.accounting_journal_lines l
  JOIN public.accounting_journal_entries e
    ON e.id = l.journal_entry_id AND e.organization_id = l.organization_id
  WHERE l.organization_id = v_org
    AND e.status = 'posted'
    AND e.entry_date BETWEEN v_from AND v_to
    AND e.source_type IN ('manual','adjustment','onyx_import')
    AND l.account_id IN (
      SELECT m.accounting_account_id
      FROM public.purchase_supplier_payment_settlement_accounts m
      WHERE m.organization_id = v_org
      UNION
      SELECT sp.settlement_account_id
      FROM public.accounting_source_postings sp
      WHERE sp.organization_id = v_org AND sp.source_type = 'cash_expense'
      UNION
      SELECT sp.settlement_account_id
      FROM public.accounting_customer_source_postings sp
      WHERE sp.organization_id = v_org AND sp.source_type = 'customer_payment'
      UNION
      SELECT d.settlement_account_id
      FROM public.purchase_supplier_payment_accounting_drafts d
      WHERE d.organization_id = v_org
    );

  SELECT count(*)::integer
    INTO v_unlinked_cash_expenses
  FROM public.cash_expenses ce
  WHERE ce.organization_id = v_org
    AND ce.status = 'posted'
    AND ce.expense_date BETWEEN v_from AND v_to
    AND NOT EXISTS (
      SELECT 1
      FROM public.accounting_source_postings sp
      JOIN public.accounting_journal_entries e
        ON e.id = sp.journal_entry_id AND e.organization_id = sp.organization_id
      WHERE sp.organization_id = ce.organization_id
        AND sp.source_type = 'cash_expense'
        AND sp.source_id = ce.id
        AND sp.posting_kind = 'original'
        AND e.status = 'posted'
    );

  SELECT count(*)::integer
    INTO v_unlinked_customer_payments
  FROM public.customer_payments p
  JOIN public.customer_invoices i
    ON i.id = p.invoice_id AND i.organization_id = p.organization_id
  WHERE p.organization_id = v_org
    AND p.paid_at <= v_now
    AND p.paid_at::date BETWEEN v_from AND v_to
    AND NOT EXISTS (
      SELECT 1
      FROM public.accounting_customer_source_postings sp
      JOIN public.accounting_journal_entries e
        ON e.id = sp.journal_entry_id AND e.organization_id = sp.organization_id
      WHERE sp.organization_id = p.organization_id
        AND sp.source_type = 'customer_payment'
        AND sp.source_id = p.id
        AND sp.posting_kind = 'original'
        AND e.status = 'posted'
    );

  SELECT count(*)::integer
    INTO v_unresolved_receivables
  FROM public.customer_invoices i
  LEFT JOIN (
    SELECT p.invoice_id, sum(p.amount)::numeric(18,2) AS paid_amount
    FROM public.customer_payments p
    WHERE p.organization_id = v_org AND p.paid_at <= v_now
    GROUP BY p.invoice_id
  ) paid ON paid.invoice_id = i.id
  WHERE i.organization_id = v_org
    AND i.status IN ('issued','partially_paid')
    AND i.issued_at <= v_now
    AND i.total_amount > coalesce(paid.paid_amount,0)
    AND (coalesce(i.currency,'') !~ '^[A-Z]{3}$' OR i.due_at IS NULL);

  IF v_unclassified_cash_lines > 0 OR v_unlinked_cash_expenses > 0 OR v_unlinked_customer_payments > 0 THEN
    v_completeness := 'PARTIAL';
    v_warnings := v_warnings || jsonb_build_array(
      'توجد قيود نقدية أو مدفوعات غير منسوبة إلى مصدر بعملة موثقة؛ تم استبعادها من المجاميع النقدية.'
    );
  END IF;

  IF v_unresolved_receivables > 0 THEN
    v_completeness := 'PARTIAL';
    v_warnings := v_warnings || jsonb_build_array(
      'توجد ذمم مفتوحة بلا تاريخ استحقاق أو برمز عملة غير صالح؛ لم تُسند إلى فئة أعمار أو عملة تقديرية.'
    );
  END IF;

  v_warnings := v_warnings || jsonb_build_array(
    'الأرصدة الدفترية للصندوق/البنك غير متاحة دون رصيد افتتاحي أو كشف/مطابقة مصرفية موثق؛ يعرض المركز آخر عدّ وردية وحركة الفترة منفصلين.',
    'تواريخ استحقاق الموردين الموثقة متاحة عبر سجل أدلة مستقل وجدول التدفقات المستقبلية؛ لا يصنّف هذا التجميع رصيد المورد كمتأخر.',
    'الحركات الفعلية تقتصر على تحصيلات العملاء وتسويات الموردين والمصروفات ذات القيود المصدرية المرحلة؛ لا تُجمع العملات المختلفة.'
  );

  RETURN jsonb_build_object(
    'status', CASE WHEN v_completeness = 'COMPLETE' THEN 'OK' ELSE 'PARTIAL' END,
    'authorization', jsonb_build_object(
      'tenantScope', 'SERVER_RESOLVED_AUTHENTICATED_TENANT',
      'effectiveRole', v_role
    ),
    'asOf', v_now,
    'period', jsonb_build_object('from',v_from::text,'to',v_to::text),
    'sideEffects', 'NONE',
    'cashCounts', v_cash_counts,
    'cashAccounts', v_cash_accounts,
    'cashMovements', v_cash_movements,
    'supplierPayables', v_supplier_payables,
    'receivables', v_receivables,
    'cashMovementCoverage', jsonb_build_object(
      'status', CASE WHEN v_completeness = 'COMPLETE' THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
      'completeness', v_completeness,
      'unclassifiedPostedCashJournalLines', v_unclassified_cash_lines,
      'unlinkedCashExpenses', v_unlinked_cash_expenses,
      'unlinkedCustomerPayments', v_unlinked_customer_payments,
      'formulaId', 'cash.source-linked-movements',
      'formulaVersion', '1.0.0',
      'calculatedAt', v_now,
      'warnings', v_warnings
    ),
    'warnings', v_warnings
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_executive_liquidity_workspace(date,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_executive_liquidity_workspace(date,date) TO authenticated;
COMMENT ON FUNCTION public.fetch_executive_liquidity_workspace(date,date) IS
  'Read-only, authenticated tenant-scoped executive finance workspace. Separates shift cash counts, source-linked actual movements, posted supplier payables and invoice receivable aging. Never invents cash/bank balances, supplier due dates or FX.';

-- SOURCE: 20261106240000_unavailable_product_demand_followup_task.sql
CREATE OR REPLACE FUNCTION public.create_unavailable_product_demand_follow_up_task(
  p_product_id uuid,
  p_from date,
  p_to date,
  p_as_of timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_tracking_started_at timestamptz;
  v_product_name text;
  v_product_code text;
  v_search_count integer := 0;
  v_distinct_searchers integer := 0;
  v_event_key text;
  v_task_id uuid;
  v_reused boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage()
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
       WHERE p.id = v_actor
         AND p.auth_user_id = auth.uid()
         AND p.organization_id = v_org
         AND p.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='active same-organization manager permission required for demand follow-up tasks';
  END IF;

  IF p_product_id IS NULL OR p_from IS NULL OR p_to IS NULL OR p_from > p_to
     OR p_to - p_from > 364
     OR p_as_of IS NULL
     OR p_as_of > v_now + interval '5 minutes'
     OR p_as_of < v_now - interval '5 minutes'
     OR p_to <> (p_as_of AT TIME ZONE 'UTC')::date THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='unavailable product demand follow-up period is invalid';
  END IF;

  SELECT c.tracking_started_at
  INTO v_tracking_started_at
  FROM public.storefront_search_demand_coverage c
  WHERE c.organization_id = v_org;

  IF v_tracking_started_at IS NULL
     OR p_from < (v_tracking_started_at AT TIME ZONE 'UTC')::date
     OR v_tracking_started_at > p_as_of THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','NOT_ELIGIBLE',
      'reason','DEMAND_PERIOD_NOT_FULLY_TRACKED',
      'taskId',NULL,
      'sideEffects','NONE'
    );
  END IF;

  SELECT p.name, p.item_code
  INTO v_product_name, v_product_code
  FROM public.products p
  WHERE p.id = p_product_id
    AND p.organization_id = v_org
    AND p.status = 'active';

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','NOT_ELIGIBLE',
      'reason','PRODUCT_NOT_ACTIVE_IN_CURRENT_ORGANIZATION',
      'taskId',NULL,
      'sideEffects','NONE'
    );
  END IF;

  SELECT
    pg_catalog.count(*)::integer,
    pg_catalog.count(DISTINCT e.searcher_fingerprint)::integer
  INTO v_search_count, v_distinct_searchers
  FROM public.storefront_unavailable_product_search_observations e
  WHERE e.organization_id = v_org
    AND e.product_id = p_product_id
    AND e.observed_on BETWEEN p_from AND p_to
    AND e.created_at <= p_as_of;

  IF v_search_count < 5 OR v_distinct_searchers < 3 THEN
    RETURN pg_catalog.jsonb_build_object(
      'status','NOT_ELIGIBLE',
      'reason','DEMAND_SAMPLE_BELOW_RADAR_THRESHOLD',
      'searchCount',v_search_count,
      'distinctSearchers',v_distinct_searchers,
      'taskId',NULL,
      'sideEffects','NONE'
    );
  END IF;

  v_event_key := 'growth-unavailable-demand:'||p_product_id::text||':'||
    p_from::text||':'||p_to::text;

  -- Serialize repeated clicks for the exact product and evidence window before checking
  -- whether the same source event already owns an operational task.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':'||v_event_key,0)
  );

  SELECT t.id
  INTO v_task_id
  FROM public.ai_tasks t
  WHERE t.organization_id = v_org
    AND t.source_event_key = v_event_key;

  v_reused := FOUND;

  v_task_id := public.upsert_operational_task(
    v_org,
    'مراجعة طلب العملاء على صنف غير متاح: '||
      pg_catalog.left(coalesce(nullif(pg_catalog.btrim(v_product_code),''),v_product_name),150),
    'سجل البحث الموثق '||v_search_count::text||' ملاحظة من '||
      v_distinct_searchers::text||' عملاء مميزين خلال '||
      p_from::text||' إلى '||p_to::text||
      '. تحقّق من التوفر الحالي وسبب فجوة الطلب والبدائل قبل اتخاذ قرار شراء. لا يوجد أمر شراء أو حجز مخزون منشأ من هذه المهمة.',
    'purchasing',
    'medium',
    'unavailable_product_demand_review',
    v_event_key,
    'products',
    p_product_id,
    NULL,
    pg_catalog.jsonb_build_object(
      'source','storefront_unavailable_product_search_observations',
      'period_from',p_from,
      'period_to',p_to,
      'as_of',p_as_of,
      'search_count',v_search_count,
      'distinct_searchers',v_distinct_searchers,
      'action','HUMAN_REVIEW_ONLY'
    ),
    false
  );

  RETURN pg_catalog.jsonb_build_object(
    'status',CASE WHEN v_reused THEN 'REUSED' ELSE 'CREATED' END,
    'taskId',v_task_id,
    'productId',p_product_id,
    'period',pg_catalog.jsonb_build_object('from',p_from,'to',p_to),
    'searchCount',v_search_count,
    'distinctSearchers',v_distinct_searchers,
    'sideEffects','OPERATIONAL_TASK_ONLY'
  );
END
$function$;
REVOKE ALL ON FUNCTION public.create_unavailable_product_demand_follow_up_task(uuid,date,date,timestamptz)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_unavailable_product_demand_follow_up_task(uuid,date,date,timestamptz)
  TO authenticated;
COMMENT ON FUNCTION public.create_unavailable_product_demand_follow_up_task(uuid,date,date,timestamptz) IS
  'Manager-only, same-tenant explicit action. Rechecks a fully tracked period with at least five customer/product/day observations from at least three distinct pseudonymous customers, then creates or reuses one purchasing review task per product and evidence window. No PO, stock, price or ledger mutation.';

-- SOURCE: 20261106250000_customer_order_preconfirmation_cancellation.sql
CREATE TABLE public.customer_order_cancellations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL UNIQUE REFERENCES public.orders(id) ON DELETE CASCADE,
  cancelled_by_profile uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  reason text NOT NULL CHECK (pg_catalog.char_length(reason) BETWEEN 3 AND 500),
  idempotency_key text NOT NULL CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT customer_order_cancellations_idempotency_uq
    UNIQUE (organization_id,cancelled_by_profile,idempotency_key)
);
GRANT ALL ON TABLE public."customer_order_cancellations" TO service_role;
CREATE INDEX customer_order_cancellations_customer_history_idx
  ON public.customer_order_cancellations(customer_id,created_at DESC);
ALTER TABLE public.customer_order_cancellations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_order_cancellations FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.customer_order_cancellations TO authenticated;
CREATE POLICY customer_order_cancellations_select_own_or_staff
  ON public.customer_order_cancellations
  FOR SELECT TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND (
      customer_id=public.current_customer_id()
      OR (
        public.is_staff()
        AND EXISTS (
          SELECT 1 FROM public.profiles p
          WHERE p.id=public.current_profile_id()
            AND p.auth_user_id=auth.uid()
            AND p.is_active
            AND p.organization_id=customer_order_cancellations.organization_id
        )
      )
    )
  );
CREATE OR REPLACE FUNCTION public.cancel_customer_order(
  p_order_id uuid,
  p_reason text,
  p_idempotency_key text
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
  v_existing public.customer_order_cancellations%ROWTYPE;
  v_by_order public.customer_order_cancellations%ROWTYPE;
  v_reason text := pg_catalog.btrim(coalesce(p_reason,''));
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
  v_cancelled_at timestamptz;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='حساب عميل نشط مطلوب لإلغاء الطلب';
  END IF;

  v_customer_id := public.current_customer_id();
  IF v_customer_id IS NULL OR NOT public.current_customer_can('orders.create') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='إلغاء الطلب متاح لصاحب الحساب أو عضو المشتريات المخوّل فقط';
  END IF;
  IF pg_catalog.char_length(v_reason)<3 OR pg_catalog.char_length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='سبب الإلغاء مطلوب بطول من 3 إلى 500 حرف';
  END IF;
  IF v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح منع تكرار الإلغاء غير صالح';
  END IF;

  -- Serialize with customer-company membership revocation; recheck after lock wait.
  PERFORM 1
    FROM public.customers c
   WHERE c.id=v_customer_id AND c.organization_id=v_org AND c.status='approved'
   FOR SHARE;
  IF NOT FOUND
     OR public.current_customer_id() IS DISTINCT FROM v_customer_id
     OR NOT public.current_customer_can('orders.create') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='عضوية العميل غير نشطة أو لم تعد تملك صلاحية إدارة الطلبات';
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

  SELECT c.* INTO v_existing
    FROM public.customer_order_cancellations c
   WHERE c.organization_id=v_org
     AND c.cancelled_by_profile=v_actor
     AND c.idempotency_key=v_key;
  IF FOUND THEN
    IF v_existing.order_id IS DISTINCT FROM v_order.id
       OR v_existing.reason IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح الإلغاء مستخدم مع طلب أو سبب مختلف';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'order_id',v_order.id,'status','cancelled',
      'cancelled_at',v_existing.created_at,'replayed',true
    );
  END IF;

  SELECT c.* INTO v_by_order
    FROM public.customer_order_cancellations c
   WHERE c.order_id=v_order.id;
  IF FOUND THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='تم تسجيل إلغاء هذا الطلب مسبقًا بمفتاح إرسال آخر';
  END IF;

  IF v_order.created_by IS DISTINCT FROM v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يمكن لصاحب الطلب الأصلي فقط إلغاء هذا الطلب';
  END IF;
  IF v_order.status NOT IN ('draft','pending') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن إلغاء الطلب بعد بدء مراجعته أو اعتماده؛ استخدم الإجراء المعتمد لدى الإدارة';
  END IF;
  IF coalesce(v_order.quantity_review_required,false)
     OR EXISTS (
       SELECT 1 FROM public.order_items oi
        WHERE oi.order_id=v_order.id
          AND (oi.proposed_quantity IS NOT NULL OR oi.proposed_unit_price IS NOT NULL)
     ) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='لا يمكن إلغاء الطلب أثناء وجود مراجعة كميات أو أسعار مفتوحة';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.inventory_movements im
     WHERE im.reference_type='order' AND im.reference_id=v_order.id
       AND im.movement_type IN ('reserve','sale')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بدأ حجز أو صرف المخزون؛ لا يمكن استخدام إلغاء العميل';
  END IF;

  INSERT INTO public.customer_order_cancellations(
    organization_id,customer_id,order_id,cancelled_by_profile,reason,idempotency_key
  ) VALUES(v_org,v_customer_id,v_order.id,v_actor,v_reason,v_key)
  RETURNING created_at INTO v_cancelled_at;

  UPDATE public.orders
     SET status='cancelled',updated_at=pg_catalog.now()
   WHERE id=v_order.id AND organization_id=v_org AND status IN ('draft','pending');
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='تغيرت حالة الطلب أثناء الإلغاء؛ أعد تحميله قبل المحاولة';
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(
    v_org,v_actor,'order.customer.cancelled','order',v_order.id,
    pg_catalog.jsonb_build_object(
      'order_number',v_order.order_number,'reason',v_reason,
      'previous_status',v_order.status,'status','cancelled','cancelled_at',v_cancelled_at
    )
  );

  INSERT INTO public.notifications(
    organization_id,profile_id,title,body,type,is_read,dedupe_key,entity_type,entity_id
  )
  SELECT
    v_org,p.id,
    'ألغى العميل الطلب '||coalesce(v_order.order_number::text,v_order.id::text),
    'أُلغي الطلب من صاحب الحساب قبل اعتماد الإدارة. افتح سجل الطلب لمراجعة سبب الإلغاء.',
    'warning',false,
    'customer-order-cancel:'||v_order.id::text||':'||p.id::text,
    'order',v_order.id
  FROM public.profiles p
  JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL
    AND r.role IN ('admin','manager','staff')
  ON CONFLICT (organization_id,dedupe_key) WHERE dedupe_key IS NOT NULL DO NOTHING;

  RETURN pg_catalog.jsonb_build_object(
    'order_id',v_order.id,'status','cancelled',
    'cancelled_at',v_cancelled_at,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.cancel_customer_order(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.cancel_customer_order(uuid,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_order_confirmation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_has_reservation boolean;
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;

  IF OLD.status IN ('delivered','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='delivered and cancelled orders are terminal; use a documented return/reopen process';
  END IF;

  -- Narrow customer cancellation path: only a draft/pending order with a
  -- matching cancellation evidence row may be cancelled by its own creator.
  IF NEW.status='cancelled' AND OLD.status IN ('draft','pending') AND NOT public.is_staff() THEN
    SELECT p.organization_id INTO v_org
      FROM public.profiles p
     WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
    IF auth.uid() IS NULL
       OR v_org IS NULL
       OR v_org IS DISTINCT FROM NEW.organization_id
       OR OLD.created_by IS DISTINCT FROM v_actor
       OR public.current_customer_id() IS DISTINCT FROM NEW.customer_id
       OR NOT public.current_customer_can('orders.create')
       OR NOT EXISTS (
         SELECT 1 FROM public.customer_order_cancellations c
          WHERE c.order_id=OLD.id
            AND c.organization_id=NEW.organization_id
            AND c.customer_id=NEW.customer_id
            AND c.cancelled_by_profile=v_actor
       )
       OR EXISTS (
         SELECT 1 FROM public.inventory_movements im
          WHERE im.reference_type='order' AND im.reference_id=OLD.id
            AND im.movement_type IN ('reserve','sale')
       ) THEN
      RAISE EXCEPTION USING ERRCODE='42501',
        MESSAGE='إلغاء الطلب غير مصرح أو أن الطلب لم يعد ضمن الطلبات القابلة لإلغاء العميل';
    END IF;
    RETURN NEW;
  END IF;


  IF OLD.status IN ('returned','needs_customer_amendment','returned_for_adjustment')
     AND (
       NEW.status<>'confirmed'
       OR NOT EXISTS (
         SELECT 1 FROM public.customer_order_amendments a
         WHERE a.order_id=OLD.id
           AND a.organization_id=NEW.organization_id
           AND a.status='pending_review'
       )
       OR EXISTS (
         SELECT 1 FROM public.inventory_movements im
         WHERE im.reference_type='order' AND im.reference_id=OLD.id
           AND im.movement_type IN ('reserve','sale')
       )
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='لا يسمح باعتماد الطلب المعاد إلا بعد وجود تعديل عميل صالح وقبل أي حجز أو صرف مخزني';
  END IF;

  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.is_active;
  IF NOT public.is_staff() OR v_org IS NULL OR v_org<>NEW.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff from the order organization is required to change order status';
  END IF;

  IF NEW.status='confirmed' THEN
    IF OLD.status NOT IN ('pending','draft','returned','needs_customer_amendment','returned_for_adjustment') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only draft or pending orders can be confirmed';
    END IF;
    SELECT c.* INTO v_customer FROM public.customers c
     WHERE c.id=NEW.customer_id AND c.organization_id=NEW.organization_id
     FOR UPDATE;
    IF NOT FOUND OR v_customer.status<>'approved' THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account must be approved before order confirmation';
    END IF;
    IF NEW.payment_terms='credit' AND (
      coalesce(v_customer.credit_limit,0)<=0 OR
      coalesce(v_customer.current_balance,0)+NEW.total_amount>v_customer.credit_limit
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order exceeds the available approved credit limit';
    END IF;
    PERFORM public.reserve_order_inventory(NEW.id);

  ELSIF NEW.status='processing' THEN
    IF OLD.status<>'confirmed' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed orders can enter processing';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='shipped' THEN
    IF OLD.status NOT IN ('confirmed','processing') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed or processing orders can be shipped';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='delivered' THEN
    IF OLD.status NOT IN ('confirmed','processing','shipped') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed, processing, or shipped orders can be delivered';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='cancelled' THEN
    IF OLD.status NOT IN ('draft','pending','confirmed','processing') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a shipped order cannot be cancelled without a documented return process';
    END IF;

  ELSIF NEW.status='pending' THEN
    IF OLD.status<>'draft' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only draft orders can become pending';
    END IF;

  ELSE
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='unsupported order status transition';
  END IF;

  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_order_confirmation() FROM PUBLIC,anon,authenticated;
COMMENT ON TABLE public.customer_order_cancellations IS
  'Server-recorded customer cancellations of their own draft/pending order before staff review or inventory reservation; no direct customer writes are permitted.';
COMMENT ON FUNCTION public.cancel_customer_order(uuid,text,text) IS
  'Allows the authenticated owner or buyer to cancel only their own draft/pending order. It serializes with membership revocation, stores an idempotent reason, records audit and notifies same-tenant staff; stock and finance effects are excluded.';

-- SOURCE: 20261106260000_customer_pending_order_amendments.sql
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
    IF v_amendment.order_id<>v_order.id THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح الإرسال مستخدم لطلب آخر';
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
REVOKE ALL ON FUNCTION public.submit_customer_order_amendment(uuid,jsonb,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.submit_customer_order_amendment(uuid,jsonb,text,text) TO authenticated;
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
  v_customer_amendment_id uuid;
  v_item public.order_items%ROWTYPE;
  v_line jsonb;
  v_line_id uuid;
  v_quantity numeric(15,3);
  v_price numeric(15,2);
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
  IF v_order.status NOT IN ('pending','draft','returned','needs_customer_amendment','returned_for_adjustment') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مراجعة الكميات مسموحة قبل تأكيد الطلب فقط';
  END IF;
  SELECT a.id INTO v_customer_amendment_id
    FROM public.customer_order_amendments a
   WHERE a.order_id=v_order.id
     AND a.organization_id=v_org
     AND a.status='pending_review'
   FOR UPDATE;
  IF v_order.status IN ('returned','needs_customer_amendment','returned_for_adjustment')
     AND v_customer_amendment_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='لا توجد مطالبة تعديل عميل مفتوحة لهذا الطلب';
  END IF;
  IF p_action='discard' THEN
    IF v_customer_amendment_id IS NOT NULL THEN
      UPDATE public.customer_order_amendments
         SET status='rejected',
             reviewed_by_profile=v_actor,
             reviewed_at=pg_catalog.now(),
             review_note=nullif(left(btrim(coalesce(p_customer_note,'')),1000),''),
             updated_at=pg_catalog.now()
       WHERE id=v_customer_amendment_id
         AND order_id=v_order.id
         AND organization_id=v_org
         AND status='pending_review';
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='تعذر رفض التعديل؛ لم تعد هناك مطالبة مفتوحة';
      END IF;
    END IF;
    UPDATE public.order_items
       SET proposed_quantity=NULL,proposed_unit_price=NULL,proposed_price_reason=NULL
     WHERE order_id=v_order.id;
    UPDATE public.orders SET quantity_review_required=false,updated_at=pg_catalog.now() WHERE id=v_order.id;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
    VALUES(
      v_org,v_actor,
      CASE WHEN v_customer_amendment_id IS NOT NULL
        THEN 'order.customer_amendment.rejected' ELSE 'order.review.discarded' END,
      'order',v_order.id,
      pg_catalog.jsonb_build_object(
        'order_id',v_order.id,
        'amendment_status',CASE WHEN v_customer_amendment_id IS NOT NULL THEN 'rejected' ELSE NULL END
      )
    );
    RETURN pg_catalog.jsonb_build_object(
      'order_id',v_order.id,'action','discard','quantity_review_required',false,
      'amendment_status',CASE WHEN v_customer_amendment_id IS NOT NULL THEN 'rejected' ELSE NULL END
    );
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
    UPDATE public.order_items
       SET quantity=v_item.proposed_quantity,
           approved_quantity=v_item.proposed_quantity,
           approved_unit_price=v_item.proposed_unit_price,
           unit_price_snapshot=v_item.proposed_unit_price,
           line_total=round(v_item.proposed_quantity*v_item.proposed_unit_price,2),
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

  IF v_customer_amendment_id IS NOT NULL THEN
    UPDATE public.customer_order_amendments
       SET status='approved',
           reviewed_by_profile=v_actor,
           reviewed_at=pg_catalog.now(),
           review_note=nullif(left(btrim(coalesce(p_customer_note,'')),1000),''),
           updated_at=pg_catalog.now()
     WHERE id=v_customer_amendment_id
       AND order_id=v_order.id
       AND organization_id=v_org
       AND status='pending_review';
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='تعذر إغلاق مطالبة تعديل العميل؛ أُلغيت معاملة اعتماد الطلب بالكامل';
    END IF;
  END IF;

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
REVOKE ALL ON FUNCTION public.review_order_lines(uuid,jsonb,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.review_order_lines(uuid,jsonb,text,text) TO authenticated;
COMMENT ON FUNCTION public.submit_customer_order_amendment(uuid,jsonb,text,text) IS
  'Accepts a complete quantity-only proposal from the authenticated customer owner/buyer on a pending order before staff staging, or on a returned pre-confirmation order. It retains server prices and never confirms, reserves stock or posts finance.';
COMMENT ON FUNCTION public.review_order_lines(uuid,jsonb,text,text) IS
  'Staff-only order review/approval path. It closes a pending customer amendment as approved or rejected in the same transaction and keeps order confirmation, inventory reservation, invoice and payment request atomic.';

-- SOURCE: 20261106270000_customer_order_amendment_version_snapshots.sql
CREATE TABLE public.customer_order_amendment_line_snapshots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  amendment_id uuid NOT NULL REFERENCES public.customer_order_amendments(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  order_item_id uuid NOT NULL,
  product_name_snapshot text NOT NULL,
  item_code_snapshot text,
  unit_snapshot text,
  previous_quantity numeric(15,3) NOT NULL CHECK (previous_quantity > 0),
  proposed_quantity numeric(15,3) NOT NULL CHECK (proposed_quantity > 0),
  created_at timestamptz NOT NULL,
  CONSTRAINT customer_order_amendment_line_snapshot_unique
    UNIQUE (amendment_id, order_item_id)
);
GRANT ALL ON TABLE public."customer_order_amendment_line_snapshots" TO service_role;
CREATE INDEX customer_order_amendment_line_snapshots_order_idx
  ON public.customer_order_amendment_line_snapshots(organization_id, order_id, created_at, amendment_id);
ALTER TABLE public.customer_order_amendment_line_snapshots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_order_amendment_line_snapshots FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.customer_order_amendment_line_snapshots TO authenticated;
CREATE POLICY customer_order_amendment_line_snapshots_select_parent_scope
  ON public.customer_order_amendment_line_snapshots
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.customer_order_amendments a
      WHERE a.id = customer_order_amendment_line_snapshots.amendment_id
        AND a.organization_id = customer_order_amendment_line_snapshots.organization_id
        AND a.order_id = customer_order_amendment_line_snapshots.order_id
    )
  );
CREATE OR REPLACE FUNCTION public.reject_customer_order_amendment_snapshot_mutation()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '55000',
    MESSAGE = 'سجل نسخ تعديل الطلب محفوظ تاريخيًا ولا يقبل التعديل أو الحذف';
END;
$function$;
CREATE TRIGGER customer_order_amendment_line_snapshots_immutable
BEFORE UPDATE OR DELETE ON public.customer_order_amendment_line_snapshots
FOR EACH ROW EXECUTE FUNCTION public.reject_customer_order_amendment_snapshot_mutation();
DO $backfill$
DECLARE
  v_amendment record;
  v_snapshot_count integer;
BEGIN
  FOR v_amendment IN
    SELECT a.id, a.organization_id, a.order_id, a.line_count, a.created_at
    FROM public.customer_order_amendments a
    WHERE a.status = 'pending_review'
    ORDER BY a.created_at, a.id
  LOOP
    INSERT INTO public.customer_order_amendment_line_snapshots (
      organization_id, amendment_id, order_id, order_item_id,
      product_name_snapshot, item_code_snapshot, unit_snapshot,
      previous_quantity, proposed_quantity, created_at
    )
    SELECT
      v_amendment.organization_id, v_amendment.id, v_amendment.order_id, oi.id,
      oi.product_name_snapshot, oi.item_code, oi.unit_snapshot,
      coalesce(oi.approved_quantity, oi.quantity), oi.proposed_quantity, v_amendment.created_at
    FROM public.order_items oi
    WHERE oi.order_id = v_amendment.order_id
      AND oi.proposed_quantity IS NOT NULL
      AND oi.proposed_unit_price IS NOT NULL
    ON CONFLICT (amendment_id, order_item_id) DO NOTHING;

    SELECT count(*)::integer INTO v_snapshot_count
    FROM public.customer_order_amendment_line_snapshots s
    WHERE s.amendment_id = v_amendment.id;

    IF v_snapshot_count <> v_amendment.line_count THEN
      RAISE EXCEPTION USING ERRCODE = '55000',
        MESSAGE = 'تعذر حفظ لقطة كاملة لطلب تعديل معلق؛ أوقف الترحيل دون تغيير البيانات';
    END IF;
  END LOOP;
END;
$backfill$;
CREATE OR REPLACE FUNCTION public.capture_customer_order_amendment_lines()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_snapshot_count integer;
BEGIN
  INSERT INTO public.customer_order_amendment_line_snapshots (
    organization_id, amendment_id, order_id, order_item_id,
    product_name_snapshot, item_code_snapshot, unit_snapshot,
    previous_quantity, proposed_quantity, created_at
  )
  SELECT
    NEW.organization_id, NEW.id, NEW.order_id, oi.id,
    oi.product_name_snapshot, oi.item_code, oi.unit_snapshot,
    coalesce(oi.approved_quantity, oi.quantity), oi.proposed_quantity, NEW.created_at
  FROM public.order_items oi
  WHERE oi.order_id = NEW.order_id
    AND oi.proposed_quantity IS NOT NULL
    AND oi.proposed_unit_price IS NOT NULL;

  GET DIAGNOSTICS v_snapshot_count = ROW_COUNT;
  IF v_snapshot_count <> NEW.line_count THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'لم تُحفظ جميع بنود تعديل العميل؛ أُلغيت عملية الإرسال بالكامل';
  END IF;

  RETURN NEW;
END;
$function$;
CREATE TRIGGER customer_order_amendments_capture_lines
AFTER INSERT ON public.customer_order_amendments
FOR EACH ROW EXECUTE FUNCTION public.capture_customer_order_amendment_lines();
CREATE OR REPLACE FUNCTION public.guard_customer_order_amendment_version()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'لا يمكن حذف نسخة تعديل الطلب من السجل التاريخي';
  END IF;

  IF OLD.status <> 'pending_review'
     OR NEW.status NOT IN ('approved', 'rejected')
     OR NEW.id IS DISTINCT FROM OLD.id
     OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.order_id IS DISTINCT FROM OLD.order_id
     OR NEW.customer_id IS DISTINCT FROM OLD.customer_id
     OR NEW.submitted_by_profile IS DISTINCT FROM OLD.submitted_by_profile
     OR NEW.idempotency_key IS DISTINCT FROM OLD.idempotency_key
     OR NEW.note IS DISTINCT FROM OLD.note
     OR NEW.line_count IS DISTINCT FROM OLD.line_count
     OR NEW.created_at IS DISTINCT FROM OLD.created_at
     OR NEW.reviewed_by_profile IS NULL
     OR NEW.reviewed_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000',
      MESSAGE = 'لا يسمح بتغيير محتوى نسخة تعديل الطلب؛ يسمح فقط بتسجيل قرار المراجعة مرة واحدة';
  END IF;

  RETURN NEW;
END;
$function$;
CREATE TRIGGER customer_order_amendments_version_guard
BEFORE UPDATE OR DELETE ON public.customer_order_amendments
FOR EACH ROW EXECUTE FUNCTION public.guard_customer_order_amendment_version();
CREATE OR REPLACE FUNCTION public.list_customer_order_amendment_history(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_order public.orders%ROWTYPE;
  v_amendments jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'تسجيل الدخول مطلوب لعرض سجل تعديل الطلب';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_actor
    AND p.auth_user_id = auth.uid()
    AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'الحساب النشط غير مرتبط بمؤسسة صالحة';
  END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.id = p_order_id
    AND o.organization_id = v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'الطلب غير موجود ضمن المؤسسة الحالية';
  END IF;

  IF NOT (
    EXISTS (
      SELECT 1
      FROM public.user_roles r
      WHERE r.profile_id = v_actor
        AND r.role IN ('admin', 'manager', 'staff')
    )
    OR EXISTS (
      SELECT 1
      FROM public.customers c
      WHERE c.id = v_order.customer_id
        AND c.organization_id = v_org
        AND c.profile_id = v_actor
    )
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'لا تملك صلاحية عرض سجل تعديل هذا الطلب';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'amendment_id', a.id,
        'order_id', a.order_id,
        'status', a.status,
        'note', a.note,
        'review_note', a.review_note,
        'submitted_at', a.created_at,
        'submitted_by', submitter.full_name,
        'reviewed_at', a.reviewed_at,
        'reviewed_by', reviewer.full_name,
        'line_count', a.line_count,
        'lines', (
          SELECT coalesce(
            jsonb_agg(
              jsonb_build_object(
                'order_item_id', s.order_item_id,
                'product_name', s.product_name_snapshot,
                'item_code', s.item_code_snapshot,
                'unit', s.unit_snapshot,
                'previous_quantity', s.previous_quantity,
                'proposed_quantity', s.proposed_quantity
              )
              ORDER BY s.product_name_snapshot, s.order_item_id
            ),
            '[]'::jsonb
          )
          FROM public.customer_order_amendment_line_snapshots s
          WHERE s.amendment_id = a.id
            AND s.organization_id = v_org
            AND s.order_id = v_order.id
        )
      )
      ORDER BY a.created_at, a.id
    ),
    '[]'::jsonb
  )
  INTO v_amendments
  FROM public.customer_order_amendments a
  LEFT JOIN public.profiles submitter ON submitter.id = a.submitted_by_profile
  LEFT JOIN public.profiles reviewer ON reviewer.id = a.reviewed_by_profile
  WHERE a.organization_id = v_org
    AND a.order_id = v_order.id
    AND a.customer_id = v_order.customer_id;

  RETURN jsonb_build_object(
    'order_id', v_order.id,
    'order_number', v_order.order_number,
    'order_status', v_order.status,
    'amendments', v_amendments
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_customer_order_amendment_history(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_customer_order_amendment_history(uuid) TO authenticated;
COMMENT ON TABLE public.customer_order_amendment_line_snapshots IS
  'Append-only before/after quantity snapshots for every customer order amendment version; contains no price or financial fields.';
COMMENT ON FUNCTION public.list_customer_order_amendment_history(uuid) IS
  'Read-only, same-tenant and order-owner/staff authorized amendment history with immutable line snapshots and actor display names.';

-- SOURCE: 20261106280000_customer_order_return_command.sql
CREATE OR REPLACE FUNCTION public.guard_order_confirmation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_has_reservation boolean;
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;

  IF OLD.status IN ('delivered','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='delivered and cancelled orders are terminal; use a documented return/reopen process';
  END IF;

  IF OLD.status IN ('returned','needs_customer_amendment','returned_for_adjustment')
     AND (
       NEW.status<>'confirmed'
       OR NOT EXISTS (
         SELECT 1 FROM public.customer_order_amendments a
         WHERE a.order_id=OLD.id
           AND a.organization_id=NEW.organization_id
           AND a.status='pending_review'
       )
       OR EXISTS (
         SELECT 1 FROM public.inventory_movements im
         WHERE im.reference_type='order' AND im.reference_id=OLD.id
           AND im.movement_type IN ('reserve','sale')
       )
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='لا يسمح باعتماد الطلب المعاد إلا بعد وجود تعديل عميل صالح وقبل أي حجز أو صرف مخزني';
  END IF;

  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF NOT public.is_staff() OR v_org IS NULL OR v_org<>NEW.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff from the order organization is required to change order status';
  END IF;

  IF NEW.status='confirmed' THEN
    IF OLD.status NOT IN ('pending','draft','returned','needs_customer_amendment','returned_for_adjustment') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only draft or pending orders can be confirmed';
    END IF;
    SELECT c.* INTO v_customer FROM public.customers c
     WHERE c.id=NEW.customer_id AND c.organization_id=NEW.organization_id
     FOR UPDATE;
    IF NOT FOUND OR v_customer.status<>'approved' THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account must be approved before order confirmation';
    END IF;
    IF NEW.payment_terms='credit' AND (
      coalesce(v_customer.credit_limit,0)<=0 OR
      coalesce(v_customer.current_balance,0)+NEW.total_amount>v_customer.credit_limit
    ) THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order exceeds the available approved credit limit';
    END IF;
    PERFORM public.reserve_order_inventory(NEW.id);

  ELSIF NEW.status='processing' THEN
    IF OLD.status<>'confirmed' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed orders can enter processing';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='shipped' THEN
    IF OLD.status NOT IN ('confirmed','processing') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed or processing orders can be shipped';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='delivered' THEN
    IF OLD.status NOT IN ('confirmed','processing','shipped') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only confirmed, processing, or shipped orders can be delivered';
    END IF;
    SELECT EXISTS (
      SELECT 1 FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
    ) INTO v_has_reservation;
    IF NOT v_has_reservation THEN PERFORM public.reserve_order_inventory(NEW.id); END IF;

  ELSIF NEW.status='cancelled' THEN
    IF OLD.status NOT IN ('draft','pending','confirmed','processing') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a shipped order cannot be cancelled without a documented return process';
    END IF;

  ELSIF NEW.status='pending' THEN
    IF OLD.status<>'draft' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only draft orders can become pending';
    END IF;

  ELSIF NEW.status='returned_for_adjustment' THEN
    IF OLD.status<>'pending' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only an unconfirmed pending order can be returned to its customer';
    END IF;
    IF nullif(pg_catalog.btrim(coalesce(NEW.customer_adjustment_note,'')),'') IS NULL
       OR pg_catalog.char_length(NEW.customer_adjustment_note)>1000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='سبب إعادة الطلب مطلوب وبحد أقصى 1000 حرف';
    END IF;
    IF coalesce(NEW.quantity_review_required,false) OR EXISTS (
      SELECT 1 FROM public.order_items oi
      WHERE oi.order_id=NEW.id
        AND (oi.proposed_quantity IS NOT NULL OR oi.proposed_unit_price IS NOT NULL)
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='ألغِ مسودة مراجعة الموظف قبل إعادة الطلب للعميل';
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.inventory_movements im
      WHERE im.reference_type='order' AND im.reference_id=NEW.id
        AND im.movement_type IN ('reserve','sale')
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='لا يمكن إعادة طلب سبق أن حجز أو صرف مخزونه';
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.customer_order_amendments a
      WHERE a.order_id=NEW.id AND a.organization_id=NEW.organization_id
        AND a.status='pending_review'
    ) THEN
      RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='يوجد تعديل عميل قيد المراجعة بالفعل';
    END IF;

  ELSE
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='unsupported order status transition';
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_order_confirmation() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.return_order_for_customer_amendment(
  p_order_id uuid,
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
  v_customer_profile uuid;
  v_order public.orders%ROWTYPE;
  v_reason text := pg_catalog.btrim(coalesce(p_reason,''));
  v_returned_at timestamptz;
  v_dedupe_key text := 'order-return-amendment:' || p_order_id::text || ':' || gen_random_uuid()::text;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='تسجيل الدخول مطلوب لإعادة الطلب';
  END IF;
  IF pg_catalog.char_length(v_reason)<3 OR pg_catalog.char_length(v_reason)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='اكتب سبب إعادة واضحًا من 3 إلى 1000 حرف';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='صلاحية موظف نشط في المؤسسة مطلوبة لإعادة الطلب';
  END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.id=p_order_id AND o.organization_id=v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='الطلب غير موجود ضمن المؤسسة الحالية';
  END IF;
  IF v_order.status<>'pending' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يمكن إعادة الطلب فقط قبل اعتماده وأثناء انتظار المراجعة';
  END IF;
  IF coalesce(v_order.quantity_review_required,false) OR EXISTS (
    SELECT 1 FROM public.order_items oi
    WHERE oi.order_id=v_order.id
      AND (oi.proposed_quantity IS NOT NULL OR oi.proposed_unit_price IS NOT NULL)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='ألغِ مسودة مراجعة الموظف قبل إعادة الطلب للعميل';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.inventory_movements im
    WHERE im.reference_type='order' AND im.reference_id=v_order.id
      AND im.movement_type IN ('reserve','sale')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='لا يمكن إعادة طلب سبق أن حجز أو صرف مخزونه';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.customer_order_amendments a
    WHERE a.order_id=v_order.id AND a.organization_id=v_org
      AND a.status='pending_review'
  ) THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='يوجد تعديل عميل قيد المراجعة بالفعل';
  END IF;

  SELECT c.profile_id INTO v_customer_profile
  FROM public.customers c
  WHERE c.id=v_order.customer_id AND c.organization_id=v_org;

  UPDATE public.orders
  SET status='returned_for_adjustment',
      customer_adjustment_note=v_reason,
      updated_at=pg_catalog.now()
  WHERE id=v_order.id AND organization_id=v_org
  RETURNING updated_at INTO v_returned_at;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    v_org,v_actor,'order.returned_for_customer_amendment','order',v_order.id,
    pg_catalog.jsonb_build_object('status',v_order.status),
    pg_catalog.jsonb_build_object(
      'status','returned_for_adjustment',
      'reason',v_reason,
      'returned_at',v_returned_at,
      'inventory_unchanged',true,
      'financial_documents_unchanged',true
    )
  );

  IF v_customer_profile IS NOT NULL THEN
    INSERT INTO public.notifications(
      organization_id,profile_id,title,body,type,is_read,dedupe_key,entity_type,entity_id
    ) VALUES (
      v_org,v_customer_profile,
      'الطلب ' || coalesce(v_order.order_number::text,v_order.id::text) || ' يحتاج إلى تعديل',
      'أعادت الإدارة الطلب إليك. السبب: ' || v_reason || '. راجع الأصناف والكميات ثم أعد تقديمه للمراجعة.',
      'info',false,v_dedupe_key,'order',v_order.id
    )
    ON CONFLICT (organization_id,dedupe_key)
      WHERE dedupe_key IS NOT NULL
    DO NOTHING;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'order_id',v_order.id,
    'status','returned_for_adjustment',
    'reason',v_reason,
    'returned_at',v_returned_at,
    'customer_notified',v_customer_profile IS NOT NULL
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.return_order_for_customer_amendment(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.return_order_for_customer_amendment(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.log_order_status_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    INSERT INTO public.order_status_history(order_id,from_status,to_status,changed_by,notes)
    VALUES(
      NEW.id,OLD.status,NEW.status,public.current_profile_id(),
      CASE
        WHEN NEW.status='returned_for_adjustment'
          THEN 'سبب إعادة الطلب للتعديل: ' || coalesce(nullif(pg_catalog.btrim(NEW.customer_adjustment_note),''),'غير مسجل')
        ELSE 'Order status changed from ' || coalesce(OLD.status,'(none)') || ' to ' || NEW.status
      END
    );
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.log_order_status_change() FROM PUBLIC,anon;

-- SOURCE: 20261106290000_customer_order_amendment_return_actor_history.sql
CREATE OR REPLACE FUNCTION public.list_customer_order_amendment_history(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_order public.orders%ROWTYPE;
  v_amendments jsonb;
  v_return_events jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'تسجيل الدخول مطلوب لعرض سجل تعديل الطلب';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_actor
    AND p.auth_user_id = auth.uid()
    AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'الحساب النشط غير مرتبط بمؤسسة صالحة';
  END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.id = p_order_id
    AND o.organization_id = v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'الطلب غير موجود ضمن المؤسسة الحالية';
  END IF;

  IF NOT (
    EXISTS (
      SELECT 1
      FROM public.user_roles r
      WHERE r.profile_id = v_actor
        AND r.role IN ('admin', 'manager', 'staff')
    )
    OR EXISTS (
      SELECT 1
      FROM public.customers c
      WHERE c.id = v_order.customer_id
        AND c.organization_id = v_org
        AND c.profile_id = v_actor
    )
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'لا تملك صلاحية عرض سجل تعديل هذا الطلب';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'amendment_id', a.id,
        'order_id', a.order_id,
        'status', a.status,
        'note', a.note,
        'review_note', a.review_note,
        'submitted_at', a.created_at,
        'submitted_by', submitter.full_name,
        'reviewed_at', a.reviewed_at,
        'reviewed_by', reviewer.full_name,
        'line_count', a.line_count,
        'lines', (
          SELECT coalesce(
            jsonb_agg(
              jsonb_build_object(
                'order_item_id', s.order_item_id,
                'product_name', s.product_name_snapshot,
                'item_code', s.item_code_snapshot,
                'unit', s.unit_snapshot,
                'previous_quantity', s.previous_quantity,
                'proposed_quantity', s.proposed_quantity
              )
              ORDER BY s.product_name_snapshot, s.order_item_id
            ),
            '[]'::jsonb
          )
          FROM public.customer_order_amendment_line_snapshots s
          WHERE s.amendment_id = a.id
            AND s.organization_id = v_org
            AND s.order_id = v_order.id
        )
      )
      ORDER BY a.created_at, a.id
    ),
    '[]'::jsonb
  )
  INTO v_amendments
  FROM public.customer_order_amendments a
  LEFT JOIN public.profiles submitter ON submitter.id = a.submitted_by_profile
  LEFT JOIN public.profiles reviewer ON reviewer.id = a.reviewed_by_profile
  WHERE a.organization_id = v_org
    AND a.order_id = v_order.id
    AND a.customer_id = v_order.customer_id;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'changed_at', h.created_at,
        'changed_by', actor.full_name,
        'reason', h.notes
      )
      ORDER BY h.created_at, h.id
    ),
    '[]'::jsonb
  )
  INTO v_return_events
  FROM public.order_status_history h
  LEFT JOIN public.profiles actor
    ON actor.id = h.changed_by
   AND actor.organization_id = v_org
  WHERE h.order_id = v_order.id
    AND h.to_status = 'returned_for_adjustment';

  RETURN jsonb_build_object(
    'order_id', v_order.id,
    'order_number', v_order.order_number,
    'order_status', v_order.status,
    'return_events', v_return_events,
    'amendments', v_amendments
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_customer_order_amendment_history(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_customer_order_amendment_history(uuid) TO authenticated;
COMMENT ON FUNCTION public.list_customer_order_amendment_history(uuid) IS
  'Read-only, same-tenant and order-owner/staff authorized amendment history with immutable line snapshots, submit/review actors and the reasoned return-event timeline.';

-- SOURCE: 20261106300000_customer_amendment_idempotency_payload_guard.sql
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
        AND pg_catalog.jsonb_object_length(submitted.line) = 2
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

-- SOURCE: 20261106310000_supplier_invoice_due_date_cashflow_outflows.sql
CREATE TABLE public.purchase_supplier_invoice_due_dates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  invoice_id uuid NOT NULL,
  due_date date NOT NULL,
  source_evidence_id uuid NOT NULL,
  source_reference text NOT NULL CHECK (char_length(btrim(source_reference)) BETWEEN 3 AND 200),
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 3 AND 500),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  recorded_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  recorded_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,invoice_id),
  UNIQUE (organization_id,idempotency_key),
  FOREIGN KEY (organization_id,invoice_id)
    REFERENCES public.purchase_supplier_invoices(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,source_evidence_id)
    REFERENCES public.purchase_supplier_invoice_evidence(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."purchase_supplier_invoice_due_dates" TO service_role;
CREATE INDEX purchase_supplier_invoice_due_dates_due_idx
  ON public.purchase_supplier_invoice_due_dates(organization_id,due_date,invoice_id);
ALTER TABLE public.purchase_supplier_invoice_due_dates ENABLE ROW LEVEL SECURITY;
CREATE POLICY purchase_supplier_invoice_due_dates_finance_read
  ON public.purchase_supplier_invoice_due_dates FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id=(SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
GRANT SELECT ON public.purchase_supplier_invoice_due_dates TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.purchase_supplier_invoice_due_dates FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_supplier_invoice_due_date_immutable()
RETURNS trigger LANGUAGE plpgsql SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='supplier invoice due-date evidence is append-only';
END;
$function$;
CREATE TRIGGER purchase_supplier_invoice_due_dates_immutable
  BEFORE UPDATE OR DELETE ON public.purchase_supplier_invoice_due_dates
  FOR EACH ROW EXECUTE FUNCTION public.guard_supplier_invoice_due_date_immutable();
REVOKE ALL ON FUNCTION public.guard_supplier_invoice_due_date_immutable() FROM PUBLIC,anon,authenticated;
ALTER TABLE public.purchase_supplier_invoice_events
  DROP CONSTRAINT IF EXISTS purchase_supplier_invoice_events_action_check;
ALTER TABLE public.purchase_supplier_invoice_events
  ADD CONSTRAINT purchase_supplier_invoice_events_action_check
  CHECK (action IN ('recorded_matched','recorded_variance_pending','variance_approved','variance_rejected','due_date_recorded'));
CREATE OR REPLACE FUNCTION public.record_purchase_supplier_invoice_due_date(
  p_invoice_id uuid,
  p_due_date date,
  p_source_evidence_id uuid,
  p_source_reference text,
  p_reason text,
  p_idempotency_key uuid
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_invoice public.purchase_supplier_invoices%ROWTYPE;
  v_existing public.purchase_supplier_invoice_due_dates%ROWTYPE;
  v_row public.purchase_supplier_invoice_due_dates%ROWTYPE;
  v_reference text:=btrim(coalesce(p_source_reference,''));
  v_reason text:=btrim(coalesce(p_reason,''));
  v_fingerprint text;
BEGIN
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to record supplier invoice due date';
  END IF;
  IF p_invoice_id IS NULL OR p_due_date IS NULL OR p_source_evidence_id IS NULL
     OR p_idempotency_key IS NULL
     OR char_length(v_reference) NOT BETWEEN 3 AND 200
     OR char_length(v_reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice due-date evidence is incomplete';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('supplier-invoice-due-date:'||p_invoice_id::text));
  SELECT i.* INTO v_invoice
  FROM public.purchase_supplier_invoices i
  WHERE i.id=p_invoice_id AND i.organization_id=v_org
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier invoice is not available in this organization';
  END IF;
  IF v_invoice.match_status<>'matched' OR v_invoice.tax_amount<>0 THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='cashflow due date requires a fully matched supplier invoice with no unresolved tax or price variance';
  END IF;
  IF p_due_date<v_invoice.invoice_date OR p_due_date>v_invoice.invoice_date+interval '10 years' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier invoice due date must be on/after invoice date and within ten years';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.purchase_supplier_invoice_evidence e
    WHERE e.id=p_source_evidence_id AND e.organization_id=v_org AND e.invoice_id=v_invoice.id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='due date must be supported by an attached source document for this invoice';
  END IF;

  v_fingerprint:=pg_catalog.md5(pg_catalog.jsonb_build_array(
    p_invoice_id,p_due_date,p_source_evidence_id,v_reference,v_reason
  )::text);

  SELECT d.* INTO v_existing
  FROM public.purchase_supplier_invoice_due_dates d
  WHERE d.organization_id=v_org AND d.idempotency_key=p_idempotency_key
  FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint<>v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='supplier due-date idempotency key was reused with a changed payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing.id,'invoice_id',v_existing.invoice_id,'due_date',v_existing.due_date,
      'source_evidence_id',v_existing.source_evidence_id,'source_reference',v_existing.source_reference,
      'reason',v_existing.reason,'recorded_by_profile_id',v_existing.recorded_by_profile_id,
      'recorded_at',v_existing.recorded_at,'replayed',true
    );
  END IF;

  SELECT d.* INTO v_existing
  FROM public.purchase_supplier_invoice_due_dates d
  WHERE d.organization_id=v_org AND d.invoice_id=v_invoice.id
  FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint<>v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='supplier invoice already has a different immutable due-date source';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing.id,'invoice_id',v_existing.invoice_id,'due_date',v_existing.due_date,
      'source_evidence_id',v_existing.source_evidence_id,'source_reference',v_existing.source_reference,
      'reason',v_existing.reason,'recorded_by_profile_id',v_existing.recorded_by_profile_id,
      'recorded_at',v_existing.recorded_at,'replayed',true
    );
  END IF;

  INSERT INTO public.purchase_supplier_invoice_due_dates(
    organization_id,invoice_id,due_date,source_evidence_id,source_reference,reason,
    idempotency_key,payload_fingerprint,recorded_by_profile_id
  ) VALUES (
    v_org,v_invoice.id,p_due_date,p_source_evidence_id,v_reference,v_reason,
    p_idempotency_key,v_fingerprint,v_actor
  ) RETURNING * INTO v_row;

  INSERT INTO public.purchase_supplier_invoice_events(
    organization_id,invoice_id,actor_profile_id,action,reason,details
  ) VALUES (
    v_org,v_invoice.id,v_actor,'due_date_recorded',v_reason,
    pg_catalog.jsonb_build_object(
      'due_date',p_due_date,'due_date_evidence_id',v_row.id,
      'source_evidence_id',p_source_evidence_id,'source_reference',v_reference
    )
  );

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    v_org,v_actor,'supplier_invoice.due_date_recorded','supplier_invoice',v_invoice.id,
    '{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'due_date',p_due_date,'due_date_evidence_id',v_row.id,
      'source_evidence_id',p_source_evidence_id,'source_reference',v_reference
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'id',v_row.id,'invoice_id',v_row.invoice_id,'due_date',v_row.due_date,
    'source_evidence_id',v_row.source_evidence_id,'source_reference',v_row.source_reference,
    'reason',v_row.reason,'recorded_by_profile_id',v_row.recorded_by_profile_id,
    'recorded_at',v_row.recorded_at,'replayed',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.record_purchase_supplier_invoice_due_date(uuid,date,uuid,text,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_purchase_supplier_invoice_due_date(uuid,date,uuid,text,text,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_purchase_supplier_invoice_due_dates(
  p_invoice_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_rows jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read supplier invoice due dates';
  END IF;
  IF p_invoice_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.purchase_supplier_invoices i
    WHERE i.id=p_invoice_id AND i.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='supplier invoice is not available in this organization';
  END IF;
  SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',d.id,'invoice_id',d.invoice_id,'due_date',d.due_date,
    'source_evidence_id',d.source_evidence_id,'source_reference',d.source_reference,
    'reason',d.reason,'recorded_by_profile_id',d.recorded_by_profile_id,'recorded_at',d.recorded_at
  ) ORDER BY d.due_date,d.invoice_id),'[]'::jsonb)
  INTO v_rows
  FROM public.purchase_supplier_invoice_due_dates d
  WHERE d.organization_id=v_org AND (p_invoice_id IS NULL OR d.invoice_id=p_invoice_id);
  RETURN v_rows;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_purchase_supplier_invoice_due_dates(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_purchase_supplier_invoice_due_dates(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.supplier_invoice_verified_due_receipts(
  p_organization_id uuid,
  p_currency text DEFAULT NULL
)
RETURNS TABLE (
  receipt_id uuid, receipt_number text, supplier_id uuid, supplier_name text, currency text,
  invoice_id uuid, invoice_number text, invoice_created_at timestamptz,
  due_date date, due_date_evidence_id uuid, due_date_recorded_at timestamptz,
  outstanding_payable numeric, source_journal_entry_id uuid, receipt_date date
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
WITH open_receipts AS MATERIALIZED (
  SELECT r.*
  FROM public.supplier_payment_open_receipts(p_organization_id,NULL,p_currency) r
  WHERE r.outstanding_payable>0
),
item_invoice_coverage AS (
  SELECT
    ri.id AS receipt_item_id,ri.receipt_id,ri.quantity_received,
    count(DISTINCT line.invoice_id)::integer AS invoice_count,
    (array_agg(line.invoice_id ORDER BY line.invoice_id))[1] AS invoice_id,
    coalesce(sum(line.invoiced_quantity),0)::numeric(15,3) AS invoiced_quantity
  FROM public.purchase_receipt_items ri
  LEFT JOIN public.purchase_supplier_invoice_lines line
    ON line.organization_id=ri.organization_id AND line.receipt_item_id=ri.id
   AND EXISTS (
     SELECT 1 FROM public.purchase_supplier_invoices active_invoice
     WHERE active_invoice.organization_id=line.organization_id
       AND active_invoice.id=line.invoice_id
       AND active_invoice.match_status<>'variance_rejected'
   )
  WHERE ri.organization_id=p_organization_id
  GROUP BY ri.id,ri.receipt_id,ri.quantity_received
),
receipt_coverage AS (
  SELECT
    c.receipt_id,count(*)::integer AS item_count,
    count(*) FILTER (
      WHERE c.invoice_count=1 AND c.invoiced_quantity=c.quantity_received
    )::integer AS fully_billed_item_count,
    count(DISTINCT c.invoice_id)::integer AS invoice_count,
    (array_agg(c.invoice_id ORDER BY c.invoice_id))[1] AS invoice_id
  FROM item_invoice_coverage c
  GROUP BY c.receipt_id
),
ready AS (
  SELECT
    o.receipt_id,o.receipt_number,o.supplier_id,o.supplier_name,o.currency,
    i.id AS invoice_id,i.supplier_invoice_number AS invoice_number,i.created_at AS invoice_created_at,
    d.due_date,d.id AS due_date_evidence_id,d.recorded_at AS due_date_recorded_at,
    o.outstanding_payable,o.source_journal_entry_id,o.receipt_date
  FROM open_receipts o
  JOIN receipt_coverage c ON c.receipt_id=o.receipt_id
    AND c.invoice_count=1 AND c.item_count=c.fully_billed_item_count
  JOIN public.purchase_supplier_invoices i
    ON i.id=c.invoice_id AND i.organization_id=p_organization_id
    AND i.supplier_id=o.supplier_id AND i.currency=o.currency
    AND i.match_status='matched' AND i.tax_amount=0
  JOIN public.purchase_supplier_invoice_due_dates d
    ON d.invoice_id=i.id AND d.organization_id=i.organization_id
  WHERE o.reserved_payment_total=o.posted_payment_total
    AND EXISTS (
      SELECT 1 FROM public.purchase_supplier_invoice_evidence evidence
      WHERE evidence.organization_id=i.organization_id AND evidence.invoice_id=i.id
        AND evidence.id=d.source_evidence_id
    )
)
SELECT
  ready.receipt_id,ready.receipt_number,ready.supplier_id,ready.supplier_name,ready.currency,
  ready.invoice_id,ready.invoice_number,ready.invoice_created_at,
  ready.due_date,ready.due_date_evidence_id,ready.due_date_recorded_at,
  ready.outstanding_payable,ready.source_journal_entry_id,ready.receipt_date
FROM ready
$function$;
REVOKE ALL ON FUNCTION public.supplier_invoice_verified_due_receipts(uuid,text) FROM PUBLIC,anon,authenticated,service_role;
CREATE OR REPLACE FUNCTION public.fetch_supplier_payable_cashflow_schedule(
  p_from date,
  p_to date,
  p_as_of timestamptz,
  p_currency text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_role text;
  v_period jsonb;
  v_entries jsonb:='[]'::jsonb;
  v_evidence jsonb:='[]'::jsonb;
  v_unresolved integer:=0;
  v_overdue integer:=0;
  v_currency text:=nullif(pg_catalog.upper(pg_catalog.btrim(coalesce(p_currency,''))),'');
  v_today date;
  v_now timestamptz:=statement_timestamp();
BEGIN
  SELECT p.organization_id,r.role INTO v_org,v_role
  FROM public.profiles p
  JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    AND r.role IN ('admin','manager')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END
  LIMIT 1;
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required for supplier payable schedule';
  END IF;
  v_today:=(p_as_of AT TIME ZONE 'UTC')::date;
  IF p_from IS NULL OR p_to IS NULL OR p_as_of IS NULL OR p_from>p_to
     OR p_from<v_today OR p_to>v_today+90
     OR p_as_of<v_now-interval '5 minutes' OR p_as_of>v_now+interval '1 minute'
     OR (v_currency IS NOT NULL AND v_currency !~ '^[A-Z]{3}$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='supplier payable schedule period, currency or as-of snapshot is invalid';
  END IF;
  v_period:=pg_catalog.jsonb_build_object('from',p_from::text,'to',p_to::text);

  WITH open_receipts AS (
    SELECT * FROM public.supplier_payment_open_receipts(v_org,NULL,v_currency)
    WHERE outstanding_payable>0
  ),
  verified AS (
    SELECT * FROM public.supplier_invoice_verified_due_receipts(v_org,v_currency)
  )
  SELECT count(*)::integer INTO v_unresolved
  FROM open_receipts o
  WHERE NOT EXISTS (SELECT 1 FROM verified v WHERE v.receipt_id=o.receipt_id);

  SELECT count(*)::integer INTO v_overdue
  FROM public.supplier_invoice_verified_due_receipts(v_org,v_currency) v
  WHERE v.due_date<p_from;

  WITH verified AS (
    SELECT * FROM public.supplier_invoice_verified_due_receipts(v_org,v_currency)
  ),
  invoice_positions AS (
    SELECT
      invoice_id,invoice_number,invoice_created_at,supplier_id,supplier_name,currency,due_date,
      sum(outstanding_payable)::numeric(18,2) AS amount,
      (array_agg(due_date_evidence_id ORDER BY receipt_id))[1] AS due_date_evidence_id,
      min(due_date_recorded_at) AS due_date_recorded_at,
      (array_agg(receipt_id::text ORDER BY receipt_id))[1:98] AS receipt_ids
    FROM verified
    WHERE due_date BETWEEN p_from AND p_to
    GROUP BY invoice_id,invoice_number,invoice_created_at,supplier_id,supplier_name,currency,due_date
  )
  SELECT coalesce(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id','supplier-invoice-outflow:'||p.invoice_id::text,
      'direction','OUTFLOW',
      'dueDate',p.due_date::text,
      'amount',pg_catalog.jsonb_build_object(
        'id','metric:supplier-payable:'||p.invoice_id::text,
        'key','supplier.payable.outstanding',
        'value',p.amount::text,
        'unit','CURRENCY',
        'currency',p.currency,
        'status','VERIFIED',
        'completeness','COMPLETE',
        'quality','ACCEPTABLE',
        'asOf',p_as_of,
        'lineage',pg_catalog.jsonb_build_object(
          'evidenceIds',
            pg_catalog.to_jsonb(ARRAY[
              'supplier-invoice:'||p.invoice_id::text,
              'supplier-invoice-due-date:'||p.due_date_evidence_id::text
            ]::text[] || ARRAY(
              SELECT 'supplier-receipt-open-payable:'||receipt_id
              FROM pg_catalog.unnest(p.receipt_ids) AS receipt_id
            )),
          'formulaId','nasr1.supplier-posted-payable-after-settlements',
          'formulaVersion','1'
        )
      )
    ) ORDER BY p.due_date,p.supplier_name,p.invoice_id
  ),'[]'::jsonb)
  INTO v_entries
  FROM invoice_positions p;

  WITH verified AS (
    SELECT * FROM public.supplier_invoice_verified_due_receipts(v_org,v_currency)
    WHERE due_date BETWEEN p_from AND p_to
  ),
  invoice_rows AS (
    SELECT DISTINCT invoice_id,invoice_number,invoice_created_at,currency
    FROM verified
  ),
  due_rows AS (
    SELECT DISTINCT due_date_evidence_id,invoice_id,due_date_recorded_at,currency
    FROM verified
  ),
  receipt_rows AS (
    SELECT DISTINCT receipt_id,source_journal_entry_id,receipt_date,currency
    FROM verified
  ),
  evidence_rows AS (
    SELECT
      'supplier-invoice:'||i.invoice_id::text AS id,
      pg_catalog.jsonb_build_object(
        'id','supplier-invoice:'||i.invoice_id::text,
        'source',pg_catalog.jsonb_build_object('kind','TABLE','name','purchase_supplier_invoices','recordId',i.invoice_id::text),
        'sourceTimestamp',i.invoice_created_at,'asOf',p_as_of,'period',v_period,'currency',i.currency,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      ) AS payload
    FROM invoice_rows i
    UNION ALL
    SELECT
      'supplier-invoice-due-date:'||d.due_date_evidence_id::text,
      pg_catalog.jsonb_build_object(
        'id','supplier-invoice-due-date:'||d.due_date_evidence_id::text,
        'source',pg_catalog.jsonb_build_object('kind','TABLE','name','purchase_supplier_invoice_due_dates','recordId',d.due_date_evidence_id::text),
        'sourceTimestamp',d.due_date_recorded_at,'asOf',p_as_of,'period',v_period,'currency',d.currency,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      )
    FROM due_rows d
    UNION ALL
    SELECT
      'supplier-receipt-open-payable:'||r.receipt_id::text,
      pg_catalog.jsonb_build_object(
        'id','supplier-receipt-open-payable:'||r.receipt_id::text,
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','supplier_payment_open_receipts','recordId',r.receipt_id::text),
        'sourceTimestamp',p_as_of,'asOf',p_as_of,'period',v_period,'currency',r.currency,
        'status','VERIFIED','completeness','COMPLETE','quality','ACCEPTABLE','warnings','[]'::jsonb
      )
    FROM receipt_rows r
  )
  SELECT coalesce(pg_catalog.jsonb_agg(payload ORDER BY id),'[]'::jsonb)
  INTO v_evidence FROM evidence_rows;

  RETURN pg_catalog.jsonb_build_object(
    'status',CASE WHEN v_unresolved=0 AND v_overdue=0 THEN 'OK' ELSE 'PARTIAL' END,
    'completeness',CASE WHEN v_unresolved=0 AND v_overdue=0 THEN 'COMPLETE' ELSE 'PARTIAL' END,
    'quality',CASE WHEN v_unresolved=0 AND v_overdue=0 THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
    'asOf',p_as_of,'period',v_period,'currency',v_currency,'sideEffects','NONE',
    'entries',v_entries,'evidenceRecords',v_evidence,
    'unresolvedReceiptCount',v_unresolved,'overdueReceiptCount',v_overdue,
    'warnings',CASE
      WHEN v_unresolved>0 AND v_overdue>0 THEN pg_catalog.jsonb_build_array(
        'Supplier outflow coverage is incomplete: open receipts lack a unique matched invoice due-date source, or payment drafts are not posted.',
        'Overdue supplier receipts exist outside the forward forecast window; they are not assigned a fabricated future date.'
      )
      WHEN v_unresolved>0 THEN pg_catalog.jsonb_build_array(
        'Supplier outflow coverage is incomplete: open receipts lack a unique matched zero-tax invoice, attached due-date source, full receipt-line coverage, or fully posted payment state.'
      )
      WHEN v_overdue>0 THEN pg_catalog.jsonb_build_array(
        'Overdue supplier receipts exist outside the forward forecast window; they are not assigned a fabricated future date.'
      )
      ELSE '[]'::jsonb
    END
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_supplier_payable_cashflow_schedule(date,date,timestamptz,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_supplier_payable_cashflow_schedule(date,date,timestamptz,text) TO authenticated;
COMMENT ON TABLE public.purchase_supplier_invoice_due_dates IS
  'Append-only source-attested supplier invoice due dates. Each date is linked to an attached same-tenant invoice document.';

-- SOURCE: 20261106320000_finance_cash_opening_and_bank_reconciliation.sql
CREATE TABLE public.finance_cash_account_evidence (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  settlement_account_mapping_id uuid NOT NULL,
  evidence_kind text NOT NULL CHECK (evidence_kind IN ('opening_balance','cash_count','bank_statement')),
  storage_path text NOT NULL UNIQUE,
  file_name text NOT NULL CHECK (
    char_length(btrim(file_name)) BETWEEN 1 AND 180
    AND file_name !~ '[[:cntrl:]/]'
    AND position(chr(92) in file_name) = 0
  ),
  mime_type text NOT NULL CHECK (mime_type IN ('application/pdf','image/jpeg','image/png','image/webp')),
  byte_size bigint NOT NULL CHECK (byte_size BETWEEN 1 AND 10485760),
  content_sha256 text NOT NULL CHECK (content_sha256 ~ '^[0-9a-f]{64}$'),
  uploaded_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  FOREIGN KEY (organization_id,settlement_account_mapping_id)
    REFERENCES public.purchase_supplier_payment_settlement_accounts(organization_id,id) ON DELETE RESTRICT,
  CHECK (storage_path ~ (
    '^' || settlement_account_mapping_id::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$'
  ))
);
GRANT ALL ON TABLE public."finance_cash_account_evidence" TO service_role;
CREATE INDEX finance_cash_account_evidence_mapping_idx
  ON public.finance_cash_account_evidence(organization_id,settlement_account_mapping_id,created_at DESC,id);
CREATE TABLE public.finance_cash_opening_balance_proposals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  settlement_account_mapping_id uuid NOT NULL,
  evidence_id uuid NOT NULL,
  as_of_date date NOT NULL,
  opening_balance numeric(18,2) NOT NULL CHECK (
    opening_balance > -10000000000000000 AND opening_balance < 10000000000000000
  ),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,idempotency_key),
  FOREIGN KEY (organization_id,settlement_account_mapping_id)
    REFERENCES public.purchase_supplier_payment_settlement_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,evidence_id)
    REFERENCES public.finance_cash_account_evidence(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."finance_cash_opening_balance_proposals" TO service_role;
CREATE INDEX finance_cash_opening_balance_proposals_scope_idx
  ON public.finance_cash_opening_balance_proposals(organization_id,settlement_account_mapping_id,as_of_date DESC,created_at DESC);
CREATE TABLE public.finance_cash_opening_balance_reviews (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  proposal_id uuid NOT NULL,
  decision text NOT NULL CHECK (decision IN ('approved','rejected')),
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 3 AND 500),
  reviewer_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  posted_gl_balance numeric(18,2) NOT NULL,
  posted_gl_line_count integer NOT NULL CHECK (posted_gl_line_count >= 0),
  reviewed_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,proposal_id),
  FOREIGN KEY (organization_id,proposal_id)
    REFERENCES public.finance_cash_opening_balance_proposals(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."finance_cash_opening_balance_reviews" TO service_role;
CREATE INDEX finance_cash_opening_balance_reviews_decision_idx
  ON public.finance_cash_opening_balance_reviews(organization_id,decision,reviewed_at DESC);
CREATE TABLE public.finance_bank_statements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  settlement_account_mapping_id uuid NOT NULL,
  evidence_id uuid NOT NULL,
  statement_reference text NOT NULL CHECK (char_length(btrim(statement_reference)) BETWEEN 2 AND 120),
  period_from date NOT NULL,
  period_to date NOT NULL,
  statement_opening_balance numeric(18,2) NOT NULL CHECK (
    statement_opening_balance > -10000000000000000 AND statement_opening_balance < 10000000000000000
  ),
  statement_closing_balance numeric(18,2) NOT NULL CHECK (
    statement_closing_balance > -10000000000000000 AND statement_closing_balance < 10000000000000000
  ),
  currency text NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  FOREIGN KEY (organization_id,settlement_account_mapping_id)
    REFERENCES public.purchase_supplier_payment_settlement_accounts(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,evidence_id)
    REFERENCES public.finance_cash_account_evidence(organization_id,id) ON DELETE RESTRICT,
  CHECK (period_to >= period_from AND (period_to - period_from) <= 93)
);
GRANT ALL ON TABLE public."finance_bank_statements" TO service_role;
CREATE INDEX finance_bank_statements_account_period_idx
  ON public.finance_bank_statements(organization_id,settlement_account_mapping_id,period_from,period_to);
CREATE TABLE public.finance_bank_statement_voids (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  statement_id uuid NOT NULL,
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 3 AND 500),
  voided_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  voided_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,statement_id),
  FOREIGN KEY (organization_id,statement_id)
    REFERENCES public.finance_bank_statements(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."finance_bank_statement_voids" TO service_role;
CREATE TABLE public.finance_bank_statement_lines (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  statement_id uuid NOT NULL,
  line_number integer NOT NULL CHECK (line_number BETWEEN 1 AND 10000),
  transaction_date date NOT NULL,
  external_reference text CHECK (external_reference IS NULL OR char_length(external_reference) <= 160),
  description text NOT NULL CHECK (char_length(btrim(description)) BETWEEN 2 AND 500),
  signed_amount numeric(18,2) NOT NULL CHECK (
    signed_amount <> 0 AND signed_amount > -10000000000000000 AND signed_amount < 10000000000000000
  ),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,statement_id,line_number),
  UNIQUE (organization_id,idempotency_key),
  FOREIGN KEY (organization_id,statement_id)
    REFERENCES public.finance_bank_statements(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."finance_bank_statement_lines" TO service_role;
CREATE INDEX finance_bank_statement_lines_scope_idx
  ON public.finance_bank_statement_lines(organization_id,statement_id,transaction_date,line_number);
CREATE TABLE public.finance_bank_statement_line_matches (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  statement_line_id uuid NOT NULL,
  journal_entry_id uuid NOT NULL,
  journal_line_number integer NOT NULL,
  matched_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  matched_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,statement_line_id),
  FOREIGN KEY (organization_id,statement_line_id)
    REFERENCES public.finance_bank_statement_lines(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id,journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id,id) ON DELETE RESTRICT,
  FOREIGN KEY (journal_entry_id,journal_line_number)
    REFERENCES public.accounting_journal_lines(journal_entry_id,line_number) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."finance_bank_statement_line_matches" TO service_role;
CREATE TABLE public.finance_bank_statement_reconciliation_runs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  statement_id uuid NOT NULL,
  run_number integer NOT NULL CHECK (run_number >= 1),
  outcome text NOT NULL CHECK (outcome IN ('VERIFIED','NEEDS_REVIEW')),
  statement_difference numeric(18,2) NOT NULL,
  ledger_difference numeric(18,2) NOT NULL,
  unmatched_statement_lines integer NOT NULL CHECK (unmatched_statement_lines >= 0),
  unmatched_ledger_lines integer NOT NULL CHECK (unmatched_ledger_lines >= 0),
  statement_line_count integer NOT NULL CHECK (statement_line_count >= 0),
  matched_line_count integer NOT NULL CHECK (matched_line_count >= 0),
  statement_net_movement numeric(18,2) NOT NULL,
  ledger_net_movement numeric(18,2) NOT NULL,
  reviewed_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  reviewed_at timestamptz NOT NULL DEFAULT now(),
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 3 AND 500),
  UNIQUE (organization_id,id),
  UNIQUE (organization_id,statement_id,run_number),
  FOREIGN KEY (organization_id,statement_id)
    REFERENCES public.finance_bank_statements(organization_id,id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."finance_bank_statement_reconciliation_runs" TO service_role;
ALTER TABLE public.finance_cash_account_evidence ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.finance_cash_opening_balance_proposals ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.finance_cash_opening_balance_reviews ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.finance_bank_statements ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.finance_bank_statement_voids ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.finance_bank_statement_lines ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.finance_bank_statement_line_matches ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.finance_bank_statement_reconciliation_runs ENABLE ROW LEVEL SECURITY;
CREATE POLICY finance_cash_evidence_read ON public.finance_cash_account_evidence
  FOR SELECT TO authenticated USING (
    public.can_manage_finance()
    AND organization_id = (SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY finance_cash_opening_proposals_read ON public.finance_cash_opening_balance_proposals
  FOR SELECT TO authenticated USING (
    public.can_manage_finance()
    AND organization_id = (SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY finance_cash_opening_reviews_read ON public.finance_cash_opening_balance_reviews
  FOR SELECT TO authenticated USING (
    public.can_manage_finance()
    AND organization_id = (SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY finance_bank_statements_read ON public.finance_bank_statements
  FOR SELECT TO authenticated USING (
    public.can_manage_finance()
    AND organization_id = (SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY finance_bank_statement_voids_read ON public.finance_bank_statement_voids
  FOR SELECT TO authenticated USING (
    public.can_manage_finance()
    AND organization_id = (SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY finance_bank_statement_lines_read ON public.finance_bank_statement_lines
  FOR SELECT TO authenticated USING (
    public.can_manage_finance()
    AND organization_id = (SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY finance_bank_statement_matches_read ON public.finance_bank_statement_line_matches
  FOR SELECT TO authenticated USING (
    public.can_manage_finance()
    AND organization_id = (SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
CREATE POLICY finance_bank_reconciliation_runs_read ON public.finance_bank_statement_reconciliation_runs
  FOR SELECT TO authenticated USING (
    public.can_manage_finance()
    AND organization_id = (SELECT p.organization_id FROM public.profiles p
      WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true)
  );
GRANT SELECT ON public.finance_cash_account_evidence,
  public.finance_cash_opening_balance_proposals,
  public.finance_cash_opening_balance_reviews,
  public.finance_bank_statements,
  public.finance_bank_statement_voids,
  public.finance_bank_statement_lines,
  public.finance_bank_statement_line_matches,
  public.finance_bank_statement_reconciliation_runs TO authenticated;
REVOKE INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER
  ON public.finance_cash_account_evidence,
  public.finance_cash_opening_balance_proposals,
  public.finance_cash_opening_balance_reviews,
  public.finance_bank_statements,
  public.finance_bank_statement_voids,
  public.finance_bank_statement_lines,
  public.finance_bank_statement_line_matches,
  public.finance_bank_statement_reconciliation_runs FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.guard_finance_cash_reconciliation_immutable()
RETURNS trigger LANGUAGE plpgsql SET search_path=''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='finance cash evidence and reconciliation rows are append-only';
END;
$function$;
CREATE TRIGGER finance_cash_evidence_immutable
  BEFORE UPDATE OR DELETE ON public.finance_cash_account_evidence
  FOR EACH ROW EXECUTE FUNCTION public.guard_finance_cash_reconciliation_immutable();
CREATE TRIGGER finance_cash_opening_proposal_immutable
  BEFORE UPDATE OR DELETE ON public.finance_cash_opening_balance_proposals
  FOR EACH ROW EXECUTE FUNCTION public.guard_finance_cash_reconciliation_immutable();
CREATE TRIGGER finance_cash_opening_review_immutable
  BEFORE UPDATE OR DELETE ON public.finance_cash_opening_balance_reviews
  FOR EACH ROW EXECUTE FUNCTION public.guard_finance_cash_reconciliation_immutable();
CREATE TRIGGER finance_bank_statement_immutable
  BEFORE UPDATE OR DELETE ON public.finance_bank_statements
  FOR EACH ROW EXECUTE FUNCTION public.guard_finance_cash_reconciliation_immutable();
CREATE TRIGGER finance_bank_statement_void_immutable
  BEFORE UPDATE OR DELETE ON public.finance_bank_statement_voids
  FOR EACH ROW EXECUTE FUNCTION public.guard_finance_cash_reconciliation_immutable();
CREATE TRIGGER finance_bank_statement_line_immutable
  BEFORE UPDATE OR DELETE ON public.finance_bank_statement_lines
  FOR EACH ROW EXECUTE FUNCTION public.guard_finance_cash_reconciliation_immutable();
CREATE TRIGGER finance_bank_statement_match_immutable
  BEFORE UPDATE OR DELETE ON public.finance_bank_statement_line_matches
  FOR EACH ROW EXECUTE FUNCTION public.guard_finance_cash_reconciliation_immutable();
CREATE TRIGGER finance_bank_reconciliation_run_immutable
  BEFORE UPDATE OR DELETE ON public.finance_bank_statement_reconciliation_runs
  FOR EACH ROW EXECUTE FUNCTION public.guard_finance_cash_reconciliation_immutable();
DROP POLICY IF EXISTS finance_cash_account_evidence_read ON storage.objects;
CREATE POLICY finance_cash_account_evidence_read ON storage.objects
  FOR SELECT TO authenticated USING (
    bucket_id='finance-cash-account-evidence'
    AND public.can_manage_finance()
    AND EXISTS (
      SELECT 1 FROM public.purchase_supplier_payment_settlement_accounts m
      JOIN public.profiles p ON p.organization_id=m.organization_id
      WHERE m.id::text=(storage.foldername(name))[1]
        AND p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
DROP POLICY IF EXISTS finance_cash_account_evidence_upload ON storage.objects;
CREATE POLICY finance_cash_account_evidence_upload ON storage.objects
  FOR INSERT TO authenticated WITH CHECK (
    bucket_id='finance-cash-account-evidence'
    AND public.can_manage_finance()
    AND name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$'
    AND EXISTS (
      SELECT 1 FROM public.purchase_supplier_payment_settlement_accounts m
      JOIN public.profiles p ON p.organization_id=m.organization_id
      WHERE m.id::text=(storage.foldername(name))[1]
        AND p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
  );
DROP POLICY IF EXISTS finance_cash_account_evidence_orphan_cleanup ON storage.objects;
CREATE POLICY finance_cash_account_evidence_orphan_cleanup ON storage.objects
  FOR DELETE TO authenticated USING (
    bucket_id='finance-cash-account-evidence'
    AND public.can_manage_finance()
    AND EXISTS (
      SELECT 1 FROM public.purchase_supplier_payment_settlement_accounts m
      JOIN public.profiles p ON p.organization_id=m.organization_id
      WHERE m.id::text=(storage.foldername(name))[1]
        AND p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active=true
    )
    AND NOT EXISTS (SELECT 1 FROM public.finance_cash_account_evidence e WHERE e.storage_path=name)
  );
CREATE OR REPLACE FUNCTION public.record_finance_cash_account_evidence(
  p_settlement_account_mapping_id uuid,
  p_evidence_kind text,
  p_storage_path text,
  p_file_name text,
  p_mime_type text,
  p_byte_size bigint,
  p_content_sha256 text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_object jsonb;
  v_existing public.finance_cash_account_evidence%ROWTYPE;
  v_row public.finance_cash_account_evidence%ROWTYPE;
  v_mapping_kind text;
  v_actual_size bigint;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to register cash account evidence';
  END IF;
  IF p_settlement_account_mapping_id IS NULL
     OR p_evidence_kind IS NULL OR p_evidence_kind NOT IN ('opening_balance','cash_count','bank_statement')
     OR p_file_name IS NULL OR char_length(btrim(p_file_name)) NOT BETWEEN 1 AND 180
     OR p_file_name ~ '[[:cntrl:]/]' OR position(chr(92) in p_file_name)>0
     OR p_mime_type IS NULL OR p_mime_type NOT IN ('application/pdf','image/jpeg','image/png','image/webp')
     OR p_byte_size IS NULL OR p_byte_size NOT BETWEEN 1 AND 10485760
     OR p_content_sha256 IS NULL OR p_content_sha256 !~ '^[0-9a-f]{64}$'
     OR p_storage_path IS NULL
     OR p_storage_path !~ ('^' || p_settlement_account_mapping_id::text || '/[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}[.](pdf|jpg|png|webp)$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash account evidence metadata or path is invalid';
  END IF;
  IF (p_mime_type='application/pdf' AND p_storage_path !~ '[.]pdf$')
     OR (p_mime_type='image/jpeg' AND p_storage_path !~ '[.]jpg$')
     OR (p_mime_type='image/png' AND p_storage_path !~ '[.]png$')
     OR (p_mime_type='image/webp' AND p_storage_path !~ '[.]webp$') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash account evidence extension does not match MIME type';
  END IF;
  SELECT m.settlement_kind INTO v_mapping_kind FROM public.purchase_supplier_payment_settlement_accounts m
  WHERE m.id=p_settlement_account_mapping_id AND m.organization_id=v_org AND m.is_active;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='cash or bank account is not active in this organization';
  END IF;
  IF (p_evidence_kind='bank_statement' AND v_mapping_kind<>'bank')
     OR (p_evidence_kind='cash_count' AND v_mapping_kind<>'cash') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash count and bank statement evidence must use the matching account kind';
  END IF;
  SELECT o.metadata INTO v_object FROM storage.objects o
  WHERE o.bucket_id='finance-cash-account-evidence' AND o.name=p_storage_path;
  IF NOT FOUND OR coalesce(v_object->>'size','') !~ '^[0-9]+$' THEN
    RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='uploaded cash account evidence object is missing';
  END IF;
  v_actual_size:=(v_object->>'size')::bigint;
  IF v_actual_size<>p_byte_size OR v_actual_size NOT BETWEEN 1 AND 10485760
     OR coalesce(v_object->>'mimetype',p_mime_type)<>p_mime_type THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='cash account evidence object metadata mismatch';
  END IF;
  SELECT e.* INTO v_existing FROM public.finance_cash_account_evidence e WHERE e.storage_path=p_storage_path;
  IF FOUND THEN
    IF v_existing.organization_id=v_org
       AND v_existing.settlement_account_mapping_id=p_settlement_account_mapping_id
       AND v_existing.evidence_kind=p_evidence_kind
       AND v_existing.file_name=btrim(p_file_name)
       AND v_existing.mime_type=p_mime_type
       AND v_existing.byte_size=p_byte_size
       AND v_existing.content_sha256=p_content_sha256 THEN
      RETURN jsonb_build_object('id',v_existing.id,'storage_path',v_existing.storage_path,'evidence_kind',v_existing.evidence_kind,'replayed',true);
    END IF;
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='cash account evidence path already registered with different content';
  END IF;
  INSERT INTO public.finance_cash_account_evidence(
    organization_id,settlement_account_mapping_id,evidence_kind,storage_path,file_name,mime_type,byte_size,content_sha256,uploaded_by_profile_id
  ) VALUES (
    v_org,p_settlement_account_mapping_id,p_evidence_kind,p_storage_path,btrim(p_file_name),p_mime_type,p_byte_size,p_content_sha256,v_actor
  ) RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_account_evidence_registered','finance_cash_account_evidence',v_row.id,'{}'::jsonb,
    jsonb_build_object('mapping_id',v_row.settlement_account_mapping_id,'evidence_kind',v_row.evidence_kind,'sha256',v_row.content_sha256,'byte_size',v_row.byte_size));
  RETURN jsonb_build_object('id',v_row.id,'storage_path',v_row.storage_path,'evidence_kind',v_row.evidence_kind,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.record_finance_cash_account_evidence(uuid,text,text,text,text,bigint,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_finance_cash_account_evidence(uuid,text,text,text,text,bigint,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.submit_finance_cash_opening_balance(
  p_settlement_account_mapping_id uuid,
  p_evidence_id uuid,
  p_as_of_date date,
  p_opening_balance numeric,
  p_idempotency_key uuid
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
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
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to submit an opening balance';
  END IF;
  IF p_settlement_account_mapping_id IS NULL OR p_evidence_id IS NULL OR p_as_of_date IS NULL
     OR p_as_of_date>(statement_timestamp() AT TIME ZONE 'UTC')::date
     OR p_opening_balance IS NULL OR p_opening_balance<=-10000000000000000 OR p_opening_balance>=10000000000000000
     OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='opening balance submission is invalid';
  END IF;
  SELECT m.* INTO v_mapping FROM public.purchase_supplier_payment_settlement_accounts m
  WHERE m.id=p_settlement_account_mapping_id AND m.organization_id=v_org AND m.is_active FOR SHARE;
  SELECT e.* INTO v_evidence FROM public.finance_cash_account_evidence e
  WHERE e.id=p_evidence_id AND e.organization_id=v_org
    AND e.settlement_account_mapping_id=p_settlement_account_mapping_id
    AND e.evidence_kind IN ('opening_balance','cash_count') FOR SHARE;
  IF NOT FOUND OR v_mapping.id IS NULL OR v_evidence.id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='same-tenant opening evidence and active account mapping are required';
  END IF;
  v_fingerprint:=md5(jsonb_build_object(
    'mapping',p_settlement_account_mapping_id,'evidence',p_evidence_id,
    'date',p_as_of_date,'amount',p_opening_balance,'currency',v_mapping.currency
  )::text);
  SELECT p.* INTO v_existing FROM public.finance_cash_opening_balance_proposals p
  WHERE p.organization_id=v_org AND p.idempotency_key=p_idempotency_key FOR UPDATE;
  IF FOUND THEN
    IF v_existing.payload_fingerprint=v_fingerprint
       AND v_existing.settlement_account_mapping_id=p_settlement_account_mapping_id
       AND v_existing.evidence_id=p_evidence_id
       AND v_existing.as_of_date=p_as_of_date
       AND v_existing.opening_balance=p_opening_balance THEN
      RETURN jsonb_build_object('proposal_id',v_existing.id,'replayed',true);
    END IF;
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='opening balance idempotency key conflicts with another payload';
  END IF;
  INSERT INTO public.finance_cash_opening_balance_proposals(
    organization_id,settlement_account_mapping_id,evidence_id,as_of_date,opening_balance,currency,idempotency_key,payload_fingerprint,created_by_profile_id
  ) VALUES(v_org,p_settlement_account_mapping_id,p_evidence_id,p_as_of_date,p_opening_balance,v_mapping.currency,p_idempotency_key,v_fingerprint,v_actor)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_opening_balance_submitted','finance_cash_opening_balance_proposal',v_row.id,'{}'::jsonb,
    jsonb_build_object('mapping_id',v_row.settlement_account_mapping_id,'as_of_date',v_row.as_of_date,'amount',v_row.opening_balance,'currency',v_row.currency,'evidence_id',v_row.evidence_id));
  RETURN jsonb_build_object('proposal_id',v_row.id,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.submit_finance_cash_opening_balance(uuid,uuid,date,numeric,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.submit_finance_cash_opening_balance(uuid,uuid,date,numeric,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.review_finance_cash_opening_balance(
  p_proposal_id uuid,
  p_decision text,
  p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_proposal public.finance_cash_opening_balance_proposals%ROWTYPE;
  v_balance numeric(18,2):=0;
  v_line_count integer:=0;
  v_prior_approved integer:=0;
  v_review public.finance_cash_opening_balance_reviews%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to review an opening balance';
  END IF;
  IF p_proposal_id IS NULL OR p_decision NOT IN ('approved','rejected')
     OR p_reason IS NULL OR char_length(btrim(p_reason)) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='opening balance review decision and reason are required';
  END IF;
  SELECT p.* INTO v_proposal FROM public.finance_cash_opening_balance_proposals p
  WHERE p.id=p_proposal_id AND p.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='opening balance proposal is not available in this organization'; END IF;
  IF v_proposal.created_by_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='opening balance submitter cannot review the same proposal';
  END IF;
  IF EXISTS(SELECT 1 FROM public.finance_cash_opening_balance_reviews r WHERE r.organization_id=v_org AND r.proposal_id=v_proposal.id) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='opening balance proposal has already been reviewed';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('finance-opening:'||v_proposal.settlement_account_mapping_id::text||':'||v_proposal.as_of_date::text));
  IF p_decision='approved' THEN
    SELECT coalesce(sum(l.debit-l.credit),0)::numeric(18,2),count(*)::integer
      INTO v_balance,v_line_count
    FROM public.accounting_journal_lines l
    JOIN public.accounting_journal_entries e ON e.id=l.journal_entry_id AND e.organization_id=l.organization_id
    WHERE l.organization_id=v_org
      AND l.account_id=(SELECT m.accounting_account_id FROM public.purchase_supplier_payment_settlement_accounts m
        WHERE m.id=v_proposal.settlement_account_mapping_id AND m.organization_id=v_org)
      AND e.status='posted' AND e.entry_date<=v_proposal.as_of_date;
    IF v_line_count=0 OR v_balance IS DISTINCT FROM v_proposal.opening_balance THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='opening balance does not equal the same-account posted general-ledger balance as of the evidence date; post a reviewed opening journal first';
    END IF;
    SELECT count(*)::integer INTO v_prior_approved
    FROM public.finance_cash_opening_balance_proposals p
    JOIN public.finance_cash_opening_balance_reviews r ON r.organization_id=p.organization_id AND r.proposal_id=p.id
    WHERE p.organization_id=v_org
      AND p.settlement_account_mapping_id=v_proposal.settlement_account_mapping_id
      AND p.as_of_date=v_proposal.as_of_date AND r.decision='approved';
    IF v_prior_approved>0 THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='an approved opening balance already exists for this account and date';
    END IF;
  END IF;
  INSERT INTO public.finance_cash_opening_balance_reviews(
    organization_id,proposal_id,decision,reason,reviewer_profile_id,posted_gl_balance,posted_gl_line_count
  ) VALUES(v_org,v_proposal.id,p_decision,btrim(p_reason),v_actor,v_balance,v_line_count)
  RETURNING * INTO v_review;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.cash_opening_balance_reviewed','finance_cash_opening_balance_review',v_review.id,'{}'::jsonb,
    jsonb_build_object('proposal_id',v_proposal.id,'decision',v_review.decision,'reason',v_review.reason,'posted_gl_balance',v_balance,'posted_gl_line_count',v_line_count));
  RETURN jsonb_build_object('review_id',v_review.id,'decision',v_review.decision,'posted_gl_balance',v_balance,'posted_gl_line_count',v_line_count);
END;
$function$;
REVOKE ALL ON FUNCTION public.review_finance_cash_opening_balance(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.review_finance_cash_opening_balance(uuid,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_finance_bank_statement(
  p_settlement_account_mapping_id uuid,
  p_evidence_id uuid,
  p_statement_reference text,
  p_period_from date,
  p_period_to date,
  p_opening_balance numeric,
  p_closing_balance numeric
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_mapping public.purchase_supplier_payment_settlement_accounts%ROWTYPE;
  v_evidence public.finance_cash_account_evidence%ROWTYPE;
  v_row public.finance_bank_statements%ROWTYPE;
  v_previous_verified boolean:=false;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to register a bank statement';
  END IF;
  IF p_statement_reference IS NULL OR char_length(btrim(p_statement_reference)) NOT BETWEEN 2 AND 120
     OR p_period_from IS NULL OR p_period_to IS NULL OR p_period_to<p_period_from
     OR (p_period_to-p_period_from)>93
     OR p_period_to>(statement_timestamp() AT TIME ZONE 'UTC')::date
     OR p_opening_balance IS NULL OR p_closing_balance IS NULL
     OR p_opening_balance<=-10000000000000000 OR p_opening_balance>=10000000000000000
     OR p_closing_balance<=-10000000000000000 OR p_closing_balance>=10000000000000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='bank statement period, reference or balances are invalid';
  END IF;
  SELECT m.* INTO v_mapping FROM public.purchase_supplier_payment_settlement_accounts m
  WHERE m.id=p_settlement_account_mapping_id AND m.organization_id=v_org AND m.is_active AND m.settlement_kind='bank';
  SELECT e.* INTO v_evidence FROM public.finance_cash_account_evidence e
  WHERE e.id=p_evidence_id AND e.organization_id=v_org
    AND e.settlement_account_mapping_id=p_settlement_account_mapping_id AND e.evidence_kind='bank_statement';
  IF v_mapping.id IS NULL OR v_evidence.id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='same-tenant bank statement evidence and active bank account are required';
  END IF;
  IF EXISTS(
    SELECT 1 FROM public.finance_bank_statements s
    WHERE s.organization_id=v_org AND s.settlement_account_mapping_id=p_settlement_account_mapping_id
      AND NOT EXISTS (SELECT 1 FROM public.finance_bank_statement_voids v
        WHERE v.organization_id=s.organization_id AND v.statement_id=s.id)
      AND daterange(s.period_from,s.period_to,'[]') && daterange(p_period_from,p_period_to,'[]')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='bank statement period overlaps an existing statement for this account';
  END IF;
  -- Every statement must continue either an independently approved opening balance (prior day)
  -- or the immediately preceding verified statement. A new chain cannot begin from an unproved amount.
  SELECT EXISTS (
    SELECT 1 FROM public.finance_cash_opening_balance_proposals p
    JOIN public.finance_cash_opening_balance_reviews r
      ON r.organization_id=p.organization_id AND r.proposal_id=p.id AND r.decision='approved'
    WHERE p.organization_id=v_org AND p.settlement_account_mapping_id=p_settlement_account_mapping_id
      AND p.as_of_date=p_period_from-1 AND p.opening_balance=p_opening_balance AND p.currency=v_mapping.currency
  ) OR EXISTS (
    SELECT 1 FROM public.finance_bank_statements previous
    JOIN LATERAL (
      SELECT r.outcome FROM public.finance_bank_statement_reconciliation_runs r
      WHERE r.organization_id=previous.organization_id AND r.statement_id=previous.id
      ORDER BY r.run_number DESC LIMIT 1
    ) proof ON proof.outcome='VERIFIED'
    WHERE previous.organization_id=v_org AND previous.settlement_account_mapping_id=p_settlement_account_mapping_id
      AND previous.period_to=p_period_from-1 AND previous.statement_closing_balance=p_opening_balance
      AND previous.currency=v_mapping.currency
  ) INTO v_previous_verified;
  IF NOT v_previous_verified THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='bank statement opening balance must equal an independently approved prior-day opening balance or the previous verified statement closing balance';
  END IF;
  INSERT INTO public.finance_bank_statements(
    organization_id,settlement_account_mapping_id,evidence_id,statement_reference,period_from,period_to,
    statement_opening_balance,statement_closing_balance,currency,created_by_profile_id
  ) VALUES(v_org,p_settlement_account_mapping_id,p_evidence_id,btrim(p_statement_reference),p_period_from,p_period_to,
    p_opening_balance,p_closing_balance,v_mapping.currency,v_actor)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.bank_statement_registered','finance_bank_statement',v_row.id,'{}'::jsonb,
    jsonb_build_object('mapping_id',v_row.settlement_account_mapping_id,'period_from',v_row.period_from,'period_to',v_row.period_to,
      'opening_balance',v_row.statement_opening_balance,'closing_balance',v_row.statement_closing_balance,'currency',v_row.currency,'evidence_id',v_row.evidence_id));
  RETURN jsonb_build_object('statement_id',v_row.id,'currency',v_row.currency,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_finance_bank_statement(uuid,uuid,text,date,date,numeric,numeric) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_finance_bank_statement(uuid,uuid,text,date,date,numeric,numeric) TO authenticated;
CREATE OR REPLACE FUNCTION public.void_finance_bank_statement(
  p_statement_id uuid,
  p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_statement public.finance_bank_statements%ROWTYPE;
  v_existing public.finance_bank_statement_voids%ROWTYPE;
  v_row public.finance_bank_statement_voids%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to void a bank statement';
  END IF;
  IF p_statement_id IS NULL OR p_reason IS NULL OR char_length(btrim(p_reason)) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='statement void reason is required';
  END IF;
  SELECT s.* INTO v_statement FROM public.finance_bank_statements s
  WHERE s.id=p_statement_id AND s.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='bank statement is not available in this organization'; END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_reconciliation_runs r
    WHERE r.organization_id=v_org AND r.statement_id=v_statement.id AND r.outcome='VERIFIED') THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='a VERIFIED bank statement cannot be voided';
  END IF;
  SELECT v.* INTO v_existing FROM public.finance_bank_statement_voids v
  WHERE v.organization_id=v_org AND v.statement_id=v_statement.id;
  IF FOUND THEN
    IF v_existing.reason=btrim(p_reason) THEN
      RETURN jsonb_build_object('void_id',v_existing.id,'statement_id',v_statement.id,'voided',true,'replayed',true);
    END IF;
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='bank statement was already voided with a different reason';
  END IF;
  INSERT INTO public.finance_bank_statement_voids(organization_id,statement_id,reason,voided_by_profile_id)
  VALUES(v_org,v_statement.id,btrim(p_reason),v_actor)
  RETURNING * INTO v_row;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.bank_statement_voided','finance_bank_statement_void',v_row.id,'{}'::jsonb,
    jsonb_build_object('statement_id',v_statement.id,'reason',v_row.reason));
  RETURN jsonb_build_object('void_id',v_row.id,'statement_id',v_statement.id,'voided',true,'replayed',false);
END;
$function$;
REVOKE ALL ON FUNCTION public.void_finance_bank_statement(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.void_finance_bank_statement(uuid,text) TO authenticated;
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
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_voids v
    WHERE v.organization_id=v_org AND v.statement_id=v_statement.id) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='voided bank statement is closed';
  END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_reconciliation_runs r
    WHERE r.organization_id=v_org AND r.statement_id=v_statement.id AND r.outcome='VERIFIED') THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='verified bank statement is immutable and closed';
  END IF;
  IF p_line_number IS NULL OR p_line_number NOT BETWEEN 1 AND 10000
     OR p_transaction_date IS NULL OR p_transaction_date NOT BETWEEN v_statement.period_from AND v_statement.period_to
     OR p_description IS NULL OR char_length(btrim(p_description)) NOT BETWEEN 2 AND 500
     OR p_external_reference IS NOT NULL AND char_length(p_external_reference)>160
     OR p_signed_amount IS NULL OR p_signed_amount=0
     OR p_signed_amount<=-10000000000000000 OR p_signed_amount>=10000000000000000
     OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='bank statement line is invalid';
  END IF;
  SELECT count(*)::integer INTO v_line_count FROM public.finance_bank_statement_lines l
  WHERE l.organization_id=v_org AND l.statement_id=v_statement.id;
  IF v_line_count>=10000 THEN RAISE EXCEPTION USING ERRCODE='54000',MESSAGE='bank statement line limit reached'; END IF;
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
CREATE OR REPLACE FUNCTION public.fetch_finance_bank_statement_match_candidates(
  p_statement_id uuid,
  p_statement_line_id uuid
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_statement public.finance_bank_statements%ROWTYPE;
  v_line public.finance_bank_statement_lines%ROWTYPE;
  v_account_id uuid;
  v_rows jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read bank match candidates';
  END IF;
  SELECT s.* INTO v_statement FROM public.finance_bank_statements s
  WHERE s.id=p_statement_id AND s.organization_id=v_org;
  SELECT l.* INTO v_line FROM public.finance_bank_statement_lines l
  WHERE l.id=p_statement_line_id AND l.organization_id=v_org AND l.statement_id=p_statement_id;
  IF v_statement.id IS NULL OR v_line.id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='bank statement line is not available in this organization';
  END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_voids v
    WHERE v.organization_id=v_org AND v.statement_id=v_statement.id) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='voided bank statement is closed';
  END IF;
  SELECT m.accounting_account_id INTO v_account_id FROM public.purchase_supplier_payment_settlement_accounts m
  WHERE m.id=v_statement.settlement_account_mapping_id AND m.organization_id=v_org;
  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'journal_entry_id',q.journal_entry_id,'journal_line_number',q.line_number,'entry_number',q.entry_number,
    'entry_date',q.entry_date::text,'description',q.description,'account_code',q.account_code,
    'account_name',q.account_name,'debit',q.debit::text,'credit',q.credit::text,
    'signed_amount',(q.debit-q.credit)::text
  ) ORDER BY q.entry_date,q.entry_number,q.line_number),'[]'::jsonb)
  INTO v_rows
  FROM (
    SELECT e.id AS journal_entry_id,l.line_number,e.entry_number,e.entry_date,e.description,a.code AS account_code,a.name AS account_name,l.debit,l.credit
    FROM public.accounting_journal_lines l
    JOIN public.accounting_journal_entries e ON e.id=l.journal_entry_id AND e.organization_id=l.organization_id
    JOIN public.accounting_accounts a ON a.id=l.account_id AND a.organization_id=l.organization_id
    WHERE l.organization_id=v_org AND l.account_id=v_account_id
      AND e.status='posted' AND e.entry_date BETWEEN v_statement.period_from AND v_statement.period_to
      AND ((v_line.signed_amount>0 AND l.debit=v_line.signed_amount AND l.credit=0)
        OR (v_line.signed_amount<0 AND l.credit=abs(v_line.signed_amount) AND l.debit=0))
      AND NOT EXISTS (
        SELECT 1 FROM public.finance_bank_statement_line_matches x
        JOIN public.finance_bank_statement_lines prior_line
          ON prior_line.organization_id=x.organization_id AND prior_line.id=x.statement_line_id
        JOIN public.finance_bank_statements prior_statement
          ON prior_statement.organization_id=prior_line.organization_id AND prior_statement.id=prior_line.statement_id
        WHERE x.organization_id=v_org AND x.journal_entry_id=e.id AND x.journal_line_number=l.line_number
          AND NOT EXISTS (SELECT 1 FROM public.finance_bank_statement_voids v
            WHERE v.organization_id=prior_statement.organization_id AND v.statement_id=prior_statement.id)
      )
    ORDER BY e.entry_date,e.entry_number,l.line_number
    LIMIT 100
  ) q;
  RETURN v_rows;
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_finance_bank_statement_match_candidates(uuid,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_finance_bank_statement_match_candidates(uuid,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.match_finance_bank_statement_line(
  p_statement_id uuid,
  p_statement_line_id uuid,
  p_journal_entry_id uuid,
  p_journal_line_number integer
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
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
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to match a bank statement line';
  END IF;
  SELECT s.* INTO v_statement FROM public.finance_bank_statements s
  WHERE s.id=p_statement_id AND s.organization_id=v_org FOR UPDATE;
  SELECT l.* INTO v_line FROM public.finance_bank_statement_lines l
  WHERE l.id=p_statement_line_id AND l.organization_id=v_org AND l.statement_id=p_statement_id FOR UPDATE;
  IF v_statement.id IS NULL OR v_line.id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='bank statement line is not available in this organization';
  END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_voids v
    WHERE v.organization_id=v_org AND v.statement_id=v_statement.id) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='voided bank statement is closed';
  END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_reconciliation_runs r
    WHERE r.organization_id=v_org AND r.statement_id=v_statement.id AND r.outcome='VERIFIED') THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='verified bank statement is immutable and closed';
  END IF;
  SELECT m.accounting_account_id INTO v_account_id FROM public.purchase_supplier_payment_settlement_accounts m
  WHERE m.id=v_statement.settlement_account_mapping_id AND m.organization_id=v_org AND m.is_active;
  SELECT l.debit,l.credit,e.entry_date,e.status INTO v_debit,v_credit,v_entry_date,v_status
  FROM public.accounting_journal_lines l
  JOIN public.accounting_journal_entries e ON e.id=l.journal_entry_id AND e.organization_id=l.organization_id
  WHERE l.organization_id=v_org AND l.journal_entry_id=p_journal_entry_id
    AND l.line_number=p_journal_line_number AND l.account_id=v_account_id;
  IF NOT FOUND OR v_status<>'posted' OR v_entry_date NOT BETWEEN v_statement.period_from AND v_statement.period_to
     OR NOT ((v_line.signed_amount>0 AND v_debit=v_line.signed_amount AND v_credit=0)
       OR (v_line.signed_amount<0 AND v_credit=abs(v_line.signed_amount) AND v_debit=0)) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='bank statement line must match one same-account posted GL line for the exact signed amount and period';
  END IF;
  SELECT count(*)::integer,coalesce(sum(l.debit),0)::numeric(18,2),coalesce(sum(l.credit),0)::numeric(18,2)
    INTO v_line_count,v_debit_total,v_credit_total
  FROM public.accounting_journal_lines l
  WHERE l.organization_id=v_org AND l.journal_entry_id=p_journal_entry_id;
  IF v_line_count<2 OR v_debit_total<>v_credit_total THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='matched general-ledger journal is not balanced';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtext('finance-bank-match:'||v_org::text||':'||p_journal_entry_id::text||':'||p_journal_line_number::text));
  IF EXISTS(
    SELECT 1 FROM public.finance_bank_statement_line_matches prior_match
    JOIN public.finance_bank_statement_lines prior_line
      ON prior_line.organization_id=prior_match.organization_id AND prior_line.id=prior_match.statement_line_id
    JOIN public.finance_bank_statements prior_statement
      ON prior_statement.organization_id=prior_line.organization_id AND prior_statement.id=prior_line.statement_id
    WHERE prior_match.organization_id=v_org AND prior_match.journal_entry_id=p_journal_entry_id
      AND prior_match.journal_line_number=p_journal_line_number
      AND NOT EXISTS (SELECT 1 FROM public.finance_bank_statement_voids v
        WHERE v.organization_id=prior_statement.organization_id AND v.statement_id=prior_statement.id)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='posted general-ledger line is already matched to an active bank statement';
  END IF;
  INSERT INTO public.finance_bank_statement_line_matches(
    organization_id,statement_line_id,journal_entry_id,journal_line_number,matched_by_profile_id
  ) VALUES(v_org,v_line.id,p_journal_entry_id,p_journal_line_number,v_actor)
  RETURNING * INTO v_match;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.bank_statement_line_matched','finance_bank_statement_line_match',v_match.id,'{}'::jsonb,
    jsonb_build_object('statement_id',v_statement.id,'statement_line_id',v_line.id,'journal_entry_id',p_journal_entry_id,
      'journal_line_number',p_journal_line_number,'signed_amount',v_line.signed_amount));
  RETURN jsonb_build_object('match_id',v_match.id,'matched',true);
END;
$function$;
REVOKE ALL ON FUNCTION public.match_finance_bank_statement_line(uuid,uuid,uuid,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.match_finance_bank_statement_line(uuid,uuid,uuid,integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.finalize_finance_bank_statement_reconciliation(
  p_statement_id uuid,
  p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_statement public.finance_bank_statements%ROWTYPE;
  v_account_id uuid;
  v_statement_count integer:=0;
  v_matched_count integer:=0;
  v_unmatched_ledger integer:=0;
  v_statement_net numeric(18,2):=0;
  v_ledger_net numeric(18,2):=0;
  v_statement_difference numeric(18,2):=0;
  v_ledger_difference numeric(18,2):=0;
  v_run_number integer:=1;
  v_outcome text;
  v_run public.finance_bank_statement_reconciliation_runs%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to finalize bank reconciliation';
  END IF;
  IF p_reason IS NULL OR char_length(btrim(p_reason)) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a reconciliation review note is required';
  END IF;
  SELECT s.* INTO v_statement FROM public.finance_bank_statements s
  WHERE s.id=p_statement_id AND s.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='bank statement is not available in this organization'; END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_voids v
    WHERE v.organization_id=v_org AND v.statement_id=v_statement.id) THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='voided bank statement cannot be reconciled';
  END IF;
  IF EXISTS(SELECT 1 FROM public.finance_bank_statement_reconciliation_runs r
    WHERE r.organization_id=v_org AND r.statement_id=v_statement.id AND r.outcome='VERIFIED') THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='bank statement already has a verified reconciliation run';
  END IF;
  SELECT m.accounting_account_id INTO v_account_id FROM public.purchase_supplier_payment_settlement_accounts m
  WHERE m.id=v_statement.settlement_account_mapping_id AND m.organization_id=v_org;
  SELECT count(*)::integer, count(*) FILTER (WHERE x.id IS NOT NULL)::integer,
    coalesce(sum(l.signed_amount),0)::numeric(18,2)
  INTO v_statement_count,v_matched_count,v_statement_net
  FROM public.finance_bank_statement_lines l
  LEFT JOIN public.finance_bank_statement_line_matches x
    ON x.organization_id=l.organization_id AND x.statement_line_id=l.id
  WHERE l.organization_id=v_org AND l.statement_id=v_statement.id;
  SELECT
    count(*) FILTER (WHERE NOT EXISTS(
      SELECT 1 FROM public.finance_bank_statement_line_matches x
      WHERE x.organization_id=v_org AND x.journal_entry_id=l.journal_entry_id AND x.journal_line_number=l.line_number
    ))::integer,
    coalesce(sum(l.debit-l.credit),0)::numeric(18,2)
  INTO v_unmatched_ledger,v_ledger_net
  FROM public.accounting_journal_lines l
  JOIN public.accounting_journal_entries e ON e.id=l.journal_entry_id AND e.organization_id=l.organization_id
  WHERE l.organization_id=v_org AND l.account_id=v_account_id
    AND e.status='posted' AND e.entry_date BETWEEN v_statement.period_from AND v_statement.period_to;
  v_statement_difference:=v_statement.statement_closing_balance-v_statement.statement_opening_balance-v_statement_net;
  v_ledger_difference:=v_ledger_net-v_statement_net;
  SELECT coalesce(max(r.run_number),0)+1 INTO v_run_number
  FROM public.finance_bank_statement_reconciliation_runs r
  WHERE r.organization_id=v_org AND r.statement_id=v_statement.id;
  -- A zero-activity statement is valid when both opening/closing and ledger movements reconcile to zero.
  v_outcome:=CASE WHEN v_statement_count=v_matched_count
    AND v_unmatched_ledger=0 AND v_statement_difference=0 AND v_ledger_difference=0
    THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END;
  INSERT INTO public.finance_bank_statement_reconciliation_runs(
    organization_id,statement_id,run_number,outcome,statement_difference,ledger_difference,
    unmatched_statement_lines,unmatched_ledger_lines,statement_line_count,matched_line_count,
    statement_net_movement,ledger_net_movement,reviewed_by_profile_id,reason
  ) VALUES(v_org,v_statement.id,v_run_number,v_outcome,v_statement_difference,v_ledger_difference,
    greatest(v_statement_count-v_matched_count,0),v_unmatched_ledger,v_statement_count,v_matched_count,
    v_statement_net,v_ledger_net,v_actor,btrim(p_reason))
  RETURNING * INTO v_run;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'finance.bank_statement_reconciliation_run','finance_bank_statement_reconciliation_run',v_run.id,'{}'::jsonb,
    jsonb_build_object('statement_id',v_statement.id,'run_number',v_run.run_number,'outcome',v_run.outcome,
      'statement_difference',v_run.statement_difference,'ledger_difference',v_run.ledger_difference,
      'unmatched_statement_lines',v_run.unmatched_statement_lines,'unmatched_ledger_lines',v_run.unmatched_ledger_lines));
  RETURN jsonb_build_object('run_id',v_run.id,'run_number',v_run.run_number,'outcome',v_run.outcome,
    'statement_difference',v_run.statement_difference,'ledger_difference',v_run.ledger_difference,
    'unmatched_statement_lines',v_run.unmatched_statement_lines,'unmatched_ledger_lines',v_run.unmatched_ledger_lines,
    'statement_net_movement',v_run.statement_net_movement,'ledger_net_movement',v_run.ledger_net_movement);
END;
$function$;
REVOKE ALL ON FUNCTION public.finalize_finance_bank_statement_reconciliation(uuid,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.finalize_finance_bank_statement_reconciliation(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_finance_cash_reconciliation_workspace()
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid;
  v_role text;
  v_accounts jsonb:='[]'::jsonb;
  v_evidence jsonb:='[]'::jsonb;
  v_openings jsonb:='[]'::jsonb;
  v_statements jsonb:='[]'::jsonb;
BEGIN
  SELECT p.organization_id,r.role INTO v_org,v_role
  FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true AND r.role IN ('admin','manager','accountant')
  ORDER BY CASE r.role WHEN 'admin' THEN 0 WHEN 'manager' THEN 1 ELSE 2 END LIMIT 1;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read cash reconciliation workspace';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',m.id,'account_id',a.id,'account_code',a.code,'account_name',a.name,
    'display_name',m.display_name,'settlement_kind',m.settlement_kind,'currency',m.currency,'is_active',m.is_active
  ) ORDER BY m.settlement_kind,m.display_name,m.currency),'[]'::jsonb)
  INTO v_accounts
  FROM public.purchase_supplier_payment_settlement_accounts m
  JOIN public.accounting_accounts a ON a.id=m.accounting_account_id AND a.organization_id=m.organization_id
  WHERE m.organization_id=v_org AND m.is_active AND a.is_active;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',e.id,'mapping_id',e.settlement_account_mapping_id,'evidence_kind',e.evidence_kind,
    'file_name',e.file_name,'mime_type',e.mime_type,'byte_size',e.byte_size,'content_sha256',e.content_sha256,
    'storage_path',e.storage_path,'created_at',e.created_at,'uploaded_by',e.uploaded_by_profile_id
  ) ORDER BY e.created_at DESC,e.id DESC),'[]'::jsonb)
  INTO v_evidence
  FROM (SELECT * FROM public.finance_cash_account_evidence e
    WHERE e.organization_id=v_org ORDER BY e.created_at DESC,e.id DESC LIMIT 500) e;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',p.id,'mapping_id',p.settlement_account_mapping_id,'evidence_id',p.evidence_id,
    'as_of_date',p.as_of_date,'opening_balance',p.opening_balance::text,'currency',p.currency,
    'submitted_by',p.created_by_profile_id,'submitted_at',p.created_at,
    'review_decision',r.decision,'review_reason',r.reason,'reviewed_by',r.reviewer_profile_id,'reviewed_at',r.reviewed_at,
    'posted_gl_balance',r.posted_gl_balance::text,'posted_gl_line_count',r.posted_gl_line_count
  ) ORDER BY p.as_of_date DESC,p.created_at DESC),'[]'::jsonb)
  INTO v_openings
  FROM public.finance_cash_opening_balance_proposals p
  LEFT JOIN public.finance_cash_opening_balance_reviews r ON r.organization_id=p.organization_id AND r.proposal_id=p.id
  WHERE p.organization_id=v_org;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',s.id,'mapping_id',s.settlement_account_mapping_id,'evidence_id',s.evidence_id,
    'statement_reference',s.statement_reference,'period_from',s.period_from,'period_to',s.period_to,
    'opening_balance',s.statement_opening_balance::text,'closing_balance',s.statement_closing_balance::text,
    'currency',s.currency,'created_by',s.created_by_profile_id,'created_at',s.created_at,
    'is_voided',(voided.id IS NOT NULL),'void_reason',voided.reason,
    'voided_by',voided.voided_by_profile_id,'voided_at',voided.voided_at,
    'lines',coalesce(lines.items,'[]'::jsonb),
    'line_count',coalesce(lines.line_count,0),'matched_count',coalesce(lines.matched_count,0),
    'latest_run',latest.run_data
  ) ORDER BY s.period_to DESC,s.created_at DESC),'[]'::jsonb)
  INTO v_statements
  FROM public.finance_bank_statements s
  LEFT JOIN public.finance_bank_statement_voids voided
    ON voided.organization_id=s.organization_id AND voided.statement_id=s.id
  LEFT JOIN LATERAL (
    SELECT jsonb_agg(jsonb_build_object(
      'id',l.id,'line_number',l.line_number,'transaction_date',l.transaction_date,
      'external_reference',l.external_reference,'description',l.description,
      'signed_amount',l.signed_amount::text,'match_id',x.id,'journal_entry_id',x.journal_entry_id,
      'journal_line_number',x.journal_line_number
    ) ORDER BY l.line_number) AS items,
    count(*)::integer AS line_count,count(*) FILTER (WHERE x.id IS NOT NULL)::integer AS matched_count
    FROM public.finance_bank_statement_lines l
    LEFT JOIN public.finance_bank_statement_line_matches x
      ON x.organization_id=l.organization_id AND x.statement_line_id=l.id
    WHERE l.organization_id=s.organization_id AND l.statement_id=s.id
  ) lines ON true
  LEFT JOIN LATERAL (
    SELECT jsonb_build_object(
      'id',r.id,'run_number',r.run_number,'outcome',r.outcome,
      'statement_difference',r.statement_difference::text,'ledger_difference',r.ledger_difference::text,
      'unmatched_statement_lines',r.unmatched_statement_lines,'unmatched_ledger_lines',r.unmatched_ledger_lines,
      'statement_net_movement',r.statement_net_movement::text,'ledger_net_movement',r.ledger_net_movement::text,
      'reviewed_by',r.reviewed_by_profile_id,'reviewed_at',r.reviewed_at,'reason',r.reason
    ) AS run_data
    FROM public.finance_bank_statement_reconciliation_runs r
    WHERE r.organization_id=s.organization_id AND r.statement_id=s.id
    ORDER BY r.run_number DESC LIMIT 1
  ) latest ON true
  WHERE s.organization_id=v_org;

  RETURN jsonb_build_object(
    'status','OK','effectiveRole',v_role,'sideEffects','NONE',
    'authorization',jsonb_build_object('tenantScope','SERVER_RESOLVED_AUTHENTICATED_TENANT','effectiveRole',v_role),
    'accounts',v_accounts,'evidence',v_evidence,'openingBalances',v_openings,'statements',v_statements,
    'asOf',statement_timestamp()
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_finance_cash_reconciliation_workspace() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_finance_cash_reconciliation_workspace() TO authenticated;

-- SOURCE: 20261107000000_profile_personalization_preferences.sql
CREATE TABLE IF NOT EXISTS public.profile_personalization_preferences (
  profile_id uuid PRIMARY KEY REFERENCES public.profiles(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL,
  notification_channels text[] NOT NULL DEFAULT ARRAY['IN_APP']::text[],
  notification_level text NOT NULL DEFAULT 'ALL',
  quiet_hours_enabled boolean NOT NULL DEFAULT false,
  quiet_hours_start time NOT NULL DEFAULT TIME '22:00',
  quiet_hours_end time NOT NULL DEFAULT TIME '07:00',
  quiet_hours_time_zone text NOT NULL DEFAULT 'UTC',
  detail_level text NOT NULL DEFAULT 'SUMMARY',
  reduced_motion boolean NOT NULL DEFAULT false,
  personalization_enabled boolean NOT NULL DEFAULT false,
  external_processing_enabled boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT profile_personalization_notification_level_check
    CHECK (notification_level IN ('ALL','IMPORTANT','CRITICAL')),
  CONSTRAINT profile_personalization_detail_level_check
    CHECK (detail_level IN ('SUMMARY','STANDARD')),
  CONSTRAINT profile_personalization_channels_check
    CHECK (cardinality(notification_channels) <= 4
      AND notification_channels <@ ARRAY['IN_APP','EMAIL','WHATSAPP','SMS']::text[]),
  CONSTRAINT profile_personalization_quiet_time_check
    CHECK (NOT quiet_hours_enabled OR quiet_hours_start <> quiet_hours_end),
  CONSTRAINT profile_personalization_timezone_length_check
    CHECK (char_length(quiet_hours_time_zone) BETWEEN 1 AND 80)
);
GRANT ALL ON TABLE public."profile_personalization_preferences" TO service_role;
CREATE INDEX IF NOT EXISTS profile_personalization_org_profile_idx
  ON public.profile_personalization_preferences(organization_id,profile_id);
COMMENT ON TABLE public.profile_personalization_preferences IS
  'Private per-profile notification, quiet-hours, motion, personalization and external-processing preferences. Accessed only through account-scoped RPCs.';
CREATE TABLE IF NOT EXISTS public.profile_notification_channel_consents (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  channel text NOT NULL CHECK (channel IN ('EMAIL','WHATSAPP','SMS')),
  destination_id text NOT NULL CHECK (char_length(destination_id) BETWEEN 1 AND 512),
  destination_label text NOT NULL CHECK (char_length(destination_label) BETWEEN 1 AND 160),
  purpose text NOT NULL CHECK (char_length(purpose) BETWEEN 1 AND 160),
  data_classes text[] NOT NULL CHECK (
    cardinality(data_classes) > 0
    AND data_classes <@ ARRAY['GENERAL','RECOMMENDATION','ACCOUNT_STATEMENT','SENSITIVE_TASK_LIST','CUSTOMER_PERSONAL_DATA']::text[]
  ),
  granted_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  revoked_at timestamptz,
  consent_version text NOT NULL CHECK (char_length(consent_version) BETWEEN 1 AND 80),
  source text NOT NULL DEFAULT 'EXPLICIT_USER_ACTION'
    CHECK (source = 'EXPLICIT_USER_ACTION'),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
  CONSTRAINT profile_notification_consent_revocation_check
    CHECK (revoked_at IS NULL OR revoked_at >= granted_at)
);
GRANT ALL ON TABLE public."profile_notification_channel_consents" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS profile_notification_consent_active_scope_uidx
  ON public.profile_notification_channel_consents(
    organization_id,profile_id,channel,destination_id,purpose
  ) WHERE revoked_at IS NULL;
CREATE INDEX IF NOT EXISTS profile_notification_consent_profile_idx
  ON public.profile_notification_channel_consents(
    organization_id,profile_id,channel,granted_at DESC
  );
COMMENT ON TABLE public.profile_notification_channel_consents IS
  'Append-only explicit consent scope by profile, channel, destination, purpose and data classes. Revocation timestamps close a consent; no global consent is inferred.';
REVOKE ALL ON TABLE public.profile_personalization_preferences FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.profile_notification_channel_consents FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public._my_personalization_profile()
RETURNS TABLE(profile_id uuid,organization_id uuid)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  RETURN QUERY
  SELECT p.id,p.organization_id
  FROM public.profiles p
  WHERE p.auth_user_id=auth.uid()
    AND p.is_active
  ORDER BY p.id
  LIMIT 2;
END;
$function$;
REVOKE ALL ON FUNCTION public._my_personalization_profile() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.fetch_my_personalization_preferences()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid;
  v_org uuid;
  v_count integer;
  v_row public.profile_personalization_preferences%ROWTYPE;
BEGIN
  SELECT pg_catalog.count(*)::integer
    INTO v_count
    FROM public._my_personalization_profile();
  IF v_count<>1 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='one active account profile is required';
  END IF;
  SELECT p.profile_id,p.organization_id
    INTO v_profile,v_org
    FROM public._my_personalization_profile() p;

  INSERT INTO public.profile_personalization_preferences(profile_id,organization_id)
  VALUES(v_profile,v_org)
  ON CONFLICT(profile_id) DO UPDATE
    SET organization_id=EXCLUDED.organization_id
    WHERE public.profile_personalization_preferences.organization_id IS DISTINCT FROM EXCLUDED.organization_id;

  SELECT * INTO v_row
  FROM public.profile_personalization_preferences p
  WHERE p.profile_id=v_profile AND p.organization_id=v_org;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='personalization settings are outside the active account scope';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'schemaVersion',1,
    'organizationId',v_row.organization_id::text,
    'profileId',v_row.profile_id::text,
    'updatedAt',v_row.updated_at,
    'notificationChannels',pg_catalog.to_jsonb(v_row.notification_channels),
    'notificationLevel',v_row.notification_level,
    'quietHours',pg_catalog.jsonb_build_object(
      'enabled',v_row.quiet_hours_enabled,
      'startLocal',pg_catalog.to_char(v_row.quiet_hours_start,'HH24:MI'),
      'endLocal',pg_catalog.to_char(v_row.quiet_hours_end,'HH24:MI'),
      'timeZone',v_row.quiet_hours_time_zone
    ),
    'detailLevel',v_row.detail_level,
    'reducedMotion',v_row.reduced_motion,
    'personalizationEnabled',v_row.personalization_enabled,
    'externalProcessingEnabled',v_row.external_processing_enabled
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_my_personalization_preferences() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_my_personalization_preferences() TO authenticated;
CREATE OR REPLACE FUNCTION public.save_my_personalization_preferences(
  p_expected_updated_at timestamptz,
  p_changes jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid;
  v_org uuid;
  v_count integer;
  v_row public.profile_personalization_preferences%ROWTYPE;
  v_channels text[];
  v_level text;
  v_detail text;
  v_quiet jsonb;
  v_quiet_enabled boolean;
  v_start time;
  v_end time;
  v_time_zone text;
  v_reduced boolean;
  v_personalized boolean;
  v_external boolean;
BEGIN
  SELECT pg_catalog.count(*)::integer
    INTO v_count
    FROM public._my_personalization_profile();
  IF v_count<>1 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='one active account profile is required';
  END IF;
  SELECT p.profile_id,p.organization_id
    INTO v_profile,v_org
    FROM public._my_personalization_profile() p;
  IF p_expected_updated_at IS NULL OR p_changes IS NULL OR pg_catalog.jsonb_typeof(p_changes)<>'object' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid personalization update';
  END IF;

  SELECT * INTO v_row
  FROM public.profile_personalization_preferences p
  WHERE p.profile_id=v_profile AND p.organization_id=v_org
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='personalization settings must be loaded before update';
  END IF;
  IF v_row.updated_at<>p_expected_updated_at THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='personalization settings version changed';
  END IF;

  IF pg_catalog.jsonb_typeof(p_changes->'notificationChannels') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(p_changes->'quietHours') IS DISTINCT FROM 'object'
     OR pg_catalog.jsonb_typeof(p_changes->'reducedMotion') IS DISTINCT FROM 'boolean'
     OR pg_catalog.jsonb_typeof(p_changes->'personalizationEnabled') IS DISTINCT FROM 'boolean'
     OR pg_catalog.jsonb_typeof(p_changes->'externalProcessingEnabled') IS DISTINCT FROM 'boolean' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='personalization fields are incomplete';
  END IF;

  SELECT COALESCE(pg_catalog.array_agg(x.value ORDER BY x.ordinality),ARRAY[]::text[])
    INTO v_channels
    FROM pg_catalog.jsonb_array_elements_text(p_changes->'notificationChannels') WITH ORDINALITY AS x(value,ordinality);
  IF pg_catalog.cardinality(v_channels)>4
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(v_channels) AS x(value)
                WHERE x.value NOT IN ('IN_APP','EMAIL','WHATSAPP','SMS'))
     OR pg_catalog.cardinality(v_channels)<>
        (SELECT pg_catalog.count(DISTINCT x.value)::integer FROM pg_catalog.unnest(v_channels) AS x(value)) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid or duplicate notification channel';
  END IF;

  v_level:=p_changes->>'notificationLevel';
  v_detail:=p_changes->>'detailLevel';
  v_quiet:=p_changes->'quietHours';
  IF v_level IS NULL OR v_level NOT IN ('ALL','IMPORTANT','CRITICAL')
     OR v_detail IS NULL OR v_detail NOT IN ('SUMMARY','STANDARD')
     OR pg_catalog.jsonb_typeof(v_quiet->'enabled') IS DISTINCT FROM 'boolean'
     OR pg_catalog.jsonb_typeof(v_quiet->'startLocal') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(v_quiet->'endLocal') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(v_quiet->'timeZone') IS DISTINCT FROM 'string'
     OR (v_quiet->>'startLocal') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'
     OR (v_quiet->>'endLocal') !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid notification or quiet-hours settings';
  END IF;

  v_quiet_enabled:=(v_quiet->>'enabled')::boolean;
  v_start:=(v_quiet->>'startLocal')::time;
  v_end:=(v_quiet->>'endLocal')::time;
  v_time_zone:=pg_catalog.btrim(v_quiet->>'timeZone');
  IF pg_catalog.char_length(v_time_zone) NOT BETWEEN 1 AND 80
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names z WHERE z.name=v_time_zone)
     OR (v_quiet_enabled AND v_start=v_end) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='invalid quiet-hours timezone or range';
  END IF;

  v_reduced:=(p_changes->>'reducedMotion')::boolean;
  v_personalized:=(p_changes->>'personalizationEnabled')::boolean;
  v_external:=(p_changes->>'externalProcessingEnabled')::boolean;

  UPDATE public.profile_personalization_preferences
  SET notification_channels=v_channels,
      notification_level=v_level,
      quiet_hours_enabled=v_quiet_enabled,
      quiet_hours_start=v_start,
      quiet_hours_end=v_end,
      quiet_hours_time_zone=v_time_zone,
      detail_level=v_detail,
      reduced_motion=v_reduced,
      personalization_enabled=v_personalized,
      external_processing_enabled=v_external,
      updated_at=pg_catalog.clock_timestamp()
  WHERE profile_id=v_profile AND organization_id=v_org
  RETURNING * INTO v_row;

  RETURN pg_catalog.jsonb_build_object(
    'schemaVersion',1,
    'organizationId',v_row.organization_id::text,
    'profileId',v_row.profile_id::text,
    'updatedAt',v_row.updated_at,
    'notificationChannels',pg_catalog.to_jsonb(v_row.notification_channels),
    'notificationLevel',v_row.notification_level,
    'quietHours',pg_catalog.jsonb_build_object(
      'enabled',v_row.quiet_hours_enabled,
      'startLocal',pg_catalog.to_char(v_row.quiet_hours_start,'HH24:MI'),
      'endLocal',pg_catalog.to_char(v_row.quiet_hours_end,'HH24:MI'),
      'timeZone',v_row.quiet_hours_time_zone
    ),
    'detailLevel',v_row.detail_level,
    'reducedMotion',v_row.reduced_motion,
    'personalizationEnabled',v_row.personalization_enabled,
    'externalProcessingEnabled',v_row.external_processing_enabled
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.save_my_personalization_preferences(timestamptz,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_my_personalization_preferences(timestamptz,jsonb) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_my_personalization_consents()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid;
  v_org uuid;
  v_count integer;
BEGIN
  SELECT pg_catalog.count(*)::integer
    INTO v_count
    FROM public._my_personalization_profile();
  IF v_count<>1 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='one active account profile is required';
  END IF;
  SELECT p.profile_id,p.organization_id
    INTO v_profile,v_org
    FROM public._my_personalization_profile() p;

  RETURN pg_catalog.jsonb_build_object(
    'consents',COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',c.id::text,
        'organizationId',c.organization_id::text,
        'profileId',c.profile_id::text,
        'channel',c.channel,
        'destinationId',c.destination_id,
        'destinationLabel',c.destination_label,
        'purpose',c.purpose,
        'dataClasses',pg_catalog.to_jsonb(c.data_classes),
        'grantedAt',c.granted_at,
        'revokedAt',c.revoked_at,
        'consentVersion',c.consent_version,
        'source',c.source
      ) ORDER BY c.granted_at DESC)
      FROM public.profile_notification_channel_consents c
      WHERE c.organization_id=v_org AND c.profile_id=v_profile
    ),'[]'::jsonb)
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_my_personalization_consents() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_my_personalization_consents() TO authenticated;

-- SOURCE: 20261107000100_executive_liquidity_customer_aging_decision_snapshots.sql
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
   WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid') AND i.issued_at<=v_now
     AND i.total_amount>coalesce((
       SELECT pg_catalog.sum(p.amount) FROM public.customer_payments p
        WHERE p.organization_id=v_org AND p.invoice_id=i.id AND p.paid_at<=v_now
     ),0)
     AND (pg_catalog.upper(coalesce(i.currency,'')) !~ '^[A-Z]{3}$'
       OR nullif(pg_catalog.btrim(coalesce(i.customer_name,'')),'') IS NULL OR i.due_at IS NULL);

  WITH paid AS (
    SELECT p.invoice_id,pg_catalog.sum(p.amount)::numeric(18,2) AS paid_amount,
           pg_catalog.array_agg('customer-payment:'||p.id::text ORDER BY p.paid_at,p.id) AS payment_evidence
      FROM public.customer_payments p
     WHERE p.organization_id=v_org AND p.paid_at<=v_now
     GROUP BY p.invoice_id
  ),
  balances AS (
    SELECT i.id,nullif(pg_catalog.btrim(coalesce(i.customer_name,'')),'') AS customer_name,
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
    SELECT i.id,nullif(pg_catalog.btrim(coalesce(i.customer_name,'')),'') AS customer_name,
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
REVOKE ALL ON FUNCTION public.fetch_executive_receivable_customer_aging() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_executive_receivable_customer_aging() TO authenticated;
CREATE OR REPLACE FUNCTION public._is_valid_decision_candidate_snapshot(
  p_snapshot jsonb,p_candidate_id text,p_rule_id text,p_rule_version text,p_expected_outcome text
) RETURNS boolean LANGUAGE plpgsql IMMUTABLE SET search_path=''
AS $function$
DECLARE v_proof jsonb; v_impact jsonb; v_score integer; v_value text;
BEGIN
  IF p_snapshot IS NULL OR pg_catalog.jsonb_typeof(p_snapshot) IS DISTINCT FROM 'object' THEN RETURN false; END IF;
  v_proof:=p_snapshot->'proof'; v_impact:=p_snapshot->'impact';
  v_score:=CASE p_snapshot->>'priority' WHEN 'P0' THEN 400 WHEN 'P1' THEN 300 WHEN 'P2' THEN 200 WHEN 'P3' THEN 100 ELSE -1 END;
  IF p_snapshot->>'schemaVersion' IS DISTINCT FROM '1.0.0'
     OR p_snapshot->>'candidateId' IS DISTINCT FROM p_candidate_id
     OR p_snapshot->>'ruleId' IS DISTINCT FROM p_rule_id
     OR p_snapshot->>'ruleVersion' IS DISTINCT FROM p_rule_version
     OR p_snapshot->>'expectedOutcome' IS DISTINCT FROM p_expected_outcome
     OR p_snapshot->>'priorityScore' IS DISTINCT FROM v_score::text
     OR p_snapshot->>'priority' NOT IN ('P0','P1','P2','P3')
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(p_snapshot->>'what',''))) NOT BETWEEN 1 AND 500
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(p_snapshot->>'why',''))) NOT BETWEEN 1 AND 2000
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(p_snapshot->>'risk',''))) NOT BETWEEN 1 AND 2000
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(p_snapshot->>'soWhat',''))) NOT BETWEEN 1 AND 2000
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(p_snapshot->>'whatNext',''))) NOT BETWEEN 1 AND 2000
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(p_snapshot->>'owner',''))) NOT BETWEEN 1 AND 150
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(p_snapshot->>'expectedOutcome',''))) NOT BETWEEN 1 AND 2000
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(p_snapshot->>'createdAt','')))<10
     OR pg_catalog.char_length(pg_catalog.btrim(coalesce(v_proof->>'asOf','')))<10
     OR p_snapshot->>'impactStatus' NOT IN ('CALCULATED','NOT_CONFIGURED','WITHHELD') THEN RETURN false; END IF;
  IF pg_catalog.jsonb_typeof(v_proof) IS DISTINCT FROM 'object'
     OR pg_catalog.jsonb_typeof(v_proof->'evidenceIds') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(v_proof->'metricKeys') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(v_proof->'formulaVersions') IS DISTINCT FROM 'array' THEN RETURN false; END IF;
  IF pg_catalog.jsonb_array_length(v_proof->'evidenceIds') NOT BETWEEN 1 AND 500
     OR pg_catalog.jsonb_array_length(v_proof->'metricKeys') NOT BETWEEN 1 AND 50
     OR pg_catalog.jsonb_array_length(v_proof->'formulaVersions') NOT BETWEEN 1 AND 50 THEN RETURN false; END IF;
  BEGIN
    PERFORM (v_proof->>'asOf')::timestamptz;
    PERFORM (p_snapshot->>'createdAt')::timestamptz;
    IF nullif(p_snapshot->>'expiresAt','') IS NOT NULL THEN PERFORM (p_snapshot->>'expiresAt')::timestamptz; END IF;
  EXCEPTION WHEN OTHERS THEN RETURN false;
  END;
  FOR v_value IN SELECT value FROM pg_catalog.jsonb_array_elements_text(v_proof->'evidenceIds') AS a(value)
  LOOP IF pg_catalog.char_length(pg_catalog.btrim(v_value)) NOT BETWEEN 1 AND 500 THEN RETURN false; END IF; END LOOP;
  FOR v_value IN SELECT value FROM pg_catalog.jsonb_array_elements_text(v_proof->'metricKeys') AS a(value)
  LOOP IF pg_catalog.char_length(pg_catalog.btrim(v_value)) NOT BETWEEN 1 AND 150 THEN RETURN false; END IF; END LOOP;
  FOR v_value IN SELECT value FROM pg_catalog.jsonb_array_elements_text(v_proof->'formulaVersions') AS a(value)
  LOOP IF pg_catalog.char_length(pg_catalog.btrim(v_value)) NOT BETWEEN 1 AND 200 THEN RETURN false; END IF; END LOOP;
  IF p_snapshot->>'impactStatus'='CALCULATED' THEN
    IF pg_catalog.jsonb_typeof(v_impact) IS DISTINCT FROM 'object'
       OR pg_catalog.jsonb_typeof(v_impact->'value') IS DISTINCT FROM 'number'
       OR pg_catalog.char_length(pg_catalog.btrim(coalesce(v_impact->>'unit',''))) NOT BETWEEN 1 AND 80
       OR pg_catalog.char_length(pg_catalog.btrim(coalesce(v_impact->>'formulaId',''))) NOT BETWEEN 1 AND 150
       OR pg_catalog.char_length(pg_catalog.btrim(coalesce(v_impact->>'formulaVersion',''))) NOT BETWEEN 1 AND 80
       OR pg_catalog.jsonb_typeof(v_impact->'sourceMetricIds') IS DISTINCT FROM 'array' THEN RETURN false; END IF;
    IF pg_catalog.abs((v_impact->>'value')::numeric)>=10000000000000000 THEN RETURN false; END IF;
    IF v_impact->>'currency' IS NOT NULL AND v_impact->>'currency' !~ '^[A-Z]{3}$' THEN RETURN false; END IF;
    IF v_impact->>'unit' IN ('CURRENCY','CURRENCY_PER_UNIT') AND coalesce(v_impact->>'currency','') !~ '^[A-Z]{3}$' THEN RETURN false; END IF;
  ELSIF v_impact IS NOT NULL AND v_impact <> 'null'::jsonb THEN RETURN false;
  END IF;
  RETURN true;
END;
$function$;
REVOKE ALL ON FUNCTION public._is_valid_decision_candidate_snapshot(jsonb,text,text,text,text) FROM PUBLIC,anon,authenticated;
ALTER TABLE public.decision_outcomes ADD COLUMN IF NOT EXISTS candidate_snapshot jsonb;
ALTER TABLE public.decision_outcomes DROP CONSTRAINT IF EXISTS decision_outcomes_candidate_snapshot_check;
ALTER TABLE public.decision_outcomes ADD CONSTRAINT decision_outcomes_candidate_snapshot_check CHECK (
  candidate_snapshot IS NULL OR public._is_valid_decision_candidate_snapshot(
    candidate_snapshot,candidate_id,rule_id,rule_version,expected_outcome
  )
);
CREATE OR REPLACE FUNCTION public._guard_decision_candidate_snapshot_immutable()
RETURNS trigger LANGUAGE plpgsql SET search_path=''
AS $function$
BEGIN
  IF OLD.candidate_snapshot IS NOT NULL AND NEW.candidate_snapshot IS DISTINCT FROM OLD.candidate_snapshot THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='decision candidate snapshot is immutable';
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public._guard_decision_candidate_snapshot_immutable() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS decision_outcomes_candidate_snapshot_immutable ON public.decision_outcomes;
CREATE TRIGGER decision_outcomes_candidate_snapshot_immutable
  BEFORE UPDATE ON public.decision_outcomes FOR EACH ROW
  EXECUTE FUNCTION public._guard_decision_candidate_snapshot_immutable();
CREATE OR REPLACE FUNCTION public.create_decision_outcome_proposal_with_snapshot(
  p_candidate_id text,p_rule_id text,p_rule_version text,p_owner_profile_id uuid,
  p_expected_outcome text,p_reason text,p_candidate_snapshot jsonb,p_idempotency_key text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid:=public.current_profile_id(); v_org uuid; v_existing_id uuid;
  v_existing_snapshot jsonb; v_result jsonb; v_outcome jsonb; v_duplicate boolean;
BEGIN
  IF NOT public.can_manage_finance() THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to persist a ranked decision'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required'; END IF;
  IF NOT public._is_valid_decision_candidate_snapshot(p_candidate_snapshot,p_candidate_id,p_rule_id,p_rule_version,p_expected_outcome)
     OR p_owner_profile_id IS NULL OR p_idempotency_key IS NULL
     OR pg_catalog.char_length(pg_catalog.btrim(p_idempotency_key)) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='ranked decision snapshot or command metadata is invalid';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_org::text||':decision-candidate:'||p_candidate_id,0));
  SELECT o.id,o.candidate_snapshot INTO v_existing_id,v_existing_snapshot
    FROM public.decision_outcomes o WHERE o.organization_id=v_org AND o.candidate_id=p_candidate_id FOR UPDATE;
  IF FOUND THEN
    IF v_existing_snapshot IS NULL OR v_existing_snapshot IS DISTINCT FROM p_candidate_snapshot THEN
      RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='candidate already has a different immutable decision snapshot';
    END IF;
    v_outcome:=public._decision_outcome_snapshot(v_org,v_existing_id)||pg_catalog.jsonb_build_object('candidateSnapshot',v_existing_snapshot);
    RETURN pg_catalog.jsonb_build_object('ok',true,'duplicate',true,'outcome',v_outcome);
  END IF;
  v_result:=public.create_decision_outcome_proposal(
    p_candidate_id,p_rule_id,p_rule_version,p_owner_profile_id,p_expected_outcome,p_reason,p_idempotency_key
  );
  IF coalesce((v_result->>'ok')::boolean,false) IS DISTINCT FROM true THEN RETURN v_result; END IF;
  v_duplicate:=coalesce((v_result->>'duplicate')::boolean,false);
  IF v_duplicate THEN RAISE EXCEPTION USING ERRCODE='23505',MESSAGE='idempotent replay has no original candidate snapshot'; END IF;
  v_existing_id:=(v_result->'outcome'->>'id')::uuid;
  UPDATE public.decision_outcomes SET candidate_snapshot=p_candidate_snapshot
   WHERE organization_id=v_org AND id=v_existing_id AND candidate_snapshot IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='candidate snapshot could not be attached atomically'; END IF;
  v_outcome:=public._decision_outcome_snapshot(v_org,v_existing_id)||pg_catalog.jsonb_build_object('candidateSnapshot',p_candidate_snapshot);
  RETURN pg_catalog.jsonb_build_object('ok',true,'duplicate',false,'outcome',v_outcome);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_decision_outcome_proposal_with_snapshot(text,text,text,uuid,text,text,jsonb,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_decision_outcome_proposal_with_snapshot(text,text,text,uuid,text,text,jsonb,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_decision_outcomes(p_limit integer DEFAULT 50,p_offset integer DEFAULT 0)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid; v_org uuid; v_items jsonb; v_total integer;
BEGIN
  IF NOT public.can_manage_finance() THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='finance permission required to read decision outcomes'; END IF;
  SELECT p.id,p.organization_id INTO v_actor,v_org
    FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.auth_user_id=auth.uid() AND p.is_active AND r.role IN ('admin','manager')
   ORDER BY CASE r.role WHEN 'admin' THEN 0 ELSE 1 END LIMIT 1;
  IF v_actor IS NULL OR v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active finance organization required'; END IF;
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 100 OR p_offset IS NULL OR p_offset NOT BETWEEN 0 AND 5000 THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='decision outcome pagination is invalid';
  END IF;
  SELECT pg_catalog.count(*)::integer INTO v_total FROM public.decision_outcomes o WHERE o.organization_id=v_org;
  SELECT coalesce(pg_catalog.jsonb_agg(
    page.snapshot||pg_catalog.jsonb_build_object(
      'memorySnapshot',public._decision_memory_snapshot(v_org,page.id),
      'candidateSnapshot',page.candidate_snapshot
    ) ORDER BY page.updated_at DESC,page.id DESC
  ),'[]'::jsonb) INTO v_items
  FROM (
    SELECT o.id,o.updated_at,o.candidate_snapshot,public._decision_outcome_snapshot(v_org,o.id) AS snapshot
      FROM public.decision_outcomes o WHERE o.organization_id=v_org
     ORDER BY o.updated_at DESC,o.id DESC LIMIT p_limit OFFSET p_offset
  ) page;
  RETURN pg_catalog.jsonb_build_object('items',v_items,'total',v_total,'limit',p_limit,'offset',p_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_decision_outcomes(integer,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_decision_outcomes(integer,integer) TO authenticated;
COMMENT ON FUNCTION public.fetch_executive_receivable_customer_aging() IS
  'Tenant-scoped customer receivable ageing net of recorded same-invoice payments; retains currency and due-age buckets and exposes unresolved rows.';
COMMENT ON FUNCTION public.create_decision_outcome_proposal_with_snapshot(text,text,text,uuid,text,text,jsonb,text) IS
  'Persists an immutable ranked candidate snapshot with the existing append-only decision lifecycle and tenant authorization.';

-- SOURCE: 20261107000200_notification_preference_enforcement_and_consent_revocation.sql
CREATE TABLE IF NOT EXISTS public.notification_delivery_suppressions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  notification_id text NOT NULL UNIQUE CHECK (char_length(notification_id) BETWEEN 1 AND 160),
  organization_id uuid NOT NULL,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  notification_type text NOT NULL CHECK (char_length(notification_type) BETWEEN 1 AND 80),
  severity text NOT NULL CHECK (severity IN ('CRITICAL','HIGH','NORMAL')),
  reason text NOT NULL CHECK (reason IN (
    'CHANNEL_DISABLED','NOTIFICATION_LEVEL_FILTERED','QUIET_HOURS','PREFERENCES_INVALID'
  )),
  suppressed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
GRANT ALL ON TABLE public."notification_delivery_suppressions" TO service_role;
CREATE INDEX IF NOT EXISTS notification_delivery_suppressions_profile_idx
  ON public.notification_delivery_suppressions(organization_id,profile_id,suppressed_at DESC);
ALTER TABLE public.notification_delivery_suppressions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.notification_delivery_suppressions FROM PUBLIC,anon,authenticated,service_role;
COMMENT ON TABLE public.notification_delivery_suppressions IS
  'Payload-free evidence that an in-app notification was suppressed by the recipient account preferences at the final database insert boundary.';
CREATE OR REPLACE FUNCTION public.enforce_profile_in_app_notification_preferences()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_preferences public.profile_personalization_preferences%ROWTYPE;
  v_profile_org uuid;
  v_found boolean := false;
  v_severity text;
  v_reason text;
  v_timezone text;
  v_local_time time;
BEGIN
  -- A profile-scoped notification must derive its tenant from the recipient profile.
  -- Missing tenant is filled from the profile; a caller-supplied cross-tenant scope is rejected.
  IF NEW.profile_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT p.organization_id
    INTO v_profile_org
    FROM public.profiles p
   WHERE p.id=NEW.profile_id;
  IF NOT FOUND OR v_profile_org IS NULL THEN
    RETURN NULL;
  END IF;

  IF NEW.organization_id IS NOT NULL
     AND NEW.organization_id IS DISTINCT FROM v_profile_org THEN
    INSERT INTO public.notification_delivery_suppressions(
      notification_id,organization_id,profile_id,notification_type,severity,reason
    )
    VALUES(
      NEW.id::text,v_profile_org,NEW.profile_id,
      pg_catalog.left(coalesce(NEW.type,'unknown'),80),
      'NORMAL','PREFERENCES_INVALID'
    )
    ON CONFLICT(notification_id) DO NOTHING;
    RETURN NULL;
  END IF;
  NEW.organization_id := v_profile_org;

  v_severity := CASE pg_catalog.lower(coalesce(NEW.type,''))
    WHEN 'critical' THEN 'CRITICAL'
    WHEN 'security' THEN 'CRITICAL'
    WHEN 'warning' THEN 'HIGH'
    WHEN 'error' THEN 'HIGH'
    WHEN 'order' THEN 'HIGH'
    ELSE 'NORMAL'
  END;

  SELECT p.*
    INTO v_preferences
    FROM public.profile_personalization_preferences p
   WHERE p.profile_id=NEW.profile_id;

  v_found := FOUND;

  -- A profile that has never opened its settings retains the published in-app defaults:
  -- IN_APP enabled, ALL notifications, no quiet hours.
  IF NOT v_found THEN
    RETURN NEW;
  END IF;

  -- Preferences are unique by profile. A stale organization link is not treated as no settings.
  IF v_preferences.organization_id IS DISTINCT FROM v_profile_org THEN
    INSERT INTO public.notification_delivery_suppressions(
      notification_id,organization_id,profile_id,notification_type,severity,reason
    )
    VALUES(
      NEW.id::text,v_profile_org,NEW.profile_id,
      pg_catalog.left(coalesce(NEW.type,'unknown'),80),
      v_severity,'PREFERENCES_INVALID'
    )
    ON CONFLICT(notification_id) DO NOTHING;
    RETURN NULL;
  END IF;

  IF NOT ('IN_APP'=ANY(v_preferences.notification_channels)) THEN
    v_reason := 'CHANNEL_DISABLED';
  ELSIF v_preferences.notification_level='CRITICAL' AND v_severity<>'CRITICAL' THEN
    v_reason := 'NOTIFICATION_LEVEL_FILTERED';
  ELSIF v_preferences.notification_level='IMPORTANT' AND v_severity='NORMAL' THEN
    v_reason := 'NOTIFICATION_LEVEL_FILTERED';
  ELSIF v_preferences.quiet_hours_enabled AND v_severity<>'CRITICAL' THEN
    v_timezone := v_preferences.quiet_hours_time_zone;
    IF NOT EXISTS (
      SELECT 1 FROM pg_catalog.pg_timezone_names z WHERE z.name=v_timezone
    ) OR v_preferences.quiet_hours_start=v_preferences.quiet_hours_end THEN
      v_reason := 'PREFERENCES_INVALID';
    ELSE
      v_local_time := (
        coalesce(NEW.created_at,clock_timestamp()) AT TIME ZONE v_timezone
      )::time;
      IF v_preferences.quiet_hours_start<v_preferences.quiet_hours_end THEN
        IF v_local_time>=v_preferences.quiet_hours_start
           AND v_local_time<v_preferences.quiet_hours_end THEN
          v_reason := 'QUIET_HOURS';
        END IF;
      ELSIF v_local_time>=v_preferences.quiet_hours_start
         OR v_local_time<v_preferences.quiet_hours_end THEN
        v_reason := 'QUIET_HOURS';
      END IF;
    END IF;
  END IF;

  IF v_reason IS NOT NULL THEN
    INSERT INTO public.notification_delivery_suppressions(
      notification_id,organization_id,profile_id,notification_type,severity,reason
    )
    VALUES(
      NEW.id::text,NEW.organization_id,NEW.profile_id,
      pg_catalog.left(coalesce(NEW.type,'unknown'),80),
      v_severity,v_reason
    )
    ON CONFLICT(notification_id) DO NOTHING;
    RETURN NULL;
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.enforce_profile_in_app_notification_preferences()
  FROM PUBLIC,anon,authenticated,service_role;
DROP TRIGGER IF EXISTS zz_profile_in_app_notification_preferences ON public.notifications;
CREATE TRIGGER zz_profile_in_app_notification_preferences
BEFORE INSERT ON public.notifications
FOR EACH ROW
EXECUTE FUNCTION public.enforce_profile_in_app_notification_preferences();
COMMENT ON FUNCTION public.enforce_profile_in_app_notification_preferences() IS
  'Final in-app notification gate: enforces the recipient profile IN_APP channel, notification severity level and IANA quiet hours. Suppression records contain no title/body or contact payload.';
CREATE OR REPLACE FUNCTION public.revoke_my_personalization_channel_consent(
  p_consent_id uuid,
  p_expected_granted_at timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid;
  v_org uuid;
  v_count integer;
  v_consent public.profile_notification_channel_consents%ROWTYPE;
BEGIN
  IF p_consent_id IS NULL OR p_expected_granted_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='a consent id and expected grant timestamp are required';
  END IF;

  SELECT pg_catalog.count(*)::integer
    INTO v_count
    FROM public._my_personalization_profile();
  IF v_count<>1 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='one active account profile is required';
  END IF;

  SELECT p.profile_id,p.organization_id
    INTO v_profile,v_org
    FROM public._my_personalization_profile() p;

  SELECT c.*
    INTO v_consent
    FROM public.profile_notification_channel_consents c
   WHERE c.id=p_consent_id
     AND c.profile_id=v_profile
     AND c.organization_id=v_org
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='consent is outside the active account scope';
  END IF;
  IF v_consent.granted_at IS DISTINCT FROM p_expected_granted_at THEN
    RAISE EXCEPTION USING ERRCODE='40001',MESSAGE='consent version changed; reload the consent record';
  END IF;

  IF v_consent.revoked_at IS NULL THEN
    UPDATE public.profile_notification_channel_consents c
       SET revoked_at=pg_catalog.clock_timestamp()
     WHERE c.id=v_consent.id
       AND c.profile_id=v_profile
       AND c.organization_id=v_org
       AND c.revoked_at IS NULL
    RETURNING c.* INTO v_consent;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id',v_consent.id::text,
    'organizationId',v_consent.organization_id::text,
    'profileId',v_consent.profile_id::text,
    'channel',v_consent.channel,
    'destinationId',v_consent.destination_id,
    'destinationLabel',v_consent.destination_label,
    'purpose',v_consent.purpose,
    'dataClasses',pg_catalog.to_jsonb(v_consent.data_classes),
    'grantedAt',v_consent.granted_at,
    'revokedAt',v_consent.revoked_at,
    'consentVersion',v_consent.consent_version,
    'source',v_consent.source,
    'alreadyRevoked',v_consent.revoked_at IS NOT NULL
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.revoke_my_personalization_channel_consent(uuid,timestamptz)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.revoke_my_personalization_channel_consent(uuid,timestamptz)
  TO authenticated;
COMMENT ON FUNCTION public.revoke_my_personalization_channel_consent(uuid,timestamptz) IS
  'Allows a profile owner to revoke only its own destination/purpose scoped external notification consent; idempotent after first revocation and never creates consent.';

-- SOURCE: 20261107000300_restore_customer_return_journal_source_type.sql
ALTER TABLE public.accounting_journal_entries
  DROP CONSTRAINT IF EXISTS accounting_journal_entries_source_type_check;
ALTER TABLE public.accounting_journal_entries
  ADD CONSTRAINT accounting_journal_entries_source_type_check
  CHECK (source_type IN (
    'manual',
    'adjustment',
    'invoice',
    'payment',
    'cash_expense',
    'purchase_receipt',
    'purchase_supplier_credit_note',
    'purchase_supplier_payment',
    'purchase_supplier_invoice',
    'customer_return_credit_memo',
    'onyx_import'
  ));
COMMENT ON CONSTRAINT accounting_journal_entries_source_type_check
  ON public.accounting_journal_entries IS
  'Allows canonical manual, customer, supplier, cash-expense, purchase-receipt and Onyx journal source types.';

-- SOURCE: 20261107000400_operational_task_status_audit_single_event.sql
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
    FROM public.profiles p
    LEFT JOIN public.user_roles r ON r.profile_id=p.id
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active
     AND p.organization_id=v_org;
  IF cardinality(coalesce(v_roles,'{}'::text[]))=0 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active profile and organization required';
  END IF;

  SELECT t.* INTO v_task
    FROM public.ai_tasks t
   WHERE t.id=p_task_id
     AND t.organization_id=v_org
   FOR UPDATE;

  IF NOT FOUND OR NOT public.can_view_operational_task_role(v_task.task_role) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task is unavailable for this role or organization';
  END IF;
  IF v_task.assigned_to IS NOT NULL AND v_task.assigned_to<>v_actor AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='task is assigned to another user';
  END IF;
  IF v_task.status='cancelled'
     AND v_task.task_payload ? 'source_cancellation'
     AND p_status<>'cancelled' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='the source return request was cancelled; create a new request instead of reopening this task';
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

  UPDATE public.ai_tasks
     SET status=p_status,
         assigned_to=CASE WHEN p_status='in_progress' THEN coalesce(assigned_to,v_actor) ELSE assigned_to END,
         completed_at=CASE WHEN p_status='completed' THEN coalesce(completed_at,now()) ELSE NULL END,
         completed_by=CASE WHEN p_status='completed' THEN v_actor ELSE NULL END,
         resolution_note=CASE WHEN p_status='completed' THEN coalesce(v_note,resolution_note) ELSE NULL END,
         task_payload=v_payload,
         updated_at=now()
   WHERE id=v_task.id
     AND organization_id=v_org;


  RETURN pg_catalog.jsonb_build_object(
    'id',v_task.id,
    'status',p_status,
    'assigned_to',CASE WHEN p_status='in_progress' THEN coalesce(v_task.assigned_to,v_actor) ELSE v_task.assigned_to END,
    'cancellation_marker_cleared',v_old_status='cancelled' AND p_status='pending' AND (v_task.task_payload ? 'manager_cancellation'),
    'source_cancellation_locked',v_task.task_payload ? 'source_cancellation'
  );
END;
$function$;
COMMENT ON FUNCTION public.update_operational_task_status(uuid,text,text) IS
  'Tenant-scoped task status command. Enforces assigned-role, manager and source-cancellation guards; status audit is emitted exactly once by ai_tasks_audit_status_transition.';

-- SOURCE: 20261107235326_nasr1_demo_seed_sanitation.sql
DO $$
DECLARE
  v_org uuid := 'a0000000-0000-0000-0000-000000000001';
  v_profile uuid := 'f0000000-0000-0000-0000-000000000001';
BEGIN
  IF EXISTS (SELECT 1 FROM auth.users) THEN
    RAISE EXCEPTION 'Refusing fixture cleanup: auth.users is not empty';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.organizations WHERE id = v_org) THEN
    RAISE EXCEPTION 'Expected Nasr1 bootstrap organization was not found';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.products
    WHERE id NOT IN (
      'a1000000-0000-0000-0000-000000000001',
      'a1000000-0000-0000-0000-000000000002',
      'a1000000-0000-0000-0000-000000000003',
      'a1000000-0000-0000-0000-000000000004',
      'a1000000-0000-0000-0000-000000000005',
      'a1000000-0000-0000-0000-000000000006',
      'a1000000-0000-0000-0000-000000000007',
      'a1000000-0000-0000-0000-000000000008',
      'a1000000-0000-0000-0000-000000000009',
      'a1000000-0000-0000-0000-000000000010'
    )
  ) THEN
    RAISE EXCEPTION 'Refusing fixture cleanup: non-fixture products exist';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.customers
    WHERE id NOT IN (
      'c0000000-0000-0000-0000-000000000001',
      'c0000000-0000-0000-0000-000000000002',
      'c0000000-0000-0000-0000-000000000003',
      'c0000000-0000-0000-0000-000000000004',
      'c0000000-0000-0000-0000-000000000005'
    )
  ) THEN
    RAISE EXCEPTION 'Refusing fixture cleanup: non-fixture customers exist';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.suppliers
    WHERE id NOT IN (
      'a2000000-0000-0000-0000-000000000001',
      'a2000000-0000-0000-0000-000000000002',
      'a2000000-0000-0000-0000-000000000003'
    )
  ) THEN
    RAISE EXCEPTION 'Refusing fixture cleanup: non-fixture suppliers exist';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.orders
    WHERE id NOT IN (
      'a3000000-0000-0000-0000-000000000001',
      'a3000000-0000-0000-0000-000000000002',
      'a3000000-0000-0000-0000-000000000003',
      'a3000000-0000-0000-0000-000000000004',
      'a3000000-0000-0000-0000-000000000005'
    )
  ) THEN
    RAISE EXCEPTION 'Refusing fixture cleanup: non-fixture orders exist';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.profiles
    WHERE id <> v_profile OR auth_user_id IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Refusing fixture cleanup: a non-fixture or linked profile exists';
  END IF;

  DELETE FROM public.notifications
  WHERE organization_id = v_org AND profile_id = v_profile;

  DELETE FROM public.ai_tasks
  WHERE organization_id = v_org
    AND title IN (
      'مراجعة طلبات العملاء الجديدة',
      'متابعة مخزون الأصناف المنخفضة',
      'مراجعة تقرير السيولة الأسبوعي'
    );

  DELETE FROM public.ai_alerts
  WHERE organization_id = v_org
    AND title IN (
      'مخزون منخفض: معكرونة إيطالية',
      'مخزون منخفض: زيت دوار الشمس',
      'توصية تسعير: سكر برازيلي',
      'متابعة دفع: سوق الوادي - صنعاء'
    );

  DELETE FROM public.orders
  WHERE id IN (
    'a3000000-0000-0000-0000-000000000001',
    'a3000000-0000-0000-0000-000000000002',
    'a3000000-0000-0000-0000-000000000003',
    'a3000000-0000-0000-0000-000000000004',
    'a3000000-0000-0000-0000-000000000005'
  );

  DELETE FROM public.customers
  WHERE id IN (
    'c0000000-0000-0000-0000-000000000001',
    'c0000000-0000-0000-0000-000000000002',
    'c0000000-0000-0000-0000-000000000003',
    'c0000000-0000-0000-0000-000000000004',
    'c0000000-0000-0000-0000-000000000005'
  );

  DELETE FROM public.products
  WHERE id IN (
    'a1000000-0000-0000-0000-000000000001',
    'a1000000-0000-0000-0000-000000000002',
    'a1000000-0000-0000-0000-000000000003',
    'a1000000-0000-0000-0000-000000000004',
    'a1000000-0000-0000-0000-000000000005',
    'a1000000-0000-0000-0000-000000000006',
    'a1000000-0000-0000-0000-000000000007',
    'a1000000-0000-0000-0000-000000000008',
    'a1000000-0000-0000-0000-000000000009',
    'a1000000-0000-0000-0000-000000000010'
  );

  DELETE FROM public.suppliers
  WHERE id IN (
    'a2000000-0000-0000-0000-000000000001',
    'a2000000-0000-0000-0000-000000000002',
    'a2000000-0000-0000-0000-000000000003'
  );

  DELETE FROM public.categories
  WHERE id IN (
    'ca000000-0000-0000-0000-000000000001',
    'ca000000-0000-0000-0000-000000000002',
    'ca000000-0000-0000-0000-000000000003',
    'ca000000-0000-0000-0000-000000000004',
    'ca000000-0000-0000-0000-000000000010',
    'ca000000-0000-0000-0000-000000000011'
  );

  DELETE FROM public.pricing_rules
  WHERE organization_id = v_org
    AND name IN (
      'تسعير تلقائي حسب التغطية',
      'خصم الكميات الكبيرة',
      'تسعير العملاء المميزين',
      'تسعير حسب المواسم'
    );

  DELETE FROM public.promotions
  WHERE organization_id = v_org
    AND title IN (
      'عرض رمضان الكريم',
      'خصم نهاية الأسبوع',
      'عرض الأصناف الجديدة'
    );

  DELETE FROM public.user_roles WHERE profile_id = v_profile;
  DELETE FROM public.profiles WHERE id = v_profile;

  DELETE FROM public.warehouses
  WHERE id = 'd0000000-0000-0000-0000-000000000002';

  DELETE FROM public.branches
  WHERE id = 'b0000000-0000-0000-0000-000000000002';

  UPDATE public.organizations
  SET legal_name = NULL, phone = NULL, email = NULL, address = NULL
  WHERE id = v_org;

  UPDATE public.branches
  SET name = 'الفرع الرئيسي', code = 'BR-MAIN', address = NULL, phone = NULL
  WHERE id = 'b0000000-0000-0000-0000-000000000001';

  UPDATE public.warehouses
  SET name = 'المخزن الرئيسي', code = 'WH-MAIN-01'
  WHERE id = 'd0000000-0000-0000-0000-000000000001';
END $$;

-- SOURCE: 20261108000000_personalization_rls_defense_in_depth.sql
ALTER TABLE public.profile_personalization_preferences ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.profile_notification_channel_consents ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.profile_personalization_preferences
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.profile_notification_channel_consents
  FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE public.profile_personalization_preferences IS
  'Private per-profile preferences. RLS enabled; access only through profile-scoped SECURITY DEFINER RPCs.';
COMMENT ON TABLE public.profile_notification_channel_consents IS
  'Append-only explicit consent records. RLS enabled; access only through profile-scoped SECURITY DEFINER RPCs.';

-- SOURCE: 20261108000100_remove_initial_demo_seed.sql
DELETE FROM public.notifications
 WHERE profile_id = 'f0000000-0000-0000-0000-000000000001'::uuid;
DELETE FROM public.ai_alerts
 WHERE organization_id = 'a0000000-0000-0000-0000-000000000001'::uuid;
DELETE FROM public.ai_tasks
 WHERE organization_id = 'a0000000-0000-0000-0000-000000000001'::uuid;
DELETE FROM public.orders
 WHERE id IN (
   'a3000000-0000-0000-0000-000000000001'::uuid,
   'a3000000-0000-0000-0000-000000000002'::uuid,
   'a3000000-0000-0000-0000-000000000003'::uuid,
   'a3000000-0000-0000-0000-000000000004'::uuid,
   'a3000000-0000-0000-0000-000000000005'::uuid
 );
DELETE FROM public.product_prices
 WHERE product_id IN (
   'a1000000-0000-0000-0000-000000000001'::uuid,
   'a1000000-0000-0000-0000-000000000002'::uuid,
   'a1000000-0000-0000-0000-000000000003'::uuid,
   'a1000000-0000-0000-0000-000000000004'::uuid,
   'a1000000-0000-0000-0000-000000000005'::uuid,
   'a1000000-0000-0000-0000-000000000006'::uuid,
   'a1000000-0000-0000-0000-000000000007'::uuid,
   'a1000000-0000-0000-0000-000000000008'::uuid,
   'a1000000-0000-0000-0000-000000000009'::uuid,
   'a1000000-0000-0000-0000-000000000010'::uuid
 );
DELETE FROM public.inventory_balances
 WHERE product_id IN (
   'a1000000-0000-0000-0000-000000000001'::uuid,
   'a1000000-0000-0000-0000-000000000002'::uuid,
   'a1000000-0000-0000-0000-000000000003'::uuid,
   'a1000000-0000-0000-0000-000000000004'::uuid,
   'a1000000-0000-0000-0000-000000000005'::uuid,
   'a1000000-0000-0000-0000-000000000006'::uuid,
   'a1000000-0000-0000-0000-000000000007'::uuid,
   'a1000000-0000-0000-0000-000000000008'::uuid,
   'a1000000-0000-0000-0000-000000000009'::uuid,
   'a1000000-0000-0000-0000-000000000010'::uuid
 );
DELETE FROM public.products
 WHERE id IN (
   'a1000000-0000-0000-0000-000000000001'::uuid,
   'a1000000-0000-0000-0000-000000000002'::uuid,
   'a1000000-0000-0000-0000-000000000003'::uuid,
   'a1000000-0000-0000-0000-000000000004'::uuid,
   'a1000000-0000-0000-0000-000000000005'::uuid,
   'a1000000-0000-0000-0000-000000000006'::uuid,
   'a1000000-0000-0000-0000-000000000007'::uuid,
   'a1000000-0000-0000-0000-000000000008'::uuid,
   'a1000000-0000-0000-0000-000000000009'::uuid,
   'a1000000-0000-0000-0000-000000000010'::uuid
 );
DELETE FROM public.categories
 WHERE id IN (
   'ca000000-0000-0000-0000-000000000001'::uuid,
   'ca000000-0000-0000-0000-000000000002'::uuid,
   'ca000000-0000-0000-0000-000000000003'::uuid,
   'ca000000-0000-0000-0000-000000000004'::uuid,
   'ca000000-0000-0000-0000-000000000010'::uuid,
   'ca000000-0000-0000-0000-000000000011'::uuid
 );
DELETE FROM public.customers
 WHERE id IN (
   'c0000000-0000-0000-0000-000000000001'::uuid,
   'c0000000-0000-0000-0000-000000000002'::uuid,
   'c0000000-0000-0000-0000-000000000003'::uuid,
   'c0000000-0000-0000-0000-000000000004'::uuid,
   'c0000000-0000-0000-0000-000000000005'::uuid
 );
DELETE FROM public.suppliers
 WHERE id IN (
   'a2000000-0000-0000-0000-000000000001'::uuid,
   'a2000000-0000-0000-0000-000000000002'::uuid,
   'a2000000-0000-0000-0000-000000000003'::uuid
 );
DELETE FROM public.pricing_rules
 WHERE organization_id = 'a0000000-0000-0000-0000-000000000001'::uuid
   AND name IN ('تسعير تلقائي حسب التغطية','خصم الكميات الكبيرة','تسعير العملاء المميزين','تسعير حسب المواسم');
DELETE FROM public.promotions
 WHERE organization_id = 'a0000000-0000-0000-0000-000000000001'::uuid
   AND title IN ('عرض رمضان الكريم','خصم نهاية الأسبوع','عرض الأصناف الجديدة');
DELETE FROM public.user_roles
 WHERE profile_id = 'f0000000-0000-0000-0000-000000000001'::uuid;
DELETE FROM public.profiles
 WHERE id = 'f0000000-0000-0000-0000-000000000001'::uuid
   AND auth_user_id IS NULL;
DELETE FROM public.branches
 WHERE id IN (
   'b0000000-0000-0000-0000-000000000001'::uuid,
   'b0000000-0000-0000-0000-000000000002'::uuid
 );
DELETE FROM public.warehouses
 WHERE id IN (
   'd0000000-0000-0000-0000-000000000001'::uuid,
   'd0000000-0000-0000-0000-000000000002'::uuid
 );
UPDATE public.admin_settings
   SET value = pg_catalog.to_jsonb('متجر الأغبري'::text),
       updated_at = pg_catalog.clock_timestamp()
 WHERE organization_id = 'a0000000-0000-0000-0000-000000000001'::uuid
   AND key = 'brand_name';
UPDATE public.admin_settings
   SET value = 'false'::jsonb,
       updated_at = pg_catalog.clock_timestamp()
 WHERE organization_id = 'a0000000-0000-0000-0000-000000000001'::uuid
   AND key = 'auto_pricing_enabled';
UPDATE public.storefront_publication_config
   SET is_enabled = false,
       warehouse_id = NULL,
       updated_at = pg_catalog.clock_timestamp()
 WHERE organization_id = 'a0000000-0000-0000-0000-000000000001'::uuid;
UPDATE public.organizations
   SET name = 'متجر الأغبري',
       legal_name = NULL,
       tax_number = NULL,
       phone = NULL,
       email = NULL,
       address = NULL,
       updated_at = pg_catalog.clock_timestamp()
 WHERE id = 'a0000000-0000-0000-0000-000000000001'::uuid
   AND name = 'الأغبري للمواد الغذائية';

-- SOURCE: 20261108000200_rpc_surface_lockdown.sql
REVOKE ALL ON FUNCTION public.capture_customer_order_amendment_lines()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_import_job()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_inventory()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_invoice()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_order()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_purchase_order()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_purchase_receipt()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_purchase_receipt_accounting()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_quote()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_return_credit_memo_journal_status()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.operational_tasks_from_return_credit_memo_posting()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.refresh_prices_after_product_change()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.refresh_pricing_after_rule_change()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_public_storefront_context()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_storefront_organization_id()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.public_storefront_warehouse_id()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_admin_promotions()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_admin_promotions()
  TO authenticated;
REVOKE ALL ON FUNCTION public.save_promotion(uuid,text,text,text,numeric,uuid[],uuid[],date,date,boolean)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_promotion(uuid,text,text,text,numeric,uuid[],uuid[],date,date,boolean)
  TO authenticated;
REVOKE ALL ON FUNCTION public.set_promotion_active(uuid,boolean)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_promotion_active(uuid,boolean)
  TO authenticated;
CREATE OR REPLACE FUNCTION public.generate_order_code()
RETURNS text
LANGUAGE sql
SET search_path = ''
AS $function$
  SELECT 'ORD-' || pg_catalog.lpad(pg_catalog.nextval('public.order_code_seq'::pg_catalog.regclass)::text, 6, '0');
$function$;
REVOKE ALL ON FUNCTION public.generate_order_code()
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.generate_order_code()
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_product_unit_conversions(uuid)
  TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_public_storefront_settings()
  TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_announcements()
  TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_catalog_page(text,uuid,integer,integer,boolean)
  TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric)
  TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_promotions()
  TO anon, authenticated;

-- SOURCE: 20261108193554_public_storefront_categories_rpc.sql
CREATE OR REPLACE FUNCTION public.get_public_storefront_categories()
RETURNS TABLE (
  id uuid,
  name text,
  code text,
  parent_id uuid,
  sort_order integer,
  is_active boolean
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT
    c.id,
    c.name,
    c.code,
    c.parent_id,
    c.sort_order,
    c.is_active
  FROM public.categories AS c
  WHERE c.organization_id = public.public_storefront_organization_id()
    AND c.is_active = true
  ORDER BY c.sort_order ASC, c.name ASC, c.id ASC;
$function$;
REVOKE ALL ON FUNCTION public.get_public_storefront_categories()
  FROM PUBLIC, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_public_storefront_categories()
  TO anon;

-- SOURCE: 20261108194404_first_admin_bootstrap_rpc.sql
CREATE OR REPLACE FUNCTION public.bootstrap_first_admin_profile(
  p_auth_user_id uuid,
  p_email text,
  p_full_name text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_email text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_email, '')));
  v_full_name text := pg_catalog.btrim(coalesce(p_full_name, ''));
  v_auth_email text;
  v_invited_at timestamptz;
  v_email_confirmed_at timestamptz;
  v_active_org_count bigint;
  v_organization_id uuid;
  v_profile_id uuid;
BEGIN
  IF coalesce(auth.role(), '') <> 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'service role required';
  END IF;

  IF p_auth_user_id IS NULL
     OR pg_catalog.length(v_email) > 254
     OR v_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$'
     OR pg_catalog.length(v_full_name) < 2
     OR pg_catalog.length(v_full_name) > 160 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'invalid first administrator details';
  END IF;

  -- Serialize concurrent bootstrap attempts: at most one first admin can be created.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtext('aghbari-commerce:nasr1:first-admin:v1')
  );

  IF EXISTS (
    SELECT 1
    FROM public.user_roles AS roles
    WHERE roles.role = 'admin'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'first administrator already provisioned';
  END IF;

  SELECT
    pg_catalog.count(*),
    (pg_catalog.array_agg(org.id ORDER BY org.created_at ASC, org.id ASC))[1]
  INTO v_active_org_count, v_organization_id
  FROM public.organizations AS org
  WHERE org.is_active = true;

  IF v_active_org_count <> 1 OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '55000', MESSAGE = 'exactly one active organization is required';
  END IF;

  SELECT
    pg_catalog.lower(u.email),
    u.invited_at,
    u.email_confirmed_at
  INTO v_auth_email, v_invited_at, v_email_confirmed_at
  FROM auth.users AS u
  WHERE u.id = p_auth_user_id;

  IF NOT FOUND
     OR v_auth_email IS DISTINCT FROM v_email
     OR (v_invited_at IS NULL AND v_email_confirmed_at IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'target auth user must have a matching invitation or verified email';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.profiles AS profile
    WHERE profile.auth_user_id = p_auth_user_id
       OR pg_catalog.lower(coalesce(profile.email, '')) = v_email
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'a profile already exists for the target administrator';
  END IF;

  INSERT INTO public.profiles (
    auth_user_id,
    organization_id,
    full_name,
    email
  )
  VALUES (
    p_auth_user_id,
    v_organization_id,
    v_full_name,
    v_email
  )
  RETURNING id INTO v_profile_id;

  INSERT INTO public.user_roles (profile_id, role)
  VALUES (v_profile_id, 'admin');

  RETURN pg_catalog.jsonb_build_object(
    'status', 'created',
    'profile_id', v_profile_id,
    'role', 'admin'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.bootstrap_first_admin_profile(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.bootstrap_first_admin_profile(uuid, text, text)
  TO service_role;

-- SOURCE: 20261109031735_customer_asset_registry_and_lifecycle.sql
CREATE TABLE public.customer_assets (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
 customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
 product_id uuid NULL REFERENCES public.products(id) ON DELETE RESTRICT,
 source_order_id uuid NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
 source_invoice_id uuid NULL REFERENCES public.customer_invoices(id) ON DELETE RESTRICT,
 asset_name text NOT NULL CHECK(length(btrim(asset_name)) BETWEEN 2 AND 180),
 manufacturer text NULL CHECK(manufacturer IS NULL OR length(btrim(manufacturer))<=120),
 model text NULL CHECK(model IS NULL OR length(btrim(model))<=120),
 serial_number text NULL CHECK(serial_number IS NULL OR length(btrim(serial_number))<=160),
 purchase_date date NULL,
 purchase_evidence_note text NULL CHECK(purchase_evidence_note IS NULL OR length(btrim(purchase_evidence_note))<=500),
 warranty_provider text NULL CHECK(warranty_provider IS NULL OR length(btrim(warranty_provider))<=160),
 warranty_reference text NULL CHECK(warranty_reference IS NULL OR length(btrim(warranty_reference))<=160),
 warranty_evidence_note text NULL CHECK(warranty_evidence_note IS NULL OR length(btrim(warranty_evidence_note))<=500),
 warranty_start_date date NULL,warranty_end_date date NULL,
 coverage_reference text NULL CHECK(coverage_reference IS NULL OR length(btrim(coverage_reference))<=160),
 coverage_start_date date NULL,coverage_end_date date NULL,
 status text NOT NULL DEFAULT 'active' CHECK(status IN('active','under_maintenance','under_repair','replaced','retired','lost','returned')),
 notes text NULL CHECK(notes IS NULL OR length(btrim(notes))<=2000),
 metadata jsonb NOT NULL DEFAULT '{}'::jsonb CHECK(jsonb_typeof(metadata)='object' AND octet_length(metadata::text)<=8000),
 created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 updated_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now(),
 CONSTRAINT customer_assets_purchase_evidence_guard CHECK(purchase_date IS NULL OR source_order_id IS NOT NULL OR source_invoice_id IS NOT NULL OR nullif(btrim(purchase_evidence_note),'') IS NOT NULL),
 CONSTRAINT customer_assets_warranty_evidence_guard CHECK(
  (warranty_start_date IS NULL AND warranty_end_date IS NULL AND nullif(btrim(coalesce(warranty_provider,'')),'') IS NULL AND nullif(btrim(coalesce(warranty_reference,'')),'') IS NULL AND nullif(btrim(coalesce(warranty_evidence_note,'')),'') IS NULL)
  OR nullif(btrim(coalesce(warranty_reference,'')),'') IS NOT NULL OR nullif(btrim(coalesce(warranty_evidence_note,'')),'') IS NOT NULL),
 CONSTRAINT customer_assets_warranty_date_order CHECK(warranty_start_date IS NULL OR warranty_end_date IS NULL OR warranty_end_date>=warranty_start_date),
 CONSTRAINT customer_assets_coverage_evidence_guard CHECK((coverage_start_date IS NULL AND coverage_end_date IS NULL) OR nullif(btrim(coalesce(coverage_reference,'')),'') IS NOT NULL),
 CONSTRAINT customer_assets_coverage_date_order CHECK(coverage_start_date IS NULL OR coverage_end_date IS NULL OR coverage_end_date>=coverage_start_date)
);
GRANT ALL ON TABLE public."customer_assets" TO service_role;
CREATE UNIQUE INDEX customer_assets_org_serial_unique ON public.customer_assets(organization_id,lower(btrim(serial_number))) WHERE serial_number IS NOT NULL AND btrim(serial_number)<>'';
CREATE INDEX customer_assets_org_customer_updated_idx ON public.customer_assets(organization_id,customer_id,updated_at DESC,id);
CREATE INDEX customer_assets_org_status_updated_idx ON public.customer_assets(organization_id,status,updated_at DESC);
CREATE TABLE public.customer_asset_events(
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
 asset_id uuid NOT NULL REFERENCES public.customer_assets(id) ON DELETE RESTRICT,
 event_type text NOT NULL CHECK(event_type IN('asset_registered','details_updated','ownership_transferred','maintenance_started','repair_started','repair_completed','warranty_claim','status_changed','replacement','retired','lost','returned','note_added')),
 previous_customer_id uuid NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
 new_customer_id uuid NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
 old_status text NULL CHECK(old_status IS NULL OR old_status IN('active','under_maintenance','under_repair','replaced','retired','lost','returned')),
 new_status text NULL CHECK(new_status IS NULL OR new_status IN('active','under_maintenance','under_repair','replaced','retired','lost','returned')),
 summary text NOT NULL CHECK(length(btrim(summary)) BETWEEN 2 AND 240),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 5 AND 1000),
 reference text NULL CHECK(reference IS NULL OR length(btrim(reference))<=160),
 details text NULL CHECK(details IS NULL OR length(btrim(details))<=2000),
 metadata jsonb NOT NULL DEFAULT '{}'::jsonb CHECK(jsonb_typeof(metadata)='object' AND octet_length(metadata::text)<=8000),
 event_at timestamptz NOT NULL DEFAULT now(),
 actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."customer_asset_events" TO service_role;
CREATE INDEX customer_asset_events_org_asset_time_idx ON public.customer_asset_events(organization_id,asset_id,event_at DESC,id DESC);
CREATE INDEX customer_asset_events_org_customer_time_idx ON public.customer_asset_events(organization_id,new_customer_id,event_at DESC) WHERE new_customer_id IS NOT NULL;
ALTER TABLE public.customer_assets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_asset_events ENABLE ROW LEVEL SECURITY;
CREATE OR REPLACE FUNCTION public.current_customer_asset_can_manage()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT auth.uid() IS NOT NULL AND public.current_profile_id() IS NOT NULL AND public.current_organization_id() IS NOT NULL
 AND EXISTS(SELECT 1 FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.organization_id=public.current_organization_id()
  AND p.is_active=true AND r.role IN('admin','manager','customer_manager'));
$function$;
REVOKE ALL ON FUNCTION public.current_customer_asset_can_manage() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_customer_asset_can_manage() TO authenticated;
CREATE POLICY customer_assets_scoped_read ON public.customer_assets FOR SELECT TO authenticated
 USING(organization_id=public.current_organization_id() AND (public.current_customer_asset_can_manage() OR customer_id=public.current_customer_id()));
CREATE POLICY customer_asset_events_scoped_read ON public.customer_asset_events FOR SELECT TO authenticated
 USING(organization_id=public.current_organization_id() AND (public.current_customer_asset_can_manage() OR EXISTS(
  SELECT 1 FROM public.customer_assets a WHERE a.id=customer_asset_events.asset_id
   AND a.organization_id=customer_asset_events.organization_id AND a.customer_id=public.current_customer_id())));
REVOKE ALL ON TABLE public.customer_assets FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.customer_asset_events FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.customer_assets TO authenticated;
GRANT SELECT ON TABLE public.customer_asset_events TO authenticated;
CREATE OR REPLACE FUNCTION public.prevent_customer_asset_event_mutation()
RETURNS trigger LANGUAGE plpgsql SET search_path=''
AS $function$ BEGIN RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='customer asset history is append-only'; END; $function$;
REVOKE ALL ON FUNCTION public.prevent_customer_asset_event_mutation() FROM PUBLIC,anon,authenticated;
CREATE TRIGGER customer_asset_events_immutable BEFORE UPDATE OR DELETE ON public.customer_asset_events
 FOR EACH ROW EXECUTE FUNCTION public.prevent_customer_asset_event_mutation();
CREATE OR REPLACE FUNCTION public.create_customer_asset(
 p_customer_id uuid,p_asset_name text,p_reason text,p_product_id uuid DEFAULT NULL,
 p_source_order_id uuid DEFAULT NULL,p_source_invoice_id uuid DEFAULT NULL,
 p_manufacturer text DEFAULT NULL,p_model text DEFAULT NULL,p_serial_number text DEFAULT NULL,
 p_purchase_date date DEFAULT NULL,p_purchase_evidence_note text DEFAULT NULL,
 p_warranty_provider text DEFAULT NULL,p_warranty_reference text DEFAULT NULL,p_warranty_evidence_note text DEFAULT NULL,
 p_warranty_start_date date DEFAULT NULL,p_warranty_end_date date DEFAULT NULL,
 p_coverage_reference text DEFAULT NULL,p_coverage_start_date date DEFAULT NULL,p_coverage_end_date date DEFAULT NULL,
 p_notes text DEFAULT NULL,p_metadata jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id();v_org uuid:=public.current_organization_id();v_asset_id uuid;
BEGIN
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_customer_asset_can_manage()
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer asset management permission is required';END IF;
 IF p_customer_id IS NULL OR p_asset_name IS NULL OR length(btrim(p_asset_name)) NOT BETWEEN 2 AND 180
 OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 5 AND 1000
 OR (p_metadata IS NOT NULL AND(jsonb_typeof(p_metadata)<>'object' OR octet_length(p_metadata::text)>8000))
 OR (p_purchase_date IS NOT NULL AND p_source_order_id IS NULL AND p_source_invoice_id IS NULL AND nullif(btrim(coalesce(p_purchase_evidence_note,'')),'') IS NULL)
 OR ((p_warranty_start_date IS NOT NULL OR p_warranty_end_date IS NOT NULL OR nullif(btrim(coalesce(p_warranty_provider,'')),'') IS NOT NULL OR nullif(btrim(coalesce(p_warranty_reference,'')),'') IS NOT NULL)
    AND nullif(btrim(coalesce(p_warranty_reference,'')),'') IS NULL AND nullif(btrim(coalesce(p_warranty_evidence_note,'')),'') IS NULL)
 OR ((p_coverage_start_date IS NOT NULL OR p_coverage_end_date IS NOT NULL) AND nullif(btrim(coalesce(p_coverage_reference,'')),'') IS NULL)
 OR (p_warranty_start_date IS NOT NULL AND p_warranty_end_date IS NOT NULL AND p_warranty_end_date<p_warranty_start_date)
 OR (p_coverage_start_date IS NOT NULL AND p_coverage_end_date IS NOT NULL AND p_coverage_end_date<p_coverage_start_date)
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer asset details or evidence are invalid';END IF;
 PERFORM 1 FROM public.customers c WHERE c.id=p_customer_id AND c.organization_id=v_org FOR KEY SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer is outside the active organization';END IF;
 IF p_product_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.products p WHERE p.id=p_product_id AND p.organization_id=v_org)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='product is outside the active organization';END IF;
 IF p_source_order_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.orders o WHERE o.id=p_source_order_id AND o.organization_id=v_org AND o.customer_id=p_customer_id)
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='source order does not belong to this customer and organization';END IF;
 IF p_source_invoice_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.customer_invoices i WHERE i.id=p_source_invoice_id AND i.organization_id=v_org AND i.customer_id=p_customer_id AND (p_source_order_id IS NULL OR i.order_id=p_source_order_id))
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='source invoice does not belong to this customer, organization and order';END IF;
 INSERT INTO public.customer_assets(organization_id,customer_id,product_id,source_order_id,source_invoice_id,asset_name,manufacturer,model,serial_number,purchase_date,purchase_evidence_note,warranty_provider,warranty_reference,warranty_evidence_note,warranty_start_date,warranty_end_date,coverage_reference,coverage_start_date,coverage_end_date,notes,metadata,created_by,updated_by)
 VALUES(v_org,p_customer_id,p_product_id,p_source_order_id,p_source_invoice_id,btrim(p_asset_name),nullif(btrim(p_manufacturer),''),nullif(btrim(p_model),''),nullif(btrim(p_serial_number),''),p_purchase_date,nullif(btrim(p_purchase_evidence_note),''),nullif(btrim(p_warranty_provider),''),nullif(btrim(p_warranty_reference),''),nullif(btrim(p_warranty_evidence_note),''),p_warranty_start_date,p_warranty_end_date,nullif(btrim(p_coverage_reference),''),p_coverage_start_date,p_coverage_end_date,nullif(btrim(p_notes),''),coalesce(p_metadata,'{}'::jsonb),v_actor,v_actor)
 RETURNING id INTO v_asset_id;
 INSERT INTO public.customer_asset_events(organization_id,asset_id,event_type,new_customer_id,old_status,new_status,summary,reason,details,actor_profile_id)
 VALUES(v_org,v_asset_id,'asset_registered',p_customer_id,NULL,'active','تم تسجيل أصل للعميل',btrim(p_reason),nullif(btrim(p_notes),''),v_actor);
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
 VALUES(v_org,v_actor,'customer_asset.created','customer_asset',v_asset_id,NULL,jsonb_build_object('customer_id',p_customer_id,'product_id',p_product_id,'source_order_id',p_source_order_id,'source_invoice_id',p_source_invoice_id,'status','active'));
 RETURN jsonb_build_object('asset_id',v_asset_id,'status','created');
END;$function$;
CREATE OR REPLACE FUNCTION public.update_customer_asset_details(
 p_asset_id uuid,p_asset_name text,p_reason text,p_manufacturer text DEFAULT NULL,p_model text DEFAULT NULL,p_serial_number text DEFAULT NULL,
 p_purchase_date date DEFAULT NULL,p_purchase_evidence_note text DEFAULT NULL,p_warranty_provider text DEFAULT NULL,p_warranty_reference text DEFAULT NULL,p_warranty_evidence_note text DEFAULT NULL,
 p_warranty_start_date date DEFAULT NULL,p_warranty_end_date date DEFAULT NULL,p_coverage_reference text DEFAULT NULL,p_coverage_start_date date DEFAULT NULL,p_coverage_end_date date DEFAULT NULL,p_notes text DEFAULT NULL,p_metadata jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id();v_org uuid:=public.current_organization_id();v_asset public.customer_assets%ROWTYPE;
BEGIN
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_customer_asset_can_manage()
 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer asset management permission is required';END IF;
 IF p_asset_id IS NULL OR p_asset_name IS NULL OR length(btrim(p_asset_name)) NOT BETWEEN 2 AND 180 OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 5 AND 1000
 OR (p_metadata IS NOT NULL AND(jsonb_typeof(p_metadata)<>'object' OR octet_length(p_metadata::text)>8000))
 OR (p_purchase_date IS NOT NULL AND nullif(btrim(coalesce(p_purchase_evidence_note,'')),'') IS NULL AND NOT EXISTS(SELECT 1 FROM public.customer_assets a WHERE a.id=p_asset_id AND a.organization_id=v_org AND(a.source_order_id IS NOT NULL OR a.source_invoice_id IS NOT NULL)))
 OR ((p_warranty_start_date IS NOT NULL OR p_warranty_end_date IS NOT NULL OR nullif(btrim(coalesce(p_warranty_provider,'')),'') IS NOT NULL OR nullif(btrim(coalesce(p_warranty_reference,'')),'') IS NOT NULL) AND nullif(btrim(coalesce(p_warranty_reference,'')),'') IS NULL AND nullif(btrim(coalesce(p_warranty_evidence_note,'')),'') IS NULL)
 OR ((p_coverage_start_date IS NOT NULL OR p_coverage_end_date IS NOT NULL) AND nullif(btrim(coalesce(p_coverage_reference,'')),'') IS NULL)
 OR (p_warranty_start_date IS NOT NULL AND p_warranty_end_date IS NOT NULL AND p_warranty_end_date<p_warranty_start_date)
 OR (p_coverage_start_date IS NOT NULL AND p_coverage_end_date IS NOT NULL AND p_coverage_end_date<p_coverage_start_date)
 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer asset details or evidence are invalid';END IF;
 SELECT a.* INTO v_asset FROM public.customer_assets a WHERE a.id=p_asset_id AND a.organization_id=v_org FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer asset is unavailable for the active organization';END IF;
 UPDATE public.customer_assets SET asset_name=btrim(p_asset_name),manufacturer=nullif(btrim(p_manufacturer),''),model=nullif(btrim(p_model),''),serial_number=nullif(btrim(p_serial_number),''),purchase_date=p_purchase_date,purchase_evidence_note=nullif(btrim(p_purchase_evidence_note),''),warranty_provider=nullif(btrim(p_warranty_provider),''),warranty_reference=nullif(btrim(p_warranty_reference),''),warranty_evidence_note=nullif(btrim(p_warranty_evidence_note),''),warranty_start_date=p_warranty_start_date,warranty_end_date=p_warranty_end_date,coverage_reference=nullif(btrim(p_coverage_reference),''),coverage_start_date=p_coverage_start_date,coverage_end_date=p_coverage_end_date,notes=nullif(btrim(p_notes),''),metadata=coalesce(p_metadata,'{}'::jsonb),updated_by=v_actor,updated_at=now()
 WHERE id=p_asset_id AND organization_id=v_org;
 INSERT INTO public.customer_asset_events(organization_id,asset_id,event_type,new_customer_id,old_status,new_status,summary,reason,details,metadata,actor_profile_id)
 VALUES(v_org,p_asset_id,'details_updated',v_asset.customer_id,v_asset.status,v_asset.status,'تم تحديث بيانات الأصل',btrim(p_reason),'حُفظت بيانات التغيير في سجل الأحداث.',jsonb_build_object('before',jsonb_build_object('asset_name',v_asset.asset_name,'model',v_asset.model,'serial_number',v_asset.serial_number,'purchase_date',v_asset.purchase_date,'warranty_reference',v_asset.warranty_reference,'warranty_start_date',v_asset.warranty_start_date,'warranty_end_date',v_asset.warranty_end_date),'after',jsonb_build_object('asset_name',btrim(p_asset_name),'model',nullif(btrim(p_model),''),'serial_number',nullif(btrim(p_serial_number),''),'purchase_date',p_purchase_date,'warranty_reference',nullif(btrim(p_warranty_reference),''),'warranty_start_date',p_warranty_start_date,'warranty_end_date',p_warranty_end_date)),v_actor);
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
 VALUES(v_org,v_actor,'customer_asset.details_updated','customer_asset',p_asset_id,jsonb_build_object('asset_name',v_asset.asset_name,'model',v_asset.model,'serial_number',v_asset.serial_number),jsonb_build_object('asset_name',btrim(p_asset_name),'model',nullif(btrim(p_model),''),'serial_number',nullif(btrim(p_serial_number),'')));
 RETURN jsonb_build_object('asset_id',p_asset_id,'status','updated');
END;$function$;
CREATE OR REPLACE FUNCTION public.transfer_customer_asset(p_asset_id uuid,p_new_customer_id uuid,p_reason text,p_reference text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id();v_org uuid:=public.current_organization_id();v_asset public.customer_assets%ROWTYPE;
BEGIN
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_customer_asset_can_manage() THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer asset ownership management permission is required';END IF;
 IF p_asset_id IS NULL OR p_new_customer_id IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 5 AND 1000 OR(p_reference IS NOT NULL AND length(btrim(p_reference))>160) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='asset transfer details are invalid';END IF;
 SELECT a.* INTO v_asset FROM public.customer_assets a WHERE a.id=p_asset_id AND a.organization_id=v_org FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer asset is unavailable for the active organization';END IF;
 IF v_asset.customer_id=p_new_customer_id THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='new owner must differ from current owner';END IF;
 PERFORM 1 FROM public.customers c WHERE c.id=p_new_customer_id AND c.organization_id=v_org FOR KEY SHARE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='new owner is outside the active organization';END IF;
 UPDATE public.customer_assets SET customer_id=p_new_customer_id,updated_by=v_actor,updated_at=now() WHERE id=p_asset_id AND organization_id=v_org;
 INSERT INTO public.customer_asset_events(organization_id,asset_id,event_type,previous_customer_id,new_customer_id,old_status,new_status,summary,reason,reference,actor_profile_id)
 VALUES(v_org,p_asset_id,'ownership_transferred',v_asset.customer_id,p_new_customer_id,v_asset.status,v_asset.status,'تم نقل ملكية الأصل بين عميلين',btrim(p_reason),nullif(btrim(p_reference),''),v_actor);
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
 VALUES(v_org,v_actor,'customer_asset.ownership_transferred','customer_asset',p_asset_id,jsonb_build_object('customer_id',v_asset.customer_id),jsonb_build_object('customer_id',p_new_customer_id,'reference',nullif(btrim(p_reference),'')));
 RETURN jsonb_build_object('asset_id',p_asset_id,'status','transferred','new_customer_id',p_new_customer_id);
END;$function$;
CREATE OR REPLACE FUNCTION public.record_customer_asset_event(p_asset_id uuid,p_event_type text,p_reason text,p_details text DEFAULT NULL,p_reference text DEFAULT NULL,p_new_status text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_actor uuid:=public.current_profile_id();v_org uuid:=public.current_organization_id();v_asset public.customer_assets%ROWTYPE;v_status text;v_summary text;
BEGIN
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.current_customer_asset_can_manage() THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer asset service management permission is required';END IF;
 IF p_asset_id IS NULL OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 5 AND 1000 OR(p_details IS NOT NULL AND length(btrim(p_details))>2000) OR(p_reference IS NOT NULL AND length(btrim(p_reference))>160) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='customer asset event details are invalid';END IF;
 CASE p_event_type
 WHEN 'maintenance_started' THEN v_status:='under_maintenance';v_summary:='بدء صيانة الأصل';
 WHEN 'repair_started' THEN v_status:='under_repair';v_summary:='بدء إصلاح الأصل';
 WHEN 'repair_completed' THEN v_status:='active';v_summary:='اكتمال إصلاح الأصل';
 WHEN 'warranty_claim' THEN v_status:=NULL;v_summary:='تسجيل مطالبة ضمان';
 WHEN 'replacement' THEN v_status:='replaced';v_summary:='تسجيل استبدال الأصل';
 WHEN 'retired' THEN v_status:='retired';v_summary:='إخراج الأصل من الخدمة';
 WHEN 'lost' THEN v_status:='lost';v_summary:='تسجيل فقد الأصل';
 WHEN 'returned' THEN v_status:='returned';v_summary:='تسجيل إرجاع الأصل';
 WHEN 'note_added' THEN v_status:=NULL;v_summary:='إضافة ملاحظة إلى سجل الأصل';
 WHEN 'status_changed' THEN IF p_new_status NOT IN('active','under_maintenance','under_repair','replaced','retired','lost','returned') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='new asset status is invalid';END IF;v_status:=p_new_status;v_summary:='تغيير حالة الأصل';
 ELSE RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported customer asset event type';
 END CASE;
 SELECT a.* INTO v_asset FROM public.customer_assets a WHERE a.id=p_asset_id AND a.organization_id=v_org FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='customer asset is unavailable for the active organization';END IF;
 IF v_status IS NOT NULL AND v_status=v_asset.status THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='new asset status must differ from the current status';END IF;
 UPDATE public.customer_assets SET status=coalesce(v_status,status),updated_by=v_actor,updated_at=now() WHERE id=p_asset_id AND organization_id=v_org;
 INSERT INTO public.customer_asset_events(organization_id,asset_id,event_type,new_customer_id,old_status,new_status,summary,reason,reference,details,actor_profile_id)
 VALUES(v_org,p_asset_id,p_event_type,v_asset.customer_id,v_asset.status,coalesce(v_status,v_asset.status),v_summary,btrim(p_reason),nullif(btrim(p_reference),''),nullif(btrim(p_details),''),v_actor);
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
 VALUES(v_org,v_actor,'customer_asset.'||p_event_type,'customer_asset',p_asset_id,jsonb_build_object('status',v_asset.status),jsonb_build_object('status',coalesce(v_status,v_asset.status),'reference',nullif(btrim(p_reference),'')));
 RETURN jsonb_build_object('asset_id',p_asset_id,'status',coalesce(v_status,v_asset.status),'event_type',p_event_type);
END;$function$;
REVOKE ALL ON FUNCTION public.create_customer_asset(uuid,text,text,uuid,uuid,uuid,text,text,text,date,text,text,text,text,date,date,text,date,date,text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.update_customer_asset_details(uuid,text,text,text,text,text,date,text,text,text,text,date,date,text,date,date,text,jsonb) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.transfer_customer_asset(uuid,uuid,text,text) FROM PUBLIC,anon;
REVOKE ALL ON FUNCTION public.record_customer_asset_event(uuid,text,text,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_asset(uuid,text,text,uuid,uuid,uuid,text,text,text,date,text,text,text,text,date,date,text,date,date,text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_customer_asset_details(uuid,text,text,text,text,text,date,text,text,text,text,date,date,text,date,date,text,jsonb) TO authenticated;
GRANT EXECUTE ON FUNCTION public.transfer_customer_asset(uuid,uuid,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_customer_asset_event(uuid,text,text,text,text,text) TO authenticated;

-- SOURCE: 20261109031915_customer_asset_history_tenant_visibility_and_status_guard.sql
ALTER TABLE public.customer_asset_events ADD CONSTRAINT customer_asset_status_change_guard
 CHECK(event_type<>'status_changed' OR(new_status IS NOT NULL AND new_status IS DISTINCT FROM old_status));
DROP POLICY customer_asset_events_scoped_read ON public.customer_asset_events;
CREATE POLICY customer_asset_events_scoped_read ON public.customer_asset_events FOR SELECT TO authenticated
 USING(organization_id=public.current_organization_id() AND (
  public.current_customer_asset_can_manage()
  OR new_customer_id=public.current_customer_id()
  OR previous_customer_id=public.current_customer_id()
  OR EXISTS(SELECT 1 FROM public.customer_assets a WHERE a.id=customer_asset_events.asset_id
    AND a.organization_id=customer_asset_events.organization_id AND a.customer_id=public.current_customer_id())
 ));

-- SOURCE: 20261110182928_admin_staged_catalog_customer_import.sql
create table if not exists public.admin_import_application_runs (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  snapshot_id uuid not null references public.onyx_snapshots(id) on delete restrict,
  import_kind text not null check (import_kind in ('products', 'customers')),
  idempotency_key text not null,
  created_by uuid references public.profiles(id) on delete set null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  constraint admin_import_application_runs_org_snapshot_kind_key
    unique (organization_id, snapshot_id, import_kind),
  constraint admin_import_application_runs_org_key_key
    unique (organization_id, idempotency_key)
);
GRANT ALL ON TABLE public."admin_import_application_runs" TO service_role;
alter table public.admin_import_application_runs enable row level security;
revoke all on table public.admin_import_application_runs from anon, authenticated;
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

  select r.* into v_prior
    from public.admin_import_application_runs r
   where r.organization_id = v_org
     and r.snapshot_id = p_snapshot_id
     and r.import_kind = p_import_kind
   for update;

  if found then
    if v_prior.idempotency_key is distinct from p_idempotency_key then
      raise exception using errcode = '22023', message = 'this snapshot was already applied; create a new snapshot version to retry';
    end if;
    return v_prior.result || pg_catalog.jsonb_build_object('idempotent_replay', true);
  end if;

  select s.* into v_snapshot
    from public.onyx_snapshots s
   where s.id = p_snapshot_id
     and s.organization_id = v_org
     and s.status = 'ready'
   for share;

  if not found or v_snapshot.data_quality_score < 75 then
    raise exception using errcode = '22023', message = 'only a ready Onyx snapshot with quality score 75 or higher can be applied';
  end if;

  select j.status into v_job_status
    from public.import_jobs j
   where j.id = v_snapshot.source_import_job_id
     and j.organization_id = v_org;

  if v_job_status not in ('completed', 'completed_with_warnings') then
    raise exception using errcode = '22023', message = 'source import job is not in an accepted terminal state';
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
      v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);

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

      v_base := case when coalesce(v_base_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then v_base_text::numeric else 0 end;
      v_vip := case when coalesce(v_vip_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then v_vip_text::numeric else 0 end;
      v_wholesale := case when coalesce(v_wholesale_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then v_wholesale_text::numeric else 0 end;
      v_retail := case when coalesce(v_retail_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then v_retail_text::numeric else 0 end;

      if not v_prices_complete then
        v_price_review := v_price_review + 1;
      end if;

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
revoke all on function public.apply_admin_import_snapshot(uuid, text, text) from public, anon;
grant execute on function public.apply_admin_import_snapshot(uuid, text, text) to authenticated;

-- SOURCE: 20261110183523_admin_import_snapshot_replay_safety.sql
create table if not exists public.admin_import_application_runs (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null references public.organizations(id) on delete cascade,
  snapshot_id uuid not null references public.onyx_snapshots(id) on delete restrict,
  import_kind text not null check (import_kind in ('products', 'customers')),
  idempotency_key text not null,
  created_by uuid references public.profiles(id) on delete set null,
  result jsonb not null,
  created_at timestamptz not null default clock_timestamp(),
  constraint admin_import_application_runs_org_snapshot_kind_key
    unique (organization_id, snapshot_id, import_kind),
  constraint admin_import_application_runs_org_key_key
    unique (organization_id, idempotency_key)
);
GRANT ALL ON TABLE public."admin_import_application_runs" TO service_role;
alter table public.admin_import_application_runs enable row level security;
revoke all on table public.admin_import_application_runs from anon, authenticated;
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

  select r.* into v_prior
    from public.admin_import_application_runs r
   where r.organization_id = v_org
     and r.snapshot_id = p_snapshot_id
     and r.import_kind = p_import_kind
   for update;

  if found then
    return v_prior.result || pg_catalog.jsonb_build_object('idempotent_replay', true);
  end if;

  select s.* into v_snapshot
    from public.onyx_snapshots s
   where s.id = p_snapshot_id
     and s.organization_id = v_org
     and s.status = 'ready'
   for share;

  if not found or coalesce(v_snapshot.data_quality_score, 0) < 75 then
    raise exception using errcode = '22023', message = 'only a ready Onyx snapshot with quality score 75 or higher can be applied';
  end if;

  select j.status into v_job_status
    from public.import_jobs j
   where j.id = v_snapshot.source_import_job_id
     and j.organization_id = v_org;

  if v_job_status is null or v_job_status not in ('completed', 'completed_with_warnings') then
    raise exception using errcode = '22023', message = 'source import job is not in an accepted terminal state';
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
    if v_row.status is null or v_row.status not in ('valid', 'warning') then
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
      v_seen_codes := pg_catalog.array_append(v_seen_codes, v_code);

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

      v_base := case when coalesce(v_base_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then v_base_text::numeric else 0 end;
      v_vip := case when coalesce(v_vip_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then v_vip_text::numeric else 0 end;
      v_wholesale := case when coalesce(v_wholesale_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then v_wholesale_text::numeric else 0 end;
      v_retail := case when coalesce(v_retail_text, '') ~ '^(0|[1-9][0-9]{0,11})([.][0-9]{1,2})?$' then v_retail_text::numeric else 0 end;
      v_prices_complete := v_prices_complete and v_base > 0 and v_vip > 0 and v_wholesale > 0 and v_retail > 0;

      if not v_prices_complete then
        v_price_review := v_price_review + 1;
      end if;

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
revoke all on function public.apply_admin_import_snapshot(uuid, text, text) from public, anon;
grant execute on function public.apply_admin_import_snapshot(uuid, text, text) to authenticated;
NOTIFY pgrst, 'reload schema';
-- Gallery reads for visitors use the public-safe catalog RPC, not private identity helpers in RLS.
DROP POLICY IF EXISTS product_media_public_read ON public.product_media;
DROP POLICY IF EXISTS product_media_authenticated_read ON public.product_media;
CREATE POLICY product_media_staff_scope_read ON public.product_media FOR SELECT TO authenticated
USING (public.is_staff() AND EXISTS (SELECT 1 FROM public.products p WHERE p.id=product_media.product_id AND p.organization_id=public.current_organization_id()));
-- The source locks identity helpers; public clients use the allowlisted SECURITY DEFINER projections.
DROP POLICY IF EXISTS public_storefront_scope_categories ON public.categories;
DROP POLICY IF EXISTS public_storefront_scope_inventory_balances ON public.inventory_balances;
DROP POLICY IF EXISTS public_storefront_scope_organizations ON public.organizations;
DROP POLICY IF EXISTS public_storefront_scope_product_media ON public.product_media;
DROP POLICY IF EXISTS public_storefront_scope_product_prices ON public.product_prices;
DROP POLICY IF EXISTS public_storefront_scope_products ON public.products;
DROP POLICY IF EXISTS public_storefront_scope_promotions ON public.promotions;
DROP POLICY IF EXISTS public_storefront_scope_warehouses ON public.warehouses;
