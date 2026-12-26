-- Preserve initial payments in the ledger and report cash received by payment date.
CREATE OR REPLACE FUNCTION private.capture_initial_sale_payment()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_method text;
BEGIN
  IF NEW.amount_paid > 0 THEN
    IF auth.uid() IS NULL OR NEW.sold_by IS DISTINCT FROM auth.uid() THEN
      RAISE EXCEPTION 'Authenticated sale owner is required to record the initial payment';
    END IF;
    v_method := CASE
      WHEN NEW.payment_method IN ('cash','transfer','card','pos') THEN NEW.payment_method
      ELSE 'other'
    END;
    INSERT INTO public.sale_payments(
      business_id,sale_id,amount,payment_method,client_operation_id,received_by,paid_at
    )
    VALUES(
      NEW.business_id,NEW.id,NEW.amount_paid,v_method,
      md5('medersales-initial-payment:'||coalesce(NEW.client_operation_id::text,NEW.id::text))::uuid,
      NEW.sold_by,NEW.sold_at
    )
    ON CONFLICT (business_id,client_operation_id) DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION private.capture_initial_sale_payment() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS sales_capture_initial_payment ON public.sales;
CREATE TRIGGER sales_capture_initial_payment
AFTER INSERT ON public.sales
FOR EACH ROW
EXECUTE FUNCTION private.capture_initial_sale_payment();

-- Backfill initial payments for older sales without duplicating ledger entries.
INSERT INTO public.sale_payments(
  business_id,sale_id,amount,payment_method,client_operation_id,received_by,paid_at
)
SELECT
  s.business_id,s.id,greatest(s.amount_paid-coalesce(sum(sp.amount),0),0),
  CASE WHEN s.payment_method IN ('cash','transfer','card','pos') THEN s.payment_method ELSE 'other' END,
  md5('medersales-initial-payment:'||coalesce(s.client_operation_id::text,s.id::text))::uuid,
  s.sold_by,s.sold_at
FROM public.sales s
LEFT JOIN public.sale_payments sp ON sp.business_id=s.business_id AND sp.sale_id=s.id
WHERE s.amount_paid>0
GROUP BY s.business_id,s.id,s.amount_paid,s.payment_method,s.client_operation_id,s.sold_by,s.sold_at
HAVING greatest(s.amount_paid-coalesce(sum(sp.amount),0),0)>0
ON CONFLICT (business_id,client_operation_id) DO NOTHING;

DROP POLICY IF EXISTS sale_payments_insert_member ON public.sale_payments;
CREATE POLICY sale_payments_insert_finance_rpc
ON public.sale_payments FOR INSERT TO authenticated
WITH CHECK (
  private.can_manage_finance(business_id)
  AND received_by=(SELECT auth.uid())
  AND (SELECT current_setting('medersales.allow_sale_payment',true))='on'
);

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

  SELECT * INTO v_sale FROM public.sales
  WHERE business_id=p_business_id AND id=p_sale_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale not found'; END IF;
  IF v_sale.status<>'completed' OR v_sale.payment_status='refunded' THEN
    RAISE EXCEPTION 'This sale cannot receive payments';
  END IF;
  v_balance:=greatest(v_sale.total-v_sale.amount_paid,0);
  IF p_amount>v_balance THEN RAISE EXCEPTION 'Payment is greater than the outstanding balance'; END IF;

  PERFORM set_config('medersales.allow_sale_payment','on',true);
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

-- Keep the reporting RPC security-invoker and use receipt dates for cash collected.
CREATE OR REPLACE FUNCTION public.get_business_report(
  p_business_id uuid,p_from_date date,p_to_date date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_timezone text;
  v_start timestamptz;
  v_end timestamptz;
  v_sales_total numeric(14,2):=0;
  v_sales_count bigint:=0;
  v_collected numeric(14,2):=0;
  v_outstanding numeric(14,2):=0;
  v_expenses numeric(14,2):=0;
  v_expense_count bigint:=0;
  v_refunds numeric(14,2):=0;
  v_refund_count bigint:=0;
  v_cost numeric(14,2):=0;
  v_gross_profit numeric(14,2):=0;
  v_daily jsonb:='[]'::jsonb;
  v_top_products jsonb:='[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_view_financials(p_business_id) THEN
    RAISE EXCEPTION 'Business financial access denied';
  END IF;
  IF p_from_date IS NULL OR p_to_date IS NULL OR p_from_date>p_to_date THEN
    RAISE EXCEPTION 'Choose a valid report date range';
  END IF;
  IF p_to_date-p_from_date>1825 THEN
    RAISE EXCEPTION 'Report date range cannot exceed five years';
  END IF;

  SELECT coalesce(b.timezone,'Africa/Lagos') INTO v_timezone
  FROM public.businesses b WHERE b.id=p_business_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Business not found'; END IF;
  IF NOT EXISTS(SELECT 1 FROM pg_catalog.pg_timezone_names WHERE name=v_timezone) THEN
    v_timezone:='Africa/Lagos';
  END IF;
  v_start:=p_from_date::timestamp AT TIME ZONE v_timezone;
  v_end:=(p_to_date+1)::timestamp AT TIME ZONE v_timezone;

  SELECT coalesce(sum(s.total),0),count(*),
         coalesce(sum(s.amount_paid),0),
         coalesce(sum(greatest(s.total-s.amount_paid,0)),0)
  INTO v_sales_total,v_sales_count,v_collected,v_outstanding
  FROM public.sales s
  WHERE s.business_id=p_business_id AND s.status='completed'
    AND s.sold_at>=v_start AND s.sold_at<v_end;

  SELECT coalesce(sum(sp.amount),0) INTO v_collected
  FROM public.sale_payments sp
  WHERE sp.business_id=p_business_id AND sp.paid_at>=v_start AND sp.paid_at<v_end;

  SELECT coalesce(sum(e.amount),0),count(*) INTO v_expenses,v_expense_count
  FROM public.expenses e
  WHERE e.business_id=p_business_id AND e.spent_at>=v_start AND e.spent_at<v_end;

  SELECT coalesce(sum(r.refund_amount),0),count(*) INTO v_refunds,v_refund_count
  FROM public.sale_refunds r
  WHERE r.business_id=p_business_id AND r.created_at>=v_start AND r.created_at<v_end;

  SELECT coalesce(sum(si.unit_cost*si.quantity),0) INTO v_cost
  FROM public.sale_items_catalog si
  JOIN public.sales s ON s.id=si.sale_id AND s.business_id=si.business_id
  WHERE si.business_id=p_business_id AND s.status='completed'
    AND s.sold_at>=v_start AND s.sold_at<v_end;
  v_gross_profit:=v_sales_total-v_cost;

  SELECT coalesce(jsonb_agg(
    jsonb_build_object('date',d.day,'sales',d.sales,'transactions',d.transactions) ORDER BY d.day
  ),'[]'::jsonb) INTO v_daily
  FROM (
    SELECT (s.sold_at AT TIME ZONE v_timezone)::date AS day,
           round(sum(s.total),2) AS sales,count(*) AS transactions
    FROM public.sales s
    WHERE s.business_id=p_business_id AND s.status='completed'
      AND s.sold_at>=v_start AND s.sold_at<v_end
    GROUP BY (s.sold_at AT TIME ZONE v_timezone)::date
  ) d;

  SELECT coalesce(jsonb_agg(
    jsonb_build_object('product_id',p.product_id,'product_name',p.product_name,
      'quantity_sold',p.quantity_sold,'revenue',p.revenue)
    ORDER BY p.quantity_sold DESC,p.revenue DESC
  ),'[]'::jsonb) INTO v_top_products
  FROM (
    SELECT si.product_id,max(si.product_name_snapshot) AS product_name,
           sum(si.quantity) AS quantity_sold,round(sum(si.line_total),2) AS revenue
    FROM public.sale_items_catalog si
    JOIN public.sales s ON s.id=si.sale_id AND s.business_id=si.business_id
    WHERE si.business_id=p_business_id AND s.status='completed'
      AND s.sold_at>=v_start AND s.sold_at<v_end
    GROUP BY si.product_id
    ORDER BY sum(si.quantity) DESC,sum(si.line_total) DESC
    LIMIT 10
  ) p;

  RETURN jsonb_build_object(
    'from_date',p_from_date,'to_date',p_to_date,'timezone',v_timezone,
    'sales_total',v_sales_total,'sales_count',v_sales_count,
    'amount_collected',v_collected,'outstanding_balance',v_outstanding,
    'expenses_total',v_expenses,'expense_count',v_expense_count,
    'refunds_total',v_refunds,'refund_count',v_refund_count,
    'cost_of_goods_sold',v_cost,'gross_profit',v_gross_profit,
    'net_profit',v_gross_profit-v_expenses,
    'daily_sales',v_daily,'top_products',v_top_products
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_business_report(uuid,date,date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_business_report(uuid,date,date) TO authenticated;
NOTIFY pgrst,'reload schema';
