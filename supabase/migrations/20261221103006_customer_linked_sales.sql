create or replace function public.record_sale_for_customer(
 p_business_id uuid,p_client_operation_id uuid,p_items jsonb,
 p_payment_method text,p_amount_paid numeric,p_discount numeric,
 p_note text,p_customer_id uuid
) returns jsonb
language plpgsql
security invoker
set search_path=''
as $$
declare v_existing public.sales; v_result jsonb; v_sale_id uuid;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not private.is_business_member(p_business_id) then raise exception 'Business access denied'; end if;
 if p_customer_id is not null and not exists (
  select 1 from public.customers where id=p_customer_id and business_id=p_business_id
 ) then raise exception 'Customer does not belong to this business'; end if;
 select * into v_existing from public.sales
  where business_id=p_business_id and client_operation_id=p_client_operation_id;
 if found and v_existing.customer_id is distinct from p_customer_id then
  raise exception 'This offline sale ID was already used with a different customer';
 end if;
 v_result:=public.record_sale(p_business_id,p_client_operation_id,p_items,p_payment_method,p_amount_paid,p_discount,p_note);
 v_sale_id:=(v_result->>'sale_id')::uuid;
 update public.sales set customer_id=p_customer_id
  where id=v_sale_id and business_id=p_business_id and client_operation_id=p_client_operation_id;
 return v_result;
end;
$$;
revoke all on function public.record_sale_for_customer(uuid,uuid,jsonb,text,numeric,numeric,text,uuid) from public,anon;
grant execute on function public.record_sale_for_customer(uuid,uuid,jsonb,text,numeric,numeric,text,uuid) to authenticated;
