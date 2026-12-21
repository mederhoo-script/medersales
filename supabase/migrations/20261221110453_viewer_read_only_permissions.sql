create or replace function private.can_write_business(p_business_id uuid)
returns boolean
language sql
stable
security invoker
set search_path=''
as $$
 select exists(
  select 1 from public.business_memberships bm
  where bm.business_id=p_business_id
   and bm.user_id=(select auth.uid())
   and bm.status='active'
   and bm.role in ('owner','admin','manager','cashier')
 );
$$;
revoke all on function private.can_write_business(uuid) from public,anon;
grant execute on function private.can_write_business(uuid) to authenticated;

alter policy "products_insert_member" on public.products with check (private.can_write_business(business_id));
alter policy "products_update_member" on public.products using (private.can_write_business(business_id)) with check (private.can_write_business(business_id));
alter policy "products_delete_member" on public.products using (private.can_write_business(business_id));
alter policy "customers_insert_member" on public.customers with check (private.can_write_business(business_id));
alter policy "customers_update_member" on public.customers using (private.can_write_business(business_id)) with check (private.can_write_business(business_id));
alter policy "customers_delete_member" on public.customers using (private.can_write_business(business_id));
alter policy "suppliers_insert_member" on public.suppliers with check (private.can_write_business(business_id));
alter policy "suppliers_update_member" on public.suppliers using (private.can_write_business(business_id)) with check (private.can_write_business(business_id));
alter policy "suppliers_delete_member" on public.suppliers using (private.can_write_business(business_id));
alter policy "sales_insert_member" on public.sales with check (private.can_write_business(business_id));
alter policy "sales_update_member" on public.sales using (private.can_write_business(business_id)) with check (private.can_write_business(business_id));
alter policy "expenses_insert_member" on public.expenses with check (private.can_write_business(business_id));
alter policy "expenses_update_member" on public.expenses using (private.can_write_business(business_id)) with check (private.can_write_business(business_id));
alter policy "expenses_delete_member" on public.expenses using (private.can_write_business(business_id));
alter policy "sale_items_insert_member" on public.sale_items with check (private.can_write_business(business_id));
alter policy "stock_movements_insert_member" on public.stock_movements with check (private.can_write_business(business_id));
alter policy "sale_payments_insert_member" on public.sale_payments with check (private.can_write_business(business_id) and received_by=(select auth.uid()));
alter policy "sync_operations_insert_member" on public.sync_operations with check (private.can_write_business(business_id) and created_by=(select auth.uid()));

do $$
declare r record; v_definition text;
begin
 for r in
  select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='public' and p.proname in ('add_product','adjust_stock','record_sale','record_sale_for_customer','record_sale_payment')
 loop
  v_definition:=pg_get_functiondef(r.oid);
  v_definition:=replace(v_definition,'private.is_business_member(p_business_id)','private.can_write_business(p_business_id)');
  execute v_definition;
 end loop;
end $$;
