-- Sale reversal must pass the guarded inventory and stock-movement write paths.
CREATE OR REPLACE FUNCTION private.void_sale(
  p_business_id uuid,p_sale_id uuid,p_client_operation_id uuid,p_reason text,p_refund_method text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale public.sales;
  v_existing public.sale_refunds;
  v_refund public.sale_refunds;
  v_item public.sale_items;
  v_product public.products;
  v_movement_operation uuid;
  v_item_count integer:=0;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_finance(p_business_id) THEN RAISE EXCEPTION 'Business access denied'; END IF;
  IF p_client_operation_id IS NULL THEN RAISE EXCEPTION 'Operation ID is required'; END IF;
  IF length(trim(coalesce(p_reason,''))) NOT BETWEEN 3 AND 200 THEN RAISE EXCEPTION 'Enter a reason between 3 and 200 characters'; END IF;
  IF p_refund_method NOT IN ('cash','transfer','card','pos','other') THEN RAISE EXCEPTION 'Choose a valid refund method'; END IF;

  SELECT * INTO v_existing FROM public.sale_refunds
  WHERE business_id=p_business_id AND client_operation_id=p_client_operation_id;
  IF FOUND THEN
    RETURN jsonb_build_object('sale_id',v_existing.sale_id,'refund_id',v_existing.id,
      'refund_amount',v_existing.refund_amount,'status','voided','replayed',true);
  END IF;

  SELECT * INTO v_sale FROM public.sales
  WHERE business_id=p_business_id AND id=p_sale_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale not found'; END IF;
  IF v_sale.status<>'completed' THEN RAISE EXCEPTION 'Only completed sales can be voided'; END IF;

  PERFORM set_config('medersales.allow_stock_change','on',true);
  PERFORM set_config('medersales.allow_stock_movement','on',true);

  INSERT INTO public.sale_refunds(
    business_id,sale_id,refund_amount,refund_method,reason,created_by,client_operation_id
  ) VALUES(
    p_business_id,p_sale_id,v_sale.amount_paid,p_refund_method,trim(p_reason),auth.uid(),p_client_operation_id
  ) RETURNING * INTO v_refund;

  FOR v_item IN
    SELECT * FROM public.sale_items WHERE business_id=p_business_id AND sale_id=p_sale_id ORDER BY id
  LOOP
    UPDATE public.products SET stock_quantity=stock_quantity+v_item.quantity,updated_at=now()
    WHERE business_id=p_business_id AND id=v_item.product_id RETURNING * INTO v_product;
    IF NOT FOUND THEN RAISE EXCEPTION 'Product for sale item % was not found',v_item.id; END IF;

    INSERT INTO public.sale_refund_items(
      business_id,refund_id,sale_item_id,product_id,product_name_snapshot,quantity,unit_price,unit_cost,line_total
    ) VALUES(
      p_business_id,v_refund.id,v_item.id,v_item.product_id,v_item.product_name_snapshot,
      v_item.quantity,v_item.unit_price,v_item.unit_cost,v_item.line_total
    );

    v_movement_operation:=md5(p_client_operation_id::text||v_item.id::text)::uuid;
    INSERT INTO public.stock_movements(
      business_id,product_id,quantity_delta,movement_type,unit_cost,reference_type,reference_id,note,created_by,client_operation_id
    ) VALUES(
      p_business_id,v_item.product_id,v_item.quantity,'return',v_item.unit_cost,
      'sale_void',p_sale_id,trim(p_reason),auth.uid(),v_movement_operation
    );
    v_item_count:=v_item_count+1;
  END LOOP;

  IF v_item_count=0 THEN RAISE EXCEPTION 'Sale has no items to restore'; END IF;
  UPDATE public.sales SET status='voided',
    payment_status=CASE WHEN v_sale.amount_paid>0 THEN 'refunded' ELSE 'unpaid' END
  WHERE business_id=p_business_id AND id=p_sale_id;

  PERFORM set_config('medersales.allow_stock_change','',true);
  PERFORM set_config('medersales.allow_stock_movement','',true);
  RETURN jsonb_build_object('sale_id',p_sale_id,'refund_id',v_refund.id,
    'refund_amount',v_refund.refund_amount,'items_restored',v_item_count,'status','voided','replayed',false);
END;
$$;
REVOKE ALL ON FUNCTION private.void_sale(uuid,uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.void_sale(uuid,uuid,uuid,text,text) TO authenticated;
NOTIFY pgrst,'reload schema';
