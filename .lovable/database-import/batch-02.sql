-- SOURCE: 20261015160000_customer_company_memberships.sql
CREATE TABLE IF NOT EXISTS public.customer_company_memberships(
 id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
 customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
 member_role text NOT NULL CHECK(member_role IN('buyer','finance','viewer')),status text NOT NULL DEFAULT 'active' CHECK(status IN('active','revoked')),
 invited_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,accepted_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
 created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),UNIQUE(customer_id,profile_id)
);
GRANT ALL ON TABLE public."customer_company_memberships" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS customer_company_memberships_one_active_profile_idx ON public.customer_company_memberships(profile_id) WHERE status='active';
CREATE INDEX IF NOT EXISTS customer_company_memberships_customer_status_idx ON public.customer_company_memberships(customer_id,status,created_at DESC);
CREATE TABLE IF NOT EXISTS public.customer_company_invitations(
 id uuid PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
 customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
 invited_email text NOT NULL CHECK(invited_email=pg_catalog.lower(pg_catalog.btrim(invited_email))),
 member_role text NOT NULL CHECK(member_role IN('buyer','finance','viewer')),token_hash text NOT NULL UNIQUE CHECK(token_hash ~ '^[0-9a-f]{32}$'),
 status text NOT NULL DEFAULT 'pending' CHECK(status IN('pending','accepted','revoked','expired')),
 invited_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,accepted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
 expires_at timestamptz NOT NULL,accepted_at timestamptz,created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),updated_at timestamptz NOT NULL DEFAULT pg_catalog.now()
);
GRANT ALL ON TABLE public."customer_company_invitations" TO service_role;
CREATE INDEX IF NOT EXISTS customer_company_invitations_customer_status_idx ON public.customer_company_invitations(customer_id,status,created_at DESC);
CREATE INDEX IF NOT EXISTS customer_company_invitations_expiry_idx ON public.customer_company_invitations(expires_at) WHERE status='pending';
ALTER TABLE public.customer_company_memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.customer_company_invitations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_company_memberships,public.customer_company_invitations FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.current_customer_id() RETURNS uuid LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid:=public.current_profile_id(); v_customer uuid;
BEGIN
 IF auth.uid() IS NULL OR v_profile IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active AND p.organization_id=public.current_organization_id()) THEN RETURN NULL; END IF;
 SELECT m.customer_id INTO v_customer FROM public.customer_company_memberships m JOIN public.customers c ON c.id=m.customer_id AND c.organization_id=m.organization_id
 WHERE m.profile_id=v_profile AND m.status='active' AND m.organization_id=public.current_organization_id() AND c.status='approved';
 IF v_customer IS NOT NULL THEN RETURN v_customer; END IF;
 SELECT c.id INTO v_customer FROM public.customers c WHERE c.profile_id=v_profile AND c.organization_id=public.current_organization_id() ORDER BY c.created_at,c.id LIMIT 1;
 RETURN v_customer;
END;$function$;
REVOKE ALL ON FUNCTION public.current_customer_id() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_customer_id() TO authenticated;
CREATE OR REPLACE FUNCTION public.current_customer_can(p_capability text) RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid:=public.current_profile_id(); v_customer uuid:=public.current_customer_id(); v_role text;
BEGIN
 IF auth.uid() IS NULL OR v_profile IS NULL OR v_customer IS NULL THEN RETURN false; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active AND p.organization_id=public.current_organization_id()) THEN RETURN false; END IF;
 IF EXISTS(SELECT 1 FROM public.customers c WHERE c.id=v_customer AND c.profile_id=v_profile AND c.organization_id=public.current_organization_id()) THEN RETURN true; END IF;
 SELECT m.member_role INTO v_role FROM public.customer_company_memberships m WHERE m.profile_id=v_profile AND m.customer_id=v_customer AND m.organization_id=public.current_organization_id() AND m.status='active';
 IF v_role IS NULL THEN RETURN false; END IF;
 RETURN CASE v_role
 WHEN 'buyer' THEN p_capability IN('catalog.read','orders.read','orders.create','quotes.read','quotes.manage','reorder.manage','addresses.read','addresses.manage','contacts.read','contacts.manage')
 WHEN 'finance' THEN p_capability IN('orders.read','invoices.read','statement.read','payments.read','contacts.read')
 WHEN 'viewer' THEN p_capability IN('catalog.read','orders.read','contacts.read') ELSE false END;
END;$function$;
REVOKE ALL ON FUNCTION public.current_customer_can(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.current_customer_can(text) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_customer_company_invitation(p_email text,p_member_role text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid:=public.current_profile_id(); v_customer public.customers%ROWTYPE; v_email text:=pg_catalog.lower(pg_catalog.btrim(coalesce(p_email,'')));
v_role text:=pg_catalog.lower(pg_catalog.btrim(coalesce(p_member_role,''))); v_token text; v_id uuid; v_expires timestamptz:=pg_catalog.now()+interval '7 days';
BEGIN
 IF auth.uid() IS NULL OR v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sign in required'; END IF;
 IF v_email !~ '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$' OR pg_catalog.length(v_email)>254 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='أدخل بريدًا إلكترونيًا صحيحًا للدعوة'; END IF;
 IF v_role NOT IN('buyer','finance','viewer') THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='دور عضو الشركة غير مسموح'; END IF;
 SELECT c.* INTO v_customer FROM public.customers c JOIN public.profiles p ON p.id=c.profile_id
 WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active AND p.organization_id=c.organization_id AND c.organization_id=public.current_organization_id()
 ORDER BY c.created_at,c.id LIMIT 1 FOR UPDATE OF c;
 IF NOT FOUND OR v_customer.status<>'approved' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='يجب أن يكون حساب مالك الشركة نشطًا ومعتمدًا لإرسال الدعوات'; END IF;
 IF v_email=pg_catalog.lower(coalesce(auth.jwt()->>'email','')) THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='لا يمكن دعوة بريد حساب المالك نفسه'; END IF;
 UPDATE public.customer_company_invitations SET status='revoked',updated_at=pg_catalog.now() WHERE customer_id=v_customer.id AND invited_email=v_email AND status='pending';
 v_token:=pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-','')||pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-','');
 INSERT INTO public.customer_company_invitations(organization_id,customer_id,invited_email,member_role,token_hash,status,invited_by,expires_at)
 VALUES(v_customer.organization_id,v_customer.id,v_email,v_role,pg_catalog.md5(v_token),'pending',v_profile,v_expires) RETURNING id INTO v_id;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value,created_at) VALUES(v_customer.organization_id,v_profile,'customer_company_invitation.created','customer_company_invitation',v_id,pg_catalog.jsonb_build_object('member_role',v_role,'expires_at',v_expires),pg_catalog.now());
 RETURN pg_catalog.jsonb_build_object('invitation_id',v_id,'invited_email',v_email,'member_role',v_role,'invitation_token',v_token,'expires_at',v_expires);
END;$function$;
REVOKE ALL ON FUNCTION public.create_customer_company_invitation(text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_customer_company_invitation(text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.accept_customer_company_invitation(p_token text) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid:=public.current_profile_id(); v_email text:=pg_catalog.lower(pg_catalog.btrim(coalesce(auth.jwt()->>'email',''))); v_invitation public.customer_company_invitations%ROWTYPE; v_org uuid; v_roles text[]; v_membership uuid; v_company text;
BEGIN
 IF auth.uid() IS NULL OR v_profile IS NULL OR NOT EXISTS(SELECT 1 FROM public.profiles p WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='يجب تسجيل الدخول بحساب نشط لقبول الدعوة'; END IF;
 IF coalesce(p_token,'') !~ '^[0-9a-fA-F]{64}$' THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='رابط الدعوة غير صالح'; END IF;
 SELECT i.* INTO v_invitation FROM public.customer_company_invitations i WHERE i.token_hash=pg_catalog.md5(pg_catalog.lower(p_token)) FOR UPDATE;
 IF NOT FOUND OR v_invitation.status<>'pending' THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='الدعوة غير موجودة أو استُخدمت أو أُلغيت'; END IF;
 IF v_invitation.expires_at<=pg_catalog.now() THEN UPDATE public.customer_company_invitations SET status='expired',updated_at=pg_catalog.now() WHERE id=v_invitation.id; RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='انتهت صلاحية الدعوة؛ اطلب رابطًا جديدًا'; END IF;
 IF nullif(auth.jwt()->>'email_confirmed_at','') IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='أكّد بريدك الإلكتروني قبل قبول الدعوة'; END IF;
 IF v_email='' OR v_email<>v_invitation.invited_email THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='سجّل الدخول بالبريد الإلكتروني الذي استلم الدعوة'; END IF;
 SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
 IF v_org IS DISTINCT FROM v_invitation.organization_id THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='حسابك لا ينتمي إلى نطاق المؤسسة المدعوة'; END IF;
 SELECT pg_catalog.array_agg(r.role ORDER BY r.role) INTO v_roles FROM public.user_roles r WHERE r.profile_id=v_profile;
 IF NOT coalesce('customer'=ANY(v_roles),false) OR coalesce(v_roles,ARRAY[]::text[]) && ARRAY['admin','manager','staff','accountant']::text[] THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='الدعوة مخصصة لحساب عميل وليست حساب فريق تشغيل'; END IF;
 IF EXISTS(SELECT 1 FROM public.customers c WHERE c.profile_id=v_profile) THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='هذا الحساب مرتبط بالفعل بسجل عميل مستقل؛ يلزم ربطه يدويًا دون نقل تاريخه'; END IF;
 IF EXISTS(SELECT 1 FROM public.customer_company_memberships m WHERE m.profile_id=v_profile AND m.status='active') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='هذا الحساب مرتبط بالفعل بشركة أخرى'; END IF;
 INSERT INTO public.customer_company_memberships(organization_id,customer_id,profile_id,member_role,status,invited_by,accepted_at,created_at,updated_at)
 VALUES(v_invitation.organization_id,v_invitation.customer_id,v_profile,v_invitation.member_role,'active',v_invitation.invited_by,pg_catalog.now(),pg_catalog.now(),pg_catalog.now())
 ON CONFLICT(customer_id,profile_id) DO UPDATE SET member_role=EXCLUDED.member_role,status='active',invited_by=EXCLUDED.invited_by,accepted_at=pg_catalog.now(),updated_at=pg_catalog.now()
 WHERE public.customer_company_memberships.status='revoked' RETURNING id INTO v_membership;
 IF v_membership IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='تعذر تفعيل عضوية الشركة؛ تحقق من العضويات السابقة'; END IF;
 UPDATE public.customer_company_invitations SET status='accepted',accepted_by=v_profile,accepted_at=pg_catalog.now(),updated_at=pg_catalog.now() WHERE id=v_invitation.id AND status='pending';
 SELECT c.business_name INTO v_company FROM public.customers c WHERE c.id=v_invitation.customer_id AND c.organization_id=v_invitation.organization_id;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value,created_at) VALUES(v_invitation.organization_id,v_profile,'customer_company_invitation.accepted','customer_company_membership',v_membership,pg_catalog.jsonb_build_object('member_role',v_invitation.member_role),pg_catalog.now());
 RETURN pg_catalog.jsonb_build_object('membership_id',v_membership,'customer_id',v_invitation.customer_id,'company_name',v_company,'member_role',v_invitation.member_role,'status','active');
END;$function$;
REVOKE ALL ON FUNCTION public.accept_customer_company_invitation(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.accept_customer_company_invitation(text) TO authenticated;
CREATE OR REPLACE FUNCTION public.list_customer_company_members() RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid:=public.current_profile_id(); v_customer public.customers%ROWTYPE; v_members jsonb; v_invitations jsonb;
BEGIN
 IF auth.uid() IS NULL OR v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sign in required'; END IF;
 SELECT c.* INTO v_customer FROM public.customers c JOIN public.profiles p ON p.id=c.profile_id WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active AND p.organization_id=c.organization_id AND c.organization_id=public.current_organization_id() ORDER BY c.created_at,c.id LIMIT 1;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='إدارة عضوية الشركة متاحة لمالك حساب العميل فقط'; END IF;
 UPDATE public.customer_company_invitations SET status='expired',updated_at=pg_catalog.now() WHERE customer_id=v_customer.id AND status='pending' AND expires_at<=pg_catalog.now();
 SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('profile_id',m.profile_id,'full_name',p.full_name,'email',p.email,'member_role',m.member_role,'status',m.status,'accepted_at',m.accepted_at,'created_at',m.created_at,'updated_at',m.updated_at) ORDER BY (m.status='active') DESC,m.created_at DESC),'[]'::jsonb) INTO v_members FROM public.customer_company_memberships m JOIN public.profiles p ON p.id=m.profile_id WHERE m.customer_id=v_customer.id AND m.organization_id=v_customer.organization_id;
 SELECT coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('invitation_id',i.id,'invited_email',i.invited_email,'member_role',i.member_role,'status',i.status,'expires_at',i.expires_at,'created_at',i.created_at) ORDER BY i.created_at DESC),'[]'::jsonb) INTO v_invitations FROM (SELECT * FROM public.customer_company_invitations WHERE customer_id=v_customer.id AND organization_id=v_customer.organization_id ORDER BY created_at DESC LIMIT 100) i;
 RETURN pg_catalog.jsonb_build_object('company_name',v_customer.business_name,'members',v_members,'invitations',v_invitations);
END;$function$;
REVOKE ALL ON FUNCTION public.list_customer_company_members() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_customer_company_members() TO authenticated;
CREATE OR REPLACE FUNCTION public.revoke_customer_company_member(p_profile_id uuid) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid:=public.current_profile_id(); v_customer uuid; v_org uuid; v_membership uuid;
BEGIN
 IF auth.uid() IS NULL OR v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sign in required'; END IF;
 SELECT c.id,c.organization_id INTO v_customer,v_org FROM public.customers c JOIN public.profiles p ON p.id=c.profile_id WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active AND p.organization_id=c.organization_id AND c.organization_id=public.current_organization_id() ORDER BY c.created_at,c.id LIMIT 1 FOR UPDATE OF c;
 IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='إلغاء عضوية الشركة متاح لمالك الحساب فقط'; END IF;
 IF p_profile_id IS NULL OR p_profile_id=v_profile THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='لا يمكن إلغاء عضوية حساب المالك الحالي'; END IF;
 UPDATE public.customer_company_memberships m SET status='revoked',updated_at=pg_catalog.now() WHERE m.profile_id=p_profile_id AND m.customer_id=v_customer AND m.organization_id=v_org AND m.status='active' RETURNING m.id INTO v_membership;
 IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='عضوية الشركة غير نشطة أو غير موجودة'; END IF;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value,created_at) VALUES(v_org,v_profile,'customer_company_member.revoked','customer_company_membership',v_membership,pg_catalog.jsonb_build_object('member_profile_id',p_profile_id),pg_catalog.now());
 RETURN true;
END;$function$;
REVOKE ALL ON FUNCTION public.revoke_customer_company_member(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.revoke_customer_company_member(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.revoke_customer_company_invitation(p_invitation_id uuid) RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_profile uuid:=public.current_profile_id(); v_customer uuid; v_org uuid; v_changed integer;
BEGIN
 IF auth.uid() IS NULL OR v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='sign in required'; END IF;
 SELECT c.id,c.organization_id INTO v_customer,v_org FROM public.customers c JOIN public.profiles p ON p.id=c.profile_id WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active AND p.organization_id=c.organization_id AND c.organization_id=public.current_organization_id() ORDER BY c.created_at,c.id LIMIT 1;
 IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='إلغاء الدعوة متاح لمالك حساب العميل فقط'; END IF;
 UPDATE public.customer_company_invitations SET status='revoked',updated_at=pg_catalog.now() WHERE id=p_invitation_id AND customer_id=v_customer AND organization_id=v_org AND status='pending';
 GET DIAGNOSTICS v_changed=ROW_COUNT;
 IF v_changed<>1 THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='الدعوة غير معلقة أو لا تتبع هذه الشركة'; END IF;
 INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value,created_at) VALUES(v_org,v_profile,'customer_company_invitation.revoked','customer_company_invitation',p_invitation_id,pg_catalog.jsonb_build_object('status','revoked'),pg_catalog.now());
 RETURN true;
END;$function$;
REVOKE ALL ON FUNCTION public.revoke_customer_company_invitation(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.revoke_customer_company_invitation(uuid) TO authenticated;
DROP POLICY IF EXISTS own_customer_read ON public.customers;
CREATE POLICY own_customer_read ON public.customers FOR SELECT TO authenticated USING(id=public.current_customer_id() AND organization_id=public.current_organization_id());
DROP POLICY IF EXISTS own_orders_read ON public.orders;
CREATE POLICY own_orders_read ON public.orders FOR SELECT TO authenticated USING(customer_id=public.current_customer_id() AND organization_id=public.current_organization_id() AND public.current_customer_can('orders.read'));
DROP POLICY IF EXISTS own_order_items_read ON public.order_items;
CREATE POLICY own_order_items_read ON public.order_items FOR SELECT TO authenticated USING(public.current_customer_can('orders.read') AND EXISTS(SELECT 1 FROM public.orders o WHERE o.id=order_items.order_id AND o.customer_id=public.current_customer_id() AND o.organization_id=public.current_organization_id()));
DROP POLICY IF EXISTS own_order_history_read ON public.order_status_history;
CREATE POLICY own_order_history_read ON public.order_status_history FOR SELECT TO authenticated USING(public.current_customer_can('orders.read') AND EXISTS(SELECT 1 FROM public.orders o WHERE o.id=order_status_history.order_id AND o.customer_id=public.current_customer_id() AND o.organization_id=public.current_organization_id()));
DROP POLICY IF EXISTS customer_invoices_own_read ON public.customer_invoices;
CREATE POLICY customer_invoices_own_read ON public.customer_invoices FOR SELECT TO authenticated USING(customer_id=public.current_customer_id() AND organization_id=public.current_organization_id() AND public.current_customer_can('invoices.read'));
DROP POLICY IF EXISTS customer_invoice_items_own_read ON public.customer_invoice_items;
CREATE POLICY customer_invoice_items_own_read ON public.customer_invoice_items FOR SELECT TO authenticated USING(organization_id=public.current_organization_id() AND public.current_customer_can('invoices.read') AND EXISTS(SELECT 1 FROM public.customer_invoices i WHERE i.id=customer_invoice_items.invoice_id AND i.customer_id=public.current_customer_id() AND i.organization_id=customer_invoice_items.organization_id));
DROP POLICY IF EXISTS customer_payments_own_read ON public.customer_payments;
CREATE POLICY customer_payments_own_read ON public.customer_payments FOR SELECT TO authenticated USING(customer_id=public.current_customer_id() AND organization_id=public.current_organization_id() AND public.current_customer_can('payments.read'));
DROP POLICY IF EXISTS sales_quotes_own_read ON public.sales_quotes;
CREATE POLICY sales_quotes_own_read ON public.sales_quotes FOR SELECT TO authenticated USING(customer_id=public.current_customer_id() AND organization_id=public.current_organization_id() AND public.current_customer_can('quotes.read'));
DROP POLICY IF EXISTS sales_quote_items_own_read ON public.sales_quote_items;
CREATE POLICY sales_quote_items_own_read ON public.sales_quote_items FOR SELECT TO authenticated USING(organization_id=public.current_organization_id() AND public.current_customer_can('quotes.read') AND EXISTS(SELECT 1 FROM public.sales_quotes q WHERE q.id=sales_quote_items.quote_id AND q.customer_id=public.current_customer_id() AND q.organization_id=sales_quote_items.organization_id));
DROP POLICY IF EXISTS reorder_templates_own_all ON public.reorder_templates;
CREATE POLICY reorder_templates_own_all ON public.reorder_templates FOR ALL TO authenticated USING(customer_id=public.current_customer_id() AND organization_id=public.current_organization_id() AND public.current_customer_can('reorder.manage')) WITH CHECK(customer_id=public.current_customer_id() AND organization_id=public.current_organization_id() AND public.current_customer_can('reorder.manage'));
DROP POLICY IF EXISTS reorder_template_items_own_all ON public.reorder_template_items;
CREATE POLICY reorder_template_items_own_all ON public.reorder_template_items FOR ALL TO authenticated USING(organization_id=public.current_organization_id() AND public.current_customer_can('reorder.manage') AND EXISTS(SELECT 1 FROM public.reorder_templates r WHERE r.id=reorder_template_items.template_id AND r.customer_id=public.current_customer_id() AND r.organization_id=reorder_template_items.organization_id)) WITH CHECK(organization_id=public.current_organization_id() AND public.current_customer_can('reorder.manage') AND EXISTS(SELECT 1 FROM public.reorder_templates r WHERE r.id=reorder_template_items.template_id AND r.customer_id=public.current_customer_id() AND r.organization_id=reorder_template_items.organization_id));
DROP POLICY IF EXISTS customer_addresses_own_read ON public.customer_addresses;
CREATE POLICY customer_addresses_own_read ON public.customer_addresses FOR SELECT TO authenticated USING(customer_id=public.current_customer_id() AND organization_id=public.current_organization_id() AND public.current_customer_can('addresses.read'));
DROP POLICY IF EXISTS customer_company_contacts_own_read ON public.customer_company_contacts;
CREATE POLICY customer_company_contacts_own_read ON public.customer_company_contacts FOR SELECT TO authenticated USING(customer_id=public.current_customer_id() AND organization_id=public.current_organization_id() AND public.current_customer_can('contacts.read'));
CREATE OR REPLACE FUNCTION public.place_order(
  _items jsonb,
  _notes text,
  _business_name text,
  _contact_name text,
  _phone text,
  _payment_terms text DEFAULT 'cash_on_delivery',
  _idempotency_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer uuid;
  v_tier text := 'retail';
  v_customer_status text := 'pending';
  v_credit_limit numeric(15,2) := 0;
  v_current_balance numeric(15,2) := 0;
  v_order uuid;
  v_order_no text;
  v_total numeric(15,2) := 0;
  v_total_items integer := 0;
  v_line jsonb;
  v_aggregated record;
  v_payload_hash text;
  v_existing_hash text;
  v_existing_terms text;
  v_existing_order uuid;
  v_existing_order_no text;
  v_existing_total numeric(15,2);
  v_product_id uuid;
  v_quantity numeric(15,3);
  v_product public.products%ROWTYPE;
  v_unit_price numeric(15,2);
  v_line_total numeric(15,2);
  v_key text := nullif(pg_catalog.btrim(coalesce(_idempotency_key,'')),'');
  v_terms text := pg_catalog.lower(pg_catalog.btrim(coalesce(_payment_terms,'cash_on_delivery')));
BEGIN
  IF NOT public.current_customer_can('orders.create') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to place orders'; END IF;
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يجب تسجيل الدخول'; END IF;
  IF v_key IS NULL OR pg_catalog.length(v_key)<16 OR pg_catalog.length(v_key)>128
     OR v_key !~ '^[A-Za-z0-9_-]+$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح محاولة الطلب غير صالح؛ حدّث الصفحة وحاول مرة أخرى';
  END IF;
  IF v_terms NOT IN ('cash_on_delivery','credit') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='شروط الدفع غير صالحة';
  END IF;
  IF _items IS NULL OR pg_catalog.jsonb_typeof(_items)<>'array'
     OR pg_catalog.jsonb_array_length(_items)<1 OR pg_catalog.jsonb_array_length(_items)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب أن تحتوي السلة على صنف واحد إلى 100 صنف';
  END IF;
  IF pg_catalog.length(pg_catalog.btrim(coalesce(_contact_name,'')))<2
     OR pg_catalog.length(pg_catalog.btrim(coalesce(_phone,'')))<6 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الاسم ورقم الهاتف مطلوبان';
  END IF;

  -- Validate all lines before computing a stable payload fingerprint or looking up a replay.
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(_items) LOOP
    BEGIN
      v_product_id := (v_line->>'product_id')::uuid;
      v_quantity := (v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='رمز المنتج أو الكمية غير صالح';
    END;
    IF v_product_id IS NULL OR v_quantity IS NULL OR v_quantity<>pg_catalog.trunc(v_quantity)
       OR v_quantity<1 OR v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الكمية يجب أن تكون عددًا صحيحًا بين 1 و10000';
    END IF;
  END LOOP;

  SELECT pg_catalog.md5(pg_catalog.jsonb_build_object(
    'items',coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('product_id',item.product_id::text,'quantity',item.quantity) ORDER BY item.product_id),'[]'::jsonb),
    'notes',pg_catalog.left(coalesce(_notes,''),1000),
    'business_name',pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
    'contact_name',pg_catalog.left(pg_catalog.btrim(_contact_name),120),
    'phone',pg_catalog.left(pg_catalog.btrim(_phone),40),
    'payment_terms',v_terms
  )::text) INTO v_payload_hash
  FROM (
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
  ) AS item;

  -- Serialize submissions from the same authenticated profile using the same retry key.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_profile::text || ':' || v_key,0));

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
   FOR UPDATE;
  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='حسابك غير مرتبط بمؤسسة نشطة';
  END IF;

  -- If the same submission already committed, return the original server result.
  SELECT o.id,o.order_number,o.total_amount,o.idempotency_payload_hash,o.payment_terms
    INTO v_existing_order,v_existing_order_no,v_existing_total,v_existing_hash,v_existing_terms
    FROM public.orders o
   WHERE o.organization_id=v_org AND o.created_by=v_profile AND o.idempotency_key=v_key
   LIMIT 1;
  IF FOUND THEN
    IF v_existing_hash IS DISTINCT FROM v_payload_hash THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مفتاح منع التكرار استُخدم سابقًا لبيانات طلب مختلفة؛ راجع طلباتك قبل إنشاء طلب جديد';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing_order,'order_number',v_existing_order_no,'total_amount',v_existing_total,
      'payment_terms',v_existing_terms,'idempotent_replay',true
    );
  END IF;

  SELECT c.id,c.tier,c.status,coalesce(c.credit_limit,0),coalesce(c.current_balance,0)
    INTO v_customer,v_tier,v_customer_status,v_credit_limit,v_current_balance
    FROM public.customers c
   WHERE c.id=public.current_customer_id() AND c.organization_id=v_org
   ORDER BY c.created_at
   LIMIT 1
   FOR UPDATE;

  IF v_customer IS NULL THEN
    INSERT INTO public.customers(
      organization_id,profile_id,customer_code,business_name,contact_name,phone,email,tier,status
    )
    VALUES(
      v_org,v_profile,
      'CUST-'||pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
      pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
      pg_catalog.left(pg_catalog.btrim(_contact_name),120),
      pg_catalog.left(pg_catalog.btrim(_phone),40),
      (SELECT p.email FROM public.profiles p WHERE p.id=v_profile),
      'retail','pending'
    )
    RETURNING id,tier,status,coalesce(credit_limit,0),coalesce(current_balance,0)
      INTO v_customer,v_tier,v_customer_status,v_credit_limit,v_current_balance;
  END IF;

  v_tier := coalesce(nullif(v_tier,''),'retail');
  IF v_customer_status<>'approved' THEN v_tier:='retail'; END IF;
  v_order_no := 'ORD-'||pg_catalog.to_char(pg_catalog.now(),'YYMMDD')||'-'||
    pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8));

  INSERT INTO public.orders(
    organization_id,customer_id,order_number,status,notes,created_by,idempotency_key,payment_terms,
    business_name_snapshot,contact_name_snapshot,phone_snapshot,idempotency_payload_hash
  )
  VALUES(
    v_org,v_customer,v_order_no,'pending',
    pg_catalog.left(coalesce(_notes,''),1000),v_profile,v_key,v_terms,
    pg_catalog.left(coalesce(nullif(pg_catalog.btrim(_business_name),''),pg_catalog.btrim(_contact_name)),200),
    pg_catalog.left(pg_catalog.btrim(_contact_name),120),pg_catalog.left(pg_catalog.btrim(_phone),40),v_payload_hash
  )
  RETURNING id INTO v_order;

  -- Consolidate duplicate product rows and price each aggregate using the customer's tier.
  FOR v_aggregated IN
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
     ORDER BY (entry.value->>'product_id')::uuid
  LOOP
    v_product_id := v_aggregated.product_id;
    v_quantity := v_aggregated.quantity;
    IF v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='إجمالي كمية الصنف الواحد لا يمكن أن يتجاوز 10000';
    END IF;

    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active'
     FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='أحد المنتجات غير متاح في مؤسستك'; END IF;

    v_unit_price:=public.customer_product_unit_price(v_product.id,v_org,v_tier,v_quantity);

    v_line_total := pg_catalog.round(v_unit_price*v_quantity,2);
    INSERT INTO public.order_items(
      order_id,product_id,item_code,product_name_snapshot,unit_snapshot,quantity,unit_price_snapshot,line_total
    )
    VALUES(v_order,v_product.id,v_product.item_code,v_product.name,v_product.unit,v_quantity,v_unit_price,v_line_total);
    v_total := v_total+v_line_total;
    v_total_items := v_total_items+1;
  END LOOP;

  IF v_terms='credit' THEN
    IF v_customer_status<>'approved' THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الدفع الآجل متاح للحسابات التجارية المعتمدة فقط';
    END IF;
    IF v_credit_limit<=0 OR v_current_balance+v_total>v_credit_limit THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تجاوز الطلب حد الائتمان المتاح؛ اختر الدفع عند الاستلام أو تواصل مع إدارة الحساب';
    END IF;
  END IF;

  UPDATE public.orders SET total_amount=v_total,total_items=v_total_items,updated_at=pg_catalog.now() WHERE id=v_order;
  INSERT INTO public.order_status_history(order_id,to_status,changed_by,notes)
  VALUES(v_order,'pending',v_profile,'طلب من متجر العميل');

  RETURN pg_catalog.jsonb_build_object(
    'id',v_order,'order_number',v_order_no,'total_amount',v_total,
    'payment_terms',v_terms,'idempotent_replay',false
  );
END;
$$;
CREATE OR REPLACE FUNCTION public.preview_order_pricing(_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_tier text := 'retail';
  v_customer_status text := 'pending';
  v_currency text := 'YER';
  v_line jsonb;
  v_aggregated record;
  v_product public.products%ROWTYPE;
  v_product_id uuid;
  v_quantity numeric(15,3);
  v_unit_price numeric(15,2);
  v_line_total numeric(15,2);
  v_total numeric(15,2):=0;
  v_items jsonb:='[]'::jsonb;
  v_count integer:=0;
BEGIN
  IF NOT public.current_customer_can('orders.create') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to preview checkout pricing'; END IF;
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  IF _items IS NULL OR pg_catalog.jsonb_typeof(_items)<>'array' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='items must be an array';
  END IF;
  IF pg_catalog.jsonb_array_length(_items)<1 OR pg_catalog.jsonb_array_length(_items)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='cart must contain between 1 and 100 items';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active organization context required';
  END IF;

  SELECT c.tier,c.status INTO v_tier,v_customer_status
    FROM public.customers c
   WHERE c.id=public.current_customer_id() AND c.organization_id=v_org
   ORDER BY c.created_at LIMIT 1;
  IF NOT FOUND THEN
    v_tier:='retail';
    v_customer_status:='pending';
  END IF;
  v_tier:=coalesce(nullif(v_tier,''),'retail');
  IF v_customer_status<>'approved' THEN v_tier:='retail'; END IF;
  SELECT o.currency INTO v_currency FROM public.organizations o WHERE o.id=v_org;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(_items) LOOP
    BEGIN
      v_product_id:=(v_line->>'product_id')::uuid;
      v_quantity:=(v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid product id or quantity';
    END;
    IF v_product_id IS NULL OR v_quantity IS NULL OR v_quantity<>pg_catalog.trunc(v_quantity)
       OR v_quantity<1 OR v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quantity must be a positive integer not exceeding 10000';
    END IF;
  END LOOP;

  FOR v_aggregated IN
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
     ORDER BY (entry.value->>'product_id')::uuid
  LOOP
    v_product_id:=v_aggregated.product_id;
    v_quantity:=v_aggregated.quantity;
    IF v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='aggregate quantity exceeds 10000 for one product';
    END IF;
    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active'
     FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product is unavailable in this organization'; END IF;

    v_unit_price:=public.customer_product_unit_price(v_product.id,v_org,v_tier,v_quantity);
    v_line_total:=pg_catalog.round(v_unit_price*v_quantity,2);
    v_total:=v_total+v_line_total;
    v_count:=v_count+1;
    v_items:=v_items||pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'product_id',v_product.id,
      'name',v_product.name,
      'item_code',v_product.item_code,
      'unit',v_product.unit,
      'quantity',v_quantity,
      'unit_price',v_unit_price,
      'line_total',v_line_total
    ));
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'items',v_items,
    'total_amount',v_total,
    'currency',coalesce(v_currency,'YER'),
    'customer_tier',v_tier,
    'price_basis','server'
  );
END;
$$;
CREATE OR REPLACE FUNCTION public.request_sales_quote(p_lines jsonb,p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer uuid;
  v_quote uuid;
  v_line jsonb;
  v_product public.products%ROWTYPE;
  v_product_id uuid;
  v_qty numeric;
  v_count integer;
BEGIN
  IF NOT public.current_customer_can('quotes.manage') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to request quotes'; END IF;
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile;
  IF v_org IS NULL OR NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active organization context required';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote lines must be an array'; END IF;
  v_count:=pg_catalog.jsonb_array_length(p_lines);
  IF v_count<1 OR v_count>100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote must contain between 1 and 100 lines'; END IF;
  SELECT c.id INTO v_customer FROM public.customers c
   WHERE c.id=public.current_customer_id() AND c.organization_id=v_org AND c.status='approved'
   ORDER BY c.created_at LIMIT 1;
  IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='approved customer account required'; END IF;
  INSERT INTO public.sales_quotes(organization_id,customer_id,quote_number,status,notes,created_by)
  VALUES(v_org,v_customer,'Q-'||pg_catalog.to_char(pg_catalog.now(),'YYMMDD')||'-'||pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
    'requested',pg_catalog.left(pg_catalog.btrim(coalesce(p_notes,'')),1000),v_profile)
  RETURNING id INTO v_quote;
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    BEGIN
      v_product_id := (v_line->>'product_id')::uuid;
      v_qty := (v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid product id or quantity';
    END;
    IF v_product_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product_id required'; END IF;
    IF v_qty IS NULL OR v_qty<>pg_catalog.trunc(v_qty) OR v_qty<1 OR v_qty>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quantity must be a positive integer not exceeding 10000';
    END IF;
    SELECT p.* INTO v_product FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active';
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product unavailable'; END IF;
    INSERT INTO public.sales_quote_items(organization_id,quote_id,product_id,item_code,product_name_snapshot,unit_snapshot,requested_quantity)
    VALUES(v_org,v_quote,v_product.id,v_product.item_code,v_product.name,v_product.unit,v_qty);
  END LOOP;
  RETURN v_quote;
END;
$$;
CREATE OR REPLACE FUNCTION public.save_reorder_template(p_name text,p_lines jsonb,p_source_order_id uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer uuid;
  v_template uuid;
  v_line jsonb;
  v_product public.products%ROWTYPE;
  v_product_id uuid;
  v_qty numeric;
  v_name text := pg_catalog.btrim(coalesce(p_name,''));
  v_count integer;
BEGIN
  IF NOT public.current_customer_can('reorder.manage') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to manage reorder templates'; END IF;
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile;
  IF v_org IS NULL OR NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active organization context required';
  END IF;
  IF pg_catalog.length(v_name)<2 OR pg_catalog.length(v_name)>100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='template name must be 2 to 100 characters'; END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='template lines must be an array'; END IF;
  v_count:=pg_catalog.jsonb_array_length(p_lines);
  IF v_count<1 OR v_count>100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='template must contain between 1 and 100 lines'; END IF;
  SELECT c.id INTO v_customer FROM public.customers c
   WHERE c.id=public.current_customer_id() AND c.organization_id=v_org ORDER BY c.created_at LIMIT 1;
  IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account required'; END IF;
  IF p_source_order_id IS NOT NULL AND NOT EXISTS(
    SELECT 1 FROM public.orders o WHERE o.id=p_source_order_id AND o.customer_id=v_customer AND o.organization_id=v_org
  ) THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='source order is not owned by this customer'; END IF;
  INSERT INTO public.reorder_templates(organization_id,customer_id,name,source_order_id)
  VALUES(v_org,v_customer,v_name,p_source_order_id) RETURNING id INTO v_template;
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    BEGIN
      v_product_id := (v_line->>'product_id')::uuid;
      v_qty := (v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid product id or quantity';
    END;
    IF v_product_id IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product_id required'; END IF;
    IF v_qty IS NULL OR v_qty<>pg_catalog.trunc(v_qty) OR v_qty<1 OR v_qty>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quantity must be a positive integer not exceeding 10000';
    END IF;
    SELECT p.* INTO v_product FROM public.products p
     WHERE p.id=v_product_id AND p.organization_id=v_org AND p.status='active';
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product unavailable'; END IF;
    INSERT INTO public.reorder_template_items(organization_id,template_id,product_id,item_code,product_name_snapshot,quantity)
    VALUES(v_org,v_template,v_product.id,v_product.item_code,v_product.name,v_qty);
  END LOOP;
  RETURN v_template;
END;
$$;
CREATE OR REPLACE FUNCTION public.customer_respond_to_quote(p_quote_id uuid,p_accept boolean)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid;
BEGIN
  IF NOT public.current_customer_can('quotes.manage') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to respond to quotes'; END IF;
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  v_customer:=public.current_customer_id();
  IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account required'; END IF;
  UPDATE public.sales_quotes q
     SET status=CASE WHEN p_accept THEN 'accepted' ELSE 'rejected' END, updated_at=pg_catalog.now()
   WHERE q.id=p_quote_id AND q.customer_id=v_customer AND q.status='quoted';
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='quote is unavailable or no longer awaiting a response'; END IF;
END;
$$;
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

  IF NOT public.current_customer_can('statement.read') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company member is not allowed to read the account statement'; END IF;

  SELECT c.id, c.organization_id INTO v_customer, v_org
    FROM public.customers c WHERE c.id=public.current_customer_id();

  IF v_customer IS NULL OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account is not linked to the active profile';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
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
    'total_amount',i.total_amount
  ) ORDER BY i.issued_at DESC),'[]'::jsonb)
    INTO v_invoices
    FROM (
      SELECT ci.*
        FROM public.customer_invoices ci
       WHERE ci.organization_id=v_org AND ci.customer_id=v_customer
       ORDER BY ci.issued_at DESC, ci.id
       LIMIT 200
    ) i;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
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

  RETURN jsonb_build_object('invoices',v_invoices,'payments',v_payments);
END;
$$;
CREATE OR REPLACE FUNCTION public.submit_customer_order(
  _items jsonb,
  _notes text,
  _business_name text,
  _contact_name text,
  _phone text,
  _payment_terms text DEFAULT 'cash_on_delivery',
  _idempotency_key text DEFAULT NULL,
  _delivery_address_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer_id uuid;
  v_org uuid;
  v_order_id uuid;
  v_order_number text;
  v_result jsonb;
  v_address public.customer_addresses%ROWTYPE;
  v_snapshot jsonb;
  v_fingerprint text;
  v_existing_fingerprint text;
  v_replay boolean := false;
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يجب تسجيل الدخول لإرسال الطلب';
  END IF;

  IF _delivery_address_id IS NOT NULL THEN
    SELECT c.id,c.organization_id INTO v_customer_id,v_org FROM public.customers c WHERE c.id=public.current_customer_id() AND c.organization_id=public.current_organization_id();

    IF v_customer_id IS NULL OR v_org IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='احفظ عنوان توصيل مرتبطًا بحساب العميل أولًا';
    END IF;

    SELECT a.* INTO v_address
      FROM public.customer_addresses a
     WHERE a.id=_delivery_address_id
       AND a.customer_id=v_customer_id
       AND a.organization_id=v_org
     FOR SHARE;

    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='عنوان التوصيل غير موجود أو لا يتبع حسابك';
    END IF;

    -- This immutable snapshot protects the order if the customer later edits or deletes the saved address.
    v_snapshot := pg_catalog.jsonb_build_object(
      'label',v_address.label,
      'recipient_name',v_address.recipient_name,
      'phone',v_address.phone,
      'address_line1',v_address.address_line1,
      'address_line2',v_address.address_line2,
      'city',v_address.city,
      'region',v_address.region,
      'postal_code',v_address.postal_code,
      'country',v_address.country,
      'delivery_instructions',v_address.delivery_instructions
    );
  ELSE
    v_snapshot := NULL;
  END IF;

  v_fingerprint := pg_catalog.md5(coalesce(v_snapshot::text,'null'));

  -- The shared server-side command retains authoritative pricing, credit, inventory and base idempotency.
  v_result := public.place_order(
    _items,_notes,_business_name,_contact_name,_phone,_payment_terms,_idempotency_key
  );
  v_order_id := (v_result->>'id')::uuid;
  v_replay := coalesce((v_result->>'idempotent_replay')::boolean,false);

  SELECT o.organization_id,o.customer_id,o.order_number,o.delivery_address_fingerprint
    INTO v_org,v_customer_id,v_order_number,v_existing_fingerprint
    FROM public.orders o
   WHERE o.id=v_order_id
     AND o.created_by=v_profile
     AND o.organization_id=(
       SELECT p.organization_id FROM public.profiles p
       WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
     )
   FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='تعذر التحقق من ملكية الطلب بعد الحفظ';
  END IF;

  IF _delivery_address_id IS NOT NULL
     AND v_address.customer_id IS DISTINCT FROM v_customer_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='عنوان التوصيل لا يتبع سجل العميل المرتبط بالطلب';
  END IF;

  IF v_replay THEN
    -- An old no-address retry can be safely initialized; an existing addressed order may never be
    -- silently rebound to a different or edited address under the same idempotency key.
    IF v_existing_fingerprint IS NULL AND _delivery_address_id IS NULL THEN
      UPDATE public.orders
         SET delivery_address_fingerprint=v_fingerprint
       WHERE id=v_order_id AND created_by=v_profile AND organization_id=v_org;
    ELSIF v_existing_fingerprint IS DISTINCT FROM v_fingerprint THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تغير عنوان التوصيل عن محاولة الطلب الأصلية؛ راجع طلباتك قبل إعادة الإرسال';
    END IF;
  ELSE
    UPDATE public.orders
       SET delivery_address_id=_delivery_address_id,
           delivery_address_snapshot=v_snapshot,
           delivery_address_fingerprint=v_fingerprint,
           updated_at=pg_catalog.now()
     WHERE id=v_order_id AND created_by=v_profile AND organization_id=v_org;

    -- The business event is committed with the order and its frozen destination, then processed idempotently.
    INSERT INTO public.outbox_events (
      organization_id,event_type,aggregate_id,payload,idempotency_key
    )
    VALUES (
      v_org,
      'OrderCreated',
      v_order_id,
      pg_catalog.jsonb_build_object(
        'order_id',v_order_id,
        'order_number',v_order_number,
        'customer_id',v_customer_id,
        'delivery_address_snapshot',v_snapshot
      ),
      'order-created:'||v_order_id::text
    )
    ON CONFLICT (organization_id,event_type,idempotency_key) WHERE idempotency_key IS NOT NULL DO NOTHING;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id',v_result->'id',
    'order_number',v_result->'order_number',
    'status','pending',
    'payment_terms',v_result->'payment_terms',
    'idempotent_replay',v_replay
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.save_customer_address(
  p_address_id uuid,
  p_label text,
  p_recipient_name text,
  p_phone text,
  p_address_line1 text,
  p_address_line2 text,
  p_city text,
  p_region text,
  p_postal_code text,
  p_country text,
  p_delivery_instructions text,
  p_is_default boolean
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer_id uuid;
  v_organization_id uuid;
  v_existing_default boolean := false;
  v_make_default boolean := false;
  v_replacement_id uuid;
  v_address_id uuid;
  v_label text := pg_catalog.btrim(coalesce(p_label, ''));
  v_recipient_name text := pg_catalog.btrim(coalesce(p_recipient_name, ''));
  v_phone text := pg_catalog.btrim(coalesce(p_phone, ''));
  v_address_line1 text := pg_catalog.btrim(coalesce(p_address_line1, ''));
  v_address_line2 text := nullif(pg_catalog.btrim(coalesce(p_address_line2, '')), '');
  v_city text := pg_catalog.btrim(coalesce(p_city, ''));
  v_region text := nullif(pg_catalog.btrim(coalesce(p_region, '')), '');
  v_postal_code text := nullif(pg_catalog.btrim(coalesce(p_postal_code, '')), '');
  v_country text := pg_catalog.upper(pg_catalog.btrim(coalesce(p_country, 'YE')));
  v_delivery_instructions text := nullif(pg_catalog.btrim(coalesce(p_delivery_instructions, '')), '');
BEGIN
  IF NOT public.current_customer_can('addresses.manage') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company capability required'; END IF;
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.id,c.organization_id INTO v_customer_id,v_organization_id FROM public.customers c WHERE c.id=public.current_customer_id() AND c.organization_id=public.current_organization_id() FOR UPDATE OF c;

  IF v_customer_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'an active customer account is required';
  END IF;

  IF pg_catalog.length(v_label) NOT BETWEEN 1 AND 50
     OR pg_catalog.length(v_recipient_name) NOT BETWEEN 2 AND 120
     OR pg_catalog.length(v_phone) NOT BETWEEN 7 AND 32
     OR pg_catalog.length(v_address_line1) NOT BETWEEN 3 AND 180
     OR pg_catalog.length(v_city) NOT BETWEEN 2 AND 100
     OR v_country !~ '^[A-Z]{2}$'
     OR pg_catalog.length(coalesce(v_address_line2, '')) > 180
     OR pg_catalog.length(coalesce(v_region, '')) > 100
     OR pg_catalog.length(coalesce(v_postal_code, '')) > 24
     OR pg_catalog.length(coalesce(v_delivery_instructions, '')) > 1000 THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'customer address fields are invalid or exceed their allowed lengths';
  END IF;

  IF p_address_id IS NOT NULL THEN
    SELECT a.is_default INTO v_existing_default
    FROM public.customer_addresses a
    WHERE a.id = p_address_id
      AND a.customer_id = v_customer_id
      AND a.organization_id = v_organization_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer address not found or not owned by this account';
    END IF;
  END IF;

  IF coalesce(p_is_default, false) THEN
    v_make_default := true;
  ELSIF p_address_id IS NULL THEN
    v_make_default := NOT EXISTS (
      SELECT 1 FROM public.customer_addresses a WHERE a.customer_id = v_customer_id
    );
  ELSIF v_existing_default THEN
    SELECT a.id INTO v_replacement_id
    FROM public.customer_addresses a
    WHERE a.customer_id = v_customer_id AND a.id <> p_address_id
    ORDER BY a.updated_at DESC, a.created_at DESC, a.id DESC
    LIMIT 1
    FOR UPDATE;
    v_make_default := v_replacement_id IS NULL;
  ELSE
    v_make_default := NOT EXISTS (
      SELECT 1 FROM public.customer_addresses a
      WHERE a.customer_id = v_customer_id AND a.id <> p_address_id AND a.is_default = true
    );
  END IF;

  IF v_make_default THEN
    UPDATE public.customer_addresses
    SET is_default = false, updated_at = pg_catalog.now()
    WHERE customer_id = v_customer_id AND id IS DISTINCT FROM p_address_id AND is_default = true;
  END IF;

  IF p_address_id IS NULL THEN
    INSERT INTO public.customer_addresses (
      organization_id, customer_id, label, recipient_name, phone, address_line1,
      address_line2, city, region, postal_code, country, delivery_instructions, is_default
    )
    VALUES (
      v_organization_id, v_customer_id, v_label, v_recipient_name, v_phone, v_address_line1,
      v_address_line2, v_city, v_region, v_postal_code, v_country, v_delivery_instructions, v_make_default
    )
    RETURNING id INTO v_address_id;
  ELSE
    UPDATE public.customer_addresses
    SET label = v_label, recipient_name = v_recipient_name, phone = v_phone,
        address_line1 = v_address_line1, address_line2 = v_address_line2,
        city = v_city, region = v_region, postal_code = v_postal_code,
        country = v_country, delivery_instructions = v_delivery_instructions,
        is_default = v_make_default, updated_at = pg_catalog.now()
    WHERE id = p_address_id AND customer_id = v_customer_id AND organization_id = v_organization_id
    RETURNING id INTO v_address_id;
    IF v_address_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer address could not be updated';
    END IF;
  END IF;

  IF v_replacement_id IS NOT NULL AND NOT v_make_default THEN
    UPDATE public.customer_addresses
    SET is_default = true, updated_at = pg_catalog.now()
    WHERE id = v_replacement_id AND customer_id = v_customer_id;
  END IF;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
  ) VALUES (
    v_organization_id, v_profile,
    CASE WHEN p_address_id IS NULL THEN 'customer_address.created' ELSE 'customer_address.updated' END,
    'customer_address', v_address_id,
    CASE WHEN p_address_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object('is_default', v_existing_default) END,
    pg_catalog.jsonb_build_object('is_default', v_make_default), pg_catalog.now()
  );
  RETURN v_address_id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.delete_customer_address(p_address_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer_id uuid;
  v_organization_id uuid;
  v_was_default boolean;
  v_replacement_id uuid;
BEGIN
  IF NOT public.current_customer_can('addresses.manage') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company capability required'; END IF;
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.id,c.organization_id INTO v_customer_id,v_organization_id FROM public.customers c WHERE c.id=public.current_customer_id() AND c.organization_id=public.current_organization_id() FOR UPDATE OF c;

  IF v_customer_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'an active customer account is required';
  END IF;

  DELETE FROM public.customer_addresses a
  WHERE a.id = p_address_id AND a.customer_id = v_customer_id AND a.organization_id = v_organization_id
  RETURNING a.is_default INTO v_was_default;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'customer address not found or not owned by this account';
  END IF;

  IF v_was_default THEN
    SELECT a.id INTO v_replacement_id
    FROM public.customer_addresses a
    WHERE a.customer_id = v_customer_id
    ORDER BY a.updated_at DESC, a.created_at DESC, a.id DESC
    LIMIT 1
    FOR UPDATE;
    IF v_replacement_id IS NOT NULL THEN
      UPDATE public.customer_addresses
      SET is_default = true, updated_at = pg_catalog.now()
      WHERE id = v_replacement_id AND customer_id = v_customer_id;
    END IF;
  END IF;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
  ) VALUES (
    v_organization_id, v_profile, 'customer_address.deleted', 'customer_address',
    p_address_id, pg_catalog.jsonb_build_object('is_default', v_was_default), NULL, pg_catalog.now()
  );
  RETURN true;
END;
$function$;
CREATE OR REPLACE FUNCTION public.save_customer_company_contact(
  p_contact_id uuid,
  p_full_name text,
  p_job_title text,
  p_department text,
  p_phone text,
  p_email text,
  p_is_primary boolean
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer_id uuid;
  v_organization_id uuid;
  v_existing public.customer_company_contacts%ROWTYPE;
  v_contact_id uuid;
  v_make_primary boolean := false;
  v_full_name text := pg_catalog.btrim(coalesce(p_full_name, ''));
  v_job_title text := nullif(pg_catalog.btrim(coalesce(p_job_title, '')), '');
  v_department text := nullif(pg_catalog.btrim(coalesce(p_department, '')), '');
  v_phone text := pg_catalog.btrim(coalesce(p_phone, ''));
  v_email text := nullif(pg_catalog.lower(pg_catalog.btrim(coalesce(p_email, ''))), '');
  v_changes text[] := ARRAY[]::text[];
BEGIN
  IF NOT public.current_customer_can('contacts.manage') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company capability required'; END IF;
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.id,c.organization_id INTO v_customer_id,v_organization_id FROM public.customers c WHERE c.id=public.current_customer_id() AND c.organization_id=public.current_organization_id() FOR UPDATE OF c;

  IF v_customer_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'an active customer account is required';
  END IF;

  IF pg_catalog.length(v_full_name) NOT BETWEEN 2 AND 120
     OR pg_catalog.length(v_phone) NOT BETWEEN 7 AND 32
     OR pg_catalog.length(coalesce(v_job_title, '')) > 80
     OR pg_catalog.length(coalesce(v_department, '')) > 80
     OR pg_catalog.length(coalesce(v_email, '')) > 254
     OR (v_email IS NOT NULL AND v_email !~* '^[^[:space:]@]+@[^[:space:]@]+[.][^[:space:]@]+$') THEN
    RAISE EXCEPTION USING ERRCODE = '22023', MESSAGE = 'company contact fields are invalid or exceed their allowed lengths';
  END IF;

  IF p_contact_id IS NOT NULL THEN
    SELECT * INTO v_existing
    FROM public.customer_company_contacts c
    WHERE c.id = p_contact_id
      AND c.customer_id = v_customer_id
      AND c.organization_id = v_organization_id
    FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'company contact not found or not owned by this account';
    END IF;
    v_changes := ARRAY[]::text[];
    IF v_existing.full_name IS DISTINCT FROM v_full_name THEN v_changes := pg_catalog.array_append(v_changes, 'full_name'); END IF;
    IF v_existing.job_title IS DISTINCT FROM v_job_title THEN v_changes := pg_catalog.array_append(v_changes, 'job_title'); END IF;
    IF v_existing.department IS DISTINCT FROM v_department THEN v_changes := pg_catalog.array_append(v_changes, 'department'); END IF;
    IF v_existing.phone IS DISTINCT FROM v_phone THEN v_changes := pg_catalog.array_append(v_changes, 'phone'); END IF;
    IF v_existing.email IS DISTINCT FROM v_email THEN v_changes := pg_catalog.array_append(v_changes, 'email'); END IF;
  ELSE
    v_changes := ARRAY['full_name','job_title','department','phone','email'];
  END IF;

  IF coalesce(p_is_primary, false) THEN
    v_make_primary := true;
  ELSIF p_contact_id IS NULL THEN
    v_make_primary := NOT EXISTS (
      SELECT 1 FROM public.customer_company_contacts c WHERE c.customer_id = v_customer_id AND c.is_primary
    );
  ELSIF v_existing.is_primary THEN
    v_make_primary := true;
  ELSE
    v_make_primary := false;
  END IF;

  IF v_make_primary THEN
    UPDATE public.customer_company_contacts
    SET is_primary = false, updated_at = pg_catalog.now(), updated_by = v_profile
    WHERE customer_id = v_customer_id AND organization_id = v_organization_id
      AND id IS DISTINCT FROM p_contact_id AND is_primary = true;
  END IF;

  IF p_contact_id IS NULL THEN
    INSERT INTO public.customer_company_contacts (
      organization_id, customer_id, full_name, job_title, department, phone, email,
      is_primary, created_by, updated_by
    )
    VALUES (
      v_organization_id, v_customer_id, v_full_name, v_job_title, v_department, v_phone, v_email,
      v_make_primary, v_profile, v_profile
    )
    RETURNING id INTO v_contact_id;
  ELSE
    UPDATE public.customer_company_contacts
    SET full_name = v_full_name, job_title = v_job_title, department = v_department,
        phone = v_phone, email = v_email, is_primary = v_make_primary,
        updated_at = pg_catalog.now(), updated_by = v_profile
    WHERE id = p_contact_id AND customer_id = v_customer_id AND organization_id = v_organization_id
    RETURNING id INTO v_contact_id;
    IF v_contact_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'company contact could not be updated';
    END IF;
  END IF;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
  ) VALUES (
    v_organization_id, v_profile,
    CASE WHEN p_contact_id IS NULL THEN 'customer_company_contact.created' ELSE 'customer_company_contact.updated' END,
    'customer_company_contact', v_contact_id,
    CASE WHEN p_contact_id IS NULL THEN NULL
      ELSE pg_catalog.jsonb_build_object('fields_changed', to_jsonb(v_changes), 'is_primary', v_existing.is_primary) END,
    pg_catalog.jsonb_build_object('fields_changed', to_jsonb(v_changes), 'is_primary', v_make_primary),
    pg_catalog.now()
  );
  RETURN v_contact_id;
END;
$function$;
CREATE OR REPLACE FUNCTION public.delete_customer_company_contact(p_contact_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer_id uuid;
  v_organization_id uuid;
  v_was_primary boolean;
  v_replacement_id uuid;
BEGIN
  IF NOT public.current_customer_can('contacts.manage') THEN RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='company capability required'; END IF;
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.id,c.organization_id INTO v_customer_id,v_organization_id FROM public.customers c WHERE c.id=public.current_customer_id() AND c.organization_id=public.current_organization_id() FOR UPDATE OF c;

  IF v_customer_id IS NULL OR v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'an active customer account is required';
  END IF;

  DELETE FROM public.customer_company_contacts c
  WHERE c.id = p_contact_id AND c.customer_id = v_customer_id AND c.organization_id = v_organization_id
  RETURNING c.is_primary INTO v_was_primary;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'company contact not found or not owned by this account';
  END IF;

  IF v_was_primary THEN
    SELECT c.id INTO v_replacement_id
    FROM public.customer_company_contacts c
    WHERE c.customer_id = v_customer_id AND c.organization_id = v_organization_id
    ORDER BY c.updated_at DESC, c.created_at DESC, c.id DESC
    LIMIT 1
    FOR UPDATE;
    IF v_replacement_id IS NOT NULL THEN
      UPDATE public.customer_company_contacts
      SET is_primary = true, updated_at = pg_catalog.now(), updated_by = v_profile
      WHERE id = v_replacement_id AND customer_id = v_customer_id;
      INSERT INTO public.audit_logs (
        organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
      ) VALUES (
        v_organization_id, v_profile, 'customer_company_contact.primary_changed',
        'customer_company_contact', v_replacement_id,
        pg_catalog.jsonb_build_object('is_primary', false),
        pg_catalog.jsonb_build_object('is_primary', true), pg_catalog.now()
      );
    END IF;
  END IF;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
  ) VALUES (
    v_organization_id, v_profile, 'customer_company_contact.deleted', 'customer_company_contact',
    p_contact_id, pg_catalog.jsonb_build_object('is_primary', v_was_primary), NULL, pg_catalog.now()
  );
  RETURN true;
END;
$function$;

-- SOURCE: 20261015170000_onyx_order_export_audit.sql
CREATE OR REPLACE FUNCTION public.record_onyx_order_export(
  p_order_id uuid,
  p_item_count integer
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_order public.orders%ROWTYPE;
  v_item_count integer;
  v_audit_id uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff permission required to prepare an Onyx export';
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

  IF p_order_id IS NULL OR p_item_count IS NULL OR p_item_count < 1 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='valid order and item count are required';
  END IF;

  SELECT o.*
    INTO v_order
    FROM public.orders o
   WHERE o.id=p_order_id
     AND o.organization_id=v_org
   FOR SHARE;

  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='order not found in the active organization';
  END IF;

  IF v_order.status NOT IN ('confirmed','processing','shipped','delivered')
     OR coalesce(v_order.quantity_review_required,false) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='only approved orders may be prepared for Onyx export';
  END IF;

  SELECT count(*)::integer
    INTO v_item_count
    FROM public.order_items oi
   WHERE oi.order_id=v_order.id;

  IF v_item_count < 1 OR p_item_count <> v_item_count THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='export item count does not match the persisted order';
  END IF;

  INSERT INTO public.audit_logs (
    organization_id,
    actor_id,
    action,
    entity_type,
    entity_id,
    old_value,
    new_value,
    created_at
  ) VALUES (
    v_org,
    v_actor,
    'onyx_export.prepared',
    'order',
    v_order.id,
    NULL,
    pg_catalog.jsonb_build_object(
      'format', 'xlsx',
      'profile', 'onyx-order-27/v1',
      'column_count', 27,
      'item_count', v_item_count,
      'order_number', v_order.order_number,
      'order_status', v_order.status,
      'compatibility_verified', false,
      'download_completion_verified', false,
      'generated_at', pg_catalog.now()
    ),
    pg_catalog.now()
  )
  RETURNING id INTO v_audit_id;

  RETURN v_audit_id;
END;
$$;
REVOKE ALL ON FUNCTION public.record_onyx_order_export(uuid,integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_onyx_order_export(uuid,integer) TO authenticated;
COMMENT ON FUNCTION public.record_onyx_order_export(uuid,integer) IS
  'Writes a tenant-scoped audit record after the client prepares the canonical Onyx XLSX. It does not assert browser download completion or target Onyx import acceptance.';

-- SOURCE: 20261015180000_storefront_customer_tier_prices.sql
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
BEGIN
  IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids) = 0 THEN
    RETURN;
  END IF;

  IF pg_catalog.cardinality(p_product_ids) > 500
     OR pg_catalog.array_position(p_product_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product batch must contain at most 500 non-null ids';
  END IF;

  IF p_quantity IS NULL
     OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity <> pg_catalog.trunc(p_quantity)
     OR p_quantity < 1
     OR p_quantity > 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='price quantity must be an integer between 1 and 10000';
  END IF;

  IF auth.uid() IS NULL THEN
    v_organization_id := public.public_storefront_organization_id();
  ELSE
    SELECT p.id, p.organization_id,
           EXISTS (
             SELECT 1
               FROM public.user_roles r
              WHERE r.profile_id = p.id
                AND r.role IN ('admin','manager','staff','accountant')
           )
      INTO v_profile_id, v_organization_id, v_is_staff
      FROM public.profiles p
     WHERE p.auth_user_id = auth.uid()
       AND p.is_active = true
     ORDER BY p.created_at, p.id
     LIMIT 1;

    IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active profile and organization required to resolve catalog prices';
    END IF;

    IF NOT v_is_staff THEN
      v_customer_id := public.current_customer_id();
      IF v_customer_id IS NOT NULL THEN
        SELECT c.status, c.tier
          INTO v_customer_status, v_tier
          FROM public.customers c
         WHERE c.id = v_customer_id
           AND c.organization_id = v_organization_id;
        IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
          v_tier := 'retail';
        ELSE
          v_tier := coalesce(nullif(v_tier,''),'retail');
        END IF;
      ELSE
        v_tier := 'retail';
      END IF;
    END IF;
  END IF;

  IF v_organization_id IS NULL
     OR NOT EXISTS (
       SELECT 1
         FROM public.organizations o
        WHERE o.id = v_organization_id
          AND o.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active storefront organization is required';
  END IF;

  RETURN QUERY
    SELECT p.id,
           CASE WHEN v_is_staff THEN pg_catalog.round(p.base_price,2)
                ELSE public.customer_product_unit_price(p.id, v_organization_id, v_tier, p_quantity)
           END::numeric(15,2)
      FROM public.products p
     WHERE p.id = ANY(p_product_ids)
       AND p.organization_id = v_organization_id
       AND p.status = 'active'
     ORDER BY p.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) IS
  'Returns only product_id and the caller-specific unit price. Organization and approved customer tier are derived server-side; raw tier-price rows remain inaccessible to browser roles.';

-- SOURCE: 20261015190000_outbox_worker_lifecycle.sql
CREATE TABLE IF NOT EXISTS public.outbox_event_deliveries (
  event_id uuid NOT NULL REFERENCES public.outbox_events(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  consumer_key text NOT NULL CHECK (length(btrim(consumer_key)) BETWEEN 1 AND 100),
  completed_at timestamptz NOT NULL DEFAULT now(),
  result jsonb NOT NULL DEFAULT '{}'::jsonb,
  PRIMARY KEY (event_id, consumer_key)
);
GRANT ALL ON TABLE public."outbox_event_deliveries" TO service_role;
ALTER TABLE public.outbox_event_deliveries ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.outbox_event_deliveries FROM PUBLIC, anon, authenticated, service_role;
CREATE INDEX IF NOT EXISTS outbox_events_processing_lease_idx
  ON public.outbox_events(locked_at, created_at)
  WHERE status = 'processing';
COMMENT ON TABLE public.outbox_event_deliveries IS
  'Idempotency receipts for outbox consumers. Each receipt is committed atomically with its internal side effects.';
CREATE OR REPLACE FUNCTION public.claim_outbox_events(
  p_worker text,
  p_limit integer DEFAULT 25,
  p_lease_seconds integer DEFAULT 300,
  p_event_id uuid DEFAULT NULL
)
RETURNS SETOF public.outbox_events
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF coalesce(length(btrim(p_worker)),0) < 1 OR length(p_worker) > 120
     OR p_limit IS NULL OR p_limit < 1 OR p_limit > 100
     OR p_lease_seconds IS NULL OR p_lease_seconds < 30 OR p_lease_seconds > 3600 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid outbox worker, batch size, or lease';
  END IF;

  IF coalesce(current_setting('request.jwt.claim.role', true),'') <> 'service_role'
     AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='outbox claiming requires a trusted worker';
  END IF;

  -- A process that repeatedly crashes is terminal after the configured max attempts.
  UPDATE public.outbox_events e
     SET status='dead_letter',
         dead_letter_at=coalesce(e.dead_letter_at,now()),
         locked_at=NULL,
         locked_by=NULL,
         error_class=coalesce(e.error_class,'retry_exhausted'),
         last_error=coalesce(e.last_error,pg_catalog.jsonb_build_object(
           'error_class','retry_exhausted',
           'message','Worker lease expired after maximum attempts'
         ))
   WHERE e.attempts >= 8
     AND (p_event_id IS NULL OR e.id=p_event_id)
     AND (
       (e.status IN ('pending','retry') AND e.next_attempt_at <= now())
       OR (e.status='processing' AND e.locked_at IS NOT NULL
           AND e.locked_at <= now() - (p_lease_seconds * interval '1 second'))
     );

  RETURN QUERY
  WITH picked AS (
    SELECT e.id
      FROM public.outbox_events e
     WHERE (p_event_id IS NULL OR e.id=p_event_id)
       AND e.attempts < 8
       AND (
         (e.status IN ('pending','retry') AND e.next_attempt_at <= now())
         OR (e.status='processing' AND e.locked_at IS NOT NULL
             AND e.locked_at <= now() - (p_lease_seconds * interval '1 second'))
       )
     ORDER BY e.next_attempt_at,e.created_at,e.id
     FOR UPDATE SKIP LOCKED
     LIMIT p_limit
  )
  UPDATE public.outbox_events e
     SET status='processing',
         locked_by=p_worker,
         locked_at=now(),
         last_attempt_at=now(),
         attempts=e.attempts+1,
         last_error=NULL,
         error_class=NULL
    FROM picked
   WHERE e.id=picked.id
  RETURNING e.*;
END;
$function$;
CREATE OR REPLACE FUNCTION public.process_outbox_event(
  p_event_id uuid,
  p_worker text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_event public.outbox_events%ROWTYPE;
  v_order_number text;
  v_order_status text;
  v_delivery_id uuid;
  v_notifications integer := 0;
BEGIN
  IF p_event_id IS NULL OR coalesce(length(btrim(p_worker)),0) < 1 OR length(p_worker)>120 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid outbox event or worker';
  END IF;
  IF coalesce(current_setting('request.jwt.claim.role',true),'') <> 'service_role'
     AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='outbox processing requires a trusted worker';
  END IF;

  SELECT e.* INTO v_event
    FROM public.outbox_events e
   WHERE e.id=p_event_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='outbox event not found';
  END IF;

  IF v_event.status='processed' THEN
    RETURN pg_catalog.jsonb_build_object('status','already_processed','event_id',v_event.id);
  END IF;
  IF v_event.status<>'processing' OR v_event.locked_by IS DISTINCT FROM p_worker THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='outbox event is not leased to this worker';
  END IF;
  IF v_event.organization_id IS NULL OR v_event.event_type<>'OrderCreated' OR v_event.aggregate_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='0A000', MESSAGE='unsupported outbox event type or missing tenant/aggregate';
  END IF;

  SELECT o.order_number,o.status
    INTO v_order_number,v_order_status
    FROM public.orders o
   WHERE o.id=v_event.aggregate_id
     AND o.organization_id=v_event.organization_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='23503', MESSAGE='OrderCreated aggregate is missing from its organization';
  END IF;

  -- Insert the receipt and its side effects atomically. A crash rolls back both.
  INSERT INTO public.outbox_event_deliveries(event_id,organization_id,consumer_key)
  VALUES (v_event.id,v_event.organization_id,'in_app_order_created')
  ON CONFLICT (event_id,consumer_key) DO NOTHING
  RETURNING event_id INTO v_delivery_id;

  IF v_delivery_id IS NOT NULL THEN
    INSERT INTO public.notifications(organization_id,profile_id,title,body,type)
    SELECT v_event.organization_id,p.id,'طلب جديد',
           'تم استلام الطلب '||v_order_number||'. الحالة الحالية: '||v_order_status||'.',
           'order'
      FROM public.profiles p
     WHERE p.organization_id=v_event.organization_id
       AND p.is_active=true
       AND EXISTS (
         SELECT 1 FROM public.user_roles r
          WHERE r.profile_id=p.id
            AND r.role IN ('admin','manager','staff')
       );
    GET DIAGNOSTICS v_notifications = ROW_COUNT;

    UPDATE public.outbox_event_deliveries d
       SET result=pg_catalog.jsonb_build_object(
         'notifications_created',v_notifications,
         'event_type',v_event.event_type
       )
     WHERE d.event_id=v_event.id
       AND d.consumer_key='in_app_order_created';
  ELSE
    SELECT coalesce((d.result->>'notifications_created')::integer,0)
      INTO v_notifications
      FROM public.outbox_event_deliveries d
     WHERE d.event_id=v_event.id
       AND d.consumer_key='in_app_order_created';
  END IF;

  UPDATE public.outbox_events e
     SET status='processed',
         processed_at=coalesce(e.processed_at,now()),
         locked_at=NULL,
         locked_by=NULL,
         last_error=NULL,
         error_class=NULL
   WHERE e.id=v_event.id;

  RETURN pg_catalog.jsonb_build_object(
    'status','processed',
    'event_id',v_event.id,
    'event_type',v_event.event_type,
    'notifications_created',v_notifications
  );
END;
$function$;
CREATE OR REPLACE FUNCTION public.fail_outbox_event(
  p_event_id uuid,
  p_worker text,
  p_error_class text,
  p_error_message text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_event public.outbox_events%ROWTYPE;
  v_class text;
  v_message text;
  v_status text;
  v_delay_seconds integer;
BEGIN
  IF p_event_id IS NULL OR coalesce(length(btrim(p_worker)),0)<1 OR length(p_worker)>120 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid outbox event or worker';
  END IF;
  IF coalesce(current_setting('request.jwt.claim.role',true),'') <> 'service_role'
     AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='outbox failure reporting requires a trusted worker';
  END IF;

  SELECT e.* INTO v_event
    FROM public.outbox_events e
   WHERE e.id=p_event_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='outbox event not found';
  END IF;
  IF v_event.status IN ('processed','dead_letter') THEN
    RETURN pg_catalog.jsonb_build_object('status',v_event.status,'already_terminal',true,'event_id',v_event.id);
  END IF;
  IF v_event.status<>'processing' OR v_event.locked_by IS DISTINCT FROM p_worker THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='outbox event is not leased to this worker';
  END IF;

  v_class := left(regexp_replace(coalesce(p_error_class,'worker_error'),'[^A-Za-z0-9_.-]','','g'),80);
  IF v_class='' THEN v_class:='worker_error'; END IF;
  v_message := left(regexp_replace(coalesce(p_error_message,'No error detail supplied'),'[[:cntrl:]]',' ','g'),500);
  IF v_message='' THEN v_message:='No error detail supplied'; END IF;

  IF v_event.attempts >= 8 THEN
    v_status := 'dead_letter';
    v_delay_seconds := 0;
  ELSE
    v_status := 'retry';
    v_delay_seconds := LEAST(3600, 15 * (2 ^ LEAST(GREATEST(v_event.attempts - 1,0),8))::integer);
  END IF;

  UPDATE public.outbox_events e
     SET status=v_status,
         next_attempt_at=CASE WHEN v_status='retry' THEN now()+pg_catalog.make_interval(secs=>v_delay_seconds) ELSE e.next_attempt_at END,
         dead_letter_at=CASE WHEN v_status='dead_letter' THEN coalesce(e.dead_letter_at,now()) ELSE e.dead_letter_at END,
         error_class=v_class,
         last_error=pg_catalog.jsonb_build_object('error_class',v_class,'message',v_message,'attempts',v_event.attempts),
         locked_at=NULL,
         locked_by=NULL
   WHERE e.id=v_event.id;

  RETURN pg_catalog.jsonb_build_object(
    'status',v_status,
    'event_id',v_event.id,
    'attempts',v_event.attempts,
    'delay_seconds',v_delay_seconds,
    'dead_letter_at',CASE WHEN v_status='dead_letter' THEN now() ELSE NULL END
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.claim_outbox_events(text,integer,integer,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.process_outbox_event(uuid,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.fail_outbox_event(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.claim_outbox_events(text,integer,integer,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.process_outbox_event(uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.fail_outbox_event(uuid,text,text,text) TO service_role;
COMMENT ON FUNCTION public.claim_outbox_events(text,integer,integer,uuid) IS
  'Service-worker-only SKIP LOCKED claim with bounded leases, stale-lease recovery, exponential retry and terminal dead-lettering.';
COMMENT ON FUNCTION public.process_outbox_event(uuid,text) IS
  'Atomically handles the OrderCreated in-app notification consumer and records an idempotent delivery receipt.';
COMMENT ON FUNCTION public.fail_outbox_event(uuid,text,text,text) IS
  'Records a bounded sanitized error and schedules exponential retry or dead-letters the event after eight attempts.';

-- SOURCE: 20261015200000_ai_gateway_budget_reservations.sql
ALTER TABLE public.ai_usage_budgets
  ADD COLUMN IF NOT EXISTS primary_provider text NOT NULL DEFAULT 'openai_compatible',
  ADD COLUMN IF NOT EXISTS primary_model text NOT NULL DEFAULT 'gpt-4o-mini',
  ADD COLUMN IF NOT EXISTS primary_base_url text NOT NULL DEFAULT 'https://api.openai.com/v1',
  ADD COLUMN IF NOT EXISTS fallback_provider text NOT NULL DEFAULT 'gemini',
  ADD COLUMN IF NOT EXISTS fallback_model text NOT NULL DEFAULT 'gemini-2.0-flash',
  ADD COLUMN IF NOT EXISTS fallback_base_url text NOT NULL DEFAULT 'https://generativelanguage.googleapis.com/v1beta';
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_budgets'::regclass AND conname='ai_usage_budgets_primary_provider_check') THEN
    ALTER TABLE public.ai_usage_budgets ADD CONSTRAINT ai_usage_budgets_primary_provider_check
      CHECK (primary_provider IN ('openai_compatible','gemini'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_budgets'::regclass AND conname='ai_usage_budgets_fallback_provider_check') THEN
    ALTER TABLE public.ai_usage_budgets ADD CONSTRAINT ai_usage_budgets_fallback_provider_check
      CHECK (fallback_provider IN ('openai_compatible','gemini'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_budgets'::regclass AND conname='ai_usage_budgets_primary_url_check') THEN
    ALTER TABLE public.ai_usage_budgets ADD CONSTRAINT ai_usage_budgets_primary_url_check
      CHECK (primary_base_url ~ '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~!$&()*+,;=:@%/-]*)?$'
         AND position('@' in split_part(split_part(primary_base_url,'/',3),'?',1)) = 0);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_usage_budgets'::regclass AND conname='ai_usage_budgets_fallback_url_check') THEN
    ALTER TABLE public.ai_usage_budgets ADD CONSTRAINT ai_usage_budgets_fallback_url_check
      CHECK (fallback_base_url ~ '^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~!$&()*+,;=:@%/-]*)?$'
         AND position('@' in split_part(split_part(fallback_base_url,'/',3),'?',1)) = 0);
  END IF;
END $$;
CREATE TABLE IF NOT EXISTS public.ai_usage_reservations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  actor_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  request_id text NOT NULL CHECK (length(request_id) BETWEEN 1 AND 120),
  provider text NOT NULL CHECK (provider IN ('openai_compatible','gemini')),
  model_name text NOT NULL CHECK (length(model_name) BETWEEN 1 AND 160),
  reserved_input_tokens bigint NOT NULL CHECK (reserved_input_tokens BETWEEN 0 AND 2000000),
  reserved_output_tokens bigint NOT NULL CHECK (reserved_output_tokens BETWEEN 0 AND 100000),
  reserved_cost numeric(15,6) NOT NULL CHECK (reserved_cost >= 0),
  status text NOT NULL DEFAULT 'reserved' CHECK (status IN ('reserved','completed','expired')),
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '2 minutes'),
  completed_at timestamptz,
  UNIQUE (organization_id,request_id)
);
GRANT ALL ON TABLE public."ai_usage_reservations" TO service_role;
ALTER TABLE public.ai_usage_reservations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.ai_usage_reservations FROM PUBLIC,anon,authenticated,service_role;
GRANT ALL ON public.ai_usage_reservations TO service_role;
CREATE INDEX IF NOT EXISTS ai_usage_reservations_active_idx
  ON public.ai_usage_reservations(organization_id,expires_at)
  WHERE status='reserved';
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
  IF auth.uid() IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated administrator required'; END IF;
  SELECT p.id,p.organization_id INTO v_actor,v_org
    FROM public.profiles p WHERE p.auth_user_id=auth.uid() AND p.is_active=true
   ORDER BY p.created_at,p.id LIMIT 1;
  IF v_actor IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
  ) THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='AI gateway settings require administrator or manager'; END IF;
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
  v_actor uuid; v_org uuid;
  v_primary_provider text; v_primary_model text; v_primary_url text;
  v_fallback_provider text; v_fallback_model text; v_fallback_url text;
  v_ai_enabled boolean; v_fallback_enabled boolean;
  v_daily_cost numeric(15,6); v_monthly_cost numeric(15,6); v_per_request numeric(15,6);
  v_daily_tokens bigint; v_monthly_tokens bigint;
BEGIN
  IF auth.uid() IS NULL OR p_settings IS NULL OR jsonb_typeof(p_settings)<>'object' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated settings object required';
  END IF;
  SELECT p.id,p.organization_id INTO v_actor,v_org
    FROM public.profiles p WHERE p.auth_user_id=auth.uid() AND p.is_active=true
   ORDER BY p.created_at,p.id LIMIT 1;
  IF v_actor IS NULL OR v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_roles r WHERE r.profile_id=v_actor AND r.role IN ('admin','manager')
  ) THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='AI gateway settings require administrator or manager'; END IF;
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
CREATE OR REPLACE FUNCTION public.get_ai_gateway_runtime_config(p_user_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_org uuid; v_profile uuid; v_budget public.ai_usage_budgets%ROWTYPE;
BEGIN
  IF coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role' AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='trusted AI gateway required';
  END IF;
  SELECT p.id,p.organization_id INTO v_profile,v_org FROM public.profiles p
   WHERE p.auth_user_id=p_user_id AND p.is_active=true ORDER BY p.created_at,p.id LIMIT 1;
  IF v_profile IS NULL OR v_org IS NULL THEN RETURN jsonb_build_object('status','unauthorized'); END IF;
  SELECT b.* INTO v_budget FROM public.ai_usage_budgets b WHERE b.organization_id=v_org;
  IF NOT FOUND OR NOT v_budget.ai_enabled THEN RETURN jsonb_build_object('status','disabled'); END IF;
  RETURN jsonb_build_object(
    'status','enabled','organization_id',v_org,'actor_profile_id',v_profile,
    'primary_provider',v_budget.primary_provider,'primary_model',v_budget.primary_model,'primary_base_url',v_budget.primary_base_url,
    'fallback_enabled',v_budget.fallback_enabled,'fallback_provider',v_budget.fallback_provider,
    'fallback_model',v_budget.fallback_model,'fallback_base_url',v_budget.fallback_base_url,
    'daily_cost_limit',v_budget.daily_cost_limit,'monthly_cost_limit',v_budget.monthly_cost_limit,
    'daily_token_limit',v_budget.daily_token_limit,'monthly_token_limit',v_budget.monthly_token_limit,
    'per_request_cost_limit',v_budget.per_request_cost_limit
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_ai_gateway_runtime_config(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.get_ai_gateway_runtime_config(uuid) TO service_role;
CREATE OR REPLACE FUNCTION public.reserve_ai_gateway_usage(
  p_user_id uuid,p_request_id text,p_estimated_input_tokens bigint,p_estimated_output_tokens bigint,p_estimated_cost numeric
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE
  v_profile uuid; v_org uuid; v_budget public.ai_usage_budgets%ROWTYPE;
  v_daily_cost numeric(15,6):=0; v_month_cost numeric(15,6):=0;
  v_daily_tokens bigint:=0; v_month_tokens bigint:=0; v_res_cost numeric(15,6):=0;
  v_res_daily_tokens bigint:=0; v_res_month_tokens bigint:=0; v_reservation public.ai_usage_reservations%ROWTYPE;
BEGIN
  IF coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role' AND session_user NOT IN ('postgres','supabase_admin') THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='trusted AI gateway required';
  END IF;
  IF p_user_id IS NULL OR coalesce(length(btrim(p_request_id)),0)<1 OR length(p_request_id)>120
     OR p_estimated_input_tokens IS NULL OR p_estimated_input_tokens<0 OR p_estimated_input_tokens>2000000
     OR p_estimated_output_tokens IS NULL OR p_estimated_output_tokens<0 OR p_estimated_output_tokens>100000
     OR p_estimated_cost IS NULL OR p_estimated_cost<0 OR p_estimated_cost>10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='AI quota reservation input is invalid';
  END IF;
  SELECT p.id,p.organization_id INTO v_profile,v_org FROM public.profiles p
   WHERE p.auth_user_id=p_user_id AND p.is_active=true ORDER BY p.created_at,p.id LIMIT 1;
  IF v_profile IS NULL OR v_org IS NULL THEN RETURN jsonb_build_object('status','unauthorized'); END IF;
  SELECT b.* INTO v_budget FROM public.ai_usage_budgets b WHERE b.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR NOT v_budget.ai_enabled THEN RETURN jsonb_build_object('status','disabled'); END IF;
  IF EXISTS (SELECT 1 FROM public.ai_usage_reservations r WHERE r.organization_id=v_org AND r.request_id=p_request_id)
     OR EXISTS (SELECT 1 FROM public.ai_usage_ledger l WHERE l.organization_id=v_org AND l.request_id=p_request_id) THEN
    RETURN jsonb_build_object('status','duplicate_request');
  END IF;
  UPDATE public.ai_usage_reservations r
     SET status='expired'
   WHERE r.organization_id=v_org AND r.status='reserved' AND r.expires_at<=now();
  SELECT coalesce(sum(l.estimated_cost),0),coalesce(sum(l.input_tokens+l.output_tokens),0)
    INTO v_daily_cost,v_daily_tokens FROM public.ai_usage_ledger l
   WHERE l.organization_id=v_org AND l.created_at>=date_trunc('day',now()) AND l.result_status<>'rejected_quota';
  SELECT coalesce(sum(l.estimated_cost),0),coalesce(sum(l.input_tokens+l.output_tokens),0)
    INTO v_month_cost,v_month_tokens FROM public.ai_usage_ledger l
   WHERE l.organization_id=v_org AND l.created_at>=date_trunc('month',now()) AND l.result_status<>'rejected_quota';
  SELECT coalesce(sum(r.reserved_cost),0),
         coalesce(sum(r.reserved_input_tokens+r.reserved_output_tokens) FILTER (WHERE r.created_at>=date_trunc('day',now())),0),
         coalesce(sum(r.reserved_input_tokens+r.reserved_output_tokens),0)
    INTO v_res_cost,v_res_daily_tokens,v_res_month_tokens FROM public.ai_usage_reservations r
   WHERE r.organization_id=v_org AND r.status='reserved' AND r.expires_at>now();
  IF p_estimated_cost>v_budget.per_request_cost_limit
     OR v_daily_cost+v_res_cost+p_estimated_cost>v_budget.daily_cost_limit
     OR v_month_cost+v_res_cost+p_estimated_cost>v_budget.monthly_cost_limit
     OR v_daily_tokens+v_res_daily_tokens+p_estimated_input_tokens+p_estimated_output_tokens>v_budget.daily_token_limit
     OR v_month_tokens+v_res_month_tokens+p_estimated_input_tokens+p_estimated_output_tokens>v_budget.monthly_token_limit THEN
    INSERT INTO public.ai_usage_ledger(organization_id,request_id,model_name,input_tokens,output_tokens,estimated_cost,execution_time_ms,fallback_used,result_status)
    VALUES(v_org,p_request_id,'quota_gate',0,0,0,0,false,'rejected_quota')
    ON CONFLICT (organization_id,request_id) DO NOTHING;
    RETURN jsonb_build_object('status','quota_exceeded');
  END IF;
  INSERT INTO public.ai_usage_reservations(
    organization_id,actor_profile_id,request_id,provider,model_name,reserved_input_tokens,reserved_output_tokens,reserved_cost,status
  ) VALUES(v_org,v_profile,p_request_id,v_budget.primary_provider,v_budget.primary_model,
    p_estimated_input_tokens,p_estimated_output_tokens,p_estimated_cost,'reserved')
  RETURNING * INTO v_reservation;
  RETURN jsonb_build_object('status','reserved','reservation_id',v_reservation.id,'request_id',v_reservation.request_id);
END;
$function$;
REVOKE ALL ON FUNCTION public.reserve_ai_gateway_usage(uuid,text,bigint,bigint,numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_ai_gateway_usage(uuid,text,bigint,bigint,numeric) TO service_role;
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
  IF p_reservation_id IS NULL OR p_input_tokens IS NULL OR p_input_tokens<0 OR p_input_tokens>2000000
     OR p_output_tokens IS NULL OR p_output_tokens<0 OR p_output_tokens>100000
     OR p_actual_cost IS NULL OR p_actual_cost<0 OR p_actual_cost>10000
     OR p_execution_time_ms IS NULL OR p_execution_time_ms<0 OR p_execution_time_ms>600000
     OR p_provider NOT IN ('openai_compatible','gemini','quota_gate')
     OR length(coalesce(p_model_name,''))>180 OR p_result_status NOT IN ('completed','failed','fallback') THEN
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
REVOKE ALL ON FUNCTION public.complete_ai_gateway_usage(uuid,bigint,bigint,numeric,bigint,text,text,text,boolean) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.complete_ai_gateway_usage(uuid,bigint,bigint,numeric,bigint,text,text,text,boolean) TO service_role;
COMMENT ON FUNCTION public.reserve_ai_gateway_usage(uuid,text,bigint,bigint,numeric) IS
  'Atomically reserves estimated token and cost budgets using the active account profile; prompts and secrets are never stored.';
COMMENT ON FUNCTION public.complete_ai_gateway_usage(uuid,bigint,bigint,numeric,bigint,text,text,text,boolean) IS
  'Finalizes one AI budget reservation with actual provider usage and no prompt body or secret content.';

-- SOURCE: 20261015210000_product_price_column_boundary.sql
REVOKE SELECT ON TABLE public.products FROM PUBLIC, anon, authenticated;
REVOKE SELECT (base_price, cost_price, min_stock, max_stock, retail_price, wholesale_price)
  ON TABLE public.products FROM PUBLIC, anon, authenticated;
GRANT SELECT (
  id, organization_id, category_id, name, item_code, barcode,
  description, unit, status, image_url, created_at
) ON TABLE public.products TO anon, authenticated;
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
        WHERE r.profile_id=p.id AND r.role IN ('admin','manager','staff')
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
REVOKE ALL ON FUNCTION public.fetch_staff_products(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_products(uuid) TO authenticated;
DO $block$
DECLARE
  v_role text;
  v_column text;
BEGIN
  FOREACH v_role IN ARRAY ARRAY['anon','authenticated']
  LOOP
    IF has_table_privilege(v_role, 'public.products', 'SELECT') THEN
      RAISE EXCEPTION '% must not have table-level SELECT on public.products', v_role;
    END IF;
    FOR v_column IN
      SELECT column_name
        FROM information_schema.columns
       WHERE table_schema='public'
         AND table_name='products'
         AND column_name IN ('base_price','cost_price','min_stock','max_stock','retail_price','wholesale_price')
    LOOP
      IF has_column_privilege(v_role, 'public.products', v_column, 'SELECT') THEN
        RAISE EXCEPTION '% must not directly SELECT public.products.%', v_role, v_column;
      END IF;
    END LOOP;
  END LOOP;
END;
$block$;
COMMENT ON FUNCTION public.fetch_staff_products(uuid) IS
  'Returns sensitive product detail fields only to active admin/manager/staff identities, scoped server-side to the caller organization. Anonymous and customer roles cannot SELECT raw product price columns.';

-- SOURCE: 20261015220000_accountant_storefront_price_tier_boundary.sql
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
BEGIN
  IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids) = 0 THEN
    RETURN;
  END IF;

  IF pg_catalog.cardinality(p_product_ids) > 500
     OR pg_catalog.array_position(p_product_ids, NULL::uuid) IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product batch must contain at most 500 non-null ids';
  END IF;

  IF p_quantity IS NULL
     OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity <> pg_catalog.trunc(p_quantity)
     OR p_quantity < 1
     OR p_quantity > 10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='price quantity must be an integer between 1 and 10000';
  END IF;

  IF auth.uid() IS NULL THEN
    v_organization_id := public.public_storefront_organization_id();
  ELSE
    SELECT p.id, p.organization_id,
           EXISTS (
             SELECT 1
               FROM public.user_roles r
              WHERE r.profile_id = p.id
                AND r.role IN ('admin','manager','staff')
           )
      INTO v_profile_id, v_organization_id, v_is_staff
      FROM public.profiles p
     WHERE p.auth_user_id = auth.uid()
       AND p.is_active = true
     ORDER BY p.created_at, p.id
     LIMIT 1;

    IF v_profile_id IS NULL OR v_organization_id IS NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active profile and organization required to resolve catalog prices';
    END IF;

    IF NOT v_is_staff THEN
      v_customer_id := public.current_customer_id();
      IF v_customer_id IS NOT NULL THEN
        SELECT c.status, c.tier
          INTO v_customer_status, v_tier
          FROM public.customers c
         WHERE c.id = v_customer_id
           AND c.organization_id = v_organization_id;
        IF NOT FOUND OR v_customer_status IS DISTINCT FROM 'approved' THEN
          v_tier := 'retail';
        ELSE
          v_tier := coalesce(nullif(v_tier,''),'retail');
        END IF;
      ELSE
        v_tier := 'retail';
      END IF;
    END IF;
  END IF;

  IF v_organization_id IS NULL
     OR NOT EXISTS (
       SELECT 1
         FROM public.organizations o
        WHERE o.id = v_organization_id
          AND o.is_active = true
     ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active storefront organization is required';
  END IF;

  RETURN QUERY
    SELECT p.id,
           CASE WHEN v_is_staff THEN pg_catalog.round(p.base_price,2)
                ELSE public.customer_product_unit_price(p.id, v_organization_id, v_tier, p_quantity)
           END::numeric(15,2)
      FROM public.products p
     WHERE p.id = ANY(p_product_ids)
       AND p.organization_id = v_organization_id
       AND p.status = 'active'
     ORDER BY p.id;
END;
$function$;
REVOKE ALL ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) TO anon, authenticated;
COMMENT ON FUNCTION public.get_storefront_product_prices(uuid[],numeric) IS
  'Returns only product_id and the caller-specific unit price. Organization and approved customer tier are derived server-side; raw tier-price rows remain inaccessible to browser roles.';

-- SOURCE: 20261015230000_scoped_customer_invoice_pdf.sql
CREATE OR REPLACE FUNCTION public.get_customer_invoice_pdf(p_invoice_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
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
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR v_customer IS NULL OR v_org IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM public.profiles p
        WHERE p.id = v_profile
          AND p.auth_user_id = auth.uid()
          AND p.is_active
          AND p.organization_id = v_org
     )
     OR NOT public.current_customer_can('invoices.read') THEN
    RAISE EXCEPTION USING ERRCODE='42501',
      MESSAGE='authenticated active customer with invoice-read permission required';
  END IF;

  IF p_invoice_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invoice id required';
  END IF;

  SELECT pg_catalog.jsonb_build_object(
    'id', i.id,
    'invoice_number', i.invoice_number,
    'customer_id', i.customer_id,
    'status', i.status,
    'issued_at', i.issued_at,
    'due_at', i.due_at,
    'currency', i.currency,
    'subtotal', i.subtotal,
    'tax_amount', i.tax_amount,
    'total_amount', i.total_amount
  )
    INTO v_invoice
    FROM public.customer_invoices i
   WHERE i.id = p_invoice_id
     AND i.customer_id = v_customer
     AND i.organization_id = v_org;

  IF v_invoice IS NULL THEN
    -- Do not disclose whether another customer's invoice exists.
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='الفاتورة غير موجودة أو غير متاحة لهذا الحساب';
  END IF;

  SELECT count(*)::integer
    INTO v_line_count
    FROM public.customer_invoice_items i
   WHERE i.invoice_id = p_invoice_id
     AND i.organization_id = v_org;

  IF v_line_count > 500 THEN
    RAISE EXCEPTION USING ERRCODE='54000',
      MESSAGE='invoice contains too many lines for a complete PDF';
  END IF;

  SELECT coalesce(
    pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'id', i.id,
        'item_code', i.item_code,
        'description', i.description,
        'unit', i.unit,
        'quantity', i.quantity,
        'unit_price', i.unit_price,
        'line_total', i.line_total
      ) ORDER BY i.created_at, i.id
    ),
    '[]'::jsonb
  )
    INTO v_lines
    FROM public.customer_invoice_items i
   WHERE i.invoice_id = p_invoice_id
     AND i.organization_id = v_org;

  SELECT pg_catalog.jsonb_build_object(
    'customer_code', c.customer_code,
    'business_name', c.business_name,
    'contact_name', c.contact_name
  )
    INTO v_customer_document
    FROM public.customers c
   WHERE c.id = v_customer
     AND c.organization_id = v_org;

  IF v_customer_document IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='P0002',
      MESSAGE='customer account is not linked to the active profile';
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'invoice', v_invoice,
    'lines', v_lines,
    'customer', v_customer_document
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.get_customer_invoice_pdf(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_invoice_pdf(uuid) TO authenticated;
COMMENT ON FUNCTION public.get_customer_invoice_pdf(uuid) IS
  'Returns financial fields for one invoice belonging to the active customer only when the authenticated profile has invoices.read; does not broaden direct table column grants.';

-- SOURCE: 20261016074744_001_initial_schema.sql
DO $guard$
BEGIN
  IF to_regclass('public.organizations') IS NULL OR to_regclass('public.products') IS NULL THEN
    RAISE EXCEPTION USING
      ERRCODE = '55000',
      MESSAGE = 'Canonical Aghbari schema must be created by the preceding versioned migrations before the legacy baseline checkpoint.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'products' AND column_name = 'status'
  ) THEN
    RAISE EXCEPTION USING
      ERRCODE = '55000',
      MESSAGE = 'The active products contract is missing status; refusing to apply the retired legacy initial schema.';
  END IF;
END;
$guard$;

-- SOURCE: 20261016074758_002_order_code_function.sql
CREATE SEQUENCE IF NOT EXISTS order_code_seq START 1;
CREATE OR REPLACE FUNCTION generate_order_code()
RETURNS text
LANGUAGE sql
AS $$
  SELECT 'ORD-' || lpad(nextval('order_code_seq')::text, 6, '0');
$$;

-- SOURCE: 20261018010000_operational_task_center.sql
ALTER TABLE public.ai_tasks
  ADD COLUMN IF NOT EXISTS task_role text NOT NULL DEFAULT 'operations',
  ADD COLUMN IF NOT EXISTS source_event_key text,
  ADD COLUMN IF NOT EXISTS source_entity_type text,
  ADD COLUMN IF NOT EXISTS source_entity_id uuid,
  ADD COLUMN IF NOT EXISTS due_at timestamptz,
  ADD COLUMN IF NOT EXISTS created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS completed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS resolution_note text,
  ADD COLUMN IF NOT EXISTS task_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
UPDATE public.ai_tasks
SET task_role=CASE
  WHEN lower(coalesce(task_type,'')) LIKE '%finance%' OR lower(coalesce(task_type,'')) LIKE '%payment%' THEN 'accountant'
  WHEN lower(coalesce(task_type,'')) LIKE '%warehouse%' OR lower(coalesce(task_type,'')) LIKE '%fulfill%' THEN 'warehouse'
  WHEN lower(coalesce(task_type,'')) LIKE '%purchas%' OR lower(coalesce(task_type,'')) LIKE '%inventory%' OR lower(coalesce(task_type,'')) LIKE '%stock%' THEN 'purchasing'
  WHEN lower(coalesce(task_type,'')) LIKE '%review%' OR lower(coalesce(task_type,'')) LIKE '%quote%' THEN 'sales'
  ELSE coalesce(task_role,'operations')
END,
updated_at=coalesce(updated_at,created_at,now());
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_tasks'::regclass AND conname='ai_tasks_task_role_check') THEN
    ALTER TABLE public.ai_tasks ADD CONSTRAINT ai_tasks_task_role_check
      CHECK (task_role IN ('sales','accountant','warehouse','purchasing','management','operations'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.ai_tasks'::regclass AND conname='ai_tasks_payload_object_check') THEN
    ALTER TABLE public.ai_tasks ADD CONSTRAINT ai_tasks_payload_object_check CHECK (jsonb_typeof(task_payload)='object');
  END IF;
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS ai_tasks_organization_source_event_uidx
  ON public.ai_tasks(organization_id,source_event_key) WHERE source_event_key IS NOT NULL;
CREATE INDEX IF NOT EXISTS ai_tasks_inbox_role_status_due_idx
  ON public.ai_tasks(organization_id,task_role,status,due_at,created_at DESC);
CREATE INDEX IF NOT EXISTS ai_tasks_entity_idx
  ON public.ai_tasks(organization_id,source_entity_type,source_entity_id) WHERE source_entity_id IS NOT NULL;
CREATE OR REPLACE FUNCTION public.operational_tasks_can_manage()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $f$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.auth_user_id=auth.uid() AND p.is_active
      AND p.organization_id=public.current_organization_id() AND r.role IN ('admin','manager')
  );
$f$;
CREATE OR REPLACE FUNCTION public.can_view_operational_task_role(p_task_role text)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $f$
  SELECT CASE
    WHEN p_task_role='accountant' THEN public.operational_tasks_can_manage() OR EXISTS (
      SELECT 1 FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
      WHERE p.auth_user_id=auth.uid() AND p.is_active
        AND p.organization_id=public.current_organization_id() AND r.role='accountant'
    )
    WHEN p_task_role='management' THEN public.operational_tasks_can_manage()
    ELSE public.is_staff()
  END;
$f$;
REVOKE ALL ON FUNCTION public.operational_tasks_can_manage() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.operational_tasks_can_manage() TO authenticated;
REVOKE ALL ON FUNCTION public.can_view_operational_task_role(text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.can_view_operational_task_role(text) TO authenticated;
CREATE OR REPLACE FUNCTION public.upsert_operational_task(
  p_org uuid,p_title text,p_description text,p_role text,p_priority text,p_type text,
  p_event_key text,p_entity_type text,p_entity_id uuid,p_due_at timestamptz DEFAULT NULL,
  p_payload jsonb DEFAULT '{}'::jsonb,p_reopen boolean DEFAULT false
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_id uuid; v_title text:=pg_catalog.btrim(coalesce(p_title,'')); v_payload jsonb:=coalesce(p_payload,'{}'::jsonb);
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
  DO UPDATE SET title=EXCLUDED.title,description=EXCLUDED.description,task_type=EXCLUDED.task_type,
    priority=EXCLUDED.priority,task_role=EXCLUDED.task_role,source_entity_type=EXCLUDED.source_entity_type,
    source_entity_id=EXCLUDED.source_entity_id,due_at=EXCLUDED.due_at,task_payload=EXCLUDED.task_payload,
    status=CASE WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN 'pending' ELSE public.ai_tasks.status END,
    completed_at=CASE WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL ELSE public.ai_tasks.completed_at END,
    completed_by=CASE WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL ELSE public.ai_tasks.completed_by END,
    resolution_note=CASE WHEN p_reopen AND public.ai_tasks.status IN ('completed','cancelled') THEN NULL ELSE public.ai_tasks.resolution_note END,
    updated_at=now()
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$f$;
REVOKE ALL ON FUNCTION public.upsert_operational_task(uuid,text,text,text,text,text,text,text,uuid,timestamptz,jsonb,boolean) FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.operational_tasks_from_order()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE
  v_status text:=lower(coalesce(NEW.status,''));
  v_label text:=coalesce(nullif(to_jsonb(NEW)->>'order_code',''),nullif(to_jsonb(NEW)->>'order_number',''),NEW.id::text);
BEGIN
  IF TG_OP='UPDATE' AND OLD.status IS NOT DISTINCT FROM NEW.status THEN RETURN NEW; END IF;
  IF v_status IN ('new','pending','received','reviewing','returned') THEN
    PERFORM public.upsert_operational_task(NEW.organization_id,'مراجعة طلب '||v_label,
      'طلب محفوظ في النظام بحالة "'||v_status||'" ويحتاج مراجعة فريق المبيعات.',
      'sales','high','order_review','order-review:'||NEW.id::text,'orders',NEW.id,NULL,
      jsonb_build_object('order_label',v_label,'status',v_status,'total_items',coalesce(NEW.total_items,0)),true);
  END IF;
  IF v_status IN ('approved','preparing','confirmed','processing') THEN
    PERFORM public.upsert_operational_task(NEW.organization_id,'تجهيز الطلب '||v_label,
      'الطلب اجتاز المراجعة ويحتاج تنفيذ التجهيز والتحقق من الكميات.',
      'warehouse','high','order_fulfillment','order-fulfillment:'||NEW.id::text,'orders',NEW.id,NULL,
      jsonb_build_object('order_label',v_label,'status',v_status,'total_items',coalesce(NEW.total_items,0)),true);
  END IF;
  IF v_status IN ('approved','confirmed','preparing','processing','prepared','dispatched','shipped','delivered','invoiced','cancelled','rejected') THEN
    UPDATE public.ai_tasks SET status='completed',completed_at=coalesce(completed_at,now()),completed_by=NULL,
      resolution_note='أُغلقت تلقائيًا بعد انتقال الطلب خارج مرحلة المراجعة.',updated_at=now()
    WHERE organization_id=NEW.organization_id AND source_entity_type='orders' AND source_entity_id=NEW.id
      AND task_role='sales' AND status IN ('pending','in_progress');
  END IF;
  IF v_status IN ('prepared','dispatched','shipped','delivered','invoiced','cancelled','rejected') THEN
    UPDATE public.ai_tasks SET status='completed',completed_at=coalesce(completed_at,now()),completed_by=NULL,
      resolution_note='أُغلقت تلقائيًا بعد انتقال الطلب خارج مرحلة التجهيز.',updated_at=now()
    WHERE organization_id=NEW.organization_id AND source_entity_type='orders' AND source_entity_id=NEW.id
      AND task_role='warehouse' AND status IN ('pending','in_progress');
  END IF;
  RETURN NEW;
END;
$f$;
DROP TRIGGER IF EXISTS operational_tasks_order_event ON public.orders;
CREATE TRIGGER operational_tasks_order_event AFTER INSERT OR UPDATE ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_order();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_inventory()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_org uuid; v_name text; v_code text; v_low boolean:=coalesce(NEW.quantity_available,0)<=coalesce(NEW.reorder_point,0); v_was_low boolean:=false;
BEGIN
  IF TG_OP='UPDATE' THEN
    v_was_low:=coalesce(OLD.quantity_available,0)<=coalesce(OLD.reorder_point,0);
    IF NEW.quantity_available IS NOT DISTINCT FROM OLD.quantity_available AND NEW.reorder_point IS NOT DISTINCT FROM OLD.reorder_point THEN RETURN NEW; END IF;
  END IF;
  SELECT p.organization_id,p.name,p.item_code INTO v_org,v_name,v_code
  FROM public.products p JOIN public.warehouses w ON w.organization_id=p.organization_id
  WHERE p.id=NEW.product_id AND w.id=NEW.warehouse_id AND p.status='active' LIMIT 1;
  IF v_org IS NULL THEN RETURN NEW; END IF;
  IF v_low AND (TG_OP='INSERT' OR NOT v_was_low) THEN
    PERFORM public.upsert_operational_task(v_org,'إعادة طلب مخزون: '||coalesce(v_code,v_name,NEW.product_id::text),
      'المتاح الفعلي '||coalesce(NEW.quantity_available,0)::text||'؛ حد إعادة الطلب المسجل '||coalesce(NEW.reorder_point,0)::text||'. تحقّق من الرصيد وأعد الطلب عند الحاجة.',
      'purchasing',CASE WHEN coalesce(NEW.quantity_available,0)<=0 THEN 'critical' ELSE 'high' END,
      'low_stock_reorder','low-stock:'||NEW.id::text,'inventory_balances',NEW.id,NULL,
      jsonb_build_object('product_id',NEW.product_id,'product_code',v_code,'product_name',v_name,
        'warehouse_id',NEW.warehouse_id,'quantity_available',NEW.quantity_available,'reorder_point',NEW.reorder_point),true);
  ELSIF NOT v_low AND v_was_low THEN
    UPDATE public.ai_tasks SET status='completed',completed_at=coalesce(completed_at,now()),completed_by=NULL,
      resolution_note='تجاوز المخزون حد إعادة الطلب المسجل.',updated_at=now()
    WHERE organization_id=v_org AND source_entity_type='inventory_balances' AND source_entity_id=NEW.id
      AND task_role='purchasing' AND status IN ('pending','in_progress');
  END IF;
  RETURN NEW;
END;
$f$;
DROP TRIGGER IF EXISTS operational_tasks_inventory_event ON public.inventory_balances;
CREATE TRIGGER operational_tasks_inventory_event AFTER INSERT OR UPDATE ON public.inventory_balances
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_inventory();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_invoice()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_label text:=coalesce(nullif(to_jsonb(NEW)->>'invoice_number',''),NEW.id::text);
BEGIN
  IF NEW.status IN ('issued','partially_paid') THEN
    PERFORM public.upsert_operational_task(NEW.organization_id,'متابعة تحصيل الفاتورة '||v_label,
      'الفاتورة ما زالت غير مسددة بالكامل. راجع سجل الفاتورة والدفعات والرصيد المستحق.',
      'accountant',CASE WHEN NEW.due_at IS NOT NULL AND NEW.due_at<now() THEN 'high' ELSE 'medium' END,
      'invoice_collection','invoice-collection:'||NEW.id::text,'customer_invoices',NEW.id,NEW.due_at,
      jsonb_build_object('invoice_number',v_label,'status',NEW.status,'due_at',NEW.due_at,'total_amount',NEW.total_amount),true);
  ELSIF NEW.status IN ('paid','void') THEN
    UPDATE public.ai_tasks SET status='completed',completed_at=coalesce(completed_at,now()),completed_by=NULL,
      resolution_note=CASE WHEN NEW.status='paid' THEN 'أُغلقت تلقائيًا بعد تسجيل سداد الفاتورة.' ELSE 'أُغلقت تلقائيًا بعد إلغاء الفاتورة.' END,
      updated_at=now()
    WHERE organization_id=NEW.organization_id AND source_entity_type='customer_invoices' AND source_entity_id=NEW.id
      AND task_role='accountant' AND status IN ('pending','in_progress');
  END IF;
  RETURN NEW;
END;
$f$;
DROP TRIGGER IF EXISTS operational_tasks_invoice_event ON public.customer_invoices;
CREATE TRIGGER operational_tasks_invoice_event AFTER INSERT OR UPDATE ON public.customer_invoices
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_invoice();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_quote()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_label text:=coalesce(nullif(to_jsonb(NEW)->>'quote_number',''),NEW.id::text);
BEGIN
  IF NEW.status='requested' THEN
    PERFORM public.upsert_operational_task(NEW.organization_id,'الرد على عرض السعر '||v_label,
      'يوجد طلب عرض سعر محفوظ من العميل. راجع الأصناف والكميات ثم أرسل السعر المعتمد.',
      'sales','medium','sales_quote_response','quote-response:'||NEW.id::text,'sales_quotes',NEW.id,NULL,
      jsonb_build_object('quote_number',v_label,'customer_id',NEW.customer_id,'status',NEW.status),true);
  ELSE
    UPDATE public.ai_tasks SET status='completed',completed_at=coalesce(completed_at,now()),completed_by=NULL,
      resolution_note='أُغلقت تلقائيًا بعد تغير حالة عرض السعر إلى '||NEW.status||'.',updated_at=now()
    WHERE organization_id=NEW.organization_id AND source_entity_type='sales_quotes' AND source_entity_id=NEW.id
      AND task_role='sales' AND status IN ('pending','in_progress');
  END IF;
  RETURN NEW;
END;
$f$;
DROP TRIGGER IF EXISTS operational_tasks_quote_event ON public.sales_quotes;
CREATE TRIGGER operational_tasks_quote_event AFTER INSERT OR UPDATE ON public.sales_quotes
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_quote();
CREATE OR REPLACE FUNCTION public.operational_tasks_from_import_job()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_status text:=lower(coalesce(NEW.status,''));
BEGIN
  IF coalesce(NEW.failed_rows,0)>0 AND v_status IN ('failed','error','partial','completed_with_errors','needs_review','completed') THEN
    PERFORM public.upsert_operational_task(NEW.organization_id,'مراجعة أخطاء الاستيراد: '||coalesce(NEW.file_name,'ملف دون اسم'),
      'سجّل الاستيراد صفوفًا فاشلة. راجع تقرير الجودة والأخطاء قبل اعتماد البيانات.',
      'operations',CASE WHEN coalesce(NEW.failed_rows,0)>=50 THEN 'high' ELSE 'medium' END,
      'import_quality_review','import-errors:'||NEW.id::text,'import_jobs',NEW.id,NULL,
      jsonb_build_object('file_name',NEW.file_name,'status',v_status,'failed_rows',NEW.failed_rows,'total_rows',NEW.total_rows),true);
  ELSIF v_status='completed' AND coalesce(NEW.failed_rows,0)=0 THEN
    UPDATE public.ai_tasks SET status='completed',completed_at=coalesce(completed_at,now()),completed_by=NULL,
      resolution_note='اكتمل الاستيراد دون صفوف فاشلة.',updated_at=now()
    WHERE organization_id=NEW.organization_id AND source_entity_type='import_jobs' AND source_entity_id=NEW.id
      AND task_role='operations' AND status IN ('pending','in_progress');
  END IF;
  RETURN NEW;
END;
$f$;
DROP TRIGGER IF EXISTS operational_tasks_import_job_event ON public.import_jobs;
CREATE TRIGGER operational_tasks_import_job_event AFTER INSERT OR UPDATE ON public.import_jobs
FOR EACH ROW EXECUTE FUNCTION public.operational_tasks_from_import_job();
CREATE OR REPLACE FUNCTION public.create_operational_task(
  p_title text,p_description text DEFAULT NULL,p_task_role text DEFAULT 'operations',
  p_priority text DEFAULT 'medium',p_due_at timestamptz DEFAULT NULL,p_assigned_to uuid DEFAULT NULL
)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE
  v_actor uuid:=public.current_profile_id();
  v_org uuid:=public.current_organization_id();
  v_assignee_roles text[];
  v_id uuid;
  v_title text:=pg_catalog.btrim(coalesce(p_title,''));
  v_role text:=coalesce(p_task_role,'operations');
  v_priority text:=coalesce(p_priority,'medium');
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='administrator or manager permission required to create tasks';
  END IF;
  IF v_title='' OR length(v_title)>240 THEN RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='task title must contain 1 to 240 characters'; END IF;
  IF v_role NOT IN ('sales','accountant','warehouse','purchasing','management','operations')
     OR v_priority NOT IN ('low','medium','high','critical') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported task role or priority';
  END IF;
  IF p_assigned_to IS NOT NULL THEN
    SELECT coalesce(array_agg(r.role),'{}'::text[]) INTO v_assignee_roles
    FROM public.profiles p LEFT JOIN public.user_roles r ON r.profile_id=p.id
    WHERE p.id=p_assigned_to AND p.organization_id=v_org AND p.is_active AND p.auth_user_id IS NOT NULL;
    IF cardinality(coalesce(v_assignee_roles,'{}'::text[]))=0 THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='assignee must be an active user in this organization';
    END IF;
    IF v_role='accountant' AND NOT (v_assignee_roles && ARRAY['admin','manager','accountant']::text[]) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='accountant tasks require an accountant or manager assignee';
    ELSIF v_role='management' AND NOT (v_assignee_roles && ARRAY['admin','manager']::text[]) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='management tasks require a manager assignee';
    ELSIF v_role NOT IN ('accountant','management') AND NOT (v_assignee_roles && ARRAY['admin','manager','staff']::text[]) THEN
      RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='operational tasks require an active staff assignee';
    END IF;
  END IF;
  INSERT INTO public.ai_tasks(organization_id,title,description,task_type,priority,status,task_role,due_at,assigned_to,created_by,task_payload,updated_at)
  VALUES(v_org,v_title,nullif(pg_catalog.left(coalesce(p_description,''),2000),''),'manual_operational_task',v_priority,'pending',v_role,
    p_due_at,p_assigned_to,v_actor,'{}'::jsonb,now())
  RETURNING id INTO v_id;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,v_actor,'operational_task.created','ai_task',v_id,
    jsonb_build_object('title',v_title,'task_role',v_role,'priority',v_priority,'due_at',p_due_at,'assigned_to',p_assigned_to));
  RETURN v_id;
END;
$f$;
REVOKE ALL ON FUNCTION public.create_operational_task(text,text,text,text,timestamptz,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.create_operational_task(text,text,text,text,timestamptz,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.update_operational_task_status(p_task_id uuid,p_status text,p_resolution_note text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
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
  IF p_status NOT IN ('pending','in_progress','completed','cancelled') THEN
    RAISE EXCEPTION USING ERRCODE='22023',MESSAGE='unsupported task status';
  END IF;
  SELECT coalesce(array_agg(r.role),'{}'::text[]) INTO v_roles
  FROM public.profiles p LEFT JOIN public.user_roles r ON r.profile_id=p.id
  WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active AND p.organization_id=v_org;
  IF cardinality(coalesce(v_roles,'{}'::text[]))=0 THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='active profile and organization required';
  END IF;
  SELECT t.* INTO v_task FROM public.ai_tasks t WHERE t.id=p_task_id AND t.organization_id=v_org FOR UPDATE;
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
REVOKE ALL ON FUNCTION public.update_operational_task_status(uuid,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.update_operational_task_status(uuid,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.refresh_operational_tasks()
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $f$
DECLARE v_org uuid:=public.current_organization_id(); v_count integer:=0; r record; v_label text;
BEGIN
  IF auth.uid() IS NULL OR NOT public.operational_tasks_can_manage() OR v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='administrator or manager permission required to refresh tasks';
  END IF;
  FOR r IN SELECT o.id,o.status,o.total_items,o.organization_id,to_jsonb(o)->>'order_code' AS order_code,to_jsonb(o)->>'order_number' AS order_number
    FROM public.orders o WHERE o.organization_id=v_org
      AND lower(coalesce(o.status,'')) IN ('new','pending','received','reviewing','returned','approved','preparing','confirmed','processing')
  LOOP
    v_label:=coalesce(nullif(r.order_code,''),nullif(r.order_number,''),r.id::text);
    IF lower(r.status) IN ('new','pending','received','reviewing','returned') THEN
      PERFORM public.upsert_operational_task(v_org,'مراجعة طلب '||v_label,
        'طلب محفوظ في النظام بحالة "'||lower(r.status)||'" ويحتاج مراجعة فريق المبيعات.',
        'sales','high','order_review','order-review:'||r.id::text,'orders',r.id,NULL,
        jsonb_build_object('order_label',v_label,'status',r.status,'total_items',coalesce(r.total_items,0)),false);
    END IF;
    IF lower(r.status) IN ('approved','preparing','confirmed','processing') THEN
      PERFORM public.upsert_operational_task(v_org,'تجهيز الطلب '||v_label,
        'الطلب اجتاز المراجعة ويحتاج تنفيذ التجهيز والتحقق من الكميات.',
        'warehouse','high','order_fulfillment','order-fulfillment:'||r.id::text,'orders',r.id,NULL,
        jsonb_build_object('order_label',v_label,'status',r.status,'total_items',coalesce(r.total_items,0)),false);
    END IF;
    v_count:=v_count+1;
  END LOOP;
  FOR r IN
    SELECT ib.id,ib.product_id,ib.warehouse_id,ib.quantity_available,ib.reorder_point,p.name,p.item_code
    FROM public.inventory_balances ib JOIN public.products p ON p.id=ib.product_id
    JOIN public.warehouses w ON w.id=ib.warehouse_id AND w.organization_id=v_org
    WHERE p.organization_id=v_org AND p.status='active'
      AND coalesce(ib.quantity_available,0)<=coalesce(ib.reorder_point,0)
  LOOP
    PERFORM public.upsert_operational_task(v_org,'إعادة طلب مخزون: '||coalesce(r.item_code,r.name,r.product_id::text),
      'المتاح الفعلي '||coalesce(r.quantity_available,0)::text||'؛ حد إعادة الطلب المسجل '||coalesce(r.reorder_point,0)::text||'. تحقق من الرصيد وأعد الطلب عند الحاجة.',
      'purchasing',CASE WHEN coalesce(r.quantity_available,0)<=0 THEN 'critical' ELSE 'high' END,
      'low_stock_reorder','low-stock:'||r.id::text,'inventory_balances',r.id,NULL,
      jsonb_build_object('product_id',r.product_id,'product_code',r.item_code,'product_name',r.name,
        'warehouse_id',r.warehouse_id,'quantity_available',r.quantity_available,'reorder_point',r.reorder_point),false);
    v_count:=v_count+1;
  END LOOP;
  FOR r IN SELECT i.* FROM public.customer_invoices i WHERE i.organization_id=v_org AND i.status IN ('issued','partially_paid')
  LOOP
    PERFORM public.upsert_operational_task(v_org,'متابعة تحصيل الفاتورة '||coalesce(nullif(to_jsonb(r)->>'invoice_number',''),r.id::text),
      'الفاتورة ما زالت غير مسددة بالكامل. راجع سجل الفاتورة والدفعات والرصيد المستحق.',
      'accountant',CASE WHEN r.due_at IS NOT NULL AND r.due_at<now() THEN 'high' ELSE 'medium' END,
      'invoice_collection','invoice-collection:'||r.id::text,'customer_invoices',r.id,r.due_at,
      jsonb_build_object('invoice_number',to_jsonb(r)->>'invoice_number','status',r.status,'due_at',r.due_at,'total_amount',r.total_amount),false);
    v_count:=v_count+1;
  END LOOP;
  FOR r IN SELECT q.id,q.organization_id,q.quote_number,q.customer_id,q.status
    FROM public.sales_quotes q WHERE q.organization_id=v_org AND q.status='requested'
  LOOP
    PERFORM public.upsert_operational_task(v_org,'الرد على عرض السعر '||coalesce(r.quote_number,r.id::text),
      'يوجد طلب عرض سعر محفوظ من العميل. راجع الأصناف والكميات ثم أرسل السعر المعتمد.',
      'sales','medium','sales_quote_response','quote-response:'||r.id::text,'sales_quotes',r.id,NULL,
      jsonb_build_object('quote_number',r.quote_number,'customer_id',r.customer_id,'status',r.status),false);
    v_count:=v_count+1;
  END LOOP;
  FOR r IN SELECT j.id,j.organization_id,j.file_name,j.status,j.failed_rows,j.total_rows
    FROM public.import_jobs j WHERE j.organization_id=v_org AND coalesce(j.failed_rows,0)>0
      AND lower(coalesce(j.status,'')) IN ('failed','error','partial','completed_with_errors','needs_review','completed')
  LOOP
    PERFORM public.upsert_operational_task(v_org,'مراجعة أخطاء الاستيراد: '||coalesce(r.file_name,'ملف دون اسم'),
      'سجّل الاستيراد صفوفًا فاشلة. راجع تقرير الجودة والأخطاء قبل اعتماد البيانات.',
      'operations',CASE WHEN coalesce(r.failed_rows,0)>=50 THEN 'high' ELSE 'medium' END,
      'import_quality_review','import-errors:'||r.id::text,'import_jobs',r.id,NULL,
      jsonb_build_object('file_name',r.file_name,'status',r.status,'failed_rows',r.failed_rows,'total_rows',r.total_rows),false);
    v_count:=v_count+1;
  END LOOP;
  RETURN jsonb_build_object('organization_id',v_org,'source_records_refreshed',v_count,'refreshed_at',now());
END;
$f$;
REVOKE ALL ON FUNCTION public.refresh_operational_tasks() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.refresh_operational_tasks() TO authenticated;
DROP POLICY IF EXISTS staff_all_ai_tasks ON public.ai_tasks;
DROP POLICY IF EXISTS operational_tasks_read ON public.ai_tasks;
CREATE POLICY operational_tasks_read ON public.ai_tasks FOR SELECT TO authenticated
USING (organization_id=public.current_organization_id() AND public.can_view_operational_task_role(task_role));
REVOKE INSERT,UPDATE,DELETE ON TABLE public.ai_tasks FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.ai_tasks TO authenticated;
GRANT ALL ON TABLE public.ai_tasks TO service_role;
COMMENT ON TABLE public.ai_tasks IS 'Single tenant-scoped task inbox with role lanes, idempotent source events and audited status changes.';

-- SOURCE: 20261018020000_task_assignee_directory.sql
CREATE OR REPLACE FUNCTION public.list_operational_task_assignees()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_org uuid := public.current_organization_id();
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to list task assignees';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'profile_id',p.id,
        'full_name',p.full_name,
        'email',p.email,
        'roles',coalesce((
          SELECT jsonb_agg(r.role ORDER BY r.role)
          FROM public.user_roles r
          WHERE r.profile_id=p.id
        ),'[]'::jsonb)
      )
      ORDER BY p.full_name,p.email,p.id
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM public.profiles p
  WHERE p.organization_id=v_org
    AND p.is_active
    AND p.auth_user_id IS NOT NULL
    AND EXISTS (SELECT 1 FROM public.user_roles r WHERE r.profile_id=p.id);

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.list_operational_task_assignees() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.list_operational_task_assignees() TO authenticated;
COMMENT ON FUNCTION public.list_operational_task_assignees() IS
  'Admin/manager-only list of active, role-bearing staff in the caller organization for validating operational task assignments.';

-- SOURCE: 20261018030000_staff_receivables_aging.sql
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

  WITH payments_by_invoice AS (
    SELECT cp.invoice_id, pg_catalog.sum(cp.amount)::numeric(15,2) AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id=v_org
     GROUP BY cp.invoice_id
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
      GREATEST(ci.total_amount - COALESCE(pbi.paid_amount, 0), 0)::numeric(15,2) AS outstanding_amount,
      CASE WHEN ci.due_at IS NULL THEN NULL
           ELSE (ci.due_at AT TIME ZONE 'UTC')::date
      END AS due_date_utc
    FROM public.customer_invoices ci
    LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id=ci.id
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

-- SOURCE: 20261018040000_customer_statement_full_aging_summary.sql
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
    'outstanding_amount',(CASE WHEN i.status='void' THEN 0 ELSE GREATEST(i.total_amount-i.paid_amount,0) END)::text
  ) ORDER BY i.issued_at DESC),'[]'::jsonb)
    INTO v_invoices
    FROM (
      SELECT ci.*,
             COALESCE(payments_by_invoice.paid_amount,0) AS paid_amount
        FROM public.customer_invoices ci
        LEFT JOIN (
          SELECT cp.invoice_id, SUM(cp.amount) AS paid_amount
            FROM public.customer_payments cp
           WHERE cp.organization_id=v_org
             AND cp.customer_id=v_customer
           GROUP BY cp.invoice_id
        ) payments_by_invoice ON payments_by_invoice.invoice_id=ci.id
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

  WITH payments_by_invoice AS (
    SELECT cp.invoice_id, SUM(cp.amount) AS paid_amount
      FROM public.customer_payments cp
     WHERE cp.organization_id=v_org
       AND cp.customer_id=v_customer
     GROUP BY cp.invoice_id
  ),
  invoice_balances AS (
    SELECT
      ci.currency,
      ci.due_at,
      ci.total_amount AS invoiced_amount,
      COALESCE(pbi.paid_amount,0) AS paid_amount,
      GREATEST(ci.total_amount-COALESCE(pbi.paid_amount,0),0) AS outstanding_amount
    FROM public.customer_invoices ci
    LEFT JOIN payments_by_invoice pbi ON pbi.invoice_id=ci.id
    WHERE ci.organization_id=v_org
      AND ci.customer_id=v_customer
      AND ci.status <> 'void'
  ),
  summary_by_currency AS (
    SELECT
      ib.currency,
      COALESCE(SUM(ib.invoiced_amount),0) AS invoiced,
      COALESCE(SUM(ib.paid_amount),0) AS paid,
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
    'summary_as_of_utc',v_summary_as_of_utc,
    'summary',v_summary
  );
END;
$$;
REVOKE ALL ON FUNCTION public.get_customer_account_statement() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_account_statement() TO authenticated;
COMMENT ON FUNCTION public.get_customer_account_statement() IS
  'Returns the authenticated active customer own account statement with full-ledger currency-separated aggregates and bounded detail lists.';

-- SOURCE: 20261018050000_tenant_scoped_audit_log_read_boundary.sql
DROP POLICY IF EXISTS staff_all_audit_logs ON public.audit_logs;
DROP POLICY IF EXISTS audit_logs_admin_manager_read_same_org ON public.audit_logs;
CREATE POLICY audit_logs_admin_manager_read_same_org
  ON public.audit_logs FOR SELECT TO authenticated
  USING (
    organization_id = public.current_organization_id()
    AND EXISTS (
      SELECT 1 FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id = p.id
      WHERE p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.organization_id = public.current_organization_id()
        AND p.is_active = true
        AND r.role IN ('admin', 'manager')
    )
  );
GRANT SELECT ON TABLE public.audit_logs TO authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.audit_logs FROM anon, authenticated;

-- SOURCE: 20261018060000_import_upload_chunk_contiguity.sql
CREATE OR REPLACE FUNCTION public.record_import_upload_chunk(
  p_session_id uuid, p_chunk_number integer, p_byte_offset bigint, p_byte_size integer, p_chunk_hash text
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_session public.import_upload_sessions%ROWTYPE;
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_expected_offset bigint;
  v_expected_size integer;
  v_existing public.import_upload_chunks%ROWTYPE;
  v_verified integer;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='غير مصرح بتسجيل شريحة استيراد';
  END IF;
  SELECT s.* INTO v_session FROM public.import_upload_sessions s
   WHERE s.id=p_session_id AND s.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_session.status IN ('completed','cancelled','expired') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='جلسة الاستيراد غير متاحة';
  END IF;
  IF p_chunk_number<0 OR p_chunk_number>=v_session.total_chunks
     OR coalesce(p_chunk_hash,'') !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بيانات شريحة الاستيراد غير صالحة';
  END IF;
  v_expected_offset := p_chunk_number::bigint*v_session.chunk_size_bytes;
  v_expected_size := least(v_session.chunk_size_bytes,(v_session.file_size-v_expected_offset)::integer);
  IF p_byte_offset<>v_expected_offset OR p_byte_size<>v_expected_size OR p_byte_size<=0 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='حجم أو موضع شريحة الاستيراد لا يطابق الجلسة';
  END IF;

  -- Locking the parent session serializes writers. Count plus maximum guards against
  -- pre-existing gaps; a missing chunk is permitted only at the end of the prefix.
  SELECT count(*)::integer INTO v_verified
    FROM public.import_upload_chunks c WHERE c.session_id=p_session_id;
  IF v_verified > 0 AND EXISTS (
    SELECT 1 FROM public.import_upload_chunks c
     WHERE c.session_id=p_session_id AND c.chunk_number >= v_verified
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='سجل شرائح الاستيراد غير متصل؛ يلزم بدء جلسة جديدة';
  END IF;

  SELECT c.* INTO v_existing FROM public.import_upload_chunks c
   WHERE c.session_id=p_session_id AND c.chunk_number=p_chunk_number;
  IF FOUND THEN
    IF v_existing.byte_offset<>p_byte_offset OR v_existing.byte_size<>p_byte_size OR v_existing.chunk_hash<>p_chunk_hash THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تعارض في بصمة شريحة سبق التحقق منها';
    END IF;
  ELSE
    IF p_chunk_number <> v_verified THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='يجب تسجيل شرائح الاستيراد بالتتابع دون تخطي';
    END IF;
    INSERT INTO public.import_upload_chunks(session_id,organization_id,chunk_number,byte_offset,byte_size,chunk_hash)
    VALUES(p_session_id,v_org,p_chunk_number,p_byte_offset,p_byte_size,p_chunk_hash);
    v_verified := v_verified + 1;
  END IF;

  UPDATE public.import_upload_sessions
     SET verified_chunks=v_verified,
         status=CASE WHEN v_verified=total_chunks THEN 'uploaded' ELSE 'uploading' END,
         updated_at=now()
   WHERE id=p_session_id;
  RETURN jsonb_build_object(
    'session_id',p_session_id,
    'verified_chunks',v_verified,
    'total_chunks',v_session.total_chunks,
    'complete',v_verified=v_session.total_chunks
  );
END;
$$;
REVOKE ALL ON FUNCTION public.record_import_upload_chunk(uuid,integer,bigint,integer,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_import_upload_chunk(uuid,integer,bigint,integer,text) TO authenticated;

-- SOURCE: 20261018070000_inventory_transfer_command.sql
CREATE TABLE IF NOT EXISTS public.inventory_transfers (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
  source_warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  destination_warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
  quantity numeric(15,3) NOT NULL CHECK (quantity > 0),
  reason text NOT NULL CHECK (char_length(reason) BETWEEN 1 AND 1000),
  idempotency_key text NOT NULL CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
  created_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT inventory_transfers_distinct_warehouses CHECK (source_warehouse_id <> destination_warehouse_id),
  CONSTRAINT inventory_transfers_org_idempotency_unique UNIQUE (organization_id, idempotency_key)
);
GRANT ALL ON TABLE public."inventory_transfers" TO service_role;
CREATE INDEX IF NOT EXISTS inventory_transfers_org_created_idx
  ON public.inventory_transfers(organization_id, created_at DESC);
ALTER TABLE public.inventory_transfers ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.inventory_transfers FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.inventory_transfers TO authenticated;
GRANT ALL ON TABLE public.inventory_transfers TO service_role;
DROP POLICY IF EXISTS inventory_transfers_tenant_read ON public.inventory_transfers;
CREATE POLICY inventory_transfers_tenant_read ON public.inventory_transfers
  FOR SELECT TO authenticated
  USING (public.is_staff() AND organization_id = public.current_organization_id());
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
COMMENT ON FUNCTION public.transfer_inventory(uuid,uuid,uuid,numeric,text,text) IS
  'Atomic tenant-bound stock transfer with reserved-stock protection, deterministic row locking, idempotent replay, paired movement ledger entries and audit logging.';

-- SOURCE: 20261018080000_inventory_write_boundary_and_reorder_point.sql
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.inventory_balances FROM PUBLIC, anon, authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE public.inventory_movements FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.inventory_balances TO authenticated;
GRANT SELECT ON TABLE public.inventory_movements TO authenticated;
CREATE OR REPLACE FUNCTION public.set_inventory_reorder_point(
  p_product_id uuid,
  p_warehouse_id uuid,
  p_reorder_point integer,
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
  v_reason text := nullif(pg_catalog.btrim(coalesce(p_reason,'')),'');
  v_product public.products%ROWTYPE;
  v_balance public.inventory_balances%ROWTYPE;
  v_new_available numeric(15,3);
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to change reorder point';
  END IF;
  IF p_product_id IS NULL OR p_warehouse_id IS NULL
     OR p_reorder_point IS NULL OR p_reorder_point<0 OR p_reorder_point>1000000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='reorder point must be an integer between zero and one billion';
  END IF;
  IF v_reason IS NULL OR pg_catalog.char_length(v_reason)>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a reason between 1 and 1000 characters is required';
  END IF;
  SELECT p.* INTO v_product
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_org AND p.status='active'
   FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='product is unavailable in this organization';
  END IF;
  PERFORM 1 FROM public.warehouses w
   WHERE w.id=p_warehouse_id AND w.organization_id=v_org AND w.is_active
   FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='warehouse is unavailable in this organization';
  END IF;
  SELECT ib.* INTO v_balance
    FROM public.inventory_balances ib
   WHERE ib.product_id=p_product_id AND ib.warehouse_id=p_warehouse_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='no verified inventory balance exists for this product and warehouse';
  END IF;
  IF v_balance.reorder_point IS NOT DISTINCT FROM p_reorder_point THEN
    RETURN pg_catalog.jsonb_build_object(
      'balance_id',v_balance.id,'product_id',p_product_id,'warehouse_id',p_warehouse_id,
      'previous_reorder_point',v_balance.reorder_point,'reorder_point',p_reorder_point,
      'quantity_available',v_balance.quantity_available,'unchanged',true
    );
  END IF;
  UPDATE public.inventory_balances
     SET reorder_point=p_reorder_point,updated_at=pg_catalog.now()
   WHERE id=v_balance.id
   RETURNING quantity_available INTO v_new_available;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES(v_org,v_actor,'inventory.reorder_point.updated','inventory_balance',v_balance.id,
    pg_catalog.jsonb_build_object('reorder_point',v_balance.reorder_point),
    pg_catalog.jsonb_build_object('reorder_point',p_reorder_point,'reason',v_reason,
      'product_id',p_product_id,'warehouse_id',p_warehouse_id,'quantity_available',v_new_available));
  RETURN pg_catalog.jsonb_build_object(
    'balance_id',v_balance.id,'product_id',p_product_id,'warehouse_id',p_warehouse_id,
    'previous_reorder_point',v_balance.reorder_point,'reorder_point',p_reorder_point,
    'quantity_available',v_new_available,'unchanged',false
  );
END;
$$;
REVOKE ALL ON FUNCTION public.set_inventory_reorder_point(uuid,uuid,integer,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_inventory_reorder_point(uuid,uuid,integer,text) TO authenticated;
COMMENT ON FUNCTION public.set_inventory_reorder_point(uuid,uuid,integer,text) IS
  'Manager-authorized reorder-point update with tenant validation, existing-balance requirement, operational task trigger and audit log.';

-- SOURCE: 20261018090000_inventory_stock_count.sql
CREATE TABLE IF NOT EXISTS public.stock_count_sessions (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
 warehouse_id uuid NOT NULL REFERENCES public.warehouses(id) ON DELETE RESTRICT,
 status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','completed','cancelled')),
 idempotency_key text NOT NULL CHECK (idempotency_key ~ '^[A-Za-z0-9_-]{16,128}$'),
 notes text CHECK (notes IS NULL OR char_length(notes)<=1000),
 started_by uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
 started_at timestamptz NOT NULL DEFAULT now(),
 total_lines integer NOT NULL DEFAULT 0 CHECK (total_lines>=0),
 counted_lines integer NOT NULL DEFAULT 0 CHECK (counted_lines>=0 AND counted_lines<=total_lines),
 completed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
 completed_at timestamptz,
 cancelled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
 cancelled_at timestamptz,
 cancellation_reason text CHECK (cancellation_reason IS NULL OR char_length(cancellation_reason)<=1000),
 CONSTRAINT stock_count_session_org_key_unique UNIQUE (organization_id,idempotency_key),
 CONSTRAINT stock_count_session_terminal_state CHECK (
  (status='open' AND completed_at IS NULL AND cancelled_at IS NULL) OR
  (status='completed' AND completed_at IS NOT NULL AND cancelled_at IS NULL) OR
  (status='cancelled' AND cancelled_at IS NOT NULL AND completed_at IS NULL)
 )
);
GRANT ALL ON TABLE public."stock_count_sessions" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS stock_count_one_open_per_warehouse_idx
 ON public.stock_count_sessions(organization_id,warehouse_id) WHERE status='open';
CREATE INDEX IF NOT EXISTS stock_count_sessions_org_started_idx ON public.stock_count_sessions(organization_id,started_at DESC);
CREATE TABLE IF NOT EXISTS public.stock_count_lines (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
 session_id uuid NOT NULL REFERENCES public.stock_count_sessions(id) ON DELETE CASCADE,
 product_id uuid NOT NULL REFERENCES public.products(id) ON DELETE RESTRICT,
 product_code text NOT NULL,
 product_name text NOT NULL,
 unit text,
 expected_quantity numeric(15,3) NOT NULL CHECK (expected_quantity>=0),
 expected_reserved_quantity numeric(15,3) NOT NULL CHECK (expected_reserved_quantity>=0),
 expected_last_movement_at timestamptz,
 counted_quantity numeric(15,3) CHECK (counted_quantity IS NULL OR counted_quantity>=0),
 counted_at timestamptz,
 completed_quantity numeric(15,3) CHECK (completed_quantity IS NULL OR completed_quantity>=0),
 variance numeric(15,3),
 completed_at timestamptz,
 CONSTRAINT stock_count_line_session_product_unique UNIQUE (session_id,product_id)
);
GRANT ALL ON TABLE public."stock_count_lines" TO service_role;
CREATE INDEX IF NOT EXISTS stock_count_lines_session_product_idx ON public.stock_count_lines(session_id,product_code,product_id);
ALTER TABLE public.stock_count_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.stock_count_lines ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.stock_count_sessions FROM PUBLIC,anon,authenticated;
REVOKE ALL ON TABLE public.stock_count_lines FROM PUBLIC,anon,authenticated;
GRANT SELECT ON TABLE public.stock_count_sessions TO authenticated;
GRANT SELECT ON TABLE public.stock_count_lines TO authenticated;
GRANT ALL ON TABLE public.stock_count_sessions TO service_role;
GRANT ALL ON TABLE public.stock_count_lines TO service_role;
DROP POLICY IF EXISTS stock_count_sessions_tenant_read ON public.stock_count_sessions;
CREATE POLICY stock_count_sessions_tenant_read ON public.stock_count_sessions FOR SELECT TO authenticated
 USING (public.is_staff() AND organization_id=public.current_organization_id());
DROP POLICY IF EXISTS stock_count_lines_tenant_read ON public.stock_count_lines;
CREATE POLICY stock_count_lines_tenant_read ON public.stock_count_lines FOR SELECT TO authenticated
 USING (public.is_staff() AND organization_id=public.current_organization_id());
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
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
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
 IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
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
COMMENT ON TABLE public.stock_count_sessions IS 'Tenant-scoped stock count snapshots; finalization applies only when captured stock balances remain unchanged.';
COMMENT ON FUNCTION public.complete_stock_count(uuid) IS 'Manager-approved atomic stock-count completion with stale-snapshot rejection and audit/movement history.';

-- SOURCE: 20261018100000_product_image_storage.sql
DO $product_images$
BEGIN

  IF to_regclass('storage.objects') IS NOT NULL THEN
    EXECUTE 'ALTER TABLE storage.objects ENABLE ROW LEVEL SECURITY';
    EXECUTE 'DROP POLICY IF EXISTS product_images_tenant_insert ON storage.objects';
    EXECUTE 'DROP POLICY IF EXISTS product_images_tenant_delete ON storage.objects';
    EXECUTE $policy$
      CREATE POLICY product_images_tenant_insert ON storage.objects FOR INSERT TO authenticated
      WITH CHECK (
        bucket_id = 'product-images'
        AND public.is_staff()
        AND split_part(name, '/', 1) = (SELECT p.organization_id FROM public.profiles p WHERE p.id = public.current_profile_id())::text
        AND cardinality(string_to_array(name, '/')) = 3
        AND EXISTS (SELECT 1 FROM public.products p
          WHERE p.id::text = split_part(name, '/', 2)
            AND p.organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id = public.current_profile_id()))
      )
    $policy$;
    EXECUTE $policy$
      CREATE POLICY product_images_tenant_delete ON storage.objects FOR DELETE TO authenticated
      USING (
        bucket_id = 'product-images'
        AND public.is_staff()
        AND split_part(name, '/', 1) = (SELECT p.organization_id FROM public.profiles p WHERE p.id = public.current_profile_id())::text
        AND cardinality(string_to_array(name, '/')) = 3
        AND EXISTS (SELECT 1 FROM public.products p
          WHERE p.id::text = split_part(name, '/', 2)
            AND p.organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id = public.current_profile_id()))
      )
    $policy$;
  END IF;
END
$product_images$;

-- SOURCE: 20261018110000_product_image_storage_policy_scope.sql
CREATE OR REPLACE FUNCTION public.can_manage_product_image(p_object_name text)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $image_scope$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_parts text[];
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT public.is_staff() OR p_object_name IS NULL THEN
    RETURN false;
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id = v_profile
     AND p.auth_user_id = auth.uid()
     AND p.is_active;
  IF v_org IS NULL THEN RETURN false; END IF;

  v_parts := string_to_array(p_object_name, '/');
  IF cardinality(v_parts) <> 3
     OR v_parts[1] <> v_org::text
     OR v_parts[2] !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     OR v_parts[3] !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.webp$' THEN
    RETURN false;
  END IF;

  RETURN EXISTS (
    SELECT 1 FROM public.products product_record
     WHERE product_record.id::text = v_parts[2]
       AND product_record.organization_id = v_org
  );
END
$image_scope$;
REVOKE ALL ON FUNCTION public.can_manage_product_image(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_product_image(text) TO authenticated;
DROP POLICY IF EXISTS product_images_tenant_insert ON storage.objects;
DROP POLICY IF EXISTS product_images_tenant_delete ON storage.objects;
CREATE POLICY product_images_tenant_insert ON storage.objects
FOR INSERT TO authenticated
WITH CHECK (
  bucket_id = 'product-images'
  AND public.can_manage_product_image(storage.objects.name)
);
CREATE POLICY product_images_tenant_delete ON storage.objects
FOR DELETE TO authenticated
USING (
  bucket_id = 'product-images'
  AND public.can_manage_product_image(storage.objects.name)
);
COMMENT ON FUNCTION public.can_manage_product_image(text) IS
  'SECURITY DEFINER tenant-bound storage authorization: requires active authenticated staff, exact organization/product/object UUID path and an existing product owned by the caller organization.';

-- SOURCE: 20261018120000_product_image_edge_upload_boundary.sql
DROP POLICY IF EXISTS product_images_tenant_insert ON storage.objects;
DROP POLICY IF EXISTS product_images_tenant_delete ON storage.objects;
REVOKE INSERT, UPDATE, DELETE ON TABLE storage.objects FROM PUBLIC, anon, authenticated;
DROP FUNCTION IF EXISTS public.can_manage_product_image(text);

-- SOURCE: 20261019100000_finance_cash_expenses.sql
CREATE TABLE public.cash_expenses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE RESTRICT,
  expense_number bigint GENERATED ALWAYS AS IDENTITY,
  category text NOT NULL CHECK (char_length(btrim(category)) BETWEEN 2 AND 80),
  description text NOT NULL CHECK (char_length(btrim(description)) BETWEEN 2 AND 600),
  amount numeric(18,2) NOT NULL CHECK (amount > 0 AND amount < 10000000000000000),
  currency text NOT NULL DEFAULT 'YER' CHECK (currency ~ '^[A-Z]{3}$'),
  payment_method text NOT NULL CHECK (payment_method IN ('cash','transfer','card','other')),
  reference text CHECK (reference IS NULL OR char_length(reference) <= 200),
  expense_date date NOT NULL DEFAULT current_date,
  status text NOT NULL DEFAULT 'posted' CHECK (status IN ('posted','void')),
  idempotency_key uuid NOT NULL,
  created_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  voided_by_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  voided_at timestamptz,
  void_reason text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, expense_number),
  UNIQUE (organization_id, idempotency_key),
  CHECK (
    (status='posted' AND voided_by_profile_id IS NULL AND voided_at IS NULL AND void_reason IS NULL)
    OR
    (status='void' AND voided_by_profile_id IS NOT NULL AND voided_at IS NOT NULL AND char_length(btrim(coalesce(void_reason,''))) BETWEEN 5 AND 500)
  )
);
GRANT ALL ON TABLE public."cash_expenses" TO service_role;
CREATE INDEX cash_expenses_org_date_idx ON public.cash_expenses(organization_id,expense_date DESC,created_at DESC);
CREATE INDEX cash_expenses_org_category_date_idx ON public.cash_expenses(organization_id,category,expense_date DESC);
CREATE INDEX cash_expenses_org_status_date_idx ON public.cash_expenses(organization_id,status,expense_date DESC);
ALTER TABLE public.cash_expenses ENABLE ROW LEVEL SECURITY;
CREATE POLICY cash_expenses_finance_read_same_org
  ON public.cash_expenses FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id=public.current_profile_id()
         AND p.auth_user_id=auth.uid()
         AND p.is_active=true
    )
  );
GRANT SELECT ON TABLE public.cash_expenses TO authenticated;
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER
  ON TABLE public.cash_expenses FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.record_cash_expense(
  p_idempotency_key uuid,
  p_category text,
  p_description text,
  p_amount numeric,
  p_currency text DEFAULT 'YER',
  p_payment_method text DEFAULT 'cash',
  p_reference text DEFAULT NULL,
  p_expense_date date DEFAULT current_date
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_category text := pg_catalog.btrim(coalesce(p_category,''));
  v_description text := pg_catalog.btrim(coalesce(p_description,''));
  v_currency text := pg_catalog.upper(pg_catalog.btrim(coalesce(p_currency,'YER')));
  v_method text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_method,'cash')));
  v_reference text := nullif(pg_catalog.btrim(coalesce(p_reference,'')),'');
  v_date date := coalesce(p_expense_date,current_date);
  v_expense public.cash_expenses%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to record cash expense';
  END IF;
  IF p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='idempotency key is required';
  END IF;
  IF pg_catalog.char_length(v_category) NOT BETWEEN 2 AND 80
     OR pg_catalog.char_length(v_description) NOT BETWEEN 2 AND 600
     OR (v_reference IS NOT NULL AND pg_catalog.char_length(v_reference)>200) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid expense category, description or reference length';
  END IF;
  IF p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity')
     OR p_amount<=0 OR p_amount>=10000000000000000 OR p_amount<>pg_catalog.round(p_amount,2) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='expense amount must be finite, positive and have at most two decimal places';
  END IF;
  IF v_currency !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='currency must be a three-letter code';
  END IF;
  IF v_method NOT IN ('cash','transfer','card','other') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid expense payment method';
  END IF;

  INSERT INTO public.cash_expenses(
    organization_id,category,description,amount,currency,payment_method,reference,
    expense_date,idempotency_key,created_by_profile_id
  ) VALUES (
    v_org,v_category,v_description,p_amount,v_currency,v_method,v_reference,
    v_date,p_idempotency_key,v_actor
  )
  ON CONFLICT (organization_id,idempotency_key) DO NOTHING
  RETURNING * INTO v_expense;

  IF NOT FOUND THEN
    SELECT e.* INTO v_expense
      FROM public.cash_expenses e
     WHERE e.organization_id=v_org AND e.idempotency_key=p_idempotency_key;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='40001', MESSAGE='expense idempotency record could not be resolved; safely retry the same request';
    END IF;
    IF v_expense.category IS DISTINCT FROM v_category
       OR v_expense.description IS DISTINCT FROM v_description
       OR v_expense.amount IS DISTINCT FROM p_amount
       OR v_expense.currency IS DISTINCT FROM v_currency
       OR v_expense.payment_method IS DISTINCT FROM v_method
       OR v_expense.reference IS DISTINCT FROM v_reference
       OR v_expense.expense_date IS DISTINCT FROM v_date THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='idempotency key payload conflict';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'expense_id',v_expense.id,'expense_number',v_expense.expense_number::text,
      'status',v_expense.status,'replayed',true
    );
  END IF;

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (
    v_org,v_actor,'cash_expense.recorded','cash_expense',v_expense.id,'{}'::jsonb,
    pg_catalog.jsonb_build_object(
      'expense_number',v_expense.expense_number::text,
      'category',v_expense.category,'amount',v_expense.amount::text,
      'currency',v_expense.currency,'payment_method',v_expense.payment_method,
      'expense_date',v_expense.expense_date::text,'status',v_expense.status
    )
  );
  RETURN pg_catalog.jsonb_build_object(
    'expense_id',v_expense.id,'expense_number',v_expense.expense_number::text,
    'status',v_expense.status,'replayed',false
  );
END;
$$;
REVOKE ALL ON FUNCTION public.record_cash_expense(uuid,text,text,numeric,text,text,text,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_cash_expense(uuid,text,text,numeric,text,text,text,date) TO authenticated;
COMMENT ON FUNCTION public.record_cash_expense(uuid,text,text,numeric,text,text,text,date) IS
  'Creates one tenant-scoped real cash-expense record using a payload-bound idempotency key; direct table writes are denied.';
CREATE OR REPLACE FUNCTION public.void_cash_expense(p_expense_id uuid,p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_reason text := pg_catalog.btrim(coalesce(p_reason,''));
  v_expense public.cash_expenses%ROWTYPE;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.operational_tasks_can_manage() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='administrator or manager permission required to void cash expense';
  END IF;
  IF p_expense_id IS NULL OR pg_catalog.char_length(v_reason) NOT BETWEEN 5 AND 500 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='expense identifier and a reason between 5 and 500 characters are required';
  END IF;
  SELECT e.* INTO v_expense FROM public.cash_expenses e
   WHERE e.id=p_expense_id AND e.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='expense not found in this organization';
  END IF;
  IF v_expense.status='void' THEN
    IF v_expense.void_reason IS DISTINCT FROM v_reason THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='voided expense cannot be changed; the original reversal reason is retained';
    END IF;
    RETURN pg_catalog.jsonb_build_object('expense_id',v_expense.id,'status','void','replayed',true);
  END IF;

  UPDATE public.cash_expenses
     SET status='void',voided_by_profile_id=v_actor,voided_at=pg_catalog.now(),
         void_reason=v_reason,updated_at=pg_catalog.now()
   WHERE id=v_expense.id AND organization_id=v_org
   RETURNING * INTO v_expense;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value)
  VALUES (
    v_org,v_actor,'cash_expense.voided','cash_expense',v_expense.id,
    pg_catalog.jsonb_build_object('status','posted','amount',v_expense.amount::text,'currency',v_expense.currency),
    pg_catalog.jsonb_build_object('status','void','reason',v_reason,'voided_at',v_expense.voided_at)
  );
  RETURN pg_catalog.jsonb_build_object('expense_id',v_expense.id,'status','void','replayed',false);
END;
$$;
REVOKE ALL ON FUNCTION public.void_cash_expense(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_cash_expense(uuid,text) TO authenticated;
COMMENT ON FUNCTION public.void_cash_expense(uuid,text) IS
  'Voids a posted tenant-scoped expense by preserving the original record and reason; only an active administrator or manager may reverse it.';
CREATE OR REPLACE FUNCTION public.fetch_staff_cash_expenses(
  p_limit integer DEFAULT 50,
  p_offset integer DEFAULT 0,
  p_search text DEFAULT NULL,
  p_from date DEFAULT NULL,
  p_to date DEFAULT NULL,
  p_status text DEFAULT 'all'
) RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_limit integer := coalesce(p_limit,50);
  v_offset integer := coalesce(p_offset,0);
  v_search text := nullif(pg_catalog.btrim(coalesce(p_search,'')),'');
  v_status text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_status,'all')));
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active=true;
  IF auth.uid() IS NULL OR v_actor IS NULL OR v_org IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to read cash expenses';
  END IF;
  IF v_limit NOT BETWEEN 1 AND 100 OR v_offset NOT BETWEEN 0 AND 10000000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid expense page limits';
  END IF;
  IF v_search IS NOT NULL AND pg_catalog.char_length(v_search)>200 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='expense search text is too long';
  END IF;
  IF p_from IS NOT NULL AND p_to IS NOT NULL AND p_from>p_to THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='expense start date must not be after end date';
  END IF;
  IF v_status NOT IN ('all','posted','void') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid expense status filter';
  END IF;

  RETURN (
    WITH filtered AS MATERIALIZED (
      SELECT e.* FROM public.cash_expenses e
       WHERE e.organization_id=v_org
         AND (v_status='all' OR e.status=v_status)
         AND (p_from IS NULL OR e.expense_date>=p_from)
         AND (p_to IS NULL OR e.expense_date<=p_to)
         AND (v_search IS NULL OR
           pg_catalog.concat_ws(' ',e.category,e.description,e.reference) ILIKE '%'||v_search||'%')
    ),
    summary AS (
      SELECT currency,
        count(*) FILTER (WHERE status='posted')::integer AS posted_count,
        coalesce(sum(amount) FILTER (WHERE status='posted'),0)::text AS posted_amount,
        count(*) FILTER (WHERE status='void')::integer AS void_count
      FROM filtered GROUP BY currency
    )
    SELECT pg_catalog.jsonb_build_object(
      'items',coalesce((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
          'id',i.id::text,'expense_number',i.expense_number::text,
          'category',i.category,'description',i.description,'amount',i.amount::text,
          'currency',i.currency,'payment_method',i.payment_method,'reference',i.reference,
          'expense_date',i.expense_date::text,'status',i.status,
          'created_by_profile_id',i.created_by_profile_id::text,
          'voided_at',i.voided_at,'void_reason',i.void_reason,'created_at',i.created_at
        ) ORDER BY i.expense_date DESC,i.created_at DESC,i.id DESC)
        FROM (
          SELECT f.* FROM filtered f
           ORDER BY f.expense_date DESC,f.created_at DESC,f.id DESC
           LIMIT v_limit OFFSET v_offset
        ) i
      ),'[]'::jsonb),
      'total_count',(SELECT count(*)::integer FROM filtered),
      'summary_by_currency',coalesce((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
          'currency',s.currency,'posted_count',s.posted_count,
          'posted_amount',s.posted_amount,'void_count',s.void_count
        ) ORDER BY s.currency) FROM summary s
      ),'[]'::jsonb),
      'as_of_utc',pg_catalog.to_char(pg_catalog.now() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS"Z"'),
      'limit',v_limit,'offset',v_offset,
      'has_more',(SELECT count(*) FROM filtered)>(v_offset+v_limit)
    )
  );
END;
$$;
REVOKE ALL ON FUNCTION public.fetch_staff_cash_expenses(integer,integer,text,date,date,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_cash_expenses(integer,integer,text,date,date,text) TO authenticated;
COMMENT ON FUNCTION public.fetch_staff_cash_expenses(integer,integer,text,date,date,text) IS
  'Returns only the current active tenant finance users expense records, applying server-side filters and exact text money serialization.';

-- SOURCE: 20261019110000_storefront_announcements.sql
CREATE TABLE public.storefront_announcements (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  title text NOT NULL CHECK (char_length(btrim(title)) BETWEEN 1 AND 120),
  content text CHECK (content IS NULL OR char_length(content) <= 600),
  href text CHECK (
    href IS NULL OR
    (left(href, 1) = '/' AND left(href, 2) <> '//') OR
    (href LIKE 'https://%' AND char_length(href) > 8 AND href !~ '[[:space:]]')
  ),
  color text NOT NULL DEFAULT '#B99347' CHECK (color ~ '^#[0-9A-Fa-f]{6}$'),
  priority integer NOT NULL DEFAULT 100 CHECK (priority BETWEEN 0 AND 10000),
  is_active boolean NOT NULL DEFAULT true,
  starts_at timestamptz,
  ends_at timestamptz,
  audience text NOT NULL DEFAULT 'all' CHECK (audience IN ('all', 'customers', 'staff')),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (starts_at IS NULL OR ends_at IS NULL OR ends_at > starts_at)
);
GRANT ALL ON TABLE public."storefront_announcements" TO service_role;
CREATE INDEX storefront_announcements_public_order_idx
  ON public.storefront_announcements (organization_id, is_active, priority, created_at DESC);
ALTER TABLE public.storefront_announcements ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.storefront_announcements FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.storefront_announcements TO service_role;
CREATE OR REPLACE FUNCTION public.get_storefront_announcements()
RETURNS TABLE (id uuid, title text, content text, href text, color text, priority integer, starts_at timestamptz, ends_at timestamptz, audience text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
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
  SELECT a.id,a.title,a.content,a.href,a.color,a.priority,a.starts_at,a.ends_at,a.audience
  FROM public.storefront_announcements AS a
  WHERE a.organization_id=v_organization_id AND a.is_active=true
    AND (a.starts_at IS NULL OR a.starts_at<=pg_catalog.now())
    AND (a.ends_at IS NULL OR a.ends_at>pg_catalog.now())
    AND (a.audience='all' OR (a.audience='customers' AND v_is_customer) OR (a.audience='staff' AND v_is_staff))
  ORDER BY a.priority ASC,a.created_at DESC,a.id LIMIT 10;
END
$function$;
CREATE OR REPLACE FUNCTION public.get_admin_storefront_announcements()
RETURNS TABLE (id uuid,title text,content text,href text,color text,priority integer,is_active boolean,starts_at timestamptz,ends_at timestamptz,audience text,created_at timestamptz,updated_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_organization_id uuid:=public.current_organization_id(); v_profile_id uuid:=public.current_profile_id();
BEGIN
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles AS p JOIN public.user_roles AS r ON r.profile_id=p.id
    WHERE p.id=v_profile_id AND p.organization_id=v_organization_id AND p.is_active=true AND r.role IN ('admin','manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501',MESSAGE='Storefront announcement management requires an active admin or manager';
  END IF;
  RETURN QUERY SELECT a.id,a.title,a.content,a.href,a.color,a.priority,a.is_active,a.starts_at,a.ends_at,a.audience,a.created_at,a.updated_at
  FROM public.storefront_announcements AS a WHERE a.organization_id=v_organization_id ORDER BY a.priority ASC,a.created_at DESC,a.id;
END
$function$;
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
    VALUES(v_organization_id,v_title,v_content,v_href,p_color,p_priority,coalesce(p_is_active,false),p_starts_at,p_ends_at,p_audience,v_profile_id,v_profile_id)
    RETURNING * INTO v_row;
    v_id:=v_row.id; v_action:='storefront_announcement.created';
  ELSE
    SELECT pg_catalog.to_jsonb(a) INTO v_old FROM public.storefront_announcements AS a
    WHERE a.id=v_id AND a.organization_id=v_organization_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='Announcement not found for this organization'; END IF;
    UPDATE public.storefront_announcements AS a SET title=v_title,content=v_content,href=v_href,color=p_color,priority=p_priority,
      is_active=coalesce(p_is_active,false),starts_at=p_starts_at,ends_at=p_ends_at,audience=p_audience,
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
REVOKE ALL ON FUNCTION public.get_storefront_announcements() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_storefront_announcements() TO anon,authenticated;
REVOKE ALL ON FUNCTION public.get_admin_storefront_announcements() FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_admin_storefront_announcements() TO authenticated;
REVOKE ALL ON FUNCTION public.save_storefront_announcement(uuid,text,text,text,text,integer,boolean,timestamptz,timestamptz,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_storefront_announcement(uuid,text,text,text,text,integer,boolean,timestamptz,timestamptz,text) TO authenticated;
COMMENT ON TABLE public.storefront_announcements IS 'Tenant-bound storefront announcements; server-filtered public reads and audited command writes.';

-- SOURCE: 20261019120000_product_price_grid_command.sql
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
  IF auth.uid() IS NULL OR v_organization_id IS NULL OR NOT EXISTS (
    SELECT 1
    FROM public.profiles AS p
    JOIN public.user_roles AS r ON r.profile_id = p.id
    WHERE p.id = v_profile_id
      AND p.organization_id = v_organization_id
      AND p.auth_user_id = auth.uid()
      AND p.is_active = true
      AND r.role IN ('admin', 'manager')
  ) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'Price grid updates require an active admin or manager in this organization';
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
      OR jsonb_object_length(v_item) <> 9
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
REVOKE ALL ON FUNCTION public.save_product_price_grid(jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_product_price_grid(jsonb) TO authenticated;
COMMENT ON FUNCTION public.save_product_price_grid(jsonb) IS
  'Applies one bounded, tenant-checked, stale-safe atomic price grid transaction; only active admin/manager writes are accepted and each product row is audited.';
NOTIFY pgrst, 'reload schema';
