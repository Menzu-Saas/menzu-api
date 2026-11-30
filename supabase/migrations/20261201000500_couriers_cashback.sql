-- Restaurant's own couriers (cadastro de entregadores) and cashback.

-- ---------- Couriers ----------
create table if not exists public.restaurant_couriers (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  name text not null check (char_length(btrim(name)) between 2 and 80),
  phone text not null check (phone ~ '^[1-9][1-9][0-9]{8,9}$'),
  vehicle text not null default 'moto' check (vehicle in ('moto', 'bicicleta', 'carro', 'a_pe')),
  plate text check (plate is null or char_length(plate) <= 10),
  fee_cents integer not null default 0 check (fee_cents between 0 and 100000),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  unique (restaurant_id, phone)
);
alter table public.restaurant_couriers enable row level security;
revoke all on public.restaurant_couriers from anon;
grant select, insert, update, delete on public.restaurant_couriers to authenticated;
drop policy if exists restaurant_couriers_read on public.restaurant_couriers;
create policy restaurant_couriers_read on public.restaurant_couriers for select to authenticated
  using (public.menzu_has_role(restaurant_id, array['OWNER', 'MANAGER', 'ATTENDANT']::public.member_role[]));
drop policy if exists restaurant_couriers_write on public.restaurant_couriers;
create policy restaurant_couriers_write on public.restaurant_couriers for all to authenticated
  using (public.menzu_has_role(restaurant_id, array['OWNER', 'MANAGER']::public.member_role[]))
  with check (public.menzu_has_role(restaurant_id, array['OWNER', 'MANAGER']::public.member_role[]));

-- ---------- Cashback ----------
-- The restaurant gives back a percentage of each delivered order to the customer (by phone). The balance is used
-- at the counter, where the staff sees the customer.
alter table public.restaurants
  add column if not exists cashback_enabled boolean not null default false,
  add column if not exists cashback_bps integer not null default 500 check (cashback_bps between 0 and 5000),
  add column if not exists cashback_min_order_cents integer not null default 0 check (cashback_min_order_cents >= 0);
grant select (cashback_enabled, cashback_bps, cashback_min_order_cents) on public.restaurants to authenticated;
grant update (cashback_enabled, cashback_bps, cashback_min_order_cents) on public.restaurants to authenticated;

alter table public.customers add column if not exists cashback_cents integer not null default 0 check (cashback_cents >= 0);

create table if not exists public.cashback_entries (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  customer_id uuid not null references public.customers(id) on delete cascade,
  order_id uuid references public.orders(id) on delete set null,
  kind text not null check (kind in ('earn', 'redeem', 'reverse')),
  amount_cents integer not null check (amount_cents > 0),
  created_at timestamptz not null default now(),
  unique (order_id, kind)
);
alter table public.cashback_entries enable row level security;
revoke all on public.cashback_entries from anon;
grant select on public.cashback_entries to authenticated;
drop policy if exists cashback_entries_read on public.cashback_entries;
create policy cashback_entries_read on public.cashback_entries for select to authenticated using (public.menzu_is_member(restaurant_id));

-- Earn when the order is delivered; give it back if a delivered order is cancelled later.
create or replace function public.menzu_cashback_trg()
returns trigger language plpgsql security definer set search_path to '' as $$
declare r record; v_amount integer; v_earned integer;
begin
  if new.customer_id is null or new.status is not distinct from old.status then return null; end if;
  if new.status = 'DELIVERED' then
    select cashback_enabled, cashback_bps, cashback_min_order_cents into r from public.restaurants where id = new.restaurant_id;
    if not r.cashback_enabled or new.total_cents < r.cashback_min_order_cents then return null; end if;
    v_amount := (new.total_cents::bigint * r.cashback_bps / 10000)::integer;
    if v_amount <= 0 then return null; end if;
    insert into public.cashback_entries (restaurant_id, customer_id, order_id, kind, amount_cents)
    values (new.restaurant_id, new.customer_id, new.id, 'earn', v_amount) on conflict do nothing;
    if found then update public.customers set cashback_cents = cashback_cents + v_amount where id = new.customer_id; end if;
  elsif new.status = 'CANCELLED' then
    select amount_cents into v_earned from public.cashback_entries where order_id = new.id and kind = 'earn';
    if v_earned is not null then
      insert into public.cashback_entries (restaurant_id, customer_id, order_id, kind, amount_cents)
      values (new.restaurant_id, new.customer_id, new.id, 'reverse', v_earned) on conflict do nothing;
      if found then update public.customers set cashback_cents = greatest(0, cashback_cents - v_earned) where id = new.customer_id; end if;
    end if;
  end if;
  return null;
end $$;
revoke all on function public.menzu_cashback_trg() from public, anon, authenticated;
drop trigger if exists cashback_on_status on public.orders;
create trigger cashback_on_status after update of status on public.orders for each row execute function public.menzu_cashback_trg();

-- Balance of a phone, for the counter.
create or replace function public.cashback_balance(p_restaurant_id uuid, p_phone text)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare c record;
begin
  perform public.menzu_assert_cashier(p_restaurant_id);
  select id, name, cashback_cents into c from public.customers
  where restaurant_id = p_restaurant_id and phone = public.menzu_normalize_phone(p_phone);
  if not found then return jsonb_build_object('found', false, 'cents', 0); end if;
  return jsonb_build_object('found', true, 'name', c.name, 'cents', c.cashback_cents);
end $$;

-- Counter order may use the customer's cashback: applied as a discount after pricing.
do $$
declare v_def text := pg_get_functiondef('public.create_counter_order(uuid,jsonb,boolean,text)'::regprocedure); v_new text;
begin
  v_new := replace(v_def, '  update public.orders set status = ''CONFIRMED'', confirmed_at = now() where id = v_order and status = ''PENDING'';',
'  if coalesce((p_payload ->> ''use_cashback'')::boolean, false) then
    declare v_cust uuid; v_bal integer; v_use integer;
    begin
      select customer_id into v_cust from public.orders where id = v_order;
      select cashback_cents into v_bal from public.customers where id = v_cust for update;
      v_use := least(coalesce(v_bal, 0), (v_result ->> ''total_cents'')::integer);
      if v_use > 0 then
        update public.orders set discount_cents = discount_cents + v_use, total_cents = total_cents - v_use where id = v_order;
        update public.payments set amount_cents = amount_cents - v_use, gross_amount_cents = gross_amount_cents - v_use where id = (v_result ->> ''payment_id'')::uuid;
        update public.customers set cashback_cents = cashback_cents - v_use where id = v_cust;
        insert into public.cashback_entries (restaurant_id, customer_id, order_id, kind, amount_cents) values (p_restaurant_id, v_cust, v_order, ''redeem'', v_use);
        v_result := v_result || jsonb_build_object(''total_cents'', (v_result ->> ''total_cents'')::integer - v_use, ''cashback_used_cents'', v_use);
      end if;
    end;
  end if;

  update public.orders set status = ''CONFIRMED'', confirmed_at = now() where id = v_order and status = ''PENDING'';');
  if v_new = v_def then raise exception 'create_counter_order changed'; end if;
  execute v_new;
end $$;

revoke all on function public.cashback_balance(uuid, text) from public, anon;
grant execute on function public.cashback_balance(uuid, text) to authenticated;
