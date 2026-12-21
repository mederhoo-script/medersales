ALTER TABLE public.stock_movements
  ADD COLUMN IF NOT EXISTS client_operation_id uuid;
CREATE UNIQUE INDEX IF NOT EXISTS stock_movements_business_client_operation_uidx
  ON public.stock_movements(business_id,client_operation_id)
  WHERE client_operation_id IS NOT NULL;

DROP FUNCTION public.adjust_stock(uuid,uuid,numeric,text);
CREATE FUNCTION public.adjust_stock(
  p_business_id uuid,
  p_product_id uuid,
  p_quantity_delta numeric,
  p_note text,
  p_client_operation_id uuid
)
RETURNS public.products
LANGUAGE plpgsql
SET search_path = ''
AS $function$
DECLARE
  v_product public.products;
  v_existing public.stock_movements;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF NOT private.can_write_business(p_business_id) THEN RAISE EXCEPTION 'Business access denied'; END IF;
  IF p_client_operation_id IS NULL THEN RAISE EXCEPTION 'Stock adjustment operation ID is required'; END IF;
  IF p_quantity_delta IS NULL OR p_quantity_delta=0 THEN RAISE EXCEPTION 'Enter a non-zero stock adjustment'; END IF;

  SELECT * INTO v_existing
  FROM public.stock_movements
  WHERE business_id=p_business_id AND client_operation_id=p_client_operation_id;
  IF FOUND THEN
    IF v_existing.product_id<>p_product_id OR v_existing.quantity_delta<>p_quantity_delta THEN
      RAISE EXCEPTION 'Stock adjustment operation ID was reused with different values';
    END IF;
    SELECT * INTO v_product FROM public.products
    WHERE id=p_product_id AND business_id=p_business_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;
    RETURN v_product;
  END IF;

  SELECT * INTO v_product FROM public.products
  WHERE id=p_product_id AND business_id=p_business_id AND is_active=true
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Product not found'; END IF;

  SELECT * INTO v_existing
  FROM public.stock_movements
  WHERE business_id=p_business_id AND client_operation_id=p_client_operation_id;
  IF FOUND THEN
    IF v_existing.product_id<>p_product_id OR v_existing.quantity_delta<>p_quantity_delta THEN
      RAISE EXCEPTION 'Stock adjustment operation ID was reused with different values';
    END IF;
    RETURN v_product;
  END IF;

  IF v_product.stock_quantity+p_quantity_delta<0 THEN
    RAISE EXCEPTION 'Stock adjustment would make inventory negative';
  END IF;

  PERFORM set_config('medersales.allow_stock_change','on',true);
  PERFORM set_config('medersales.allow_stock_movement','on',true);

  UPDATE public.products
  SET stock_quantity=stock_quantity+p_quantity_delta,updated_at=now()
  WHERE id=p_product_id AND business_id=p_business_id
  RETURNING * INTO v_product;

  INSERT INTO public.stock_movements(
    business_id,product_id,quantity_delta,movement_type,unit_cost,created_by,note,client_operation_id
  ) VALUES(
    p_business_id,p_product_id,p_quantity_delta,
    CASE WHEN p_quantity_delta>0 THEN 'purchase' ELSE 'adjustment' END,
    v_product.purchase_price,auth.uid(),nullif(trim(coalesce(p_note,'')),''),p_client_operation_id
  );

  PERFORM set_config('medersales.allow_stock_change','',true);
  PERFORM set_config('medersales.allow_stock_movement','',true);
  RETURN v_product;
END;
$function$;

REVOKE ALL ON FUNCTION public.adjust_stock(uuid,uuid,numeric,text,uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.adjust_stock(uuid,uuid,numeric,text,uuid) TO authenticated,service_role;
