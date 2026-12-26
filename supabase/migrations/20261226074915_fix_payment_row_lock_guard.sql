-- Set the payment-write guard before SELECT FOR UPDATE so the UPDATE policy
-- permits the row lock after the caller has passed the finance-role check.
CREATE OR REPLACE FUNCTION public.record_sale_payment(
  p_business_id uuid,p_sale_id uuid,p_client_operation_id uuid,p_amount numeric,p_payment_method text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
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

  SELECT * INTO v_payment FROM public.sale_payments
  WHERE business_id=p_business_id AND client_operation_id=p_client_operation_id;
  IF FOUND THEN
    SELECT * INTO v_sale FROM public.sales WHERE business_id=p_business_id AND id=v_payment.sale_id;
    RETURN jsonb_build_object(
      'sale_id',v_sale.id,'payment_id',v_payment.id,'amount_paid',v_sale.amount_paid,
      'balance',greatest(v_sale.total-v_sale.amount_paid,0),'payment_status',v_sale.payment_status,'replayed',true
    );
  END IF;

  PERFORM set_config('medersales.allow_sale_payment','on',true);
  SELECT * INTO v_sale FROM public.sales
  WHERE business_id=p_business_id AND id=p_sale_id FOR UPDATE;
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
    'sale_id',v_sale.id,'payment_id',v_payment.id,'amount_paid',v_sale.amount_paid,
    'balance',greatest(v_sale.total-v_sale.amount_paid,0),'payment_status',v_sale.payment_status,'replayed',false
  );
END;
$$;
REVOKE ALL ON FUNCTION public.record_sale_payment(uuid,uuid,uuid,numeric,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_sale_payment(uuid,uuid,uuid,numeric,text) TO authenticated;
NOTIFY pgrst,'reload schema';
