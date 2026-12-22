-- Prevent cashiers from reading product cost and sale-item cost fields directly.
CREATE OR REPLACE VIEW public.products_catalog
WITH (security_barrier = true)
AS
SELECT
  p.id,
  p.business_id,
  p.name,
  p.barcode,
  p.sku,
  CASE WHEN private.can_view_financials(p.business_id) THEN p.purchase_price ELSE NULL::numeric END AS purchase_price,
  p.selling_price,
  p.stock_quantity,
  p.low_stock_threshold,
  p.unit,
  p.is_active
FROM public.products p
WHERE private.is_business_member(p.business_id);

CREATE OR REPLACE VIEW public.sale_items_catalog
WITH (security_barrier = true)
AS
SELECT
  si.id,
  si.business_id,
  si.sale_id,
  si.product_id,
  si.product_name_snapshot,
  si.quantity,
  si.unit_price,
  CASE WHEN private.can_view_financials(si.business_id) THEN si.unit_cost ELSE NULL::numeric END AS unit_cost,
  si.line_total,
  si.created_at
FROM public.sale_items si
WHERE private.is_business_member(si.business_id);

REVOKE SELECT ON public.products FROM authenticated;
GRANT SELECT (
  id,business_id,name,sku,barcode,category,unit,selling_price,
  stock_quantity,low_stock_threshold,image_url,is_active,created_by,created_at,updated_at
) ON public.products TO authenticated;

REVOKE SELECT ON public.sale_items FROM authenticated;
GRANT SELECT (
  id,business_id,sale_id,product_id,product_name_snapshot,
  quantity,unit_price,line_total,created_at
) ON public.sale_items TO authenticated;

GRANT SELECT ON public.products_catalog TO authenticated;
GRANT SELECT ON public.sale_items_catalog TO authenticated;

ALTER FUNCTION public.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) SECURITY DEFINER;
ALTER FUNCTION public.adjust_stock(uuid,uuid,numeric,text,uuid) SECURITY DEFINER;
ALTER FUNCTION public.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) SECURITY DEFINER;

CREATE OR REPLACE FUNCTION public.update_product(
  p_business_id uuid,
  p_product_id uuid,
  p_name text,
  p_barcode text,
  p_sku text,
  p_purchase_price numeric,
  p_selling_price numeric,
  p_low_stock_threshold numeric
)
RETURNS public.products
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.products;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;
  IF NOT private.can_manage_inventory(p_business_id) THEN
    RAISE EXCEPTION 'Business access denied';
  END IF;
  IF length(trim(coalesce(p_name,''))) NOT BETWEEN 1 AND 180 THEN
    RAISE EXCEPTION 'Enter a valid product name';
  END IF;
  IF p_purchase_price IS NULL OR p_selling_price IS NULL OR p_low_stock_threshold IS NULL
     OR p_purchase_price < 0 OR p_selling_price < 0 OR p_low_stock_threshold < 0 THEN
    RAISE EXCEPTION 'Prices and stock thresholds cannot be negative';
  END IF;

  UPDATE public.products
  SET name=trim(p_name),
      barcode=nullif(trim(coalesce(p_barcode,'')),''),
      sku=nullif(trim(coalesce(p_sku,'')),''),
      purchase_price=p_purchase_price,
      selling_price=p_selling_price,
      low_stock_threshold=p_low_stock_threshold,
      updated_at=now()
  WHERE id=p_product_id AND business_id=p_business_id AND is_active=true
  RETURNING * INTO v_product;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Product not found';
  END IF;
  RETURN v_product;
END;
$$;

REVOKE ALL ON FUNCTION public.update_product(uuid,uuid,text,text,text,numeric,numeric,numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_product(uuid,uuid,text,text,text,numeric,numeric,numeric) TO authenticated;

REVOKE ALL ON FUNCTION public.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) TO authenticated;
REVOKE ALL ON FUNCTION public.adjust_stock(uuid,uuid,numeric,text,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.adjust_stock(uuid,uuid,numeric,text,uuid) TO authenticated;
REVOKE ALL ON FUNCTION public.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) TO authenticated;

NOTIFY pgrst, 'reload schema';
