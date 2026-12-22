CREATE OR REPLACE VIEW public.stock_movements_catalog
WITH (security_invoker = true, security_barrier = true)
AS
SELECT
  sm.id,
  sm.business_id,
  sm.product_id,
  p.name AS product_name,
  sm.quantity_delta,
  sm.movement_type,
  private.stock_movement_cost_for_member(sm.business_id,sm.id) AS unit_cost,
  sm.reference_type,
  sm.reference_id,
  sm.note,
  sm.created_by,
  sm.created_at,
  sm.client_operation_id,
  p.unit AS product_unit
FROM public.stock_movements sm
JOIN public.products p ON p.id=sm.product_id AND p.business_id=sm.business_id
WHERE private.is_business_member(sm.business_id);

NOTIFY pgrst, 'reload schema';
