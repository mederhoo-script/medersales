ALTER TABLE public.expenses ADD COLUMN IF NOT EXISTS client_operation_id uuid;
CREATE UNIQUE INDEX IF NOT EXISTS expenses_business_client_operation_uidx
  ON public.expenses(business_id,client_operation_id)
  WHERE client_operation_id IS NOT NULL;

ALTER POLICY "expenses_insert_member" ON public.expenses
WITH CHECK (
  private.can_write_business(business_id)
  AND (select current_setting('medersales.allow_expense_write', true)) = 'on'
);

CREATE OR REPLACE FUNCTION public.record_expense(
  p_business_id uuid,
  p_client_operation_id uuid,
  p_title text,
  p_category text,
  p_amount numeric,
  p_payment_method text DEFAULT 'cash'
)
RETURNS public.expenses
LANGUAGE plpgsql
SET search_path = ''
AS $function$
DECLARE
  v_expense public.expenses;
  v_title text := trim(coalesce(p_title,''));
  v_category text := nullif(trim(coalesce(p_category,'')),'');
  v_payment_method text := lower(trim(coalesce(p_payment_method,'cash')));
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
  IF NOT private.can_write_business(p_business_id) THEN RAISE EXCEPTION 'Business access denied'; END IF;
  IF p_client_operation_id IS NULL THEN RAISE EXCEPTION 'Expense operation ID is required'; END IF;
  IF v_title='' THEN RAISE EXCEPTION 'Expense description is required'; END IF;
  IF p_amount IS NULL OR p_amount<=0 THEN RAISE EXCEPTION 'Expense amount must be greater than zero'; END IF;
  IF v_payment_method NOT IN ('cash','transfer','pos','card','other') THEN
    RAISE EXCEPTION 'Unsupported expense payment method';
  END IF;

  SELECT * INTO v_expense FROM public.expenses
  WHERE business_id=p_business_id AND client_operation_id=p_client_operation_id;
  IF FOUND THEN
    IF v_expense.title<>v_title
       OR v_expense.category IS DISTINCT FROM v_category
       OR v_expense.amount<>p_amount
       OR v_expense.payment_method<>v_payment_method THEN
      RAISE EXCEPTION 'Expense operation ID was reused with different values';
    END IF;
    RETURN v_expense;
  END IF;

  PERFORM set_config('medersales.allow_expense_write','on',true);
  INSERT INTO public.expenses(
    business_id,title,category,amount,payment_method,created_by,client_operation_id
  ) VALUES (
    p_business_id,v_title,v_category,p_amount,v_payment_method,auth.uid(),p_client_operation_id
  ) RETURNING * INTO v_expense;
  PERFORM set_config('medersales.allow_expense_write','',true);
  RETURN v_expense;
END;
$function$;

REVOKE ALL ON FUNCTION public.record_expense(uuid,uuid,text,text,numeric,text) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.record_expense(uuid,uuid,text,text,numeric,text) TO authenticated,service_role;
