-- SOURCE: 20261022220000_company_invitation_expiry_persists_audit.sql
ALTER TABLE public.customer_company_invitations
  DROP CONSTRAINT IF EXISTS customer_company_invitations_token_hash_check;
ALTER TABLE public.customer_company_invitations
  ADD CONSTRAINT customer_company_invitations_token_hash_check
  CHECK (token_hash ~ '^([0-9a-f]{32}|[0-9a-f]{64})$');
CREATE OR REPLACE FUNCTION public.audit_customer_company_invitation_expiry()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
BEGIN
  IF OLD.status='pending' AND NEW.status='expired' THEN
    INSERT INTO public.audit_logs(
      organization_id,actor_id,action,entity_type,entity_id,new_value,created_at
    ) VALUES (
      NEW.organization_id,
      public.current_profile_id(),
      'customer_company_invitation.expired',
      'customer_company_invitation',
      NEW.id,
      pg_catalog.jsonb_build_object(
        'invited_email',NEW.invited_email,
        'member_role',NEW.member_role,
        'expires_at',NEW.expires_at,
        'status','expired'
      ),
      pg_catalog.now()
    );
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.audit_customer_company_invitation_expiry() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_company_invitation_expiry_audit ON public.customer_company_invitations;
CREATE TRIGGER customer_company_invitation_expiry_audit
AFTER UPDATE OF status ON public.customer_company_invitations
FOR EACH ROW
WHEN (OLD.status='pending' AND NEW.status='expired')
EXECUTE FUNCTION public.audit_customer_company_invitation_expiry();
CREATE OR REPLACE FUNCTION public.accept_customer_company_invitation(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_profile uuid:=public.current_profile_id();
  v_email text:=pg_catalog.lower(pg_catalog.btrim(coalesce(auth.jwt()->>'email','')));
  v_confirmed_email text;
  v_crypto_schema text;
  v_token_sha256 text;
  v_invitation public.customer_company_invitations%ROWTYPE;
  v_org uuid;
  v_roles text[];
  v_membership uuid;
  v_company text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT EXISTS(
    SELECT 1 FROM public.profiles p
     WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='يجب تسجيل الدخول بحساب نشط لقبول الدعوة';
  END IF;
  IF coalesce(p_token,'') !~ '^[0-9a-fA-F]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='رابط الدعوة غير صالح';
  END IF;
  -- Supabase installs pgcrypto outside public in some projects; resolve the actual extension schema.
  SELECT n.nspname INTO v_crypto_schema
    FROM pg_catalog.pg_extension e
    JOIN pg_catalog.pg_namespace n ON n.oid=e.extnamespace
   WHERE e.extname='pgcrypto';
  IF v_crypto_schema IS NULL
     OR pg_catalog.to_regprocedure(pg_catalog.format('%I.digest(text,text)',v_crypto_schema)) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000',MESSAGE='pgcrypto SHA-256 digest function is unavailable';
  END IF;
  EXECUTE pg_catalog.format(
    'SELECT pg_catalog.encode(%I.digest($1::text, ''sha256''), ''hex'')',
    v_crypto_schema
  ) INTO v_token_sha256 USING pg_catalog.lower(p_token);

  SELECT i.* INTO v_invitation
    FROM public.customer_company_invitations i
   WHERE i.token_hash IN (
     v_token_sha256,
     pg_catalog.md5(pg_catalog.lower(p_token))
   )
   FOR UPDATE;
  IF NOT FOUND OR v_invitation.status<>'pending' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='الدعوة غير موجودة أو استُخدمت أو أُلغيت';
  END IF;
  IF v_invitation.expires_at<=pg_catalog.now() THEN
    UPDATE public.customer_company_invitations
       SET status='expired',updated_at=pg_catalog.now()
     WHERE id=v_invitation.id AND status='pending';
    -- Returning (rather than raising) commits the status and audit trigger.
    -- The client converts this explicit result into a localized actionable error.
    RETURN pg_catalog.jsonb_build_object(
      'status','expired',
      'error','انتهت صلاحية الدعوة؛ اطلب رابطًا جديدًا'
    );
  END IF;
  -- Reject a mismatched claimed identity first for a clear denial; this claim never proves confirmation.
  IF v_email='' OR v_email<>v_invitation.invited_email THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='سجّل الدخول بالبريد الإلكتروني الذي استلم الدعوة';
  END IF;
  -- Read confirmation and the authoritative address from Auth; a JWT confirmation claim is not proof.
  SELECT pg_catalog.lower(pg_catalog.btrim(coalesce(u.email,'')))
    INTO v_confirmed_email
  FROM auth.users u
  WHERE u.id=auth.uid() AND u.email_confirmed_at IS NOT NULL;
  IF NOT FOUND OR v_confirmed_email='' THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='أكّد بريدك الإلكتروني قبل قبول الدعوة';
  END IF;
  IF v_confirmed_email<>v_invitation.invited_email THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='سجّل الدخول بالبريد الإلكتروني الذي استلم الدعوة';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS DISTINCT FROM v_invitation.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='حسابك لا ينتمي إلى نطاق المؤسسة المدعوة';
  END IF;
  SELECT pg_catalog.array_agg(r.role ORDER BY r.role) INTO v_roles
    FROM public.user_roles r WHERE r.profile_id=v_profile;
  IF NOT coalesce('customer'=ANY(v_roles),false)
     OR coalesce(v_roles,ARRAY[]::text[]) && ARRAY['admin','manager','staff','accountant']::text[] THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='الدعوة مخصصة لحساب عميل وليست حساب فريق تشغيل';
  END IF;
  IF EXISTS(SELECT 1 FROM public.customers c WHERE c.profile_id=v_profile) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='هذا الحساب مرتبط بالفعل بسجل عميل مستقل؛ يلزم ربطه يدويًا دون نقل تاريخه';
  END IF;
  IF EXISTS(SELECT 1 FROM public.customer_company_memberships m WHERE m.profile_id=v_profile AND m.status='active') THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='هذا الحساب مرتبط بالفعل بشركة أخرى';
  END IF;
  INSERT INTO public.customer_company_memberships(
    organization_id,customer_id,profile_id,member_role,status,invited_by,accepted_at,created_at,updated_at
  )
  VALUES(
    v_invitation.organization_id,v_invitation.customer_id,v_profile,v_invitation.member_role,
    'active',v_invitation.invited_by,pg_catalog.now(),pg_catalog.now(),pg_catalog.now()
  )
  ON CONFLICT(customer_id,profile_id) DO UPDATE
     SET member_role=EXCLUDED.member_role,status='active',invited_by=EXCLUDED.invited_by,
         accepted_at=pg_catalog.now(),updated_at=pg_catalog.now()
   WHERE public.customer_company_memberships.status='revoked'
  RETURNING id INTO v_membership;
  IF v_membership IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='تعذر تفعيل عضوية الشركة؛ تحقق من العضويات السابقة';
  END IF;
  UPDATE public.customer_company_invitations
     SET status='accepted',accepted_by=v_profile,accepted_at=pg_catalog.now(),updated_at=pg_catalog.now()
   WHERE id=v_invitation.id AND status='pending';
  SELECT c.business_name INTO v_company
    FROM public.customers c
   WHERE c.id=v_invitation.customer_id AND c.organization_id=v_invitation.organization_id;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value,created_at)
  VALUES(
    v_invitation.organization_id,v_profile,'customer_company_invitation.accepted',
    'customer_company_membership',v_membership,
    pg_catalog.jsonb_build_object('member_role',v_invitation.member_role),pg_catalog.now()
  );
  RETURN pg_catalog.jsonb_build_object(
    'membership_id',v_membership,'customer_id',v_invitation.customer_id,
    'company_name',v_company,'member_role',v_invitation.member_role,'status','active'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.accept_customer_company_invitation(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.accept_customer_company_invitation(text) TO authenticated;

-- SOURCE: 20261023010000_customer_statement_credit_memo_parity.sql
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
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated active customer required for account statement';
  END IF;

  SELECT c.id, c.organization_id INTO v_customer, v_org
    FROM public.customers c
   WHERE c.profile_id=v_profile
   ORDER BY c.created_at, c.id
   LIMIT 1;

  IF v_customer IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account is not linked to the active profile';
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
  'Returns the authenticated active customer own account statement with full-ledger invoice/payment/posted-credit balances and bounded, tenant-scoped details.';

-- SOURCE: 20261023090000_admin_customer_tier_command.sql
CREATE OR REPLACE FUNCTION public.set_admin_customer_tier(
  p_customer_id uuid, p_expected_tier text, p_tier text, p_reason text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_next_tier text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_tier, '')));
  v_expected_tier text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_expected_tier, '')));
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
       AND p.organization_id=v_org AND p.is_active=true)
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active admin or manager permission required to change customer tier';
  END IF;
  IF p_customer_id IS NULL OR v_next_tier NOT IN ('retail','wholesale','vip')
     OR pg_catalog.length(v_expected_tier)<1 OR pg_catalog.length(v_expected_tier)>32 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='tier must be one of retail, wholesale, or vip and expected tier is required';
  END IF;
  IF pg_catalog.length(v_reason)<3 OR pg_catalog.length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='reason must contain between 3 and 500 characters';
  END IF;
  SELECT c.* INTO v_customer FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='customer not found in current organization';
  END IF;
  IF pg_catalog.lower(pg_catalog.btrim(coalesce(v_customer.tier,''))) IS DISTINCT FROM v_expected_tier THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='customer tier changed since the directory loaded; reload before updating';
  END IF;
  IF v_customer.tier=v_next_tier THEN
    RETURN pg_catalog.jsonb_build_object('customer_id',v_customer.id,'previous_tier',v_customer.tier,'tier',v_next_tier,'changed',false);
  END IF;
  UPDATE public.customers SET tier=v_next_tier,updated_at=pg_catalog.now()
   WHERE id=v_customer.id AND organization_id=v_org;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'customer.tier_changed','customer',v_customer.id,
    pg_catalog.jsonb_build_object('tier',v_customer.tier),
    pg_catalog.jsonb_build_object('tier',v_next_tier,'reason',v_reason));
  RETURN pg_catalog.jsonb_build_object('customer_id',v_customer.id,'previous_tier',v_customer.tier,'tier',v_next_tier,'changed',true);
END
$function$;
REVOKE ALL ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) TO authenticated;
REVOKE UPDATE ON TABLE public.customers FROM PUBLIC, anon, authenticated;
GRANT UPDATE (status, approved_at) ON TABLE public.customers TO authenticated;
COMMENT ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) IS
  'Admin/manager-only tenant-scoped optimistic customer tier mutation with mandatory reason and before/after audit.';

-- SOURCE: 20261023100000_customer_lifecycle_command.sql
CREATE OR REPLACE FUNCTION public.set_admin_customer_status(
  p_customer_id uuid, p_expected_status text, p_status text, p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_expected_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_expected_status, '')));
  v_requested_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_status, '')));
  v_next_status text;
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
  v_restoring boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active=true
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active admin or manager permission required to change customer status';
  END IF;

  IF p_customer_id IS NULL
     OR v_expected_status NOT IN ('pending','approved','rejected','frozen','blocked','archived')
     OR v_requested_status NOT IN ('approved','rejected','frozen','blocked','archived','restore') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer status command';
  END IF;
  IF pg_catalog.length(v_reason)<3 OR pg_catalog.length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='reason must contain between 3 and 500 characters';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='customer not found in current organization';
  END IF;
  IF v_customer.status IS DISTINCT FROM v_expected_status THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='customer status changed since directory loaded; reload before updating';
  END IF;

  IF v_requested_status='restore' THEN
    IF v_customer.status <> 'archived' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only archived customers can be restored';
    END IF;
    SELECT l.old_value ->> 'status' INTO v_next_status
      FROM public.audit_logs l
     WHERE l.organization_id=v_org
       AND l.entity_type='customer'
       AND l.entity_id=p_customer_id
       AND l.action='customer.status_changed'
       AND l.new_value ->> 'status'='archived'
     ORDER BY l.created_at DESC
     LIMIT 1;
    IF v_next_status IS NULL OR v_next_status NOT IN ('pending','approved','rejected','frozen','blocked') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='previous customer status is unavailable; cannot restore safely';
    END IF;
    v_restoring := true;
  ELSE
    v_next_status := v_requested_status;
  END IF;

  IF NOT v_restoring AND NOT (
    (v_customer.status='pending' AND v_next_status IN ('approved','rejected','blocked','archived')) OR
    (v_customer.status='approved' AND v_next_status IN ('frozen','blocked','archived')) OR
    (v_customer.status='rejected' AND v_next_status IN ('approved','blocked','archived')) OR
    (v_customer.status='frozen' AND v_next_status IN ('approved','blocked','archived')) OR
    (v_customer.status='blocked' AND v_next_status IN ('approved','archived'))
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer status transition';
  END IF;

  UPDATE public.customers
     SET status=v_next_status,
         approved_at=CASE WHEN v_next_status='approved' THEN pg_catalog.now() ELSE approved_at END,
         updated_at=pg_catalog.now()
   WHERE id=v_customer.id AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(
    v_org, v_actor, 'customer.status_changed', 'customer', v_customer.id,
    pg_catalog.jsonb_build_object('status',v_customer.status),
    pg_catalog.jsonb_build_object('status',v_next_status,'reason',v_reason,'restored_from_archive',v_restoring)
  );

  RETURN pg_catalog.jsonb_build_object(
    'customer_id',v_customer.id,'previous_status',v_customer.status,'status',v_next_status,'changed',true
  );
END
$function$;
REVOKE ALL ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) TO authenticated;
REVOKE UPDATE ON TABLE public.customers FROM PUBLIC, anon, authenticated;
REVOKE UPDATE (status, approved_at) ON TABLE public.customers FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) IS
  'Tenant-scoped customer lifecycle transitions with server-side role checks, optimistic concurrency, mandatory reason and before/after audit. Archive restoration returns to the last non-archived status.';

-- SOURCE: 20261023110000_customer_lifecycle_restore_approval_timestamp.sql
CREATE OR REPLACE FUNCTION public.set_admin_customer_status(
  p_customer_id uuid, p_expected_status text, p_status text, p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_expected_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_expected_status, '')));
  v_requested_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_status, '')));
  v_next_status text;
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
  v_restoring boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active=true
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active admin or manager permission required to change customer status';
  END IF;

  IF p_customer_id IS NULL
     OR v_expected_status NOT IN ('pending','approved','rejected','frozen','blocked','archived')
     OR v_requested_status NOT IN ('approved','rejected','frozen','blocked','archived','restore') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer status command';
  END IF;
  IF pg_catalog.length(v_reason)<3 OR pg_catalog.length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='reason must contain between 3 and 500 characters';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='customer not found in current organization';
  END IF;
  IF v_customer.status IS DISTINCT FROM v_expected_status THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='customer status changed since directory loaded; reload before updating';
  END IF;

  IF v_requested_status='restore' THEN
    IF v_customer.status <> 'archived' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only archived customers can be restored';
    END IF;
    SELECT l.old_value ->> 'status' INTO v_next_status
      FROM public.audit_logs l
     WHERE l.organization_id=v_org
       AND l.entity_type='customer'
       AND l.entity_id=p_customer_id
       AND l.action='customer.status_changed'
       AND l.new_value ->> 'status'='archived'
     ORDER BY l.created_at DESC
     LIMIT 1;
    IF v_next_status IS NULL OR v_next_status NOT IN ('pending','approved','rejected','frozen','blocked') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='previous customer status is unavailable; cannot restore safely';
    END IF;
    v_restoring := true;
  ELSE
    v_next_status := v_requested_status;
  END IF;

  IF NOT v_restoring AND NOT (
    (v_customer.status='pending' AND v_next_status IN ('approved','rejected','blocked','archived')) OR
    (v_customer.status='approved' AND v_next_status IN ('frozen','blocked','archived')) OR
    (v_customer.status='rejected' AND v_next_status IN ('approved','blocked','archived')) OR
    (v_customer.status='frozen' AND v_next_status IN ('approved','blocked','archived')) OR
    (v_customer.status='blocked' AND v_next_status IN ('approved','archived'))
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer status transition';
  END IF;

  UPDATE public.customers
     SET status=v_next_status,
         approved_at=CASE WHEN v_next_status='approved' AND NOT v_restoring THEN pg_catalog.now() ELSE approved_at END,
         updated_at=pg_catalog.now()
   WHERE id=v_customer.id AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(
    v_org, v_actor, 'customer.status_changed', 'customer', v_customer.id,
    pg_catalog.jsonb_build_object('status',v_customer.status),
    pg_catalog.jsonb_build_object('status',v_next_status,'reason',v_reason,'restored_from_archive',v_restoring)
  );

  RETURN pg_catalog.jsonb_build_object(
    'customer_id',v_customer.id,'previous_status',v_customer.status,'status',v_next_status,'changed',true
  );
END
$function$;
REVOKE ALL ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) TO authenticated;
REVOKE UPDATE ON TABLE public.customers FROM PUBLIC, anon, authenticated;
REVOKE UPDATE (status, approved_at) ON TABLE public.customers FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) IS
  'Tenant-scoped customer lifecycle transitions with server-side role checks, optimistic concurrency, mandatory reason and before/after audit. Archive restoration returns to the last non-archived status.';

-- SOURCE: 20261023120000_customer_manager_role_scope.sql
CREATE OR REPLACE FUNCTION public.get_current_tenant_context()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_organization_id uuid;
  v_warehouse_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '28000', MESSAGE = 'Authentication required';
  END IF;

  SELECT p.id, p.organization_id
    INTO v_profile_id, v_organization_id
  FROM public.profiles AS p
  WHERE p.auth_user_id = auth.uid()
    AND p.is_active = true
  LIMIT 1;

  IF v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active profile is required';
  END IF;
  IF v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'The profile has no organization scope';
  END IF;

  -- This is a deterministic default for legacy screens, not a permission boundary.
  -- Every query is independently restricted by tenant-aware RLS below.
  SELECT w.id
    INTO v_warehouse_id
  FROM public.warehouses AS w
  WHERE w.organization_id = v_organization_id
    AND w.is_active = true
  ORDER BY w.created_at ASC, w.id ASC
  LIMIT 1;

  RETURN jsonb_build_object(
    'profile_id', v_profile_id,
    'organization_id', v_organization_id,
    'warehouse_id', v_warehouse_id,
    'is_staff', EXISTS (
      SELECT 1 FROM public.user_roles r
      WHERE r.profile_id = v_profile_id AND r.role IN ('admin','manager','staff')
    ),
    'can_manage_customers', EXISTS (
      SELECT 1 FROM public.user_roles r
      WHERE r.profile_id = v_profile_id AND r.role IN ('admin','manager','customer_manager')
    )
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_current_tenant_context() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_current_tenant_context() TO authenticated;
CREATE OR REPLACE FUNCTION public.set_organization_user_roles(
  p_profile_id uuid,
  p_roles text[]
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_target public.profiles%ROWTYPE;
  v_role text;
  v_old_roles jsonb;
  v_admin_count integer;
  v_unique_count integer;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_user_roles() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='admin role required to change organization user roles';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active admin organization is required';
  END IF;

  -- Serialize role changes within the tenant; avoids concurrent removal of the last admin.
  PERFORM 1 FROM public.organizations o WHERE o.id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='organization is unavailable'; END IF;

  IF p_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='profile id is required';
  END IF;
  IF p_roles IS NULL OR pg_catalog.cardinality(p_roles)<1 OR pg_catalog.cardinality(p_roles)>6 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='select at least one allowed role';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.unnest(p_roles) AS requested(role)
    WHERE requested.role NOT IN ('admin','manager','staff','accountant','customer','customer_manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='unsupported user role';
  END IF;

  SELECT count(DISTINCT requested.role)::integer INTO v_unique_count
    FROM pg_catalog.unnest(p_roles) AS requested(role);
  IF v_unique_count <> pg_catalog.cardinality(p_roles) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='duplicate user roles are not allowed';
  END IF;
  IF pg_catalog.cardinality(p_roles)>1 AND 'customer'=ANY(p_roles) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='customer role cannot be combined with staff roles';
  END IF;
  IF p_profile_id=v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='cannot change their own roles from this screen';
  END IF;

  SELECT p.* INTO v_target
    FROM public.profiles p
   WHERE p.id=p_profile_id
     AND p.organization_id=v_org
     AND p.is_active
     AND p.auth_user_id IS NOT NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='profile is outside the current organization or is inactive';
  END IF;

  SELECT coalesce(jsonb_agg(r.role ORDER BY r.role),'[]'::jsonb) INTO v_old_roles
    FROM public.user_roles r
   WHERE r.profile_id=v_target.id;

  IF EXISTS (
    SELECT 1 FROM public.user_roles r
     WHERE r.profile_id=v_target.id AND r.role='admin'
  ) AND NOT ('admin'=ANY(p_roles)) THEN
    SELECT count(DISTINCT p.id)::integer INTO v_admin_count
      FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id=p.id
     WHERE p.organization_id=v_org
       AND p.auth_user_id IS NOT NULL
       AND p.is_active
       AND r.role='admin';
    IF v_admin_count<=1 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='cannot remove last active administrator';
    END IF;
  END IF;

  DELETE FROM public.user_roles WHERE profile_id=v_target.id;
  FOREACH v_role IN ARRAY p_roles LOOP
    INSERT INTO public.user_roles(profile_id,role) VALUES(v_target.id,v_role);
  END LOOP;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'user.roles.changed','profile',v_target.id,
    jsonb_build_object('roles',v_old_roles),
    jsonb_build_object('roles',to_jsonb(p_roles)));

  RETURN jsonb_build_object('profile_id',v_target.id,'roles',to_jsonb(p_roles));
END;
$$;
REVOKE ALL ON FUNCTION public.set_organization_user_roles(uuid,text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_organization_user_roles(uuid,text[]) TO authenticated;
COMMENT ON FUNCTION public.set_organization_user_roles(uuid,text[]) IS
  'Admin-only tenant-scoped audited role assignment; supports customer_manager without combining customer with staff roles.';
CREATE OR REPLACE FUNCTION public.set_admin_customer_tier(
  p_customer_id uuid, p_expected_tier text, p_tier text, p_reason text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_next_tier text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_tier, '')));
  v_expected_tier text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_expected_tier, '')));
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
       AND p.organization_id=v_org AND p.is_active=true)
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','customer_manager')) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer-management permission required to change customer tier';
  END IF;
  IF p_customer_id IS NULL OR v_next_tier NOT IN ('retail','wholesale','vip')
     OR pg_catalog.length(v_expected_tier)<1 OR pg_catalog.length(v_expected_tier)>32 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='tier must be one of retail, wholesale, or vip and expected tier is required';
  END IF;
  IF pg_catalog.length(v_reason)<3 OR pg_catalog.length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='reason must contain between 3 and 500 characters';
  END IF;
  SELECT c.* INTO v_customer FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='customer not found in current organization';
  END IF;
  IF pg_catalog.lower(pg_catalog.btrim(coalesce(v_customer.tier,''))) IS DISTINCT FROM v_expected_tier THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='customer tier changed since the directory loaded; reload before updating';
  END IF;
  IF v_customer.tier=v_next_tier THEN
    RETURN pg_catalog.jsonb_build_object('customer_id',v_customer.id,'previous_tier',v_customer.tier,'tier',v_next_tier,'changed',false);
  END IF;
  UPDATE public.customers SET tier=v_next_tier,updated_at=pg_catalog.now()
   WHERE id=v_customer.id AND organization_id=v_org;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'customer.tier_changed','customer',v_customer.id,
    pg_catalog.jsonb_build_object('tier',v_customer.tier),
    pg_catalog.jsonb_build_object('tier',v_next_tier,'reason',v_reason));
  RETURN pg_catalog.jsonb_build_object('customer_id',v_customer.id,'previous_tier',v_customer.tier,'tier',v_next_tier,'changed',true);
END;
$function$;
REVOKE ALL ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) TO authenticated;
REVOKE UPDATE ON TABLE public.customers FROM PUBLIC, anon, authenticated;
GRANT UPDATE (status, approved_at) ON TABLE public.customers TO authenticated;
COMMENT ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) IS
  'Admin/manager/customer_manager-only tenant-scoped optimistic customer tier mutation with mandatory reason and before/after audit.';
CREATE OR REPLACE FUNCTION public.set_admin_customer_status(
  p_customer_id uuid, p_expected_status text, p_status text, p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_expected_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_expected_status, '')));
  v_requested_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_status, '')));
  v_next_status text;
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
  v_restoring boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active=true
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','customer_manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer-management permission required to change customer status';
  END IF;

  IF p_customer_id IS NULL
     OR v_expected_status NOT IN ('pending','approved','rejected','frozen','blocked','archived')
     OR v_requested_status NOT IN ('approved','rejected','frozen','blocked','archived','restore') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer status command';
  END IF;
  IF pg_catalog.length(v_reason)<3 OR pg_catalog.length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='reason must contain between 3 and 500 characters';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='customer not found in current organization';
  END IF;
  IF v_customer.status IS DISTINCT FROM v_expected_status THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='customer status changed since directory loaded; reload before updating';
  END IF;

  IF v_requested_status='restore' THEN
    IF v_customer.status <> 'archived' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only archived customers can be restored';
    END IF;
    SELECT l.old_value ->> 'status' INTO v_next_status
      FROM public.audit_logs l
     WHERE l.organization_id=v_org
       AND l.entity_type='customer'
       AND l.entity_id=p_customer_id
       AND l.action='customer.status_changed'
       AND l.new_value ->> 'status'='archived'
     ORDER BY l.created_at DESC
     LIMIT 1;
    IF v_next_status IS NULL OR v_next_status NOT IN ('pending','approved','rejected','frozen','blocked') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='previous customer status is unavailable; cannot restore safely';
    END IF;
    v_restoring := true;
  ELSE
    v_next_status := v_requested_status;
  END IF;

  IF NOT v_restoring AND NOT (
    (v_customer.status='pending' AND v_next_status IN ('approved','rejected','blocked','archived')) OR
    (v_customer.status='approved' AND v_next_status IN ('frozen','blocked','archived')) OR
    (v_customer.status='rejected' AND v_next_status IN ('approved','blocked','archived')) OR
    (v_customer.status='frozen' AND v_next_status IN ('approved','blocked','archived')) OR
    (v_customer.status='blocked' AND v_next_status IN ('approved','archived'))
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer status transition';
  END IF;

  UPDATE public.customers
     SET status=v_next_status,
         approved_at=CASE WHEN v_next_status='approved' AND NOT v_restoring THEN pg_catalog.now() ELSE approved_at END,
         updated_at=pg_catalog.now()
   WHERE id=v_customer.id AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(
    v_org, v_actor, 'customer.status_changed', 'customer', v_customer.id,
    pg_catalog.jsonb_build_object('status',v_customer.status),
    pg_catalog.jsonb_build_object('status',v_next_status,'reason',v_reason,'restored_from_archive',v_restoring)
  );

  RETURN pg_catalog.jsonb_build_object(
    'customer_id',v_customer.id,'previous_status',v_customer.status,'status',v_next_status,'changed',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) TO authenticated;
REVOKE UPDATE ON TABLE public.customers FROM PUBLIC, anon, authenticated;
REVOKE UPDATE (status, approved_at) ON TABLE public.customers FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) IS
  'Tenant-scoped customer lifecycle transitions with admin/manager/customer_manager role checks, optimistic concurrency, mandatory reason and before/after audit.';
CREATE OR REPLACE FUNCTION public.fetch_customer_manager_directory(
  p_search text DEFAULT '',
  p_page integer DEFAULT 1,
  p_page_size integer DEFAULT 25
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_search text := pg_catalog.left(pg_catalog.btrim(coalesce(p_search,'')),254);
  v_page integer := p_page;
  v_page_size integer := p_page_size;
  v_total bigint;
  v_page_count integer;
  v_rows jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
       WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=v_org AND p.is_active
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
       WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','customer_manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer-management permission required';
  END IF;

  IF v_page IS NULL OR v_page < 1 OR v_page_size IS NULL OR v_page_size < 1 OR v_page_size > 100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer directory page';
  END IF;

  SELECT pg_catalog.count(*) INTO v_total
  FROM public.customers c
  WHERE c.organization_id=v_org
    AND (v_search='' OR
      pg_catalog.strpos(pg_catalog.lower(coalesce(c.business_name,'')),pg_catalog.lower(v_search))>0 OR
      pg_catalog.strpos(pg_catalog.lower(coalesce(c.contact_name,'')),pg_catalog.lower(v_search))>0 OR
      pg_catalog.strpos(pg_catalog.lower(coalesce(c.phone,'')),pg_catalog.lower(v_search))>0 OR
      pg_catalog.strpos(pg_catalog.lower(coalesce(c.email,'')),pg_catalog.lower(v_search))>0 OR
      pg_catalog.strpos(pg_catalog.lower(coalesce(c.customer_code,'')),pg_catalog.lower(v_search))>0);

  v_page_count := GREATEST(1,pg_catalog.ceil(v_total::numeric/v_page_size)::integer);
  v_page := LEAST(v_page,v_page_count);

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', c.id,
        'business_name', c.business_name,
        'contact_name', c.contact_name,
        'phone', c.phone,
        'email', c.email,
        'customer_code', c.customer_code,
        'tier', c.tier,
        'status', c.status,
        'created_at', c.created_at
      ) ORDER BY c.created_at DESC,c.id DESC
    ),
    '[]'::jsonb
  ) INTO v_rows
  FROM (
    SELECT c.id,c.business_name,c.contact_name,c.phone,c.email,c.customer_code,c.tier,c.status,c.created_at
    FROM public.customers c
    WHERE c.organization_id=v_org
      AND (v_search='' OR
        pg_catalog.strpos(pg_catalog.lower(coalesce(c.business_name,'')),pg_catalog.lower(v_search))>0 OR
        pg_catalog.strpos(pg_catalog.lower(coalesce(c.contact_name,'')),pg_catalog.lower(v_search))>0 OR
        pg_catalog.strpos(pg_catalog.lower(coalesce(c.phone,'')),pg_catalog.lower(v_search))>0 OR
        pg_catalog.strpos(pg_catalog.lower(coalesce(c.email,'')),pg_catalog.lower(v_search))>0 OR
        pg_catalog.strpos(pg_catalog.lower(coalesce(c.customer_code,'')),pg_catalog.lower(v_search))>0)
    ORDER BY c.created_at DESC,c.id DESC
    LIMIT v_page_size OFFSET ((v_page-1)*v_page_size)
  ) c;

  RETURN pg_catalog.jsonb_build_object(
    'rows',v_rows,'total_count',v_total,'page',v_page,'page_size',v_page_size
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_customer_manager_directory(text,integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_customer_manager_directory(text,integer,integer) TO authenticated;
COMMENT ON FUNCTION public.fetch_customer_manager_directory(text,integer,integer) IS
  'Tenant-scoped customer directory for customer managers; only non-financial fields are returned and direct customer table RLS is unchanged.';

-- SOURCE: 20261023130000_customer_manager_activation_permissions.sql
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
REVOKE ALL ON FUNCTION public.create_customer_activation_invitation(uuid,text,integer) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_activation_invitation(uuid,text,integer) TO authenticated;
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
REVOKE ALL ON FUNCTION public.list_customer_activation_invitations(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_customer_activation_invitations(uuid) TO authenticated;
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
REVOKE ALL ON FUNCTION public.revoke_customer_activation_invitation(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.revoke_customer_activation_invitation(uuid) TO authenticated;
COMMENT ON FUNCTION public.create_customer_activation_invitation(uuid,text,integer) IS
  'Creates a single-use customer activation link for admin, manager, staff, or customer_manager within the active tenant; only the SHA-256 token hash is stored.';
COMMENT ON FUNCTION public.list_customer_activation_invitations(uuid) IS
  'Lists activation invitation metadata for authorized customer-management roles within the active tenant.';
COMMENT ON FUNCTION public.revoke_customer_activation_invitation(uuid) IS
  'Revokes a pending activation link for authorized customer-management roles within the active tenant.';

-- SOURCE: 20261023140000_customer_financial_row_read_boundary.sql
DROP POLICY IF EXISTS "public_read_customers" ON public.customers;

-- SOURCE: 20261023140100_customer_manager_customer_read_boundary.sql
ALTER TABLE public.customers ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS customer_base_read_boundary ON public.customers;
CREATE POLICY customer_base_read_boundary
  ON public.customers
  AS RESTRICTIVE
  FOR SELECT
  TO authenticated
  USING (
    public.is_staff()
    OR (
      NOT EXISTS (
        SELECT 1
        FROM public.user_roles AS customer_manager_role
        WHERE customer_manager_role.profile_id = public.current_profile_id()
          AND customer_manager_role.role = 'customer_manager'
      )
      AND (
        profile_id = public.current_profile_id()
        OR id = public.current_customer_id()
      )
    )
  );
COMMENT ON POLICY customer_base_read_boundary ON public.customers IS
  'Restricts base-table reads to authorized staff and a linked customer reading their own record; customer_manager reads the non-financial directory only through fetch_customer_manager_directory().';

-- SOURCE: 20261023150000_central_session_management.sql
DO $preflight$
BEGIN
  IF to_regclass('auth.sessions') IS NULL THEN
    RAISE EXCEPTION 'Supabase Auth auth.sessions is required for central session management';
  END IF;
  IF EXISTS (
    SELECT required.column_name
    FROM (VALUES
      ('id'), ('user_id'), ('created_at'), ('updated_at'), ('refreshed_at'),
      ('not_after'), ('user_agent'), ('ip')
    ) AS required(column_name)
    WHERE NOT EXISTS (
      SELECT 1 FROM information_schema.columns c
      WHERE c.table_schema='auth' AND c.table_name='sessions'
        AND c.column_name=required.column_name
    )
  ) THEN
    RAISE EXCEPTION 'Supabase Auth auth.sessions is missing required session inventory columns';
  END IF;
END
$preflight$;
CREATE OR REPLACE FUNCTION public.current_auth_session_id()
RETURNS uuid
LANGUAGE sql
STABLE
SET search_path = ''
AS $function$
  SELECT CASE
    WHEN coalesce(auth.jwt()->>'session_id','') ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
    THEN (auth.jwt()->>'session_id')::uuid
    ELSE NULL::uuid
  END
$function$;
REVOKE ALL ON FUNCTION public.current_auth_session_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_auth_session_id() TO authenticated;
CREATE OR REPLACE FUNCTION public.current_profile_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT p.id
  FROM public.profiles AS p
  WHERE p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND public.current_auth_session_id() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM auth.sessions AS s
      WHERE s.id = public.current_auth_session_id()
        AND s.user_id = auth.uid()
        AND (s.not_after IS NULL OR s.not_after > pg_catalog.now())
    )
  LIMIT 1
$function$;
REVOKE ALL ON FUNCTION public.current_profile_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_profile_id() TO authenticated;
CREATE OR REPLACE FUNCTION public.can_manage_finance()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1
    FROM public.profiles AS p
    JOIN public.user_roles AS r ON r.profile_id=p.id
    WHERE p.id=public.current_profile_id()
      AND p.auth_user_id=auth.uid()
      AND p.is_active=true
      AND r.role IN ('admin','manager','accountant')
  )
$function$;
REVOKE ALL ON FUNCTION public.can_manage_finance() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_finance() TO authenticated;
CREATE OR REPLACE FUNCTION public.can_manage_user_roles()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1
    FROM public.profiles AS p
    JOIN public.user_roles AS r ON r.profile_id=p.id
    WHERE p.id=public.current_profile_id()
      AND p.auth_user_id=auth.uid()
      AND p.is_active=true
      AND p.organization_id IS NOT NULL
      AND r.role='admin'
  )
$function$;
REVOKE ALL ON FUNCTION public.can_manage_user_roles() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_user_roles() TO authenticated;
CREATE OR REPLACE FUNCTION public.current_organization_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT p.organization_id
  FROM public.profiles AS p
  WHERE p.id = public.current_profile_id()
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id IS NOT NULL
  LIMIT 1
$function$;
REVOKE ALL ON FUNCTION public.current_organization_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_organization_id() TO authenticated;
CREATE OR REPLACE FUNCTION public.get_current_tenant_context()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_organization_id uuid;
  v_warehouse_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='28000', MESSAGE='Authentication required';
  END IF;

  SELECT p.organization_id INTO v_organization_id
  FROM public.profiles AS p
  WHERE p.id=v_profile_id
    AND p.auth_user_id=auth.uid()
    AND p.is_active=true
  LIMIT 1;

  IF v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='An active profile and non-revoked session are required';
  END IF;
  IF v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='The profile has no organization scope';
  END IF;

  SELECT w.id INTO v_warehouse_id
  FROM public.warehouses AS w
  WHERE w.organization_id=v_organization_id AND w.is_active=true
  ORDER BY w.created_at ASC, w.id ASC
  LIMIT 1;

  RETURN jsonb_build_object(
    'profile_id',v_profile_id,
    'organization_id',v_organization_id,
    'warehouse_id',v_warehouse_id,
    'is_staff', EXISTS (
      SELECT 1 FROM public.user_roles AS r
      WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','staff')
    ),
    'can_manage_customers', EXISTS (
      SELECT 1 FROM public.user_roles AS r
      WHERE r.profile_id=v_profile_id AND r.role IN ('admin','manager','customer_manager')
    )
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_current_tenant_context() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_current_tenant_context() TO authenticated;
CREATE OR REPLACE FUNCTION public.list_organization_sessions(p_limit integer DEFAULT 100)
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
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active organization administrator required to list sessions';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 200 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='session list limit must be between 1 and 200';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles AS p
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active administrator organization is required';
  END IF;

  SELECT coalesce(
    jsonb_agg(session_row ORDER BY activity_at DESC NULLS LAST, created_at DESC NULLS LAST),
    '[]'::jsonb
  )
  INTO v_sessions
  FROM (
    SELECT
      coalesce(s.refreshed_at,s.updated_at,s.created_at) AS activity_at,
      s.created_at,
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
    ORDER BY s.updated_at DESC NULLS LAST, s.created_at DESC NULLS LAST
    LIMIT p_limit
  ) AS scoped_sessions;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  )
  VALUES (
    v_org,v_actor,'auth.sessions.viewed','auth_session_collection',NULL,NULL,
    jsonb_build_object('session_count',jsonb_array_length(v_sessions),'limit',p_limit)
  );

  RETURN v_sessions;
END
$function$;
REVOKE ALL ON FUNCTION public.list_organization_sessions(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_organization_sessions(integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.revoke_organization_session(p_session_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$BEGIN RAISE EXCEPTION USING ERRCODE='0A000', MESSAGE='Session revocation requires the application auth service'; END;$function$;
REVOKE ALL ON FUNCTION public.revoke_organization_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revoke_organization_session(uuid) TO authenticated;

-- SOURCE: 20261023170000_revoke_other_auth_sessions.sql
CREATE OR REPLACE FUNCTION public.revoke_other_auth_sessions()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$BEGIN RAISE EXCEPTION USING ERRCODE='0A000', MESSAGE='Session revocation requires the application auth service'; END;$function$;
REVOKE ALL ON FUNCTION public.revoke_other_auth_sessions() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.revoke_other_auth_sessions() TO authenticated;

-- SOURCE: 20261023180000_staff_receivables_aging_credit_memo_parity.sql
CREATE OR REPLACE FUNCTION public.fetch_staff_receivables_aging(
  p_limit integer DEFAULT 200,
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
  v_as_of_utc date := (pg_catalog.now() AT TIME ZONE 'UTC')::date;
  v_total_open bigint := 0;
  v_summary jsonb := '[]'::jsonb;
  v_items jsonb := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required';
  END IF;

  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization is required';
  END IF;

  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 500
     OR p_offset IS NULL OR p_offset < 0 OR p_offset > 10000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='limit must be 1-500 and offset must be between 0 and 10000000';
  END IF;

  -- A published credit that cannot be reconciled to its invoice/currency is not silently omitted.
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
      MESSAGE='posted credit memo source or currency does not reconcile to the receivables invoice';
  END IF;

  WITH payments_by_invoice AS (
    SELECT cp.invoice_id, pg_catalog.sum(cp.amount)::numeric(15,2) AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id=v_org
     GROUP BY cp.invoice_id
  ),
  credits_by_invoice AS (
    SELECT cm.invoice_id, pg_catalog.sum(cm.total_amount)::numeric(15,2) AS credited_amount
      FROM public.customer_return_credit_memos cm
      JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
       AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org
       AND cm.status='posted'
       AND cm.currency=ci.currency
     GROUP BY cm.invoice_id
  ),
  invoice_balances AS (
    SELECT
      ci.id,
      ci.invoice_number,
      ci.customer_id,
      COALESCE(
        NULLIF(pg_catalog.btrim(c.business_name), ''),
        NULLIF(pg_catalog.btrim(c.contact_name), ''),
        ci.customer_id::text
      ) AS customer_name,
      ci.issued_at,
      ci.due_at,
      COALESCE(NULLIF(pg_catalog.upper(pg_catalog.btrim(ci.currency)), ''), 'UNSPECIFIED') AS currency,
      ci.total_amount::numeric(15,2) AS total_amount,
      COALESCE(pbi.paid_amount, 0)::numeric(15,2) AS paid_amount,
      COALESCE(cbi.credited_amount, 0)::numeric(15,2) AS credit_memo_amount,
      GREATEST(ci.total_amount - COALESCE(pbi.paid_amount, 0) - COALESCE(cbi.credited_amount, 0), 0)::numeric(15,2) AS outstanding_amount,
      CASE WHEN ci.due_at IS NULL THEN NULL
           ELSE (ci.due_at AT TIME ZONE 'UTC')::date
      END AS due_date_utc
    FROM public.customer_invoices ci
    LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id=ci.id
    LEFT JOIN credits_by_invoice cbi ON cbi.invoice_id=ci.id
    LEFT JOIN public.customers c
      ON c.id=ci.customer_id AND c.organization_id=ci.organization_id
    WHERE ci.organization_id=v_org
      AND ci.status <> 'void'
  ),
  aged AS (
    SELECT
      ib.*,
      CASE WHEN ib.due_date_utc IS NULL THEN NULL
           WHEN ib.due_date_utc < v_as_of_utc THEN v_as_of_utc - ib.due_date_utc
           ELSE 0
      END AS days_overdue
    FROM invoice_balances ib
  ),
  bucketed AS (
    SELECT
      a.*,
      CASE
        WHEN a.due_date_utc IS NULL THEN 'unknown_due_date'
        WHEN a.days_overdue=0 THEN 'current'
        WHEN a.days_overdue <= 30 THEN 'days_1_30'
        WHEN a.days_overdue <= 60 THEN 'days_31_60'
        WHEN a.days_overdue <= 90 THEN 'days_61_90'
        ELSE 'over_90'
      END AS aging_bucket
    FROM aged a
    WHERE a.outstanding_amount > 0
  ),
  summary_by_currency AS (
    SELECT
      b.currency,
      pg_catalog.count(*)::integer AS open_invoice_count,
      pg_catalog.count(*) FILTER (WHERE b.aging_bucket NOT IN ('current','unknown_due_date'))::integer AS overdue_invoice_count,
      pg_catalog.count(*) FILTER (WHERE b.aging_bucket='unknown_due_date')::integer AS unknown_due_date_count,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.aging_bucket='current'),0)::numeric(15,2) AS current_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.aging_bucket='days_1_30'),0)::numeric(15,2) AS days_1_30_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.aging_bucket='days_31_60'),0)::numeric(15,2) AS days_31_60_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.aging_bucket='days_61_90'),0)::numeric(15,2) AS days_61_90_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.aging_bucket='over_90'),0)::numeric(15,2) AS over_90_amount,
      COALESCE(pg_catalog.sum(b.outstanding_amount) FILTER (WHERE b.aging_bucket='unknown_due_date'),0)::numeric(15,2) AS unknown_due_date_amount,
      pg_catalog.sum(b.outstanding_amount)::numeric(15,2) AS total_outstanding_amount
    FROM bucketed b
    GROUP BY b.currency
  ),
  page_items AS (
    SELECT * FROM bucketed
    ORDER BY days_overdue DESC NULLS LAST, due_at ASC NULLS LAST, issued_at ASC, id
    LIMIT p_limit OFFSET p_offset
  )
  SELECT
    (SELECT pg_catalog.count(*) FROM bucketed),
    (SELECT COALESCE(
      pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'currency',s.currency,
        'open_invoice_count',s.open_invoice_count,
        'overdue_invoice_count',s.overdue_invoice_count,
        'unknown_due_date_count',s.unknown_due_date_count,
        'current_amount',s.current_amount,
        'days_1_30_amount',s.days_1_30_amount,
        'days_31_60_amount',s.days_31_60_amount,
        'days_61_90_amount',s.days_61_90_amount,
        'over_90_amount',s.over_90_amount,
        'unknown_due_date_amount',s.unknown_due_date_amount,
        'total_outstanding_amount',s.total_outstanding_amount
      ) ORDER BY s.currency),
      '[]'::jsonb
    ) FROM summary_by_currency s),
    (SELECT COALESCE(
      pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id',p.id,
        'invoice_number',p.invoice_number,
        'customer_id',p.customer_id,
        'customer_name',p.customer_name,
        'issued_at',p.issued_at,
        'due_at',p.due_at,
        'currency',p.currency,
        'total_amount',p.total_amount,
        'paid_amount',p.paid_amount,
        'credit_memo_amount',p.credit_memo_amount,
        'outstanding_amount',p.outstanding_amount,
        'days_overdue',p.days_overdue,
        'aging_bucket',p.aging_bucket
      ) ORDER BY p.days_overdue DESC NULLS LAST, p.due_at ASC NULLS LAST, p.issued_at ASC, p.id),
      '[]'::jsonb
    ) FROM page_items p)
  INTO v_total_open, v_summary, v_items;

  RETURN pg_catalog.jsonb_build_object(
    'as_of_utc', v_as_of_utc,
    'limit', p_limit,
    'offset', p_offset,
    'total_open_invoices', v_total_open,
    'has_more', p_offset + pg_catalog.jsonb_array_length(v_items) < v_total_open,
    'summary', v_summary,
    'items', v_items
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.fetch_staff_receivables_aging(integer,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_receivables_aging(integer,integer) TO authenticated;

-- SOURCE: 20261023190000_customer_activation_pgcrypto_schema.sql
CREATE OR REPLACE FUNCTION public.customer_activation_invitation_random_token()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_crypto_schema text;
  v_token text;
BEGIN
  SELECT n.nspname INTO v_crypto_schema
  FROM pg_catalog.pg_extension e
  JOIN pg_catalog.pg_namespace n ON n.oid=e.extnamespace
  WHERE e.extname='pgcrypto';

  IF v_crypto_schema IS NULL
     OR pg_catalog.to_regprocedure(pg_catalog.format('%I.gen_random_bytes(integer)',v_crypto_schema)) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='pgcrypto secure random token function is unavailable';
  END IF;

  EXECUTE pg_catalog.format(
    'SELECT pg_catalog.encode(%I.gen_random_bytes(32), ''hex'')',
    v_crypto_schema
  ) INTO v_token;
  RETURN v_token;
END;
$function$;
REVOKE ALL ON FUNCTION public.customer_activation_invitation_random_token() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.customer_activation_invitation_sha256(p_token text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_crypto_schema text;
  v_hash text;
BEGIN
  IF p_token IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invitation token is required';
  END IF;

  SELECT n.nspname INTO v_crypto_schema
  FROM pg_catalog.pg_extension e
  JOIN pg_catalog.pg_namespace n ON n.oid=e.extnamespace
  WHERE e.extname='pgcrypto';

  IF v_crypto_schema IS NULL
     OR pg_catalog.to_regprocedure(pg_catalog.format('%I.digest(text,text)',v_crypto_schema)) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='pgcrypto SHA-256 digest function is unavailable';
  END IF;

  EXECUTE pg_catalog.format(
    'SELECT pg_catalog.encode(%I.digest($1::text, ''sha256''), ''hex'')',
    v_crypto_schema
  ) INTO v_hash USING p_token;
  RETURN v_hash;
END;
$function$;
REVOKE ALL ON FUNCTION public.customer_activation_invitation_sha256(text) FROM PUBLIC,anon,authenticated;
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
  WHERE i.token_hash=public.customer_activation_invitation_sha256(pg_catalog.lower(pg_catalog.btrim(p_token)))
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
REVOKE ALL ON FUNCTION public.accept_customer_activation_invitation(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.accept_customer_activation_invitation(text) TO authenticated;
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

  -- Supersede prior pending links; their raw tokens are never stored.
  UPDATE public.customer_activation_invitations
  SET status='revoked', revoked_at=pg_catalog.now(), updated_at=pg_catalog.now()
  WHERE customer_id=v_customer.id AND organization_id=v_org_id AND status='pending';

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

-- SOURCE: 20261023200000_accounting_general_journal_reversal.sql
CREATE TABLE public.accounting_journal_reversals (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  original_journal_entry_id uuid NOT NULL,
  reversal_journal_entry_id uuid NOT NULL,
  reason text NOT NULL CHECK (char_length(btrim(reason)) BETWEEN 5 AND 500),
  idempotency_key uuid NOT NULL,
  payload_fingerprint text NOT NULL CHECK (payload_fingerprint ~ '^[0-9a-f]{32}$'),
  created_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, original_journal_entry_id),
  UNIQUE (organization_id, reversal_journal_entry_id),
  UNIQUE (organization_id, idempotency_key),
  CHECK (original_journal_entry_id <> reversal_journal_entry_id),
  FOREIGN KEY (organization_id, original_journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id, id) ON DELETE RESTRICT,
  FOREIGN KEY (organization_id, reversal_journal_entry_id)
    REFERENCES public.accounting_journal_entries(organization_id, id) ON DELETE RESTRICT
);
GRANT ALL ON TABLE public."accounting_journal_reversals" TO service_role;
ALTER TABLE public.accounting_journal_reversals ENABLE ROW LEVEL SECURITY;
CREATE POLICY accounting_journal_reversals_finance_read_same_org
  ON public.accounting_journal_reversals FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id = public.current_profile_id()
         AND p.auth_user_id = auth.uid()
         AND p.is_active = true
    )
  );
REVOKE ALL ON public.accounting_journal_reversals FROM PUBLIC, anon, authenticated;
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
     OR NOT public.operational_tasks_can_manage() THEN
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
REVOKE ALL ON FUNCTION public.reverse_general_journal_entry(uuid, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reverse_general_journal_entry(uuid, text, uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.accounting_validate_general_journal_reversal_post()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_link public.accounting_journal_reversals%ROWTYPE;
  v_original public.accounting_journal_entries%ROWTYPE;
  v_original_count integer;
  v_reversal_count integer;
BEGIN
  IF OLD.status IS DISTINCT FROM 'draft' OR NEW.status IS DISTINCT FROM 'posted' THEN
    RETURN NEW;
  END IF;

  SELECT r.* INTO v_link
    FROM public.accounting_journal_reversals r
   WHERE r.organization_id = NEW.organization_id
     AND r.reversal_journal_entry_id = NEW.id;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;

  SELECT e.* INTO v_original
    FROM public.accounting_journal_entries e
   WHERE e.organization_id = NEW.organization_id
     AND e.id = v_link.original_journal_entry_id
   FOR UPDATE;
  IF NOT FOUND OR v_original.status <> 'posted'
     OR v_original.source_type NOT IN ('manual', 'adjustment')
     OR NEW.source_type <> 'adjustment'
     OR NEW.source_reference IS DISTINCT FROM v_original.id::text THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'reversal can post only while its original manual/adjustment journal remains posted and linked';
  END IF;

  SELECT pg_catalog.count(*)::integer INTO v_original_count
    FROM public.accounting_journal_lines l
   WHERE l.organization_id = NEW.organization_id
     AND l.journal_entry_id = v_original.id;
  SELECT pg_catalog.count(*)::integer INTO v_reversal_count
    FROM public.accounting_journal_lines l
   WHERE l.organization_id = NEW.organization_id
     AND l.journal_entry_id = NEW.id;
  IF v_original_count < 2 OR v_original_count <> v_reversal_count THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'reversal lines must exactly mirror the original journal line count';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM public.accounting_journal_lines o
      LEFT JOIN public.accounting_journal_lines r
        ON r.organization_id = o.organization_id
       AND r.journal_entry_id = NEW.id
       AND r.line_number = o.line_number
     WHERE o.organization_id = NEW.organization_id
       AND o.journal_entry_id = v_original.id
       AND (r.line_number IS NULL OR r.account_id IS DISTINCT FROM o.account_id
         OR r.debit IS DISTINCT FROM o.credit OR r.credit IS DISTINCT FROM o.debit)
  ) OR EXISTS (
    SELECT 1
      FROM public.accounting_journal_lines r
      LEFT JOIN public.accounting_journal_lines o
        ON o.organization_id = r.organization_id
       AND o.journal_entry_id = v_original.id
       AND o.line_number = r.line_number
     WHERE r.organization_id = NEW.organization_id
       AND r.journal_entry_id = NEW.id
       AND o.line_number IS NULL
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'reversal lines must exactly mirror the original journal accounts and debit/credit sides';
  END IF;

  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.accounting_validate_general_journal_reversal_post() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER accounting_general_journal_reversal_post_guard
BEFORE UPDATE OF status ON public.accounting_journal_entries
FOR EACH ROW
WHEN (OLD.status = 'draft' AND NEW.status = 'posted')
EXECUTE FUNCTION public.accounting_validate_general_journal_reversal_post();
CREATE OR REPLACE FUNCTION public.fetch_general_journal_reversal_links(
  p_entry_ids uuid[]
) RETURNS TABLE(original_journal_entry_id uuid, reversal_journal_entry_id uuid)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'finance permission required';
  END IF;
  IF p_entry_ids IS NULL OR pg_catalog.cardinality(p_entry_ids) NOT BETWEEN 1 AND 100
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(p_entry_ids) AS requested(id) WHERE requested.id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'between 1 and 100 journal entry ids are required';
  END IF;
  RETURN QUERY
    SELECT r.original_journal_entry_id, r.reversal_journal_entry_id
      FROM public.accounting_journal_reversals r
     WHERE r.organization_id = v_org
       AND (r.original_journal_entry_id = ANY(p_entry_ids)
         OR r.reversal_journal_entry_id = ANY(p_entry_ids));
END;
$$;
REVOKE ALL ON FUNCTION public.fetch_general_journal_reversal_links(uuid[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_general_journal_reversal_links(uuid[]) TO authenticated;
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
  IF v_entry.status='draft' AND EXISTS (
    SELECT 1 FROM public.accounting_journal_reversals r
     WHERE r.organization_id=v_org AND r.reversal_journal_entry_id=v_entry.id
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='reversal draft cannot be voided; post the linked reversal explicitly';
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

-- SOURCE: 20261023220000_customer_payment_credit_balance_guard.sql
CREATE OR REPLACE FUNCTION public.record_customer_payment(
  p_invoice_id uuid,
  p_amount numeric,
  p_payment_method text,
  p_reference text DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_invoice public.customer_invoices%ROWTYPE;
  v_paid numeric(15,2);
  v_credited numeric(15,2);
  v_payment uuid;
  v_method text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_method,'')));
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to record customer payments';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization context required';
  END IF;
  IF p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_amount<=0 OR p_amount<>pg_catalog.round(p_amount,2) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='payment amount must be finite, greater than zero, and have at most two decimal places';
  END IF;
  IF v_method NOT IN ('cash','transfer','card','credit_adjustment','other') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid payment method';
  END IF;
  IF p_invoice_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invoice id is required';
  END IF;

  -- Match the credit-posting guard so concurrent financial mutations serialize per invoice.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':customer-invoice-settlement:'||p_invoice_id::text,0)
  );
  -- The invoice-keyed advisory lock serializes payments and credit postings without row-lock inversion.
  SELECT i.* INTO v_invoice
    FROM public.customer_invoices i
   WHERE i.id=p_invoice_id AND i.organization_id=v_org;
  IF NOT FOUND OR v_invoice.status='void' THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='active invoice not found in this organization';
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
   WHERE cp.organization_id=v_org AND cp.invoice_id=v_invoice.id AND cp.customer_id=v_invoice.customer_id;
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
      MESSAGE='recorded payments and posted credits exceed the invoice total; reconcile source records before accepting another payment';
  END IF;
  IF pg_catalog.round(p_amount,2)>v_invoice.total_amount-v_paid-v_credited THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='payment exceeds invoice balance after posted credit memos';
  END IF;

  INSERT INTO public.customer_payments(
    organization_id,customer_id,invoice_id,amount,payment_method,reference,notes,paid_at,created_by
  )
  VALUES(
    v_invoice.organization_id,v_invoice.customer_id,v_invoice.id,pg_catalog.round(p_amount,2),v_method,
    nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_reference,'')),200),''),
    nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_notes,'')),1000),''),
    pg_catalog.now(),v_profile
  )
  RETURNING id INTO v_payment;
  RETURN v_payment;
END;
$function$;
REVOKE ALL ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_staff_finance_data()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_invoices jsonb;
  v_payments jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to read finance data';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active finance organization is required';
  END IF;

  IF EXISTS (
    SELECT 1
      FROM public.customer_return_credit_memos cm
      LEFT JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id
       AND ci.organization_id=cm.organization_id
       AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org AND cm.status='posted'
       AND (ci.id IS NULL OR cm.currency IS DISTINCT FROM ci.currency)
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='posted credit memo source or currency does not reconcile to the invoice';
  END IF;

  WITH invoice_page AS (
    SELECT ci.* FROM public.customer_invoices ci
     WHERE ci.organization_id=v_org
     ORDER BY ci.issued_at DESC,ci.id
     LIMIT 500
  ),
  payments_by_invoice AS (
    SELECT cp.invoice_id,pg_catalog.sum(cp.amount)::numeric(15,2) AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id=v_org GROUP BY cp.invoice_id
  ),
  credits_by_invoice AS (
    SELECT cm.invoice_id,pg_catalog.sum(cm.total_amount)::numeric(15,2) AS credit_memo_amount
      FROM public.customer_return_credit_memos cm
      JOIN public.customer_invoices ci
        ON ci.id=cm.invoice_id AND ci.organization_id=cm.organization_id AND ci.customer_id=cm.customer_id
     WHERE cm.organization_id=v_org AND cm.status='posted' AND cm.currency=ci.currency
     GROUP BY cm.invoice_id
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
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
    'outstanding_amount',(CASE WHEN i.status='void' THEN 0
      ELSE GREATEST(i.total_amount-COALESCE(p.paid_amount,0)-COALESCE(c.credit_memo_amount,0),0)
    END)::numeric(15,2)::text
  ) ORDER BY i.issued_at DESC,i.id),'[]'::jsonb)
    INTO v_invoices
    FROM invoice_page i
    LEFT JOIN payments_by_invoice p ON p.invoice_id=i.id
    LEFT JOIN credits_by_invoice c ON c.invoice_id=i.id;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'id',p.id,'organization_id',p.organization_id,'customer_id',p.customer_id,
    'invoice_id',p.invoice_id,'amount',p.amount::text,'paid_at',p.paid_at,'payment_method',p.payment_method
  ) ORDER BY p.paid_at DESC,p.id),'[]'::jsonb)
    INTO v_payments
    FROM (
      SELECT cp.* FROM public.customer_payments cp
       WHERE cp.organization_id=v_org ORDER BY cp.paid_at DESC,cp.id LIMIT 1000
    ) p;

  RETURN pg_catalog.jsonb_build_object('invoices',v_invoices,'payments',v_payments);
END;
$$;
REVOKE ALL ON FUNCTION public.fetch_staff_finance_data() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_finance_data() TO authenticated;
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
  v_paid numeric(15,2);
  v_credits numeric(15,2);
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
  -- Serialize payment recording and credit posting without inverting invoice/journal row-lock order.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':customer-invoice-settlement:'||v_memo.invoice_id::text,0)
  );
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
  -- Reconcile existing posted credits and payments before this new credit can post.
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
    INTO v_credits
    FROM public.customer_return_credit_memos cm
   WHERE cm.organization_id=v_org
     AND cm.invoice_id=v_invoice.id
     AND cm.customer_id=v_invoice.customer_id
     AND cm.status='posted'
     AND cm.currency=v_invoice.currency;
  IF v_paid+v_credits+v_memo.total_amount>v_invoice.total_amount THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='credit memo exceeds the remaining invoice receivable after payments and posted credits';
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

-- SOURCE: 20261023230000_ai_gateway_live_session_guard.sql
CREATE OR REPLACE FUNCTION public.get_ai_gateway_budget()
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_budget public.ai_usage_budgets%ROWTYPE;
  v_today_cost numeric(15,6) := 0;
  v_month_cost numeric(15,6) := 0;
  v_today_tokens bigint := 0;
  v_month_tokens bigint := 0;
  v_reserved_cost numeric(15,6) := 0;
  v_reserved_today_tokens bigint := 0;
  v_reserved_month_tokens bigint := 0;
  v_has_budget boolean := false;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated administrator required';
  END IF;
  v_actor := public.current_profile_id();
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;
  IF v_actor IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='AI gateway settings require administrator or manager';
  END IF;

  SELECT b.* INTO v_budget FROM public.ai_usage_budgets b WHERE b.organization_id=v_org;
  v_has_budget := FOUND;
  SELECT coalesce(sum(l.estimated_cost),0),coalesce(sum(l.input_tokens+l.output_tokens),0)
    INTO v_today_cost,v_today_tokens FROM public.ai_usage_ledger l
   WHERE l.organization_id=v_org AND l.created_at>=date_trunc('day',now()) AND l.result_status<>'rejected_quota';
  SELECT coalesce(sum(l.estimated_cost),0),coalesce(sum(l.input_tokens+l.output_tokens),0)
    INTO v_month_cost,v_month_tokens FROM public.ai_usage_ledger l
   WHERE l.organization_id=v_org AND l.created_at>=date_trunc('month',now()) AND l.result_status<>'rejected_quota';
  SELECT coalesce(sum(r.reserved_cost),0),
         coalesce(sum(r.reserved_input_tokens+r.reserved_output_tokens) FILTER (WHERE r.created_at>=date_trunc('day',now())),0),
         coalesce(sum(r.reserved_input_tokens+r.reserved_output_tokens),0)
    INTO v_reserved_cost,v_reserved_today_tokens,v_reserved_month_tokens
    FROM public.ai_usage_reservations r
   WHERE r.organization_id=v_org AND r.status='reserved' AND r.expires_at>now();
  RETURN pg_catalog.jsonb_build_object(
    'organization_id',v_org,'ai_enabled',coalesce(v_budget.ai_enabled,false),
    'fallback_enabled',coalesce(v_budget.fallback_enabled,true),
    'primary_provider',coalesce(v_budget.primary_provider,'openai_compatible'),
    'primary_model',coalesce(v_budget.primary_model,'gpt-4o-mini'),
    'primary_base_url',coalesce(v_budget.primary_base_url,'https://api.openai.com/v1'),
    'fallback_provider',coalesce(v_budget.fallback_provider,'gemini'),
    'fallback_model',coalesce(v_budget.fallback_model,'gemini-2.0-flash'),
    'fallback_base_url',coalesce(v_budget.fallback_base_url,'https://generativelanguage.googleapis.com/v1beta'),
    'daily_cost_limit',coalesce(v_budget.daily_cost_limit,0),
    'monthly_cost_limit',coalesce(v_budget.monthly_cost_limit,0),
    'daily_token_limit',coalesce(v_budget.daily_token_limit,0),
    'monthly_token_limit',coalesce(v_budget.monthly_token_limit,0),
    'per_request_cost_limit',coalesce(v_budget.per_request_cost_limit,0),
    'today_cost',v_today_cost,'month_cost',v_month_cost,'today_tokens',v_today_tokens,'month_tokens',v_month_tokens,
    'reserved_cost',v_reserved_cost,'reserved_today_tokens',v_reserved_today_tokens,
    'reserved_month_tokens',v_reserved_month_tokens,'configured',v_has_budget,'keys_stored_in_database',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_ai_gateway_budget() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_ai_gateway_budget() TO authenticated;
CREATE OR REPLACE FUNCTION public.configure_ai_usage_budget(p_settings jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_primary_provider text;
  v_primary_model text;
  v_primary_url text;
  v_fallback_provider text;
  v_fallback_model text;
  v_fallback_url text;
  v_ai_enabled boolean;
  v_fallback_enabled boolean;
  v_daily_cost numeric(15,6);
  v_monthly_cost numeric(15,6);
  v_per_request numeric(15,6);
  v_daily_tokens bigint;
  v_monthly_tokens bigint;
BEGIN
  IF auth.uid() IS NULL OR p_settings IS NULL OR jsonb_typeof(p_settings)<>'object' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated settings object required';
  END IF;
  v_actor := public.current_profile_id();
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_actor AND p.auth_user_id = auth.uid() AND p.is_active = true;
  IF v_actor IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='AI gateway settings require administrator or manager';
  END IF;

  v_primary_provider := coalesce(p_settings->>'primary_provider','openai_compatible');
  v_primary_model := btrim(coalesce(p_settings->>'primary_model',''));
  v_primary_url := btrim(coalesce(p_settings->>'primary_base_url',''));
  v_fallback_provider := coalesce(p_settings->>'fallback_provider','gemini');
  v_fallback_model := btrim(coalesce(p_settings->>'fallback_model',''));
  v_fallback_url := btrim(coalesce(p_settings->>'fallback_base_url',''));
  v_ai_enabled := coalesce((p_settings->>'ai_enabled')::boolean,false);
  v_fallback_enabled := coalesce((p_settings->>'fallback_enabled')::boolean,true);
  v_daily_cost := coalesce((p_settings->>'daily_cost_limit')::numeric,0);
  v_monthly_cost := coalesce((p_settings->>'monthly_cost_limit')::numeric,0);
  v_daily_tokens := coalesce((p_settings->>'daily_token_limit')::bigint,0);
  v_monthly_tokens := coalesce((p_settings->>'monthly_token_limit')::bigint,0);
  v_per_request := coalesce((p_settings->>'per_request_cost_limit')::numeric,0);
  IF v_primary_provider NOT IN ('openai_compatible','gemini')
     OR v_fallback_provider NOT IN ('openai_compatible','gemini')
     OR length(v_primary_model)<1 OR length(v_primary_model)>160
     OR (v_fallback_enabled AND (length(v_fallback_model)<1 OR length(v_fallback_model)>160))
     OR length(v_primary_url)<8 OR length(v_primary_url)>500
     OR (v_fallback_enabled AND (length(v_fallback_url)<8 OR length(v_fallback_url)>500))
     OR v_primary_url !~ '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~!$&()*+,;=:@%/-]*)?$'
     OR (v_fallback_enabled AND v_fallback_url !~ '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~!$&()*+,;=:@%/-]*)?$')
     OR position('@' in split_part(split_part(v_primary_url,'/',3),'?',1))>0
     OR (v_fallback_enabled AND position('@' in split_part(split_part(v_fallback_url,'/',3),'?',1))>0) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='AI provider or HTTPS endpoint configuration is invalid';
  END IF;
  IF v_daily_cost<0 OR v_daily_cost>100000 OR v_monthly_cost<0 OR v_monthly_cost>1000000
     OR v_per_request<0 OR v_per_request>10000 OR v_daily_tokens<0 OR v_daily_tokens>100000000
     OR v_monthly_tokens<0 OR v_monthly_tokens>1000000000 OR v_daily_tokens>v_monthly_tokens
     OR v_daily_cost>v_monthly_cost OR v_per_request>v_daily_cost OR v_per_request>v_monthly_cost THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='AI budget limits are outside their allowed range';
  END IF;
  IF v_ai_enabled AND (v_daily_cost<=0 OR v_monthly_cost<=0 OR v_per_request<=0 OR v_daily_tokens<=0 OR v_monthly_tokens<=0) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='positive cost and token caps are required before enabling AI';
  END IF;
  INSERT INTO public.ai_usage_budgets(
    organization_id,primary_provider,primary_model,primary_base_url,fallback_provider,fallback_model,fallback_base_url,
    daily_cost_limit,monthly_cost_limit,daily_token_limit,monthly_token_limit,per_request_cost_limit,
    ai_enabled,fallback_enabled,updated_by,updated_at
  ) VALUES (
    v_org,v_primary_provider,v_primary_model,v_primary_url,v_fallback_provider,
    CASE WHEN v_fallback_enabled THEN v_fallback_model ELSE coalesce(nullif(v_fallback_model,''),'gemini-2.0-flash') END,
    CASE WHEN v_fallback_enabled THEN v_fallback_url ELSE coalesce(nullif(v_fallback_url,''),'https://generativelanguage.googleapis.com/v1beta') END,
    v_daily_cost,v_monthly_cost,v_daily_tokens,v_monthly_tokens,v_per_request,v_ai_enabled,v_fallback_enabled,v_actor,now()
  )
  ON CONFLICT (organization_id) DO UPDATE SET
    primary_provider=excluded.primary_provider,primary_model=excluded.primary_model,primary_base_url=excluded.primary_base_url,
    fallback_provider=excluded.fallback_provider,fallback_model=excluded.fallback_model,fallback_base_url=excluded.fallback_base_url,
    daily_cost_limit=excluded.daily_cost_limit,monthly_cost_limit=excluded.monthly_cost_limit,
    daily_token_limit=excluded.daily_token_limit,monthly_token_limit=excluded.monthly_token_limit,
    per_request_cost_limit=excluded.per_request_cost_limit,ai_enabled=excluded.ai_enabled,
    fallback_enabled=excluded.fallback_enabled,updated_by=excluded.updated_by,updated_at=now();
  RETURN public.get_ai_gateway_budget();
END;
$function$;
REVOKE ALL ON FUNCTION public.configure_ai_usage_budget(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.configure_ai_usage_budget(jsonb) TO authenticated;

-- SOURCE: 20261023235900_customer_payment_idempotency.sql
ALTER TABLE public.customer_payments
  ADD COLUMN IF NOT EXISTS idempotency_key uuid,
  ADD COLUMN IF NOT EXISTS request_fingerprint text;
DO $constraint$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
    WHERE conrelid='public.customer_payments'::regclass
      AND conname='customer_payments_request_metadata_pair'
  ) THEN
    ALTER TABLE public.customer_payments
      ADD CONSTRAINT customer_payments_request_metadata_pair
      CHECK (
        (idempotency_key IS NULL AND request_fingerprint IS NULL)
        OR (
          idempotency_key IS NOT NULL
          AND request_fingerprint IS NOT NULL
          AND request_fingerprint ~ '^[0-9a-f]{64}$'
        )
      );
  END IF;
END
$constraint$;
CREATE UNIQUE INDEX IF NOT EXISTS customer_payments_org_idempotency_key_uq
  ON public.customer_payments (organization_id, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
CREATE OR REPLACE FUNCTION public.customer_payment_request_sha256(p_payload text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_crypto_schema text;
  v_hash text;
BEGIN
  IF p_payload IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment request payload is required';
  END IF;
  SELECT n.nspname INTO v_crypto_schema
  FROM pg_catalog.pg_extension e
  JOIN pg_catalog.pg_namespace n ON n.oid=e.extnamespace
  WHERE e.extname='pgcrypto';
  IF v_crypto_schema IS NULL
     OR pg_catalog.to_regprocedure(pg_catalog.format('%I.digest(text,text)',v_crypto_schema)) IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='55000', MESSAGE='pgcrypto SHA-256 digest function is unavailable';
  END IF;
  EXECUTE pg_catalog.format(
    'SELECT pg_catalog.encode(%I.digest($1::text, ''sha256''), ''hex'')',
    v_crypto_schema
  ) INTO v_hash USING p_payload;
  RETURN v_hash;
END;
$function$;
REVOKE ALL ON FUNCTION public.customer_payment_request_sha256(text) FROM PUBLIC,anon,authenticated,service_role;
DROP FUNCTION IF EXISTS public.record_customer_payment(uuid,numeric,text,text,text);
CREATE FUNCTION public.record_customer_payment(
  p_invoice_id uuid,
  p_amount numeric,
  p_payment_method text,
  p_idempotency_key uuid,
  p_reference text DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_invoice public.customer_invoices%ROWTYPE;
  v_paid numeric(15,2);
  v_credited numeric(15,2);
  v_payment uuid;
  v_existing_fingerprint text;
  v_existing_payment uuid;
  v_method text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_method,'')));
  v_amount numeric(15,2);
  v_reference text;
  v_notes text;
  v_request_payload jsonb;
  v_fingerprint text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to record customer payments';
  END IF;
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization context required';
  END IF;
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment idempotency key is required';
  END IF;
  IF p_invoice_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invoice id is required';
  END IF;
  IF p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_amount<=0 OR p_amount<>pg_catalog.round(p_amount,2) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='payment amount must be finite, greater than zero, and have at most two decimal places';
  END IF;
  IF v_method NOT IN ('cash','transfer','card','credit_adjustment','other') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid payment method';
  END IF;

  v_amount := pg_catalog.round(p_amount,2);
  v_reference := nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_reference,'')),200),'');
  v_notes := nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_notes,'')),1000),'');
  v_request_payload := pg_catalog.jsonb_build_object(
    'invoice_id',p_invoice_id,
    'amount',v_amount,
    'payment_method',v_method,
    'reference',v_reference,
    'notes',v_notes
  );
  v_fingerprint := public.customer_payment_request_sha256(v_request_payload::text);

  -- Serialize use of a tenant key before the invoice settlement lock. Credit posting
  -- takes only the invoice lock, so this ordering cannot create a key/invoice lock cycle.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':customer-payment-request:'||p_idempotency_key::text,0)
  );
  SELECT cp.id,cp.request_fingerprint
    INTO v_existing_payment,v_existing_fingerprint
    FROM public.customer_payments cp
   WHERE cp.organization_id=v_org AND cp.idempotency_key=p_idempotency_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='payment idempotency key reused with different payload';
    END IF;
    RETURN v_existing_payment;
  END IF;

  -- Preserve the same invoice advisory-lock namespace used by posted-credit journal posting.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text||':customer-invoice-settlement:'||p_invoice_id::text,0)
  );
  SELECT i.* INTO v_invoice
    FROM public.customer_invoices i
   WHERE i.id=p_invoice_id AND i.organization_id=v_org;
  IF NOT FOUND OR v_invoice.status='void' THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='active invoice not found in this organization';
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
   WHERE cp.organization_id=v_org AND cp.invoice_id=v_invoice.id AND cp.customer_id=v_invoice.customer_id;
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
      MESSAGE='recorded payments and posted credits exceed the invoice total; reconcile source records before accepting another payment';
  END IF;
  IF v_amount>v_invoice.total_amount-v_paid-v_credited THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='payment exceeds invoice balance after posted credit memos';
  END IF;

  INSERT INTO public.customer_payments(
    organization_id,customer_id,invoice_id,amount,payment_method,reference,notes,paid_at,created_by,
    idempotency_key,request_fingerprint
  )
  VALUES(
    v_invoice.organization_id,v_invoice.customer_id,v_invoice.id,v_amount,v_method,
    v_reference,v_notes,pg_catalog.now(),v_profile,p_idempotency_key,v_fingerprint
  )
  RETURNING id INTO v_payment;
  RETURN v_payment;
END;
$function$;
REVOKE ALL ON FUNCTION public.record_customer_payment(uuid,numeric,text,uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_customer_payment(uuid,numeric,text,uuid,text,text) TO authenticated;
COMMENT ON FUNCTION public.record_customer_payment(uuid,numeric,text,uuid,text,text) IS
  'Records a tenant-scoped idempotent payment for an active finance user. Identical request keys replay the saved payment; altered payloads are rejected.';
COMMENT ON TABLE public.customer_payments IS
  'Customer payment ledger. New RPC writes persist a tenant-scoped idempotency key and SHA-256 fingerprint; historic rows may have null request metadata.';

-- SOURCE: 20261024000000_customer_tier_tenant_denial_http_status.sql
CREATE OR REPLACE FUNCTION public.set_admin_customer_tier(
  p_customer_id uuid, p_expected_tier text, p_tier text, p_reason text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_next_tier text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_tier, '')));
  v_expected_tier text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_expected_tier, '')));
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
       AND p.organization_id=v_org AND p.is_active=true)
     OR NOT EXISTS (SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','customer_manager')) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer-management permission required to change customer tier';
  END IF;
  IF p_customer_id IS NULL OR v_next_tier NOT IN ('retail','wholesale','vip')
     OR pg_catalog.length(v_expected_tier)<1 OR pg_catalog.length(v_expected_tier)>32 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='tier must be one of retail, wholesale, or vip and expected tier is required';
  END IF;
  IF pg_catalog.length(v_reason)<3 OR pg_catalog.length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='reason must contain between 3 and 500 characters';
  END IF;
  SELECT c.* INTO v_customer FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer not found in current organization';
  END IF;
  IF pg_catalog.lower(pg_catalog.btrim(coalesce(v_customer.tier,''))) IS DISTINCT FROM v_expected_tier THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='customer tier changed since the directory loaded; reload before updating';
  END IF;
  IF v_customer.tier=v_next_tier THEN
    RETURN pg_catalog.jsonb_build_object('customer_id',v_customer.id,'previous_tier',v_customer.tier,'tier',v_next_tier,'changed',false);
  END IF;
  UPDATE public.customers SET tier=v_next_tier,updated_at=pg_catalog.now()
   WHERE id=v_customer.id AND organization_id=v_org;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'customer.tier_changed','customer',v_customer.id,
    pg_catalog.jsonb_build_object('tier',v_customer.tier),
    pg_catalog.jsonb_build_object('tier',v_next_tier,'reason',v_reason));
  RETURN pg_catalog.jsonb_build_object('customer_id',v_customer.id,'previous_tier',v_customer.tier,'tier',v_next_tier,'changed',true);
END;
$function$;
CREATE OR REPLACE FUNCTION public.set_admin_customer_status(
  p_customer_id uuid, p_expected_status text, p_status text, p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid := public.current_organization_id();
  v_customer public.customers%ROWTYPE;
  v_expected_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_expected_status, '')));
  v_requested_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_status, '')));
  v_next_status text;
  v_reason text := pg_catalog.btrim(coalesce(p_reason, ''));
  v_restoring boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id=v_actor AND p.auth_user_id=auth.uid()
          AND p.organization_id=v_org AND p.is_active=true
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles r
        WHERE r.profile_id=v_actor AND r.role IN ('admin','manager','customer_manager')
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active customer-management permission required to change customer status';
  END IF;

  IF p_customer_id IS NULL
     OR v_expected_status NOT IN ('pending','approved','rejected','frozen','blocked','archived')
     OR v_requested_status NOT IN ('approved','rejected','frozen','blocked','archived','restore') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer status command';
  END IF;
  IF pg_catalog.length(v_reason)<3 OR pg_catalog.length(v_reason)>500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='reason must contain between 3 and 500 characters';
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer not found in current organization';
  END IF;
  IF v_customer.status IS DISTINCT FROM v_expected_status THEN
    RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='customer status changed since directory loaded; reload before updating';
  END IF;

  IF v_requested_status='restore' THEN
    IF v_customer.status <> 'archived' THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only archived customers can be restored';
    END IF;
    SELECT l.old_value ->> 'status' INTO v_next_status
      FROM public.audit_logs l
     WHERE l.organization_id=v_org
       AND l.entity_type='customer'
       AND l.entity_id=p_customer_id
       AND l.action='customer.status_changed'
       AND l.new_value ->> 'status'='archived'
     ORDER BY l.created_at DESC
     LIMIT 1;
    IF v_next_status IS NULL OR v_next_status NOT IN ('pending','approved','rejected','frozen','blocked') THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='previous customer status is unavailable; cannot restore safely';
    END IF;
    v_restoring := true;
  ELSE
    v_next_status := v_requested_status;
  END IF;

  IF NOT v_restoring AND NOT (
    (v_customer.status='pending' AND v_next_status IN ('approved','rejected','blocked','archived')) OR
    (v_customer.status='approved' AND v_next_status IN ('frozen','blocked','archived')) OR
    (v_customer.status='rejected' AND v_next_status IN ('approved','blocked','archived')) OR
    (v_customer.status='frozen' AND v_next_status IN ('approved','blocked','archived')) OR
    (v_customer.status='blocked' AND v_next_status IN ('approved','archived'))
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid customer status transition';
  END IF;

  UPDATE public.customers
     SET status=v_next_status,
         approved_at=CASE WHEN v_next_status='approved' AND NOT v_restoring THEN pg_catalog.now() ELSE approved_at END,
         updated_at=pg_catalog.now()
   WHERE id=v_customer.id AND organization_id=v_org;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(
    v_org, v_actor, 'customer.status_changed', 'customer', v_customer.id,
    pg_catalog.jsonb_build_object('status',v_customer.status),
    pg_catalog.jsonb_build_object('status',v_next_status,'reason',v_reason,'restored_from_archive',v_restoring)
  );

  RETURN pg_catalog.jsonb_build_object(
    'customer_id',v_customer.id,'previous_status',v_customer.status,'status',v_next_status,'changed',true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) TO authenticated;
COMMENT ON FUNCTION public.set_admin_customer_tier(uuid,text,text,text) IS
  'Admin/manager/customer_manager tenant-scoped optimistic customer tier mutation; cross-tenant denials use SQLSTATE 42501 with opaque message.';
REVOKE ALL ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) TO authenticated;
COMMENT ON FUNCTION public.set_admin_customer_status(uuid,text,text,text) IS
  'Tenant-scoped customer lifecycle transitions; cross-tenant denials use SQLSTATE 42501 with opaque message.';

-- SOURCE: 20261024010000_store_executive_analytics_customer_schema.sql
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

  IF v_org IS NULL OR NOT public.can_manage_finance() THEN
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
               COALESCE(NULLIF(pg_catalog.btrim(c.business_name), ''),
                        NULLIF(pg_catalog.btrim(c.contact_name), ''), 'عميل غير محدد') AS customer_name,
               count(*)::bigint AS order_count,
               COALESCE(sum(o.total_amount), 0)::numeric AS sales
          FROM public.orders o
          JOIN public.customers c
            ON c.id = o.customer_id AND c.organization_id = o.organization_id
         WHERE o.organization_id = v_org
           AND COALESCE(o.status, '') NOT IN ('cancelled', 'canceled', 'rejected')
         GROUP BY c.id, c.business_name, c.contact_name
         ORDER BY COALESCE(sum(o.total_amount), 0) DESC, count(*) DESC,
                  COALESCE(NULLIF(pg_catalog.btrim(c.business_name), ''),
                           NULLIF(pg_catalog.btrim(c.contact_name), ''), 'عميل غير محدد')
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
  'Admin/manager-only tenant-scoped aggregate analytics; excludes cancelled/rejected orders from sales and ranks products/customers from order snapshots.';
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

-- SOURCE: 20261024110000_storefront_price_rpc_live_session_and_membership_guard.sql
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

  -- Resolve direct customers and accepted company members through one authority.
  SELECT c.id, c.tier, c.status
    INTO v_customer, v_tier, v_customer_status
  FROM public.customers AS c
  WHERE c.id = public.current_customer_id()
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
REVOKE ALL ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) IS
  'Returns only caller-specific prices from the current customer tier. When show_price_on_cards is disabled, customer RPC calls return a zero sentinel instead of actual prices; raw tier-price rows remain inaccessible to browser roles.';

-- SOURCE: 20261024120000_storefront_hidden_price_null_contract.sql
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
      p.id, p.organization_id, p.category_id, p.name, p.item_code,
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
        OR pg_catalog.regexp_replace(public.normalize_storefront_catalog_search(coalesce(p.barcode,'')),'[[:space:]]+','','g')
             LIKE v_search_compact || '%'
        OR NOT EXISTS (
          SELECT 1
          FROM pg_catalog.regexp_split_to_table(v_search, '[[:space:]]+') AS q(token)
          WHERE q.token <> ''
            AND NOT EXISTS (
              SELECT 1
              FROM pg_catalog.regexp_split_to_table(
                public.normalize_storefront_catalog_search(p.name),
                '[[:space:]]+'
              ) AS n(token)
              WHERE public.storefront_catalog_token_matches(n.token, q.token)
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
          pg_catalog.jsonb_build_object(
            'id', r.id,
            'organization_id', r.organization_id,
            'category_id', r.category_id,
            'name', r.name,
            'name_en', NULL,
            'item_code', r.item_code,
            'sku', NULL,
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
  'Tenant-scoped catalog page. Customer payloads omit base_price; authorized staff receive only the base price resolved through the pricing RPC. Hidden customer display_price is NULL, not zero.';

-- SOURCE: 20261024130000_import_quality_tenant_scoped_lookup.sql
CREATE OR REPLACE FUNCTION public.is_valid_import_quality_date(p_value text)
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_value text := pg_catalog.btrim(p_value);
  v_year integer;
  v_month integer;
  v_day integer;
  v_max_day integer;
BEGIN
  IF v_value IS NULL OR v_value = '' THEN RETURN NULL; END IF;

  IF v_value ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
    v_year := pg_catalog.substr(v_value,1,4)::integer;
    v_month := pg_catalog.substr(v_value,6,2)::integer;
    v_day := pg_catalog.substr(v_value,9,2)::integer;
  ELSIF v_value ~ '^[0-9]{2}[/.-][0-9]{2}[/.-][0-9]{4}$' THEN
    IF pg_catalog.substr(v_value,3,1) <> pg_catalog.substr(v_value,6,1) THEN
      RETURN false;
    END IF;
    v_day := pg_catalog.substr(v_value,1,2)::integer;
    v_month := pg_catalog.substr(v_value,4,2)::integer;
    v_year := pg_catalog.substr(v_value,7,4)::integer;
  ELSE
    RETURN false;
  END IF;

  IF v_year < 1 OR v_month < 1 OR v_month > 12 OR v_day < 1 THEN
    RETURN false;
  END IF;

  IF v_month = 2 THEN
    v_max_day := CASE
      WHEN v_year % 400 = 0 OR (v_year % 4 = 0 AND v_year % 100 <> 0) THEN 29
      ELSE 28
    END;
  ELSIF v_month IN (4,6,9,11) THEN
    v_max_day := 30;
  ELSE
    v_max_day := 31;
  END IF;

  RETURN v_day <= v_max_day;
END;
$$;
REVOKE ALL ON FUNCTION public.is_valid_import_quality_date(text) FROM PUBLIC, anon, authenticated;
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
         coalesce(avg(CASE WHEN r.status<>'rejected' THEN 100.0 ELSE 0.0 END),0),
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

-- SOURCE: 20261024140000_operational_task_status_reject_null.sql
CREATE OR REPLACE FUNCTION public.update_operational_task_status(
  p_task_id uuid,
  p_status text,
  p_resolution_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $f$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_task public.ai_tasks%ROWTYPE;
  v_old_status text;
  v_is_manager boolean:=public.operational_tasks_can_manage();
  v_roles text[];
  v_note text:=nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_resolution_note,'')),1000),'');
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
  IF v_task.status='completed' AND p_status<>'completed' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may reopen a completed task';
  END IF;
  IF p_status='cancelled' AND NOT v_is_manager THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='only a manager may cancel a task';
  END IF;
  v_old_status:=v_task.status;
  UPDATE public.ai_tasks SET status=p_status,
    assigned_to=CASE WHEN p_status='in_progress' THEN coalesce(assigned_to,v_actor) ELSE assigned_to END,
    completed_at=CASE WHEN p_status='completed' THEN coalesce(completed_at,now()) ELSE NULL END,
    completed_by=CASE WHEN p_status='completed' THEN v_actor ELSE NULL END,
    resolution_note=CASE WHEN p_status='completed' THEN coalesce(v_note,resolution_note) ELSE NULL END,
    updated_at=now()
  WHERE id=v_task.id;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'operational_task.status_changed','ai_task',v_task.id,
    jsonb_build_object('status',v_old_status),
    jsonb_build_object('status',p_status,'assigned_to',CASE WHEN p_status='in_progress' THEN coalesce(v_task.assigned_to,v_actor) ELSE v_task.assigned_to END,'resolution_note',v_note));
  RETURN jsonb_build_object('id',v_task.id,'status',p_status,'assigned_to',CASE WHEN p_status='in_progress' THEN coalesce(v_task.assigned_to,v_actor) ELSE v_task.assigned_to END);
END;
$f$;

-- SOURCE: 20261024143000_promotion_null_active_decision.sql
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
  IF p_is_active IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion active status must be explicit';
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
      v_products, v_categories, p_start_date, p_end_date, p_is_active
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
        is_active = p_is_active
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
  v_active boolean := p_is_active;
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
  IF p_is_active IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Promotion active status must be explicit';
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

-- SOURCE: 20261024144500_announcement_null_active_decision.sql
CREATE OR REPLACE FUNCTION public.save_storefront_announcement(
  p_announcement_id uuid,p_title text,p_content text,p_href text,p_color text,p_priority integer,p_is_active boolean,
  p_starts_at timestamptz,p_ends_at timestamptz,p_audience text
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid:=public.current_organization_id();
  v_profile_id uuid:=public.current_profile_id();
  v_title text:=btrim(coalesce(p_title,''));
  v_content text:=nullif(btrim(coalesce(p_content,'')),'');
  v_href text:=nullif(btrim(coalesce(p_href,'')),'');
  v_id uuid:=p_announcement_id;
  v_old jsonb; v_new jsonb; v_action text; v_row public.storefront_announcements%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p JOIN public.user_roles AS r ON r.profile_id=p.id
    WHERE p.id=v_profile_id AND p.organization_id=v_organization_id AND p.is_active=true AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Storefront announcement writes require an active admin or manager';
  END IF;
  IF p_is_active IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement active status must be explicit';
  END IF;
  IF char_length(v_title) NOT BETWEEN 1 AND 120 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement title must contain 1 to 120 characters'; END IF;
  IF v_content IS NOT NULL AND char_length(v_content)>600 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement content must not exceed 600 characters'; END IF;
  IF v_href IS NOT NULL AND NOT ((left(v_href,1)='/' AND left(v_href,2)<>'//') OR (v_href LIKE 'https://%' AND char_length(v_href)>8 AND v_href !~ '[[:space:]]')) THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement link must be an internal path or HTTPS URL';
  END IF;
  IF p_color IS NULL OR p_color !~ '^#[0-9A-Fa-f]{6}$' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement color must be a six-digit hex color'; END IF;
  IF p_priority IS NULL OR p_priority NOT BETWEEN 0 AND 10000 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement priority must be an integer from 0 to 10000'; END IF;
  IF p_audience IS NULL OR p_audience NOT IN ('all','customers','staff') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement audience is not supported'; END IF;
  IF p_starts_at IS NOT NULL AND p_ends_at IS NOT NULL AND p_ends_at<=p_starts_at THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='Announcement end must be after its start'; END IF;
  IF v_id IS NULL THEN
    INSERT INTO public.storefront_announcements(organization_id,title,content,href,color,priority,is_active,starts_at,ends_at,audience,created_by,updated_by)
    VALUES(v_organization_id,v_title,v_content,v_href,p_color,p_priority,p_is_active,p_starts_at,p_ends_at,p_audience,v_profile_id,v_profile_id)
    RETURNING * INTO v_row;
    v_id:=v_row.id; v_action:='storefront_announcement.created';
  ELSE
    SELECT pg_catalog.to_jsonb(a) INTO v_old FROM public.storefront_announcements AS a
    WHERE a.id=v_id AND a.organization_id=v_organization_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='Announcement not found for this organization'; END IF;
    UPDATE public.storefront_announcements AS a SET title=v_title,content=v_content,href=v_href,color=p_color,priority=p_priority,
      is_active=p_is_active,starts_at=p_starts_at,ends_at=p_ends_at,audience=p_audience,
      updated_by=v_profile_id,updated_at=pg_catalog.now()
    WHERE a.id=v_id AND a.organization_id=v_organization_id RETURNING a.* INTO v_row;
    v_action:='storefront_announcement.updated';
  END IF;
  v_new:=pg_catalog.to_jsonb(v_row);
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_organization_id,v_profile_id,v_action,'storefront_announcement',v_id,v_old,v_new);
  RETURN v_id;
END
$function$;
NOTIFY pgrst, 'reload schema';
