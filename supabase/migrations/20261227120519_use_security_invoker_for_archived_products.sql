-- Keep the archived catalog security-invoker and grant only non-sensitive product columns.
REVOKE SELECT ON TABLE public.products FROM authenticated;
GRANT SELECT (
  id, business_id, name, barcode, sku, selling_price,
  stock_quantity, unit, category, brand, is_active
) ON TABLE public.products TO authenticated;

CREATE OR REPLACE VIEW public.archived_products_catalog
WITH (security_invoker = true, security_barrier = true)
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
