-- Reject idempotency-key reuse when a retry changes the original financial operation.
-- Exact retries remain safe; changed payloads fail closed instead of returning an unrelated prior result.

CREATE OR REPLACE FUNCTION private.record_sale(
  p_business_id uuid,
  p_client_operation_id uuid,
  p_items jsonb,
  p_payment_method text DEFAULT 'cash'::text,
  p_amount_paid numeric DEFAULT NULL::numeric,
  p_discount numeric DEFAULT 0,
  p_note text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_sale_id uuid := gen_random_uuid();
  v_receipt text;
  v_subtotal numeric(14,2) := 0;
  v_total numeric(14,2) := 0;
  v_paid numeric(14,2);
  v_item jsonb;
  v_product public.products%rowtype;
  v_qty numeric(14,3);
  v_price numeric(14,2);
  v_cost numeric(14,2);
  v_line numeric(14,2);
  v_existing public.sales%rowtype;
  v_initial_payment public.sale_payments%rowtype;
  v_expected_paid numeric(14,2);
  v_existing_item_count integer;
  v_requested_item_count integer;
  v_expected_initial_method text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF NOT private.can_record_sales(p_business_id) THEN RAISE EXCEPTION 'Business access denied'; END IF;
  PERFORM set_config('medersales.allow_sale_write', 'on', true);
  PERFORM set_config('medersales.allow_stock_change', 'on', true);
  PERFORM set_config('medersales.allow_stock_movement', 'on', true);

  IF p_client_operation_id IS NULL THEN RAISE EXCEPTION 'Operation ID is required'; END IF;
  IF jsonb_typeof(p_items)<>'array' OR jsonb_array_length(p_items)=0 THEN RAISE EXCEPTION 'At least one sale item is required'; END IF;
  IF p_discount<0 THEN RAISE EXCEPTION 'Discount cannot be negative'; END IF;
  IF p_payment_method NOT IN ('cash','transfer','card','pos','credit','mixed') THEN RAISE EXCEPTION 'Invalid payment method'; END IF;

  SELECT * INTO v_existing
  FROM public.sales
  WHERE business_id=p_business_id AND client_operation_id=p_client_operation_id;

  IF FOUND THEN
    IF v_existing.discount IS DISTINCT FROM p_discount
       OR v_existing.note IS DISTINCT FROM p_note THEN
      RAISE EXCEPTION 'Sale operation ID was reused with different values';
    END IF;

    SELECT count(*) INTO v_requested_item_count
    FROM jsonb_array_elements(p_items);
    SELECT count(*) INTO v_existing_item_count
    FROM public.sale_items
    WHERE business_id=p_business_id AND sale_id=v_existing.id;

    IF v_requested_item_count<>v_existing_item_count OR EXISTS (
      WITH requested AS (
        SELECT
          (item->>'product_id')::uuid AS product_id,
          sum((item->>'quantity')::numeric) AS quantity,
          bool_and(item ? 'unit_price' AND item->>'unit_price' IS NOT NULL) AS all_prices_supplied,
          sum(round((item->>'unit_price')::numeric*(item->>'quantity')::numeric,2)) AS line_total
        FROM jsonb_array_elements(p_items) AS item
        GROUP BY (item->>'product_id')::uuid
      ),
      recorded AS (
        SELECT product_id,sum(quantity) AS quantity,sum(line_total) AS line_total
        FROM public.sale_items
        WHERE business_id=p_business_id AND sale_id=v_existing.id
        GROUP BY product_id
      )
      SELECT 1
      FROM requested r
      FULL JOIN recorded s USING(product_id)
      WHERE r.product_id IS NULL
         OR s.product_id IS NULL
         OR r.quantity IS DISTINCT FROM s.quantity
         OR (r.all_prices_supplied AND r.line_total IS DISTINCT FROM s.line_total)
    ) THEN
      RAISE EXCEPTION 'Sale operation ID was reused with different items';
    END IF;

    v_expected_paid:=least(greatest(coalesce(p_amount_paid,v_existing.total),0),v_existing.total);
    SELECT * INTO v_initial_payment
    FROM public.sale_payments
    WHERE business_id=p_business_id
      AND sale_id=v_existing.id
      AND client_operation_id=md5('medersales-initial-payment:'||p_client_operation_id::text)::uuid;

    IF coalesce(v_initial_payment.amount,0) IS DISTINCT FROM v_expected_paid THEN
      RAISE EXCEPTION 'Sale operation ID was reused with a different initial payment';
    END IF;

    IF v_expected_paid>0 THEN
      v_expected_initial_method:=CASE
        WHEN p_payment_method IN ('cash','transfer','card','pos') THEN p_payment_method
        ELSE 'other'
      END;
      IF v_initial_payment.payment_method IS DISTINCT FROM v_expected_initial_method THEN
        RAISE EXCEPTION 'Sale operation ID was reused with a different initial payment method';
      END IF;
    END IF;

    PERFORM set_config('medersales.allow_sale_write', '', true);
    PERFORM set_config('medersales.allow_stock_change', '', true);
    PERFORM set_config('medersales.allow_stock_movement', '', true);
    RETURN jsonb_build_object(
      'sale_id',v_existing.id,
      'receipt_number',v_existing.receipt_number,
      'total',v_existing.total,
      'replayed',true
    );
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
    IF coalesce(v_item->>'product_id','')='' THEN RAISE EXCEPTION 'Every item needs a product'; END IF;
    v_qty:=(v_item->>'quantity')::numeric;
    IF v_qty<=0 THEN RAISE EXCEPTION 'Quantity must be greater than zero'; END IF;
    SELECT * INTO v_product
    FROM public.products
    WHERE id=(v_item->>'product_id')::uuid
      AND business_id=p_business_id
      AND is_active=true
    FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'A selected product is unavailable'; END IF;
    IF v_product.stock_quantity<v_qty THEN RAISE EXCEPTION 'Insufficient stock for %',v_product.name; END IF;
    v_price:=coalesce((v_item->>'unit_price')::numeric,v_product.selling_price);
    IF v_price<0 THEN RAISE EXCEPTION 'Invalid selling price'; END IF;
    v_subtotal:=v_subtotal+round(v_price*v_qty,2);
  END LOOP;

  v_total:=greatest(v_subtotal-p_discount,0);
  v_paid:=least(greatest(coalesce(p_amount_paid,v_total),0),v_total);
  v_receipt:='MS-'||to_char(now() at time zone 'UTC','YYMMDD')||'-'||upper(substr(replace(v_sale_id::text,'-',''),1,8));

  INSERT INTO public.sales(
    id,business_id,receipt_number,subtotal,discount,total,amount_paid,
    payment_method,payment_status,status,note,sold_by,client_operation_id
  )
  VALUES(
    v_sale_id,p_business_id,v_receipt,v_subtotal,p_discount,v_total,v_paid,
    p_payment_method,
    CASE WHEN v_paid>=v_total THEN 'paid' WHEN v_paid>0 THEN 'partial' ELSE 'unpaid' END,
    'completed',p_note,auth.uid(),p_client_operation_id
  );

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
    SELECT * INTO v_product
    FROM public.products
    WHERE id=(v_item->>'product_id')::uuid AND business_id=p_business_id
    FOR UPDATE;
    v_qty:=(v_item->>'quantity')::numeric;
    v_price:=coalesce((v_item->>'unit_price')::numeric,v_product.selling_price);
    v_cost:=v_product.purchase_price;
    v_line:=round(v_price*v_qty,2);

    INSERT INTO public.sale_items(
      business_id,sale_id,product_id,product_name_snapshot,
      quantity,unit_price,unit_cost,line_total
    )
    VALUES(
      p_business_id,v_sale_id,v_product.id,v_product.name,
      v_qty,v_price,v_cost,v_line
    );

    UPDATE public.products
    SET stock_quantity=stock_quantity-v_qty,updated_at=now()
    WHERE id=v_product.id AND business_id=p_business_id;

    INSERT INTO public.stock_movements(
      business_id,product_id,quantity_delta,movement_type,unit_cost,
      reference_type,reference_id,created_by
    )
    VALUES(
      p_business_id,v_product.id,-v_qty,'sale',v_cost,
      'sale',v_sale_id,auth.uid()
    );
  END LOOP;

  PERFORM set_config('medersales.allow_sale_write', '', true);
  PERFORM set_config('medersales.allow_stock_change', '', true);
  PERFORM set_config('medersales.allow_stock_movement', '', true);
  RETURN jsonb_build_object(
    'sale_id',v_sale_id,
    'receipt_number',v_receipt,
    'subtotal',v_subtotal,
    'total',v_total,
    'amount_paid',v_paid,
    'replayed',false
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.record_sale_payment(
  p_business_id uuid,
  p_sale_id uuid,
  p_client_operation_id uuid,
  p_amount numeric,
  p_payment_method text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  v_sale public.sales;
  v_payment public.sale_payments;
  v_new_paid numeric(14,2);
  v_balance numeric(14,2);
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_finance(p_business_id) THEN
    RAISE EXCEPTION 'Business finance access denied';
  END IF;
  IF p_client_operation_id IS NULL THEN RAISE EXCEPTION 'Operation ID is required'; END IF;
  IF p_amount IS NULL OR p_amount<=0 THEN RAISE EXCEPTION 'Payment must be greater than zero'; END IF;
  IF p_payment_method NOT IN ('cash','transfer','card','pos','other') THEN RAISE EXCEPTION 'Invalid payment method'; END IF;

  SELECT * INTO v_payment
  FROM public.sale_payments
  WHERE business_id=p_business_id AND client_operation_id=p_client_operation_id;

  IF FOUND THEN
    IF v_payment.sale_id IS DISTINCT FROM p_sale_id
       OR v_payment.amount IS DISTINCT FROM p_amount
       OR v_payment.payment_method IS DISTINCT FROM p_payment_method THEN
      RAISE EXCEPTION 'Payment operation ID was reused with different values';
    END IF;

    SELECT * INTO v_sale
    FROM public.sales
    WHERE business_id=p_business_id AND id=v_payment.sale_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Sale for this payment operation was not found'; END IF;

    RETURN jsonb_build_object(
      'sale_id',v_sale.id,
      'payment_id',v_payment.id,
      'amount_paid',v_sale.amount_paid,
      'balance',greatest(v_sale.total-v_sale.amount_paid,0),
      'payment_status',v_sale.payment_status,
      'replayed',true
    );
  END IF;

  PERFORM set_config('medersales.allow_sale_payment','on',true);
  SELECT * INTO v_sale
  FROM public.sales
  WHERE business_id=p_business_id AND id=p_sale_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale not found'; END IF;
  IF v_sale.status<>'completed' OR v_sale.payment_status='refunded' THEN
    RAISE EXCEPTION 'This sale cannot receive payments';
  END IF;

  v_balance:=greatest(v_sale.total-v_sale.amount_paid,0);
  IF p_amount>v_balance THEN RAISE EXCEPTION 'Payment is greater than the outstanding balance'; END IF;

  v_new_paid:=v_sale.amount_paid+p_amount;
  INSERT INTO public.sale_payments(
    business_id,sale_id,amount,payment_method,client_operation_id,received_by
  )
  VALUES(p_business_id,p_sale_id,p_amount,p_payment_method,p_client_operation_id,auth.uid())
  RETURNING * INTO v_payment;

  UPDATE public.sales
  SET amount_paid=v_new_paid,
      payment_status=CASE WHEN v_new_paid>=total THEN 'paid' ELSE 'partial' END,
      payment_method=CASE
        WHEN payment_method IN ('credit','mixed') THEN p_payment_method
        WHEN payment_method<>p_payment_method THEN 'mixed'
        ELSE payment_method
      END
  WHERE id=p_sale_id AND business_id=p_business_id
  RETURNING * INTO v_sale;

  RETURN jsonb_build_object(
    'sale_id',v_sale.id,
    'payment_id',v_payment.id,
    'amount_paid',v_sale.amount_paid,
    'balance',greatest(v_sale.total-v_sale.amount_paid,0),
    'payment_status',v_sale.payment_status,
    'replayed',false
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.record_sale_payment(uuid,uuid,uuid,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_sale_payment(uuid,uuid,uuid,numeric,text) TO authenticated;

CREATE OR REPLACE FUNCTION private.void_sale(
  p_business_id uuid,
  p_sale_id uuid,
  p_client_operation_id uuid,
  p_reason text,
  p_refund_method text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_sale public.sales;
  v_existing public.sale_refunds;
  v_refund public.sale_refunds;
  v_item public.sale_items;
  v_product public.products;
  v_movement_operation uuid;
  v_item_count integer:=0;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_finance(p_business_id) THEN
    RAISE EXCEPTION 'Business access denied';
  END IF;
  IF p_client_operation_id IS NULL THEN RAISE EXCEPTION 'Operation ID is required'; END IF;
  IF length(trim(coalesce(p_reason,''))) NOT BETWEEN 3 AND 200 THEN
    RAISE EXCEPTION 'Enter a reason between 3 and 200 characters';
  END IF;
  IF p_refund_method NOT IN ('cash','transfer','card','pos','other') THEN
    RAISE EXCEPTION 'Choose a valid refund method';
  END IF;

  SELECT * INTO v_existing
  FROM public.sale_refunds
  WHERE business_id=p_business_id AND client_operation_id=p_client_operation_id;

  IF FOUND THEN
    IF v_existing.sale_id IS DISTINCT FROM p_sale_id
       OR v_existing.refund_method IS DISTINCT FROM p_refund_method
       OR v_existing.reason IS DISTINCT FROM trim(p_reason) THEN
      RAISE EXCEPTION 'Refund operation ID was reused with different values';
    END IF;
    RETURN jsonb_build_object(
      'sale_id',v_existing.sale_id,
      'refund_id',v_existing.id,
      'refund_amount',v_existing.refund_amount,
      'status','voided',
      'replayed',true
    );
  END IF;

  SELECT * INTO v_sale
  FROM public.sales
  WHERE business_id=p_business_id AND id=p_sale_id
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale not found'; END IF;
  IF v_sale.status<>'completed' THEN RAISE EXCEPTION 'Only completed sales can be voided'; END IF;

  PERFORM set_config('medersales.allow_stock_change','on',true);
  PERFORM set_config('medersales.allow_stock_movement','on',true);

  INSERT INTO public.sale_refunds(
    business_id,sale_id,refund_amount,refund_method,reason,created_by,client_operation_id
  )
  VALUES(
    p_business_id,p_sale_id,v_sale.amount_paid,p_refund_method,trim(p_reason),auth.uid(),p_client_operation_id
  )
  RETURNING * INTO v_refund;

  FOR v_item IN
    SELECT * FROM public.sale_items
    WHERE business_id=p_business_id AND sale_id=p_sale_id
    ORDER BY id
  LOOP
    UPDATE public.products
    SET stock_quantity=stock_quantity+v_item.quantity,updated_at=now()
    WHERE business_id=p_business_id AND id=v_item.product_id
    RETURNING * INTO v_product;
    IF NOT FOUND THEN RAISE EXCEPTION 'Product for sale item % was not found',v_item.id; END IF;

    INSERT INTO public.sale_refund_items(
      business_id,refund_id,sale_item_id,product_id,product_name_snapshot,
      quantity,unit_price,unit_cost,line_total
    )
    VALUES(
      p_business_id,v_refund.id,v_item.id,v_item.product_id,v_item.product_name_snapshot,
      v_item.quantity,v_item.unit_price,v_item.unit_cost,v_item.line_total
    );

    v_movement_operation:=md5(p_client_operation_id::text||v_item.id::text)::uuid;
    INSERT INTO public.stock_movements(
      business_id,product_id,quantity_delta,movement_type,unit_cost,
      reference_type,reference_id,note,created_by,client_operation_id
    )
    VALUES(
      p_business_id,v_item.product_id,v_item.quantity,'return',v_item.unit_cost,
      'sale_void',p_sale_id,trim(p_reason),auth.uid(),v_movement_operation
    );
    v_item_count:=v_item_count+1;
  END LOOP;

  IF v_item_count=0 THEN RAISE EXCEPTION 'Sale has no items to restore'; END IF;

  UPDATE public.sales
  SET status='voided',
      payment_status=CASE WHEN v_sale.amount_paid>0 THEN 'refunded' ELSE 'unpaid' END
  WHERE business_id=p_business_id AND id=p_sale_id;

  PERFORM set_config('medersales.allow_stock_change','',true);
  PERFORM set_config('medersales.allow_stock_movement','',true);

  RETURN jsonb_build_object(
    'sale_id',p_sale_id,
    'refund_id',v_refund.id,
    'refund_amount',v_refund.refund_amount,
    'items_restored',v_item_count,
    'status','voided',
    'replayed',false
  );
END;
$function$;

REVOKE ALL ON FUNCTION private.void_sale(uuid,uuid,uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION private.void_sale(uuid,uuid,uuid,text,text) TO authenticated;
NOTIFY pgrst,'reload schema';
