-- Move privileged writes and cost lookups into non-exposed, guarded helpers.
DO $$
DECLARE
  r record;
  v_definition text;
  v_private_definition text;
BEGIN
  FOR r IN
    SELECT p.oid,p.proname
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public'
      AND p.proname IN ('add_product','adjust_stock','record_sale','update_product')
  LOOP
    v_definition := pg_get_functiondef(r.oid);
    v_private_definition := replace(
      v_definition,
      'FUNCTION public.'||r.proname||'(',
      'FUNCTION private.'||r.proname||'('
    );
    IF v_private_definition = v_definition THEN
      RAISE EXCEPTION 'Could not move function % into private schema',r.proname;
    END IF;
    EXECUTE v_private_definition;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION private.product_cost_for_member(p_business_id uuid,p_product_id uuid)
RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN auth.uid() IS NOT NULL AND private.can_view_financials(p_business_id)
    THEN (SELECT p.purchase_price FROM public.products p WHERE p.id=p_product_id AND p.business_id=p_business_id)
    ELSE NULL::numeric
  END;
$$;

CREATE OR REPLACE FUNCTION private.sale_item_cost_for_member(p_business_id uuid,p_sale_item_id uuid)
RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN auth.uid() IS NOT NULL AND private.can_view_financials(p_business_id)
    THEN (SELECT si.unit_cost FROM public.sale_items si WHERE si.id=p_sale_item_id AND si.business_id=p_business_id)
    ELSE NULL::numeric
  END;
$$;

CREATE OR REPLACE VIEW public.products_catalog
WITH (security_invoker = true, security_barrier = true)
AS
SELECT
  p.id,
  p.business_id,
  p.name,
  p.barcode,
  p.sku,
  private.product_cost_for_member(p.business_id,p.id) AS purchase_price,
  p.selling_price,
  p.stock_quantity,
  p.low_stock_threshold,
  p.unit,
  p.is_active
FROM public.products p
WHERE private.is_business_member(p.business_id);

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
  si.created_at
FROM public.sale_items si
WHERE private.is_business_member(si.business_id);

CREATE OR REPLACE FUNCTION public.add_product(
  p_business_id uuid,p_name text,p_barcode text,p_sku text,
  p_purchase_price numeric,p_selling_price numeric,p_quantity numeric,
  p_low_stock_threshold numeric,p_unit text DEFAULT 'piece'::text
)
RETURNS public.products
LANGUAGE sql SECURITY INVOKER SET search_path = ''
AS $$ SELECT private.add_product($1,$2,$3,$4,$5,$6,$7,$8,$9); $$;

CREATE OR REPLACE FUNCTION public.adjust_stock(
  p_business_id uuid,p_product_id uuid,p_quantity_delta numeric,
  p_note text,p_client_operation_id uuid
)
RETURNS public.products
LANGUAGE sql SECURITY INVOKER SET search_path = ''
AS $$ SELECT private.adjust_stock($1,$2,$3,$4,$5); $$;

CREATE OR REPLACE FUNCTION public.record_sale(
  p_business_id uuid,p_client_operation_id uuid,p_items jsonb,
  p_payment_method text DEFAULT 'cash'::text,
  p_amount_paid numeric DEFAULT NULL::numeric,
  p_discount numeric DEFAULT 0,
  p_note text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE sql SECURITY INVOKER SET search_path = ''
AS $$ SELECT private.record_sale($1,$2,$3,$4,$5,$6,$7); $$;

CREATE OR REPLACE FUNCTION public.update_product(
  p_business_id uuid,p_product_id uuid,p_name text,p_barcode text,p_sku text,
  p_purchase_price numeric,p_selling_price numeric,p_low_stock_threshold numeric
)
RETURNS public.products
LANGUAGE sql SECURITY INVOKER SET search_path = ''
AS $$ SELECT private.update_product($1,$2,$3,$4,$5,$6,$7,$8); $$;

REVOKE ALL ON FUNCTION private.product_cost_for_member(uuid,uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION private.sale_item_cost_for_member(uuid,uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION private.product_cost_for_member(uuid,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.sale_item_cost_for_member(uuid,uuid) TO authenticated;

REVOKE ALL ON FUNCTION private.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.adjust_stock(uuid,uuid,numeric,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.update_product(uuid,uuid,text,text,text,numeric,numeric,numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) TO authenticated;
GRANT EXECUTE ON FUNCTION private.adjust_stock(uuid,uuid,numeric,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION private.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) TO authenticated;
GRANT EXECUTE ON FUNCTION private.update_product(uuid,uuid,text,text,text,numeric,numeric,numeric) TO authenticated;

REVOKE ALL ON FUNCTION public.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.adjust_stock(uuid,uuid,numeric,text,uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_product(uuid,uuid,text,text,text,numeric,numeric,numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.adjust_stock(uuid,uuid,numeric,text,uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_product(uuid,uuid,text,text,text,numeric,numeric,numeric) TO authenticated;

NOTIFY pgrst, 'reload schema';
