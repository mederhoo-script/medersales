DO $$
DECLARE r record; v_definition text; v_old text; v_new text;
BEGIN
  FOR r IN
    SELECT p.oid,p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname IN ('add_product','adjust_stock','record_sale','record_sale_for_customer','record_sale_payment')
  LOOP
    v_definition:=pg_get_functiondef(r.oid);
    CASE r.proname
      WHEN 'add_product' THEN
        v_old:='return v_product;';
        v_new:='perform set_config(''medersales.allow_product_insert'', '''', true); perform set_config(''medersales.allow_stock_change'', '''', true); perform set_config(''medersales.allow_stock_movement'', '''', true); return v_product;';
      WHEN 'adjust_stock' THEN
        v_old:='return v_product;';
        v_new:='perform set_config(''medersales.allow_stock_change'', '''', true); perform set_config(''medersales.allow_stock_movement'', '''', true); return v_product;';
      WHEN 'record_sale' THEN
        v_old:='if found then return jsonb_build_object(''sale_id'',v_existing.id,''receipt_number'',v_existing.receipt_number,''total'',v_existing.total,''replayed'',true); end if;';
        v_new:='if found then perform set_config(''medersales.allow_sale_write'', '''', true); perform set_config(''medersales.allow_stock_change'', '''', true); perform set_config(''medersales.allow_stock_movement'', '''', true); return jsonb_build_object(''sale_id'',v_existing.id,''receipt_number'',v_existing.receipt_number,''total'',v_existing.total,''replayed'',true); end if;';
        IF position(v_old IN v_definition)=0 THEN RAISE EXCEPTION 'Idempotency return not found in record_sale'; END IF;
        v_definition:=replace(v_definition,v_old,v_new);
        v_old:='return jsonb_build_object(''sale_id'',v_sale_id,''receipt_number'',v_receipt,''subtotal'',v_subtotal,''total'',v_total,''amount_paid'',v_paid,''replayed'',false);';
        v_new:='perform set_config(''medersales.allow_sale_write'', '''', true); perform set_config(''medersales.allow_stock_change'', '''', true); perform set_config(''medersales.allow_stock_movement'', '''', true); return jsonb_build_object(''sale_id'',v_sale_id,''receipt_number'',v_receipt,''subtotal'',v_subtotal,''total'',v_total,''amount_paid'',v_paid,''replayed'',false);';
      WHEN 'record_sale_for_customer' THEN
        v_old:='update public.sales set customer_id=p_customer_id';
        v_new:='perform set_config(''medersales.allow_sale_write'', ''on'', true); update public.sales set customer_id=p_customer_id';
        IF position(v_old IN v_definition)=0 THEN RAISE EXCEPTION 'Customer update not found in record_sale_for_customer'; END IF;
        v_definition:=replace(v_definition,v_old,v_new);
        v_old:='return v_result;';
        v_new:='perform set_config(''medersales.allow_sale_write'', '''', true); return v_result;';
      WHEN 'record_sale_payment' THEN
        v_old:='return jsonb_build_object(''sale_id'',v_sale.id,''payment_id'',v_payment.id,''amount_paid'',v_sale.amount_paid,''balance'',greatest(v_sale.total-v_sale.amount_paid,0),''payment_status'',v_sale.payment_status,''replayed'',true);';
        v_new:='perform set_config(''medersales.allow_sale_payment'', '''', true); return jsonb_build_object(''sale_id'',v_sale.id,''payment_id'',v_payment.id,''amount_paid'',v_sale.amount_paid,''balance'',greatest(v_sale.total-v_sale.amount_paid,0),''payment_status'',v_sale.payment_status,''replayed'',true);';
        IF position(v_old IN v_definition)=0 THEN RAISE EXCEPTION 'Idempotency return not found in record_sale_payment'; END IF;
        v_definition:=replace(v_definition,v_old,v_new);
        v_old:='return jsonb_build_object(''sale_id'',v_sale.id,''payment_id'',v_payment.id,''amount_paid'',v_sale.amount_paid,''balance'',greatest(v_sale.total-v_sale.amount_paid,0),''payment_status'',v_sale.payment_status,''replayed'',false);';
        v_new:='perform set_config(''medersales.allow_sale_payment'', '''', true); return jsonb_build_object(''sale_id'',v_sale.id,''payment_id'',v_payment.id,''amount_paid'',v_sale.amount_paid,''balance'',greatest(v_sale.total-v_sale.amount_paid,0),''payment_status'',v_sale.payment_status,''replayed'',false);';
    END CASE;
    IF position(v_old IN v_definition)=0 THEN RAISE EXCEPTION 'Expected return/update statement missing in %',r.proname; END IF;
    v_definition:=replace(v_definition,v_old,v_new);
    EXECUTE v_definition;
  END LOOP;
END;
$$;
