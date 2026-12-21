create or replace function public.adjust_stock(p_business_id uuid,p_product_id uuid,p_quantity_delta numeric,p_note text default null)
returns public.products
language plpgsql
security invoker
set search_path=''
as $$
declare v_product public.products;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not private.is_business_member(p_business_id) then raise exception 'Business access denied'; end if;
 if p_quantity_delta=0 then raise exception 'Enter a non-zero stock adjustment'; end if;
 select * into v_product from public.products where id=p_product_id and business_id=p_business_id and is_active=true for update;
 if not found then raise exception 'Product not found'; end if;
 if v_product.stock_quantity+p_quantity_delta<0 then raise exception 'Stock adjustment would make inventory negative'; end if;
 update public.products set stock_quantity=stock_quantity+p_quantity_delta,updated_at=now()
 where id=p_product_id and business_id=p_business_id returning * into v_product;
 insert into public.stock_movements(business_id,product_id,quantity_delta,movement_type,unit_cost,created_by,note)
 values(p_business_id,p_product_id,p_quantity_delta,case when p_quantity_delta>0 then 'purchase' else 'adjustment' end,
 v_product.purchase_price,auth.uid(),nullif(trim(coalesce(p_note,'')),''));
 return v_product;
end;
$$;
revoke all on function public.adjust_stock(uuid,uuid,numeric,text) from public,anon;
grant execute on function public.adjust_stock(uuid,uuid,numeric,text) to authenticated;
