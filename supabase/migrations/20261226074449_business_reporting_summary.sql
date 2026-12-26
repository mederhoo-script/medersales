-- Date-range reporting with server-side aggregation and business-timezone boundaries.
-- SECURITY INVOKER preserves the caller's RLS and column/view access.
CREATE OR REPLACE FUNCTION public.get_business_report(
  p_business_id uuid,
  p_from_date date,
  p_to_date date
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
  v_sales_total numeric(14,2) := 0;
  v_sales_count bigint := 0;
  v_collected numeric(14,2) := 0;
  v_outstanding numeric(14,2) := 0;
  v_expenses numeric(14,2) := 0;
  v_expense_count bigint := 0;
  v_refunds numeric(14,2) := 0;
  v_refund_count bigint := 0;
  v_cost numeric(14,2) := 0;
  v_gross_profit numeric(14,2) := 0;
  v_daily jsonb := '[]'::jsonb;
  v_top_products jsonb := '[]'::jsonb;
BEGIN
  IF auth.uid() IS NULL OR NOT private.can_view_financials(p_business_id) THEN
    RAISE EXCEPTION 'Business financial access denied';
  END IF;
  IF p_from_date IS NULL OR p_to_date IS NULL OR p_from_date > p_to_date THEN
    RAISE EXCEPTION 'Choose a valid report date range';
  END IF;
  IF p_to_date - p_from_date > 1825 THEN
    RAISE EXCEPTION 'Report date range cannot exceed five years';
  END IF;

  SELECT coalesce(b.timezone, 'Africa/Lagos')
  INTO v_timezone
  FROM public.businesses b
  WHERE b.id = p_business_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Business not found';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_timezone_names WHERE name = v_timezone) THEN
    v_timezone := 'Africa/Lagos';
  END IF;

  v_start := p_from_date::timestamp AT TIME ZONE v_timezone;
  v_end := (p_to_date + 1)::timestamp AT TIME ZONE v_timezone;

  SELECT
    coalesce(sum(s.total), 0),
    count(*),
    coalesce(sum(s.amount_paid), 0),
    coalesce(sum(greatest(s.total - s.amount_paid, 0)), 0)
  INTO v_sales_total, v_sales_count, v_collected, v_outstanding
  FROM public.sales s
  WHERE s.business_id = p_business_id
    AND s.status = 'completed'
    AND s.sold_at >= v_start AND s.sold_at < v_end;

  SELECT coalesce(sum(e.amount), 0), count(*)
  INTO v_expenses, v_expense_count
  FROM public.expenses e
  WHERE e.business_id = p_business_id
    AND e.spent_at >= v_start AND e.spent_at < v_end;

  SELECT coalesce(sum(r.refund_amount), 0), count(*)
  INTO v_refunds, v_refund_count
  FROM public.sale_refunds r
  WHERE r.business_id = p_business_id
    AND r.created_at >= v_start AND r.created_at < v_end;

  SELECT coalesce(sum(si.unit_cost * si.quantity), 0)
  INTO v_cost
  FROM public.sale_items_catalog si
  JOIN public.sales s ON s.id = si.sale_id AND s.business_id = si.business_id
  WHERE si.business_id = p_business_id
    AND s.status = 'completed'
    AND s.sold_at >= v_start AND s.sold_at < v_end;

  v_gross_profit := v_sales_total - v_cost;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object('date', d.day, 'sales', d.sales, 'transactions', d.transactions)
      ORDER BY d.day
    ), '[]'::jsonb
  )
  INTO v_daily
  FROM (
    SELECT
      (s.sold_at AT TIME ZONE v_timezone)::date AS day,
      round(sum(s.total), 2) AS sales,
      count(*) AS transactions
    FROM public.sales s
    WHERE s.business_id = p_business_id
      AND s.status = 'completed'
      AND s.sold_at >= v_start AND s.sold_at < v_end
    GROUP BY (s.sold_at AT TIME ZONE v_timezone)::date
  ) d;

  SELECT coalesce(
    jsonb_agg(
      jsonb_build_object(
        'product_id', p.product_id,
        'product_name', p.product_name,
        'quantity_sold', p.quantity_sold,
        'revenue', p.revenue
      )
      ORDER BY p.quantity_sold DESC, p.revenue DESC
    ), '[]'::jsonb
  )
  INTO v_top_products
  FROM (
    SELECT
      si.product_id,
      max(si.product_name_snapshot) AS product_name,
      sum(si.quantity) AS quantity_sold,
      round(sum(si.line_total), 2) AS revenue
    FROM public.sale_items_catalog si
    JOIN public.sales s ON s.id = si.sale_id AND s.business_id = si.business_id
    WHERE si.business_id = p_business_id
      AND s.status = 'completed'
      AND s.sold_at >= v_start AND s.sold_at < v_end
    GROUP BY si.product_id
    ORDER BY sum(si.quantity) DESC, sum(si.line_total) DESC
    LIMIT 10
  ) p;

  RETURN jsonb_build_object(
    'from_date', p_from_date,
    'to_date', p_to_date,
    'timezone', v_timezone,
    'sales_total', v_sales_total,
    'sales_count', v_sales_count,
    'amount_collected', v_collected,
    'outstanding_balance', v_outstanding,
    'expenses_total', v_expenses,
    'expense_count', v_expense_count,
    'refunds_total', v_refunds,
    'refund_count', v_refund_count,
    'cost_of_goods_sold', v_cost,
    'gross_profit', v_gross_profit,
    'net_profit', v_gross_profit - v_expenses,
    'daily_sales', v_daily,
    'top_products', v_top_products
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_business_report(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_business_report(uuid, date, date) TO authenticated;

NOTIFY pgrst, 'reload schema';
