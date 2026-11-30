-- A refunded or charged-back online payment cancels the order right away (if it was not handed over yet):
-- the kitchen stops, stock and coupon come back, and the history says why.
create or replace function public.menzu_refund_cancels_order_trg()
returns trigger
language plpgsql security definer set search_path to ''
as $$
declare
  o public.orders%rowtype;
  v_coupon_id uuid;
begin
  if new.status <> 'REFUNDED' or old.status = 'REFUNDED' then return null; end if;
  select * into o from public.orders where id = new.order_id for update;
  if not found or o.status in ('DELIVERED', 'CANCELLED') then return null; end if;

  update public.orders set status = 'CANCELLED', cancelled_at = now(), cancel_reason = 'Pagamento estornado' where id = o.id;
  update public.products p
  set stock_quantity = p.stock_quantity + s.qty
  from (select product_id, sum(quantity)::integer as qty from public.order_items
        where order_id = o.id and product_id is not null group by product_id) s
  where p.id = s.product_id and p.stock_quantity is not null;
  delete from public.coupon_redemptions where order_id = o.id returning coupon_id into v_coupon_id;
  if v_coupon_id is not null then
    update public.coupons set used_count = greatest(used_count - 1, 0) where id = v_coupon_id;
  end if;
  insert into public.order_status_history (restaurant_id, order_id, from_status, to_status, actor_id, note)
  values (o.restaurant_id, o.id, o.status, 'CANCELLED', null, 'Pagamento estornado');
  insert into public.audit_logs (restaurant_id, actor_id, action, entity, entity_id, data)
  values (o.restaurant_id, null, 'order.cancelled_by_refund', 'orders', o.id, jsonb_build_object('payment_id', new.id, 'from', o.status));
  return null;
end;
$$;
revoke all on function public.menzu_refund_cancels_order_trg() from public, anon, authenticated;
drop trigger if exists refund_cancels_order on public.payments;
create trigger refund_cancels_order after update of status on public.payments
  for each row execute function public.menzu_refund_cancels_order_trg();
