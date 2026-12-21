REVOKE TRUNCATE, REFERENCES, TRIGGER ON ALL TABLES IN SCHEMA public FROM anon, authenticated;
REVOKE UPDATE, DELETE ON public.sale_items, public.stock_movements, public.sale_payments, public.sync_operations, public.business_memberships FROM authenticated;
REVOKE DELETE ON public.sales, public.businesses, public.profiles FROM authenticated;

ALTER POLICY "products_insert_member" ON public.products
  WITH CHECK (
    private.can_write_business(business_id)
    AND current_setting('medersales.allow_product_insert', true) = 'on'
  );
ALTER POLICY "stock_movements_insert_member" ON public.stock_movements
  WITH CHECK (
    private.can_write_business(business_id)
    AND current_setting('medersales.allow_stock_movement', true) = 'on'
  );
ALTER POLICY "sale_items_insert_member" ON public.sale_items
  WITH CHECK (
    private.can_write_business(business_id)
    AND current_setting('medersales.allow_sale_write', true) = 'on'
  );
ALTER POLICY "sales_insert_member" ON public.sales
  WITH CHECK (
    private.can_write_business(business_id)
    AND current_setting('medersales.allow_sale_write', true) = 'on'
  );
ALTER POLICY "sales_update_member" ON public.sales
  USING (
    private.can_write_business(business_id)
    AND (
      current_setting('medersales.allow_sale_write', true) = 'on'
      OR current_setting('medersales.allow_sale_payment', true) = 'on'
    )
  )
  WITH CHECK (
    private.can_write_business(business_id)
    AND (
      current_setting('medersales.allow_sale_write', true) = 'on'
      OR current_setting('medersales.allow_sale_payment', true) = 'on'
    )
  );
ALTER POLICY "sale_payments_insert_member" ON public.sale_payments
  WITH CHECK (
    private.can_write_business(business_id)
    AND received_by = (select auth.uid())
    AND current_setting('medersales.allow_sale_payment', true) = 'on'
  );

CREATE OR REPLACE FUNCTION private.guard_product_stock_quantity()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.stock_quantity IS DISTINCT FROM OLD.stock_quantity
     AND current_setting('medersales.allow_stock_change', true) IS DISTINCT FROM 'on' THEN
    RAISE EXCEPTION USING
      ERRCODE = '42501',
      MESSAGE = 'Stock quantity must be changed through inventory operations';
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION private.guard_product_stock_quantity() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS guard_product_stock_quantity ON public.products;
CREATE TRIGGER guard_product_stock_quantity
BEFORE UPDATE OF stock_quantity ON public.products
FOR EACH ROW EXECUTE FUNCTION private.guard_product_stock_quantity();

DO $$
DECLARE
  r record;
  v_definition text;
  v_original text;
  v_addition text;
BEGIN
  FOR r IN
    SELECT p.oid, p.proname
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname IN ('add_product', 'adjust_stock', 'record_sale', 'record_sale_for_customer', 'record_sale_payment')
  LOOP
    v_definition := pg_get_functiondef(r.oid);
    v_original := 'if not private.can_write_business(p_business_id) then raise exception ''Business access denied''; end if;';
    IF position(v_original IN v_definition) = 0 THEN
      RAISE EXCEPTION 'Expected authorization guard missing in %', r.proname;
    END IF;
    CASE r.proname
      WHEN 'add_product' THEN
        v_addition := ' perform set_config(''medersales.allow_product_insert'', ''on'', true); perform set_config(''medersales.allow_stock_change'', ''on'', true); perform set_config(''medersales.allow_stock_movement'', ''on'', true);';
      WHEN 'adjust_stock' THEN
        v_addition := ' perform set_config(''medersales.allow_stock_change'', ''on'', true); perform set_config(''medersales.allow_stock_movement'', ''on'', true);';
      WHEN 'record_sale' THEN
        v_addition := ' perform set_config(''medersales.allow_sale_write'', ''on'', true); perform set_config(''medersales.allow_stock_change'', ''on'', true); perform set_config(''medersales.allow_stock_movement'', ''on'', true);';
      WHEN 'record_sale_for_customer' THEN
        v_addition := ' perform set_config(''medersales.allow_sale_write'', ''on'', true);';
      WHEN 'record_sale_payment' THEN
        v_addition := ' perform set_config(''medersales.allow_sale_payment'', ''on'', true);';
    END CASE;
    v_definition := replace(v_definition, v_original, v_original || v_addition);
    EXECUTE v_definition;
  END LOOP;
END;
$$;
