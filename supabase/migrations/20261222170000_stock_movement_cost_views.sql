-- Mask stock-ledger unit costs from cashier role while exposing movement history.
CREATE OR REPLACE FUNCTION private.stock_movement_cost_for_member(p_business_id uuid,p_movement_id uuid)
RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN auth.uid() IS NOT NULL AND private.can_view_financials(p_business_id)
    THEN (SELECT sm.unit_cost FROM public.stock_movements sm WHERE sm.id=p_movement_id AND sm.business_id=p_business_id)
    ELSE NULL::numeric
  END;
$$;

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
  sm.client_operation_id
FROM public.stock_movements sm
JOIN public.products p ON p.id=sm.product_id AND p.business_id=sm.business_id
WHERE private.is_business_member(sm.business_id);

REVOKE SELECT ON public.stock_movements FROM authenticated;
GRANT SELECT (
  id,business_id,product_id,quantity_delta,movement_type,
  reference_type,reference_id,note,created_by,created_at,client_operation_id
) ON public.stock_movements TO authenticated;
GRANT SELECT ON public.stock_movements_catalog TO authenticated;

REVOKE ALL ON FUNCTION private.stock_movement_cost_for_member(uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.stock_movement_cost_for_member(uuid,uuid) TO authenticated;

NOTIFY pgrst, 'reload schema';
