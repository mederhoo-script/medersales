-- Enforce role-specific permissions on top of active business membership.
CREATE OR REPLACE FUNCTION private.can_manage_inventory(p_business_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id
      AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active'
      AND bm.role IN ('owner','admin','manager')
  );
$$;

CREATE OR REPLACE FUNCTION private.can_manage_finance(p_business_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id
      AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active'
      AND bm.role IN ('owner','admin','manager')
  );
$$;

CREATE OR REPLACE FUNCTION private.can_manage_customers(p_business_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id
      AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active'
      AND bm.role IN ('owner','admin','manager','cashier')
  );
$$;

CREATE OR REPLACE FUNCTION private.can_manage_suppliers(p_business_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id
      AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active'
      AND bm.role IN ('owner','admin','manager')
  );
$$;

CREATE OR REPLACE FUNCTION private.can_record_sales(p_business_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id
      AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active'
      AND bm.role IN ('owner','admin','manager','cashier')
  );
$$;

CREATE OR REPLACE FUNCTION private.can_view_financials(p_business_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id
      AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active'
      AND bm.role IN ('owner','admin','manager','viewer')
  );
$$;

CREATE OR REPLACE FUNCTION private.can_view_suppliers(p_business_id uuid)
RETURNS boolean
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.business_memberships bm
    WHERE bm.business_id=p_business_id
      AND bm.user_id=(SELECT auth.uid())
      AND bm.status='active'
      AND bm.role IN ('owner','admin','manager','viewer')
  );
$$;

REVOKE ALL ON FUNCTION private.can_manage_inventory(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.can_manage_finance(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.can_manage_customers(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.can_manage_suppliers(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.can_record_sales(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.can_view_financials(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.can_view_suppliers(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.can_manage_inventory(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_manage_finance(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_manage_customers(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_manage_suppliers(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_record_sales(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_view_financials(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.can_view_suppliers(uuid) TO authenticated;

ALTER POLICY products_insert_member ON public.products
  WITH CHECK (
    private.can_manage_inventory(business_id)
    AND (SELECT current_setting('medersales.allow_product_insert', true)) = 'on'
  );
ALTER POLICY products_update_member ON public.products
  USING (
    private.can_manage_inventory(business_id)
    OR (
      private.can_record_sales(business_id)
      AND (SELECT current_setting('medersales.allow_stock_change', true)) = 'on'
      AND (SELECT current_setting('medersales.allow_sale_write', true)) = 'on'
    )
  )
  WITH CHECK (
    private.can_manage_inventory(business_id)
    OR (
      private.can_record_sales(business_id)
      AND (SELECT current_setting('medersales.allow_stock_change', true)) = 'on'
      AND (SELECT current_setting('medersales.allow_sale_write', true)) = 'on'
    )
  );
ALTER POLICY products_delete_member ON public.products
  USING (private.can_manage_inventory(business_id));

ALTER POLICY customers_insert_member ON public.customers
  WITH CHECK (private.can_manage_customers(business_id));
ALTER POLICY customers_update_member ON public.customers
  USING (private.can_manage_customers(business_id))
  WITH CHECK (private.can_manage_customers(business_id));
ALTER POLICY customers_delete_member ON public.customers
  USING (private.can_manage_customers(business_id));

ALTER POLICY suppliers_select_member ON public.suppliers
  USING (private.can_view_suppliers(business_id));
ALTER POLICY suppliers_insert_member ON public.suppliers
  WITH CHECK (private.can_manage_suppliers(business_id));
ALTER POLICY suppliers_update_member ON public.suppliers
  USING (private.can_manage_suppliers(business_id))
  WITH CHECK (private.can_manage_suppliers(business_id));
ALTER POLICY suppliers_delete_member ON public.suppliers
  USING (private.can_manage_suppliers(business_id));

ALTER POLICY expenses_select_member ON public.expenses
  USING (private.can_view_financials(business_id));
ALTER POLICY expenses_insert_member ON public.expenses
  WITH CHECK (
    private.can_manage_finance(business_id)
    AND (SELECT current_setting('medersales.allow_expense_write', true)) = 'on'
  );
ALTER POLICY expenses_update_member ON public.expenses
  USING (private.can_manage_finance(business_id))
  WITH CHECK (private.can_manage_finance(business_id));
ALTER POLICY expenses_delete_member ON public.expenses
  USING (private.can_manage_finance(business_id));

ALTER POLICY sales_insert_member ON public.sales
  WITH CHECK (
    private.can_record_sales(business_id)
    AND (SELECT current_setting('medersales.allow_sale_write', true)) = 'on'
  );
ALTER POLICY sales_update_member ON public.sales
  USING (
    private.can_record_sales(business_id)
    AND (
      (SELECT current_setting('medersales.allow_sale_write', true)) = 'on'
      OR (SELECT current_setting('medersales.allow_sale_payment', true)) = 'on'
    )
  )
  WITH CHECK (
    private.can_record_sales(business_id)
    AND (
      (SELECT current_setting('medersales.allow_sale_write', true)) = 'on'
      OR (SELECT current_setting('medersales.allow_sale_payment', true)) = 'on'
    )
  );

ALTER POLICY sale_items_insert_member ON public.sale_items
  WITH CHECK (
    private.can_record_sales(business_id)
    AND (SELECT current_setting('medersales.allow_sale_write', true)) = 'on'
  );
ALTER POLICY sale_payments_insert_member ON public.sale_payments
  WITH CHECK (
    private.can_record_sales(business_id)
    AND received_by = (SELECT auth.uid())
    AND (SELECT current_setting('medersales.allow_sale_payment', true)) = 'on'
  );
ALTER POLICY stock_movements_insert_member ON public.stock_movements
  WITH CHECK (
    (
      private.can_manage_inventory(business_id)
      AND (SELECT current_setting('medersales.allow_stock_movement', true)) = 'on'
    )
    OR (
      private.can_record_sales(business_id)
      AND (SELECT current_setting('medersales.allow_sale_write', true)) = 'on'
    )
  );

DO $$
DECLARE
  r record;
  v_definition text;
  v_old text;
  v_new text;
BEGIN
  FOR r IN
    SELECT p.oid,p.proname
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND p.proname IN ('add_product','adjust_stock','record_expense','record_sale','record_sale_for_customer','record_sale_payment')
  LOOP
    v_definition := pg_get_functiondef(r.oid);
    CASE r.proname
      WHEN 'add_product' THEN
        v_old := 'private.can_write_business(p_business_id)';
        v_new := 'private.can_manage_inventory(p_business_id)';
      WHEN 'adjust_stock' THEN
        v_old := 'private.can_write_business(p_business_id)';
        v_new := 'private.can_manage_inventory(p_business_id)';
      WHEN 'record_expense' THEN
        v_old := 'private.can_write_business(p_business_id)';
        v_new := 'private.can_manage_finance(p_business_id)';
      ELSE
        v_old := 'private.can_write_business(p_business_id)';
        v_new := 'private.can_record_sales(p_business_id)';
    END CASE;
    IF position(v_old IN v_definition)=0 THEN
      RAISE EXCEPTION 'Expected role guard missing in %',r.proname;
    END IF;
    v_definition := replace(v_definition,v_old,v_new);
    EXECUTE v_definition;
  END LOOP;
END;
$$;
