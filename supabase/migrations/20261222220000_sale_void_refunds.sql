CREATE TABLE public.sale_refunds (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL REFERENCES public.businesses(id) ON DELETE CASCADE,
  sale_id uuid NOT NULL,
  refund_amount numeric(14,2) NOT NULL CHECK (refund_amount >= 0),
  refund_method text NOT NULL CHECK (refund_method IN ('cash','transfer','card','pos','other')),
  reason text NOT NULL CHECK (length(trim(reason)) BETWEEN 3 AND 200),
  created_by uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  client_operation_id uuid NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sale_refunds_business_id_id_key UNIQUE (business_id,id),
  CONSTRAINT sale_refunds_business_id_sale_id_fkey
    FOREIGN KEY (business_id,sale_id) REFERENCES public.sales(business_id,id) ON DELETE RESTRICT,
  CONSTRAINT sale_refunds_business_operation_key UNIQUE (business_id,client_operation_id)
);

CREATE TABLE public.sale_refund_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  business_id uuid NOT NULL,
  refund_id uuid NOT NULL,
  sale_item_id uuid NOT NULL,
  product_id uuid NOT NULL,
  product_name_snapshot text NOT NULL,
  quantity numeric(14,3) NOT NULL CHECK (quantity > 0),
  unit_price numeric(14,2) NOT NULL CHECK (unit_price >= 0),
  unit_cost numeric(14,2) NOT NULL CHECK (unit_cost >= 0),
  line_total numeric(14,2) NOT NULL CHECK (line_total >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT sale_refund_items_business_id_refund_id_fkey
    FOREIGN KEY (business_id,refund_id) REFERENCES public.sale_refunds(business_id,id) ON DELETE RESTRICT,
  CONSTRAINT sale_refund_items_business_id_sale_item_id_fkey
    FOREIGN KEY (business_id,sale_item_id) REFERENCES public.sale_items(business_id,id) ON DELETE RESTRICT,
  CONSTRAINT sale_refund_items_business_id_product_id_fkey
    FOREIGN KEY (business_id,product_id) REFERENCES public.products(business_id,id) ON DELETE RESTRICT,
  CONSTRAINT sale_refund_items_business_refund_sale_item_key
    UNIQUE (business_id,refund_id,sale_item_id)
);

CREATE INDEX sale_refunds_business_created_idx ON public.sale_refunds(business_id,created_at DESC);
CREATE INDEX sale_refund_items_business_refund_idx ON public.sale_refund_items(business_id,refund_id);

ALTER TABLE public.sale_refunds ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.sale_refund_items ENABLE ROW LEVEL SECURITY;

CREATE POLICY sale_refunds_select_financials
ON public.sale_refunds FOR SELECT TO authenticated
USING (private.can_view_financials(business_id));

CREATE POLICY sale_refund_items_select_financials
ON public.sale_refund_items FOR SELECT TO authenticated
USING (private.can_view_financials(business_id));

REVOKE ALL ON TABLE public.sale_refunds FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE public.sale_refund_items FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.sale_refunds TO authenticated;
GRANT SELECT ON TABLE public.sale_refund_items TO authenticated;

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
AS $$
DECLARE
  v_sale public.sales;
  v_existing public.sale_refunds;
  v_refund public.sale_refunds;
  v_item public.sale_items;
  v_product public.products;
  v_movement_operation uuid;
  v_item_count integer := 0;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_manage_finance(p_business_id) THEN
    RAISE EXCEPTION 'Business access denied';
  END IF;
  IF p_client_operation_id IS NULL THEN
    RAISE EXCEPTION 'Operation ID is required';
  END IF;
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
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale not found';
  END IF;
  IF v_sale.status <> 'completed' THEN
    RAISE EXCEPTION 'Only completed sales can be voided';
  END IF;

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
    SET stock_quantity=stock_quantity+v_item.quantity,
        updated_at=now()
    WHERE business_id=p_business_id AND id=v_item.product_id
    RETURNING * INTO v_product;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Product for sale item % was not found',v_item.id;
    END IF;

    INSERT INTO public.sale_refund_items(
      business_id,refund_id,sale_item_id,product_id,product_name_snapshot,
      quantity,unit_price,unit_cost,line_total
    )
    VALUES(
      p_business_id,v_refund.id,v_item.id,v_item.product_id,v_item.product_name_snapshot,
      v_item.quantity,v_item.unit_price,v_item.unit_cost,v_item.line_total
    );

    v_movement_operation := md5(p_client_operation_id::text||v_item.id::text)::uuid;
    INSERT INTO public.stock_movements(
      business_id,product_id,quantity_delta,movement_type,unit_cost,
      reference_type,reference_id,note,created_by,client_operation_id
    )
    VALUES(
      p_business_id,v_item.product_id,v_item.quantity,'return',v_item.unit_cost,
      'sale_void',p_sale_id,trim(p_reason),auth.uid(),v_movement_operation
    );
    v_item_count := v_item_count+1;
  END LOOP;

  IF v_item_count=0 THEN
    RAISE EXCEPTION 'Sale has no items to restore';
  END IF;

  UPDATE public.sales
  SET status='voided',
      payment_status=CASE WHEN v_sale.amount_paid>0 THEN 'refunded' ELSE 'unpaid' END
  WHERE business_id=p_business_id AND id=p_sale_id;

  RETURN jsonb_build_object(
    'sale_id',p_sale_id,
    'refund_id',v_refund.id,
    'refund_amount',v_refund.refund_amount,
    'items_restored',v_item_count,
    'status','voided',
    'replayed',false
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.void_sale(
  p_business_id uuid,
  p_sale_id uuid,
  p_client_operation_id uuid,
  p_reason text,
  p_refund_method text
)
RETURNS jsonb
LANGUAGE sql
SECURITY INVOKER
SET search_path = ''
AS $$ SELECT private.void_sale($1,$2,$3,$4,$5); $$;

REVOKE ALL ON FUNCTION private.void_sale(uuid,uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION private.void_sale(uuid,uuid,uuid,text,text) TO authenticated;
REVOKE ALL ON FUNCTION public.void_sale(uuid,uuid,uuid,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_sale(uuid,uuid,uuid,text,text) TO authenticated;

NOTIFY pgrst, 'reload schema';
