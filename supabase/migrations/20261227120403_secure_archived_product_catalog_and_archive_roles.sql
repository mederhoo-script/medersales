-- Expose only safe archived-product fields and restrict archive/restore to owners and managers.

CREATE OR REPLACE VIEW public.archived_products_catalog
WITH (security_barrier = true)
AS
SELECT
  p.id,
  p.business_id,
  p.name,
  p.barcode,
  p.sku,
  p.selling_price,
  p.stock_quantity,
  p.unit,
  p.category,
  p.brand
FROM public.products p
WHERE p.is_active = false
  AND private.can_manage_product_prices(p.business_id);

REVOKE ALL ON public.archived_products_catalog FROM PUBLIC, anon;
GRANT SELECT ON public.archived_products_catalog TO authenticated;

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
  IF auth.uid() IS NULL OR NOT private.can_manage_product_prices(p_business_id) THEN
    RAISE EXCEPTION 'Only the owner, admin or manager can archive or restore products';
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
