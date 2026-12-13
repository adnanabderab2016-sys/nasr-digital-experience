-- SOURCE: 20261110185929_customer_import_profile_rpc.sql
CREATE OR REPLACE FUNCTION public.ensure_customer_import_profile()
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
      MESSAGE = 'صلاحية المدير النشط مطلوبة لتهيئة ملف استيراد العملاء';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':import-profile:customers', 0)
  );

  SELECT ip.id INTO v_profile_id
    FROM public.import_profiles ip
   WHERE ip.organization_id = v_org
     AND ip.profile_name = 'Unified Customer CSV'
     AND ip.status = 'active'
   ORDER BY ip.version DESC
   LIMIT 1;

  IF v_profile_id IS NOT NULL THEN
    RETURN v_profile_id;
  END IF;

  SELECT coalesce(max(ip.version), 0) + 1 INTO v_next_version
    FROM public.import_profiles ip
   WHERE ip.organization_id = v_org
     AND ip.profile_name = 'Unified Customer CSV';

  INSERT INTO public.import_profiles (
    organization_id, profile_name, report_type, source, version,
    required_columns, optional_columns, ignored_columns, synonyms,
    transformation_rules, validation_rules, matching_key, merge_strategy,
    date_rules, is_full_dataset, status, created_by, published_at
  ) VALUES (
    v_org, 'Unified Customer CSV', 'tabular', 'unified', v_next_version,
    '["customer_code"]'::jsonb,
    '["business_name","customer_name","contact_name","phone","email","address","tax_number","source_customer_tier"]'::jsonb,
    '[]'::jsonb, '{}'::jsonb, '[]'::jsonb, '[]'::jsonb,
    'customer_code', 'manual_review', '{}'::jsonb, false,
    'active', v_actor, pg_catalog.now()
  )
  RETURNING id INTO v_profile_id;

  RETURN v_profile_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.ensure_customer_import_profile() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_customer_import_profile() TO authenticated;

-- SOURCE: 20261111213752_public_self_service_customer_registration.sql
CREATE OR REPLACE FUNCTION public.ensure_my_customer_account()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_uid uuid := auth.uid();
  v_profile public.profiles%ROWTYPE;
  v_customer public.customers%ROWTYPE;
  v_auth_phone text;
  v_auth_email text;
  v_phone_confirmed_at timestamptz;
  v_email_confirmed_at timestamptz;
  v_user_metadata jsonb;
  v_contact_name text;
  v_business_name text;
  v_verified_phone text;
  v_verified_email text;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT
    u.phone,
    u.email,
    u.phone_confirmed_at,
    u.email_confirmed_at,
    u.raw_user_meta_data
  INTO
    v_auth_phone,
    v_auth_email,
    v_phone_confirmed_at,
    v_email_confirmed_at,
    v_user_metadata
  FROM auth.users u
  WHERE u.id = v_uid
  FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated identity not found';
  END IF;

  SELECT p.*
  INTO v_profile
  FROM public.profiles p
  WHERE p.auth_user_id = v_uid
    AND p.is_active = true
    AND p.organization_id = public.current_organization_id()
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active customer profile is not configured';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.user_roles r
    WHERE r.profile_id = v_profile.id
      AND r.role = 'customer'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer role is required';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.user_roles r
    WHERE r.profile_id = v_profile.id
      AND r.role IN ('admin', 'manager', 'staff', 'accountant', 'customer_manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'staff identities cannot self-provision customer accounts';
  END IF;

  -- Repeated login, refresh and OTP-confirmation callbacks are idempotent.
  SELECT c.*
  INTO v_customer
  FROM public.customers c
  WHERE c.profile_id = v_profile.id
    AND c.organization_id = v_profile.organization_id
  ORDER BY c.created_at, c.id
  LIMIT 1
  FOR UPDATE;

  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'customer_id', v_customer.id,
      'customer_code', v_customer.customer_code,
      'status', v_customer.status,
      'tier', v_customer.tier,
      'created', false
    );
  END IF;

  -- A user who joined an existing customer company must keep that membership,
  -- not accidentally create a second customer master record.
  SELECT c.*
  INTO v_customer
  FROM public.customer_company_memberships m
  JOIN public.customers c
    ON c.id = m.customer_id
   AND c.organization_id = m.organization_id
  WHERE m.profile_id = v_profile.id
    AND m.organization_id = v_profile.organization_id
    AND m.status = 'active'
  ORDER BY m.created_at, m.id
  LIMIT 1
  FOR SHARE OF c;

  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'customer_id', v_customer.id,
      'customer_code', v_customer.customer_code,
      'status', v_customer.status,
      'tier', v_customer.tier,
      'created', false,
      'company_membership', true
    );
  END IF;

  -- Do not register unverified identifiers. Email signups may complete later;
  -- public phone signups reach this point only after SMS OTP verification.
  IF v_phone_confirmed_at IS NULL AND v_email_confirmed_at IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('created', false, 'verification_pending', true);
  END IF;

  v_contact_name := pg_catalog.left(pg_catalog.btrim(coalesce(v_profile.full_name, '')), 120);
  IF pg_catalog.length(v_contact_name) < 2 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'customer contact name is invalid';
  END IF;

  v_business_name := pg_catalog.left(
    coalesce(
      nullif(pg_catalog.btrim(coalesce(v_user_metadata ->> 'business_name', '')), ''),
      v_contact_name
    ),
    200
  );
  IF pg_catalog.length(v_business_name) < 2 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'customer business name is invalid';
  END IF;

  v_verified_phone := CASE
    WHEN v_phone_confirmed_at IS NOT NULL THEN nullif(pg_catalog.btrim(coalesce(v_auth_phone, '')), '')
    ELSE NULL
  END;
  v_verified_email := CASE
    WHEN v_email_confirmed_at IS NOT NULL THEN nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(v_auth_email, ''))), '')
    ELSE NULL
  END;

  IF v_verified_phone IS NOT NULL AND v_verified_phone !~ '^\+[1-9][0-9]{7,14}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'verified phone number is not in E.164 format';
  END IF;

  IF v_verified_email IS NULL AND v_verified_phone IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('created', false, 'verification_pending', true);
  END IF;

  -- Keep the authenticated profile's contact phone aligned with the verified Auth identity.
  IF v_verified_phone IS NOT NULL THEN
    UPDATE public.profiles
    SET phone = coalesce(nullif(pg_catalog.btrim(phone), ''), v_verified_phone),
        updated_at = pg_catalog.now()
    WHERE id = v_profile.id
      AND auth_user_id = v_uid
      AND organization_id = v_profile.organization_id;
  END IF;

  INSERT INTO public.customers (
    organization_id,
    profile_id,
    customer_code,
    business_name,
    contact_name,
    phone,
    email,
    tier,
    status,
    credit_limit,
    current_balance
  )
  VALUES (
    v_profile.organization_id,
    v_profile.id,
    'CUST-' || pg_catalog.upper(
      pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text, '-', ''), 1, 8)
    ),
    v_business_name,
    v_contact_name,
    v_verified_phone,
    v_verified_email,
    'retail',
    'pending',
    0,
    0
  )
  RETURNING * INTO v_customer;

  INSERT INTO public.audit_logs (
    organization_id,
    actor_id,
    action,
    entity_type,
    entity_id,
    old_value,
    new_value,
    created_at
  )
  VALUES (
    v_profile.organization_id,
    v_profile.id,
    'customer.self_service_registered',
    'customer',
    v_customer.id,
    NULL,
    pg_catalog.jsonb_build_object(
      'customer_code', v_customer.customer_code,
      'status', 'pending',
      'tier', 'retail'
    ),
    pg_catalog.now()
  );

  RETURN pg_catalog.jsonb_build_object(
    'customer_id', v_customer.id,
    'customer_code', v_customer.customer_code,
    'status', v_customer.status,
    'tier', v_customer.tier,
    'created', true
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.ensure_my_customer_account() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_my_customer_account() TO authenticated;

-- SOURCE: 20261111214542_pending_customer_order_creation_gate.sql
CREATE OR REPLACE FUNCTION public.current_customer_can(p_capability text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid := public.current_customer_id();
  v_role text;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_customer IS NULL THEN
    RETURN false;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.profiles p
    WHERE p.id = v_profile
      AND p.auth_user_id = auth.uid()
      AND p.is_active
      AND p.organization_id = public.current_organization_id()
  ) THEN
    RETURN false;
  END IF;

  -- A pending, frozen, rejected or blocked direct customer may authenticate and
  -- view permitted account data, but may not create commercial orders.
  IF p_capability = 'orders.create'
     AND NOT EXISTS (
       SELECT 1
       FROM public.customers c
       WHERE c.id = v_customer
         AND c.organization_id = public.current_organization_id()
         AND c.status = 'approved'
     ) THEN
    RETURN false;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.customers c
    WHERE c.id = v_customer
      AND c.profile_id = v_profile
      AND c.organization_id = public.current_organization_id()
  ) THEN
    RETURN true;
  END IF;

  SELECT m.member_role
  INTO v_role
  FROM public.customer_company_memberships m
  WHERE m.profile_id = v_profile
    AND m.customer_id = v_customer
    AND m.organization_id = public.current_organization_id()
    AND m.status = 'active';

  IF v_role IS NULL THEN
    RETURN false;
  END IF;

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

-- SOURCE: 20261111230620_enforce_admin_import_snapshot_kind.sql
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

-- SOURCE: 20261111233753_import_quality_whitespace_date_rejection.sql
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
           -- Only NULL or truly empty cells are missing. Whitespace-only cells are malformed.
           WHEN coalesce(r.data->>'date','') = '' THEN 100.0
           WHEN pg_catalog.btrim(coalesce(r.data->>'date','')) = '' THEN 0.0
           WHEN public.is_valid_import_quality_date(r.data->>'date') IS TRUE THEN 100.0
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

-- SOURCE: 20261111233835_inventory_replenishment_shipment_sales_reconciliation.sql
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
        'source',pg_catalog.jsonb_build_object('kind','RPC','name','inventory.sale_movements','recordId',v_product.id::text,'version','v2'),
        'sourceTimestamp',p_as_of,'asOf',p_as_of,'period',v_period,
        'status',CASE WHEN v_sales_history_valid THEN 'VERIFIED' ELSE 'NEEDS_REVIEW' END,
        'completeness',CASE WHEN v_sales_history_valid THEN 'COMPLETE' ELSE 'PARTIAL' END,
        'quality',CASE WHEN v_sales_history_valid THEN 'ACCEPTABLE' ELSE 'WARNINGS' END,
        'warnings',CASE WHEN v_sales_history_valid THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array('SALES_MOVEMENT_HISTORY_NOT_RECONCILED') END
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
  'Tenant-scoped inventory intelligence with shipment-time sales velocity. Every same-tenant shipped/delivered/invoiced order line must reconcile exactly to negative sale movements before any product sales quantity is exposed. Sales windows use stock-issue movement timestamps, not order creation timestamps. Open submitted/partially received purchase-order remainder is included only with matching UOM; drafts, cancelled and fully received orders are excluded. Current ATP/reorder requires persisted balances; observed lead time uses actual submitted-to-received purchase records. Cost exposure and average historical inventory remain unavailable until their source contracts exist.';

-- SOURCE: 20261112000527_allow_vip_pricing_rule_target.sql
DO $migration$
DECLARE
  v_invalid_count bigint;
BEGIN
  IF to_regclass('public.pricing_rules') IS NULL THEN
    RAISE EXCEPTION 'Required table public.pricing_rules is missing; restore the canonical schema before enabling VIP pricing rules';
  END IF;

  IF NOT EXISTS (
    SELECT 1
      FROM information_schema.columns
     WHERE table_schema = 'public'
       AND table_name = 'pricing_rules'
       AND column_name = 'target_tier'
  ) THEN
    RAISE EXCEPTION 'Required column public.pricing_rules.target_tier is missing; refusing a partial pricing migration';
  END IF;

  SELECT count(*)
    INTO v_invalid_count
    FROM public.pricing_rules
   WHERE target_tier IS NULL
      OR target_tier NOT IN ('both', 'vip', 'wholesale', 'retail');

  IF v_invalid_count > 0 THEN
    RAISE EXCEPTION 'Found % pricing rules with an unsupported target_tier; resolve them explicitly before applying this migration', v_invalid_count;
  END IF;

  ALTER TABLE public.pricing_rules
    DROP CONSTRAINT IF EXISTS pricing_rules_target_tier_check;

  ALTER TABLE public.pricing_rules
    ADD CONSTRAINT pricing_rules_target_tier_check
    CHECK (target_tier IN ('both', 'vip', 'wholesale', 'retail'));
END
$migration$;

-- SOURCE: 20261112001302_vip_customer_tier_preview_label.sql
DO $vip_label$
DECLARE
  v_function regprocedure := to_regprocedure('public.preview_customer_order_pricing(jsonb,text)');
  v_definition text;
  v_old text := 'WHEN ''super_wholesale'' THEN ''جملة الجملة''';
  v_new text := 'WHEN ''vip'' THEN ''جملة الجملة'' WHEN ''super_wholesale'' THEN ''جملة الجملة''';
BEGIN
  IF v_function IS NULL THEN
    RAISE EXCEPTION 'Required RPC public.preview_customer_order_pricing(jsonb,text) is missing';
  END IF;

  v_definition := pg_catalog.pg_get_functiondef(v_function);

  IF pg_catalog.strpos(v_definition, v_new) > 0 THEN
    RETURN;
  END IF;

  IF pg_catalog.strpos(v_definition, v_old) = 0 THEN
    RAISE EXCEPTION 'Expected legacy super_wholesale customer-tier label was not found; refusing to replace an unexpected RPC body';
  END IF;

  v_definition := pg_catalog.replace(v_definition, v_old, v_new);

  IF pg_catalog.strpos(v_definition, v_new) = 0 THEN
    RAISE EXCEPTION 'VIP preview label patch did not produce the expected function body';
  END IF;

  EXECUTE v_definition;
END
$vip_label$;

-- SOURCE: 20261113090000_product_media_safe_read_policy.sql
CREATE OR REPLACE FUNCTION public.can_read_product_media(p_product_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT EXISTS (
    SELECT 1
    FROM public.products AS p
    WHERE p.id = p_product_id
      AND (
        (
          p.status = 'active'
          AND p.organization_id = (
            SELECT c.organization_id
            FROM public.storefront_publication_config AS c
            JOIN public.organizations AS org
              ON org.id = c.organization_id
             AND org.is_active = true
            WHERE c.singleton = true
              AND c.is_enabled = true
            LIMIT 1
          )
        )
        OR (
          auth.uid() IS NOT NULL
          AND p.organization_id = public.current_organization_id()
          AND public.is_staff()
        )
      )
  );
$function$;
REVOKE ALL ON FUNCTION public.can_read_product_media(uuid)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.can_read_product_media(uuid)
  TO anon, authenticated;
DROP POLICY IF EXISTS product_media_tenant_read ON public.product_media;
CREATE POLICY product_media_tenant_read
  ON public.product_media
  FOR SELECT
  TO anon, authenticated
  USING (public.can_read_product_media(product_id));
COMMENT ON FUNCTION public.can_read_product_media(uuid) IS
  'Boolean-only RLS helper: permits media for active products in the enabled public storefront, or staff media in their current tenant. Does not expose tenant or warehouse identifiers.';
DO $assertions$
DECLARE
  v_security_definer boolean;
  v_search_path_locked boolean;
  v_policy_qual text;
  v_rls_enabled boolean;
BEGIN
  SELECT p.prosecdef,
         coalesce(p.proconfig, ARRAY[]::text[]) @> ARRAY['search_path=""']::text[]
    INTO v_security_definer, v_search_path_locked
  FROM pg_catalog.pg_proc AS p
  WHERE p.oid = 'public.can_read_product_media(uuid)'::pg_catalog.regprocedure;

  IF v_security_definer IS DISTINCT FROM true OR v_search_path_locked IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'can_read_product_media must be SECURITY DEFINER with an empty search_path';
  END IF;

  IF NOT pg_catalog.has_function_privilege('anon', 'public.can_read_product_media(uuid)'::regprocedure, 'EXECUTE')
     OR NOT pg_catalog.has_function_privilege('authenticated', 'public.can_read_product_media(uuid)'::regprocedure, 'EXECUTE') THEN
    RAISE EXCEPTION 'browser roles must be able to evaluate the narrow product-media RLS helper';
  END IF;

  IF pg_catalog.has_function_privilege('anon', 'public.public_storefront_organization_id()'::regprocedure, 'EXECUTE')
     OR pg_catalog.has_function_privilege('authenticated', 'public.public_storefront_organization_id()'::regprocedure, 'EXECUTE')
     OR pg_catalog.has_function_privilege('anon', 'public.public_storefront_warehouse_id()'::regprocedure, 'EXECUTE')
     OR pg_catalog.has_function_privilege('authenticated', 'public.public_storefront_warehouse_id()'::regprocedure, 'EXECUTE') THEN
    RAISE EXCEPTION 'internal storefront tenant and warehouse resolvers must remain unavailable to browser roles';
  END IF;

  SELECT pol.qual
    INTO v_policy_qual
  FROM pg_catalog.pg_policies AS pol
  WHERE pol.schemaname = 'public'
    AND pol.tablename = 'product_media'
    AND pol.policyname = 'product_media_tenant_read';

  IF v_policy_qual IS NULL OR pg_catalog.strpos(v_policy_qual, 'can_read_product_media') = 0 THEN
    RAISE EXCEPTION 'product_media RLS policy must use the boolean-only tenant-safe helper';
  END IF;

  SELECT c.relrowsecurity
    INTO v_rls_enabled
  FROM pg_catalog.pg_class AS c
  WHERE c.oid = 'public.product_media'::pg_catalog.regclass;

  IF v_rls_enabled IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'product_media row-level security must remain enabled';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_catalog.pg_policies AS pol
    WHERE pol.schemaname = 'public'
      AND pol.tablename = 'product_media'
      AND pol.policyname = 'tenant_relation_scope_product_media'
      AND pol.permissive = 'RESTRICTIVE'
  ) THEN
    RAISE EXCEPTION 'authenticated product_media tenant relation restriction must remain installed';
  END IF;
END
$assertions$;

-- SOURCE: 20261113110000_storefront_product_reviews.sql
CREATE TABLE public.storefront_product_reviews (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  order_item_id uuid NOT NULL REFERENCES public.order_items(id) ON DELETE CASCADE,
  rating smallint NOT NULL CHECK (rating BETWEEN 1 AND 5),
  title text NOT NULL DEFAULT '' CHECK (pg_catalog.char_length(title) <= 100),
  body text NOT NULL CHECK (pg_catalog.char_length(body) BETWEEN 10 AND 1500),
  moderation_status text NOT NULL DEFAULT 'pending'
    CHECK (moderation_status IN ('pending', 'approved', 'rejected')),
  moderator_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  moderation_note text CHECK (moderation_note IS NULL OR pg_catalog.char_length(moderation_note) <= 500),
  moderated_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT storefront_product_reviews_one_per_customer_product
    UNIQUE (organization_id, customer_id, product_id)
);
GRANT ALL ON TABLE public."storefront_product_reviews" TO service_role;
CREATE INDEX storefront_product_reviews_public_page
  ON public.storefront_product_reviews (organization_id, product_id, created_at DESC, id DESC)
  WHERE moderation_status = 'approved';
CREATE INDEX storefront_product_reviews_moderation_queue
  ON public.storefront_product_reviews (organization_id, created_at, id)
  WHERE moderation_status = 'pending';
ALTER TABLE public.storefront_product_reviews ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.storefront_product_reviews FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.get_storefront_product_reviews(
  p_product_id uuid,
  p_limit integer DEFAULT 8,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.public_storefront_organization_id();
  v_result jsonb;
BEGIN
  IF p_product_id IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 20
     OR p_offset IS NULL OR p_offset < 0 OR p_offset > 10000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid product review page';
  END IF;

  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = p_product_id AND p.organization_id = v_org AND p.status = 'active'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Product is not available in the public storefront';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'average_rating', COALESCE((
      SELECT pg_catalog.round(pg_catalog.avg(r.rating)::numeric, 2)
      FROM public.storefront_product_reviews r
      WHERE r.organization_id = v_org
        AND r.product_id = p_product_id
        AND r.moderation_status = 'approved'
    ), 0),
    'review_count', (
      SELECT pg_catalog.count(*)::integer
      FROM public.storefront_product_reviews r
      WHERE r.organization_id = v_org
        AND r.product_id = p_product_id
        AND r.moderation_status = 'approved'
    ),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id', page.id,
          'rating', page.rating,
          'title', page.title,
          'body', page.body,
          'created_at', page.created_at,
          'verified_purchase', true
        ) ORDER BY page.created_at DESC, page.id DESC
      )
      FROM (
        SELECT r.id, r.rating, r.title, r.body, r.created_at
        FROM public.storefront_product_reviews r
        WHERE r.organization_id = v_org
          AND r.product_id = p_product_id
          AND r.moderation_status = 'approved'
        ORDER BY r.created_at DESC, r.id DESC
        LIMIT p_limit OFFSET p_offset
      ) page
    ), '[]'::jsonb),
    'has_more', (
      SELECT pg_catalog.count(*) > (p_offset + p_limit)
      FROM public.storefront_product_reviews r
      WHERE r.organization_id = v_org
        AND r.product_id = p_product_id
        AND r.moderation_status = 'approved'
    )
  ) INTO v_result;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_product_reviews(uuid, integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_reviews(uuid, integer, integer) TO anon, authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_product_review_context(p_product_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_org uuid;
  v_customer_id uuid;
  v_order_item_id uuid;
  v_order_number text;
  v_delivered_at timestamptz;
  v_review jsonb;
  v_eligible boolean := false;
BEGIN
  IF auth.uid() IS NULL OR p_product_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Customer authentication and product are required';
  END IF;

  SELECT p.id, p.organization_id INTO v_profile_id, v_org
  FROM public.profiles p
  WHERE p.auth_user_id = auth.uid() AND p.is_active = true
  ORDER BY p.created_at, p.id
  LIMIT 1;

  IF v_profile_id IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile_id AND r.role = 'customer'
  ) OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active customer account is required';
  END IF;

  SELECT c.id INTO v_customer_id
  FROM public.customers c
  WHERE c.profile_id = v_profile_id
    AND c.organization_id = v_org
    AND c.status = 'approved'
  ORDER BY c.created_at, c.id
  LIMIT 1;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An approved customer account is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = p_product_id AND p.organization_id = v_org AND p.status = 'active'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Product is not available in this customer organization';
  END IF;

  SELECT oi.id, o.order_number,
         COALESCE((
           SELECT pg_catalog.max(h.created_at)
           FROM public.order_status_history h
           WHERE h.order_id = o.id AND h.to_status = 'delivered'
         ), o.updated_at)
    INTO v_order_item_id, v_order_number, v_delivered_at
  FROM public.order_items oi
  JOIN public.orders o ON o.id = oi.order_id
  WHERE o.organization_id = v_org
    AND o.customer_id = v_customer_id
    AND o.status = 'delivered'
    AND oi.product_id = p_product_id
  ORDER BY COALESCE((SELECT pg_catalog.max(h.created_at) FROM public.order_status_history h WHERE h.order_id = o.id AND h.to_status = 'delivered'), o.updated_at) DESC, oi.id DESC
  LIMIT 1;

  v_eligible := v_order_item_id IS NOT NULL;

  SELECT pg_catalog.jsonb_build_object(
    'id', r.id,
    'rating', r.rating,
    'title', r.title,
    'body', r.body,
    'moderation_status', r.moderation_status,
    'moderation_note', r.moderation_note,
    'created_at', r.created_at,
    'updated_at', r.updated_at
  ) INTO v_review
  FROM public.storefront_product_reviews r
  WHERE r.organization_id = v_org
    AND r.customer_id = v_customer_id
    AND r.product_id = p_product_id
  LIMIT 1;

  RETURN pg_catalog.jsonb_build_object(
    'eligible', v_eligible,
    'order_item_id', v_order_item_id,
    'order_number', v_order_number,
    'delivered_at', v_delivered_at,
    'review', v_review
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_product_review_context(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_product_review_context(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.submit_storefront_product_review(
  p_product_id uuid,
  p_order_item_id uuid,
  p_rating smallint,
  p_title text,
  p_body text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_org uuid;
  v_customer_id uuid;
  v_order_id uuid;
  v_review_id uuid;
  v_clean_title text := pg_catalog.left(pg_catalog.btrim(COALESCE(p_title, '')), 100);
  v_clean_body text := pg_catalog.btrim(COALESCE(p_body, ''));
  v_action text;
  v_previous_rating smallint;
  v_previous_status text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Sign in as a customer before submitting a review';
  END IF;
  IF p_product_id IS NULL OR p_order_item_id IS NULL OR p_rating IS NULL
     OR p_rating < 1 OR p_rating > 5
     OR pg_catalog.char_length(v_clean_body) < 10
     OR pg_catalog.char_length(v_clean_body) > 1500 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Review rating or text is invalid';
  END IF;

  SELECT p.id, p.organization_id INTO v_profile_id, v_org
  FROM public.profiles p
  WHERE p.auth_user_id = auth.uid() AND p.is_active = true
  ORDER BY p.created_at, p.id
  LIMIT 1;

  IF v_profile_id IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile_id AND r.role = 'customer'
  ) OR public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active customer account is required';
  END IF;

  SELECT c.id INTO v_customer_id
  FROM public.customers c
  WHERE c.profile_id = v_profile_id
    AND c.organization_id = v_org
    AND c.status = 'approved'
  ORDER BY c.created_at, c.id
  LIMIT 1;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An approved customer account is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = p_product_id AND p.organization_id = v_org AND p.status = 'active'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Product is not available in this customer organization';
  END IF;

  SELECT o.id INTO v_order_id
  FROM public.orders o
  JOIN public.order_items oi ON oi.order_id = o.id
  WHERE oi.id = p_order_item_id
    AND oi.product_id = p_product_id
    AND o.customer_id = v_customer_id
    AND o.organization_id = v_org
    AND o.status = 'delivered'
  FOR UPDATE OF o;

  IF v_order_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'A delivered order containing this product is required to review it';
  END IF;

  SELECT r.rating, r.moderation_status
    INTO v_previous_rating, v_previous_status
  FROM public.storefront_product_reviews r
  WHERE r.organization_id = v_org
    AND r.customer_id = v_customer_id
    AND r.product_id = p_product_id
  FOR UPDATE;

  IF FOUND THEN
    v_action := 'storefront.product_review.resubmitted';
  ELSE
    v_action := 'storefront.product_review.submitted';
  END IF;

  INSERT INTO public.storefront_product_reviews(
    organization_id, customer_id, profile_id, product_id, order_id, order_item_id,
    rating, title, body, moderation_status, moderator_profile_id, moderation_note,
    moderated_at, updated_at
  )
  VALUES (
    v_org, v_customer_id, v_profile_id, p_product_id, v_order_id, p_order_item_id,
    p_rating, v_clean_title, v_clean_body, 'pending', NULL, NULL, NULL, pg_catalog.now()
  )
  ON CONFLICT (organization_id, customer_id, product_id)
  DO UPDATE SET
    profile_id = EXCLUDED.profile_id,
    order_id = EXCLUDED.order_id,
    order_item_id = EXCLUDED.order_item_id,
    rating = EXCLUDED.rating,
    title = EXCLUDED.title,
    body = EXCLUDED.body,
    moderation_status = 'pending',
    moderator_profile_id = NULL,
    moderation_note = NULL,
    moderated_at = NULL,
    updated_at = pg_catalog.now()
  RETURNING id INTO v_review_id;

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  )
  VALUES (
    v_org, v_profile_id, v_action, 'storefront_product_review', v_review_id,
    pg_catalog.jsonb_build_object(
      'rating', v_previous_rating,
      'moderation_status', v_previous_status
    ),
    pg_catalog.jsonb_build_object(
      'rating', p_rating,
      'moderation_status', 'pending',
      'verified_purchase', true
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_review_id,
    'moderation_status', 'pending',
    'message', 'تم إرسال تقييمك للمراجعة قبل نشره'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.submit_storefront_product_review(uuid, uuid, smallint, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_storefront_product_review(uuid, uuid, smallint, text, text) TO authenticated;
CREATE OR REPLACE FUNCTION public.list_pending_storefront_product_reviews(p_limit integer DEFAULT 50)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Authentication is required';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile_id AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile_id AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Administrator or manager permission is required';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Review queue limit must be between 1 and 100';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id', page.id,
      'product_id', page.product_id,
      'product_name', page.product_name,
      'item_code', page.item_code,
      'order_number', page.order_number,
      'rating', page.rating,
      'title', page.title,
      'body', page.body,
      'created_at', page.created_at
    ) ORDER BY page.created_at, page.id
  ), '[]'::jsonb)
  INTO v_result
  FROM (
    SELECT r.id, r.product_id, p.name AS product_name, p.item_code,
           o.order_number, r.rating, r.title, r.body, r.created_at
    FROM public.storefront_product_reviews r
    JOIN public.products p ON p.id = r.product_id AND p.organization_id = v_org
    JOIN public.orders o ON o.id = r.order_id AND o.organization_id = v_org
    WHERE r.organization_id = v_org AND r.moderation_status = 'pending'
    ORDER BY r.created_at, r.id
    LIMIT p_limit
  ) page;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.list_pending_storefront_product_reviews(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_pending_storefront_product_reviews(integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.moderate_storefront_product_review(
  p_review_id uuid,
  p_decision text,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_org uuid;
  v_old_status text;
  v_new_status text;
  v_note text := pg_catalog.left(pg_catalog.btrim(COALESCE(p_note, '')), 500);
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Authentication is required';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile_id AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile_id AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Administrator or manager permission is required';
  END IF;

  IF p_review_id IS NULL OR p_decision IS NULL OR p_decision NOT IN ('approve', 'reject')
     OR (p_decision = 'reject' AND v_note = '') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Review decision and rejection reason are required';
  END IF;

  v_new_status := CASE WHEN p_decision = 'approve' THEN 'approved' ELSE 'rejected' END;

  SELECT r.moderation_status INTO v_old_status
  FROM public.storefront_product_reviews r
  WHERE r.id = p_review_id AND r.organization_id = v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Review not found in the current organization';
  END IF;
  IF v_old_status <> 'pending' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Only pending reviews can be moderated';
  END IF;

  UPDATE public.storefront_product_reviews
  SET moderation_status = v_new_status,
      moderator_profile_id = v_profile_id,
      moderation_note = NULLIF(v_note, ''),
      moderated_at = pg_catalog.now(),
      updated_at = pg_catalog.now()
  WHERE id = p_review_id AND organization_id = v_org;

  INSERT INTO public.audit_logs(
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  )
  VALUES (
    v_org, v_profile_id, 'storefront.product_review.moderated', 'storefront_product_review', p_review_id,
    pg_catalog.jsonb_build_object('moderation_status', v_old_status),
    pg_catalog.jsonb_build_object('moderation_status', v_new_status, 'note_present', v_note <> '')
  );

  RETURN pg_catalog.jsonb_build_object('id', p_review_id, 'moderation_status', v_new_status);
END;
$function$;
REVOKE ALL ON FUNCTION public.moderate_storefront_product_review(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.moderate_storefront_product_review(uuid, text, text) TO authenticated;
COMMENT ON TABLE public.storefront_product_reviews IS
  'One source-linked customer review per product. Submit is permitted only from a delivered order item; public reads expose approved reviews only. Browser table access is denied and all mutations are audited.';

-- SOURCE: 20261113130000_storefront_product_questions.sql
CREATE TABLE public.storefront_product_questions (
  id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE CASCADE,
  question_text text NOT NULL CHECK (pg_catalog.char_length(question_text) BETWEEN 10 AND 800),
  answer_text text CHECK (answer_text IS NULL OR pg_catalog.char_length(answer_text) BETWEEN 5 AND 1500),
  moderation_status text NOT NULL DEFAULT 'pending'
    CHECK (moderation_status IN ('pending', 'answered', 'rejected')),
  verified_purchase boolean NOT NULL DEFAULT false,
  moderator_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  moderation_note text CHECK (moderation_note IS NULL OR pg_catalog.char_length(moderation_note) BETWEEN 5 AND 500),
  moderated_at timestamptz,
  answered_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CHECK ((moderation_status = 'answered') = (answered_at IS NOT NULL)),
  CHECK ((moderation_status = 'rejected') = (moderation_note IS NOT NULL)),
  CHECK ((moderation_status = 'answered') = (answer_text IS NOT NULL))
);
GRANT ALL ON TABLE public."storefront_product_questions" TO service_role;
CREATE INDEX storefront_product_questions_public_page
  ON public.storefront_product_questions (organization_id, product_id, answered_at DESC, id DESC)
  WHERE moderation_status = 'answered';
CREATE INDEX storefront_product_questions_moderation_queue
  ON public.storefront_product_questions (organization_id, created_at, id)
  WHERE moderation_status = 'pending';
CREATE INDEX storefront_product_questions_customer_history
  ON public.storefront_product_questions (organization_id, customer_id, product_id, created_at DESC, id DESC);
ALTER TABLE public.storefront_product_questions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.storefront_product_questions FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.get_storefront_product_questions(
  p_product_id uuid,
  p_limit integer DEFAULT 8,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.public_storefront_organization_id();
  v_total bigint;
  v_items jsonb;
BEGIN
  IF p_product_id IS NULL OR p_limit IS NULL OR p_limit < 1 OR p_limit > 20
     OR p_offset IS NULL OR p_offset < 0 OR p_offset > 10000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Invalid product question page';
  END IF;

  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = p_product_id AND p.organization_id = v_org AND p.status = 'active'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Product is not available in the public storefront';
  END IF;

  SELECT pg_catalog.count(*) INTO v_total
  FROM public.storefront_product_questions q
  WHERE q.organization_id = v_org
    AND q.product_id = p_product_id
    AND q.moderation_status = 'answered';

  SELECT COALESCE(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id', page.id,
      'question_text', page.question_text,
      'answer_text', page.answer_text,
      'verified_purchase', page.verified_purchase,
      'created_at', page.created_at,
      'answered_at', page.answered_at
    ) ORDER BY page.answered_at DESC, page.id DESC
  ), '[]'::jsonb)
  INTO v_items
  FROM (
    SELECT q.id, q.question_text, q.answer_text, q.verified_purchase, q.created_at, q.answered_at
    FROM public.storefront_product_questions q
    WHERE q.organization_id = v_org
      AND q.product_id = p_product_id
      AND q.moderation_status = 'answered'
    ORDER BY q.answered_at DESC, q.id DESC
    LIMIT p_limit OFFSET p_offset
  ) page;

  RETURN pg_catalog.jsonb_build_object(
    'question_count', v_total,
    'items', v_items,
    'has_more', p_offset + pg_catalog.jsonb_array_length(v_items) < v_total
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_product_questions(uuid, integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_questions(uuid, integer, integer) TO anon, authenticated;
CREATE OR REPLACE FUNCTION public.get_customer_product_questions_context(p_product_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_org uuid;
  v_customer_id uuid;
  v_items jsonb;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Authentication is required';
  END IF;

  SELECT p.id, p.organization_id INTO v_profile_id, v_org
  FROM public.profiles p
  WHERE p.auth_user_id = auth.uid() AND p.is_active = true
  ORDER BY p.created_at, p.id
  LIMIT 1;

  IF v_profile_id IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile_id AND r.role = 'customer'
  ) OR COALESCE(public.is_staff(), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active customer account is required';
  END IF;

  SELECT c.id INTO v_customer_id
  FROM public.customers c
  WHERE c.profile_id = v_profile_id
    AND c.organization_id = v_org
    AND c.status = 'approved'
  ORDER BY c.created_at, c.id
  LIMIT 1;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An approved customer account is required';
  END IF;

  IF p_product_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = p_product_id AND p.organization_id = v_org AND p.status = 'active'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Product is not available in this customer organization';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id', page.id,
      'question_text', page.question_text,
      'answer_text', page.answer_text,
      'moderation_status', page.moderation_status,
      'moderation_note', page.moderation_note,
      'verified_purchase', page.verified_purchase,
      'created_at', page.created_at,
      'updated_at', page.updated_at,
      'answered_at', page.answered_at
    ) ORDER BY page.created_at DESC, page.id DESC
  ), '[]'::jsonb)
  INTO v_items
  FROM (
    SELECT q.id, q.question_text, q.answer_text, q.moderation_status,
           q.moderation_note, q.verified_purchase, q.created_at, q.updated_at, q.answered_at
    FROM public.storefront_product_questions q
    WHERE q.organization_id = v_org
      AND q.customer_id = v_customer_id
      AND q.product_id = p_product_id
    ORDER BY q.created_at DESC, q.id DESC
    LIMIT 50
  ) page;

  RETURN pg_catalog.jsonb_build_object('items', v_items);
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_product_questions_context(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_product_questions_context(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.submit_storefront_product_question(
  p_product_id uuid,
  p_question_text text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid;
  v_org uuid;
  v_customer_id uuid;
  v_question_id uuid;
  v_question text := pg_catalog.btrim(COALESCE(p_question_text, ''));
  v_verified_purchase boolean := false;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Sign in as a customer before submitting a product question';
  END IF;

  IF p_product_id IS NULL OR pg_catalog.char_length(v_question) < 10
     OR pg_catalog.char_length(v_question) > 800 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Product question must contain between 10 and 800 characters';
  END IF;

  SELECT p.id, p.organization_id INTO v_profile_id, v_org
  FROM public.profiles p
  WHERE p.auth_user_id = auth.uid() AND p.is_active = true
  ORDER BY p.created_at, p.id
  LIMIT 1;

  IF v_profile_id IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile_id AND r.role = 'customer'
  ) OR COALESCE(public.is_staff(), false) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active customer account is required';
  END IF;

  SELECT c.id INTO v_customer_id
  FROM public.customers c
  WHERE c.profile_id = v_profile_id
    AND c.organization_id = v_org
    AND c.status = 'approved'
  ORDER BY c.created_at, c.id
  LIMIT 1;

  IF v_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An approved customer account is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.products p
    WHERE p.id = p_product_id AND p.organization_id = v_org AND p.status = 'active'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Product is not available in this customer organization';
  END IF;

  SELECT EXISTS (
    SELECT 1
    FROM public.orders o
    JOIN public.order_items oi ON oi.order_id = o.id
    WHERE o.organization_id = v_org
      AND o.customer_id = v_customer_id
      AND o.status = 'delivered'
      AND oi.product_id = p_product_id
  ) INTO v_verified_purchase;

  INSERT INTO public.storefront_product_questions (
    organization_id, customer_id, profile_id, product_id, question_text, verified_purchase
  ) VALUES (
    v_org, v_customer_id, v_profile_id, p_product_id, v_question, v_verified_purchase
  )
  RETURNING id INTO v_question_id;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_profile_id, 'storefront.product_question.submitted', 'storefront_product_question', v_question_id,
    NULL,
    pg_catalog.jsonb_build_object('product_id', p_product_id, 'verified_purchase', v_verified_purchase)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_question_id,
    'moderation_status', 'pending',
    'message', 'تم إرسال سؤالك إلى فريق المتجر للمراجعة والإجابة'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.submit_storefront_product_question(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_storefront_product_question(uuid, text) TO authenticated;
CREATE OR REPLACE FUNCTION public.list_pending_storefront_product_questions(p_limit integer DEFAULT 50)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Authentication is required';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile_id AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile_id AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Administrator or manager permission is required';
  END IF;
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Question queue limit must be between 1 and 100';
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'id', page.id,
      'product_id', page.product_id,
      'product_name', page.product_name,
      'item_code', page.item_code,
      'question_text', page.question_text,
      'verified_purchase', page.verified_purchase,
      'created_at', page.created_at
    ) ORDER BY page.created_at, page.id
  ), '[]'::jsonb)
  INTO v_result
  FROM (
    SELECT q.id, q.product_id, p.name AS product_name, p.item_code,
           q.question_text, q.verified_purchase, q.created_at
    FROM public.storefront_product_questions q
    JOIN public.products p ON p.id = q.product_id AND p.organization_id = v_org
    WHERE q.organization_id = v_org AND q.moderation_status = 'pending'
    ORDER BY q.created_at, q.id
    LIMIT p_limit
  ) page;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.list_pending_storefront_product_questions(integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_pending_storefront_product_questions(integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.moderate_storefront_product_question(
  p_question_id uuid,
  p_decision text,
  p_answer text DEFAULT NULL,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile_id uuid := public.current_profile_id();
  v_org uuid;
  v_old_status text;
  v_new_status text;
  v_answer text := pg_catalog.btrim(COALESCE(p_answer, ''));
  v_note text := pg_catalog.left(pg_catalog.btrim(COALESCE(p_note, '')), 500);
BEGIN
  IF auth.uid() IS NULL OR v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Authentication is required';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile_id AND p.auth_user_id = auth.uid() AND p.is_active = true;

  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_profile_id AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Administrator or manager permission is required';
  END IF;

  IF p_question_id IS NULL OR p_decision IS NULL OR p_decision NOT IN ('answer', 'reject')
     OR (p_decision = 'answer' AND pg_catalog.char_length(v_answer) NOT BETWEEN 5 AND 1500)
     OR (p_decision = 'reject' AND pg_catalog.char_length(v_note) NOT BETWEEN 5 AND 500) THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Question decision requires a valid public answer or a rejection reason';
  END IF;

  v_new_status := CASE WHEN p_decision = 'answer' THEN 'answered' ELSE 'rejected' END;

  SELECT q.moderation_status INTO v_old_status
  FROM public.storefront_product_questions q
  WHERE q.id = p_question_id AND q.organization_id = v_org
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Question not found in the current organization';
  END IF;
  IF v_old_status <> 'pending' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'Only pending product questions can be answered or rejected';
  END IF;

  UPDATE public.storefront_product_questions
  SET moderation_status = v_new_status,
      answer_text = CASE WHEN p_decision = 'answer' THEN v_answer ELSE NULL END,
      moderation_note = CASE WHEN p_decision = 'reject' THEN v_note ELSE NULL END,
      moderator_profile_id = v_profile_id,
      moderated_at = pg_catalog.now(),
      answered_at = CASE WHEN p_decision = 'answer' THEN pg_catalog.now() ELSE NULL END,
      updated_at = pg_catalog.now()
  WHERE id = p_question_id AND organization_id = v_org;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_org, v_profile_id,
    CASE WHEN p_decision = 'answer' THEN 'storefront.product_question.answered' ELSE 'storefront.product_question.rejected' END,
    'storefront_product_question', p_question_id,
    pg_catalog.jsonb_build_object('moderation_status', v_old_status),
    pg_catalog.jsonb_build_object(
      'moderation_status', v_new_status,
      'answer_present', p_decision = 'answer',
      'rejection_note_present', p_decision = 'reject'
    )
  );

  RETURN pg_catalog.jsonb_build_object('id', p_question_id, 'moderation_status', v_new_status);
END;
$function$;
REVOKE ALL ON FUNCTION public.moderate_storefront_product_question(uuid, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.moderate_storefront_product_question(uuid, text, text, text) TO authenticated;
COMMENT ON TABLE public.storefront_product_questions IS
  'Tenant-scoped customer product questions. Customers submit through SECURITY DEFINER RPCs; public reads expose answered questions only; manager answers/rejections are actor-audited. Browser table access is denied.';

-- SOURCE: 20261114010000_executive_receivable_customer_identity.sql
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

-- SOURCE: 20261114090000_ai_prompt_governance_persistence.sql
CREATE SCHEMA IF NOT EXISTS extensions;
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA extensions;
CREATE TABLE public.ai_prompt_versions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  prompt_key text NOT NULL
    CHECK (prompt_key ~ '^[a-z][a-z0-9_.-]{1,79}$'),
  version integer NOT NULL CHECK (version BETWEEN 1 AND 2147483647),
  content text NOT NULL
    CHECK (char_length(content) BETWEEN 16 AND 8000 AND btrim(content) = content),
  content_sha256 text NOT NULL
    CHECK (content_sha256 ~ '^[a-f0-9]{64}$'),
  status text NOT NULL DEFAULT 'DRAFT'
    CHECK (status IN ('DRAFT','PENDING_APPROVAL','APPROVED','ACTIVE','REJECTED','RETIRED')),
  created_by_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  submitted_at timestamptz,
  approved_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  approved_at timestamptz,
  rejected_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE RESTRICT,
  rejected_at timestamptz,
  decision_reason text,
  activated_at timestamptz,
  deactivated_at timestamptz,
  retired_at timestamptz,
  UNIQUE (organization_id, prompt_key, version)
);
GRANT ALL ON TABLE public."ai_prompt_versions" TO service_role;
CREATE INDEX ai_prompt_versions_org_key_created_idx
  ON public.ai_prompt_versions(organization_id, prompt_key, created_at DESC);
CREATE INDEX ai_prompt_versions_org_status_created_idx
  ON public.ai_prompt_versions(organization_id, status, created_at DESC);
CREATE UNIQUE INDEX ai_prompt_versions_one_active_per_key_uidx
  ON public.ai_prompt_versions(organization_id, prompt_key)
  WHERE status = 'ACTIVE';
CREATE TABLE public.ai_prompt_audit_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  prompt_version_id uuid NOT NULL REFERENCES public.ai_prompt_versions(id) ON DELETE RESTRICT,
  prompt_key text NOT NULL CHECK (prompt_key ~ '^[a-z][a-z0-9_.-]{1,79}$'),
  version integer NOT NULL CHECK (version BETWEEN 1 AND 2147483647),
  command_id uuid NOT NULL,
  action text NOT NULL
    CHECK (action IN ('CREATED','SUBMITTED_FOR_APPROVAL','APPROVED','REJECTED','ACTIVATED','DEACTIVATED','RETIRED')),
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  previous_status text CHECK (previous_status IS NULL OR previous_status IN ('DRAFT','PENDING_APPROVAL','APPROVED','ACTIVE','REJECTED','RETIRED')),
  next_status text NOT NULL CHECK (next_status IN ('DRAFT','PENDING_APPROVAL','APPROVED','ACTIVE','REJECTED','RETIRED')),
  reason text CHECK (reason IS NULL OR char_length(reason) BETWEEN 3 AND 500),
  occurred_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  UNIQUE (organization_id, command_id, action)
);
GRANT ALL ON TABLE public."ai_prompt_audit_events" TO service_role;
CREATE INDEX ai_prompt_audit_org_version_time_idx
  ON public.ai_prompt_audit_events(organization_id, prompt_version_id, occurred_at DESC);
CREATE INDEX ai_prompt_audit_org_time_idx
  ON public.ai_prompt_audit_events(organization_id, occurred_at DESC);
ALTER TABLE public.ai_prompt_versions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.ai_prompt_audit_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.ai_prompt_versions FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE public.ai_prompt_audit_events FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON TABLE public.ai_prompt_versions TO authenticated;
GRANT SELECT ON TABLE public.ai_prompt_audit_events TO authenticated;
CREATE POLICY ai_prompt_versions_admin_same_org_read
  ON public.ai_prompt_versions FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND public.current_profile_id() IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id = p.id
      WHERE p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.organization_id = public.current_organization_id()
        AND p.is_active = true
        AND r.role = 'admin'
    )
  );
CREATE POLICY ai_prompt_audit_admin_same_org_read
  ON public.ai_prompt_audit_events FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND public.current_profile_id() IS NOT NULL
    AND EXISTS (
      SELECT 1 FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id = p.id
      WHERE p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.organization_id = public.current_organization_id()
        AND p.is_active = true
        AND r.role = 'admin'
    )
  );
CREATE OR REPLACE FUNCTION public.guard_ai_prompt_version_immutability()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt versions cannot be deleted';
  END IF;

  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.prompt_key IS DISTINCT FROM OLD.prompt_key
     OR NEW.version IS DISTINCT FROM OLD.version
     OR NEW.content IS DISTINCT FROM OLD.content
     OR NEW.content_sha256 IS DISTINCT FROM OLD.content_sha256
     OR NEW.created_by_profile_id IS DISTINCT FROM OLD.created_by_profile_id
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version identity and content are immutable';
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NOT (
      (OLD.status = 'DRAFT' AND NEW.status = 'PENDING_APPROVAL' AND NEW.submitted_at IS NOT NULL)
      OR (OLD.status = 'PENDING_APPROVAL' AND NEW.status = 'APPROVED' AND NEW.approved_by_profile_id IS NOT NULL AND NEW.approved_at IS NOT NULL)
      OR (OLD.status = 'PENDING_APPROVAL' AND NEW.status = 'REJECTED' AND NEW.rejected_by_profile_id IS NOT NULL AND NEW.rejected_at IS NOT NULL)
      OR (OLD.status = 'APPROVED' AND NEW.status = 'ACTIVE' AND NEW.activated_at IS NOT NULL)
      OR (OLD.status = 'ACTIVE' AND NEW.status = 'APPROVED' AND NEW.deactivated_at IS NOT NULL)
      OR (OLD.status IN ('DRAFT','APPROVED','REJECTED') AND NEW.status = 'RETIRED' AND NEW.retired_at IS NOT NULL)
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt lifecycle transition is invalid';
    END IF;
  ELSE
    IF NEW.submitted_at IS DISTINCT FROM OLD.submitted_at
       OR NEW.approved_by_profile_id IS DISTINCT FROM OLD.approved_by_profile_id
       OR NEW.approved_at IS DISTINCT FROM OLD.approved_at
       OR NEW.rejected_by_profile_id IS DISTINCT FROM OLD.rejected_by_profile_id
       OR NEW.rejected_at IS DISTINCT FROM OLD.rejected_at
       OR NEW.activated_at IS DISTINCT FROM OLD.activated_at
       OR NEW.deactivated_at IS DISTINCT FROM OLD.deactivated_at
       OR NEW.retired_at IS DISTINCT FROM OLD.retired_at
       OR NEW.decision_reason IS DISTINCT FROM OLD.decision_reason THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt lifecycle metadata must change with a status transition';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_ai_prompt_version_immutability() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER ai_prompt_versions_immutable
  BEFORE UPDATE OR DELETE ON public.ai_prompt_versions
  FOR EACH ROW EXECUTE FUNCTION public.guard_ai_prompt_version_immutability();
CREATE OR REPLACE FUNCTION public.guard_ai_prompt_audit_append_only()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt audit history is append-only';
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_ai_prompt_audit_append_only() FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER ai_prompt_audit_append_only
  BEFORE UPDATE OR DELETE ON public.ai_prompt_audit_events
  FOR EACH ROW EXECUTE FUNCTION public.guard_ai_prompt_audit_append_only();
CREATE OR REPLACE FUNCTION public.ai_prompt_admin_context()
RETURNS TABLE(actor_profile_id uuid, organization_id uuid)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
BEGIN
  IF auth.uid() IS NULL OR public.current_auth_session_id() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'a live authenticated session is required';
  END IF;

  v_actor := public.current_profile_id();
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_actor
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true;

  IF v_actor IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = v_actor AND r.role = 'admin'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active organization administrator required';
  END IF;

  RETURN QUERY SELECT v_actor, v_org;
END;
$function$;
REVOKE ALL ON FUNCTION public.ai_prompt_admin_context() FROM PUBLIC, anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION public.validate_ai_prompt_content(p_content text)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_content text := btrim(coalesce(p_content, ''));
BEGIN
  IF char_length(v_content) < 16 OR char_length(v_content) > 8000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt content length is invalid';
  END IF;

  IF v_content ~* 'Bearer[[:space:]]+[A-Za-z0-9._~+/-]{16,}'
     OR v_content ~* 'sk-(proj|live|test|svcacct)?-?[A-Za-z0-9_-]{16,}'
     OR v_content ~* 'AIza[0-9A-Za-z_-]{30,}'
     OR v_content ~* '(api[_ -]?key|service[_ -]?role|secret|password|access[_ -]?token)[[:space:]]*[:=][[:space:]]*["'']?[A-Za-z0-9._~+/-]{8,}'
     OR v_content ~ '-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----'
     OR v_content ~* '[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}'
     OR v_content ~* '\m[A-Z]{2}[0-9]{2}([[:space:]-]?[A-Z0-9]){11,30}\M'
     OR v_content ~* '(^|[^0-9])[+]?[0-9][0-9[:space:]().-]{7,}[0-9]([^0-9]|$)' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt content contains a credential or personal-data pattern';
  END IF;

  RETURN v_content;
END;
$function$;
REVOKE ALL ON FUNCTION public.validate_ai_prompt_content(text) FROM PUBLIC, anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION public.list_ai_prompt_versions(
  p_prompt_key text DEFAULT NULL,
  p_status text DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_items jsonb;
  v_total bigint;
  v_limit integer := coalesce(p_limit, 50);
  v_offset integer := coalesce(p_offset, 0);
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;

  IF p_prompt_key IS NOT NULL AND p_prompt_key !~ '^[a-z][a-z0-9_.-]{1,79}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt key is invalid';
  END IF;
  IF p_status IS NOT NULL AND p_status NOT IN ('DRAFT','PENDING_APPROVAL','APPROVED','ACTIVE','REJECTED','RETIRED') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt status filter is invalid';
  END IF;
  IF v_limit < 1 OR v_limit > 100 OR v_offset < 0 OR v_offset > 10000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt page bounds are invalid';
  END IF;

  SELECT count(*) INTO v_total
  FROM public.ai_prompt_versions v
  WHERE v.organization_id = v_org
    AND (p_prompt_key IS NULL OR v.prompt_key = p_prompt_key)
    AND (p_status IS NULL OR v.status = p_status);

  SELECT coalesce(jsonb_agg(to_jsonb(page_row) ORDER BY page_row.created_at DESC, page_row.prompt_key, page_row.version DESC), '[]'::jsonb)
  INTO v_items
  FROM (
    SELECT v.*
    FROM public.ai_prompt_versions v
    WHERE v.organization_id = v_org
      AND (p_prompt_key IS NULL OR v.prompt_key = p_prompt_key)
      AND (p_status IS NULL OR v.status = p_status)
    ORDER BY v.created_at DESC, v.prompt_key, v.version DESC
    LIMIT v_limit OFFSET v_offset
  ) page_row;

  RETURN pg_catalog.jsonb_build_object('items', v_items, 'total', v_total, 'limit', v_limit, 'offset', v_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.list_ai_prompt_versions(text, text, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_ai_prompt_versions(text, text, integer, integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_ai_prompt_draft(
  p_prompt_key text,
  p_content text,
  p_command_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_key text := btrim(coalesce(p_prompt_key, ''));
  v_content text;
  v_hash text;
  v_next_version bigint;
  v_version public.ai_prompt_versions%ROWTYPE;
  v_event public.ai_prompt_audit_events%ROWTYPE;
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;

  IF v_key !~ '^[a-z][a-z0-9_.-]{1,79}$' OR p_command_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt draft identity is invalid';
  END IF;
  v_content := public.validate_ai_prompt_content(p_content);
  v_hash := pg_catalog.encode(extensions.digest(pg_catalog.convert_to(v_content, 'UTF8'), 'sha256'), 'hex');

  PERFORM 1 FROM public.organizations o WHERE o.id = v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'prompt organization is unavailable';
  END IF;

  SELECT v.* INTO v_version
  FROM public.ai_prompt_audit_events e
  JOIN public.ai_prompt_versions v ON v.id = e.prompt_version_id
  WHERE e.organization_id = v_org AND e.command_id = p_command_id AND e.action = 'CREATED';
  IF FOUND THEN
    IF v_version.prompt_key <> v_key OR v_version.content_sha256 <> v_hash OR v_version.created_by_profile_id <> v_actor THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'AI prompt command id was already used for a different draft';
    END IF;
    SELECT e.* INTO v_event FROM public.ai_prompt_audit_events e
    WHERE e.organization_id = v_org AND e.command_id = p_command_id AND e.action = 'CREATED';
    RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', true);
  END IF;

  SELECT coalesce(max(v.version::bigint), 0) + 1 INTO v_next_version
  FROM public.ai_prompt_versions v
  WHERE v.organization_id = v_org AND v.prompt_key = v_key;
  IF v_next_version > 2147483647 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt version sequence is exhausted';
  END IF;

  INSERT INTO public.ai_prompt_versions(
    organization_id, prompt_key, version, content, content_sha256, status, created_by_profile_id
  ) VALUES (
    v_org, v_key, v_next_version::integer, v_content, v_hash, 'DRAFT', v_actor
  ) RETURNING * INTO v_version;

  INSERT INTO public.ai_prompt_audit_events(
    organization_id, prompt_version_id, prompt_key, version, command_id, action,
    actor_profile_id, previous_status, next_status
  ) VALUES (
    v_org, v_version.id, v_key, v_next_version, p_command_id, 'CREATED',
    v_actor, NULL, 'DRAFT'
  ) RETURNING * INTO v_event;

  RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', false);
END;
$function$;
REVOKE ALL ON FUNCTION public.create_ai_prompt_draft(text, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_ai_prompt_draft(text, text, uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.submit_ai_prompt_version(
  p_version_id uuid,
  p_command_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_version public.ai_prompt_versions%ROWTYPE;
  v_event public.ai_prompt_audit_events%ROWTYPE;
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;
  IF p_version_id IS NULL OR p_command_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt submission identity is invalid';
  END IF;

  PERFORM 1 FROM public.organizations o WHERE o.id = v_org FOR UPDATE;
  SELECT v.* INTO v_version FROM public.ai_prompt_versions v
  WHERE v.id = p_version_id AND v.organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version is unavailable in this organization';
  END IF;

  SELECT e.* INTO v_event FROM public.ai_prompt_audit_events e
  WHERE e.organization_id = v_org AND e.command_id = p_command_id AND e.action = 'SUBMITTED_FOR_APPROVAL';
  IF FOUND THEN
    IF v_event.prompt_version_id <> p_version_id THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'AI prompt command id was already used for another submission';
    END IF;
    IF v_event.actor_profile_id <> v_actor THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt submission replay belongs to another administrator';
    END IF;
    RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', true);
  END IF;

  IF v_version.status <> 'DRAFT' OR v_version.created_by_profile_id <> v_actor THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'only the prompt creator may submit a draft';
  END IF;

  UPDATE public.ai_prompt_versions
  SET status = 'PENDING_APPROVAL', submitted_at = pg_catalog.clock_timestamp()
  WHERE id = v_version.id
  RETURNING * INTO v_version;

  INSERT INTO public.ai_prompt_audit_events(
    organization_id, prompt_version_id, prompt_key, version, command_id, action,
    actor_profile_id, previous_status, next_status
  ) VALUES (
    v_org, v_version.id, v_version.prompt_key, v_version.version, p_command_id, 'SUBMITTED_FOR_APPROVAL',
    v_actor, 'DRAFT', 'PENDING_APPROVAL'
  ) RETURNING * INTO v_event;

  RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', false);
END;
$function$;
REVOKE ALL ON FUNCTION public.submit_ai_prompt_version(uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.submit_ai_prompt_version(uuid, uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.approve_ai_prompt_version(
  p_version_id uuid,
  p_command_id uuid,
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
  v_version public.ai_prompt_versions%ROWTYPE;
  v_event public.ai_prompt_audit_events%ROWTYPE;
  v_reason text := btrim(coalesce(p_reason, ''));
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;
  IF p_version_id IS NULL OR p_command_id IS NULL OR char_length(v_reason) < 3 OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt approval requires a version, command id and reason';
  END IF;

  PERFORM 1 FROM public.organizations o WHERE o.id = v_org FOR UPDATE;
  SELECT v.* INTO v_version FROM public.ai_prompt_versions v
  WHERE v.id = p_version_id AND v.organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version is unavailable in this organization';
  END IF;

  SELECT e.* INTO v_event FROM public.ai_prompt_audit_events e
  WHERE e.organization_id = v_org AND e.command_id = p_command_id AND e.action = 'APPROVED';
  IF FOUND THEN
    IF v_event.prompt_version_id <> p_version_id OR v_event.actor_profile_id <> v_actor OR v_event.reason <> v_reason THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'AI prompt command id was already used for another approval';
    END IF;
    RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', true);
  END IF;

  IF v_version.status <> 'PENDING_APPROVAL' OR v_version.created_by_profile_id = v_actor THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'prompt approval requires a different administrator from the creator';
  END IF;

  UPDATE public.ai_prompt_versions
  SET status = 'APPROVED',
      approved_by_profile_id = v_actor,
      approved_at = pg_catalog.clock_timestamp(),
      decision_reason = v_reason
  WHERE id = v_version.id
  RETURNING * INTO v_version;

  INSERT INTO public.ai_prompt_audit_events(
    organization_id, prompt_version_id, prompt_key, version, command_id, action,
    actor_profile_id, previous_status, next_status, reason
  ) VALUES (
    v_org, v_version.id, v_version.prompt_key, v_version.version, p_command_id, 'APPROVED',
    v_actor, 'PENDING_APPROVAL', 'APPROVED', v_reason
  ) RETURNING * INTO v_event;

  RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', false);
END;
$function$;
REVOKE ALL ON FUNCTION public.approve_ai_prompt_version(uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_ai_prompt_version(uuid, uuid, text) TO authenticated;
CREATE OR REPLACE FUNCTION public.reject_ai_prompt_version(
  p_version_id uuid,
  p_command_id uuid,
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
  v_version public.ai_prompt_versions%ROWTYPE;
  v_event public.ai_prompt_audit_events%ROWTYPE;
  v_reason text := btrim(coalesce(p_reason, ''));
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;
  IF p_version_id IS NULL OR p_command_id IS NULL OR char_length(v_reason) < 3 OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt rejection requires a version, command id and reason';
  END IF;

  PERFORM 1 FROM public.organizations o WHERE o.id = v_org FOR UPDATE;
  SELECT v.* INTO v_version FROM public.ai_prompt_versions v
  WHERE v.id = p_version_id AND v.organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version is unavailable in this organization';
  END IF;

  SELECT e.* INTO v_event FROM public.ai_prompt_audit_events e
  WHERE e.organization_id = v_org AND e.command_id = p_command_id AND e.action = 'REJECTED';
  IF FOUND THEN
    IF v_event.prompt_version_id <> p_version_id OR v_event.actor_profile_id <> v_actor OR v_event.reason <> v_reason THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'AI prompt command id was already used for another rejection';
    END IF;
    RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', true);
  END IF;

  IF v_version.status <> 'PENDING_APPROVAL' OR v_version.created_by_profile_id = v_actor THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'prompt rejection requires a different administrator from the creator';
  END IF;

  UPDATE public.ai_prompt_versions
  SET status = 'REJECTED',
      rejected_by_profile_id = v_actor,
      rejected_at = pg_catalog.clock_timestamp(),
      decision_reason = v_reason
  WHERE id = v_version.id
  RETURNING * INTO v_version;

  INSERT INTO public.ai_prompt_audit_events(
    organization_id, prompt_version_id, prompt_key, version, command_id, action,
    actor_profile_id, previous_status, next_status, reason
  ) VALUES (
    v_org, v_version.id, v_version.prompt_key, v_version.version, p_command_id, 'REJECTED',
    v_actor, 'PENDING_APPROVAL', 'REJECTED', v_reason
  ) RETURNING * INTO v_event;

  RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', false);
END;
$function$;
REVOKE ALL ON FUNCTION public.reject_ai_prompt_version(uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reject_ai_prompt_version(uuid, uuid, text) TO authenticated;
CREATE OR REPLACE FUNCTION public.activate_ai_prompt_version(
  p_version_id uuid,
  p_command_id uuid,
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
  v_version public.ai_prompt_versions%ROWTYPE;
  v_prior public.ai_prompt_versions%ROWTYPE;
  v_event public.ai_prompt_audit_events%ROWTYPE;
  v_prior_event public.ai_prompt_audit_events%ROWTYPE;
  v_events jsonb := '[]'::jsonb;
  v_reason text := btrim(coalesce(p_reason, ''));
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;
  IF p_version_id IS NULL OR p_command_id IS NULL OR char_length(v_reason) < 3 OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt activation requires a version, command id and reason';
  END IF;

  PERFORM 1 FROM public.organizations o WHERE o.id = v_org FOR UPDATE;
  SELECT v.* INTO v_version FROM public.ai_prompt_versions v
  WHERE v.id = p_version_id AND v.organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version is unavailable in this organization';
  END IF;

  SELECT e.* INTO v_event FROM public.ai_prompt_audit_events e
  WHERE e.organization_id = v_org AND e.command_id = p_command_id AND e.action = 'ACTIVATED';
  IF FOUND THEN
    IF v_event.prompt_version_id <> p_version_id OR v_event.actor_profile_id <> v_actor OR v_event.reason <> v_reason THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'AI prompt command id was already used for another activation';
    END IF;
    SELECT * INTO v_version FROM public.ai_prompt_versions WHERE id = p_version_id AND organization_id = v_org;
    SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.occurred_at), '[]'::jsonb)
    INTO v_events FROM public.ai_prompt_audit_events e
    WHERE e.organization_id = v_org AND e.command_id = p_command_id;
    RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'events', v_events, 'replayed', true);
  END IF;

  IF v_version.status <> 'APPROVED'
     OR v_actor = v_version.created_by_profile_id
     OR v_actor = v_version.approved_by_profile_id THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'prompt activation requires an approved version and a third administrator';
  END IF;

  SELECT v.* INTO v_prior FROM public.ai_prompt_versions v
  WHERE v.organization_id = v_org AND v.prompt_key = v_version.prompt_key AND v.status = 'ACTIVE'
  FOR UPDATE;

  IF FOUND THEN
    UPDATE public.ai_prompt_versions
    SET status = 'APPROVED', deactivated_at = pg_catalog.clock_timestamp()
    WHERE id = v_prior.id
    RETURNING * INTO v_prior;

    INSERT INTO public.ai_prompt_audit_events(
      organization_id, prompt_version_id, prompt_key, version, command_id, action,
      actor_profile_id, previous_status, next_status, reason
    ) VALUES (
      v_org, v_prior.id, v_prior.prompt_key, v_prior.version, p_command_id, 'DEACTIVATED',
      v_actor, 'ACTIVE', 'APPROVED', v_reason
    ) RETURNING * INTO v_prior_event;
    v_events := v_events || pg_catalog.jsonb_build_array(to_jsonb(v_prior_event));
  END IF;

  UPDATE public.ai_prompt_versions
  SET status = 'ACTIVE', activated_at = pg_catalog.clock_timestamp(), deactivated_at = NULL
  WHERE id = v_version.id
  RETURNING * INTO v_version;

  INSERT INTO public.ai_prompt_audit_events(
    organization_id, prompt_version_id, prompt_key, version, command_id, action,
    actor_profile_id, previous_status, next_status, reason
  ) VALUES (
    v_org, v_version.id, v_version.prompt_key, v_version.version, p_command_id, 'ACTIVATED',
    v_actor, 'APPROVED', 'ACTIVE', v_reason
  ) RETURNING * INTO v_event;
  v_events := v_events || pg_catalog.jsonb_build_array(to_jsonb(v_event));

  RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'events', v_events, 'replayed', false);
END;
$function$;
REVOKE ALL ON FUNCTION public.activate_ai_prompt_version(uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.activate_ai_prompt_version(uuid, uuid, text) TO authenticated;
CREATE OR REPLACE FUNCTION public.retire_ai_prompt_version(
  p_version_id uuid,
  p_command_id uuid,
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
  v_version public.ai_prompt_versions%ROWTYPE;
  v_event public.ai_prompt_audit_events%ROWTYPE;
  v_reason text := btrim(coalesce(p_reason, ''));
  v_previous_status text;
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;
  IF p_version_id IS NULL OR p_command_id IS NULL OR char_length(v_reason) < 3 OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt retirement requires a version, command id and reason';
  END IF;

  PERFORM 1 FROM public.organizations o WHERE o.id = v_org FOR UPDATE;
  SELECT v.* INTO v_version FROM public.ai_prompt_versions v
  WHERE v.id = p_version_id AND v.organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version is unavailable in this organization';
  END IF;

  SELECT e.* INTO v_event FROM public.ai_prompt_audit_events e
  WHERE e.organization_id = v_org AND e.command_id = p_command_id AND e.action = 'RETIRED';
  IF FOUND THEN
    IF v_event.prompt_version_id <> p_version_id OR v_event.actor_profile_id <> v_actor OR v_event.reason <> v_reason THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'AI prompt command id was already used for another retirement';
    END IF;
    RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', true);
  END IF;

  IF v_version.status NOT IN ('DRAFT','APPROVED','REJECTED') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'pending or active AI prompts cannot be retired';
  END IF;
  v_previous_status := v_version.status;

  UPDATE public.ai_prompt_versions
  SET status = 'RETIRED', retired_at = pg_catalog.clock_timestamp(), decision_reason = v_reason
  WHERE id = v_version.id
  RETURNING * INTO v_version;

  INSERT INTO public.ai_prompt_audit_events(
    organization_id, prompt_version_id, prompt_key, version, command_id, action,
    actor_profile_id, previous_status, next_status, reason
  ) VALUES (
    v_org, v_version.id, v_version.prompt_key, v_version.version, p_command_id, 'RETIRED',
    v_actor, v_previous_status, 'RETIRED', v_reason
  ) RETURNING * INTO v_event;

  RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', false);
END;
$function$;
REVOKE ALL ON FUNCTION public.retire_ai_prompt_version(uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.retire_ai_prompt_version(uuid, uuid, text) TO authenticated;
CREATE OR REPLACE FUNCTION public.list_ai_prompt_audit_events(
  p_version_id uuid,
  p_limit integer DEFAULT 50
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid;
  v_org uuid;
  v_limit integer := coalesce(p_limit, 50);
  v_items jsonb;
  v_total bigint;
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;
  IF p_version_id IS NULL OR v_limit < 1 OR v_limit > 100 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt audit query bounds are invalid';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.ai_prompt_versions v
    WHERE v.id = p_version_id AND v.organization_id = v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version is unavailable in this organization';
  END IF;

  SELECT count(*) INTO v_total
  FROM public.ai_prompt_audit_events e
  WHERE e.organization_id = v_org AND e.prompt_version_id = p_version_id;

  SELECT coalesce(jsonb_agg(to_jsonb(page_row) ORDER BY page_row.occurred_at DESC, page_row.id DESC), '[]'::jsonb)
  INTO v_items
  FROM (
    SELECT e.*
    FROM public.ai_prompt_audit_events e
    WHERE e.organization_id = v_org AND e.prompt_version_id = p_version_id
    ORDER BY e.occurred_at DESC, e.id DESC
    LIMIT v_limit
  ) page_row;

  RETURN pg_catalog.jsonb_build_object('items', v_items, 'total', v_total, 'limit', v_limit);
END;
$function$;
REVOKE ALL ON FUNCTION public.list_ai_prompt_audit_events(uuid, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_ai_prompt_audit_events(uuid, integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.get_active_ai_prompt(
  p_user_id uuid,
  p_session_id uuid,
  p_prompt_key text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid;
  v_profile_count bigint;
  v_prompt public.ai_prompt_versions%ROWTYPE;
BEGIN
  IF coalesce(pg_catalog.current_setting('request.jwt.claim.role', true), '') <> 'service_role' THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'trusted server AI gateway is required';
  END IF;
  IF p_user_id IS NULL OR p_session_id IS NULL OR p_prompt_key IS NULL
     OR p_prompt_key !~ '^[a-z][a-z0-9_.-]{1,79}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'active AI prompt lookup identity is invalid';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM auth.sessions s
    WHERE s.id = p_session_id
      AND s.user_id = p_user_id
      AND (s.not_after IS NULL OR s.not_after > pg_catalog.now())
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'a live user Auth session is required for AI prompt lookup';
  END IF;

  SELECT count(*) INTO v_profile_count
  FROM public.profiles p
  WHERE p.auth_user_id = p_user_id AND p.is_active = true;
  IF v_profile_count <> 1 THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'exactly one active organization profile is required for AI prompt lookup';
  END IF;

  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.auth_user_id = p_user_id AND p.is_active = true;
  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'active organization profile is required for AI prompt lookup';
  END IF;

  SELECT v.* INTO v_prompt
  FROM public.ai_prompt_versions v
  WHERE v.organization_id = v_org
    AND v.prompt_key = p_prompt_key
    AND v.status = 'ACTIVE';
  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'prompt_key', v_prompt.prompt_key,
    'version', v_prompt.version,
    'content', v_prompt.content,
    'content_sha256', v_prompt.content_sha256,
    'activated_at', v_prompt.activated_at
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_active_ai_prompt(uuid, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_active_ai_prompt(uuid, uuid, text) TO service_role;

-- SOURCE: 20261114110000_ai_gateway_audit_tenant_read_contract.sql
CREATE OR REPLACE FUNCTION public.list_ai_gateway_audit(
  p_result_status text DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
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
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'a live authenticated session is required';
  END IF;

  v_profile := public.current_profile_id();
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true;

  IF v_profile IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.user_roles r
    WHERE r.profile_id = v_profile
      AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI usage audit requires an active organization administrator or manager';
  END IF;

  IF p_result_status IS NOT NULL
     AND p_result_status NOT IN ('completed','failed','fallback','rejected_quota') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI usage audit status filter is invalid';
  END IF;
  IF v_limit < 1 OR v_limit > 100 OR v_offset < 0 OR v_offset > 10000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI usage audit page bounds are invalid';
  END IF;

  SELECT count(*) INTO v_total
  FROM public.ai_usage_ledger l
  WHERE l.organization_id = v_org
    AND (p_result_status IS NULL OR l.result_status = p_result_status);

  SELECT coalesce(
    jsonb_agg(to_jsonb(page_row) ORDER BY page_row.created_at DESC, page_row.id DESC),
    '[]'::jsonb
  )
  INTO v_items
  FROM (
    SELECT
      ledger_page.id,
      ledger_page.request_id,
      ledger_page.actor_profile_id,
      ledger_page.model_name,
      ledger_page.estimated_cost,
      ledger_page.execution_time_ms,
      ledger_page.fallback_used,
      ledger_page.result_status,
      ledger_page.usage_measurement_status,
      ledger_page.observed_input_tokens,
      ledger_page.observed_output_tokens,
      ledger_page.provider_attempt_count,
      attempt_quality.provider_attempts_integrity,
      CASE
        WHEN attempt_quality.provider_attempts_integrity THEN coalesce((
          SELECT jsonb_agg(
            jsonb_build_object(
              'provider', a.value->>'provider',
              'model', a.value->>'model',
              'fallback', lower(a.value->>'fallback') = 'true',
              'status', a.value->>'status',
              'elapsed_ms', (a.value->>'elapsed_ms')::integer,
              'observed_input_tokens', CASE
                WHEN a.value->>'observed_input_tokens' IS NOT NULL
                THEN (a.value->>'observed_input_tokens')::bigint
                ELSE NULL
              END,
              'observed_output_tokens', CASE
                WHEN a.value->>'observed_output_tokens' IS NOT NULL
                THEN (a.value->>'observed_output_tokens')::bigint
                ELSE NULL
              END,
              'estimated_cost', CASE
                WHEN a.value->>'estimated_cost' IS NOT NULL
                THEN (a.value->>'estimated_cost')::numeric
                ELSE NULL
              END,
              'error_code', a.value->>'error_code'
            )
            ORDER BY a.ordinality
          )
          FROM jsonb_array_elements(ledger_page.provider_attempts_source)
            WITH ORDINALITY AS a(value, ordinality)
        ), '[]'::jsonb)
        ELSE '[]'::jsonb
      END AS provider_attempts,
      ledger_page.outcome_reason,
      ledger_page.created_at
    FROM (
      SELECT
        l.*,
        coalesce(l.provider_attempts, '[]'::jsonb) AS provider_attempts_source
      FROM public.ai_usage_ledger l
      WHERE l.organization_id = v_org
        AND (p_result_status IS NULL OR l.result_status = p_result_status)
      ORDER BY l.created_at DESC, l.id DESC
      LIMIT v_limit OFFSET v_offset
    ) AS ledger_page
    CROSS JOIN LATERAL (
      SELECT CASE
        WHEN jsonb_typeof(ledger_page.provider_attempts_source) = 'array' THEN
          CASE
            WHEN jsonb_array_length(ledger_page.provider_attempts_source) <= 2
             AND jsonb_array_length(ledger_page.provider_attempts_source) = coalesce(ledger_page.provider_attempt_count, 0)
             AND NOT EXISTS (
               SELECT 1
               FROM jsonb_array_elements(ledger_page.provider_attempts_source) AS raw_attempt(value)
               WHERE NOT coalesce(
                 jsonb_typeof(raw_attempt.value) = 'object'
                 AND raw_attempt.value->>'provider' IN ('openai_compatible','gemini')
                 AND char_length(coalesce(raw_attempt.value->>'model','')) BETWEEN 1 AND 160
                 AND raw_attempt.value->>'status' IN ('succeeded','failed')
                 AND lower(coalesce(raw_attempt.value->>'fallback','')) IN ('true','false')
                 AND CASE
                   WHEN coalesce(raw_attempt.value->>'elapsed_ms','') ~ '^[0-9]{1,6}$'
                   THEN (raw_attempt.value->>'elapsed_ms')::numeric BETWEEN 0 AND 600000
                   ELSE false
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'observed_input_tokens' IS NULL THEN true
                   WHEN coalesce(raw_attempt.value->>'observed_input_tokens','') ~ '^[0-9]{1,12}$'
                   THEN (raw_attempt.value->>'observed_input_tokens')::numeric BETWEEN 0 AND 2000000
                   ELSE false
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'observed_output_tokens' IS NULL THEN true
                   WHEN coalesce(raw_attempt.value->>'observed_output_tokens','') ~ '^[0-9]{1,12}$'
                   THEN (raw_attempt.value->>'observed_output_tokens')::numeric BETWEEN 0 AND 100000
                   ELSE false
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'estimated_cost' IS NULL THEN true
                   WHEN coalesce(raw_attempt.value->>'estimated_cost','') ~ '^[0-9]{1,5}([.][0-9]{1,8})?$'
                   THEN (raw_attempt.value->>'estimated_cost')::numeric BETWEEN 0 AND 10000
                   ELSE false
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'error_code' IS NULL THEN true
                   ELSE raw_attempt.value->>'error_code' ~ '^[a-z0-9_]{1,80}$'
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'status' = 'succeeded'
                   THEN raw_attempt.value->>'error_code' IS NULL
                   ELSE raw_attempt.value->>'observed_input_tokens' IS NULL
                    AND raw_attempt.value->>'observed_output_tokens' IS NULL
                    AND raw_attempt.value->>'estimated_cost' IS NULL
                 END,
                 false
               )
             )
            THEN true
            ELSE false
          END
        ELSE false
      END AS provider_attempts_integrity
    ) AS attempt_quality
  ) AS page_row;

  RETURN jsonb_build_object(
    'items', v_items,
    'total', v_total,
    'limit', v_limit,
    'offset', v_offset
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_ai_gateway_audit(text, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_ai_gateway_audit(text, integer, integer) TO authenticated;
COMMENT ON FUNCTION public.list_ai_gateway_audit(text, integer, integer) IS
  'Returns a bounded tenant-derived admin/manager read model of whitelisted AI provider attempt metadata. provider_attempts_integrity=false means the source attempt list is malformed or inconsistent and details are withheld. Never returns prompt or response bodies, raw payloads, credentials, or service secrets.';

-- SOURCE: 20261114130000_ai_gateway_audit_scalar_jsonb_guard.sql
CREATE OR REPLACE FUNCTION public.list_ai_gateway_audit(
  p_result_status text DEFAULT NULL,
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0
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
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'a live authenticated session is required';
  END IF;

  v_profile := public.current_profile_id();
  SELECT p.organization_id INTO v_org
  FROM public.profiles p
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true;

  IF v_profile IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.user_roles r
    WHERE r.profile_id = v_profile
      AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI usage audit requires an active organization administrator or manager';
  END IF;

  IF p_result_status IS NOT NULL
     AND p_result_status NOT IN ('completed','failed','fallback','rejected_quota') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI usage audit status filter is invalid';
  END IF;
  IF v_limit < 1 OR v_limit > 100 OR v_offset < 0 OR v_offset > 10000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI usage audit page bounds are invalid';
  END IF;

  SELECT count(*) INTO v_total
  FROM public.ai_usage_ledger l
  WHERE l.organization_id = v_org
    AND (p_result_status IS NULL OR l.result_status = p_result_status);

  SELECT coalesce(
    jsonb_agg(to_jsonb(page_row) ORDER BY page_row.created_at DESC, page_row.id DESC),
    '[]'::jsonb
  )
  INTO v_items
  FROM (
    SELECT
      ledger_page.id,
      ledger_page.request_id,
      ledger_page.actor_profile_id,
      ledger_page.model_name,
      ledger_page.estimated_cost,
      ledger_page.execution_time_ms,
      ledger_page.fallback_used,
      ledger_page.result_status,
      ledger_page.usage_measurement_status,
      ledger_page.observed_input_tokens,
      ledger_page.observed_output_tokens,
      ledger_page.provider_attempt_count,
      attempt_quality.provider_attempts_integrity,
      CASE
        WHEN attempt_quality.provider_attempts_integrity THEN coalesce((
          SELECT jsonb_agg(
            jsonb_build_object(
              'provider', a.value->>'provider',
              'model', a.value->>'model',
              'fallback', lower(a.value->>'fallback') = 'true',
              'status', a.value->>'status',
              'elapsed_ms', (a.value->>'elapsed_ms')::integer,
              'observed_input_tokens', CASE
                WHEN a.value->>'observed_input_tokens' IS NOT NULL
                THEN (a.value->>'observed_input_tokens')::bigint
                ELSE NULL
              END,
              'observed_output_tokens', CASE
                WHEN a.value->>'observed_output_tokens' IS NOT NULL
                THEN (a.value->>'observed_output_tokens')::bigint
                ELSE NULL
              END,
              'estimated_cost', CASE
                WHEN a.value->>'estimated_cost' IS NOT NULL
                THEN (a.value->>'estimated_cost')::numeric
                ELSE NULL
              END,
              'error_code', a.value->>'error_code'
            )
            ORDER BY a.ordinality
          )
          FROM jsonb_array_elements(ledger_page.provider_attempts_array)
            WITH ORDINALITY AS a(value, ordinality)
        ), '[]'::jsonb)
        ELSE '[]'::jsonb
      END AS provider_attempts,
      ledger_page.outcome_reason,
      ledger_page.created_at
    FROM (
      SELECT
        l.*,
        coalesce(l.provider_attempts, '[]'::jsonb) AS provider_attempts_source,
        CASE
          WHEN jsonb_typeof(coalesce(l.provider_attempts, '[]'::jsonb)) = 'array'
          THEN coalesce(l.provider_attempts, '[]'::jsonb)
          ELSE '[]'::jsonb
        END AS provider_attempts_array
      FROM public.ai_usage_ledger l
      WHERE l.organization_id = v_org
        AND (p_result_status IS NULL OR l.result_status = p_result_status)
      ORDER BY l.created_at DESC, l.id DESC
      LIMIT v_limit OFFSET v_offset
    ) AS ledger_page
    CROSS JOIN LATERAL (
      SELECT CASE
        WHEN jsonb_typeof(ledger_page.provider_attempts_source) = 'array' THEN
          CASE
            WHEN jsonb_array_length(ledger_page.provider_attempts_array) <= 2
             AND jsonb_array_length(ledger_page.provider_attempts_array) = coalesce(ledger_page.provider_attempt_count, 0)
             AND NOT EXISTS (
               SELECT 1
               FROM jsonb_array_elements(ledger_page.provider_attempts_array) AS raw_attempt(value)
               WHERE NOT coalesce(
                 jsonb_typeof(raw_attempt.value) = 'object'
                 AND raw_attempt.value->>'provider' IN ('openai_compatible','gemini')
                 AND char_length(coalesce(raw_attempt.value->>'model','')) BETWEEN 1 AND 160
                 AND raw_attempt.value->>'status' IN ('succeeded','failed')
                 AND lower(coalesce(raw_attempt.value->>'fallback','')) IN ('true','false')
                 AND CASE
                   WHEN coalesce(raw_attempt.value->>'elapsed_ms','') ~ '^[0-9]{1,6}$'
                   THEN (raw_attempt.value->>'elapsed_ms')::numeric BETWEEN 0 AND 600000
                   ELSE false
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'observed_input_tokens' IS NULL THEN true
                   WHEN coalesce(raw_attempt.value->>'observed_input_tokens','') ~ '^[0-9]{1,12}$'
                   THEN (raw_attempt.value->>'observed_input_tokens')::numeric BETWEEN 0 AND 2000000
                   ELSE false
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'observed_output_tokens' IS NULL THEN true
                   WHEN coalesce(raw_attempt.value->>'observed_output_tokens','') ~ '^[0-9]{1,12}$'
                   THEN (raw_attempt.value->>'observed_output_tokens')::numeric BETWEEN 0 AND 100000
                   ELSE false
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'estimated_cost' IS NULL THEN true
                   WHEN coalesce(raw_attempt.value->>'estimated_cost','') ~ '^[0-9]{1,5}([.][0-9]{1,8})?$'
                   THEN (raw_attempt.value->>'estimated_cost')::numeric BETWEEN 0 AND 10000
                   ELSE false
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'error_code' IS NULL THEN true
                   ELSE raw_attempt.value->>'error_code' ~ '^[a-z0-9_]{1,80}$'
                 END
                 AND CASE
                   WHEN raw_attempt.value->>'status' = 'succeeded'
                   THEN raw_attempt.value->>'error_code' IS NULL
                   ELSE raw_attempt.value->>'observed_input_tokens' IS NULL
                    AND raw_attempt.value->>'observed_output_tokens' IS NULL
                    AND raw_attempt.value->>'estimated_cost' IS NULL
                 END,
                 false
               )
             )
            THEN true
            ELSE false
          END
        ELSE false
      END AS provider_attempts_integrity
    ) AS attempt_quality
  ) AS page_row;

  RETURN jsonb_build_object(
    'items', v_items,
    'total', v_total,
    'limit', v_limit,
    'offset', v_offset
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.list_ai_gateway_audit(text, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_ai_gateway_audit(text, integer, integer) TO authenticated;
COMMENT ON FUNCTION public.list_ai_gateway_audit(text, integer, integer) IS
  'Returns a bounded tenant-derived admin/manager read model of whitelisted AI provider attempt metadata. provider_attempts_integrity=false means the source attempt list is malformed or inconsistent and details are withheld. Never returns prompt or response bodies, raw payloads, credentials, or service secrets.';

-- SOURCE: 20261114140000_ai_prompt_disable_lifecycle.sql
ALTER TABLE public.ai_prompt_versions ADD COLUMN disabled_at timestamptz;
ALTER TABLE public.ai_prompt_versions DROP CONSTRAINT IF EXISTS ai_prompt_versions_disabled_at_status_check;
ALTER TABLE public.ai_prompt_versions ADD CONSTRAINT ai_prompt_versions_disabled_at_status_check
  CHECK ((status = 'DISABLED') = (disabled_at IS NOT NULL));
ALTER TABLE public.ai_prompt_versions DROP CONSTRAINT IF EXISTS ai_prompt_versions_status_check;
ALTER TABLE public.ai_prompt_versions ADD CONSTRAINT ai_prompt_versions_status_check
  CHECK (status IN ('DRAFT','PENDING_APPROVAL','APPROVED','ACTIVE','REJECTED','RETIRED','DISABLED'));
ALTER TABLE public.ai_prompt_audit_events DROP CONSTRAINT IF EXISTS ai_prompt_audit_events_action_check;
ALTER TABLE public.ai_prompt_audit_events ADD CONSTRAINT ai_prompt_audit_events_action_check
  CHECK (action IN ('CREATED','SUBMITTED_FOR_APPROVAL','APPROVED','REJECTED','ACTIVATED','DEACTIVATED','RETIRED','DISABLED'));
ALTER TABLE public.ai_prompt_audit_events DROP CONSTRAINT IF EXISTS ai_prompt_audit_events_previous_status_check;
ALTER TABLE public.ai_prompt_audit_events ADD CONSTRAINT ai_prompt_audit_events_previous_status_check
  CHECK (previous_status IS NULL OR previous_status IN ('DRAFT','PENDING_APPROVAL','APPROVED','ACTIVE','REJECTED','RETIRED','DISABLED'));
ALTER TABLE public.ai_prompt_audit_events DROP CONSTRAINT IF EXISTS ai_prompt_audit_events_next_status_check;
ALTER TABLE public.ai_prompt_audit_events ADD CONSTRAINT ai_prompt_audit_events_next_status_check
  CHECK (next_status IN ('DRAFT','PENDING_APPROVAL','APPROVED','ACTIVE','REJECTED','RETIRED','DISABLED'));
CREATE OR REPLACE FUNCTION public.guard_ai_prompt_version_immutability()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt versions cannot be deleted';
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id OR NEW.organization_id IS DISTINCT FROM OLD.organization_id
     OR NEW.prompt_key IS DISTINCT FROM OLD.prompt_key OR NEW.version IS DISTINCT FROM OLD.version
     OR NEW.content IS DISTINCT FROM OLD.content OR NEW.content_sha256 IS DISTINCT FROM OLD.content_sha256
     OR NEW.created_by_profile_id IS DISTINCT FROM OLD.created_by_profile_id
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version identity and content are immutable';
  END IF;
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NOT (
      (OLD.status = 'DRAFT' AND NEW.status = 'PENDING_APPROVAL' AND NEW.submitted_at IS NOT NULL)
      OR (OLD.status = 'PENDING_APPROVAL' AND NEW.status = 'APPROVED' AND NEW.approved_by_profile_id IS NOT NULL AND NEW.approved_at IS NOT NULL)
      OR (OLD.status = 'PENDING_APPROVAL' AND NEW.status = 'REJECTED' AND NEW.rejected_by_profile_id IS NOT NULL AND NEW.rejected_at IS NOT NULL)
      OR (OLD.status = 'APPROVED' AND NEW.status = 'ACTIVE' AND NEW.activated_at IS NOT NULL)
      OR (OLD.status = 'ACTIVE' AND NEW.status = 'APPROVED' AND NEW.deactivated_at IS NOT NULL)
      OR (OLD.status IN ('DRAFT','APPROVED','REJECTED') AND NEW.status = 'RETIRED' AND NEW.retired_at IS NOT NULL)
      OR (OLD.status = 'ACTIVE' AND NEW.status = 'DISABLED' AND NEW.disabled_at IS NOT NULL)
    ) THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt lifecycle transition is invalid';
    END IF;
  ELSE
    IF NEW.submitted_at IS DISTINCT FROM OLD.submitted_at
       OR NEW.approved_by_profile_id IS DISTINCT FROM OLD.approved_by_profile_id
       OR NEW.approved_at IS DISTINCT FROM OLD.approved_at
       OR NEW.rejected_by_profile_id IS DISTINCT FROM OLD.rejected_by_profile_id
       OR NEW.rejected_at IS DISTINCT FROM OLD.rejected_at
       OR NEW.activated_at IS DISTINCT FROM OLD.activated_at
       OR NEW.deactivated_at IS DISTINCT FROM OLD.deactivated_at
       OR NEW.disabled_at IS DISTINCT FROM OLD.disabled_at
       OR NEW.retired_at IS DISTINCT FROM OLD.retired_at
       OR NEW.decision_reason IS DISTINCT FROM OLD.decision_reason THEN
      RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt lifecycle metadata must change with a status transition';
    END IF;
  END IF;
  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_ai_prompt_version_immutability() FROM PUBLIC, anon, authenticated, service_role;
CREATE OR REPLACE FUNCTION public.list_ai_prompt_versions(
  p_prompt_key text DEFAULT NULL, p_status text DEFAULT NULL,
  p_limit integer DEFAULT 50, p_offset integer DEFAULT 0
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid; v_org uuid; v_items jsonb; v_total bigint;
  v_limit integer := coalesce(p_limit, 50); v_offset integer := coalesce(p_offset, 0);
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;
  IF p_prompt_key IS NOT NULL AND p_prompt_key !~ '^[a-z][a-z0-9_.-]{1,79}$' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt key is invalid';
  END IF;
  IF p_status IS NOT NULL AND p_status NOT IN ('DRAFT','PENDING_APPROVAL','APPROVED','ACTIVE','REJECTED','RETIRED','DISABLED') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt status filter is invalid';
  END IF;
  IF v_limit < 1 OR v_limit > 100 OR v_offset < 0 OR v_offset > 10000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt page bounds are invalid';
  END IF;
  SELECT count(*) INTO v_total FROM public.ai_prompt_versions v
  WHERE v.organization_id = v_org AND (p_prompt_key IS NULL OR v.prompt_key = p_prompt_key)
    AND (p_status IS NULL OR v.status = p_status);
  SELECT coalesce(jsonb_agg(to_jsonb(page_row) ORDER BY page_row.created_at DESC, page_row.prompt_key, page_row.version DESC), '[]'::jsonb)
  INTO v_items FROM (
    SELECT v.* FROM public.ai_prompt_versions v
    WHERE v.organization_id = v_org AND (p_prompt_key IS NULL OR v.prompt_key = p_prompt_key)
      AND (p_status IS NULL OR v.status = p_status)
    ORDER BY v.created_at DESC, v.prompt_key, v.version DESC LIMIT v_limit OFFSET v_offset
  ) page_row;
  RETURN pg_catalog.jsonb_build_object('items', v_items, 'total', v_total, 'limit', v_limit, 'offset', v_offset);
END;
$function$;
REVOKE ALL ON FUNCTION public.list_ai_prompt_versions(text, text, integer, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_ai_prompt_versions(text, text, integer, integer) TO authenticated;
CREATE OR REPLACE FUNCTION public.disable_ai_prompt_version(p_version_id uuid, p_command_id uuid, p_reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_actor uuid; v_org uuid;
  v_version public.ai_prompt_versions%ROWTYPE;
  v_event public.ai_prompt_audit_events%ROWTYPE;
  v_reason text := btrim(coalesce(p_reason, ''));
BEGIN
  SELECT c.actor_profile_id, c.organization_id INTO v_actor, v_org
  FROM public.ai_prompt_admin_context() c;
  IF p_version_id IS NULL OR p_command_id IS NULL OR char_length(v_reason) < 3 OR char_length(v_reason) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'AI prompt disable requires a version, command id and reason';
  END IF;
  PERFORM 1 FROM public.organizations o WHERE o.id = v_org FOR UPDATE;
  SELECT v.* INTO v_version FROM public.ai_prompt_versions v
  WHERE v.id = p_version_id AND v.organization_id = v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'AI prompt version is unavailable in this organization';
  END IF;
  SELECT e.* INTO v_event FROM public.ai_prompt_audit_events e
  WHERE e.organization_id = v_org AND e.command_id = p_command_id AND e.action = 'DISABLED';
  IF FOUND THEN
    IF v_event.prompt_version_id <> p_version_id OR v_event.actor_profile_id <> v_actor OR v_event.reason <> v_reason THEN
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'AI prompt command id was already used for another disable action';
    END IF;
    SELECT * INTO v_version FROM public.ai_prompt_versions v WHERE v.id = p_version_id AND v.organization_id = v_org;
    RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', true);
  END IF;
  IF v_version.status <> 'ACTIVE' THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'only an active AI prompt version can be disabled';
  END IF;
  UPDATE public.ai_prompt_versions
  SET status = 'DISABLED', disabled_at = pg_catalog.clock_timestamp(), decision_reason = v_reason
  WHERE id = v_version.id RETURNING * INTO v_version;
  INSERT INTO public.ai_prompt_audit_events(
    organization_id, prompt_version_id, prompt_key, version, command_id,
    action, actor_profile_id, previous_status, next_status, reason
  ) VALUES (
    v_org, v_version.id, v_version.prompt_key, v_version.version, p_command_id,
    'DISABLED', v_actor, 'ACTIVE', 'DISABLED', v_reason
  ) RETURNING * INTO v_event;
  RETURN pg_catalog.jsonb_build_object('version', to_jsonb(v_version), 'event', to_jsonb(v_event), 'replayed', false);
END;
$function$;
REVOKE ALL ON FUNCTION public.disable_ai_prompt_version(uuid, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.disable_ai_prompt_version(uuid, uuid, text) TO authenticated;

-- SOURCE: 20261114140100_admin_catalog_category_hierarchy_integrity.sql
CREATE OR REPLACE FUNCTION public.create_admin_catalog_category(
  p_name text,
  p_parent_id uuid DEFAULT NULL,
  p_code text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_name text := pg_catalog.btrim(coalesce(p_name, ''));
  v_code text := NULLIF(pg_catalog.btrim(coalesce(p_code, '')), '');
  v_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN('admin','manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  IF pg_catalog.length(v_name) < 1 OR pg_catalog.length(v_name) > 100
     OR (v_code IS NOT NULL AND pg_catalog.length(v_code) > 64) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'category name/code length is invalid';
  END IF;

  IF p_parent_id IS NOT NULL THEN
    -- Serialize child creation against archive of the selected parent.
    -- archive_admin_catalog_category holds FOR UPDATE on the same row.
    PERFORM 1
    FROM public.categories AS parent
    WHERE parent.id = p_parent_id
      AND parent.organization_id = o
      AND parent.is_active = true
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002',
        MESSAGE = 'active parent category not found in organization';
    END IF;
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(o::text || ':cat:' ||
      coalesce(p_parent_id::text, 'root') || ':' ||
      pg_catalog.lower(v_name), 0)
  );

  SELECT c.id INTO v_id
  FROM public.categories AS c
  WHERE c.organization_id = o
    AND c.parent_id IS NOT DISTINCT FROM p_parent_id
    AND pg_catalog.lower(pg_catalog.btrim(c.name)) = pg_catalog.lower(v_name)
    AND c.is_active = true
  ORDER BY c.id
  LIMIT 1
  FOR UPDATE;

  IF v_id IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object('id', v_id, 'name', v_name, 'created', false);
  END IF;

  INSERT INTO public.categories(organization_id, parent_id, name, code, is_active)
  VALUES (o, p_parent_id, v_name, v_code, true)
  RETURNING id INTO v_id;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    o, v_actor, 'catalog.category_created', 'category', v_id,
    '{}'::jsonb,
    pg_catalog.jsonb_build_object('name', v_name, 'parent_id', p_parent_id, 'code', v_code)
  );

  RETURN pg_catalog.jsonb_build_object('id', v_id, 'name', v_name, 'created', true);
END
$function$;
CREATE OR REPLACE FUNCTION public.save_admin_catalog_product(
  p_product_id uuid,
  p_payload jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_allowed_fields text[] := ARRAY[
    'name', 'item_code', 'barcode', 'unit', 'description', 'category_id',
    'base_price', 'price_wholesale_of_wholesale', 'price_wholesale', 'price_retail',
    'status', 'expected_base_price', 'expected_price_wholesale_of_wholesale',
    'expected_price_wholesale', 'expected_price_retail'
  ]::text[];
  v_unsupported_fields text;
  v_name text;
  v_item_code text;
  v_barcode text;
  v_unit text;
  v_description text;
  v_status text;
  v_category_id uuid;
  v_base_price numeric;
  v_vip_price numeric;
  v_wholesale_price numeric;
  v_retail_price numeric;
  v_expected_base_price numeric;
  v_expected_vip_price numeric;
  v_expected_wholesale_price numeric;
  v_expected_retail_price numeric;
  v_old public.products%ROWTYPE;
  v_created boolean := p_product_id IS NULL;
  v_product_id uuid;
  v_before jsonb;
  v_after jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN('admin','manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  IF p_payload IS NULL OR pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog payload must be a JSON object';
  END IF;

  -- Enumerate keys explicitly instead of relying on jsonb subtraction. The DETAIL
  -- records the exact rejected key(s), making allowlist failures diagnosable.
  SELECT pg_catalog.string_agg(k.key_name, ', ' ORDER BY k.key_name)
    INTO v_unsupported_fields
  FROM pg_catalog.jsonb_object_keys(p_payload) AS k(key_name)
  WHERE NOT (k.key_name = ANY (v_allowed_fields));

  IF v_unsupported_fields IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog payload contains unsupported fields',
      DETAIL = 'unsupported fields: ' || v_unsupported_fields;
  END IF;

  IF pg_catalog.jsonb_typeof(p_payload->'name') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(p_payload->'item_code') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(p_payload->'unit') IS DISTINCT FROM 'string'
     OR pg_catalog.jsonb_typeof(p_payload->'base_price') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'price_wholesale_of_wholesale') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'price_wholesale') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'price_retail') IS DISTINCT FROM 'number'
     OR pg_catalog.jsonb_typeof(p_payload->'status') IS DISTINCT FROM 'string'
     OR NOT (p_payload ? 'barcode')
     OR NOT (p_payload ? 'description')
     OR NOT (p_payload ? 'category_id')
     OR (pg_catalog.jsonb_typeof(p_payload->'barcode') IS DISTINCT FROM 'string'
         AND pg_catalog.jsonb_typeof(p_payload->'barcode') IS DISTINCT FROM 'null')
     OR (pg_catalog.jsonb_typeof(p_payload->'description') IS DISTINCT FROM 'string'
         AND pg_catalog.jsonb_typeof(p_payload->'description') IS DISTINCT FROM 'null')
     OR (pg_catalog.jsonb_typeof(p_payload->'category_id') IS DISTINCT FROM 'string'
         AND pg_catalog.jsonb_typeof(p_payload->'category_id') IS DISTINCT FROM 'null') THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog payload is missing required fields or has invalid types';
  END IF;

  IF v_created AND (
       p_payload ? 'expected_base_price'
       OR p_payload ? 'expected_price_wholesale_of_wholesale'
       OR p_payload ? 'expected_price_wholesale'
       OR p_payload ? 'expected_price_retail'
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'expected price values are only valid when editing an existing product';
  END IF;

  IF NOT v_created AND (
       pg_catalog.jsonb_typeof(p_payload->'expected_base_price') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload->'expected_price_wholesale_of_wholesale') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload->'expected_price_wholesale') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(p_payload->'expected_price_retail') IS DISTINCT FROM 'number'
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product edit requires expected price values';
  END IF;

  v_name := pg_catalog.btrim(p_payload->>'name');
  v_item_code := pg_catalog.upper(pg_catalog.btrim(p_payload->>'item_code'));
  v_barcode := NULLIF(pg_catalog.btrim(p_payload->>'barcode'), '');
  v_unit := pg_catalog.btrim(p_payload->>'unit');
  v_description := NULLIF(pg_catalog.btrim(p_payload->>'description'), '');
  v_status := p_payload->>'status';

  BEGIN
    v_base_price := (p_payload->>'base_price')::numeric;
    v_vip_price := (p_payload->>'price_wholesale_of_wholesale')::numeric;
    v_wholesale_price := (p_payload->>'price_wholesale')::numeric;
    v_retail_price := (p_payload->>'price_retail')::numeric;
    IF p_payload->'category_id' <> 'null'::jsonb THEN
      v_category_id := (p_payload->>'category_id')::uuid;
    END IF;
    IF NOT v_created THEN
      v_expected_base_price := (p_payload->>'expected_base_price')::numeric;
      v_expected_vip_price := (p_payload->>'expected_price_wholesale_of_wholesale')::numeric;
      v_expected_wholesale_price := (p_payload->>'expected_price_wholesale')::numeric;
      v_expected_retail_price := (p_payload->>'expected_price_retail')::numeric;
    END IF;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog category or price is malformed';
  END;

  IF pg_catalog.length(v_name) < 1 OR pg_catalog.length(v_name) > 200
     OR pg_catalog.length(v_item_code) < 1 OR pg_catalog.length(v_item_code) > 100
     OR pg_catalog.length(v_unit) < 1 OR pg_catalog.length(v_unit) > 40
     OR (v_barcode IS NOT NULL AND pg_catalog.length(v_barcode) > 100)
     OR (v_description IS NOT NULL AND pg_catalog.length(v_description) > 2000)
     OR v_status NOT IN ('active', 'inactive')
     OR v_base_price IS NULL OR v_vip_price IS NULL OR v_wholesale_price IS NULL OR v_retail_price IS NULL
     OR v_base_price::text IN ('NaN', 'Infinity', '-Infinity')
     OR v_vip_price::text IN ('NaN', 'Infinity', '-Infinity')
     OR v_wholesale_price::text IN ('NaN', 'Infinity', '-Infinity')
     OR v_retail_price::text IN ('NaN', 'Infinity', '-Infinity')
     OR least(v_base_price, v_vip_price, v_wholesale_price, v_retail_price) < 0
     OR greatest(v_base_price, v_vip_price, v_wholesale_price, v_retail_price) > 999999999999
     OR v_base_price <> pg_catalog.round(v_base_price, 2)
     OR v_vip_price <> pg_catalog.round(v_vip_price, 2)
     OR v_wholesale_price <> pg_catalog.round(v_wholesale_price, 2)
     OR v_retail_price <> pg_catalog.round(v_retail_price, 2) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'catalog fields or prices are invalid';
  END IF;

  IF v_category_id IS NOT NULL THEN
    -- A product must hold a lock that conflicts with category archival.
    -- This also serializes category changes/status updates with archive checks.
    PERFORM 1
    FROM public.categories AS c
    WHERE c.id = v_category_id
      AND c.organization_id = o
      AND c.is_active = true
    FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002',
        MESSAGE = 'active category not found in organization';
    END IF;
  END IF;

  IF NOT v_created THEN
    SELECT p.* INTO v_old
    FROM public.products AS p
    WHERE p.id = p_product_id AND p.organization_id = o
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002',
        MESSAGE = 'product not found in organization';
    END IF;

    v_before := pg_catalog.jsonb_build_object(
      'name', v_old.name, 'item_code', v_old.item_code, 'barcode', v_old.barcode,
      'unit', v_old.unit, 'description', v_old.description,
      'category_id', v_old.category_id, 'status', v_old.status
    );

    UPDATE public.products
       SET name = v_name,
           item_code = v_item_code,
           barcode = v_barcode,
           unit = v_unit,
           description = v_description,
           category_id = v_category_id,
           status = v_status,
           updated_at = pg_catalog.now()
     WHERE id = p_product_id AND organization_id = o;

    v_product_id := p_product_id;
  ELSE
    INSERT INTO public.products(
      organization_id, category_id, name, item_code, barcode, description, unit, status
    )
    VALUES (
      o, v_category_id, v_name, v_item_code, v_barcode, v_description, v_unit, v_status
    )
    RETURNING id INTO v_product_id;

    v_before := '{}'::jsonb;
  END IF;

  -- Use the established price-grid contract for both creation and edits. The
  -- price-grid RPC alone performs optimistic concurrency checks, writes base_price
  -- plus public.product_prices tiers, and records price-change audit events.
  IF v_created THEN
    SELECT g.base_price, g.price_wholesale_of_wholesale, g.price_wholesale, g.price_retail
      INTO v_expected_base_price, v_expected_vip_price, v_expected_wholesale_price, v_expected_retail_price
    FROM public.get_admin_product_price_grid() AS g
    WHERE g.id = v_product_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P0002',
        MESSAGE = 'new product is missing from the admin price grid';
    END IF;
  END IF;

  BEGIN
    PERFORM public.save_product_price_grid(
      pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object(
          'id', v_product_id,
          'expected_base_price', v_expected_base_price,
          'expected_price_wholesale_of_wholesale', v_expected_vip_price,
          'expected_price_wholesale', v_expected_wholesale_price,
          'expected_price_retail', v_expected_retail_price,
          'base_price', v_base_price,
          'price_wholesale_of_wholesale', v_vip_price,
          'price_wholesale', v_wholesale_price,
          'price_retail', v_retail_price
        )
      )
    );
  EXCEPTION WHEN SQLSTATE '40001' THEN
    RAISE EXCEPTION USING ERRCODE = '40001',
      MESSAGE = 'product prices changed after the form opened; reload before saving';
  END;

  v_after := pg_catalog.jsonb_build_object(
    'name', v_name, 'item_code', v_item_code, 'barcode', v_barcode,
    'unit', v_unit, 'description', v_description,
    'category_id', v_category_id, 'status', v_status
  );

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
  ) VALUES (
    o, v_actor,
    CASE WHEN v_created THEN 'catalog.product_created' ELSE 'catalog.product_updated' END,
    'product', v_product_id, v_before, v_after
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', v_product_id, 'status', v_status, 'created', v_created
  );
END
$function$;
CREATE OR REPLACE FUNCTION public.archive_admin_catalog_category(p_category_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  o uuid := public.current_organization_id();
  v_old public.categories%ROWTYPE;
  v_has_blocking_descendant boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR o IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.user_roles AS r
       WHERE r.profile_id = v_actor AND r.role IN('admin','manager')
     )
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles AS p
       WHERE p.id = v_actor AND p.auth_user_id=auth.uid()
         AND p.organization_id=o AND p.is_active
     ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active admin or manager profile required for catalog commands';
  END IF;

  SELECT c.* INTO v_old
  FROM public.categories AS c
  WHERE c.id = p_category_id AND c.organization_id = o
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002',
      MESSAGE = 'category not found in organization';
  END IF;

  -- Walk the complete tenant-local subtree. UNION (not UNION ALL) deduplicates
  -- identities so corrupt cycles terminate and fail closed when an active cycle remains.
  WITH RECURSIVE category_subtree(id) AS (
    SELECT p_category_id
    UNION
    SELECT child.id
    FROM public.categories AS child
    JOIN category_subtree AS parent ON child.parent_id = parent.id
    WHERE child.organization_id = o
  )
  SELECT
    EXISTS (
      SELECT 1
      FROM category_subtree AS descendant
      JOIN public.categories AS child
        ON child.id = descendant.id
       AND child.organization_id = o
      WHERE child.id <> p_category_id
        AND child.is_active = true
    )
    OR EXISTS (
      SELECT 1
      FROM category_subtree AS descendant
      JOIN public.products AS p
        ON p.category_id = descendant.id
       AND p.organization_id = o
      WHERE p.status = 'active'
    )
  INTO v_has_blocking_descendant;

  IF v_has_blocking_descendant THEN
    RAISE EXCEPTION USING ERRCODE = '23503',
      MESSAGE = 'category subtree has active products or child categories; reassign or archive them first';
  END IF;

  IF v_old.is_active THEN
    UPDATE public.categories SET is_active = false
    WHERE id = p_category_id AND organization_id = o;

    INSERT INTO public.audit_logs(
      organization_id,actor_id,action,entity_type,entity_id,old_value,new_value
    ) VALUES (
      o, v_actor, 'catalog.category_archived', 'category', p_category_id,
      pg_catalog.jsonb_build_object('name', v_old.name, 'code', v_old.code, 'is_active', true),
      pg_catalog.jsonb_build_object('name', v_old.name, 'code', v_old.code, 'is_active', false)
    );
  END IF;

  RETURN pg_catalog.jsonb_build_object('id', p_category_id, 'is_active', false, 'archived', true);
END
$function$;

-- SOURCE: 20261114140200_staff_product_image_http_conflict.sql
CREATE OR REPLACE FUNCTION public.set_staff_product_image(
  p_product_id uuid,
  p_expected_image_url text,
  p_image_url text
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
BEGIN
  SELECT p.id, p.organization_id
    INTO v_actor, v_organization
    FROM public.profiles AS p
   WHERE p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF v_actor IS NULL OR v_organization IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'active organization profile required for product image changes';
  END IF;

  IF NOT EXISTS (
    SELECT 1
      FROM public.user_roles AS r
     WHERE r.profile_id = v_actor
       AND r.role IN ('admin', 'manager', 'staff')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'product image permission required';
  END IF;

  IF p_product_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product id is required';
  END IF;

  IF p_image_url IS NOT NULL AND (
    length(p_image_url) > 2048
    OR p_image_url !~ '^https://'
    OR position(
      '/object/public/product-images/' || v_organization::text || '/' || p_product_id::text || '/'
      IN p_image_url
    ) = 0
    OR right(p_image_url, 5) <> '.webp'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '22023',
      MESSAGE = 'product image URL must be a same-tenant WebP object';
  END IF;

  SELECT p.image_url
    INTO v_current_image_url
    FROM public.products AS p
   WHERE p.id = p_product_id
     AND p.organization_id = v_organization
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501',
      MESSAGE = 'product is not available in the active organization';
  END IF;

  IF v_current_image_url IS DISTINCT FROM p_expected_image_url THEN
    RAISE EXCEPTION USING ERRCODE = 'PT409',
      MESSAGE = 'product image changed; reload before retrying';
  END IF;

  IF v_current_image_url IS NOT DISTINCT FROM p_image_url THEN
    RETURN pg_catalog.jsonb_build_object(
      'id', p_product_id,
      'image_url', v_current_image_url,
      'changed', false
    );
  END IF;

  UPDATE public.products AS p
     SET image_url = p_image_url,
         updated_at = pg_catalog.now()
   WHERE p.id = p_product_id
     AND p.organization_id = v_organization;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value
  ) VALUES (
    v_organization,
    v_actor,
    'catalog.product_image_updated',
    'product',
    p_product_id,
    pg_catalog.jsonb_build_object('image_url', v_current_image_url),
    pg_catalog.jsonb_build_object('image_url', p_image_url)
  );

  RETURN pg_catalog.jsonb_build_object(
    'id', p_product_id,
    'image_url', p_image_url,
    'changed', true
  );
END
$function$;
REVOKE ALL ON FUNCTION public.set_staff_product_image(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_staff_product_image(uuid, text, text)
  TO authenticated;
COMMENT ON FUNCTION public.set_staff_product_image(uuid, text, text) IS
  'Atomically links or unlinks a same-tenant product WebP image for active admin/manager/staff users, checks the previous image URL as an optimistic version, returns PT409 for a stale image version without triggering PostgREST 14 serialization retries, and appends a product-image audit event.';

-- SOURCE: 20261116090000_authorization_capability_prerequisites.sql
CREATE TABLE IF NOT EXISTS public.authorization_capabilities (
  capability_key text PRIMARY KEY,
  domain text NOT NULL,
  resource text NOT NULL,
  action text NOT NULL,
  sensitivity text NOT NULL CHECK (
    sensitivity IN ('public','commercial','catalog','inventory','customer','financial','identity','operational','data','audit')
  ),
  scope_kind text NOT NULL CHECK (
    scope_kind IN ('organization','branch','warehouse','team','assigned_customer','resource_owner')
  ),
  approval_mode text NOT NULL DEFAULT 'none' CHECK (
    approval_mode IN ('none','approval_required','maker_checker')
  ),
  separation_of_duties boolean NOT NULL DEFAULT false,
  state_requirements jsonb NOT NULL DEFAULT '{}'::jsonb
    CHECK (jsonb_typeof(state_requirements)='object'),
  legacy_operation_id text UNIQUE,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp()
);
GRANT ALL ON TABLE public."authorization_capabilities" TO service_role;
CREATE TABLE IF NOT EXISTS public.authorization_role_capabilities (
  role text NOT NULL CHECK (
    role IN ('admin','manager','staff','accountant','customer_manager','customer')
  ),
  capability_key text NOT NULL
    REFERENCES public.authorization_capabilities(capability_key) ON DELETE RESTRICT,
  grant_source text NOT NULL,
  valid_from timestamptz NOT NULL DEFAULT statement_timestamp(),
  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (role,capability_key),
  CHECK (expires_at IS NULL OR expires_at>valid_from)
);
GRANT ALL ON TABLE public."authorization_role_capabilities" TO service_role;
CREATE OR REPLACE FUNCTION public.current_actor_has_capability(p_capability_key text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT false;
$function$;
REVOKE ALL ON FUNCTION public.current_actor_has_capability(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_actor_has_capability(text) TO authenticated;

-- SOURCE: 20261116095000_inventory_v2_capability_catalog_prerequisites.sql
INSERT INTO public.authorization_capabilities (
  capability_key, domain, resource, action, sensitivity, scope_kind,
  approval_mode, separation_of_duties, state_requirements, legacy_operation_id
)
VALUES
  ('inventory.read_balance','inventory','stock_balance','read','inventory','warehouse','none',false,
   '{"requires_warehouse_assignment":true}',NULL),
  ('inventory.count.start','inventory','stock_count','start','inventory','warehouse','none',false,
   '{"requires_warehouse_assignment":true}',NULL),
  ('inventory.count.enter','inventory','stock_count','enter_count','inventory','warehouse','approval_required',false,
   '{"writes_draft_only":true}',NULL),
  ('inventory.count.finalize','inventory','stock_count','finalize','inventory','warehouse','maker_checker',true,
   '{"requires_review":true}',NULL),
  ('inventory.count.cancel','inventory','stock_count','cancel','inventory','warehouse','none',false,
   '{"requires_reason":true}',NULL),
  ('inventory.transfer.execute','inventory','inventory_transfer','execute','inventory','warehouse','approval_required',false,
   '{"requires_available_quantity":true}',NULL)
ON CONFLICT (capability_key) DO NOTHING;

-- SOURCE: 20261116110000_inventory_balance_adjustment_command.sql
CREATE TABLE public.inventory_adjustments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  previous_quantity_on_hand numeric(15,3) NOT NULL CHECK (previous_quantity_on_hand >= 0),
  new_quantity_on_hand numeric(15,3) NOT NULL CHECK (new_quantity_on_hand >= 0),
  quantity_delta numeric(15,3) NOT NULL,
  reserved_quantity numeric(15,3) NOT NULL CHECK (reserved_quantity >= 0),
  quantity_available_after numeric(15,3) NOT NULL CHECK (quantity_available_after >= 0),
  reason text NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 1000),
  reference text CHECK (reference IS NULL OR char_length(reference) <= 200),
  notes text CHECK (notes IS NULL OR char_length(notes) <= 1000),
  idempotency_key text NOT NULL CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.clock_timestamp(),
  CONSTRAINT inventory_adjustments_delta_matches_check
    CHECK (quantity_delta = new_quantity_on_hand - previous_quantity_on_hand),
  CONSTRAINT inventory_adjustments_org_idempotency_unique
    UNIQUE (organization_id, idempotency_key)
);
GRANT ALL ON TABLE public."inventory_adjustments" TO service_role;
CREATE INDEX inventory_adjustments_org_created_idx
  ON public.inventory_adjustments(organization_id, created_at DESC);
CREATE INDEX inventory_adjustments_product_warehouse_created_idx
  ON public.inventory_adjustments(organization_id, product_id, warehouse_id, created_at DESC);
ALTER TABLE public.inventory_adjustments ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_adjustments FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.inventory_adjustments TO authenticated;
GRANT ALL ON TABLE public.inventory_adjustments TO service_role;
CREATE POLICY inventory_adjustments_manager_read
  ON public.inventory_adjustments FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND public.operational_tasks_can_manage()
  );
CREATE OR REPLACE FUNCTION public.reject_inventory_adjustment_mutation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION USING ERRCODE='55000',
    MESSAGE='inventory adjustment records are append-only';
END;
$function$;
REVOKE ALL ON FUNCTION public.reject_inventory_adjustment_mutation() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER inventory_adjustments_append_only
  BEFORE UPDATE OR DELETE ON public.inventory_adjustments
  FOR EACH ROW EXECUTE FUNCTION public.reject_inventory_adjustment_mutation();
CREATE OR REPLACE FUNCTION public.get_inventory_adjustment_balances(p_warehouse_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_items jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to read adjustable inventory';
  END IF;

  IF p_warehouse_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.warehouses w
     WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse is unavailable in this organization';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'product_id',p.id,
        'item_code',p.item_code,
        'product_name',p.name,
        'unit',p.unit,
        'warehouse_id',ib.warehouse_id,
        'quantity_on_hand',ib.quantity_on_hand,
        'quantity_reserved',ib.quantity_reserved,
        'quantity_available',ib.quantity_available,
        'last_movement_at',ib.last_movement_at,
        'updated_at',ib.updated_at
      ) ORDER BY p.item_code,p.id
    ),
    '[]'::jsonb
  ) INTO v_items
  FROM public.inventory_balances ib
  JOIN public.products p
    ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
  WHERE ib.warehouse_id=p_warehouse_id;

  RETURN pg_catalog.jsonb_build_object(
    'warehouse_id',p_warehouse_id,
    'items',coalesce(v_items,'[]'::jsonb)
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_inventory_adjustment_balances(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_inventory_adjustment_balances(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.adjust_inventory_balance(
  p_product_id uuid,
  p_warehouse_id uuid,
  p_expected_quantity numeric,
  p_new_quantity numeric,
  p_reason text,
  p_reference text,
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
  v_product public.products%ROWTYPE;
  v_warehouse public.warehouses%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_existing public.inventory_adjustments%ROWTYPE;
  v_adjustment_id uuid;
  v_delta numeric(15,3);
  v_available numeric(15,3);
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
  v_reference text := nullif(pg_catalog.btrim(coalesce(p_reference,'')),'');
  v_notes text := nullif(pg_catalog.btrim(coalesce(p_notes,'')),'');
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to adjust inventory';
  END IF;

  IF p_product_id IS NULL OR p_warehouse_id IS NULL
     OR p_expected_quantity IS NULL OR p_new_quantity IS NULL
     OR p_expected_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_new_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_expected_quantity < 0 OR p_new_quantity < 0
     OR p_expected_quantity > 999999999999.999 OR p_new_quantity > 999999999999.999
     OR pg_catalog.round(p_expected_quantity,3) <> p_expected_quantity
     OR pg_catalog.round(p_new_quantity,3) <> p_new_quantity THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='stock quantities must be non-negative with at most three decimal places';
  END IF;

  IF v_reason IS NULL OR pg_catalog.char_length(v_reason)>1000
     OR (v_reference IS NOT NULL AND pg_catalog.char_length(v_reference)>200)
     OR (v_notes IS NOT NULL AND pg_catalog.char_length(v_notes)>1000)
     OR v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='valid reason, reference, notes and idempotency key are required';
  END IF;

  -- A retry returns the original result; reusing the same key for another payload fails.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':inventory-adjustment:' || v_key,0)
  );
  SELECT a.* INTO v_existing
    FROM public.inventory_adjustments a
   WHERE a.organization_id=v_org AND a.idempotency_key=v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.product_id IS DISTINCT FROM p_product_id
       OR v_existing.warehouse_id IS DISTINCT FROM p_warehouse_id
       OR v_existing.previous_quantity_on_hand IS DISTINCT FROM p_expected_quantity
       OR v_existing.new_quantity_on_hand IS DISTINCT FROM p_new_quantity
       OR v_existing.reason IS DISTINCT FROM v_reason
       OR v_existing.reference IS DISTINCT FROM v_reference
       OR v_existing.notes IS DISTINCT FROM v_notes THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='inventory adjustment idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'adjustment_id',v_existing.id,
      'product_id',v_existing.product_id,
      'warehouse_id',v_existing.warehouse_id,
      'previous_quantity_on_hand',v_existing.previous_quantity_on_hand,
      'new_quantity_on_hand',v_existing.new_quantity_on_hand,
      'quantity_delta',v_existing.quantity_delta,
      'reserved_quantity',v_existing.reserved_quantity,
      'quantity_available_after',v_existing.quantity_available_after,
      'idempotent_replay',true
    );
  END IF;

  SELECT p.* INTO v_product
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_org AND p.status='active'
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='product is unavailable in this organization';
  END IF;

  SELECT w.* INTO v_warehouse
    FROM public.warehouses w
   WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active
   FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse is unavailable in this organization';
  END IF;

  SELECT ib.* INTO v_balance
    FROM public.inventory_balances ib
   WHERE ib.product_id=p_product_id AND ib.warehouse_id=p_warehouse_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='no verified inventory balance exists for this product and warehouse';
  END IF;

  IF v_balance.quantity_on_hand IS DISTINCT FROM p_expected_quantity THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='stock quantity changed since it was loaded; refresh the balance before retrying';
  END IF;
  IF p_new_quantity < v_balance.quantity_reserved THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='new stock quantity cannot be below reserved stock';
  END IF;

  v_delta := p_new_quantity - v_balance.quantity_on_hand;
  INSERT INTO public.inventory_adjustments(
    organization_id,product_id,warehouse_id,
    previous_quantity_on_hand,new_quantity_on_hand,quantity_delta,
    reserved_quantity,quantity_available_after,
    reason,reference,notes,idempotency_key,created_by,created_at
  ) VALUES (
    v_org,p_product_id,p_warehouse_id,
    v_balance.quantity_on_hand,p_new_quantity,v_delta,
    v_balance.quantity_reserved,p_new_quantity-v_balance.quantity_reserved,
    v_reason,v_reference,v_notes,v_key,v_actor,v_now
  ) RETURNING id INTO v_adjustment_id;

  IF v_delta <> 0 THEN
    UPDATE public.inventory_balances
       SET quantity_on_hand=p_new_quantity,
           last_movement_at=v_now,
           updated_at=v_now
     WHERE id=v_balance.id
     RETURNING quantity_available INTO v_available;

    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,balance_after,
      reference_type,reference_id,reason,created_by,created_at
    ) VALUES (
      p_product_id,p_warehouse_id,'inventory_adjustment',v_delta,v_available,
      'inventory_adjustment',v_adjustment_id,
      pg_catalog.left(v_reason || CASE WHEN v_reference IS NULL THEN '' ELSE ' · ' || v_reference END,1000),
      v_actor,v_now
    );
  ELSE
    v_available := v_balance.quantity_available;
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES (
    v_org,v_actor,'inventory.balance.adjusted','inventory_adjustment',v_adjustment_id,
    pg_catalog.jsonb_build_object(
      'product_id',p_product_id,'warehouse_id',p_warehouse_id,
      'quantity_on_hand',v_balance.quantity_on_hand,
      'quantity_reserved',v_balance.quantity_reserved
    ),
    pg_catalog.jsonb_build_object(
      'product_id',p_product_id,'warehouse_id',p_warehouse_id,
      'previous_quantity_on_hand',v_balance.quantity_on_hand,
      'new_quantity_on_hand',p_new_quantity,
      'quantity_delta',v_delta,
      'quantity_reserved',v_balance.quantity_reserved,
      'quantity_available_after',v_available,
      'reason',v_reason,'reference',v_reference,'notes',v_notes,
      'idempotency_key',v_key
    ),
    v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'adjustment_id',v_adjustment_id,
    'product_id',p_product_id,
    'warehouse_id',p_warehouse_id,
    'previous_quantity_on_hand',v_balance.quantity_on_hand,
    'new_quantity_on_hand',p_new_quantity,
    'quantity_delta',v_delta,
    'reserved_quantity',v_balance.quantity_reserved,
    'quantity_available_after',v_available,
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.adjust_inventory_balance(uuid,uuid,numeric,numeric,text,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.adjust_inventory_balance(uuid,uuid,numeric,numeric,text,text,text,text) TO authenticated;
COMMENT ON TABLE public.inventory_adjustments IS
  'Append-only manager-approved single-product stock adjustments. Every command captures before/after quantities, reservations, reason, reference, actor, idempotency key, and links to the stock movement and audit record.';
COMMENT ON FUNCTION public.adjust_inventory_balance(uuid,uuid,numeric,numeric,text,text,text,text) IS
  'Atomic tenant-scoped single-product stock adjustment with stale-writer, reserved-stock and negative-stock guards, idempotent replay, append-only command history, inventory movement and audit logging.';
COMMENT ON FUNCTION public.get_inventory_adjustment_balances(uuid) IS
  'Returns a manager-only, tenant-scoped minimal inventory projection for the standalone stock adjustment workspace; never returns prices or costs.';

-- SOURCE: 20261116111000_inventory_adjustment_invariants.sql
ALTER TABLE public.inventory_adjustments
  ADD CONSTRAINT inventory_adjustments_target_covers_reserved_check
  CHECK (new_quantity_on_hand >= reserved_quantity);
ALTER TABLE public.inventory_adjustments
  ADD CONSTRAINT inventory_adjustments_available_matches_target_check
  CHECK (quantity_available_after = new_quantity_on_hand - reserved_quantity);

-- SOURCE: 20261116111500_authorization_capability_registry_prerequisites.sql
DO $registry_grant_state$
DECLARE
  v_has_existing_grants boolean := false;
  v_canonical_registry_already_applied boolean := false;
BEGIN
  IF pg_catalog.to_regclass('public.authorization_role_capabilities') IS NOT NULL THEN
    EXECUTE 'SELECT EXISTS (SELECT 1 FROM public.authorization_role_capabilities)'
      INTO v_has_existing_grants;
  END IF;

  IF pg_catalog.to_regclass('supabase_migrations.schema_migrations') IS NOT NULL THEN
    EXECUTE
      'SELECT EXISTS (SELECT 1 FROM supabase_migrations.schema_migrations WHERE version = $1)'
      INTO v_canonical_registry_already_applied
      USING '20261117050202';
  END IF;

  PERFORM pg_catalog.set_config(
    'nasr.authorization_role_capabilities_preexisting',
    (v_has_existing_grants OR v_canonical_registry_already_applied)::text,
    true
  );
END
$registry_grant_state$;
CREATE TABLE IF NOT EXISTS public.authorization_capabilities (
  capability_key text PRIMARY KEY,
  domain text NOT NULL,
  resource text NOT NULL,
  action text NOT NULL,
  sensitivity text NOT NULL CHECK (sensitivity IN (
    'public','commercial','catalog','inventory','customer','financial',
    'identity','operational','data','audit'
  )),
  scope_kind text NOT NULL CHECK (scope_kind IN (
    'organization','branch','warehouse','team','assigned_customer','resource_owner'
  )),
  approval_mode text NOT NULL DEFAULT 'none' CHECK (
    approval_mode IN ('none','approval_required','maker_checker')
  ),
  separation_of_duties boolean NOT NULL DEFAULT false,
  state_requirements jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (
    jsonb_typeof(state_requirements)='object'
  ),
  legacy_operation_id text UNIQUE,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp()
);
GRANT ALL ON TABLE public."authorization_capabilities" TO service_role;
CREATE TABLE IF NOT EXISTS public.authorization_role_capabilities (
  role text NOT NULL CHECK (
    role IN ('admin','manager','staff','accountant','customer_manager','customer')
  ),
  capability_key text NOT NULL
    REFERENCES public.authorization_capabilities(capability_key) ON DELETE RESTRICT,
  grant_source text NOT NULL,
  valid_from timestamptz NOT NULL DEFAULT statement_timestamp(),
  expires_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  PRIMARY KEY (role,capability_key),
  CHECK (expires_at IS NULL OR expires_at>valid_from)
);
GRANT ALL ON TABLE public."authorization_role_capabilities" TO service_role;
CREATE TABLE IF NOT EXISTS public.authorization_profile_denials (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  capability_key text NOT NULL
    REFERENCES public.authorization_capabilities(capability_key) ON DELETE RESTRICT,
  reason text NOT NULL,
  is_active boolean NOT NULL DEFAULT true,
  expires_at timestamptz,
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  updated_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  updated_at timestamptz NOT NULL DEFAULT statement_timestamp(),
  UNIQUE (organization_id,profile_id,capability_key),
  CHECK (expires_at IS NULL OR expires_at>created_at)
);
GRANT ALL ON TABLE public."authorization_profile_denials" TO service_role;
CREATE INDEX IF NOT EXISTS authorization_profile_denials_active_lookup
  ON public.authorization_profile_denials(organization_id,profile_id,capability_key)
  WHERE is_active=true;
ALTER TABLE public.authorization_capabilities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.authorization_role_capabilities ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.authorization_profile_denials ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.authorization_capabilities FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.authorization_role_capabilities FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.authorization_profile_denials FROM PUBLIC,anon,authenticated;
DO $bootstrap$
BEGIN
  IF pg_catalog.to_regprocedure('public.current_actor_has_capability(text)') IS NULL THEN
    EXECUTE $ddl$
      CREATE FUNCTION public.current_actor_has_capability(p_capability_key text)
      RETURNS boolean
      LANGUAGE sql
      STABLE
      SECURITY DEFINER
      SET search_path = ''
      AS $function$ SELECT false; $function$
    $ddl$;
    EXECUTE 'REVOKE ALL ON FUNCTION public.current_actor_has_capability(text) FROM PUBLIC,anon,authenticated';
    EXECUTE 'GRANT EXECUTE ON FUNCTION public.current_actor_has_capability(text) TO authenticated';
  END IF;
END
$bootstrap$;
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
ON CONFLICT(capability_key) DO NOTHING;
DO $seed_role_grants_if_registry_new$
BEGIN
  IF pg_catalog.current_setting('nasr.authorization_role_capabilities_preexisting',true) = 'false' THEN
    INSERT INTO public.authorization_role_capabilities(role,capability_key,grant_source) VALUES
('admin','pricing.edit_draft','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','pricing.edit_draft','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','pricing.propose','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','pricing.propose','legacy-role-parity:ADMIN_OPERATION_RULES'),('staff','pricing.propose','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','pricing.approve','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','pricing.approve','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','catalog.product.lifecycle','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','catalog.product.lifecycle','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','inventory.reorder_point.write','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','inventory.reorder_point.write','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','inventory.transfer.create','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','inventory.transfer.create','legacy-role-parity:ADMIN_OPERATION_RULES'),('staff','inventory.transfer.create','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','inventory.count.enter','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','inventory.count.enter','legacy-role-parity:ADMIN_OPERATION_RULES'),('staff','inventory.count.enter','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','inventory.count.finalize','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','inventory.count.finalize','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','customers.lifecycle.write','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','customers.lifecycle.write','legacy-role-parity:ADMIN_OPERATION_RULES'),('customer_manager','customers.lifecycle.write','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','customers.account.activate','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','customers.account.activate','legacy-role-parity:ADMIN_OPERATION_RULES'),('staff','customers.account.activate','legacy-role-parity:ADMIN_OPERATION_RULES'),('customer_manager','customers.account.activate','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','customers.read_financial','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','customers.read_financial','legacy-role-parity:ADMIN_OPERATION_RULES'),('accountant','customers.read_financial','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','imports.batch.stage','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','imports.batch.stage','legacy-role-parity:ADMIN_OPERATION_RULES'),('staff','imports.batch.stage','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','imports.batch.publish','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','imports.batch.publish','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','purchasing.orders.manage','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','purchasing.orders.manage','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','operations.task.status.write','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','operations.task.status.write','legacy-role-parity:ADMIN_OPERATION_RULES'),('staff','operations.task.status.write','legacy-role-parity:ADMIN_OPERATION_RULES'),('accountant','operations.task.status.write','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','finance.workspace.manage','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','finance.workspace.manage','legacy-role-parity:ADMIN_OPERATION_RULES'),('accountant','finance.workspace.manage','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','identity.roles.assign','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','audit.intelligence.read','legacy-role-parity:ADMIN_OPERATION_RULES'),('manager','audit.intelligence.read','legacy-role-parity:ADMIN_OPERATION_RULES'),
('admin','catalog.internal_prices.read','server-boundary:staff-product-financial-projection'),('manager','catalog.internal_prices.read','server-boundary:staff-product-financial-projection')
ON CONFLICT(role,capability_key) DO NOTHING;
  END IF;
END
$seed_role_grants_if_registry_new$;

-- SOURCE: 20261116112000_inventory_adjustment_authorization_v2.sql
INSERT INTO public.authorization_capabilities
  (capability_key,domain,resource,action,sensitivity,scope_kind,approval_mode,separation_of_duties,state_requirements,legacy_operation_id)
VALUES
  ('inventory.balance.adjust','inventory','stock_balance','adjust','inventory','organization','none',false,
   '{"requires_expected_quantity":true,"requires_reason":true,"prevents_negative":true,"prevents_below_reserved":true,"immutable_history":true}',
   'inventory_balance_adjust')
ON CONFLICT (capability_key) DO UPDATE SET
  domain=EXCLUDED.domain,
  resource=EXCLUDED.resource,
  action=EXCLUDED.action,
  sensitivity=EXCLUDED.sensitivity,
  scope_kind=EXCLUDED.scope_kind,
  approval_mode=EXCLUDED.approval_mode,
  separation_of_duties=EXCLUDED.separation_of_duties,
  state_requirements=EXCLUDED.state_requirements,
  legacy_operation_id=EXCLUDED.legacy_operation_id,
  is_active=true,
  updated_at=statement_timestamp();
INSERT INTO public.authorization_role_capabilities(role,capability_key,grant_source)
VALUES
  ('admin','inventory.balance.adjust','RBAC-V2:INVENTORY-ADJUSTMENT'),
  ('manager','inventory.balance.adjust','RBAC-V2:INVENTORY-ADJUSTMENT')
ON CONFLICT (role,capability_key) DO NOTHING;
DROP POLICY IF EXISTS inventory_adjustments_manager_read ON public.inventory_adjustments;
CREATE POLICY inventory_adjustments_capability_read
  ON public.inventory_adjustments FOR SELECT TO authenticated
  USING (
    organization_id=public.current_organization_id()
    AND public.current_actor_has_capability('inventory.balance.adjust')
  );
CREATE OR REPLACE FUNCTION public.get_inventory_adjustment_balances(p_warehouse_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_items jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.balance.adjust') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to read adjustable inventory';
  END IF;

  IF p_warehouse_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.warehouses w
     WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse is unavailable in this organization';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'product_id',p.id,
        'item_code',p.item_code,
        'product_name',p.name,
        'unit',p.unit,
        'warehouse_id',ib.warehouse_id,
        'quantity_on_hand',ib.quantity_on_hand,
        'quantity_reserved',ib.quantity_reserved,
        'quantity_available',ib.quantity_available,
        'last_movement_at',ib.last_movement_at,
        'updated_at',ib.updated_at
      ) ORDER BY p.item_code,p.id
    ),
    '[]'::jsonb
  ) INTO v_items
  FROM public.inventory_balances ib
  JOIN public.products p
    ON p.id=ib.product_id AND p.organization_id=v_org AND p.status='active'
  WHERE ib.warehouse_id=p_warehouse_id;

  RETURN pg_catalog.jsonb_build_object(
    'warehouse_id',p_warehouse_id,
    'items',coalesce(v_items,'[]'::jsonb)
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_inventory_adjustment_balances(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_inventory_adjustment_balances(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.adjust_inventory_balance(
  p_product_id uuid,
  p_warehouse_id uuid,
  p_expected_quantity numeric,
  p_new_quantity numeric,
  p_reason text,
  p_reference text,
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
  v_product public.products%ROWTYPE;
  v_warehouse public.warehouses%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_existing public.inventory_adjustments%ROWTYPE;
  v_adjustment_id uuid;
  v_delta numeric(15,3);
  v_available numeric(15,3);
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
  v_reference text := nullif(pg_catalog.btrim(coalesce(p_reference,'')),'');
  v_notes text := nullif(pg_catalog.btrim(coalesce(p_notes,'')),'');
  v_key text := pg_catalog.btrim(coalesce(p_idempotency_key,''));
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;

  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.balance.adjust') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='administrator or manager permission required to adjust inventory';
  END IF;

  IF p_product_id IS NULL OR p_warehouse_id IS NULL
     OR p_expected_quantity IS NULL OR p_new_quantity IS NULL
     OR p_expected_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_new_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_expected_quantity < 0 OR p_new_quantity < 0
     OR p_expected_quantity > 999999999999.999 OR p_new_quantity > 999999999999.999
     OR pg_catalog.round(p_expected_quantity,3) <> p_expected_quantity
     OR pg_catalog.round(p_new_quantity,3) <> p_new_quantity THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='stock quantities must be non-negative with at most three decimal places';
  END IF;

  IF v_reason IS NULL OR pg_catalog.char_length(v_reason)>1000
     OR (v_reference IS NOT NULL AND pg_catalog.char_length(v_reference)>200)
     OR (v_notes IS NOT NULL AND pg_catalog.char_length(v_notes)>1000)
     OR v_key !~ '^[A-Za-z0-9_-]{16,128}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='valid reason, reference, notes and idempotency key are required';
  END IF;

  -- A retry returns the original result; reusing the same key for another payload fails.
  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(v_org::text || ':inventory-adjustment:' || v_key,0)
  );
  SELECT a.* INTO v_existing
    FROM public.inventory_adjustments a
   WHERE a.organization_id=v_org AND a.idempotency_key=v_key
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.product_id IS DISTINCT FROM p_product_id
       OR v_existing.warehouse_id IS DISTINCT FROM p_warehouse_id
       OR v_existing.previous_quantity_on_hand IS DISTINCT FROM p_expected_quantity
       OR v_existing.new_quantity_on_hand IS DISTINCT FROM p_new_quantity
       OR v_existing.reason IS DISTINCT FROM v_reason
       OR v_existing.reference IS DISTINCT FROM v_reference
       OR v_existing.notes IS DISTINCT FROM v_notes THEN
      RAISE EXCEPTION USING ERRCODE='22023',
        MESSAGE='inventory adjustment idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'adjustment_id',v_existing.id,
      'product_id',v_existing.product_id,
      'warehouse_id',v_existing.warehouse_id,
      'previous_quantity_on_hand',v_existing.previous_quantity_on_hand,
      'new_quantity_on_hand',v_existing.new_quantity_on_hand,
      'quantity_delta',v_existing.quantity_delta,
      'reserved_quantity',v_existing.reserved_quantity,
      'quantity_available_after',v_existing.quantity_available_after,
      'idempotent_replay',true
    );
  END IF;

  SELECT p.* INTO v_product
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_org AND p.status='active'
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='product is unavailable in this organization';
  END IF;

  SELECT w.* INTO v_warehouse
    FROM public.warehouses w
   WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active
   FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='warehouse is unavailable in this organization';
  END IF;

  SELECT ib.* INTO v_balance
    FROM public.inventory_balances ib
   WHERE ib.product_id=p_product_id AND ib.warehouse_id=p_warehouse_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='no verified inventory balance exists for this product and warehouse';
  END IF;

  IF v_balance.quantity_on_hand IS DISTINCT FROM p_expected_quantity THEN
    RAISE EXCEPTION USING ERRCODE='40001',
      MESSAGE='stock quantity changed since it was loaded; refresh the balance before retrying';
  END IF;
  IF p_new_quantity < v_balance.quantity_reserved THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='new stock quantity cannot be below reserved stock';
  END IF;

  v_delta := p_new_quantity - v_balance.quantity_on_hand;
  INSERT INTO public.inventory_adjustments(
    organization_id,product_id,warehouse_id,
    previous_quantity_on_hand,new_quantity_on_hand,quantity_delta,
    reserved_quantity,quantity_available_after,
    reason,reference,notes,idempotency_key,created_by,created_at
  ) VALUES (
    v_org,p_product_id,p_warehouse_id,
    v_balance.quantity_on_hand,p_new_quantity,v_delta,
    v_balance.quantity_reserved,p_new_quantity-v_balance.quantity_reserved,
    v_reason,v_reference,v_notes,v_key,v_actor,v_now
  ) RETURNING id INTO v_adjustment_id;

  IF v_delta <> 0 THEN
    UPDATE public.inventory_balances
       SET quantity_on_hand=p_new_quantity,
           last_movement_at=v_now,
           updated_at=v_now
     WHERE id=v_balance.id
     RETURNING quantity_available INTO v_available;

    INSERT INTO public.inventory_movements(
      product_id,warehouse_id,movement_type,quantity,balance_after,
      reference_type,reference_id,reason,created_by,created_at
    ) VALUES (
      p_product_id,p_warehouse_id,'inventory_adjustment',v_delta,v_available,
      'inventory_adjustment',v_adjustment_id,
      pg_catalog.left(v_reason || CASE WHEN v_reference IS NULL THEN '' ELSE ' · ' || v_reference END,1000),
      v_actor,v_now
    );
  ELSE
    v_available := v_balance.quantity_available;
  END IF;

  INSERT INTO public.audit_logs(
    organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at
  ) VALUES (
    v_org,v_actor,'inventory.balance.adjusted','inventory_adjustment',v_adjustment_id,
    pg_catalog.jsonb_build_object(
      'product_id',p_product_id,'warehouse_id',p_warehouse_id,
      'quantity_on_hand',v_balance.quantity_on_hand,
      'quantity_reserved',v_balance.quantity_reserved
    ),
    pg_catalog.jsonb_build_object(
      'product_id',p_product_id,'warehouse_id',p_warehouse_id,
      'previous_quantity_on_hand',v_balance.quantity_on_hand,
      'new_quantity_on_hand',p_new_quantity,
      'quantity_delta',v_delta,
      'quantity_reserved',v_balance.quantity_reserved,
      'quantity_available_after',v_available,
      'reason',v_reason,'reference',v_reference,'notes',v_notes,
      'idempotency_key',v_key
    ),
    v_now
  );

  RETURN pg_catalog.jsonb_build_object(
    'adjustment_id',v_adjustment_id,
    'product_id',p_product_id,
    'warehouse_id',p_warehouse_id,
    'previous_quantity_on_hand',v_balance.quantity_on_hand,
    'new_quantity_on_hand',p_new_quantity,
    'quantity_delta',v_delta,
    'reserved_quantity',v_balance.quantity_reserved,
    'quantity_available_after',v_available,
    'idempotent_replay',false
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.adjust_inventory_balance(uuid,uuid,numeric,numeric,text,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.adjust_inventory_balance(uuid,uuid,numeric,numeric,text,text,text,text) TO authenticated;
COMMENT ON TABLE public.inventory_adjustments IS
  'Append-only manager-approved single-product stock adjustments. Every command captures before/after quantities, reservations, reason, reference, actor, idempotency key, and links to the stock movement and audit record.';
COMMENT ON FUNCTION public.adjust_inventory_balance(uuid,uuid,numeric,numeric,text,text,text,text) IS
  'Atomic tenant-scoped single-product stock adjustment with stale-writer, reserved-stock and negative-stock guards, idempotent replay, append-only command history, inventory movement and audit logging.';
COMMENT ON FUNCTION public.get_inventory_adjustment_balances(uuid) IS
  'Returns a manager-only, tenant-scoped minimal inventory projection for the standalone stock adjustment workspace; never returns prices or costs.';

-- SOURCE: 20261116113000_inventory_adjustment_capability_v2.sql
INSERT INTO public.authorization_capabilities (
  capability_key, domain, resource, action, sensitivity, scope_kind,
  approval_mode, separation_of_duties, state_requirements, legacy_operation_id
) VALUES (
  'inventory.balance.adjust',
  'inventory',
  'stock_balance',
  'adjust',
  'inventory',
  'organization',
  'none',
  false,
  '{"requires_reason":true,"server_command_only":true,"prevents_negative":true,"respects_reserved":true,"stale_writer_guard":true}',
  NULL
)
ON CONFLICT (capability_key) DO UPDATE SET
  domain = EXCLUDED.domain,
  resource = EXCLUDED.resource,
  action = EXCLUDED.action,
  sensitivity = EXCLUDED.sensitivity,
  scope_kind = EXCLUDED.scope_kind,
  approval_mode = EXCLUDED.approval_mode,
  separation_of_duties = EXCLUDED.separation_of_duties,
  state_requirements = EXCLUDED.state_requirements,
  legacy_operation_id = EXCLUDED.legacy_operation_id,
  is_active = true,
  updated_at = statement_timestamp();
INSERT INTO public.authorization_role_capabilities (role, capability_key, grant_source)
VALUES
  ('admin', 'inventory.balance.adjust', 'authorization-v2-single-item-adjustment'),
  ('manager', 'inventory.balance.adjust', 'authorization-v2-single-item-adjustment')
ON CONFLICT (role, capability_key) DO NOTHING;
CREATE OR REPLACE FUNCTION public.guard_inventory_adjustment_capability_v2()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
   WHERE p.id = public.current_profile_id()
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF auth.uid() IS NULL
     OR v_org IS NULL
     OR NEW.organization_id IS DISTINCT FROM v_org
     OR NOT public.current_actor_has_capability('inventory.balance.adjust') THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'inventory.balance.adjust capability is required for this stock adjustment';
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL ON FUNCTION public.guard_inventory_adjustment_capability_v2() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS inventory_adjustments_v2_capability_guard ON public.inventory_adjustments;
CREATE TRIGGER inventory_adjustments_v2_capability_guard
  BEFORE INSERT ON public.inventory_adjustments
  FOR EACH ROW EXECUTE FUNCTION public.guard_inventory_adjustment_capability_v2();
DROP POLICY IF EXISTS inventory_adjustments_manager_read ON public.inventory_adjustments;
CREATE POLICY inventory_adjustments_v2_tenant_read
  ON public.inventory_adjustments
  FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND public.current_actor_has_capability('inventory.balance.adjust')
  );
CREATE OR REPLACE FUNCTION public.get_inventory_adjustment_balances(p_warehouse_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_items jsonb;
BEGIN
  SELECT p.organization_id
    INTO v_org
    FROM public.profiles p
    JOIN public.organizations o ON o.id = p.organization_id AND o.is_active = true
   WHERE p.id = v_actor
     AND p.auth_user_id = auth.uid()
     AND p.is_active = true;

  IF auth.uid() IS NULL
     OR v_actor IS NULL
     OR v_org IS NULL
     OR NOT public.current_actor_has_capability('inventory.balance.adjust') THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'inventory.balance.adjust capability is required to read adjustable inventory';
  END IF;

  IF p_warehouse_id IS NULL OR NOT EXISTS (
    SELECT 1
      FROM public.warehouses w
     WHERE w.id = p_warehouse_id
       AND w.organization_id = v_org
       AND w.is_active = true
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'warehouse is unavailable in this organization';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'product_id', p.id,
        'item_code', p.item_code,
        'product_name', p.name,
        'unit', p.unit,
        'warehouse_id', ib.warehouse_id,
        'quantity_on_hand', ib.quantity_on_hand,
        'quantity_reserved', ib.quantity_reserved,
        'quantity_available', ib.quantity_available,
        'last_movement_at', ib.last_movement_at,
        'updated_at', ib.updated_at
      ) ORDER BY p.item_code, p.id
    ),
    '[]'::jsonb
  )
    INTO v_items
    FROM public.inventory_balances ib
    JOIN public.products p
      ON p.id = ib.product_id
     AND p.organization_id = v_org
     AND p.status = 'active'
   WHERE ib.warehouse_id = p_warehouse_id;

  RETURN pg_catalog.jsonb_build_object(
    'warehouse_id', p_warehouse_id,
    'items', coalesce(v_items, '[]'::jsonb)
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_inventory_adjustment_balances(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_inventory_adjustment_balances(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_inventory_adjustment_balances(uuid) IS
  'Authorization V2 scoped manager projection for inventory adjustments; exposes product identity and stock quantities only, never costs, selling prices or margins.';
NOTIFY pgrst, 'reload schema';
