create table if not exists public.sale_payments (
 id uuid primary key default gen_random_uuid(),
 business_id uuid not null references public.businesses(id) on delete cascade,
 sale_id uuid not null,
 amount numeric(14,2) not null check(amount>0),
 payment_method text not null check(payment_method in ('cash','transfer','card','pos','other')),
 client_operation_id uuid not null,
 received_by uuid references auth.users(id) on delete set null,
 paid_at timestamptz not null default now(),
 created_at timestamptz not null default now(),
 unique(business_id,id),
 unique(business_id,client_operation_id),
 foreign key(business_id,sale_id) references public.sales(business_id,id) on delete restrict
);
create index if not exists sale_payments_business_sale_paid_at_idx on public.sale_payments(business_id,sale_id,paid_at desc);
alter table public.sale_payments enable row level security;
drop policy if exists "sale_payments_select_member" on public.sale_payments;
create policy "sale_payments_select_member" on public.sale_payments for select to authenticated using(private.is_business_member(business_id));
drop policy if exists "sale_payments_insert_member" on public.sale_payments;
create policy "sale_payments_insert_member" on public.sale_payments for insert to authenticated with check(private.is_business_member(business_id) and received_by=(select auth.uid()));
grant select,insert on public.sale_payments to authenticated;
revoke all on public.sale_payments from anon;

create or replace function public.record_sale_payment(p_business_id uuid,p_sale_id uuid,p_client_operation_id uuid,p_amount numeric,p_payment_method text)
returns jsonb language plpgsql security invoker set search_path=''
as $$
declare v_sale public.sales;v_payment public.sale_payments;v_new_paid numeric(14,2);v_balance numeric(14,2);
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not private.is_business_member(p_business_id) then raise exception 'Business access denied'; end if;
 if p_client_operation_id is null then raise exception 'Operation ID is required'; end if;
 if p_amount<=0 then raise exception 'Payment must be greater than zero'; end if;
 if p_payment_method not in ('cash','transfer','card','pos','other') then raise exception 'Invalid payment method'; end if;
 select * into v_payment from public.sale_payments where business_id=p_business_id and client_operation_id=p_client_operation_id;
 if found then
  select * into v_sale from public.sales where business_id=p_business_id and id=v_payment.sale_id;
  return jsonb_build_object('sale_id',v_sale.id,'payment_id',v_payment.id,'amount_paid',v_sale.amount_paid,'balance',greatest(v_sale.total-v_sale.amount_paid,0),'payment_status',v_sale.payment_status,'replayed',true);
 end if;
 select * into v_sale from public.sales where business_id=p_business_id and id=p_sale_id for update;
 if not found then raise exception 'Sale not found'; end if;
 if v_sale.status<>'completed' or v_sale.payment_status='refunded' then raise exception 'This sale cannot receive payments'; end if;
 v_balance:=greatest(v_sale.total-v_sale.amount_paid,0);
 if p_amount>v_balance then raise exception 'Payment is greater than the outstanding balance'; end if;
 v_new_paid:=v_sale.amount_paid+p_amount;
 insert into public.sale_payments(business_id,sale_id,amount,payment_method,client_operation_id,received_by)
 values(p_business_id,p_sale_id,p_amount,p_payment_method,p_client_operation_id,auth.uid()) returning * into v_payment;
 update public.sales set amount_paid=v_new_paid,
  payment_status=case when v_new_paid>=total then 'paid' else 'partial' end,
  payment_method=case when payment_method in ('credit','mixed') then p_payment_method when payment_method<>p_payment_method then 'mixed' else payment_method end
 where id=p_sale_id and business_id=p_business_id returning * into v_sale;
 return jsonb_build_object('sale_id',v_sale.id,'payment_id',v_payment.id,'amount_paid',v_sale.amount_paid,'balance',greatest(v_sale.total-v_sale.amount_paid,0),'payment_status',v_sale.payment_status,'replayed',false);
end;
$$;
revoke all on function public.record_sale_payment(uuid,uuid,uuid,numeric,text) from public,anon;
grant execute on function public.record_sale_payment(uuid,uuid,uuid,numeric,text) to authenticated;
