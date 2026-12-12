-- SOURCE: 20261009010000_commerce_completion.sql
CREATE TABLE IF NOT EXISTS public.customer_invoices (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL UNIQUE REFERENCES public.orders(id) ON DELETE RESTRICT,
  invoice_number text NOT NULL,
  status text NOT NULL DEFAULT 'issued' CHECK (status IN ('issued','partially_paid','paid','void')),
  issued_at timestamptz NOT NULL DEFAULT now(),
  due_at timestamptz,
  currency text NOT NULL DEFAULT 'YER',
  subtotal numeric(15,2) NOT NULL DEFAULT 0 CHECK (subtotal >= 0),
  tax_amount numeric(15,2) NOT NULL DEFAULT 0 CHECK (tax_amount >= 0),
  total_amount numeric(15,2) NOT NULL DEFAULT 0 CHECK (total_amount >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, invoice_number)
);
GRANT ALL ON TABLE public."customer_invoices" TO service_role;
CREATE TABLE IF NOT EXISTS public.customer_invoice_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  invoice_id uuid NOT NULL REFERENCES public.customer_invoices(id) ON DELETE CASCADE,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  item_code text,
  description text NOT NULL,
  unit text,
  quantity numeric(15,3) NOT NULL CHECK (quantity > 0),
  unit_price numeric(15,2) NOT NULL CHECK (unit_price >= 0),
  line_total numeric(15,2) NOT NULL CHECK (line_total >= 0),
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."customer_invoice_items" TO service_role;
CREATE TABLE IF NOT EXISTS public.customer_payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  invoice_id uuid NOT NULL REFERENCES public.customer_invoices(id) ON DELETE RESTRICT,
  amount numeric(15,2) NOT NULL CHECK (amount > 0),
  payment_method text NOT NULL CHECK (payment_method IN ('cash','transfer','card','credit_adjustment','other')),
  reference text,
  notes text,
  paid_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."customer_payments" TO service_role;
CREATE TABLE IF NOT EXISTS public.sales_quotes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE RESTRICT,
  quote_number text NOT NULL,
  status text NOT NULL DEFAULT 'requested' CHECK (status IN ('requested','quoted','accepted','rejected','expired')),
  notes text,
  response_note text,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  responded_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  quoted_at timestamptz,
  valid_until timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, quote_number)
);
GRANT ALL ON TABLE public."sales_quotes" TO service_role;
CREATE TABLE IF NOT EXISTS public.sales_quote_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  quote_id uuid NOT NULL REFERENCES public.sales_quotes(id) ON DELETE CASCADE,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  item_code text,
  product_name_snapshot text NOT NULL,
  unit_snapshot text,
  requested_quantity numeric(15,3) NOT NULL CHECK (requested_quantity > 0),
  target_unit_price numeric(15,2) CHECK (target_unit_price IS NULL OR target_unit_price >= 0),
  quoted_unit_price numeric(15,2) CHECK (quoted_unit_price IS NULL OR quoted_unit_price >= 0),
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."sales_quote_items" TO service_role;
CREATE TABLE IF NOT EXISTS public.reorder_templates (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  name text NOT NULL CHECK (length(btrim(name)) BETWEEN 2 AND 100),
  source_order_id uuid REFERENCES public.orders(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."reorder_templates" TO service_role;
CREATE TABLE IF NOT EXISTS public.reorder_template_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  template_id uuid NOT NULL REFERENCES public.reorder_templates(id) ON DELETE CASCADE,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  item_code text,
  product_name_snapshot text NOT NULL,
  quantity numeric(15,3) NOT NULL CHECK (quantity > 0),
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."reorder_template_items" TO service_role;
CREATE INDEX IF NOT EXISTS customer_invoices_customer_date_idx ON public.customer_invoices(customer_id, issued_at DESC);
CREATE INDEX IF NOT EXISTS customer_payments_invoice_date_idx ON public.customer_payments(invoice_id, paid_at DESC);
CREATE INDEX IF NOT EXISTS sales_quotes_customer_date_idx ON public.sales_quotes(customer_id, created_at DESC);
CREATE INDEX IF NOT EXISTS reorder_templates_customer_date_idx ON public.reorder_templates(customer_id, updated_at DESC);
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['customer_invoices','customer_invoice_items','customer_payments','sales_quotes','sales_quote_items','reorder_templates','reorder_template_items'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM anon, public', t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO authenticated', t);
  END LOOP;
END $$;
DROP POLICY IF EXISTS customer_invoices_staff_all ON public.customer_invoices;
CREATE POLICY customer_invoices_staff_all ON public.customer_invoices FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
DROP POLICY IF EXISTS customer_invoices_own_read ON public.customer_invoices;
CREATE POLICY customer_invoices_own_read ON public.customer_invoices FOR SELECT TO authenticated
USING (customer_id IN (SELECT c.id FROM public.customers c WHERE c.profile_id = public.current_profile_id() AND c.organization_id = customer_invoices.organization_id));
DROP POLICY IF EXISTS customer_invoice_items_staff_all ON public.customer_invoice_items;
CREATE POLICY customer_invoice_items_staff_all ON public.customer_invoice_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
DROP POLICY IF EXISTS customer_invoice_items_own_read ON public.customer_invoice_items;
CREATE POLICY customer_invoice_items_own_read ON public.customer_invoice_items FOR SELECT TO authenticated
USING (invoice_id IN (SELECT i.id FROM public.customer_invoices i JOIN public.customers c ON c.id = i.customer_id WHERE c.profile_id = public.current_profile_id() AND i.organization_id = customer_invoice_items.organization_id));
DROP POLICY IF EXISTS customer_payments_staff_all ON public.customer_payments;
CREATE POLICY customer_payments_staff_all ON public.customer_payments FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
DROP POLICY IF EXISTS customer_payments_own_read ON public.customer_payments;
CREATE POLICY customer_payments_own_read ON public.customer_payments FOR SELECT TO authenticated
USING (customer_id IN (SELECT c.id FROM public.customers c WHERE c.profile_id = public.current_profile_id() AND c.organization_id = customer_payments.organization_id));
DROP POLICY IF EXISTS sales_quotes_staff_all ON public.sales_quotes;
CREATE POLICY sales_quotes_staff_all ON public.sales_quotes FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
DROP POLICY IF EXISTS sales_quotes_own_read ON public.sales_quotes;
CREATE POLICY sales_quotes_own_read ON public.sales_quotes FOR SELECT TO authenticated
USING (customer_id IN (SELECT c.id FROM public.customers c WHERE c.profile_id = public.current_profile_id() AND c.organization_id = sales_quotes.organization_id));
DROP POLICY IF EXISTS sales_quote_items_staff_all ON public.sales_quote_items;
CREATE POLICY sales_quote_items_staff_all ON public.sales_quote_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
DROP POLICY IF EXISTS sales_quote_items_own_read ON public.sales_quote_items;
CREATE POLICY sales_quote_items_own_read ON public.sales_quote_items FOR SELECT TO authenticated
USING (quote_id IN (SELECT q.id FROM public.sales_quotes q JOIN public.customers c ON c.id = q.customer_id WHERE c.profile_id = public.current_profile_id() AND q.organization_id = sales_quote_items.organization_id));
DROP POLICY IF EXISTS reorder_templates_staff_all ON public.reorder_templates;
CREATE POLICY reorder_templates_staff_all ON public.reorder_templates FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
DROP POLICY IF EXISTS reorder_templates_own_all ON public.reorder_templates;
CREATE POLICY reorder_templates_own_all ON public.reorder_templates FOR ALL TO authenticated
USING (customer_id IN (SELECT c.id FROM public.customers c WHERE c.profile_id = public.current_profile_id() AND c.organization_id = reorder_templates.organization_id))
WITH CHECK (customer_id IN (SELECT c.id FROM public.customers c WHERE c.profile_id = public.current_profile_id() AND c.organization_id = reorder_templates.organization_id));
DROP POLICY IF EXISTS reorder_template_items_staff_all ON public.reorder_template_items;
CREATE POLICY reorder_template_items_staff_all ON public.reorder_template_items FOR ALL TO authenticated USING (public.is_staff()) WITH CHECK (public.is_staff());
DROP POLICY IF EXISTS reorder_template_items_own_all ON public.reorder_template_items;
CREATE POLICY reorder_template_items_own_all ON public.reorder_template_items FOR ALL TO authenticated
USING (template_id IN (SELECT r.id FROM public.reorder_templates r WHERE r.customer_id IN (SELECT c.id FROM public.customers c WHERE c.profile_id = public.current_profile_id()) AND r.organization_id = reorder_template_items.organization_id))
WITH CHECK (template_id IN (SELECT r.id FROM public.reorder_templates r WHERE r.customer_id IN (SELECT c.id FROM public.customers c WHERE c.profile_id = public.current_profile_id()) AND r.organization_id = reorder_template_items.organization_id));
CREATE OR REPLACE FUNCTION public.request_sales_quote(p_lines jsonb, p_notes text DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid;
  v_org uuid;
  v_quote uuid;
  v_line jsonb;
  v_product public.products%ROWTYPE;
  v_qty numeric;
  v_count integer;
BEGIN
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines) <> 'array' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote lines must be an array'; END IF;
  v_count := pg_catalog.jsonb_array_length(p_lines);
  IF v_count < 1 OR v_count > 100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote must contain between 1 and 100 lines'; END IF;

  SELECT c.id, c.organization_id INTO v_customer, v_org
    FROM public.customers c
   WHERE c.profile_id = v_profile AND c.status = 'approved'
   ORDER BY c.created_at LIMIT 1;
  IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='approved customer account required'; END IF;

  INSERT INTO public.sales_quotes(organization_id, customer_id, quote_number, status, notes, created_by)
  VALUES (v_org, v_customer, 'Q-' || pg_catalog.to_char(pg_catalog.now(),'YYMMDD') || '-' || pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)), 'requested', pg_catalog.left(pg_catalog.btrim(coalesce(p_notes,'')),1000), v_profile)
  RETURNING id INTO v_quote;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    IF nullif(pg_catalog.btrim(v_line->>'product_id'),'') IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product_id required'; END IF;
    BEGIN
      v_qty := (v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid quantity';
    END;
    IF v_qty IS NULL OR v_qty <> pg_catalog.trunc(v_qty) OR v_qty < 1 OR v_qty > 10000 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quantity must be a positive integer not exceeding 10000'; END IF;
    SELECT p.* INTO v_product FROM public.products p WHERE p.id = (v_line->>'product_id')::uuid AND p.organization_id = v_org AND p.status = 'active';
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product unavailable'; END IF;
    INSERT INTO public.sales_quote_items(organization_id, quote_id, product_id, item_code, product_name_snapshot, unit_snapshot, requested_quantity)
    VALUES (v_org, v_quote, v_product.id, v_product.item_code, v_product.name, v_product.unit, v_qty);
  END LOOP;
  RETURN v_quote;
END;
$$;
REVOKE ALL ON FUNCTION public.request_sales_quote(jsonb, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.request_sales_quote(jsonb, text) TO authenticated;
CREATE OR REPLACE FUNCTION public.save_reorder_template(p_name text, p_lines jsonb, p_source_order_id uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_customer uuid;
  v_org uuid;
  v_template uuid;
  v_line jsonb;
  v_product public.products%ROWTYPE;
  v_qty numeric;
  v_name text := pg_catalog.btrim(coalesce(p_name,''));
  v_count integer;
BEGIN
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  IF length(v_name) < 2 OR length(v_name) > 100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='template name must be 2 to 100 characters'; END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines) <> 'array' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='template lines must be an array'; END IF;
  v_count := pg_catalog.jsonb_array_length(p_lines);
  IF v_count < 1 OR v_count > 100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='template must contain between 1 and 100 lines'; END IF;
  SELECT c.id,c.organization_id INTO v_customer,v_org FROM public.customers c WHERE c.profile_id=v_profile ORDER BY c.created_at LIMIT 1;
  IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account required'; END IF;
  IF p_source_order_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.orders o WHERE o.id=p_source_order_id AND o.customer_id=v_customer AND o.organization_id=v_org) THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='source order is not owned by this customer'; END IF;
  INSERT INTO public.reorder_templates(organization_id,customer_id,name,source_order_id) VALUES(v_org,v_customer,v_name,p_source_order_id) RETURNING id INTO v_template;
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_lines) LOOP
    IF nullif(pg_catalog.btrim(v_line->>'product_id'),'') IS NULL THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product_id required'; END IF;
    BEGIN v_qty := (v_line->>'quantity')::numeric; EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid quantity'; END;
    IF v_qty IS NULL OR v_qty <> pg_catalog.trunc(v_qty) OR v_qty < 1 OR v_qty > 10000 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quantity must be a positive integer not exceeding 10000'; END IF;
    SELECT p.* INTO v_product FROM public.products p WHERE p.id=(v_line->>'product_id')::uuid AND p.organization_id=v_org AND p.status='active';
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product unavailable'; END IF;
    INSERT INTO public.reorder_template_items(organization_id,template_id,product_id,item_code,product_name_snapshot,quantity)
    VALUES(v_org,v_template,v_product.id,v_product.item_code,v_product.name,v_qty);
  END LOOP;
  RETURN v_template;
END;
$$;
REVOKE ALL ON FUNCTION public.save_reorder_template(text,jsonb,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_reorder_template(text,jsonb,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.issue_invoice_for_confirmed_order()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_invoice uuid;
  v_subtotal numeric(15,2);
BEGIN
  IF NEW.status <> 'confirmed' OR OLD.status IS NOT DISTINCT FROM NEW.status THEN RETURN NEW; END IF;
  IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff confirmation required to issue invoice'; END IF;
  SELECT coalesce(sum(oi.line_total),0)::numeric(15,2) INTO v_subtotal
    FROM public.order_items oi WHERE oi.order_id=NEW.id;
  INSERT INTO public.customer_invoices(organization_id,customer_id,order_id,invoice_number,status,issued_at,currency,subtotal,tax_amount,total_amount)
  VALUES (NEW.organization_id, NEW.customer_id, NEW.id,
    'INV-' || pg_catalog.to_char(pg_catalog.now(),'YYMMDD') || '-' || pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
    'issued', pg_catalog.now(), 'YER', v_subtotal, 0, v_subtotal)
  ON CONFLICT (order_id) DO NOTHING
  RETURNING id INTO v_invoice;
  IF v_invoice IS NOT NULL THEN
    INSERT INTO public.customer_invoice_items(organization_id,invoice_id,product_id,item_code,description,unit,quantity,unit_price,line_total)
    SELECT NEW.organization_id, v_invoice, oi.product_id, oi.item_code, oi.product_name_snapshot,
           oi.unit_snapshot, oi.quantity, oi.unit_price_snapshot, oi.line_total
      FROM public.order_items oi WHERE oi.order_id=NEW.id;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS orders_issue_invoice_after_confirmation ON public.orders;
CREATE TRIGGER orders_issue_invoice_after_confirmation
AFTER UPDATE OF status ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.issue_invoice_for_confirmed_order();
CREATE OR REPLACE FUNCTION public.refresh_customer_invoice_payment_status()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_invoice_id uuid := COALESCE(NEW.invoice_id, OLD.invoice_id);
  v_total numeric(15,2);
  v_paid numeric(15,2);
BEGIN
  SELECT i.total_amount, coalesce(sum(p.amount),0) INTO v_total,v_paid
  FROM public.customer_invoices i LEFT JOIN public.customer_payments p ON p.invoice_id=i.id
  WHERE i.id=v_invoice_id GROUP BY i.id,i.total_amount;
  IF NOT FOUND THEN RETURN COALESCE(NEW,OLD); END IF;
  UPDATE public.customer_invoices SET status=CASE WHEN v_paid >= v_total THEN 'paid' WHEN v_paid > 0 THEN 'partially_paid' ELSE 'issued' END WHERE id=v_invoice_id AND status <> 'void';
  RETURN COALESCE(NEW,OLD);
END;
$$;
DROP TRIGGER IF EXISTS customer_payments_update_invoice_status ON public.customer_payments;
CREATE TRIGGER customer_payments_update_invoice_status
AFTER INSERT OR UPDATE OR DELETE ON public.customer_payments
FOR EACH ROW EXECUTE FUNCTION public.refresh_customer_invoice_payment_status();

-- SOURCE: 20261009020000_commerce_commands.sql
CREATE OR REPLACE FUNCTION public.ensure_profile(_full_name text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_uid uuid := auth.uid();
  v_email text := pg_catalog.lower(coalesce(auth.jwt() ->> 'email',''));
  v_pid uuid;
  v_org uuid;
  v_name text;
  v_roles text[];
BEGIN
  IF v_uid IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='not authenticated'; END IF;

  SELECT p.id INTO v_pid FROM public.profiles p WHERE p.auth_user_id=v_uid;
  IF v_pid IS NULL THEN
    -- A pre-provisioned profile retains its existing roles when its owner verifies the matching email.
    SELECT p.id INTO v_pid FROM public.profiles p
     WHERE pg_catalog.lower(coalesce(p.email,''))=v_email AND p.auth_user_id IS NULL
     ORDER BY p.created_at LIMIT 1 FOR UPDATE;
    IF v_pid IS NOT NULL THEN
      UPDATE public.profiles SET auth_user_id=v_uid,
        full_name=coalesce(nullif(pg_catalog.btrim(_full_name),''),full_name),
        updated_at=pg_catalog.now()
       WHERE id=v_pid;
    ELSE
      SELECT o.id INTO v_org FROM public.organizations o WHERE o.is_active ORDER BY o.created_at LIMIT 1;
      IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='no active organization is configured'; END IF;
      INSERT INTO public.profiles(auth_user_id,organization_id,full_name,email)
      VALUES(v_uid,v_org,coalesce(nullif(pg_catalog.btrim(_full_name),''),nullif(pg_catalog.split_part(v_email,'@',1),''),'مستخدم'),nullif(v_email,''))
      RETURNING id INTO v_pid;
      -- New self-service registrations are customers, never the first administrator by accident.
      INSERT INTO public.user_roles(profile_id,role) VALUES(v_pid,'customer') ON CONFLICT DO NOTHING;
    END IF;
  END IF;

  SELECT p.full_name INTO v_name FROM public.profiles p WHERE p.id=v_pid;
  SELECT array_agg(r.role ORDER BY r.role) INTO v_roles FROM public.user_roles r WHERE r.profile_id=v_pid;
  RETURN pg_catalog.jsonb_build_object('profile_id',v_pid,'full_name',v_name,'email',v_email,'roles',coalesce(v_roles,ARRAY[]::text[]));
END;
$$;
REVOKE ALL ON FUNCTION public.ensure_profile(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ensure_profile(text) TO authenticated;
CREATE OR REPLACE FUNCTION public.respond_to_sales_quote(
  p_quote_id uuid,
  p_prices jsonb,
  p_response_note text DEFAULT NULL,
  p_valid_until timestamptz DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_quote public.sales_quotes%ROWTYPE;
  v_line jsonb;
  v_item_id uuid;
  v_price numeric;
  v_count integer;
BEGIN
  IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff permission required'; END IF;
  SELECT q.* INTO v_quote FROM public.sales_quotes q WHERE q.id=p_quote_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='quote not found'; END IF;
  IF v_quote.status NOT IN ('requested','quoted') THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote is not open for pricing'; END IF;
  IF p_prices IS NULL OR pg_catalog.jsonb_typeof(p_prices)<>'array' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='prices must be an array'; END IF;
  v_count:=pg_catalog.jsonb_array_length(p_prices);
  IF v_count<1 OR v_count>100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid quote line count'; END IF;

  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_prices) LOOP
    BEGIN
      v_item_id := (v_line->>'item_id')::uuid;
      v_price := (v_line->>'unit_price')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid quote item or price';
    END;
    IF v_price IS NULL OR v_price::text IN ('NaN','Infinity','-Infinity') OR v_price<0 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote price must be a finite nonnegative amount';
    END IF;
    UPDATE public.sales_quote_items SET quoted_unit_price=v_price
     WHERE id=v_item_id AND quote_id=v_quote.id AND organization_id=v_quote.organization_id;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote item does not belong to this quote'; END IF;
  END LOOP;

  IF (SELECT count(*) FROM public.sales_quote_items i WHERE i.quote_id=v_quote.id AND i.organization_id=v_quote.organization_id)<>v_count
     OR EXISTS(SELECT 1 FROM public.sales_quote_items i WHERE i.quote_id=v_quote.id AND i.organization_id=v_quote.organization_id AND i.quoted_unit_price IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a price is required for every quote line';
  END IF;
  IF p_valid_until IS NOT NULL AND p_valid_until<pg_catalog.now() THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote validity must be in the future';
  END IF;
  UPDATE public.sales_quotes
     SET status='quoted', response_note=pg_catalog.left(pg_catalog.btrim(coalesce(p_response_note,'')),1000),
         responded_by=v_profile, quoted_at=pg_catalog.now(), valid_until=p_valid_until, updated_at=pg_catalog.now()
   WHERE id=v_quote.id;
END;
$$;
REVOKE ALL ON FUNCTION public.respond_to_sales_quote(uuid,jsonb,text,timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.respond_to_sales_quote(uuid,jsonb,text,timestamptz) TO authenticated;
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
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  SELECT c.id INTO v_customer FROM public.customers c WHERE c.profile_id=v_profile ORDER BY c.created_at LIMIT 1;
  IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account required'; END IF;
  UPDATE public.sales_quotes q
     SET status=CASE WHEN p_accept THEN 'accepted' ELSE 'rejected' END, updated_at=pg_catalog.now()
   WHERE q.id=p_quote_id AND q.customer_id=v_customer AND q.status='quoted';
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='quote is unavailable or no longer awaiting a response'; END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.customer_respond_to_quote(uuid,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.customer_respond_to_quote(uuid,boolean) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_customer_payment(
  p_invoice_id uuid,
  p_amount numeric,
  p_payment_method text,
  p_reference text DEFAULT NULL,
  p_notes text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_invoice public.customer_invoices%ROWTYPE;
  v_paid numeric(15,2);
  v_payment uuid;
  v_method text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_method,'')));
BEGIN
  IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff permission required to record payments'; END IF;
  IF p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity') OR p_amount<=0 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment amount must be finite and greater than zero'; END IF;
  IF v_method NOT IN ('cash','transfer','card','credit_adjustment','other') THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid payment method'; END IF;
  SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=p_invoice_id FOR UPDATE;
  IF NOT FOUND OR v_invoice.status='void' THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='active invoice not found'; END IF;
  SELECT coalesce(sum(p.amount),0) INTO v_paid FROM public.customer_payments p WHERE p.invoice_id=v_invoice.id;
  IF v_paid+p_amount>v_invoice.total_amount THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment exceeds invoice balance'; END IF;
  INSERT INTO public.customer_payments(organization_id,customer_id,invoice_id,amount,payment_method,reference,notes,paid_at,created_by)
  VALUES(v_invoice.organization_id,v_invoice.customer_id,v_invoice.id,round(p_amount,2),v_method,nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_reference,'')),200),''),nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_notes,'')),1000),''),pg_catalog.now(),v_profile)
  RETURNING id INTO v_payment;
  RETURN v_payment;
END;
$$;
REVOKE ALL ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) TO authenticated;
DROP POLICY IF EXISTS customer_payments_staff_all ON public.customer_payments;
DROP POLICY IF EXISTS customer_payments_staff_read ON public.customer_payments;
CREATE POLICY customer_payments_staff_read ON public.customer_payments FOR SELECT TO authenticated USING (public.is_staff());

-- SOURCE: 20261009030000_tenant_and_payment_hardening.sql
CREATE OR REPLACE FUNCTION public.current_profile_id()
RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT p.id FROM public.profiles p WHERE p.auth_user_id = auth.uid() LIMIT 1;
$$;
REVOKE ALL ON FUNCTION public.current_profile_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.current_profile_id() TO authenticated;
CREATE OR REPLACE FUNCTION public.is_staff()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.user_roles r
    WHERE r.profile_id = public.current_profile_id()
      AND r.role IN ('admin','manager','staff')
  );
$$;
REVOKE ALL ON FUNCTION public.is_staff() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_staff() TO authenticated;
DROP POLICY IF EXISTS customer_invoices_staff_all ON public.customer_invoices;
CREATE POLICY customer_invoices_staff_all ON public.customer_invoices FOR ALL TO authenticated
USING (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
WITH CHECK (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
DROP POLICY IF EXISTS customer_invoice_items_staff_all ON public.customer_invoice_items;
CREATE POLICY customer_invoice_items_staff_all ON public.customer_invoice_items FOR ALL TO authenticated
USING (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
WITH CHECK (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
DROP POLICY IF EXISTS customer_payments_staff_read ON public.customer_payments;
CREATE POLICY customer_payments_staff_read ON public.customer_payments FOR SELECT TO authenticated
USING (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
DROP POLICY IF EXISTS sales_quotes_staff_all ON public.sales_quotes;
CREATE POLICY sales_quotes_staff_all ON public.sales_quotes FOR ALL TO authenticated
USING (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
WITH CHECK (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
DROP POLICY IF EXISTS sales_quote_items_staff_all ON public.sales_quote_items;
CREATE POLICY sales_quote_items_staff_all ON public.sales_quote_items FOR ALL TO authenticated
USING (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
WITH CHECK (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
DROP POLICY IF EXISTS reorder_templates_staff_all ON public.reorder_templates;
CREATE POLICY reorder_templates_staff_all ON public.reorder_templates FOR ALL TO authenticated
USING (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
WITH CHECK (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
DROP POLICY IF EXISTS reorder_template_items_staff_all ON public.reorder_template_items;
CREATE POLICY reorder_template_items_staff_all ON public.reorder_template_items FOR ALL TO authenticated
USING (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
WITH CHECK (public.is_staff() AND organization_id = (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
CREATE OR REPLACE FUNCTION public.respond_to_sales_quote(
  p_quote_id uuid, p_prices jsonb, p_response_note text DEFAULT NULL, p_valid_until timestamptz DEFAULT NULL
) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_quote public.sales_quotes%ROWTYPE;
  v_line jsonb;
  v_item_id uuid;
  v_price numeric;
  v_count integer;
BEGIN
  IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff permission required'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile;
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff organization context required'; END IF;
  SELECT q.* INTO v_quote FROM public.sales_quotes q WHERE q.id=p_quote_id AND q.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='quote not found in this organization'; END IF;
  IF v_quote.status NOT IN ('requested','quoted') THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote is not open for pricing'; END IF;
  IF p_prices IS NULL OR pg_catalog.jsonb_typeof(p_prices)<>'array' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='prices must be an array'; END IF;
  v_count:=pg_catalog.jsonb_array_length(p_prices);
  IF v_count<1 OR v_count>100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid quote line count'; END IF;
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_prices) LOOP
    BEGIN v_item_id := (v_line->>'item_id')::uuid; v_price := (v_line->>'unit_price')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid quote item or price'; END;
    IF v_price IS NULL OR v_price::text IN ('NaN','Infinity','-Infinity') OR v_price<0 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote price must be finite and nonnegative'; END IF;
    UPDATE public.sales_quote_items SET quoted_unit_price=v_price
     WHERE id=v_item_id AND quote_id=v_quote.id AND organization_id=v_org;
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote item does not belong to this quote'; END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.sales_quote_items i WHERE i.quote_id=v_quote.id AND i.organization_id=v_org)<>v_count
     OR EXISTS(SELECT 1 FROM public.sales_quote_items i WHERE i.quote_id=v_quote.id AND i.organization_id=v_org AND i.quoted_unit_price IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='a price is required for every quote line';
  END IF;
  IF p_valid_until IS NOT NULL AND p_valid_until<pg_catalog.now() THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote validity must be in the future'; END IF;
  UPDATE public.sales_quotes SET status='quoted',response_note=pg_catalog.left(pg_catalog.btrim(coalesce(p_response_note,'')),1000),
    responded_by=v_profile,quoted_at=pg_catalog.now(),valid_until=p_valid_until,updated_at=pg_catalog.now() WHERE id=v_quote.id;
END;
$$;
REVOKE ALL ON FUNCTION public.respond_to_sales_quote(uuid,jsonb,text,timestamptz) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.respond_to_sales_quote(uuid,jsonb,text,timestamptz) TO authenticated;
CREATE OR REPLACE FUNCTION public.record_customer_payment(
  p_invoice_id uuid,p_amount numeric,p_payment_method text,p_reference text DEFAULT NULL,p_notes text DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_invoice public.customer_invoices%ROWTYPE;
  v_paid numeric(15,2);
  v_payment uuid;
  v_method text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_method,'')));
BEGIN
  IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff permission required to record payments'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile;
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff organization context required'; END IF;
  IF p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity') OR p_amount<=0 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment amount must be finite and greater than zero'; END IF;
  IF v_method NOT IN ('cash','transfer','card','credit_adjustment','other') THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid payment method'; END IF;
  SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=p_invoice_id AND i.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_invoice.status='void' THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='active invoice not found in this organization'; END IF;
  SELECT coalesce(sum(p.amount),0) INTO v_paid FROM public.customer_payments p WHERE p.invoice_id=v_invoice.id;
  IF v_paid+round(p_amount,2)>v_invoice.total_amount THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment exceeds invoice balance'; END IF;
  INSERT INTO public.customer_payments(organization_id,customer_id,invoice_id,amount,payment_method,reference,notes,paid_at,created_by)
  VALUES(v_invoice.organization_id,v_invoice.customer_id,v_invoice.id,round(p_amount,2),v_method,
    nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_reference,'')),200),''),
    nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_notes,'')),1000),''),pg_catalog.now(),v_profile)
  RETURNING id INTO v_payment;
  RETURN v_payment;
END;
$$;
REVOKE ALL ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.issue_invoice_for_confirmed_order()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_invoice uuid;
  v_subtotal numeric(15,2);
  v_org uuid;
BEGIN
  IF NEW.status <> 'confirmed' OR OLD.status IS NOT DISTINCT FROM NEW.status THEN RETURN NEW; END IF;
  IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff confirmation required to issue invoice'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=public.current_profile_id();
  IF v_org IS NULL OR v_org<>NEW.organization_id THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='order belongs to a different organization'; END IF;
  SELECT coalesce(sum(oi.line_total),0)::numeric(15,2) INTO v_subtotal FROM public.order_items oi WHERE oi.order_id=NEW.id;
  INSERT INTO public.customer_invoices(organization_id,customer_id,order_id,invoice_number,status,issued_at,currency,subtotal,tax_amount,total_amount)
  VALUES(NEW.organization_id,NEW.customer_id,NEW.id,
    'INV-' || pg_catalog.to_char(pg_catalog.now(),'YYMMDD') || '-' || pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
    'issued',pg_catalog.now(),'YER',v_subtotal,0,v_subtotal)
  ON CONFLICT(order_id) DO NOTHING RETURNING id INTO v_invoice;
  IF v_invoice IS NOT NULL THEN
    INSERT INTO public.customer_invoice_items(organization_id,invoice_id,product_id,item_code,description,unit,quantity,unit_price,line_total)
    SELECT NEW.organization_id,v_invoice,oi.product_id,oi.item_code,oi.product_name_snapshot,oi.unit_snapshot,oi.quantity,oi.unit_price_snapshot,oi.line_total
      FROM public.order_items oi WHERE oi.order_id=NEW.id;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.issue_invoice_for_confirmed_order() FROM PUBLIC, anon;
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
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile;
  IF v_org IS NULL OR NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active organization context required';
  END IF;
  IF p_lines IS NULL OR pg_catalog.jsonb_typeof(p_lines)<>'array' THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote lines must be an array'; END IF;
  v_count:=pg_catalog.jsonb_array_length(p_lines);
  IF v_count<1 OR v_count>100 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote must contain between 1 and 100 lines'; END IF;
  SELECT c.id INTO v_customer FROM public.customers c
   WHERE c.profile_id=v_profile AND c.organization_id=v_org AND c.status='approved'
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
REVOKE ALL ON FUNCTION public.request_sales_quote(jsonb,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.request_sales_quote(jsonb,text) TO authenticated;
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
   WHERE c.profile_id=v_profile AND c.organization_id=v_org ORDER BY c.created_at LIMIT 1;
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
REVOKE ALL ON FUNCTION public.save_reorder_template(text,jsonb,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.save_reorder_template(text,jsonb,uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.customer_respond_to_quote(p_quote_id uuid,p_accept boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer uuid;
  v_quote public.sales_quotes%ROWTYPE;
BEGIN
  IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='sign in required'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile;
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer organization context required'; END IF;
  SELECT c.id INTO v_customer FROM public.customers c
   WHERE c.profile_id=v_profile AND c.organization_id=v_org ORDER BY c.created_at LIMIT 1;
  IF v_customer IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account required'; END IF;
  SELECT q.* INTO v_quote FROM public.sales_quotes q
   WHERE q.id=p_quote_id AND q.customer_id=v_customer AND q.organization_id=v_org AND q.status='quoted'
   FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='quote is unavailable or no longer awaiting a response'; END IF;
  IF v_quote.valid_until IS NOT NULL AND v_quote.valid_until<=pg_catalog.now() THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quote has expired';
  END IF;
  UPDATE public.sales_quotes SET status=CASE WHEN p_accept THEN 'accepted' ELSE 'rejected' END,updated_at=pg_catalog.now()
   WHERE id=v_quote.id AND organization_id=v_org;
END;
$$;
REVOKE ALL ON FUNCTION public.customer_respond_to_quote(uuid,boolean) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.customer_respond_to_quote(uuid,boolean) TO authenticated;
DROP POLICY IF EXISTS customer_invoice_items_own_read ON public.customer_invoice_items;
CREATE POLICY customer_invoice_items_own_read ON public.customer_invoice_items FOR SELECT TO authenticated
USING (invoice_id IN (
  SELECT i.id FROM public.customer_invoices i JOIN public.customers c ON c.id=i.customer_id
  WHERE c.profile_id=public.current_profile_id()
    AND c.organization_id=customer_invoice_items.organization_id
    AND i.organization_id=customer_invoice_items.organization_id
));
DROP POLICY IF EXISTS sales_quote_items_own_read ON public.sales_quote_items;
CREATE POLICY sales_quote_items_own_read ON public.sales_quote_items FOR SELECT TO authenticated
USING (quote_id IN (
  SELECT q.id FROM public.sales_quotes q JOIN public.customers c ON c.id=q.customer_id
  WHERE c.profile_id=public.current_profile_id()
    AND c.organization_id=sales_quote_items.organization_id
    AND q.organization_id=sales_quote_items.organization_id
));
DROP POLICY IF EXISTS reorder_template_items_own_all ON public.reorder_template_items;
CREATE POLICY reorder_template_items_own_all ON public.reorder_template_items FOR ALL TO authenticated
USING (template_id IN (
  SELECT r.id FROM public.reorder_templates r JOIN public.customers c ON c.id=r.customer_id
  WHERE c.profile_id=public.current_profile_id()
    AND c.organization_id=reorder_template_items.organization_id
    AND r.organization_id=reorder_template_items.organization_id
))
WITH CHECK (
  template_id IN (
    SELECT r.id FROM public.reorder_templates r JOIN public.customers c ON c.id=r.customer_id
    WHERE c.profile_id=public.current_profile_id()
      AND c.organization_id=reorder_template_items.organization_id
      AND r.organization_id=reorder_template_items.organization_id
  )
  AND (product_id IS NULL OR EXISTS (
    SELECT 1 FROM public.products p WHERE p.id=reorder_template_items.product_id
      AND p.organization_id=reorder_template_items.organization_id
  ))
);

-- SOURCE: 20261009040000_checkout_integrity.sql
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS payment_terms text NOT NULL DEFAULT 'cash_on_delivery',
  ADD COLUMN IF NOT EXISTS business_name_snapshot text,
  ADD COLUMN IF NOT EXISTS contact_name_snapshot text,
  ADD COLUMN IF NOT EXISTS phone_snapshot text,
  ADD COLUMN IF NOT EXISTS idempotency_payload_hash text;
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid='public.orders'::regclass AND conname='orders_payment_terms_check'
  ) THEN
    ALTER TABLE public.orders ADD CONSTRAINT orders_payment_terms_check
      CHECK (payment_terms IN ('cash_on_delivery','credit'));
  END IF;
END $$;
CREATE UNIQUE INDEX IF NOT EXISTS orders_creator_idempotency_uidx
  ON public.orders(organization_id, created_by, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
CREATE OR REPLACE FUNCTION public.customer_product_unit_price(
  p_product_id uuid,
  p_organization_id uuid,
  p_tier text,
  p_quantity numeric
)
RETURNS numeric(15,2)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_base_price numeric(15,2);
  v_price numeric(15,2);
BEGIN
  IF p_quantity IS NULL OR p_quantity<=0 OR p_quantity>10000
     OR p_quantity::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid pricing quantity';
  END IF;
  SELECT p.base_price INTO v_base_price
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=p_organization_id AND p.status='active';
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product unavailable in this organization'; END IF;

  SELECT pp.price INTO v_price
    FROM public.product_prices pp
   WHERE pp.product_id=p_product_id AND pp.tier=coalesce(nullif(p_tier,''),'retail')
     AND pp.is_active AND pp.min_quantity<=p_quantity
   ORDER BY pp.min_quantity DESC
   LIMIT 1;
  IF NOT FOUND AND coalesce(nullif(p_tier,''),'retail')<>'retail' THEN
    SELECT pp.price INTO v_price
      FROM public.product_prices pp
     WHERE pp.product_id=p_product_id AND pp.tier='retail'
       AND pp.is_active AND pp.min_quantity<=p_quantity
     ORDER BY pp.min_quantity DESC
     LIMIT 1;
  END IF;
  IF NOT FOUND THEN v_price:=v_base_price; END IF;
  IF v_price IS NULL OR v_price<0 OR v_price::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid configured product price';
  END IF;
  RETURN pg_catalog.round(v_price,2);
END;
$$;
REVOKE ALL ON FUNCTION public.customer_product_unit_price(uuid,uuid,text,numeric) FROM PUBLIC,anon,authenticated;
DROP FUNCTION IF EXISTS public.place_order(jsonb,text,text,text,text);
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
   WHERE c.profile_id=v_profile AND c.organization_id=v_org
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
REVOKE ALL ON FUNCTION public.place_order(jsonb,text,text,text,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.place_order(jsonb,text,text,text,text,text,text) TO authenticated;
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
   WHERE c.profile_id=v_profile AND c.organization_id=v_org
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
REVOKE ALL ON FUNCTION public.preview_order_pricing(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.preview_order_pricing(jsonb) TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_order_confirmation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_line record;
  v_balance record;
  v_remaining numeric(15,3);
  v_take numeric(15,3);
  v_after numeric(15,3);
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;

  IF NEW.status='confirmed' AND OLD.status NOT IN ('confirmed','processing','shipped','delivered') THEN
    IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='اعتماد الطلب يتطلب صلاحية موظف'; END IF;
    SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile AND p.is_active;
    IF v_org IS NULL OR v_org<>NEW.organization_id THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='لا يمكنك اعتماد طلب تابع لمؤسسة أخرى';
    END IF;

    SELECT c.* INTO v_customer FROM public.customers c
     WHERE c.id=NEW.customer_id AND c.organization_id=NEW.organization_id
     FOR UPDATE;
    IF NOT FOUND OR v_customer.status<>'approved' THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='يجب اعتماد حساب العميل قبل تأكيد الطلب';
    END IF;

    IF NEW.payment_terms='credit' THEN
      IF coalesce(v_customer.credit_limit,0)<=0
         OR coalesce(v_customer.current_balance,0)+NEW.total_amount>v_customer.credit_limit THEN
        RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تجاوز الطلب حد الائتمان المتاح؛ لا يمكن اعتماد الطلب';
      END IF;
    END IF;

    FOR v_line IN
      SELECT oi.product_id,sum(oi.quantity)::numeric(15,3) AS quantity
        FROM public.order_items oi
       WHERE oi.order_id=NEW.id AND oi.product_id IS NOT NULL
       GROUP BY oi.product_id ORDER BY oi.product_id
    LOOP
      v_remaining:=v_line.quantity;
      FOR v_balance IN
        SELECT ib.id,ib.product_id,ib.warehouse_id,ib.quantity_available
          FROM public.inventory_balances ib
          JOIN public.warehouses w ON w.id=ib.warehouse_id
         WHERE ib.product_id=v_line.product_id
           AND w.organization_id=NEW.organization_id AND w.is_active
           AND ib.quantity_available>0
         ORDER BY ib.quantity_available DESC,ib.warehouse_id
         FOR UPDATE OF ib
      LOOP
        EXIT WHEN v_remaining<=0;
        v_take:=least(v_remaining,v_balance.quantity_available);
        UPDATE public.inventory_balances
           SET quantity_reserved=quantity_reserved+v_take,
               last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
         WHERE id=v_balance.id
         RETURNING quantity_available INTO v_after;
        INSERT INTO public.inventory_movements(
          product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
        )
        VALUES(v_line.product_id,v_balance.warehouse_id,'reserve',v_take,v_after,'order',NEW.id,
          'حجز المخزون عند اعتماد الطلب',v_profile);
        v_remaining:=v_remaining-v_take;
      END LOOP;
      IF v_remaining>0 THEN
        RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='المخزون المتاح لا يكفي لتأكيد الطلب؛ تم إلغاء التغييرات بالكامل';
      END IF;
    END LOOP;
  END IF;

  IF NEW.status='delivered' AND OLD.status NOT IN ('confirmed','processing','shipped','delivered') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن تسليم طلب قبل اعتماده وتجهيزه';
  END IF;

  IF NEW.status='cancelled' AND OLD.status='delivered' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='لا يمكن إلغاء طلب تم تسليمه؛ استخدم إجراء مرتجع موثق';
  END IF;

  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_order_confirmation() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS orders_guard_confirmation_before_status_update ON public.orders;
CREATE TRIGGER orders_guard_confirmation_before_status_update
BEFORE UPDATE OF status ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.guard_order_confirmation();
CREATE OR REPLACE FUNCTION public.finalize_order_inventory()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_move record;
  v_after numeric(15,3);
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;

  IF NEW.status='delivered' AND OLD.status IN ('confirmed','processing','shipped') THEN
    FOR v_move IN
      SELECT im.product_id,im.warehouse_id,sum(im.quantity)::numeric(15,3) AS quantity
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
       GROUP BY im.product_id,im.warehouse_id
       ORDER BY im.product_id,im.warehouse_id
    LOOP
      UPDATE public.inventory_balances
         SET quantity_on_hand=quantity_on_hand-v_move.quantity,
             quantity_reserved=quantity_reserved-v_move.quantity,
             last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
       WHERE product_id=v_move.product_id AND warehouse_id=v_move.warehouse_id
         AND quantity_on_hand>=v_move.quantity AND quantity_reserved>=v_move.quantity
       RETURNING quantity_available INTO v_after;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تعذر تسوية مخزون الطلب؛ لم يتم إكمال التسليم'; END IF;
      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
      )
      VALUES(v_move.product_id,v_move.warehouse_id,'sale',-v_move.quantity,v_after,'order',NEW.id,
        'خصم المخزون عند التسليم',v_profile);
    END LOOP;
  ELSIF NEW.status='cancelled' AND OLD.status IN ('confirmed','processing','shipped') THEN
    FOR v_move IN
      SELECT im.product_id,im.warehouse_id,sum(im.quantity)::numeric(15,3) AS quantity
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
       GROUP BY im.product_id,im.warehouse_id
       ORDER BY im.product_id,im.warehouse_id
    LOOP
      UPDATE public.inventory_balances
         SET quantity_reserved=quantity_reserved-v_move.quantity,
             last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
       WHERE product_id=v_move.product_id AND warehouse_id=v_move.warehouse_id
         AND quantity_reserved>=v_move.quantity
       RETURNING quantity_available INTO v_after;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تعذر تحرير حجز المخزون؛ لم يتم إكمال الإلغاء'; END IF;
      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
      )
      VALUES(v_move.product_id,v_move.warehouse_id,'release_reservation',v_move.quantity,v_after,'order',NEW.id,
        'تحرير حجز المخزون عند إلغاء الطلب',v_profile);
    END LOOP;
  END IF;

  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS orders_finalize_inventory_after_status_update ON public.orders;
CREATE TRIGGER orders_finalize_inventory_after_status_update
AFTER UPDATE OF status ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.finalize_order_inventory();
CREATE OR REPLACE FUNCTION public.issue_invoice_for_confirmed_order()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice uuid;
  v_subtotal numeric(15,2);
  v_currency text;
  v_org uuid;
BEGIN
  IF NEW.status<>'confirmed' OR OLD.status IS NOT DISTINCT FROM NEW.status THEN RETURN NEW; END IF;
  IF NOT public.is_staff() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff confirmation required to issue invoice'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=public.current_profile_id() AND p.is_active;
  IF v_org IS NULL OR v_org<>NEW.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='order belongs to a different organization';
  END IF;
  SELECT coalesce(sum(oi.line_total),0)::numeric(15,2) INTO v_subtotal
    FROM public.order_items oi WHERE oi.order_id=NEW.id;
  SELECT o.currency INTO v_currency FROM public.organizations o WHERE o.id=NEW.organization_id;
  INSERT INTO public.customer_invoices(
    organization_id,customer_id,order_id,invoice_number,status,issued_at,currency,subtotal,tax_amount,total_amount
  )
  VALUES(
    NEW.organization_id,NEW.customer_id,NEW.id,
    'INV-'||pg_catalog.to_char(pg_catalog.now(),'YYMMDD')||'-'||
       pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8)),
    'issued',pg_catalog.now(),coalesce(v_currency,'YER'),v_subtotal,0,v_subtotal
  )
  ON CONFLICT(order_id) DO NOTHING
  RETURNING id INTO v_invoice;

  IF v_invoice IS NOT NULL THEN
    INSERT INTO public.customer_invoice_items(
      organization_id,invoice_id,product_id,item_code,description,unit,quantity,unit_price,line_total
    )
    SELECT NEW.organization_id,v_invoice,oi.product_id,oi.item_code,oi.product_name_snapshot,
           oi.unit_snapshot,oi.quantity,oi.unit_price_snapshot,oi.line_total
      FROM public.order_items oi WHERE oi.order_id=NEW.id;

    UPDATE public.customers
       SET current_balance=coalesce(current_balance,0)+v_subtotal,updated_at=pg_catalog.now()
     WHERE id=NEW.customer_id AND organization_id=NEW.organization_id;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.issue_invoice_for_confirmed_order() FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.refresh_customer_invoice_payment_status() FROM PUBLIC,anon,authenticated;
CREATE OR REPLACE FUNCTION public.apply_customer_payment_balance_delta()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP='INSERT' THEN
    UPDATE public.customers SET current_balance=coalesce(current_balance,0)-NEW.amount,updated_at=pg_catalog.now()
     WHERE id=NEW.customer_id AND organization_id=NEW.organization_id;
    RETURN NEW;
  ELSIF TG_OP='UPDATE' THEN
    UPDATE public.customers SET current_balance=coalesce(current_balance,0)+OLD.amount-NEW.amount,updated_at=pg_catalog.now()
     WHERE id=NEW.customer_id AND organization_id=NEW.organization_id;
    RETURN NEW;
  ELSE
    UPDATE public.customers SET current_balance=coalesce(current_balance,0)+OLD.amount,updated_at=pg_catalog.now()
     WHERE id=OLD.customer_id AND organization_id=OLD.organization_id;
    RETURN OLD;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION public.apply_customer_payment_balance_delta() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS customer_payments_account_balance_delta ON public.customer_payments;
CREATE TRIGGER customer_payments_account_balance_delta
AFTER INSERT OR UPDATE OR DELETE ON public.customer_payments
FOR EACH ROW EXECUTE FUNCTION public.apply_customer_payment_balance_delta();

-- SOURCE: 20261009050000_order_transition_integrity.sql
CREATE OR REPLACE FUNCTION public.reserve_order_inventory(p_order_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_order public.orders%ROWTYPE;
  v_actor uuid := public.current_profile_id();
  v_line record;
  v_balance record;
  v_remaining numeric(15,3);
  v_take numeric(15,3);
  v_after numeric(15,3);
BEGIN
  SELECT o.* INTO v_order FROM public.orders o WHERE o.id=p_order_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='order not found'; END IF;

  IF EXISTS (
    SELECT 1 FROM public.inventory_movements im
     WHERE im.reference_type='order' AND im.reference_id=v_order.id AND im.movement_type='reserve'
  ) THEN RETURN; END IF;

  IF NOT EXISTS (SELECT 1 FROM public.order_items oi WHERE oi.order_id=v_order.id) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='cannot confirm an order without item rows';
  END IF;
  IF EXISTS (SELECT 1 FROM public.order_items oi WHERE oi.order_id=v_order.id AND oi.product_id IS NULL) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='an order line no longer maps to a product; resolve it before confirmation';
  END IF;

  FOR v_line IN
    SELECT oi.product_id,sum(oi.quantity)::numeric(15,3) AS quantity
      FROM public.order_items oi
     WHERE oi.order_id=v_order.id
     GROUP BY oi.product_id
     ORDER BY oi.product_id
  LOOP
    v_remaining:=v_line.quantity;
    FOR v_balance IN
      SELECT ib.id,ib.product_id,ib.warehouse_id,ib.quantity_available
        FROM public.inventory_balances ib
        JOIN public.warehouses w ON w.id=ib.warehouse_id
       WHERE ib.product_id=v_line.product_id
         AND w.organization_id=v_order.organization_id AND w.is_active
         AND ib.quantity_available>0
       ORDER BY ib.quantity_available DESC,ib.warehouse_id
       FOR UPDATE OF ib
    LOOP
      EXIT WHEN v_remaining<=0;
      v_take:=least(v_remaining,v_balance.quantity_available);
      UPDATE public.inventory_balances
         SET quantity_reserved=quantity_reserved+v_take,
             last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
       WHERE id=v_balance.id
       RETURNING quantity_available INTO v_after;
      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
      )
      VALUES(v_line.product_id,v_balance.warehouse_id,'reserve',v_take,v_after,'order',v_order.id,
        'حجز المخزون عند اعتماد الطلب',v_actor);
      v_remaining:=v_remaining-v_take;
    END LOOP;
    IF v_remaining>0 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='insufficient available inventory to confirm order; all reservation changes were rolled back';
    END IF;
  END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION public.reserve_order_inventory(uuid) FROM PUBLIC,anon,authenticated;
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

  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_actor AND p.is_active;
  IF NOT public.is_staff() OR v_org IS NULL OR v_org<>NEW.organization_id THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff from the order organization is required to change order status';
  END IF;

  IF NEW.status='confirmed' THEN
    IF OLD.status NOT IN ('pending','draft') THEN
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
CREATE OR REPLACE FUNCTION public.finalize_order_inventory()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_move record;
  v_after numeric(15,3);
BEGIN
  IF NEW.status IS NOT DISTINCT FROM OLD.status THEN RETURN NEW; END IF;

  IF NEW.status IN ('shipped','delivered')
     AND OLD.status IN ('confirmed','processing','shipped')
     AND NOT EXISTS (
       SELECT 1 FROM public.inventory_movements im
        WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='sale'
     ) THEN
    -- Treat shipment as the stock-issue point. Older orders that move directly to
    -- delivered are also reconciled here exactly once.
    FOR v_move IN
      SELECT im.product_id,im.warehouse_id,sum(im.quantity)::numeric(15,3) AS quantity
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
       GROUP BY im.product_id,im.warehouse_id
       ORDER BY im.product_id,im.warehouse_id
    LOOP
      UPDATE public.inventory_balances
         SET quantity_on_hand=quantity_on_hand-v_move.quantity,
             quantity_reserved=quantity_reserved-v_move.quantity,
             last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
       WHERE product_id=v_move.product_id AND warehouse_id=v_move.warehouse_id
         AND quantity_on_hand>=v_move.quantity AND quantity_reserved>=v_move.quantity
       RETURNING quantity_available INTO v_after;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock settlement failed; delivery was rolled back'; END IF;
      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
      )
      VALUES(v_move.product_id,v_move.warehouse_id,'sale',-v_move.quantity,v_after,'order',NEW.id,
        'خصم المخزون عند التسليم',v_actor);
    END LOOP;

  ELSIF NEW.status='cancelled' AND OLD.status IN ('confirmed','processing') THEN
    FOR v_move IN
      SELECT im.product_id,im.warehouse_id,sum(im.quantity)::numeric(15,3) AS quantity
        FROM public.inventory_movements im
       WHERE im.reference_type='order' AND im.reference_id=NEW.id AND im.movement_type='reserve'
       GROUP BY im.product_id,im.warehouse_id
       ORDER BY im.product_id,im.warehouse_id
    LOOP
      UPDATE public.inventory_balances
         SET quantity_reserved=quantity_reserved-v_move.quantity,
             last_movement_at=pg_catalog.now(),updated_at=pg_catalog.now()
       WHERE product_id=v_move.product_id AND warehouse_id=v_move.warehouse_id
         AND quantity_reserved>=v_move.quantity
       RETURNING quantity_available INTO v_after;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='stock reservation release failed; cancellation was rolled back'; END IF;
      INSERT INTO public.inventory_movements(
        product_id,warehouse_id,movement_type,quantity,balance_after,reference_type,reference_id,reason,created_by
      )
      VALUES(v_move.product_id,v_move.warehouse_id,'release_reservation',v_move.quantity,v_after,'order',NEW.id,
        'تحرير حجز المخزون عند إلغاء الطلب',v_actor);
    END LOOP;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.finalize_order_inventory() FROM PUBLIC,anon;
DROP TRIGGER IF EXISTS orders_finalize_inventory_after_status_update ON public.orders;
CREATE TRIGGER orders_finalize_inventory_after_status_update
AFTER UPDATE OF status ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.finalize_order_inventory();
CREATE OR REPLACE FUNCTION public.log_order_status_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status THEN
    INSERT INTO public.order_status_history(order_id,from_status,to_status,changed_by,notes)
    VALUES(NEW.id,OLD.status,NEW.status,public.current_profile_id(),
      'Order status changed from '||coalesce(OLD.status,'(none)')||' to '||NEW.status);
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.log_order_status_change() FROM PUBLIC,anon;
DROP TRIGGER IF EXISTS orders_log_status_after_update ON public.orders;
CREATE TRIGGER orders_log_status_after_update
AFTER UPDATE OF status ON public.orders
FOR EACH ROW EXECUTE FUNCTION public.log_order_status_change();

-- SOURCE: 20261009060000_quantity_break_pricing.sql
ALTER TABLE public.product_prices
  DROP CONSTRAINT IF EXISTS product_prices_product_id_tier_key;
CREATE UNIQUE INDEX IF NOT EXISTS product_prices_product_tier_min_quantity_uidx
  ON public.product_prices(product_id,tier,min_quantity);
CREATE INDEX IF NOT EXISTS product_prices_checkout_lookup_idx
  ON public.product_prices(product_id,tier,min_quantity DESC)
  WHERE is_active;

-- SOURCE: 20261009070000_platform_spec_foundations.sql
CREATE TABLE IF NOT EXISTS public.import_profiles (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  profile_name text NOT NULL,
  report_type text NOT NULL,
  source text NOT NULL DEFAULT 'manual',
  version integer NOT NULL DEFAULT 1 CHECK (version > 0),
  required_columns jsonb NOT NULL DEFAULT '["item_code"]'::jsonb CHECK (jsonb_typeof(required_columns)='array'),
  optional_columns jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(optional_columns)='array'),
  ignored_columns jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(ignored_columns)='array'),
  synonyms jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(synonyms)='object'),
  transformation_rules jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(transformation_rules)='array'),
  validation_rules jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(validation_rules)='array'),
  matching_key text NOT NULL DEFAULT 'item_code',
  merge_strategy text NOT NULL DEFAULT 'manual_review'
    CHECK (merge_strategy IN ('auto_accept','existing_wins','incoming_wins','manual_review','reject_row')),
  date_rules jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (jsonb_typeof(date_rules)='object'),
  is_full_dataset boolean NOT NULL DEFAULT false,
  status text NOT NULL DEFAULT 'draft' CHECK (status IN ('draft','active','archived')),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  published_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, profile_name, version)
);
GRANT ALL ON TABLE public."import_profiles" TO service_role;
CREATE TABLE IF NOT EXISTS public.central_synonym_dictionary (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  profile_id uuid REFERENCES public.import_profiles(id) ON DELETE CASCADE,
  source_header text NOT NULL,
  normalized_header text NOT NULL,
  canonical_field text NOT NULL,
  locale text NOT NULL DEFAULT 'ar',
  normalization_version integer NOT NULL DEFAULT 1 CHECK (normalization_version > 0),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."central_synonym_dictionary" TO service_role;
CREATE UNIQUE INDEX IF NOT EXISTS central_synonym_dictionary_unique_idx
  ON public.central_synonym_dictionary(organization_id, coalesce(profile_id,'00000000-0000-0000-0000-000000000000'::uuid), normalized_header, locale);
CREATE INDEX IF NOT EXISTS central_synonym_dictionary_lookup_idx
  ON public.central_synonym_dictionary(organization_id, normalized_header);
CREATE TABLE IF NOT EXISTS public.import_upload_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  import_job_id uuid REFERENCES public.import_jobs(id) ON DELETE SET NULL,
  profile_id uuid REFERENCES public.import_profiles(id) ON DELETE SET NULL,
  profile_version integer,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  file_name text NOT NULL,
  file_type text NOT NULL,
  file_size bigint NOT NULL CHECK (file_size BETWEEN 1 AND 104857600),
  file_hash text NOT NULL CHECK (file_hash ~ '^[0-9a-f]{64}$'),
  period_key text,
  chunk_size_bytes integer NOT NULL DEFAULT 4194304 CHECK (chunk_size_bytes BETWEEN 2097152 AND 5242880),
  total_chunks integer NOT NULL DEFAULT 0 CHECK (total_chunks >= 0),
  verified_chunks integer NOT NULL DEFAULT 0 CHECK (verified_chunks >= 0),
  status text NOT NULL DEFAULT 'created' CHECK (status IN ('created','uploading','uploaded','processing','completed','failed','cancelled','expired')),
  extraction_status text NOT NULL DEFAULT 'pending',
  retention_expires_at timestamptz NOT NULL DEFAULT (now() + interval '30 days'),
  purge_status text NOT NULL DEFAULT 'not_required' CHECK (purge_status IN ('not_required','pending','completed','failed')),
  purged_at timestamptz,
  raw_file_retained boolean NOT NULL DEFAULT false CHECK (raw_file_retained=false),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (verified_chunks <= total_chunks)
);
GRANT ALL ON TABLE public."import_upload_sessions" TO service_role;
CREATE INDEX IF NOT EXISTS import_upload_sessions_duplicate_lookup_idx
  ON public.import_upload_sessions(organization_id, profile_id, file_hash, period_key, created_at DESC);
CREATE INDEX IF NOT EXISTS import_upload_sessions_retention_idx
  ON public.import_upload_sessions(retention_expires_at, purge_status);
CREATE TABLE IF NOT EXISTS public.import_upload_chunks (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES public.import_upload_sessions(id) ON DELETE CASCADE,
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  chunk_number integer NOT NULL CHECK (chunk_number >= 0),
  byte_offset bigint NOT NULL CHECK (byte_offset >= 0),
  byte_size integer NOT NULL CHECK (byte_size > 0 AND byte_size <= 5242880),
  chunk_hash text NOT NULL CHECK (chunk_hash ~ '^[0-9a-f]{64}$'),
  verified_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (session_id, chunk_number)
);
GRANT ALL ON TABLE public."import_upload_chunks" TO service_role;
CREATE INDEX IF NOT EXISTS import_upload_chunks_session_idx
  ON public.import_upload_chunks(session_id, chunk_number);
ALTER TABLE public.import_jobs
  ADD COLUMN IF NOT EXISTS profile_id uuid REFERENCES public.import_profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS profile_version integer,
  ADD COLUMN IF NOT EXISTS period_key text,
  ADD COLUMN IF NOT EXISTS source_system text NOT NULL DEFAULT 'manual',
  ADD COLUMN IF NOT EXISTS upload_session_id uuid REFERENCES public.import_upload_sessions(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS quality_breakdown jsonb NOT NULL DEFAULT '{}'::jsonb,
  ADD COLUMN IF NOT EXISTS review_required boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS merge_strategy text NOT NULL DEFAULT 'manual_review',
  ADD COLUMN IF NOT EXISTS retention_expires_at timestamptz,
  ADD COLUMN IF NOT EXISTS purge_status text NOT NULL DEFAULT 'not_required',
  ADD COLUMN IF NOT EXISTS raw_file_retained boolean NOT NULL DEFAULT false;
CREATE INDEX IF NOT EXISTS import_jobs_org_created_idx
  ON public.import_jobs(organization_id, created_at DESC);
CREATE INDEX IF NOT EXISTS import_jobs_profile_hash_period_idx
  ON public.import_jobs(organization_id, profile_id, file_hash, period_key)
  WHERE file_hash IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS import_job_rows_job_row_uidx
  ON public.import_job_rows(import_job_id, row_number);
CREATE TABLE IF NOT EXISTS public.onyx_snapshots (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  source_import_job_id uuid NOT NULL REFERENCES public.import_jobs(id) ON DELETE RESTRICT,
  profile_id uuid REFERENCES public.import_profiles(id) ON DELETE SET NULL,
  profile_version integer,
  snapshot_version integer NOT NULL DEFAULT 1 CHECK (snapshot_version > 0),
  period_key text,
  source_file_hash text NOT NULL,
  source_file_name text,
  report_type text NOT NULL,
  row_count integer NOT NULL DEFAULT 0 CHECK (row_count >= 0),
  data_quality_score integer NOT NULL CHECK (data_quality_score BETWEEN 0 AND 100),
  quality_breakdown jsonb NOT NULL DEFAULT '{}'::jsonb,
  normalization_version integer NOT NULL DEFAULT 1,
  metrics jsonb NOT NULL DEFAULT '{}'::jsonb,
  status text NOT NULL DEFAULT 'building' CHECK (status IN ('building','ready','failed','archived')),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, source_import_job_id, snapshot_version)
);
GRANT ALL ON TABLE public."onyx_snapshots" TO service_role;
CREATE INDEX IF NOT EXISTS onyx_snapshots_org_created_idx
  ON public.onyx_snapshots(organization_id, created_at DESC);
CREATE INDEX IF NOT EXISTS onyx_snapshots_profile_period_version_idx
  ON public.onyx_snapshots(organization_id, profile_id, period_key, snapshot_version DESC);
CREATE TABLE IF NOT EXISTS public.onyx_snapshot_rows (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  snapshot_id uuid NOT NULL REFERENCES public.onyx_snapshots(id) ON DELETE RESTRICT,
  row_number integer NOT NULL CHECK (row_number > 0),
  canonical_key text,
  row_hash text NOT NULL,
  status text NOT NULL,
  data jsonb NOT NULL DEFAULT '{}'::jsonb,
  errors jsonb NOT NULL DEFAULT '[]'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (snapshot_id, row_number)
);
GRANT ALL ON TABLE public."onyx_snapshot_rows" TO service_role;
CREATE INDEX IF NOT EXISTS onyx_snapshot_rows_identity_idx
  ON public.onyx_snapshot_rows(snapshot_id, canonical_key);
CREATE INDEX IF NOT EXISTS onyx_snapshot_rows_org_snapshot_idx
  ON public.onyx_snapshot_rows(organization_id, snapshot_id);
CREATE TABLE IF NOT EXISTS public.inventory_reconciliation_runs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  snapshot_id uuid NOT NULL REFERENCES public.onyx_snapshots(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'completed' CHECK (status IN ('queued','running','completed','failed','cancelled')),
  source_row_count integer NOT NULL DEFAULT 0,
  matched_count integer NOT NULL DEFAULT 0,
  changed_count integer NOT NULL DEFAULT 0,
  new_count integer NOT NULL DEFAULT 0,
  invalid_count integer NOT NULL DEFAULT 0,
  error_summary jsonb NOT NULL DEFAULT '[]'::jsonb,
  started_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."inventory_reconciliation_runs" TO service_role;
CREATE INDEX IF NOT EXISTS inventory_reconciliation_runs_org_created_idx
  ON public.inventory_reconciliation_runs(organization_id, created_at DESC);
CREATE TABLE IF NOT EXISTS public.inventory_reconciliation_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  run_id uuid NOT NULL REFERENCES public.inventory_reconciliation_runs(id) ON DELETE CASCADE,
  snapshot_row_id uuid REFERENCES public.onyx_snapshot_rows(id) ON DELETE SET NULL,
  item_code text NOT NULL,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  imported_quantity numeric(15,3),
  live_quantity numeric(15,3),
  difference numeric(15,3),
  outcome text NOT NULL CHECK (outcome IN ('matched','changed','new','invalid')),
  notes jsonb NOT NULL DEFAULT '[]'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."inventory_reconciliation_items" TO service_role;
CREATE INDEX IF NOT EXISTS inventory_reconciliation_items_run_idx
  ON public.inventory_reconciliation_items(run_id, outcome);
CREATE TABLE IF NOT EXISTS public.background_jobs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  queue_name text NOT NULL CHECK (queue_name IN ('import','analytics','forecast','ai','export_notification','reconciliation')),
  job_type text NOT NULL,
  status text NOT NULL DEFAULT 'queued' CHECK (status IN ('queued','running','paused','succeeded','failed','cancelled','dead_letter')),
  payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  progress_percent numeric(5,2) NOT NULL DEFAULT 0 CHECK (progress_percent BETWEEN 0 AND 100),
  total_units bigint NOT NULL DEFAULT 0 CHECK (total_units >= 0),
  processed_units bigint NOT NULL DEFAULT 0 CHECK (processed_units >= 0),
  failed_units bigint NOT NULL DEFAULT 0 CHECK (failed_units >= 0),
  current_stage text,
  estimated_seconds_remaining integer CHECK (estimated_seconds_remaining IS NULL OR estimated_seconds_remaining >= 0),
  attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count >= 0),
  max_attempts integer NOT NULL DEFAULT 5 CHECK (max_attempts BETWEEN 1 AND 25),
  memory_budget_mb integer NOT NULL DEFAULT 256 CHECK (memory_budget_mb BETWEEN 16 AND 4096),
  timeout_seconds integer NOT NULL DEFAULT 300 CHECK (timeout_seconds BETWEEN 1 AND 86400),
  cancel_requested boolean NOT NULL DEFAULT false,
  pause_requested boolean NOT NULL DEFAULT false,
  locked_by text,
  locked_at timestamptz,
  last_error jsonb,
  scheduled_at timestamptz NOT NULL DEFAULT now(),
  started_at timestamptz,
  completed_at timestamptz,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."background_jobs" TO service_role;
CREATE INDEX IF NOT EXISTS background_jobs_queue_claim_idx
  ON public.background_jobs(queue_name, status, scheduled_at, created_at);
CREATE INDEX IF NOT EXISTS background_jobs_org_created_idx
  ON public.background_jobs(organization_id, created_at DESC);
CREATE TABLE IF NOT EXISTS public.background_job_attempts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  job_id uuid NOT NULL REFERENCES public.background_jobs(id) ON DELETE CASCADE,
  attempt_number integer NOT NULL CHECK (attempt_number > 0),
  status text NOT NULL CHECK (status IN ('running','succeeded','failed','cancelled','dead_letter')),
  stage text,
  input_units bigint NOT NULL DEFAULT 0,
  output_units bigint NOT NULL DEFAULT 0,
  duration_ms bigint,
  memory_peak_mb integer,
  error_class text,
  error_detail jsonb,
  started_at timestamptz NOT NULL DEFAULT now(),
  completed_at timestamptz,
  UNIQUE (job_id, attempt_number)
);
GRANT ALL ON TABLE public."background_job_attempts" TO service_role;
CREATE TABLE IF NOT EXISTS public.ai_usage_budgets (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  daily_cost_limit numeric(15,6) NOT NULL DEFAULT 0 CHECK (daily_cost_limit >= 0),
  monthly_cost_limit numeric(15,6) NOT NULL DEFAULT 0 CHECK (monthly_cost_limit >= 0),
  daily_token_limit bigint NOT NULL DEFAULT 0 CHECK (daily_token_limit >= 0),
  monthly_token_limit bigint NOT NULL DEFAULT 0 CHECK (monthly_token_limit >= 0),
  per_request_cost_limit numeric(15,6) NOT NULL DEFAULT 0 CHECK (per_request_cost_limit >= 0),
  ai_enabled boolean NOT NULL DEFAULT false,
  fallback_enabled boolean NOT NULL DEFAULT true,
  updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id)
);
GRANT ALL ON TABLE public."ai_usage_budgets" TO service_role;
CREATE TABLE IF NOT EXISTS public.ai_usage_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  request_id text NOT NULL,
  model_name text NOT NULL,
  input_tokens bigint NOT NULL DEFAULT 0 CHECK (input_tokens >= 0),
  output_tokens bigint NOT NULL DEFAULT 0 CHECK (output_tokens >= 0),
  estimated_cost numeric(15,6) NOT NULL DEFAULT 0 CHECK (estimated_cost >= 0),
  execution_time_ms bigint NOT NULL DEFAULT 0 CHECK (execution_time_ms >= 0),
  fallback_used boolean NOT NULL DEFAULT false,
  result_status text NOT NULL DEFAULT 'completed' CHECK (result_status IN ('completed','failed','rejected_quota','fallback')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (organization_id, request_id)
);
GRANT ALL ON TABLE public."ai_usage_ledger" TO service_role;
CREATE INDEX IF NOT EXISTS ai_usage_ledger_org_created_idx
  ON public.ai_usage_ledger(organization_id, created_at DESC);
CREATE TABLE IF NOT EXISTS public.ai_recommendation_cards (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  snapshot_id uuid REFERENCES public.onyx_snapshots(id) ON DELETE SET NULL,
  recommendation_type text NOT NULL,
  title text NOT NULL,
  explanation text NOT NULL,
  why text NOT NULL,
  source_metrics jsonb NOT NULL DEFAULT '{}'::jsonb,
  calculation jsonb NOT NULL DEFAULT '{}'::jsonb,
  confidence_score numeric(5,4) CHECK (confidence_score BETWEEN 0 AND 1),
  expected_impact jsonb NOT NULL DEFAULT '{}'::jsonb,
  suggested_action text,
  suggested_action_payload jsonb NOT NULL DEFAULT '{}'::jsonb,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open','accepted','dismissed','completed','expired')),
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."ai_recommendation_cards" TO service_role;
CREATE INDEX IF NOT EXISTS ai_recommendation_cards_org_status_idx
  ON public.ai_recommendation_cards(organization_id, status, created_at DESC);
ALTER TABLE public.outbox_events
  ADD COLUMN IF NOT EXISTS event_key text,
  ADD COLUMN IF NOT EXISTS payload_schema_version integer NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS next_attempt_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS locked_at timestamptz,
  ADD COLUMN IF NOT EXISTS locked_by text,
  ADD COLUMN IF NOT EXISTS processed_at timestamptz,
  ADD COLUMN IF NOT EXISTS dead_letter_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_error jsonb;
CREATE INDEX IF NOT EXISTS outbox_events_pending_claim_idx
  ON public.outbox_events(status, next_attempt_at, created_at)
  WHERE status IN ('pending','retry');
CREATE UNIQUE INDEX IF NOT EXISTS outbox_events_idempotency_uidx
  ON public.outbox_events(organization_id, event_type, idempotency_key)
  WHERE idempotency_key IS NOT NULL;
ALTER TABLE public.products
  ADD COLUMN IF NOT EXISTS retail_price numeric(15,2),
  ADD COLUMN IF NOT EXISTS wholesale_price numeric(15,2),
  ADD COLUMN IF NOT EXISTS search_name_norm text,
  ADD COLUMN IF NOT EXISTS normalization_version integer NOT NULL DEFAULT 1;
UPDATE public.products
   SET retail_price = base_price WHERE retail_price IS NULL;
UPDATE public.products
   SET wholesale_price = base_price WHERE wholesale_price IS NULL;
UPDATE public.products
   SET search_name_norm = lower(name) WHERE search_name_norm IS NULL;
ALTER TABLE public.products
  ALTER COLUMN retail_price SET DEFAULT 0,
  ALTER COLUMN retail_price SET NOT NULL,
  ALTER COLUMN wholesale_price SET DEFAULT 0,
  ALTER COLUMN wholesale_price SET NOT NULL,
  ALTER COLUMN search_name_norm SET NOT NULL;
CREATE INDEX IF NOT EXISTS products_item_code_prefix_idx ON public.products(item_code text_pattern_ops);
CREATE INDEX IF NOT EXISTS products_barcode_idx ON public.products(organization_id, barcode) WHERE barcode IS NOT NULL;
CREATE INDEX IF NOT EXISTS products_search_name_norm_idx ON public.products(organization_id, search_name_norm text_pattern_ops);
ALTER TABLE public.pricing_rules
  ADD COLUMN IF NOT EXISTS target_tier text NOT NULL DEFAULT 'both',
  ADD COLUMN IF NOT EXISTS calculation_method text NOT NULL DEFAULT 'add_percentage',
  ADD COLUMN IF NOT EXISTS base_source text NOT NULL DEFAULT 'base_price',
  ADD COLUMN IF NOT EXISTS min_quantity numeric(15,3) NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS requires_approval boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS manually_locked boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS effective_from timestamptz,
  ADD COLUMN IF NOT EXISTS effective_until timestamptz,
  ADD COLUMN IF NOT EXISTS approved_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS approved_at timestamptz,
  ADD COLUMN IF NOT EXISTS version integer NOT NULL DEFAULT 1;
UPDATE public.pricing_rules
   SET calculation_method = CASE
     WHEN adjustment_type IN ('fixed','fixed_price') THEN 'fixed_price'
     WHEN adjustment_type IN ('amount','add_subtract','add_subtract_amount') THEN 'add_subtract_amount'
     WHEN adjustment_type IN ('margin','margin_percentage') THEN 'margin_percentage'
     ELSE 'add_percentage'
   END;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.pricing_rules'::regclass AND conname='pricing_rules_target_tier_check') THEN
    ALTER TABLE public.pricing_rules ADD CONSTRAINT pricing_rules_target_tier_check CHECK (target_tier IN ('both','wholesale','retail'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.pricing_rules'::regclass AND conname='pricing_rules_calculation_method_check') THEN
    ALTER TABLE public.pricing_rules ADD CONSTRAINT pricing_rules_calculation_method_check CHECK (calculation_method IN ('add_percentage','margin_percentage','fixed_price','add_subtract_amount'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.pricing_rules'::regclass AND conname='pricing_rules_base_source_check') THEN
    ALTER TABLE public.pricing_rules ADD CONSTRAINT pricing_rules_base_source_check CHECK (base_source IN ('base_price','cost_price'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.pricing_rules'::regclass AND conname='pricing_rules_min_quantity_check') THEN
    ALTER TABLE public.pricing_rules ADD CONSTRAINT pricing_rules_min_quantity_check CHECK (min_quantity > 0);
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS pricing_rules_resolution_idx
  ON public.pricing_rules(organization_id, is_active, priority, target_tier, effective_from, effective_until);
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS quantity_review_required boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS customer_adjustment_note text,
  ADD COLUMN IF NOT EXISTS customer_payment_requested_at timestamptz,
  ADD COLUMN IF NOT EXISTS customer_confirmed_at timestamptz,
  ADD COLUMN IF NOT EXISTS admin_adjusted_at timestamptz,
  ADD COLUMN IF NOT EXISTS payment_request_status text NOT NULL DEFAULT 'not_requested';
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.orders'::regclass AND conname='orders_payment_request_status_check') THEN
    ALTER TABLE public.orders ADD CONSTRAINT orders_payment_request_status_check CHECK (payment_request_status IN ('not_requested','requested','reported','verified','cancelled'));
  END IF;
END $$;
ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS requested_quantity numeric(15,3),
  ADD COLUMN IF NOT EXISTS approved_quantity numeric(15,3),
  ADD COLUMN IF NOT EXISTS approved_unit_price numeric(15,2),
  ADD COLUMN IF NOT EXISTS price_override_reason text,
  ADD COLUMN IF NOT EXISTS adjusted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS adjusted_at timestamptz;
UPDATE public.order_items SET requested_quantity=quantity WHERE requested_quantity IS NULL;
UPDATE public.order_items SET approved_quantity=quantity WHERE approved_quantity IS NULL;
UPDATE public.order_items SET approved_unit_price=unit_price_snapshot WHERE approved_unit_price IS NULL;
ALTER TABLE public.order_items
  ALTER COLUMN requested_quantity SET NOT NULL,
  ALTER COLUMN approved_quantity SET NOT NULL,
  ALTER COLUMN approved_unit_price SET NOT NULL;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.order_items'::regclass AND conname='order_items_approved_quantity_check') THEN
    ALTER TABLE public.order_items ADD CONSTRAINT order_items_approved_quantity_check CHECK (approved_quantity > 0);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.order_items'::regclass AND conname='order_items_approved_price_check') THEN
    ALTER TABLE public.order_items ADD CONSTRAINT order_items_approved_price_check CHECK (approved_unit_price >= 0);
  END IF;
END $$;
CREATE OR REPLACE FUNCTION public.guard_active_import_profile_version()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $$
BEGIN
  IF OLD.status='active' AND (
    NEW.profile_name IS DISTINCT FROM OLD.profile_name OR
    NEW.report_type IS DISTINCT FROM OLD.report_type OR
    NEW.source IS DISTINCT FROM OLD.source OR
    NEW.version IS DISTINCT FROM OLD.version OR
    NEW.required_columns IS DISTINCT FROM OLD.required_columns OR
    NEW.optional_columns IS DISTINCT FROM OLD.optional_columns OR
    NEW.ignored_columns IS DISTINCT FROM OLD.ignored_columns OR
    NEW.synonyms IS DISTINCT FROM OLD.synonyms OR
    NEW.transformation_rules IS DISTINCT FROM OLD.transformation_rules OR
    NEW.validation_rules IS DISTINCT FROM OLD.validation_rules OR
    NEW.matching_key IS DISTINCT FROM OLD.matching_key OR
    NEW.merge_strategy IS DISTINCT FROM OLD.merge_strategy OR
    NEW.date_rules IS DISTINCT FROM OLD.date_rules OR
    NEW.is_full_dataset IS DISTINCT FROM OLD.is_full_dataset
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='الملف التعريفي النشط غير قابل للتعديل؛ أنشئ إصداراً جديداً';
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS import_profiles_immutable_active_version ON public.import_profiles;
CREATE TRIGGER import_profiles_immutable_active_version
  BEFORE UPDATE ON public.import_profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_active_import_profile_version();
CREATE OR REPLACE FUNCTION public.calculate_active_pricing_rule_price(
  p_product_id uuid, p_organization_id uuid, p_tier text, p_quantity numeric DEFAULT 1
)
RETURNS numeric(15,2)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_product public.products%ROWTYPE;
  v_rule public.pricing_rules%ROWTYPE;
  v_base numeric(15,2);
  v_result numeric(15,2);
BEGIN
  SELECT p.* INTO v_product FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=p_organization_id;
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT r.* INTO v_rule
    FROM public.pricing_rules r
   WHERE r.organization_id=p_organization_id
     AND r.is_active
     AND (r.effective_from IS NULL OR r.effective_from<=now())
     AND (r.effective_until IS NULL OR r.effective_until>=now())
     AND p_quantity>=r.min_quantity
     AND (r.target_tier='both' OR r.target_tier=p_tier)
     AND (NOT r.requires_approval OR r.approved_at IS NOT NULL)
     AND CASE
       WHEN r.scope_type IN ('default','all') THEN true
       WHEN r.scope_type='product' THEN r.scope_value=v_product.id::text
       WHEN r.scope_type='category' THEN r.scope_value=v_product.category_id::text
       ELSE false
     END
   ORDER BY CASE WHEN r.scope_type='product' THEN 0 WHEN r.scope_type='category' THEN 1 ELSE 2 END,
            r.priority ASC, r.created_at DESC, r.id
   LIMIT 1;
  IF NOT FOUND THEN RETURN NULL; END IF;
  v_base := CASE WHEN v_rule.base_source='cost_price' THEN coalesce(v_product.cost_price, v_product.base_price) ELSE v_product.base_price END;
  CASE v_rule.calculation_method
    WHEN 'add_percentage' THEN v_result := v_base * (1 + v_rule.adjustment_value / 100);
    WHEN 'margin_percentage' THEN
      IF v_rule.adjustment_value >= 100 OR v_rule.adjustment_value < 0 THEN
        RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='نسبة هامش الربح يجب أن تكون أكبر من أو تساوي صفر وأقل من 100';
      END IF;
      v_result := v_base / (1 - v_rule.adjustment_value / 100);
    WHEN 'fixed_price' THEN v_result := v_rule.adjustment_value;
    WHEN 'add_subtract_amount' THEN v_result := v_base + v_rule.adjustment_value;
    ELSE RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='طريقة احتساب التسعير غير معروفة';
  END CASE;
  IF v_rule.min_price IS NOT NULL THEN v_result := greatest(v_result, v_rule.min_price); END IF;
  IF v_rule.max_price IS NOT NULL THEN v_result := least(v_result, v_rule.max_price); END IF;
  IF v_result IS NULL OR v_result<0 OR v_result::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='نتج عن قاعدة التسعير سعر غير صالح';
  END IF;
  RETURN round(v_result,2);
END;
$$;
REVOKE ALL ON FUNCTION public.calculate_active_pricing_rule_price(uuid,uuid,text,numeric) FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.refresh_product_tier_prices(p_organization_id uuid, p_product_id uuid DEFAULT NULL)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  UPDATE public.products p
     SET retail_price=coalesce(public.calculate_active_pricing_rule_price(p.id,p.organization_id,'retail',1),p.base_price),
         wholesale_price=coalesce(public.calculate_active_pricing_rule_price(p.id,p.organization_id,'wholesale',1),p.base_price),
         search_name_norm=lower(translate(regexp_replace(coalesce(p.name,''),'[ًٌٍَُِّْـٰ]','','g'),'أإآٱىة','اااايه')),
         normalization_version=1,
         updated_at=now()
   WHERE p.organization_id=p_organization_id
     AND (p_product_id IS NULL OR p.id=p_product_id);
END;
$$;
REVOKE ALL ON FUNCTION public.refresh_product_tier_prices(uuid,uuid) FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.refresh_product_price_columns_from_product()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $$
BEGIN
  IF TG_OP='INSERT' THEN
    -- Existing clients create products with the base price only; both derived tiers start there.
    NEW.retail_price := NEW.base_price;
    NEW.wholesale_price := NEW.base_price;
  ELSE
    NEW.retail_price := coalesce(NEW.retail_price,NEW.base_price);
    NEW.wholesale_price := coalesce(NEW.wholesale_price,NEW.base_price);
  END IF;
  NEW.search_name_norm := lower(translate(regexp_replace(coalesce(NEW.name,''),'[ًٌٍَُِّْـٰ]','','g'),'أإآٱىة','اااايه'));
  NEW.normalization_version := 1;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS products_price_columns_before_write ON public.products;
CREATE TRIGGER products_price_columns_before_write
  BEFORE INSERT OR UPDATE OF name, base_price, retail_price, wholesale_price ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.refresh_product_price_columns_from_product();
CREATE OR REPLACE FUNCTION public.refresh_pricing_after_rule_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE v_org uuid;
BEGIN
  v_org := coalesce(NEW.organization_id,OLD.organization_id);
  PERFORM public.refresh_product_tier_prices(v_org,NULL);
  RETURN coalesce(NEW,OLD);
END;
$$;
DROP TRIGGER IF EXISTS pricing_rules_refresh_product_prices ON public.pricing_rules;
CREATE TRIGGER pricing_rules_refresh_product_prices
  AFTER INSERT OR UPDATE OR DELETE ON public.pricing_rules
  FOR EACH ROW EXECUTE FUNCTION public.refresh_pricing_after_rule_change();
CREATE OR REPLACE FUNCTION public.refresh_prices_after_product_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  PERFORM public.refresh_product_tier_prices(NEW.organization_id,NEW.id);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS products_refresh_tier_prices_after_write ON public.products;
CREATE TRIGGER products_refresh_tier_prices_after_write
  AFTER INSERT OR UPDATE OF base_price, cost_price, category_id, name ON public.products
  FOR EACH ROW EXECUTE FUNCTION public.refresh_prices_after_product_change();
CREATE OR REPLACE FUNCTION public.customer_product_unit_price(
  p_product_id uuid, p_organization_id uuid, p_tier text, p_quantity numeric
)
RETURNS numeric(15,2)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_base_price numeric(15,2);
  v_price numeric(15,2);
  v_rule_price numeric(15,2);
  v_tier text := coalesce(nullif(p_tier,''),'retail');
BEGIN
  IF p_quantity IS NULL OR p_quantity<=0 OR p_quantity>10000
     OR p_quantity::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid pricing quantity';
  END IF;
  SELECT p.base_price INTO v_base_price
    FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=p_organization_id AND p.status='active';
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product unavailable in this organization'; END IF;

  -- Preserve explicit legacy quantity breaks; the new rule engine supplies the tier price
  -- only when there is no configured row for the requested tier/quantity.
  SELECT pp.price INTO v_price
    FROM public.product_prices pp
   WHERE pp.product_id=p_product_id AND pp.tier=v_tier
     AND pp.is_active AND pp.min_quantity<=p_quantity
   ORDER BY pp.min_quantity DESC LIMIT 1;
  IF NOT FOUND AND v_tier<>'retail' THEN
    SELECT pp.price INTO v_price
      FROM public.product_prices pp
     WHERE pp.product_id=p_product_id AND pp.tier='retail'
       AND pp.is_active AND pp.min_quantity<=p_quantity
     ORDER BY pp.min_quantity DESC LIMIT 1;
  END IF;
  IF NOT FOUND THEN
    v_rule_price := public.calculate_active_pricing_rule_price(p_product_id,p_organization_id,v_tier,p_quantity);
    v_price := coalesce(v_rule_price,v_base_price);
  END IF;
  IF v_price IS NULL OR v_price<0 OR v_price::text IN ('NaN','Infinity','-Infinity') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid configured product price';
  END IF;
  RETURN round(v_price,2);
END;
$$;
REVOKE ALL ON FUNCTION public.customer_product_unit_price(uuid,uuid,text,numeric) FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.calculate_import_job_quality(p_job_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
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
  SELECT j.* INTO v_job FROM public.import_jobs j WHERE j.id=p_job_id;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='import job not found'; END IF;
  IF auth.uid() IS NOT NULL AND (
    NOT public.is_staff() OR v_job.organization_id IS DISTINCT FROM
      (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id())
  ) THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='not authorized for this import job'; END IF;
  IF v_job.profile_id IS NOT NULL THEN SELECT p.* INTO v_profile FROM public.import_profiles p WHERE p.id=v_job.profile_id; END IF;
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
           WHEN nullif(r.data->>'date','') IS NULL THEN 100.0
           WHEN (r.data->>'date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
             OR (r.data->>'date') ~ '^[0-9]{2}[/.-][0-9]{2}[/.-][0-9]{4}$'
             THEN 100.0 ELSE 0.0 END),0)
    INTO v_total,v_valid,v_unique,v_consistent,v_temporal
    FROM public.import_job_rows r WHERE r.import_job_id=p_job_id;
  IF v_total=0 THEN
    RETURN jsonb_build_object('score',0,'label','rejected','components',jsonb_build_object('completeness',0,'validity',0,'uniqueness',0,'consistency',0,'temporal_referential_integrity',0),'total_rows',0);
  END IF;
  SELECT coalesce(avg(
    CASE WHEN jsonb_array_length(coalesce(v_profile.required_columns,'["item_code"]'::jsonb))=0 THEN 100.0
    ELSE (
      SELECT count(*)::numeric / jsonb_array_length(coalesce(v_profile.required_columns,'["item_code"]'::jsonb)) * 100
        FROM jsonb_array_elements_text(coalesce(v_profile.required_columns,'["item_code"]'::jsonb)) AS req(field_name)
       WHERE nullif(btrim(coalesce(r.data->>req.field_name,'')),'') IS NOT NULL
    ) END),0)
    INTO v_complete
    FROM public.import_job_rows r WHERE r.import_job_id=p_job_id;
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
CREATE OR REPLACE FUNCTION public.finalize_import_job(p_job_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_job public.import_jobs%ROWTYPE;
  v_quality jsonb;
  v_score integer;
  v_status text;
  v_snapshot uuid;
  v_rows integer;
  v_profile_version integer;
  v_report_type text;
BEGIN
  SELECT j.* INTO v_job FROM public.import_jobs j WHERE j.id=p_job_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='import job not found'; END IF;
  IF auth.uid() IS NULL OR NOT public.is_staff() OR v_job.organization_id IS DISTINCT FROM
    (SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id())
  THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='not authorized to finalize this import job'; END IF;
  IF v_job.status IN ('completed','completed_with_warnings','rejected','manual_review') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='import job is already finalized';
  END IF;
  v_quality := public.calculate_import_job_quality(p_job_id);
  v_score := coalesce((v_quality->>'score')::integer,0);
  v_rows := coalesce((v_quality->>'total_rows')::integer,0);
  IF v_score<50 OR v_rows=0 THEN v_status:='rejected';
  ELSIF v_score<75 THEN v_status:='manual_review';
  ELSE v_status:='completed'; END IF;
  UPDATE public.import_jobs
     SET status=v_status,processed_rows=v_rows,
         success_rows=(SELECT count(*) FROM public.import_job_rows r WHERE r.import_job_id=p_job_id AND r.status<>'rejected'),
         failed_rows=(SELECT count(*) FROM public.import_job_rows r WHERE r.import_job_id=p_job_id AND r.status='rejected'),
         data_quality_score=v_score,quality_breakdown=coalesce(v_quality->'components','{}'::jsonb),
         review_required=(v_score>=50 AND v_score<75),
         error_summary=coalesce(error_summary,'{}'::jsonb)||jsonb_build_object('quality_label',v_quality->>'label','quality_components',v_quality->'components','no_raw_file_retained',true),
         completed_at=now()
   WHERE id=p_job_id;
  IF v_status='completed' THEN
    SELECT coalesce(p.version,v_job.profile_version,1),coalesce(p.report_type,v_job.job_type,'import')
      INTO v_profile_version,v_report_type FROM public.import_profiles p WHERE p.id=v_job.profile_id;
    IF NOT FOUND THEN v_profile_version:=coalesce(v_job.profile_version,1); v_report_type:=coalesce(v_job.job_type,'import'); END IF;
    INSERT INTO public.onyx_snapshots(organization_id,source_import_job_id,profile_id,profile_version,source_file_hash,source_file_name,report_type,row_count,data_quality_score,quality_breakdown,status,created_by)
    VALUES(v_job.organization_id,v_job.id,v_job.profile_id,v_profile_version,coalesce(v_job.file_hash,repeat('0',64)),v_job.file_name,v_report_type,v_rows,v_score,coalesce(v_quality->'components','{}'::jsonb),'building',public.current_profile_id())
    RETURNING id INTO v_snapshot;
    INSERT INTO public.onyx_snapshot_rows(organization_id,snapshot_id,row_number,canonical_key,row_hash,status,data,errors)
    SELECT v_job.organization_id,v_snapshot,r.row_number,
           nullif(btrim(coalesce(r.data->>coalesce((SELECT p.matching_key FROM public.import_profiles p WHERE p.id=v_job.profile_id),'item_code'),'')),''),
           md5(r.data::text),r.status,coalesce(r.data,'{}'::jsonb),coalesce(r.errors,'[]'::jsonb)
      FROM public.import_job_rows r WHERE r.import_job_id=v_job.id
      ORDER BY r.row_number;
    UPDATE public.onyx_snapshots SET status='ready' WHERE id=v_snapshot;
  END IF;
  RETURN jsonb_build_object('job_id',v_job.id,'status',v_status,'data_quality_score',v_score,'quality',v_quality,'snapshot_id',v_snapshot,'review_required',v_status='manual_review');
END;
$$;
REVOKE ALL ON FUNCTION public.finalize_import_job(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalize_import_job(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.run_inventory_reconciliation(p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_org uuid;
  v_run uuid;
  v_total integer := 0;
  v_matched integer := 0;
  v_changed integer := 0;
  v_new integer := 0;
  v_invalid integer := 0;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid();
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='not authorized to reconcile inventory';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.onyx_snapshots s WHERE s.id=p_snapshot_id AND s.organization_id=v_org AND s.status='ready') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='snapshot unavailable in this organization';
  END IF;
  INSERT INTO public.inventory_reconciliation_runs(organization_id,snapshot_id,status,created_by)
  VALUES(v_org,p_snapshot_id,'running',public.current_profile_id()) RETURNING id INTO v_run;
  INSERT INTO public.inventory_reconciliation_items(organization_id,run_id,snapshot_row_id,item_code,product_id,imported_quantity,live_quantity,difference,outcome,notes)
  SELECT v_org,v_run,sr.id,coalesce(nullif(btrim(sr.data->>'item_code'),''),sr.canonical_key,''),
         p.id,
         CASE WHEN coalesce(sr.data->>'quantity','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (sr.data->>'quantity')::numeric ELSE NULL END,
         live.quantity,
         CASE WHEN coalesce(sr.data->>'quantity','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (sr.data->>'quantity')::numeric-live.quantity ELSE NULL END,
         CASE
           WHEN nullif(btrim(coalesce(sr.data->>'item_code',sr.canonical_key,'')),'') IS NULL
             OR coalesce(sr.data->>'quantity','') !~ '^-?[0-9]+([.][0-9]+)?$' THEN 'invalid'
           WHEN p.id IS NULL THEN 'new'
           WHEN live.quantity IS NOT NULL AND live.quantity=(sr.data->>'quantity')::numeric THEN 'matched'
           ELSE 'changed'
         END,
         CASE WHEN p.id IS NULL AND nullif(btrim(coalesce(sr.data->>'item_code',sr.canonical_key,'')),'') IS NOT NULL
              THEN jsonb_build_array('لا يوجد رمز مطابق في المخزون التشغيلي') ELSE '[]'::jsonb END
    FROM public.onyx_snapshot_rows sr
    LEFT JOIN public.products p
      ON p.organization_id=v_org AND p.item_code=coalesce(nullif(btrim(sr.data->>'item_code'),''),sr.canonical_key)
    LEFT JOIN LATERAL (
      SELECT coalesce(sum(ib.quantity_on_hand),0)::numeric(15,3) AS quantity
        FROM public.inventory_balances ib JOIN public.warehouses w ON w.id=ib.warehouse_id
       WHERE ib.product_id=p.id AND w.organization_id=v_org AND w.is_active
    ) live ON true
   WHERE sr.snapshot_id=p_snapshot_id AND sr.organization_id=v_org;
  SELECT count(*)::integer,
         count(*) FILTER (WHERE outcome='matched')::integer,
         count(*) FILTER (WHERE outcome='changed')::integer,
         count(*) FILTER (WHERE outcome='new')::integer,
         count(*) FILTER (WHERE outcome='invalid')::integer
    INTO v_total,v_matched,v_changed,v_new,v_invalid
    FROM public.inventory_reconciliation_items WHERE run_id=v_run;
  UPDATE public.inventory_reconciliation_runs
     SET status='completed',source_row_count=v_total,matched_count=v_matched,changed_count=v_changed,
         new_count=v_new,invalid_count=v_invalid,completed_at=now()
   WHERE id=v_run;
  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
  VALUES(v_org,public.current_profile_id(),'inventory.reconciliation.completed','inventory_reconciliation_run',v_run,
    jsonb_build_object('snapshot_id',p_snapshot_id,'rows',v_total,'matched',v_matched,'changed',v_changed,'new',v_new,'invalid',v_invalid));
  RETURN jsonb_build_object('run_id',v_run,'snapshot_id',p_snapshot_id,'source_row_count',v_total,
    'matched_count',v_matched,'changed_count',v_changed,'new_count',v_new,'invalid_count',v_invalid);
END;
$$;
REVOKE ALL ON FUNCTION public.run_inventory_reconciliation(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.run_inventory_reconciliation(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.normalize_arabic_search(p_value text)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE SET search_path = ''
AS $$
  SELECT regexp_replace(
    translate(lower(coalesce(p_value,'')),'أإآٱىة','اااايه'),
    '[ًٌٍَُِّْـٰ[:space:]]+',' ','g'
  );
$$;
REVOKE ALL ON FUNCTION public.normalize_arabic_search(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.normalize_arabic_search(text) TO authenticated;
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'import_profiles','central_synonym_dictionary','import_upload_sessions','import_upload_chunks',
    'onyx_snapshots','onyx_snapshot_rows','inventory_reconciliation_runs','inventory_reconciliation_items',
    'background_jobs','background_job_attempts','ai_usage_budgets','ai_usage_ledger','ai_recommendation_cards'
  ] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY',t);
    EXECUTE format('GRANT SELECT ON public.%I TO authenticated',t);
    EXECUTE format('GRANT ALL ON public.%I TO service_role',t);
    EXECUTE format('CREATE POLICY tenant_read_%s ON public.%I FOR SELECT TO authenticated USING (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))',t,t);
  END LOOP;
END $$;
GRANT SELECT, INSERT, UPDATE ON public.import_profiles TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.central_synonym_dictionary TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.import_upload_sessions TO authenticated;
GRANT SELECT, INSERT ON public.import_upload_chunks TO authenticated;
GRANT SELECT ON public.inventory_reconciliation_runs, public.inventory_reconciliation_items TO authenticated;
CREATE POLICY import_profiles_staff_insert ON public.import_profiles FOR INSERT TO authenticated
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
CREATE POLICY import_profiles_staff_update ON public.import_profiles FOR UPDATE TO authenticated
  USING (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
CREATE POLICY central_synonyms_staff_insert ON public.central_synonym_dictionary FOR INSERT TO authenticated
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
CREATE POLICY central_synonyms_staff_update ON public.central_synonym_dictionary FOR UPDATE TO authenticated
  USING (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
CREATE POLICY import_upload_sessions_staff_insert ON public.import_upload_sessions FOR INSERT TO authenticated
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()) AND raw_file_retained=false);
CREATE POLICY import_upload_sessions_staff_update ON public.import_upload_sessions FOR UPDATE TO authenticated
  USING (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
CREATE POLICY import_upload_chunks_staff_insert ON public.import_upload_chunks FOR INSERT TO authenticated
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
DROP POLICY IF EXISTS staff_all_import_jobs ON public.import_jobs;
DROP POLICY IF EXISTS staff_all_import_job_rows ON public.import_job_rows;
CREATE POLICY tenant_staff_import_jobs ON public.import_jobs FOR ALL TO authenticated
  USING (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
CREATE POLICY tenant_staff_import_job_rows ON public.import_job_rows FOR ALL TO authenticated
  USING (EXISTS (SELECT 1 FROM public.import_jobs j WHERE j.id=import_job_id AND public.is_staff() AND j.organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id())))
  WITH CHECK (EXISTS (SELECT 1 FROM public.import_jobs j WHERE j.id=import_job_id AND public.is_staff() AND j.organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id())));
DROP POLICY IF EXISTS staff_all_outbox_events ON public.outbox_events;
CREATE POLICY tenant_staff_outbox_events ON public.outbox_events FOR ALL TO authenticated
  USING (organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()) AND public.is_staff())
  WITH CHECK (organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()) AND public.is_staff());
DROP POLICY IF EXISTS staff_all_pricing_rules ON public.pricing_rules;
CREATE POLICY tenant_staff_pricing_rules ON public.pricing_rules FOR ALL TO authenticated
  USING (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()))
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p WHERE p.id=public.current_profile_id()));
CREATE OR REPLACE FUNCTION public.claim_background_jobs(p_queue text, p_worker text, p_limit integer DEFAULT 10)
RETURNS SETOF public.background_jobs
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  IF coalesce(p_worker,'')='' OR p_limit<1 OR p_limit>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid worker or batch size';
  END IF;
  IF current_setting('request.jwt.claim.role',true) IS DISTINCT FROM 'service_role' AND current_user<>'postgres' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='background job claiming requires a trusted worker';
  END IF;
  RETURN QUERY
  WITH picked AS (
    SELECT j.id FROM public.background_jobs j
     WHERE j.queue_name=p_queue AND j.status='queued' AND j.scheduled_at<=now()
       AND j.cancel_requested=false
     ORDER BY j.scheduled_at,j.created_at
     FOR UPDATE SKIP LOCKED LIMIT p_limit
  )
  UPDATE public.background_jobs j
     SET status='running',locked_by=p_worker,locked_at=now(),started_at=coalesce(started_at,now()),
         attempt_count=attempt_count+1,updated_at=now()
    FROM picked WHERE j.id=picked.id RETURNING j.*;
END;
$$;
REVOKE ALL ON FUNCTION public.claim_background_jobs(text,text,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_background_jobs(text,text,integer) TO service_role;
SELECT public.refresh_product_tier_prices(o.id,NULL) FROM public.organizations o;
CREATE INDEX IF NOT EXISTS products_name_lower_prefix_idx
  ON public.products(organization_id, lower(name) text_pattern_ops);
CREATE INDEX IF NOT EXISTS products_item_code_org_idx
  ON public.products(organization_id, item_code);
CREATE INDEX IF NOT EXISTS products_barcode_org_idx
  ON public.products(organization_id, barcode) WHERE barcode IS NOT NULL;
CREATE OR REPLACE FUNCTION public.create_import_job(
  p_file_name text,
  p_file_hash text,
  p_file_size bigint,
  p_job_type text,
  p_profile_id uuid DEFAULT NULL,
  p_period_key text DEFAULT NULL,
  p_source_system text DEFAULT 'manual'
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_profile_id uuid;
  v_profile public.import_profiles%ROWTYPE;
  v_job public.import_jobs%ROWTYPE;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='إذن استيراد البيانات مطلوب';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='المؤسسة المرتبطة بالحساب غير صالحة'; END IF;
  IF coalesce(btrim(p_file_name),'')='' OR length(p_file_name)>255
     OR p_file_size IS NULL OR p_file_size<1 OR p_file_size>104857600
     OR coalesce(p_file_hash,'') !~ '^[0-9a-f]{64}$'
     OR coalesce(btrim(p_job_type),'')='' OR length(p_job_type)>80 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بيانات ملف الاستيراد غير صالحة';
  END IF;
  IF p_profile_id IS NOT NULL THEN
    SELECT ip.* INTO v_profile FROM public.import_profiles ip
     WHERE ip.id=p_profile_id AND ip.organization_id=v_org AND ip.status='active';
    IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الملف التعريفي غير نشط أو لا يتبع المؤسسة'; END IF;
    v_profile_id:=v_profile.id;
  ELSE
    SELECT ip.* INTO v_profile FROM public.import_profiles ip
     WHERE ip.organization_id=v_org AND ip.profile_name='Unified CSV' AND ip.status='active'
     ORDER BY ip.version DESC LIMIT 1;
    IF NOT FOUND THEN
      INSERT INTO public.import_profiles(
        organization_id,profile_name,report_type,source,version,required_columns,optional_columns,
        ignored_columns,synonyms,transformation_rules,validation_rules,matching_key,merge_strategy,
        date_rules,is_full_dataset,status,created_by,published_at
      ) VALUES(
        v_org,'Unified CSV','tabular','unified',1,'["item_code"]'::jsonb,'["product_name","quantity","price","cost","revenue","date","customer_code","supplier_code"]'::jsonb,
        '[]'::jsonb,'{}'::jsonb,'[]'::jsonb,'[]'::jsonb,'item_code','manual_review','{}'::jsonb,false,'active',v_actor,now()
      )
      ON CONFLICT (organization_id,profile_name,version) DO NOTHING;
      SELECT ip.* INTO v_profile FROM public.import_profiles ip
       WHERE ip.organization_id=v_org AND ip.profile_name='Unified CSV' AND ip.status='active'
       ORDER BY ip.version DESC LIMIT 1;
      IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0001', MESSAGE='تعذر إنشاء ملف الاستيراد الموحد'; END IF;
    END IF;
    v_profile_id:=v_profile.id;
  END IF;

  INSERT INTO public.import_jobs(
    organization_id,job_type,file_name,file_hash,file_size,status,total_rows,processed_rows,
    success_rows,failed_rows,created_by,profile_id,profile_version,period_key,source_system,
    retention_expires_at,raw_file_retained,purge_status
  )
  VALUES(
    v_org,p_job_type,left(p_file_name,255),p_file_hash,p_file_size,'staging',0,0,0,0,v_actor,
    v_profile_id,v_profile.version,nullif(left(coalesce(p_period_key,''),120),''),
    left(coalesce(nullif(p_source_system,''),'manual'),80),
    now()+interval '30 days',false,'not_required'
  )
  RETURNING * INTO v_job;
  RETURN to_jsonb(v_job);
END;
$$;
REVOKE ALL ON FUNCTION public.create_import_job(text,text,bigint,text,uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_import_job(text,text,bigint,text,uuid,text,text) TO authenticated;
SELECT public.refresh_product_tier_prices(o.id,NULL) FROM public.organizations o;
CREATE OR REPLACE FUNCTION public.create_import_upload_session(p_job_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_job public.import_jobs%ROWTYPE;
  v_org uuid;
  v_profile uuid;
  v_session public.import_upload_sessions%ROWTYPE;
BEGIN
  v_profile := public.current_profile_id();
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='غير مصرح بإنشاء جلسة استيراد';
  END IF;
  SELECT j.* INTO v_job FROM public.import_jobs j
   WHERE j.id=p_job_id AND j.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_job.file_hash IS NULL OR v_job.file_size IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='دفعة الاستيراد غير صالحة';
  END IF;
  IF v_job.upload_session_id IS NOT NULL THEN
    SELECT s.* INTO v_session FROM public.import_upload_sessions s
     WHERE s.id=v_job.upload_session_id AND s.organization_id=v_org;
    IF FOUND THEN RETURN to_jsonb(v_session); END IF;
  END IF;
  INSERT INTO public.import_upload_sessions(
    organization_id,import_job_id,profile_id,profile_version,created_by,file_name,file_type,file_size,
    file_hash,period_key,chunk_size_bytes,total_chunks,status,retention_expires_at,raw_file_retained
  )
  VALUES(
    v_org,v_job.id,v_job.profile_id,v_job.profile_version,v_profile,coalesce(v_job.file_name,'import.csv'),
    lower(coalesce(nullif(split_part(coalesce(v_job.file_name,''),'.',2),''),'unknown')),
    v_job.file_size,v_job.file_hash,v_job.period_key,4194304,
    ceil(v_job.file_size::numeric/4194304)::integer,'created',now()+interval '30 days',false
  )
  RETURNING * INTO v_session;
  UPDATE public.import_jobs SET upload_session_id=v_session.id,retention_expires_at=v_session.retention_expires_at,raw_file_retained=false
   WHERE id=v_job.id;
  RETURN to_jsonb(v_session);
END;
$$;
REVOKE ALL ON FUNCTION public.create_import_upload_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_import_upload_session(uuid) TO authenticated;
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
  SELECT c.* INTO v_existing FROM public.import_upload_chunks c
   WHERE c.session_id=p_session_id AND c.chunk_number=p_chunk_number;
  IF FOUND THEN
    IF v_existing.byte_offset<>p_byte_offset OR v_existing.byte_size<>p_byte_size OR v_existing.chunk_hash<>p_chunk_hash THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تعارض في بصمة شريحة سبق التحقق منها';
    END IF;
  ELSE
    INSERT INTO public.import_upload_chunks(session_id,organization_id,chunk_number,byte_offset,byte_size,chunk_hash)
    VALUES(p_session_id,v_org,p_chunk_number,p_byte_offset,p_byte_size,p_chunk_hash);
  END IF;
  SELECT count(*)::integer INTO v_verified FROM public.import_upload_chunks c WHERE c.session_id=p_session_id;
  UPDATE public.import_upload_sessions
     SET verified_chunks=v_verified,
         status=CASE WHEN v_verified=total_chunks THEN 'uploaded' ELSE 'uploading' END,
         updated_at=now()
   WHERE id=p_session_id;
  RETURN jsonb_build_object('session_id',p_session_id,'verified_chunks',v_verified,'total_chunks',v_session.total_chunks,'complete',v_verified=v_session.total_chunks);
END;
$$;
REVOKE ALL ON FUNCTION public.record_import_upload_chunk(uuid,integer,bigint,integer,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_import_upload_chunk(uuid,integer,bigint,integer,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.find_import_duplicate(
  p_file_hash text, p_profile_id uuid DEFAULT NULL, p_period_key text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_profile uuid;
  v_period text := nullif(left(coalesce(p_period_key,''),120),'');
  v_jobs jsonb;
  v_snapshots jsonb;
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='غير مصرح بالتحقق من تكرار الاستيراد';
  END IF;
  IF coalesce(p_file_hash,'') !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بصمة ملف الاستيراد غير صالحة';
  END IF;
  IF p_profile_id IS NULL THEN
    SELECT ip.id INTO v_profile FROM public.import_profiles ip
     WHERE ip.organization_id=v_org AND ip.profile_name='Unified CSV' AND ip.status='active'
     ORDER BY ip.version DESC LIMIT 1;
  ELSE
    SELECT ip.id INTO v_profile FROM public.import_profiles ip
     WHERE ip.id=p_profile_id AND ip.organization_id=v_org AND ip.status='active';
    IF v_profile IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الملف التعريفي غير نشط أو لا يتبع المؤسسة'; END IF;
  END IF;
  IF v_profile IS NULL THEN RETURN jsonb_build_object('duplicate',false,'profile_id',NULL,'jobs','[]'::jsonb,'snapshots','[]'::jsonb); END IF;

  SELECT coalesce(jsonb_agg(to_jsonb(j) ORDER BY j.created_at DESC),'[]'::jsonb) INTO v_jobs
    FROM (
      SELECT id,file_name,file_hash,file_size,status,total_rows,processed_rows,success_rows,failed_rows,
             data_quality_score,error_summary,created_at,completed_at,upload_session_id
        FROM public.import_jobs
       WHERE organization_id=v_org AND profile_id=v_profile AND file_hash=p_file_hash
         AND period_key IS NOT DISTINCT FROM v_period
       ORDER BY created_at DESC LIMIT 20
    ) j;
  SELECT coalesce(jsonb_agg(to_jsonb(s) ORDER BY s.snapshot_version DESC),'[]'::jsonb) INTO v_snapshots
    FROM (
      SELECT id,source_import_job_id,source_file_hash,source_file_name,period_key,snapshot_version,
             row_count,data_quality_score,status,created_at
        FROM public.onyx_snapshots
       WHERE organization_id=v_org AND profile_id=v_profile AND source_file_hash=p_file_hash
         AND period_key IS NOT DISTINCT FROM v_period
       ORDER BY snapshot_version DESC LIMIT 20
    ) s;
  RETURN jsonb_build_object(
    'duplicate',jsonb_array_length(v_jobs)>0 OR jsonb_array_length(v_snapshots)>0,
    'profile_id',v_profile,'period_key',v_period,'jobs',v_jobs,'snapshots',v_snapshots
  );
END;
$$;
REVOKE ALL ON FUNCTION public.find_import_duplicate(text,uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.find_import_duplicate(text,uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.finalize_import_job(p_job_id uuid, p_duplicate_action text)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_job public.import_jobs%ROWTYPE;
  v_quality jsonb;
  v_profile public.import_profiles%ROWTYPE;
  v_score integer;
  v_status text;
  v_snapshot uuid;
  v_prior_snapshot uuid;
  v_snapshot_version integer;
  v_rows integer;
  v_old_rows integer := 0;
  v_new_rows integer := 0;
  v_conflicts integer := 0;
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_policy text := 'manual_review';
  v_matching_key text := 'item_code';
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='غير مصرح بإنهاء الاستيراد';
  END IF;
  IF coalesce(p_duplicate_action,'') NOT IN ('ignore','replace','merge','new_version') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='إجراء النسخة المكررة غير صالح';
  END IF;
  SELECT j.* INTO v_job FROM public.import_jobs j WHERE j.id=p_job_id AND j.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='دفعة الاستيراد غير موجودة'; END IF;
  IF v_job.status IN ('completed','completed_with_warnings','rejected','manual_review','ignored_duplicate') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='دفعة الاستيراد منتهية مسبقاً';
  END IF;
  IF v_job.profile_id IS NOT NULL THEN
    SELECT ip.* INTO v_profile FROM public.import_profiles ip
     WHERE ip.id=v_job.profile_id AND ip.organization_id=v_org;
    IF FOUND THEN v_policy:=v_profile.merge_strategy; v_matching_key:=coalesce(nullif(v_profile.matching_key,''),'item_code'); END IF;
  END IF;

  SELECT s.id INTO v_prior_snapshot
    FROM public.onyx_snapshots s
   WHERE s.organization_id=v_org AND s.profile_id=v_job.profile_id
     AND s.period_key IS NOT DISTINCT FROM v_job.period_key
     AND s.status='ready'
   ORDER BY s.snapshot_version DESC LIMIT 1;

  IF p_duplicate_action='ignore' THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.onyx_snapshots s
       WHERE s.organization_id=v_org AND s.profile_id=v_job.profile_id
         AND s.source_file_hash=v_job.file_hash
         AND s.period_key IS NOT DISTINCT FROM v_job.period_key
    ) THEN
      UPDATE public.import_jobs SET status='ignored_duplicate',completed_at=now(),
        error_summary=coalesce(error_summary,'{}'::jsonb)||jsonb_build_object('duplicate_action','ignore','reason','no prior snapshot for this exact file')
       WHERE id=p_job_id;
      RETURN jsonb_build_object('job_id',p_job_id,'status','ignored_duplicate','data_quality_score',0,'snapshot_id',NULL,'review_required',false,'duplicate_action','ignore');
    END IF;
    UPDATE public.import_jobs SET status='ignored_duplicate',completed_at=now(),
      error_summary=coalesce(error_summary,'{}'::jsonb)||jsonb_build_object('duplicate_action','ignore','reason','matching hash/profile/period already imported')
     WHERE id=p_job_id;
    RETURN jsonb_build_object('job_id',p_job_id,'status','ignored_duplicate','data_quality_score',coalesce(v_job.data_quality_score,0),'snapshot_id',v_prior_snapshot,'review_required',false,'duplicate_action','ignore');
  END IF;

  v_quality := public.calculate_import_job_quality(p_job_id);
  v_score := coalesce((v_quality->>'score')::integer,0);
  v_rows := coalesce((v_quality->>'total_rows')::integer,0);
  IF v_score<50 OR v_rows=0 THEN v_status:='rejected';
  ELSIF v_score<75 THEN v_status:='manual_review';
  ELSE v_status:='completed'; END IF;
  UPDATE public.import_jobs
     SET status=v_status,processed_rows=v_rows,
         success_rows=(SELECT count(*) FROM public.import_job_rows r WHERE r.import_job_id=p_job_id AND r.status<>'rejected'),
         failed_rows=(SELECT count(*) FROM public.import_job_rows r WHERE r.import_job_id=p_job_id AND r.status='rejected'),
         data_quality_score=v_score,quality_breakdown=coalesce(v_quality->'components','{}'::jsonb),
         review_required=(v_score>=50 AND v_score<75),
         error_summary=coalesce(error_summary,'{}'::jsonb)||jsonb_build_object('quality_label',v_quality->>'label','quality_components',v_quality->'components','no_raw_file_retained',true,'duplicate_action',p_duplicate_action),
         completed_at=CASE WHEN v_status='rejected' THEN now() ELSE completed_at END
   WHERE id=p_job_id;
  IF v_status<>'completed' THEN
    RETURN jsonb_build_object('job_id',v_job.id,'status',v_status,'data_quality_score',v_score,'quality',v_quality,'snapshot_id',NULL,'review_required',v_status='manual_review','duplicate_action',p_duplicate_action);
  END IF;

  IF p_duplicate_action='replace' AND v_job.file_hash IS NOT NULL THEN
    UPDATE public.onyx_snapshots SET status='archived'
     WHERE organization_id=v_org AND profile_id=v_job.profile_id
       AND period_key IS NOT DISTINCT FROM v_job.period_key
       AND source_file_hash=v_job.file_hash AND status='ready';
  END IF;

  IF p_duplicate_action='merge' AND v_prior_snapshot IS NOT NULL THEN
    SELECT count(*)::integer INTO v_conflicts
      FROM public.import_job_rows incoming
      JOIN public.onyx_snapshot_rows existing
        ON existing.snapshot_id=v_prior_snapshot
       AND existing.canonical_key=nullif(btrim(coalesce(incoming.data->>v_matching_key,'')),'')
     WHERE incoming.import_job_id=p_job_id AND incoming.status<>'rejected';
    IF v_policy='manual_review' AND v_conflicts>0 THEN
      UPDATE public.import_jobs SET status='manual_review',review_required=true,completed_at=now(),
        error_summary=coalesce(error_summary,'{}'::jsonb)||jsonb_build_object('merge_conflicts',v_conflicts,'reason','manual review required before merging canonical-key conflicts')
       WHERE id=p_job_id;
      RETURN jsonb_build_object('job_id',v_job.id,'status','manual_review','data_quality_score',v_score,'snapshot_id',NULL,'review_required',true,'merge_conflicts',v_conflicts,'duplicate_action','merge');
    END IF;
  ELSE
    v_prior_snapshot:=NULL;
  END IF;

  SELECT coalesce(max(s.snapshot_version),0)+1 INTO v_snapshot_version
    FROM public.onyx_snapshots s
   WHERE s.organization_id=v_org AND s.profile_id=v_job.profile_id
     AND s.period_key IS NOT DISTINCT FROM v_job.period_key;
  INSERT INTO public.onyx_snapshots(
    organization_id,source_import_job_id,profile_id,profile_version,snapshot_version,period_key,
    source_file_hash,source_file_name,report_type,row_count,data_quality_score,quality_breakdown,status,created_by
  )
  VALUES(
    v_org,v_job.id,v_job.profile_id,coalesce(v_job.profile_version,1),v_snapshot_version,v_job.period_key,
    coalesce(v_job.file_hash,repeat('0',64)),v_job.file_name,coalesce(v_profile.report_type,v_job.job_type,'import'),
    v_rows,v_score,coalesce(v_quality->'components','{}'::jsonb),'building',v_actor
  )
  RETURNING id INTO v_snapshot;

  IF v_prior_snapshot IS NOT NULL THEN
    INSERT INTO public.onyx_snapshot_rows(organization_id,snapshot_id,row_number,canonical_key,row_hash,status,data,errors)
    SELECT v_org,v_snapshot,row_number,canonical_key,row_hash,status,data,errors
      FROM public.onyx_snapshot_rows old_rows
     WHERE old_rows.snapshot_id=v_prior_snapshot
       AND (
         v_policy IN ('existing_wins','reject_row','manual_review')
         OR old_rows.canonical_key IS NULL
         OR NOT EXISTS (
           SELECT 1 FROM public.import_job_rows incoming
            WHERE incoming.import_job_id=p_job_id AND incoming.status<>'rejected'
              AND nullif(btrim(coalesce(incoming.data->>v_matching_key,'')),'')=old_rows.canonical_key
         )
       )
     ORDER BY old_rows.row_number;
    GET DIAGNOSTICS v_old_rows = ROW_COUNT;
  END IF;

  INSERT INTO public.onyx_snapshot_rows(organization_id,snapshot_id,row_number,canonical_key,row_hash,status,data,errors)
  SELECT v_org,v_snapshot,
         v_old_rows+row_number,
         nullif(btrim(coalesce(incoming.data->>v_matching_key,'')),''),
         md5(incoming.data::text),incoming.status,coalesce(incoming.data,'{}'::jsonb),coalesce(incoming.errors,'[]'::jsonb)
    FROM public.import_job_rows incoming
   WHERE incoming.import_job_id=p_job_id AND incoming.status<>'rejected'
     AND (
       v_prior_snapshot IS NULL
       OR v_policy IN ('incoming_wins','auto_accept')
       OR NOT EXISTS (
         SELECT 1 FROM public.onyx_snapshot_rows old_rows
          WHERE old_rows.snapshot_id=v_prior_snapshot
            AND old_rows.canonical_key=nullif(btrim(coalesce(incoming.data->>v_matching_key,'')),'')
       )
     )
   ORDER BY incoming.row_number;
  GET DIAGNOSTICS v_new_rows = ROW_COUNT;

  UPDATE public.onyx_snapshots
     SET status='ready',row_count=v_old_rows+v_new_rows
   WHERE id=v_snapshot;
  RETURN jsonb_build_object(
    'job_id',v_job.id,'status','completed','data_quality_score',v_score,'quality',v_quality,
    'snapshot_id',v_snapshot,'snapshot_version',v_snapshot_version,'row_count',v_old_rows+v_new_rows,
    'review_required',false,'duplicate_action',p_duplicate_action,'merge_conflicts',v_conflicts
  );
END;
$$;
REVOKE ALL ON FUNCTION public.finalize_import_job(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalize_import_job(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.finalize_import_job(p_job_id uuid)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
BEGIN
  RETURN public.finalize_import_job(p_job_id,'new_version');
END;
$$;
REVOKE ALL ON FUNCTION public.finalize_import_job(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.finalize_import_job(uuid) TO authenticated;
CREATE OR REPLACE FUNCTION public.create_central_synonym(
  p_source_header text, p_canonical_field text, p_profile_id uuid DEFAULT NULL, p_locale text DEFAULT 'ar'
)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_row public.central_synonym_dictionary%ROWTYPE;
  v_source text := btrim(coalesce(p_source_header,''));
  v_canonical text := btrim(coalesce(p_canonical_field,''));
  v_locale text := coalesce(nullif(btrim(p_locale),''),'ar');
BEGIN
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='إذن تعديل قاموس المرادفات مطلوب';
  END IF;
  IF v_source='' OR length(v_source)>200 OR v_canonical !~ '^[a-z][a-z0-9_]{0,79}$' OR length(v_locale)>16 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='بيانات المرادف غير صالحة';
  END IF;
  IF p_profile_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.import_profiles ip WHERE ip.id=p_profile_id AND ip.organization_id=v_org
  ) THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='الملف التعريفي لا يتبع المؤسسة'; END IF;
  INSERT INTO public.central_synonym_dictionary(
    organization_id,profile_id,source_header,normalized_header,canonical_field,locale,created_by
  ) VALUES(
    v_org,p_profile_id,v_source,public.normalize_arabic_search(v_source),v_canonical,v_locale,v_actor
  )
  ON CONFLICT (organization_id,coalesce(profile_id,'00000000-0000-0000-0000-000000000000'::uuid),normalized_header,locale)
  DO UPDATE SET canonical_field=excluded.canonical_field,source_header=excluded.source_header,updated_at=now()
  RETURNING * INTO v_row;
  RETURN to_jsonb(v_row);
END;
$$;
REVOKE ALL ON FUNCTION public.create_central_synonym(text,text,uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_central_synonym(text,text,uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.default_order_item_approval_snapshot()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $$
BEGIN
  NEW.requested_quantity := coalesce(NEW.requested_quantity,NEW.quantity);
  NEW.approved_quantity := coalesce(NEW.approved_quantity,NEW.quantity);
  NEW.approved_unit_price := coalesce(NEW.approved_unit_price,NEW.unit_price_snapshot);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS order_items_default_approval_snapshot ON public.order_items;
CREATE TRIGGER order_items_default_approval_snapshot
  BEFORE INSERT ON public.order_items
  FOR EACH ROW EXECUTE FUNCTION public.default_order_item_approval_snapshot();

-- SOURCE: 20261009080000_order_review_workflow.sql
ALTER TABLE public.order_items
  ADD COLUMN IF NOT EXISTS proposed_quantity numeric(15,3),
  ADD COLUMN IF NOT EXISTS proposed_unit_price numeric(15,2),
  ADD COLUMN IF NOT EXISTS proposed_price_reason text;
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.order_items'::regclass AND conname='order_items_proposed_quantity_check') THEN
    ALTER TABLE public.order_items ADD CONSTRAINT order_items_proposed_quantity_check
      CHECK (proposed_quantity IS NULL OR (proposed_quantity > 0 AND proposed_quantity <= 10000));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid='public.order_items'::regclass AND conname='order_items_proposed_price_check') THEN
    ALTER TABLE public.order_items ADD CONSTRAINT order_items_proposed_price_check
      CHECK (proposed_unit_price IS NULL OR (proposed_unit_price >= 0 AND proposed_unit_price < 1000000000000));
  END IF;
END $$;
CREATE OR REPLACE FUNCTION public.block_unapproved_order_confirmation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status='confirmed' AND (
    coalesce(NEW.quantity_review_required,false)
    OR EXISTS (
      SELECT 1 FROM public.order_items oi
       WHERE oi.order_id=NEW.id
         AND (oi.proposed_quantity IS NOT NULL OR oi.proposed_unit_price IS NOT NULL)
    )
  ) THEN
    RAISE EXCEPTION USING ERRCODE='22023',
      MESSAGE='يجب اعتماد كل الكميات والأسعار المقترحة قبل تأكيد الطلب';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.block_unapproved_order_confirmation() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS orders_block_unapproved_confirmation ON public.orders;
CREATE TRIGGER orders_block_unapproved_confirmation
  BEFORE UPDATE OF status ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.block_unapproved_order_confirmation();
CREATE OR REPLACE FUNCTION public.set_payment_request_after_confirmation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status='confirmed' AND OLD.status IS DISTINCT FROM NEW.status THEN
    NEW.customer_confirmed_at:=pg_catalog.now();
    NEW.customer_payment_requested_at:=pg_catalog.now();
    NEW.payment_request_status:='requested';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.set_payment_request_after_confirmation() FROM PUBLIC,anon,authenticated;
DROP TRIGGER IF EXISTS orders_set_payment_request_on_confirmation ON public.orders;
CREATE TRIGGER orders_set_payment_request_on_confirmation
  BEFORE UPDATE OF status ON public.orders
  FOR EACH ROW EXECUTE FUNCTION public.set_payment_request_after_confirmation();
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
  IF v_order.status NOT IN ('pending','draft') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='مراجعة الكميات مسموحة قبل تأكيد الطلب فقط';
  END IF;
  IF p_action='discard' THEN
    UPDATE public.order_items
       SET proposed_quantity=NULL,proposed_unit_price=NULL,proposed_price_reason=NULL
     WHERE order_id=v_order.id;
    UPDATE public.orders SET quantity_review_required=false,updated_at=pg_catalog.now() WHERE id=v_order.id;
    INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,new_value)
    VALUES(v_org,v_actor,'order.review.discarded','order',v_order.id,jsonb_build_object('order_id',v_order.id));
    RETURN jsonb_build_object('order_id',v_order.id,'action','discard','quantity_review_required',false);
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

-- SOURCE: 20261009090000_onyx_deterministic_analytics.sql
CREATE OR REPLACE FUNCTION public.get_onyx_snapshot_analytics(p_snapshot_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_snapshot public.onyx_snapshots%ROWTYPE;
  v_metrics jsonb;
  v_distribution jsonb;
  v_top_items jsonb;
  v_top_customers jsonb;
BEGIN
  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='غير مصرح بقراءة تحليلات Onyx';
  END IF;
  SELECT s.* INTO v_snapshot
    FROM public.onyx_snapshots s
   WHERE s.id=p_snapshot_id AND s.organization_id=v_org AND s.status='ready';
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='لقطة Onyx غير موجودة أو غير معتمدة';
  END IF;

  SELECT jsonb_build_object(
    'row_count',count(*)::bigint,
    'unique_keys',count(DISTINCT nullif(btrim(coalesce(r.canonical_key,'')),''))::bigint,
    'valid_rows',count(*) FILTER (WHERE r.status IN ('valid','warning'))::bigint,
    'rejected_rows',count(*) FILTER (WHERE r.status='rejected')::bigint,
    'warning_rows',count(*) FILTER (WHERE r.status='warning')::bigint,
    'quantity_total',coalesce(sum(CASE WHEN coalesce(r.data->>'quantity','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (r.data->>'quantity')::numeric ELSE 0 END),0),
    'revenue_total',coalesce(sum(CASE WHEN coalesce(r.data->>'revenue','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (r.data->>'revenue')::numeric ELSE 0 END),0),
    'sales_total',coalesce(sum(CASE WHEN coalesce(r.data->>'sales','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (r.data->>'sales')::numeric ELSE 0 END),0),
    'customer_count',count(DISTINCT nullif(btrim(coalesce(r.data->>'customer_code','')),''))::bigint,
    'supplier_count',count(DISTINCT nullif(btrim(coalesce(r.data->>'supplier_code','')),''))::bigint,
    'item_count',count(DISTINCT nullif(btrim(coalesce(r.data->>'item_code',r.canonical_key,'')),''))::bigint,
    'snapshot_row_count',v_snapshot.row_count,
    'dqs',v_snapshot.data_quality_score
  ) INTO v_metrics
  FROM public.onyx_snapshot_rows r
  WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org;

  SELECT coalesce(jsonb_agg(jsonb_build_object('status',x.status,'count',x.row_count) ORDER BY x.status),'[]'::jsonb)
    INTO v_distribution
    FROM (SELECT r.status,count(*)::bigint AS row_count
            FROM public.onyx_snapshot_rows r
           WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org
           GROUP BY r.status) x;

  SELECT coalesce(jsonb_agg(jsonb_build_object('item_code',x.item_code,'name',x.product_name,'quantity',x.quantity,'revenue',x.revenue) ORDER BY x.revenue DESC,x.quantity DESC,x.item_code),'[]'::jsonb)
    INTO v_top_items
    FROM (
      SELECT nullif(btrim(coalesce(r.data->>'item_code',r.canonical_key,'')),'') AS item_code,
             nullif(btrim(coalesce(r.data->>'product_name',r.data->>'name','')),'') AS product_name,
             sum(CASE WHEN coalesce(r.data->>'quantity','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (r.data->>'quantity')::numeric ELSE 0 END) AS quantity,
             sum(CASE WHEN coalesce(r.data->>'revenue','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (r.data->>'revenue')::numeric ELSE 0 END) AS revenue
        FROM public.onyx_snapshot_rows r
       WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org
         AND nullif(btrim(coalesce(r.data->>'item_code',r.canonical_key,'')),'') IS NOT NULL
       GROUP BY 1,2
       ORDER BY revenue DESC,quantity DESC,item_code
       LIMIT 10
    ) x;

  SELECT coalesce(jsonb_agg(jsonb_build_object('customer_code',x.customer_code,'revenue',x.revenue,'quantity',x.quantity) ORDER BY x.revenue DESC,x.customer_code),'[]'::jsonb)
    INTO v_top_customers
    FROM (
      SELECT nullif(btrim(coalesce(r.data->>'customer_code','')),'') AS customer_code,
             sum(CASE WHEN coalesce(r.data->>'revenue','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (r.data->>'revenue')::numeric ELSE 0 END) AS revenue,
             sum(CASE WHEN coalesce(r.data->>'quantity','') ~ '^-?[0-9]+([.][0-9]+)?$' THEN (r.data->>'quantity')::numeric ELSE 0 END) AS quantity
        FROM public.onyx_snapshot_rows r
       WHERE r.snapshot_id=v_snapshot.id AND r.organization_id=v_org
         AND nullif(btrim(coalesce(r.data->>'customer_code','')),'') IS NOT NULL
       GROUP BY 1
       ORDER BY revenue DESC,customer_code
       LIMIT 10
    ) x;

  RETURN jsonb_build_object(
    'snapshot',jsonb_build_object(
      'id',v_snapshot.id,'version',v_snapshot.snapshot_version,'file_name',v_snapshot.source_file_name,
      'file_hash',v_snapshot.source_file_hash,'report_type',v_snapshot.report_type,
      'created_at',v_snapshot.created_at,'data_quality_score',v_snapshot.data_quality_score,
      'quality_breakdown',v_snapshot.quality_breakdown
    ),
    'metrics',v_metrics,
    'status_distribution',v_distribution,
    'top_items',v_top_items,
    'top_customers',v_top_customers,
    'forecast_status','Forecast Unavailable: Insufficient Historical Data',
    'forecast_reason','لقطة واحدة لا توفر تاريخًا كافيًا لإسناد توقع زمني موثوق.'
  );
END;
$$;
REVOKE ALL ON FUNCTION public.get_onyx_snapshot_analytics(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_onyx_snapshot_analytics(uuid) TO authenticated;
CREATE INDEX IF NOT EXISTS onyx_snapshot_rows_org_status_idx
  ON public.onyx_snapshot_rows(organization_id,snapshot_id,status);
CREATE INDEX IF NOT EXISTS onyx_snapshot_rows_item_key_idx
  ON public.onyx_snapshot_rows(snapshot_id,canonical_key);

-- SOURCE: 20261009100000_customer_price_privacy.sql
CREATE OR REPLACE FUNCTION public.validate_checkout_cart(p_items jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_preview jsonb;
  v_items jsonb;
  v_safe_items jsonb;
BEGIN
  -- The internal calculator still validates product identity, price rules, tenant and quantity.
  -- Only safe display metadata leaves this function; no unit prices, line totals or overall total.
  v_preview := public.preview_order_pricing(p_items);
  v_items := coalesce(v_preview->'items','[]'::jsonb);
  IF pg_catalog.jsonb_typeof(v_items)<>'array' OR pg_catalog.jsonb_array_length(v_items)<1 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='تعذر التحقق من أصناف السلة';
  END IF;
  SELECT pg_catalog.jsonb_agg(
    pg_catalog.jsonb_build_object(
      'product_id',line.value->'product_id',
      'name',line.value->'name',
      'item_code',line.value->'item_code',
      'unit',line.value->'unit',
      'quantity',line.value->'quantity'
    ) ORDER BY line.ordinality
  )
  INTO v_safe_items
  FROM pg_catalog.jsonb_array_elements(v_items) WITH ORDINALITY AS line(value,ordinality);

  RETURN pg_catalog.jsonb_build_object(
    'valid',true,
    'items',coalesce(v_safe_items,'[]'::jsonb),
    'item_count',pg_catalog.jsonb_array_length(v_items),
    'currency',coalesce(v_preview->>'currency','YER'),
    'pricing_verified',true
  );
END;
$$;
REVOKE ALL ON FUNCTION public.validate_checkout_cart(jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.validate_checkout_cart(jsonb) TO authenticated;
REVOKE ALL ON FUNCTION public.preview_order_pricing(jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.preview_order_pricing(jsonb) TO service_role;
CREATE OR REPLACE FUNCTION public.submit_customer_order(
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
  v_result jsonb;
BEGIN
  -- place_order performs the actual server pricing, credit, idempotency and inventory transaction.
  -- This facade deliberately drops total_amount and all line-level monetary values from the customer response.
  v_result := public.place_order(
    _items,_notes,_business_name,_contact_name,_phone,_payment_terms,_idempotency_key
  );
  RETURN pg_catalog.jsonb_build_object(
    'id',v_result->'id',
    'order_number',v_result->'order_number',
    'status','pending',
    'payment_terms',v_result->'payment_terms',
    'idempotent_replay',coalesce((v_result->>'idempotent_replay')::boolean,false)
  );
END;
$$;
REVOKE ALL ON FUNCTION public.submit_customer_order(jsonb,text,text,text,text,text,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.submit_customer_order(jsonb,text,text,text,text,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.place_order(jsonb,text,text,text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.place_order(jsonb,text,text,text,text,text,text) TO service_role;
COMMENT ON FUNCTION public.validate_checkout_cart(jsonb) IS
  'Customer-facing non-financial validation only. Never returns unit prices or totals.';
COMMENT ON FUNCTION public.submit_customer_order(jsonb,text,text,text,text,text,text) IS
  'Customer-facing order command. Monetary values are recalculated on the server and excluded from the response.';

-- SOURCE: 20261009110000_pricing_rule_management_audit.sql
CREATE OR REPLACE FUNCTION public.audit_pricing_rule_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_organization_id uuid;
  v_rule_id uuid;
  v_old_value jsonb;
  v_new_value jsonb;
  v_action text;
BEGIN
  IF TG_OP = 'DELETE' THEN
    v_organization_id := OLD.organization_id;
    v_rule_id := OLD.id;
    v_old_value := pg_catalog.to_jsonb(OLD);
    v_new_value := NULL;
    v_action := 'pricing_rule.deleted';
  ELSIF TG_OP = 'INSERT' THEN
    v_organization_id := NEW.organization_id;
    v_rule_id := NEW.id;
    v_old_value := NULL;
    v_new_value := pg_catalog.to_jsonb(NEW);
    v_action := 'pricing_rule.created';
  ELSE
    v_organization_id := NEW.organization_id;
    v_rule_id := NEW.id;
    v_old_value := pg_catalog.to_jsonb(OLD);
    v_new_value := pg_catalog.to_jsonb(NEW);
    v_action := 'pricing_rule.updated';
  END IF;

  INSERT INTO public.audit_logs (
    organization_id, actor_id, action, entity_type, entity_id, old_value, new_value, created_at
  ) VALUES (
    v_organization_id, public.current_profile_id(), v_action, 'pricing_rule',
    v_rule_id, v_old_value, v_new_value, pg_catalog.now()
  );

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.audit_pricing_rule_changes() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS pricing_rules_audit_mutations ON public.pricing_rules;
CREATE TRIGGER pricing_rules_audit_mutations
  AFTER INSERT OR UPDATE OR DELETE ON public.pricing_rules
  FOR EACH ROW EXECUTE FUNCTION public.audit_pricing_rule_changes();

-- SOURCE: 20261009120000_order_price_column_privacy.sql
REVOKE SELECT ON TABLE public.orders, public.order_items FROM PUBLIC, anon, authenticated;
GRANT SELECT (
  id,
  organization_id,
  customer_id,
  order_number,
  status,
  total_items,
  notes,
  created_at,
  quantity_review_required,
  customer_adjustment_note,
  customer_payment_requested_at,
  customer_confirmed_at,
  payment_request_status
) ON TABLE public.orders TO authenticated;
GRANT SELECT (
  id,
  order_id,
  product_id,
  item_code,
  product_name_snapshot,
  unit_snapshot,
  quantity,
  requested_quantity,
  approved_quantity,
  created_at
) ON TABLE public.order_items TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_staff_orders()
RETURNS SETOF public.orders
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff role required for order access';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization is required';
  END IF;

  RETURN QUERY
    SELECT o.*
      FROM public.orders o
     WHERE o.organization_id=v_org
     ORDER BY o.created_at DESC, o.id;
END;
$$;
REVOKE ALL ON FUNCTION public.fetch_staff_orders() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_orders() TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_staff_order_items(p_order_id uuid)
RETURNS SETOF public.order_items
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff role required for order-line access';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization is required';
  END IF;

  IF NOT EXISTS (
    SELECT 1
      FROM public.orders o
     WHERE o.id=p_order_id
       AND o.organization_id=v_org
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='order is outside the active staff organization';
  END IF;

  RETURN QUERY
    SELECT oi.*
      FROM public.order_items oi
      JOIN public.orders o ON o.id=oi.order_id
     WHERE o.id=p_order_id
       AND o.organization_id=v_org
     ORDER BY oi.created_at, oi.id;
END;
$$;
REVOKE ALL ON FUNCTION public.fetch_staff_order_items(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_order_items(uuid) TO authenticated;
COMMENT ON FUNCTION public.fetch_staff_orders() IS
  'Staff-only, active-profile, tenant-bound read path for full order rows. Customers may select only granted non-financial order columns.';
COMMENT ON FUNCTION public.fetch_staff_order_items(uuid) IS
  'Staff-only, active-profile, tenant-bound read path for full order-line rows. Customers may select only granted non-financial order columns.';
DO $$
BEGIN
  IF has_column_privilege('authenticated','public.orders','total_amount','SELECT')
     OR has_column_privilege('authenticated','public.order_items','unit_price_snapshot','SELECT')
     OR has_column_privilege('authenticated','public.order_items','line_total','SELECT')
     OR has_column_privilege('authenticated','public.order_items','approved_unit_price','SELECT') THEN
    RAISE EXCEPTION 'Customer order-price column privacy grants are too broad';
  END IF;

  IF NOT has_column_privilege('authenticated','public.orders','status','SELECT')
     OR NOT has_column_privilege('authenticated','public.order_items','quantity','SELECT') THEN
    RAISE EXCEPTION 'Required non-financial customer order columns are missing SELECT grants';
  END IF;
END;
$$;

-- SOURCE: 20261009130000_customer_invoice_column_privacy.sql
REVOKE SELECT ON TABLE public.customer_invoices, public.customer_invoice_items, public.customer_payments
  FROM PUBLIC, anon, authenticated;
GRANT SELECT (
  id,
  organization_id,
  customer_id,
  order_id,
  invoice_number,
  status,
  issued_at,
  due_at,
  currency,
  created_at
) ON TABLE public.customer_invoices TO authenticated;
GRANT SELECT (
  id,
  invoice_id,
  product_id,
  item_code,
  description,
  unit,
  quantity,
  created_at
) ON TABLE public.customer_invoice_items TO authenticated;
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
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='authenticated customer required for account statement';
  END IF;

  SELECT c.id, c.organization_id INTO v_customer, v_org
    FROM public.customers c
   WHERE c.profile_id=v_profile
   ORDER BY c.created_at, c.id
   LIMIT 1;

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
REVOKE ALL ON FUNCTION public.get_customer_account_statement() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_account_statement() TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_staff_finance_data()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_invoices jsonb;
  v_payments jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff role required for finance data';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization is required';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',i.id,
    'organization_id',i.organization_id,
    'customer_id',i.customer_id,
    'order_id',i.order_id,
    'invoice_number',i.invoice_number,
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
       WHERE ci.organization_id=v_org
       ORDER BY ci.issued_at DESC, ci.id
       LIMIT 500
    ) i;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',p.id,
    'organization_id',p.organization_id,
    'customer_id',p.customer_id,
    'invoice_id',p.invoice_id,
    'amount',p.amount,
    'paid_at',p.paid_at,
    'payment_method',p.payment_method
  ) ORDER BY p.paid_at DESC),'[]'::jsonb)
    INTO v_payments
    FROM (
      SELECT cp.*
        FROM public.customer_payments cp
       WHERE cp.organization_id=v_org
       ORDER BY cp.paid_at DESC, cp.id
       LIMIT 1000
    ) p;

  RETURN jsonb_build_object('invoices',v_invoices,'payments',v_payments);
END;
$$;
REVOKE ALL ON FUNCTION public.fetch_staff_finance_data() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_finance_data() TO authenticated;
DO $$
BEGIN
  IF has_column_privilege('authenticated','public.customer_invoices','total_amount','SELECT')
     OR has_column_privilege('authenticated','public.customer_invoices','subtotal','SELECT')
     OR has_column_privilege('authenticated','public.customer_invoice_items','unit_price','SELECT')
     OR has_column_privilege('authenticated','public.customer_invoice_items','line_total','SELECT')
     OR has_column_privilege('authenticated','public.customer_payments','amount','SELECT') THEN
    RAISE EXCEPTION 'Customer invoice/payment amount privacy grants are too broad';
  END IF;

  IF NOT has_column_privilege('authenticated','public.customer_invoices','invoice_number','SELECT')
     OR NOT has_column_privilege('authenticated','public.customer_invoice_items','quantity','SELECT') THEN
    RAISE EXCEPTION 'Required non-financial invoice display columns are missing SELECT grants';
  END IF;
END;
$$;
COMMENT ON FUNCTION public.get_customer_account_statement() IS
  'Returns only the authenticated customer own account statement, including financial amounts authorized for that statement surface.';
COMMENT ON FUNCTION public.fetch_staff_finance_data() IS
  'Returns financial invoice and payment rows only for the active staff profile organization.';

-- SOURCE: 20261009140000_account_statement_identity_guard.sql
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

  SELECT c.id, c.organization_id INTO v_customer, v_org
    FROM public.customers c
   WHERE c.profile_id=v_profile
   ORDER BY c.created_at, c.id
   LIMIT 1;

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
REVOKE ALL ON FUNCTION public.get_customer_account_statement() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_customer_account_statement() TO authenticated;
COMMENT ON FUNCTION public.get_customer_account_statement() IS
  'Returns the authenticated active customer own account statement, including financial amounts authorized for that statement surface.';

-- SOURCE: 20261009150000_atomic_staff_order_creation.sql
REVOKE INSERT, UPDATE, DELETE ON TABLE public.orders FROM PUBLIC, anon, authenticated;
GRANT UPDATE (status) ON TABLE public.orders TO authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.order_items FROM PUBLIC, anon, authenticated;
CREATE OR REPLACE FUNCTION public.create_staff_order(
  p_customer_id uuid,
  p_items jsonb,
  p_notes text DEFAULT NULL,
  p_idempotency_key text DEFAULT NULL,
  p_payment_terms text DEFAULT 'cash_on_delivery'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_product public.products%ROWTYPE;
  v_order uuid;
  v_order_no text;
  v_key text := nullif(pg_catalog.btrim(coalesce(p_idempotency_key,'')),'');
  v_terms text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_terms,'cash_on_delivery')));
  v_payload_hash text;
  v_existing_hash text;
  v_existing public.orders%ROWTYPE;
  v_line jsonb;
  v_agg record;
  v_product_id uuid;
  v_quantity numeric(15,3);
  v_price numeric(15,2);
  v_line_total numeric(15,2);
  v_total numeric(15,2) := 0;
  v_count integer := 0;
  v_return jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.is_staff() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='staff permission required to create orders';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization is required';
  END IF;

  IF p_customer_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='customer is required';
  END IF;
  IF v_key IS NULL OR pg_catalog.length(v_key)<16 OR pg_catalog.length(v_key)>128
     OR v_key !~ '^[A-Za-z0-9_-]+$' THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='valid idempotency key is required';
  END IF;
  IF v_terms NOT IN ('cash_on_delivery','credit') THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid payment terms';
  END IF;
  IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items)<>'array'
     OR pg_catalog.jsonb_array_length(p_items)<1 OR pg_catalog.jsonb_array_length(p_items)>100 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order must contain between 1 and 100 item rows';
  END IF;
  IF pg_catalog.length(coalesce(p_notes,''))>1000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order notes exceed the allowed length';
  END IF;

  -- Validate product IDs and quantities. Client prices, item codes and product names are ignored.
  FOR v_line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) LOOP
    BEGIN
      v_product_id := (v_line->>'product_id')::uuid;
      v_quantity := (v_line->>'quantity')::numeric;
    EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid product id or quantity';
    END;
    IF v_product_id IS NULL OR v_quantity IS NULL OR v_quantity<>pg_catalog.trunc(v_quantity)
       OR v_quantity<1 OR v_quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='quantity must be an integer between 1 and 10000';
    END IF;
  END LOOP;

  SELECT pg_catalog.md5(pg_catalog.jsonb_build_object(
    'customer_id',p_customer_id::text,
    'items',coalesce((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'product_id',item.product_id::text,'quantity',item.quantity
      ) ORDER BY item.product_id)
      FROM (
        SELECT (entry.value->>'product_id')::uuid AS product_id,
               sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
          FROM pg_catalog.jsonb_array_elements(p_items) AS entry(value)
         GROUP BY (entry.value->>'product_id')::uuid
      ) AS item
    ),'[]'::jsonb),
    'notes',pg_catalog.left(coalesce(p_notes,''),1000),
    'payment_terms',v_terms
  )::text) INTO v_payload_hash;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(v_actor::text || ':' || v_key,0));

  -- A retry with the same key returns the original record only if the normalized payload matches.
  SELECT o.* INTO v_existing
    FROM public.orders o
   WHERE o.organization_id=v_org AND o.created_by=v_actor AND o.idempotency_key=v_key
   LIMIT 1
   FOR UPDATE;
  IF FOUND THEN
    IF v_existing.idempotency_payload_hash IS DISTINCT FROM v_payload_hash THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='idempotency key was already used for a different order payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id',v_existing.id,'organization_id',v_existing.organization_id,'customer_id',v_existing.customer_id,
      'order_number',v_existing.order_number,'status',v_existing.status,'total_amount',v_existing.total_amount,
      'total_items',v_existing.total_items,'notes',v_existing.notes,'created_at',v_existing.created_at,
      'payment_terms',v_existing.payment_terms,'idempotent_replay',true
    );
  END IF;

  SELECT c.* INTO v_customer
    FROM public.customers c
   WHERE c.id=p_customer_id AND c.organization_id=v_org
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer does not belong to the active staff organization';
  END IF;
  IF v_customer.status<>'approved' THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer account must be approved before order creation';
  END IF;
  IF v_terms='credit' AND (
       coalesce(v_customer.credit_limit,0)<=0
       OR coalesce(v_customer.current_balance,0)>=coalesce(v_customer.credit_limit,0)
     ) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='customer has no available credit limit';
  END IF;

  v_order_no := 'ORD-'||pg_catalog.to_char(pg_catalog.now(),'YYMMDD')||'-'||
    pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(pg_catalog.gen_random_uuid()::text,'-',''),1,8));

  INSERT INTO public.orders(
    organization_id,customer_id,order_number,status,notes,created_by,idempotency_key,
    payment_terms,business_name_snapshot,contact_name_snapshot,phone_snapshot,idempotency_payload_hash,
    total_amount,total_items
  )
  VALUES(
    v_org,v_customer.id,v_order_no,'pending',pg_catalog.left(coalesce(p_notes,''),1000),v_actor,v_key,
    v_terms,v_customer.business_name,v_customer.contact_name,v_customer.phone,v_payload_hash,0,0
  )
  RETURNING id INTO v_order;

  FOR v_agg IN
    SELECT (entry.value->>'product_id')::uuid AS product_id,
           sum((entry.value->>'quantity')::numeric)::numeric(15,3) AS quantity
      FROM pg_catalog.jsonb_array_elements(p_items) AS entry(value)
     GROUP BY (entry.value->>'product_id')::uuid
     ORDER BY (entry.value->>'product_id')::uuid
  LOOP
    IF v_agg.quantity>10000 THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='combined quantity for an item exceeds 10000';
    END IF;

    SELECT p.* INTO v_product
      FROM public.products p
     WHERE p.id=v_agg.product_id AND p.organization_id=v_org AND p.status='active'
     FOR SHARE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='product is not active in the staff organization';
    END IF;

    v_price := public.customer_product_unit_price(
      v_product.id,v_org,coalesce(nullif(v_customer.tier,''),'retail'),v_agg.quantity
    );
    v_line_total := pg_catalog.round(v_price*v_agg.quantity,2);

    INSERT INTO public.order_items(
      order_id,product_id,item_code,product_name_snapshot,unit_snapshot,quantity,
      unit_price_snapshot,line_total,requested_quantity,approved_quantity,approved_unit_price
    )
    VALUES(
      v_order,v_product.id,v_product.item_code,v_product.name,v_product.unit,v_agg.quantity,
      v_price,v_line_total,v_agg.quantity,v_agg.quantity,v_price
    );

    v_total := v_total+v_line_total;
    v_count := v_count+1;
  END LOOP;

  IF v_terms='credit' AND coalesce(v_customer.current_balance,0)+v_total>coalesce(v_customer.credit_limit,0) THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='order exceeds available customer credit';
  END IF;

  UPDATE public.orders SET total_amount=v_total,total_items=v_count,updated_at=pg_catalog.now()
   WHERE id=v_order;

  INSERT INTO public.order_status_history(order_id,to_status,changed_by,notes)
  VALUES(v_order,'pending',v_actor,'طلب أنشأه موظف مخوّل');

  INSERT INTO public.audit_logs(organization_id,actor_id,action,entity_type,entity_id,old_value,new_value,created_at)
  VALUES(
    v_org,v_actor,'order.created_by_staff','order',v_order,NULL,
    pg_catalog.jsonb_build_object('customer_id',v_customer.id,'total_items',v_count,'idempotency_key',v_key),
    pg_catalog.now()
  );

  SELECT pg_catalog.jsonb_build_object(
    'id',o.id,'organization_id',o.organization_id,'customer_id',o.customer_id,
    'order_number',o.order_number,'status',o.status,'total_amount',o.total_amount,
    'total_items',o.total_items,'notes',o.notes,'created_at',o.created_at,
    'payment_terms',o.payment_terms,'idempotent_replay',false
  ) INTO v_return FROM public.orders o WHERE o.id=v_order;
  RETURN v_return;
END;
$$;
REVOKE ALL ON FUNCTION public.create_staff_order(uuid,jsonb,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_staff_order(uuid,jsonb,text,text,text) TO authenticated;
DO $$
BEGIN
  IF has_table_privilege('authenticated','public.orders','INSERT')
     OR has_column_privilege('authenticated','public.orders','total_amount','UPDATE')
     OR has_table_privilege('authenticated','public.order_items','INSERT')
     OR has_column_privilege('authenticated','public.order_items','unit_price_snapshot','UPDATE')
     OR has_column_privilege('authenticated','public.order_items','line_total','UPDATE') THEN
    RAISE EXCEPTION 'Direct authenticated order creation or financial writes remain enabled';
  END IF;
  IF NOT has_column_privilege('authenticated','public.orders','status','UPDATE') THEN
    RAISE EXCEPTION 'Order status update permission required by guarded transition flow';
  END IF;
END $$;
COMMENT ON FUNCTION public.create_staff_order(uuid,jsonb,text,text,text) IS
  'Atomic tenant-bound staff order creation. Ignores all client-supplied prices and product descriptors, resolves prices using the shared server resolver, and binds idempotency to a normalized payload.';

-- SOURCE: 20261009151000_finance_role_boundary.sql
CREATE OR REPLACE FUNCTION public.can_manage_finance()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1
      FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id=p.id
     WHERE p.auth_user_id=auth.uid()
       AND p.is_active
       AND r.role IN ('admin','manager')
  );
$$;
REVOKE ALL ON FUNCTION public.can_manage_finance() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_finance() TO authenticated;
CREATE OR REPLACE FUNCTION public.record_customer_payment(
  p_invoice_id uuid,p_amount numeric,p_payment_method text,p_reference text DEFAULT NULL,p_notes text DEFAULT NULL
) RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_invoice public.customer_invoices%ROWTYPE;
  v_paid numeric(15,2);
  v_payment uuid;
  v_method text := pg_catalog.lower(pg_catalog.btrim(coalesce(p_payment_method,'')));
BEGIN
  IF NOT public.can_manage_finance() THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required to record payments'; END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active finance organization context required'; END IF;
  IF p_amount IS NULL OR p_amount::text IN ('NaN','Infinity','-Infinity') OR p_amount<=0 THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment amount must be finite and greater than zero'; END IF;
  IF v_method NOT IN ('cash','transfer','card','credit_adjustment','other') THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='invalid payment method'; END IF;
  SELECT i.* INTO v_invoice FROM public.customer_invoices i WHERE i.id=p_invoice_id AND i.organization_id=v_org FOR UPDATE;
  IF NOT FOUND OR v_invoice.status='void' THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='active invoice not found in this organization'; END IF;
  SELECT coalesce(sum(p.amount),0) INTO v_paid FROM public.customer_payments p WHERE p.invoice_id=v_invoice.id;
  IF v_paid+round(p_amount,2)>v_invoice.total_amount THEN RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='payment exceeds invoice balance'; END IF;
  INSERT INTO public.customer_payments(organization_id,customer_id,invoice_id,amount,payment_method,reference,notes,paid_at,created_by)
  VALUES(v_invoice.organization_id,v_invoice.customer_id,v_invoice.id,round(p_amount,2),v_method,
    nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_reference,'')),200),''),
    nullif(pg_catalog.left(pg_catalog.btrim(coalesce(p_notes,'')),1000),''),pg_catalog.now(),v_profile)
  RETURNING id INTO v_payment;
  RETURN v_payment;
END;
$$;
REVOKE ALL ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.fetch_staff_finance_data()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_invoices jsonb;
  v_payments jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_finance() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='finance permission required';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization is required';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',i.id,
    'organization_id',i.organization_id,
    'customer_id',i.customer_id,
    'order_id',i.order_id,
    'invoice_number',i.invoice_number,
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
       WHERE ci.organization_id=v_org
       ORDER BY ci.issued_at DESC, ci.id
       LIMIT 500
    ) i;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
    'id',p.id,
    'organization_id',p.organization_id,
    'customer_id',p.customer_id,
    'invoice_id',p.invoice_id,
    'amount',p.amount,
    'paid_at',p.paid_at,
    'payment_method',p.payment_method
  ) ORDER BY p.paid_at DESC),'[]'::jsonb)
    INTO v_payments
    FROM (
      SELECT cp.*
        FROM public.customer_payments cp
       WHERE cp.organization_id=v_org
       ORDER BY cp.paid_at DESC, cp.id
       LIMIT 1000
    ) p;

  RETURN jsonb_build_object('invoices',v_invoices,'payments',v_payments);
END;
$$;
REVOKE ALL ON FUNCTION public.fetch_staff_finance_data() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.fetch_staff_finance_data() TO authenticated;
DROP POLICY IF EXISTS customer_invoices_staff_all ON public.customer_invoices;
DROP POLICY IF EXISTS customer_invoices_staff_read ON public.customer_invoices;
CREATE POLICY customer_invoices_staff_read ON public.customer_invoices
  FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id=public.current_profile_id()
         AND p.auth_user_id=auth.uid()
         AND p.is_active
    )
  );
DROP POLICY IF EXISTS customer_invoice_items_staff_all ON public.customer_invoice_items;
DROP POLICY IF EXISTS customer_invoice_items_staff_read ON public.customer_invoice_items;
CREATE POLICY customer_invoice_items_staff_read ON public.customer_invoice_items
  FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id=public.current_profile_id()
         AND p.auth_user_id=auth.uid()
         AND p.is_active
    )
  );
DROP POLICY IF EXISTS customer_payments_staff_read ON public.customer_payments;
CREATE POLICY customer_payments_staff_read ON public.customer_payments
  FOR SELECT TO authenticated
  USING (
    public.can_manage_finance()
    AND organization_id = (
      SELECT p.organization_id FROM public.profiles p
       WHERE p.id=public.current_profile_id()
         AND p.auth_user_id=auth.uid()
         AND p.is_active
    )
  );
REVOKE INSERT, UPDATE, DELETE ON TABLE
  public.customer_invoices,
  public.customer_invoice_items,
  public.customer_payments
FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION public.can_manage_finance() IS

  'Allows only authenticated active profiles with the existing admin or manager role to access accounting operations.';
COMMENT ON FUNCTION public.record_customer_payment(uuid,numeric,text,text,text) IS

  'Records a payment only for an authenticated active admin/manager within their organization.';

-- SOURCE: 20261009160000_accountant_finance_only_access.sql
CREATE OR REPLACE FUNCTION public.can_manage_finance()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1
      FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id=p.id
     WHERE p.auth_user_id=auth.uid()
       AND p.is_active
       AND r.role IN ('admin','manager','accountant')
  );
$$;
REVOKE ALL ON FUNCTION public.can_manage_finance() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_finance() TO authenticated;
COMMENT ON FUNCTION public.can_manage_finance() IS
  'Allows authenticated active admin/manager/accountant profiles into the finance capability. Accountant is excluded from operational is_staff access.';

-- SOURCE: 20261009170000_organization_role_management.sql
DROP POLICY IF EXISTS staff_all_profiles ON public.profiles;
DROP POLICY IF EXISTS staff_all_user_roles ON public.user_roles;
DROP POLICY IF EXISTS own_profile_update ON public.profiles;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.profiles FROM PUBLIC, anon, authenticated;
REVOKE INSERT, UPDATE, DELETE ON TABLE public.user_roles FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.profiles, public.user_roles TO authenticated;
CREATE OR REPLACE FUNCTION public.can_manage_user_roles()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1
      FROM public.profiles p
      JOIN public.user_roles r ON r.profile_id=p.id
     WHERE p.auth_user_id=auth.uid()
       AND p.is_active
       AND p.organization_id IS NOT NULL
       AND r.role='admin'
  );
$$;
REVOKE ALL ON FUNCTION public.can_manage_user_roles() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_user_roles() TO authenticated;
CREATE OR REPLACE FUNCTION public.list_organization_user_roles()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_result jsonb;
BEGIN
  IF auth.uid() IS NULL OR v_actor IS NULL OR NOT public.can_manage_user_roles() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='admin role required to list organization users';
  END IF;

  SELECT p.organization_id INTO v_org
    FROM public.profiles p
   WHERE p.id=v_actor
     AND p.auth_user_id=auth.uid()
     AND p.is_active;

  IF v_org IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active admin organization is required';
  END IF;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'profile_id',p.id,
        'full_name',p.full_name,
        'email',p.email,
        'is_active',p.is_active,
        'roles',coalesce((
          SELECT jsonb_agg(r.role ORDER BY r.role)
            FROM public.user_roles r
           WHERE r.profile_id=p.id
        ),'[]'::jsonb)
      ) ORDER BY p.full_name,p.email
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM public.profiles p
  WHERE p.organization_id=v_org
    AND p.is_active
    AND p.auth_user_id IS NOT NULL;

  RETURN v_result;
END;
$$;
REVOKE ALL ON FUNCTION public.list_organization_user_roles() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.list_organization_user_roles() TO authenticated;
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
  IF p_roles IS NULL OR pg_catalog.cardinality(p_roles)<1 OR pg_catalog.cardinality(p_roles)>5 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='select at least one allowed role';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_catalog.unnest(p_roles) AS requested(role)
    WHERE requested.role NOT IN ('admin','manager','staff','accountant','customer')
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
COMMENT ON FUNCTION public.list_organization_user_roles() IS
  'Admin-only, tenant-scoped view of active organization profiles and their assigned roles.';
COMMENT ON FUNCTION public.set_organization_user_roles(uuid,text[]) IS
  'Admin-only, tenant-scoped, serialized and audited role assignment. Authenticated profile/role DML is revoked.';

-- SOURCE: 20261009171000_pricing_approval_and_customer_tier_preview.sql
ALTER TABLE public.pricing_rules
  ADD COLUMN IF NOT EXISTS submitted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS approval_note text;
CREATE TABLE IF NOT EXISTS public.pricing_rule_approval_context (
  transaction_id bigint NOT NULL,
  rule_id uuid NOT NULL REFERENCES public.pricing_rules(id) ON DELETE CASCADE,
  actor_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  PRIMARY KEY(transaction_id,rule_id)
);
GRANT ALL ON TABLE public."pricing_rule_approval_context" TO service_role;
ALTER TABLE public.pricing_rule_approval_context ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.pricing_rule_approval_context FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.pricing_rule_approval_context TO service_role;
CREATE OR REPLACE FUNCTION public.can_manage_pricing()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = ''
AS $$
  SELECT auth.uid() IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
     WHERE p.auth_user_id=auth.uid() AND p.is_active AND r.role IN ('admin','manager')
  );
$$;
REVOKE ALL ON FUNCTION public.can_manage_pricing() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_manage_pricing() TO authenticated;
CREATE OR REPLACE FUNCTION public.guard_pricing_rule_governance()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_manager boolean := public.can_manage_pricing();
  v_governance_rpc boolean := false;
  v_price_fields_changed boolean := false;
  v_actor uuid := public.current_profile_id();
BEGIN
  IF TG_OP='INSERT' THEN
    IF NEW.approved_by IS NOT NULL OR NEW.approved_at IS NOT NULL OR NEW.approval_note IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='pricing approval state can only be changed through the governed approval RPC';
    END IF;
    NEW.submitted_by := v_actor;
    IF NOT v_manager THEN NEW.requires_approval := true; END IF;
    RETURN NEW;
  END IF;

  SELECT EXISTS (
    SELECT 1 FROM public.pricing_rule_approval_context c
     WHERE c.transaction_id=pg_catalog.txid_current()
       AND c.rule_id=OLD.id AND c.actor_id=v_actor
  ) INTO v_governance_rpc;
  IF v_governance_rpc THEN RETURN NEW; END IF;

  IF NEW.submitted_by IS DISTINCT FROM OLD.submitted_by THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='pricing submitter is server-managed';
  END IF;
  IF NEW.approved_by IS DISTINCT FROM OLD.approved_by
     OR NEW.approved_at IS DISTINCT FROM OLD.approved_at
     OR NEW.approval_note IS DISTINCT FROM OLD.approval_note THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='pricing approval state can only be changed through the governed approval RPC';
  END IF;
  IF NEW.requires_approval IS DISTINCT FROM OLD.requires_approval THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='requires_approval can only be changed by the governed creation path';
  END IF;

  v_price_fields_changed :=
       NEW.name IS DISTINCT FROM OLD.name
    OR NEW.scope_type IS DISTINCT FROM OLD.scope_type
    OR NEW.scope_value IS DISTINCT FROM OLD.scope_value
    OR NEW.base_type IS DISTINCT FROM OLD.base_type
    OR NEW.base_source IS DISTINCT FROM OLD.base_source
    OR NEW.adjustment_type IS DISTINCT FROM OLD.adjustment_type
    OR NEW.calculation_method IS DISTINCT FROM OLD.calculation_method
    OR NEW.adjustment_value IS DISTINCT FROM OLD.adjustment_value
    OR NEW.target_tier IS DISTINCT FROM OLD.target_tier
    OR NEW.min_quantity IS DISTINCT FROM OLD.min_quantity
    OR NEW.min_price IS DISTINCT FROM OLD.min_price
    OR NEW.max_price IS DISTINCT FROM OLD.max_price
    OR NEW.priority IS DISTINCT FROM OLD.priority
    OR NEW.effective_from IS DISTINCT FROM OLD.effective_from
    OR NEW.effective_until IS DISTINCT FROM OLD.effective_until
    OR NEW.is_active IS DISTINCT FROM OLD.is_active;

  IF v_price_fields_changed THEN
    IF NOT v_manager THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='ordinary staff must submit a new pricing rule for approval instead of editing an existing rule';
    END IF;
    IF OLD.requires_approval AND NOT (
      OLD.approved_at IS NOT NULL
      AND NEW.is_active IS DISTINCT FROM OLD.is_active
      AND NEW.name IS NOT DISTINCT FROM OLD.name
      AND NEW.scope_type IS NOT DISTINCT FROM OLD.scope_type
      AND NEW.scope_value IS NOT DISTINCT FROM OLD.scope_value
      AND NEW.base_type IS NOT DISTINCT FROM OLD.base_type
      AND NEW.base_source IS NOT DISTINCT FROM OLD.base_source
      AND NEW.adjustment_type IS NOT DISTINCT FROM OLD.adjustment_type
      AND NEW.calculation_method IS NOT DISTINCT FROM OLD.calculation_method
      AND NEW.adjustment_value IS NOT DISTINCT FROM OLD.adjustment_value
      AND NEW.target_tier IS NOT DISTINCT FROM OLD.target_tier
      AND NEW.min_quantity IS NOT DISTINCT FROM OLD.min_quantity
      AND NEW.min_price IS NOT DISTINCT FROM OLD.min_price
      AND NEW.max_price IS NOT DISTINCT FROM OLD.max_price
      AND NEW.priority IS NOT DISTINCT FROM OLD.priority
      AND NEW.effective_from IS NOT DISTINCT FROM OLD.effective_from
      AND NEW.effective_until IS NOT DISTINCT FROM OLD.effective_until
    ) THEN
      RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='approval-governed pricing rules cannot be edited; submit a new pricing rule version';
    END IF;
    NEW.version := greatest(coalesce(NEW.version,OLD.version),OLD.version+1);
    NEW.updated_at := pg_catalog.now();
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.guard_pricing_rule_governance() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS pricing_rules_governance_guard ON public.pricing_rules;
CREATE TRIGGER pricing_rules_governance_guard BEFORE INSERT OR UPDATE ON public.pricing_rules
  FOR EACH ROW EXECUTE FUNCTION public.guard_pricing_rule_governance();
REVOKE INSERT, UPDATE ON TABLE public.pricing_rules FROM PUBLIC, anon, authenticated;
GRANT INSERT (
  organization_id, name, scope_type, scope_value, base_type, base_source, adjustment_type,
  calculation_method, adjustment_value, target_tier, min_quantity, min_price, max_price,
  priority, is_active, effective_from, effective_until
) ON public.pricing_rules TO authenticated;
GRANT UPDATE (
  name, scope_type, scope_value, base_type, base_source, adjustment_type, calculation_method,
  adjustment_value, target_tier, min_quantity, min_price, max_price, priority, is_active,
  effective_from, effective_until
) ON public.pricing_rules TO authenticated;
DROP POLICY IF EXISTS tenant_staff_pricing_rules ON public.pricing_rules;
DROP POLICY IF EXISTS tenant_read_pricing_rules ON public.pricing_rules;
DROP POLICY IF EXISTS tenant_insert_pricing_rules ON public.pricing_rules;
DROP POLICY IF EXISTS tenant_update_pricing_rules ON public.pricing_rules;
DROP POLICY IF EXISTS tenant_delete_pricing_rules ON public.pricing_rules;
CREATE POLICY tenant_read_pricing_rules ON public.pricing_rules FOR SELECT TO authenticated
  USING (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p
    WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active));
CREATE POLICY tenant_insert_pricing_rules ON public.pricing_rules FOR INSERT TO authenticated
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p
    WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active));
CREATE POLICY tenant_update_pricing_rules ON public.pricing_rules FOR UPDATE TO authenticated
  USING (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p
    WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active))
  WITH CHECK (public.is_staff() AND organization_id=(SELECT p.organization_id FROM public.profiles p
    WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active));
CREATE POLICY tenant_delete_pricing_rules ON public.pricing_rules FOR DELETE TO authenticated
  USING (public.can_manage_pricing() AND organization_id=(SELECT p.organization_id FROM public.profiles p
    WHERE p.id=public.current_profile_id() AND p.auth_user_id=auth.uid() AND p.is_active));
CREATE OR REPLACE FUNCTION public.approve_pricing_rule(p_rule_id uuid,p_approval_note text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_actor uuid := public.current_profile_id();
  v_org uuid;
  v_rule public.pricing_rules%ROWTYPE;
  v_note text := pg_catalog.left(pg_catalog.btrim(coalesce(p_approval_note,'')),1000);
  v_txid bigint := pg_catalog.txid_current();
BEGIN
  IF auth.uid() IS NULL OR NOT public.can_manage_pricing() THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='pricing approval requires admin or manager';
  END IF;
  IF v_note IS NULL OR pg_catalog.length(v_note)<3 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='approval rationale is required';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_actor AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active pricing approver organization required'; END IF;
  SELECT r.* INTO v_rule FROM public.pricing_rules r
   WHERE r.id=p_rule_id AND r.organization_id=v_org FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='P0002', MESSAGE='pricing rule not found in active organization'; END IF;
  IF v_rule.manually_locked THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='manually locked pricing rules cannot be approved'; END IF;
  IF v_rule.approved_at IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object('id',v_rule.id,'approved',true,'already_approved',true,
      'approved_at',v_rule.approved_at,'approval_note',v_rule.approval_note,'version',v_rule.version);
  END IF;
  IF NOT v_rule.requires_approval THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='pricing rule does not require approval';
  END IF;
  IF v_rule.submitted_by IS NOT DISTINCT FROM v_actor THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='pricing approval must be performed by someone other than the submitter';
  END IF;

  INSERT INTO public.pricing_rule_approval_context(transaction_id,rule_id,actor_id)
    VALUES(v_txid,v_rule.id,v_actor);
  UPDATE public.pricing_rules SET approved_by=v_actor,approved_at=pg_catalog.now(),approval_note=v_note
   WHERE id=v_rule.id AND organization_id=v_org RETURNING * INTO v_rule;
  DELETE FROM public.pricing_rule_approval_context WHERE transaction_id=v_txid AND rule_id=v_rule.id AND actor_id=v_actor;

  RETURN pg_catalog.jsonb_build_object('id',v_rule.id,'approved',true,'already_approved',false,
    'approved_by',v_rule.approved_by,'approved_at',v_rule.approved_at,
    'approval_note',v_rule.approval_note,'version',v_rule.version);
END;
$$;
REVOKE ALL ON FUNCTION public.approve_pricing_rule(uuid,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_pricing_rule(uuid,text) TO authenticated;
CREATE OR REPLACE FUNCTION public.preview_customer_tier_price(p_customer_id uuid,p_product_id uuid,p_quantity numeric)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $$
DECLARE
  v_profile uuid := public.current_profile_id();
  v_org uuid;
  v_customer public.customers%ROWTYPE;
  v_product public.products%ROWTYPE;
  v_tier text;
  v_currency text;
  v_unit_price numeric(15,2);
BEGIN
  IF auth.uid() IS NULL OR v_profile IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles p JOIN public.user_roles r ON r.profile_id=p.id
     WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active
       AND r.role IN ('admin','manager','staff')
  ) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff role required for pricing preview';
  END IF;
  IF p_quantity IS NULL OR p_quantity::text IN ('NaN','Infinity','-Infinity')
     OR p_quantity<>pg_catalog.trunc(p_quantity) OR p_quantity<1 OR p_quantity>10000 THEN
    RAISE EXCEPTION USING ERRCODE='22023', MESSAGE='pricing preview quantity must be an integer between 1 and 10000';
  END IF;
  SELECT p.organization_id INTO v_org FROM public.profiles p
   WHERE p.id=v_profile AND p.auth_user_id=auth.uid() AND p.is_active;
  IF v_org IS NULL OR NOT EXISTS(SELECT 1 FROM public.organizations o WHERE o.id=v_org AND o.is_active) THEN
    RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active staff organization required';
  END IF;
  SELECT c.* INTO v_customer FROM public.customers c WHERE c.id=p_customer_id AND c.organization_id=v_org;
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='customer not found in active organization'; END IF;
  SELECT p.* INTO v_product FROM public.products p
   WHERE p.id=p_product_id AND p.organization_id=v_org AND p.status='active';
  IF NOT FOUND THEN RAISE EXCEPTION USING ERRCODE='42501', MESSAGE='active product not found in active organization'; END IF;
  v_tier:=coalesce(nullif(v_customer.tier,''),'retail');
  IF v_customer.status<>'approved' THEN v_tier:='retail'; END IF;
  SELECT o.currency INTO v_currency FROM public.organizations o WHERE o.id=v_org;
  v_unit_price:=public.customer_product_unit_price(v_product.id,v_org,v_tier,p_quantity);
  RETURN pg_catalog.jsonb_build_object('customer_id',v_customer.id,'customer_name',v_customer.business_name,
    'product_id',v_product.id,'product_name',v_product.name,'item_code',v_product.item_code,
    'tier',v_tier,'quantity',p_quantity,'unit_price',v_unit_price,
    'line_total',pg_catalog.round(v_unit_price*p_quantity,2),'currency',coalesce(v_currency,'YER'));
END;
$$;
REVOKE ALL ON FUNCTION public.preview_customer_tier_price(uuid,uuid,numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.preview_customer_tier_price(uuid,uuid,numeric) TO authenticated;

-- SOURCE: 20261015090000_server_derived_tenant_context.sql
CREATE OR REPLACE FUNCTION public.current_organization_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT p.organization_id
  FROM public.profiles AS p
  WHERE p.auth_user_id = auth.uid()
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
    'warehouse_id', v_warehouse_id
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_current_tenant_context() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_current_tenant_context() TO authenticated;
DO $block$
DECLARE
  v_table text;
  v_policy text;
BEGIN
  FOR v_table IN
    SELECT c.table_name
    FROM information_schema.columns AS c
    JOIN information_schema.tables AS t
      ON t.table_schema = c.table_schema
     AND t.table_name = c.table_name
    WHERE c.table_schema = 'public'
      AND t.table_type = 'BASE TABLE'
      AND c.column_name = 'organization_id'
    ORDER BY c.table_name
  LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_table);
    v_policy := 'tenant_org_scope_' || v_table;
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', v_policy, v_table);
    EXECUTE format(
      'CREATE POLICY %I ON public.%I AS RESTRICTIVE FOR ALL TO authenticated USING (organization_id = public.current_organization_id()) WITH CHECK (organization_id = public.current_organization_id())',
      v_policy, v_table
    );
  END LOOP;
END
$block$;
DO $block$
DECLARE
  v_table text;
  v_predicate text;
  v_policy text;
BEGIN
  FOR v_table, v_predicate IN
    SELECT rule.table_name, rule.predicate
    FROM (VALUES
      ('user_roles', 'EXISTS (SELECT 1 FROM public.profiles AS parent_row WHERE parent_row.id = user_roles.profile_id AND parent_row.organization_id = public.current_organization_id())'),
      ('product_media', 'EXISTS (SELECT 1 FROM public.products AS parent_row WHERE parent_row.id = product_media.product_id AND parent_row.organization_id = public.current_organization_id())'),
      ('product_prices', 'EXISTS (SELECT 1 FROM public.products AS parent_row WHERE parent_row.id = product_prices.product_id AND parent_row.organization_id = public.current_organization_id())'),
      ('price_change_log', '(EXISTS (SELECT 1 FROM public.products AS parent_row WHERE parent_row.id = price_change_log.product_id AND parent_row.organization_id = public.current_organization_id()) OR (price_change_log.product_id IS NULL AND EXISTS (SELECT 1 FROM public.profiles AS parent_row WHERE parent_row.id = price_change_log.changed_by AND parent_row.organization_id = public.current_organization_id())))'),
      ('inventory_balances', '(EXISTS (SELECT 1 FROM public.products AS parent_product WHERE parent_product.id = inventory_balances.product_id AND parent_product.organization_id = public.current_organization_id()) AND EXISTS (SELECT 1 FROM public.warehouses AS parent_warehouse WHERE parent_warehouse.id = inventory_balances.warehouse_id AND parent_warehouse.organization_id = public.current_organization_id()))'),
      ('inventory_movements', '(EXISTS (SELECT 1 FROM public.products AS parent_product WHERE parent_product.id = inventory_movements.product_id AND parent_product.organization_id = public.current_organization_id()) AND EXISTS (SELECT 1 FROM public.warehouses AS parent_warehouse WHERE parent_warehouse.id = inventory_movements.warehouse_id AND parent_warehouse.organization_id = public.current_organization_id()))'),
      ('order_items', 'EXISTS (SELECT 1 FROM public.orders AS parent_row WHERE parent_row.id = order_items.order_id AND parent_row.organization_id = public.current_organization_id())'),
      ('order_status_history', 'EXISTS (SELECT 1 FROM public.orders AS parent_row WHERE parent_row.id = order_status_history.order_id AND parent_row.organization_id = public.current_organization_id())'),
      ('import_job_rows', 'EXISTS (SELECT 1 FROM public.import_jobs AS parent_row WHERE parent_row.id = import_job_rows.import_job_id AND parent_row.organization_id = public.current_organization_id())')
    ) AS rule(table_name, predicate)
  LOOP
    IF EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = v_table AND table_type = 'BASE TABLE'
    ) AND NOT EXISTS (
      SELECT 1 FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = v_table AND column_name = 'organization_id'
    ) THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_table);
      v_policy := 'tenant_relation_scope_' || v_table;
      EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', v_policy, v_table);
      EXECUTE format(
        'CREATE POLICY %I ON public.%I AS RESTRICTIVE FOR ALL TO authenticated USING (%s) WITH CHECK (%s)',
        v_policy, v_table, v_predicate, v_predicate
      );
    END IF;
  END LOOP;
END
$block$;

-- SOURCE: 20261015110000_public_storefront_tenant_scope.sql
CREATE TABLE IF NOT EXISTS public.storefront_publication_config (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton = true),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  warehouse_id uuid REFERENCES public.warehouses(id) ON DELETE SET NULL,
  is_enabled boolean NOT NULL DEFAULT true,
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT ALL ON TABLE public."storefront_publication_config" TO service_role;
ALTER TABLE public.storefront_publication_config ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.storefront_publication_config FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.storefront_publication_config TO service_role;
INSERT INTO public.storefront_publication_config(singleton, organization_id, warehouse_id, is_enabled)
SELECT true, org.id, wh.id, true
FROM public.organizations AS org
LEFT JOIN LATERAL (
  SELECT w.id
  FROM public.warehouses AS w
  WHERE w.organization_id = org.id AND w.is_active = true
  ORDER BY CASE WHEN w.id = 'd0000000-0000-0000-0000-000000000001'::uuid THEN 0 ELSE 1 END,
           w.created_at ASC, w.id ASC
  LIMIT 1
) AS wh ON true
WHERE org.id = 'a0000000-0000-0000-0000-000000000001'::uuid
  AND org.is_active = true
ON CONFLICT (singleton) DO NOTHING;
CREATE OR REPLACE FUNCTION public.public_storefront_organization_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT c.organization_id
  FROM public.storefront_publication_config AS c
  JOIN public.organizations AS org ON org.id = c.organization_id AND org.is_active = true
  WHERE c.singleton = true AND c.is_enabled = true
  LIMIT 1
$function$;
CREATE OR REPLACE FUNCTION public.public_storefront_warehouse_id()
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT c.warehouse_id
  FROM public.storefront_publication_config AS c
  JOIN public.organizations AS org ON org.id = c.organization_id AND org.is_active = true
  WHERE c.singleton = true AND c.is_enabled = true
  LIMIT 1
$function$;
REVOKE ALL ON FUNCTION public.public_storefront_organization_id() FROM PUBLIC;
REVOKE ALL ON FUNCTION public.public_storefront_warehouse_id() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.public_storefront_organization_id() TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.public_storefront_warehouse_id() TO anon, authenticated;
CREATE OR REPLACE FUNCTION public.get_public_storefront_context()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_organization_id uuid;
  v_warehouse_id uuid;
BEGIN
  SELECT c.organization_id, c.warehouse_id
    INTO v_organization_id, v_warehouse_id
  FROM public.storefront_publication_config AS c
  JOIN public.organizations AS org ON org.id = c.organization_id AND org.is_active = true
  WHERE c.singleton = true AND c.is_enabled = true
  LIMIT 1;

  IF v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P0002', MESSAGE = 'Public storefront tenant is not configured';
  END IF;

  RETURN jsonb_build_object(
    'organization_id', v_organization_id,
    'warehouse_id', v_warehouse_id
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_public_storefront_context() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_storefront_context() TO anon, authenticated;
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

  SELECT COALESCE(jsonb_object_agg(s.key, s.value), '{}'::jsonb)
    INTO v_settings
  FROM public.admin_settings AS s
  WHERE s.organization_id = public.public_storefront_organization_id()
    AND s.key IN ('theme_primary', 'theme_accent', 'hero_title', 'hero_subtitle', 'store_name', 'store_tagline', 'store_phone', 'store_email', 'store_address', 'ticker_enabled', 'ticker_messages');

  RETURN v_settings;
END
$function$;
REVOKE ALL ON FUNCTION public.get_public_storefront_settings() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_storefront_settings() TO anon, authenticated;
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
  v_is_staff boolean;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '28000', MESSAGE = 'Authentication required';
  END IF;

  SELECT p.id, p.organization_id,
         EXISTS (
           SELECT 1 FROM public.user_roles AS r
           WHERE r.profile_id = p.id
             AND r.role IN ('admin', 'manager', 'staff', 'accountant')
         )
    INTO v_profile_id, v_organization_id, v_is_staff
  FROM public.profiles AS p
  WHERE p.auth_user_id = auth.uid() AND p.is_active = true
  LIMIT 1;

  IF v_profile_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'An active profile is required';
  END IF;
  IF v_organization_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'The profile has no organization scope';
  END IF;

  SELECT w.id INTO v_warehouse_id
  FROM public.warehouses AS w
  WHERE w.organization_id = v_organization_id AND w.is_active = true
  ORDER BY w.created_at ASC, w.id ASC
  LIMIT 1;

  RETURN jsonb_build_object(
    'profile_id', v_profile_id,
    'organization_id', v_organization_id,
    'warehouse_id', v_warehouse_id,
    'is_staff', COALESCE(v_is_staff, false)
  );
END
$function$;
REVOKE ALL ON FUNCTION public.get_current_tenant_context() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_current_tenant_context() TO authenticated;
DROP POLICY IF EXISTS tenant_org_scope_organizations ON public.organizations;
CREATE POLICY tenant_org_scope_organizations
  ON public.organizations AS RESTRICTIVE FOR ALL TO authenticated
  USING (id = public.current_organization_id())
  WITH CHECK (id = public.current_organization_id());
DO $block$
DECLARE
  v_table text;
  v_predicate text;
  v_policy text;
BEGIN
  FOR v_table, v_predicate IN
    SELECT rule.table_name, rule.predicate
    FROM (VALUES
      ('organizations', 'id = public.public_storefront_organization_id()'),
      ('warehouses', 'id = public.public_storefront_warehouse_id() AND organization_id = public.public_storefront_organization_id()'),
      ('categories', 'organization_id = public.public_storefront_organization_id()'),
      ('products', 'organization_id = public.public_storefront_organization_id()'),
      ('product_media', 'EXISTS (SELECT 1 FROM public.products AS p WHERE p.id = product_media.product_id AND p.organization_id = public.public_storefront_organization_id())'),
      ('product_prices', 'EXISTS (SELECT 1 FROM public.products AS p WHERE p.id = product_prices.product_id AND p.organization_id = public.public_storefront_organization_id())'),
      ('inventory_balances', '(warehouse_id = public.public_storefront_warehouse_id() AND EXISTS (SELECT 1 FROM public.products AS p WHERE p.id = inventory_balances.product_id AND p.organization_id = public.public_storefront_organization_id()))'),
      ('promotions', 'organization_id = public.public_storefront_organization_id()')
    ) AS rule(table_name, predicate)
  LOOP
    IF EXISTS (
      SELECT 1 FROM information_schema.tables
      WHERE table_schema = 'public' AND table_name = v_table AND table_type = 'BASE TABLE'
    ) THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', v_table);
      v_policy := 'public_storefront_scope_' || v_table;
      EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', v_policy, v_table);
      EXECUTE format(
        'CREATE POLICY %I ON public.%I AS RESTRICTIVE FOR SELECT TO anon USING (%s)',
        v_policy, v_table, v_predicate
      );
    END IF;
  END LOOP;
END
$block$;
REVOKE SELECT ON TABLE public.organizations FROM PUBLIC, anon;
REVOKE SELECT ON TABLE public.warehouses FROM PUBLIC, anon;
REVOKE SELECT ON TABLE public.product_prices FROM PUBLIC, anon;
REVOKE SELECT ON TABLE public.products FROM PUBLIC, anon;
GRANT SELECT (id, organization_id, category_id, name, item_code, barcode, description, unit, base_price, status, image_url, created_at)
  ON TABLE public.products TO anon;
REVOKE SELECT ON TABLE public.inventory_balances FROM PUBLIC, anon;
GRANT SELECT (id, product_id, warehouse_id, quantity_on_hand, quantity_available)
  ON TABLE public.inventory_balances TO anon;
REVOKE SELECT ON TABLE public.admin_settings FROM PUBLIC, anon;

-- SOURCE: 20261015120000_customer_tier_price_read_boundary.sql
REVOKE SELECT ON TABLE public.product_prices FROM PUBLIC, anon, authenticated;
DO $block$
DECLARE
  v_column text;
BEGIN
  IF has_table_privilege('authenticated', 'public.product_prices', 'SELECT') THEN
    RAISE EXCEPTION 'Authenticated role must not have table-level SELECT on public.product_prices';
  END IF;

  FOR v_column IN
    SELECT column_name
    FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'product_prices'
  LOOP
    IF has_column_privilege('authenticated', 'public.product_prices', v_column, 'SELECT') THEN
      RAISE EXCEPTION 'Authenticated role must not have column-level SELECT on public.product_prices.%', v_column;
    END IF;
  END LOOP;
END
$block$;

-- SOURCE: 20261015130000_customer_address_book.sql
CREATE TABLE IF NOT EXISTS public.customer_addresses (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  label text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(label)) BETWEEN 1 AND 50),
  recipient_name text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(recipient_name)) BETWEEN 2 AND 120),
  phone text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(phone)) BETWEEN 7 AND 32),
  address_line1 text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(address_line1)) BETWEEN 3 AND 180),
  address_line2 text,
  city text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(city)) BETWEEN 2 AND 100),
  region text,
  postal_code text,
  country text NOT NULL DEFAULT 'YE' CHECK (country ~ '^[A-Z]{2}$'),
  delivery_instructions text,
  is_default boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now()
);
GRANT ALL ON TABLE public."customer_addresses" TO service_role;
CREATE INDEX IF NOT EXISTS customer_addresses_customer_updated_idx
  ON public.customer_addresses(customer_id, updated_at DESC, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS customer_addresses_one_default_per_customer_idx
  ON public.customer_addresses(customer_id) WHERE is_default;
ALTER TABLE public.customer_addresses ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_addresses FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.customer_addresses TO authenticated;
DROP POLICY IF EXISTS customer_addresses_own_read ON public.customer_addresses;
CREATE POLICY customer_addresses_own_read ON public.customer_addresses
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.customers c
      JOIN public.profiles p ON p.id = c.profile_id
      WHERE c.id = customer_addresses.customer_id
        AND c.organization_id = customer_addresses.organization_id
        AND p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
        AND p.organization_id = c.organization_id
    )
  );
DROP POLICY IF EXISTS customer_addresses_staff_read ON public.customer_addresses;
CREATE POLICY customer_addresses_staff_read ON public.customer_addresses
  FOR SELECT TO authenticated
  USING (
    public.is_staff()
    AND organization_id = (
      SELECT p.organization_id
      FROM public.profiles p
      WHERE p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
    )
  );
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
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.id, c.organization_id INTO v_customer_id, v_organization_id
  FROM public.customers c
  JOIN public.profiles p ON p.id = c.profile_id
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = c.organization_id
  ORDER BY c.created_at, c.id
  LIMIT 1
  FOR UPDATE OF c;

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
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.id, c.organization_id INTO v_customer_id, v_organization_id
  FROM public.customers c
  JOIN public.profiles p ON p.id = c.profile_id
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = c.organization_id
  ORDER BY c.created_at, c.id
  LIMIT 1
  FOR UPDATE OF c;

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
REVOKE ALL ON FUNCTION public.save_customer_address(uuid,text,text,text,text,text,text,text,text,text,text,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_customer_address(uuid,text,text,text,text,text,text,text,text,text,text,boolean) TO authenticated;
REVOKE ALL ON FUNCTION public.delete_customer_address(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_customer_address(uuid) TO authenticated;
DO $block$
DECLARE v_column text;
BEGIN
  FOR v_column IN
    SELECT column_name FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'customer_addresses'
  LOOP
    IF has_column_privilege('authenticated', 'public.customer_addresses', v_column, 'INSERT')
       OR has_column_privilege('authenticated', 'public.customer_addresses', v_column, 'UPDATE') THEN
      RAISE EXCEPTION 'authenticated must not receive direct write privileges on customer_addresses.%', v_column;
    END IF;
  END LOOP;
  IF has_table_privilege('authenticated', 'public.customer_addresses', 'INSERT')
     OR has_table_privilege('authenticated', 'public.customer_addresses', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.customer_addresses', 'DELETE') THEN
    RAISE EXCEPTION 'authenticated must not receive direct table write privileges on customer_addresses';
  END IF;
END
$block$;

-- SOURCE: 20261015140000_checkout_delivery_address_snapshot.sql
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS delivery_address_id uuid REFERENCES public.customer_addresses(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS delivery_address_snapshot jsonb,
  ADD COLUMN IF NOT EXISTS delivery_address_fingerprint text;
CREATE INDEX IF NOT EXISTS orders_delivery_address_idx
  ON public.orders(delivery_address_id) WHERE delivery_address_id IS NOT NULL;
GRANT SELECT (delivery_address_snapshot) ON TABLE public.orders TO authenticated;
DROP FUNCTION IF EXISTS public.submit_customer_order(jsonb,text,text,text,text,text,text);
CREATE FUNCTION public.submit_customer_order(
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
    SELECT c.id,c.organization_id INTO v_customer_id,v_org
      FROM public.customers c
      JOIN public.profiles p ON p.id=c.profile_id
     WHERE p.id=v_profile
       AND p.auth_user_id=auth.uid()
       AND p.is_active
       AND p.organization_id=c.organization_id
     ORDER BY c.created_at,c.id
     LIMIT 1;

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
REVOKE ALL ON FUNCTION public.submit_customer_order(jsonb,text,text,text,text,text,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.submit_customer_order(jsonb,text,text,text,text,text,text,uuid) TO authenticated;
COMMENT ON FUNCTION public.submit_customer_order(jsonb,text,text,text,text,text,text,uuid) IS
  'Customer order command with server-authoritative pricing, a frozen customer-owned delivery-address snapshot, address-aware idempotency, transactional OrderCreated outbox event, and a non-financial response.';

-- SOURCE: 20261015150000_customer_company_contacts.sql
CREATE TABLE IF NOT EXISTS public.customer_company_contacts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  customer_id uuid NOT NULL REFERENCES public.customers(id) ON DELETE CASCADE,
  full_name text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(full_name)) BETWEEN 2 AND 120),
  job_title text,
  department text,
  phone text NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(phone)) BETWEEN 7 AND 32),
  email text,
  is_primary boolean NOT NULL DEFAULT false,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  updated_at timestamptz NOT NULL DEFAULT pg_catalog.now(),
  CHECK (pg_catalog.length(coalesce(job_title, '')) <= 80),
  CHECK (pg_catalog.length(coalesce(department, '')) <= 80),
  CHECK (pg_catalog.length(coalesce(email, '')) <= 254)
);
GRANT ALL ON TABLE public."customer_company_contacts" TO service_role;
CREATE INDEX IF NOT EXISTS customer_company_contacts_customer_updated_idx
  ON public.customer_company_contacts(customer_id, updated_at DESC, created_at DESC);
CREATE UNIQUE INDEX IF NOT EXISTS customer_company_contacts_one_primary_idx
  ON public.customer_company_contacts(customer_id) WHERE is_primary;
ALTER TABLE public.customer_company_contacts ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.customer_company_contacts FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.customer_company_contacts TO authenticated;
DROP POLICY IF EXISTS customer_company_contacts_tenant_boundary ON public.customer_company_contacts;
CREATE POLICY customer_company_contacts_tenant_boundary ON public.customer_company_contacts
  AS RESTRICTIVE FOR ALL TO authenticated
  USING (organization_id = public.current_organization_id())
  WITH CHECK (organization_id = public.current_organization_id());
DROP POLICY IF EXISTS customer_company_contacts_own_read ON public.customer_company_contacts;
CREATE POLICY customer_company_contacts_own_read ON public.customer_company_contacts
  FOR SELECT TO authenticated
  USING (
    EXISTS (
      SELECT 1
      FROM public.customers c
      JOIN public.profiles p ON p.id = c.profile_id
      WHERE c.id = customer_company_contacts.customer_id
        AND c.organization_id = customer_company_contacts.organization_id
        AND p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
        AND p.organization_id = c.organization_id
    )
  );
DROP POLICY IF EXISTS customer_company_contacts_staff_read ON public.customer_company_contacts;
CREATE POLICY customer_company_contacts_staff_read ON public.customer_company_contacts
  FOR SELECT TO authenticated
  USING (
    public.is_staff()
    AND organization_id = (
      SELECT p.organization_id
      FROM public.profiles p
      WHERE p.id = public.current_profile_id()
        AND p.auth_user_id = auth.uid()
        AND p.is_active = true
    )
  );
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
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.id, c.organization_id INTO v_customer_id, v_organization_id
  FROM public.customers c
  JOIN public.profiles p ON p.id = c.profile_id
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = c.organization_id
  ORDER BY c.created_at, c.id
  LIMIT 1
  FOR UPDATE OF c;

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
  IF auth.uid() IS NULL OR v_profile IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'authenticated customer required';
  END IF;

  SELECT c.id, c.organization_id INTO v_customer_id, v_organization_id
  FROM public.customers c
  JOIN public.profiles p ON p.id = c.profile_id
  WHERE p.id = v_profile
    AND p.auth_user_id = auth.uid()
    AND p.is_active = true
    AND p.organization_id = c.organization_id
  ORDER BY c.created_at, c.id
  LIMIT 1
  FOR UPDATE OF c;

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
REVOKE ALL ON FUNCTION public.save_customer_company_contact(uuid,text,text,text,text,text,boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.save_customer_company_contact(uuid,text,text,text,text,text,boolean) TO authenticated;
REVOKE ALL ON FUNCTION public.delete_customer_company_contact(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_customer_company_contact(uuid) TO authenticated;
DO $block$
DECLARE v_column text;
BEGIN
  FOR v_column IN
    SELECT column_name FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'customer_company_contacts'
  LOOP
    IF has_column_privilege('authenticated', 'public.customer_company_contacts', v_column, 'INSERT')
       OR has_column_privilege('authenticated', 'public.customer_company_contacts', v_column, 'UPDATE') THEN
      RAISE EXCEPTION 'authenticated must not receive direct write privileges on customer_company_contacts.%', v_column;
    END IF;
  END LOOP;
  IF has_table_privilege('authenticated', 'public.customer_company_contacts', 'INSERT')
     OR has_table_privilege('authenticated', 'public.customer_company_contacts', 'UPDATE')
     OR has_table_privilege('authenticated', 'public.customer_company_contacts', 'DELETE') THEN
    RAISE EXCEPTION 'authenticated must not receive direct table write privileges on customer_company_contacts';
  END IF;
END
$block$;
COMMENT ON TABLE public.customer_company_contacts IS
  'Customer-owned operational contacts. These entries are not authentication accounts or application role assignments.';
COMMENT ON FUNCTION public.save_customer_company_contact(uuid,text,text,text,text,text,boolean) IS
  'Creates or updates one company contact under the authenticated customer profile, with tenant checks, primary-contact lifecycle and a privacy-minimizing audit record.';
NOTIFY pgrst, 'reload schema';
