-- Plan lineup (Básico, Pro, Premium) with the limits and features sold on the plan page,
-- auto-accept of orders (Premium), automatic printing preference, and requests for a custom plan.

-- ---------- Limits and features ----------
insert into public.plan_features (plan_id, feature_key, enabled, limit_value)
select p.id, f.key,
       coalesce(s.enabled, false),
       case when f.kind = 'limit' then s.lim else null end
from public.plans p
cross join public.features f
left join (values
  ('basico', 'limit.products', true, 50), ('basico', 'limit.categories', true, 10), ('basico', 'limit.users', true, 2),
  ('basico', 'limit.coupons_active', true, 2), ('basico', 'limit.delivery_zones', true, 3), ('basico', 'limit.orders_month', true, null),
  ('basico', 'branding.colors', true, null), ('basico', 'branding.banner', true, null),
  ('pro', 'limit.products', true, 200), ('pro', 'limit.categories', true, 30), ('pro', 'limit.users', true, 5),
  ('pro', 'limit.coupons_active', true, 15), ('pro', 'limit.delivery_zones', true, 6), ('pro', 'limit.orders_month', true, null),
  ('pro', 'branding.colors', true, null), ('pro', 'branding.banner', true, null),
  ('pro', 'reports.period', true, null), ('pro', 'reports.products', true, null), ('pro', 'reports.customers', true, null),
  ('pro', 'reports.export_csv', true, null), ('pro', 'customers.history', true, null),
  ('premium', 'limit.products', true, 500), ('premium', 'limit.categories', true, 60), ('premium', 'limit.users', true, 15),
  ('premium', 'limit.coupons_active', true, 40), ('premium', 'limit.delivery_zones', true, 8), ('premium', 'limit.orders_month', true, null),
  ('premium', 'branding.colors', true, null), ('premium', 'branding.banner', true, null), ('premium', 'branding.full', true, null),
  ('premium', 'reports.period', true, null), ('premium', 'reports.products', true, null), ('premium', 'reports.customers', true, null),
  ('premium', 'reports.export_csv', true, null), ('premium', 'reports.financial', true, null),
  ('premium', 'customers.history', true, null), ('premium', 'customers.export', true, null),
  ('premium', 'coupons.advanced', true, null), ('premium', 'orders.auto_accept', true, null), ('premium', 'print.auto', true, null)
) as s(slug, key, enabled, lim) on s.slug = p.slug and s.key = f.key
where p.slug in ('basico', 'pro', 'premium')
on conflict (plan_id, feature_key) do update
set enabled = excluded.enabled, limit_value = excluded.limit_value, updated_at = now();

update public.plans set description = case slug
  when 'basico' then 'Para começar a vender online.'
  when 'pro' then 'Para quem está crescendo e quer entender os números.'
  when 'premium' then 'Para operações grandes que querem tudo automático.'
  else description end, updated_at = now()
where slug in ('basico', 'pro', 'premium');

-- ---------- Order automation preferences ----------
alter table public.restaurants
  add column if not exists auto_accept_orders boolean not null default false,
  add column if not exists auto_print_orders boolean not null default false;

create or replace function public.menzu_feature_on(p_restaurant_id uuid, p_key text)
returns boolean
language sql stable security definer set search_path to ''
as $$
  select coalesce((select e.enabled from public.menzu_effective_features(p_restaurant_id) e where e.feature_key = p_key), false);
$$;
revoke all on function public.menzu_feature_on(uuid, text) from public, anon, authenticated;

-- Moves a new order to CONFIRMED when the restaurant turned auto-accept on, its plan allows it, and the order
-- is not waiting for an online payment. Records the change like a manual accept (no actor).
create or replace function public.menzu_auto_accept(p_order_id uuid)
returns void
language plpgsql security definer set search_path to ''
as $$
declare
  o public.orders%rowtype;
begin
  select * into o from public.orders where id = p_order_id for update;
  if not found or o.status <> 'PENDING' then return; end if;
  if not exists (select 1 from public.restaurants r where r.id = o.restaurant_id and r.auto_accept_orders) then return; end if;
  if not public.menzu_feature_on(o.restaurant_id, 'orders.auto_accept') then return; end if;
  if o.payment_method in ('PIX', 'CARD_ONLINE')
     and not exists (select 1 from public.payments pay where pay.order_id = o.id and pay.status = 'PAID') then
    return;
  end if;
  update public.orders set status = 'CONFIRMED', confirmed_at = now() where id = o.id;
  insert into public.order_status_history (restaurant_id, order_id, from_status, to_status, actor_id, note)
  values (o.restaurant_id, o.id, 'PENDING', 'CONFIRMED', null, 'Aceite automático');
  insert into public.audit_logs (restaurant_id, actor_id, action, entity, entity_id, data)
  values (o.restaurant_id, null, 'order.status_changed', 'orders', o.id,
    jsonb_build_object('from', 'PENDING', 'to', 'CONFIRMED', 'reason', 'auto_accept'));
end;
$$;
revoke all on function public.menzu_auto_accept(uuid) from public, anon, authenticated;

create or replace function public.menzu_auto_accept_order_trg()
returns trigger
language plpgsql security definer set search_path to ''
as $$
begin
  perform public.menzu_auto_accept(new.id);
  return null;
end;
$$;

create or replace function public.menzu_auto_accept_payment_trg()
returns trigger
language plpgsql security definer set search_path to ''
as $$
begin
  if new.status = 'PAID' and old.status is distinct from 'PAID' then
    perform public.menzu_auto_accept(new.order_id);
  end if;
  return null;
end;
$$;
revoke all on function public.menzu_auto_accept_order_trg() from public, anon, authenticated;
revoke all on function public.menzu_auto_accept_payment_trg() from public, anon, authenticated;

drop trigger if exists auto_accept_new_order on public.orders;
create trigger auto_accept_new_order after insert on public.orders
  for each row execute function public.menzu_auto_accept_order_trg();
drop trigger if exists auto_accept_paid_order on public.payments;
create trigger auto_accept_paid_order after update of status on public.payments
  for each row execute function public.menzu_auto_accept_payment_trg();

-- ---------- Custom plan requests (large restaurants) ----------
create table if not exists public.custom_plan_requests (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  requested_by uuid not null references auth.users(id) on delete cascade,
  units integer not null check (units between 1 and 500),
  orders_per_month integer not null check (orders_per_month between 0 and 10000000),
  contact_phone text not null check (char_length(contact_phone) between 10 and 20),
  message text check (char_length(message) <= 1000),
  status text not null default 'new' check (status in ('new', 'contacted', 'closed')),
  created_at timestamptz not null default now()
);
alter table public.custom_plan_requests enable row level security;
revoke all on public.custom_plan_requests from anon, authenticated;
grant select, insert, update on public.custom_plan_requests to service_role;
create index if not exists custom_plan_requests_restaurant on public.custom_plan_requests (restaurant_id, created_at desc);

create or replace function public.request_custom_plan(p_restaurant_id uuid, p_units integer, p_orders_per_month integer, p_phone text, p_message text)
returns uuid
language plpgsql security definer set search_path to ''
as $$
declare
  v_uid uuid := auth.uid();
  v_id uuid;
begin
  if v_uid is null or not public.menzu_is_owner(p_restaurant_id, v_uid) then
    perform public.menzu_raise('FORBIDDEN', 'Só o dono pode pedir um plano sob medida.');
  end if;
  if (select count(*) from public.custom_plan_requests c where c.restaurant_id = p_restaurant_id and c.created_at > now() - interval '1 day') >= 3 then
    perform public.menzu_raise('RATE_LIMITED', 'Recebemos seu pedido. Aguarde o nosso contato.');
  end if;
  insert into public.custom_plan_requests (restaurant_id, requested_by, units, orders_per_month, contact_phone, message)
  values (p_restaurant_id, v_uid, p_units, p_orders_per_month, regexp_replace(p_phone, '\D', '', 'g'), nullif(btrim(coalesce(p_message, '')), ''))
  returning id into v_id;
  insert into public.audit_logs (restaurant_id, actor_id, action, entity, entity_id, data)
  values (p_restaurant_id, v_uid, 'plan.custom_requested', 'custom_plan_requests', v_id, jsonb_build_object('units', p_units));
  return v_id;
end;
$$;
revoke all on function public.request_custom_plan(uuid, integer, integer, text, text) from public, anon;
grant execute on function public.request_custom_plan(uuid, integer, integer, text, text) to authenticated;
