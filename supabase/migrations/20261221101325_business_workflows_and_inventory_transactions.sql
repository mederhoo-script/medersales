-- Atomic owner onboarding, inventory creation and checkout.
-- All functions run as the caller and are protected by business RLS policies.
create index if not exists business_memberships_user_id_idx on public.business_memberships(user_id);
create index if not exists businesses_owner_user_id_idx on public.businesses(owner_user_id);
create index if not exists expenses_created_by_idx on public.expenses(created_by);
create index if not exists products_created_by_idx on public.products(created_by);
create index if not exists sale_items_business_product_idx on public.sale_items(business_id,product_id);
create index if not exists sales_business_customer_idx on public.sales(business_id,customer_id);
create index if not exists sales_sold_by_idx on public.sales(sold_by);
create index if not exists stock_movements_created_by_idx on public.stock_movements(created_by);
create index if not exists sync_operations_created_by_idx on public.sync_operations(created_by);

drop policy if exists "businesses_select_member" on public.businesses;
create policy "businesses_select_member" on public.businesses
for select to authenticated
using (owner_user_id=(select auth.uid()) or private.is_business_member(id));
drop policy if exists "stock_movements_insert_member" on public.stock_movements;
create policy "stock_movements_insert_member" on public.stock_movements
for insert to authenticated with check (private.is_business_member(business_id));
drop policy if exists "sale_items_insert_member" on public.sale_items;
create policy "sale_items_insert_member" on public.sale_items
for insert to authenticated with check (private.is_business_member(business_id));

create or replace function public.create_business(p_name text)
returns public.businesses language plpgsql security invoker set search_path=''
as $$
declare v_business public.businesses;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if length(trim(coalesce(p_name,''))) not between 1 and 120 then raise exception 'Enter a valid business name'; end if;
 insert into public.businesses(name,owner_user_id) values(trim(p_name),auth.uid()) returning * into v_business;
 insert into public.business_memberships(business_id,user_id,role,status) values(v_business.id,auth.uid(),'owner','active');
 return v_business;
end;
$$;
revoke all on function public.create_business(text) from public,anon;
grant execute on function public.create_business(text) to authenticated;

create or replace function public.add_product(
 p_business_id uuid,p_name text,p_barcode text,p_sku text,
 p_purchase_price numeric,p_selling_price numeric,p_quantity numeric,
 p_low_stock_threshold numeric,p_unit text default 'piece'
) returns public.products language plpgsql security invoker set search_path=''
as $$
declare v_product public.products;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not private.is_business_member(p_business_id) then raise exception 'Business access denied'; end if;
 if length(trim(coalesce(p_name,''))) not between 1 and 180 then raise exception 'Enter a valid product name'; end if;
 if p_purchase_price<0 or p_selling_price<0 or p_quantity<0 or p_low_stock_threshold<0 then raise exception 'Prices and stock values cannot be negative'; end if;
 insert into public.products(business_id,name,barcode,sku,purchase_price,selling_price,stock_quantity,low_stock_threshold,unit,created_by)
 values(p_business_id,trim(p_name),nullif(trim(coalesce(p_barcode,'')),''),nullif(trim(coalesce(p_sku,'')),''),p_purchase_price,p_selling_price,p_quantity,p_low_stock_threshold,coalesce(nullif(trim(p_unit),''),'piece'),auth.uid())
 returning * into v_product;
 if p_quantity>0 then
  insert into public.stock_movements(business_id,product_id,quantity_delta,movement_type,unit_cost,created_by,note)
  values(p_business_id,v_product.id,p_quantity,'opening',p_purchase_price,auth.uid(),'Opening stock');
 end if;
 return v_product;
end;
$$;
revoke all on function public.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) from public,anon;
grant execute on function public.add_product(uuid,text,text,text,numeric,numeric,numeric,numeric,text) to authenticated;

create or replace function public.record_sale(
 p_business_id uuid,p_client_operation_id uuid,p_items jsonb,
 p_payment_method text default 'cash',p_amount_paid numeric default null,
 p_discount numeric default 0,p_note text default null
) returns jsonb language plpgsql security invoker set search_path=''
as $$
declare
 v_sale_id uuid:=gen_random_uuid();v_receipt text;v_subtotal numeric(14,2):=0;
 v_total numeric(14,2):=0;v_paid numeric(14,2);v_item jsonb;
 v_product public.products%rowtype;v_qty numeric(14,3);v_price numeric(14,2);
 v_cost numeric(14,2);v_line numeric(14,2);v_existing public.sales%rowtype;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not private.is_business_member(p_business_id) then raise exception 'Business access denied'; end if;
 if p_client_operation_id is null then raise exception 'Operation ID is required'; end if;
 if jsonb_typeof(p_items)<>'array' or jsonb_array_length(p_items)=0 then raise exception 'At least one sale item is required'; end if;
 if p_discount<0 then raise exception 'Discount cannot be negative'; end if;
 if p_payment_method not in ('cash','transfer','card','pos','credit','mixed') then raise exception 'Invalid payment method'; end if;
 select * into v_existing from public.sales where business_id=p_business_id and client_operation_id=p_client_operation_id;
 if found then return jsonb_build_object('sale_id',v_existing.id,'receipt_number',v_existing.receipt_number,'total',v_existing.total,'replayed',true); end if;
 for v_item in select value from jsonb_array_elements(p_items) loop
  if coalesce(v_item->>'product_id','')='' then raise exception 'Every item needs a product'; end if;
  v_qty:=(v_item->>'quantity')::numeric;
  if v_qty<=0 then raise exception 'Quantity must be greater than zero'; end if;
  select * into v_product from public.products where id=(v_item->>'product_id')::uuid and business_id=p_business_id and is_active=true for update;
  if not found then raise exception 'A selected product is unavailable'; end if;
  if v_product.stock_quantity<v_qty then raise exception 'Insufficient stock for %',v_product.name; end if;
  v_price:=coalesce((v_item->>'unit_price')::numeric,v_product.selling_price);
  if v_price<0 then raise exception 'Invalid selling price'; end if;
  v_subtotal:=v_subtotal+round(v_price*v_qty,2);
 end loop;
 v_total:=greatest(v_subtotal-p_discount,0);
 v_paid:=least(greatest(coalesce(p_amount_paid,v_total),0),v_total);
 v_receipt:='MS-'||to_char(now() at time zone 'UTC','YYMMDD')||'-'||upper(substr(replace(v_sale_id::text,'-',''),1,8));
 insert into public.sales(id,business_id,receipt_number,subtotal,discount,total,amount_paid,payment_method,payment_status,status,note,sold_by,client_operation_id)
 values(v_sale_id,p_business_id,v_receipt,v_subtotal,p_discount,v_total,v_paid,p_payment_method,
 case when v_paid>=v_total then 'paid' when v_paid>0 then 'partial' else 'unpaid' end,'completed',p_note,auth.uid(),p_client_operation_id);
 for v_item in select value from jsonb_array_elements(p_items) loop
  select * into v_product from public.products where id=(v_item->>'product_id')::uuid and business_id=p_business_id for update;
  v_qty:=(v_item->>'quantity')::numeric;
  v_price:=coalesce((v_item->>'unit_price')::numeric,v_product.selling_price);
  v_cost:=v_product.purchase_price;v_line:=round(v_price*v_qty,2);
  insert into public.sale_items(business_id,sale_id,product_id,product_name_snapshot,quantity,unit_price,unit_cost,line_total)
  values(p_business_id,v_sale_id,v_product.id,v_product.name,v_qty,v_price,v_cost,v_line);
  update public.products set stock_quantity=stock_quantity-v_qty,updated_at=now() where id=v_product.id and business_id=p_business_id;
  insert into public.stock_movements(business_id,product_id,quantity_delta,movement_type,unit_cost,reference_type,reference_id,created_by)
  values(p_business_id,v_product.id,-v_qty,'sale',v_cost,'sale',v_sale_id,auth.uid());
 end loop;
 return jsonb_build_object('sale_id',v_sale_id,'receipt_number',v_receipt,'subtotal',v_subtotal,'total',v_total,'amount_paid',v_paid,'replayed',false);
end;
$$;
revoke all on function public.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) from public,anon;
grant execute on function public.record_sale(uuid,uuid,jsonb,text,numeric,numeric,text) to authenticated;
revoke all on function private.is_business_member(uuid) from public,anon;
grant execute on function private.is_business_member(uuid) to authenticated;
revoke all on all tables in schema public from anon;
