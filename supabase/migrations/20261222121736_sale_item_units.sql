CREATE OR REPLACE VIEW public.sale_items_catalog
WITH (security_invoker = true, security_barrier = true)
AS
SELECT
  si.id,
  si.business_id,
  si.sale_id,
  si.product_id,
  si.product_name_snapshot,
  si.quantity,
  si.unit_price,
  private.sale_item_cost_for_member(si.business_id,si.id) AS unit_cost,
  si.line_total,
  si.created_at,
  COALESCE(p.unit,'piece') AS product_unit
FROM public.sale_items si
LEFT JOIN public.products p ON p.id=si.product_id AND p.business_id=si.business_id
WHERE private.is_business_member(si.business_id);

NOTIFY pgrst, 'reload schema';
