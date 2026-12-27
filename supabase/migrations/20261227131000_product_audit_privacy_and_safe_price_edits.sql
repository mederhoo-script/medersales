-- Keep purchase-cost details out of audit history for inventory-only staff.
-- Non-price managers may edit product metadata but cannot change either price.

DROP POLICY IF EXISTS product_audit_logs_read_inventory_managers ON public.product_audit_logs;
DROP POLICY IF EXISTS product_audit_logs_read_price_managers ON public.product_audit_logs;
CREATE POLICY product_audit_logs_read_price_managers
  ON public.product_audit_logs FOR SELECT TO authenticated
  USING (private.can_manage_product_prices(business_id));

CREATE OR REPLACE FUNCTION private.audit_product_changes()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_old jsonb;
  v_new jsonb;
  v_action text;
  v_business_id uuid;
  v_product_id uuid;
  v_product_name text;
  v_reason text;
BEGIN
  IF TG_OP = 'INSERT' THEN
    v_new := to_jsonb(NEW);
    v_business_id := NEW.business_id;
    v_product_id := NEW.id;
    v_product_name := NEW.name;
    v_action := 'created';
  ELSIF TG_OP = 'DELETE' THEN
    v_old := to_jsonb(OLD);
    v_business_id := OLD.business_id;
    v_product_id := OLD.id;
    v_product_name := OLD.name;
    v_action := 'deleted';
  ELSE
    v_old := to_jsonb(OLD);
    v_new := to_jsonb(NEW);
    v_business_id := NEW.business_id;
    v_product_id := NEW.id;
    v_product_name := NEW.name;
    IF OLD.is_active IS DISTINCT FROM NEW.is_active THEN
      v_action := CASE WHEN NEW.is_active THEN 'restored' ELSE 'archived' END;
    ELSIF OLD.stock_quantity IS DISTINCT FROM NEW.stock_quantity THEN
      v_action := 'stock_changed';
    ELSIF OLD.purchase_price IS DISTINCT FROM NEW.purchase_price
       OR OLD.selling_price IS DISTINCT FROM NEW.selling_price THEN
      v_action := 'price_changed';
    ELSE
      v_action := 'updated';
    END IF;
  END IF;
  v_reason := nullif(current_setting('medersales.product_audit_reason', true), '');
  INSERT INTO public.product_audit_logs (
    business_id, product_id, product_name, action,
    old_values, new_values, reason, actor_id
  ) VALUES (
    v_business_id, v_product_id, v_product_name, v_action,
    v_old, v_new, v_reason, auth.uid()
  );
  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION private.update_product(
  p_business_id uuid, p_product_id uuid, p_name text, p_barcode text, p_sku text,
  p_purchase_price numeric, p_selling_price numeric, p_low_stock_threshold numeric
)
RETURNS public.products
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_product public.products;
  v_can_change_prices boolean;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF NOT private.can_manage_inventory(p_business_id) THEN RAISE EXCEPTION 'Business access denied'; END IF;
  IF length(trim(coalesce(p_name,''))) NOT BETWEEN 1 AND 180 THEN RAISE EXCEPTION 'Enter a valid product name'; END IF;
  IF p_low_stock_threshold IS NULL OR p_low_stock_threshold < 0 THEN
    RAISE EXCEPTION 'Stock threshold cannot be negative';
  END IF;

  SELECT * INTO v_product FROM public.products
  WHERE id=p_product_id AND business_id=p_business_id AND is_active=true
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;

  v_can_change_prices := private.can_manage_product_prices(p_business_id);
  IF v_can_change_prices THEN
    IF p_purchase_price IS NULL OR p_selling_price IS NULL
       OR p_purchase_price < 0 OR p_selling_price < 0 THEN
      RAISE EXCEPTION 'Prices cannot be negative';
    END IF;
    v_product.purchase_price := p_purchase_price;
    v_product.selling_price := p_selling_price;
  ELSE
    IF p_selling_price IS DISTINCT FROM v_product.selling_price THEN
      RAISE EXCEPTION 'Only the owner, admin or manager can change product prices';
    END IF;
  END IF;

  UPDATE public.products
  SET name=trim(p_name),
      barcode=nullif(trim(coalesce(p_barcode,'')),''),
      sku=nullif(trim(coalesce(p_sku,'')),''),
      purchase_price=v_product.purchase_price,
      selling_price=v_product.selling_price,
      low_stock_threshold=p_low_stock_threshold,
      updated_at=now()
  WHERE id=p_product_id AND business_id=p_business_id
  RETURNING * INTO v_product;

  IF NOT private.can_view_financials(p_business_id) THEN
    v_product.purchase_price := NULL;
  END IF;
  RETURN v_product;
END;
$function$;

CREATE OR REPLACE FUNCTION private.set_product_active(
  p_business_id uuid, p_product_id uuid, p_is_active boolean, p_reason text DEFAULT NULL
)
RETURNS public.products
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_product public.products;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_inventory(p_business_id) THEN
    RAISE EXCEPTION 'Business access denied';
  END IF;
  SELECT * INTO v_product FROM public.products
  WHERE id=p_product_id AND business_id=p_business_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF v_product.is_active IS NOT DISTINCT FROM p_is_active THEN
    IF NOT private.can_view_financials(p_business_id) THEN v_product.purchase_price := NULL; END IF;
    RETURN v_product;
  END IF;
  PERFORM set_config('medersales.product_audit_reason', coalesce(nullif(trim(p_reason),''),''), true);
  UPDATE public.products
  SET is_active=p_is_active, updated_at=now()
  WHERE id=p_product_id AND business_id=p_business_id
  RETURNING * INTO v_product;
  PERFORM set_config('medersales.product_audit_reason','',true);
  IF NOT private.can_view_financials(p_business_id) THEN v_product.purchase_price := NULL; END IF;
  RETURN v_product;
END;
$function$;
