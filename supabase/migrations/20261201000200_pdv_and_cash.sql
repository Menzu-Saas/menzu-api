-- Counter sales (PDV) and the cash register (frente de caixa).
-- A counter sale uses the same pricing and stock rules as the menu, except the online-only ones: the store may be
-- "closed" for the website and still sell at the counter, and payment is taken in person.

-- ---------- Pricing: counter mode skips the online-only checks ----------
do $$
declare
  v_def text := pg_get_functiondef('public.menzu_price_cart_core(jsonb)'::regprocedure);
  v_new text := v_def;
  v_counter text := 'coalesce(current_setting(''menzu.counter_sale'', true), '''') = ''on''';
begin
  v_new := replace(v_new, '  if r.status = ''PAUSED'' then', '  if ' || v_counter || ' then
    null;
  elsif r.status = ''PAUSED'' then');
  v_new := replace(v_new, '  elsif not public.menzu_is_open_at(r.id, now()) then', '  elsif not (' || v_counter || ') and not public.menzu_is_open_at(r.id, now()) then');
  v_new := replace(v_new, '  if (v_type = ''DELIVERY'' and not r.accepts_delivery)', '  if not (' || v_counter || ') and (v_type = ''DELIVERY'' and not r.accepts_delivery)');
  v_new := replace(v_new, '     or (v_type = ''PICKUP'' and not r.accepts_pickup)
     or (v_type = ''DINE_IN'' and not r.accepts_dine_in) then', '     or not (' || v_counter || ') and ((v_type = ''PICKUP'' and not r.accepts_pickup)
     or (v_type = ''DINE_IN'' and not r.accepts_dine_in)) then');
  v_new := replace(v_new, '       or not (v_pm_txt::public.payment_method = any (r.payment_methods)) then', '       or (not (' || v_counter || ') and not (v_pm_txt::public.payment_method = any (r.payment_methods))) then');
  if (length(v_new) - length(v_def)) < 300 then
    raise exception 'menzu_price_cart_core changed: counter mode not applied';
  end if;
  execute v_new;
end $$;

-- ---------- Cash register ----------
create table if not exists public.cash_sessions (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  opened_by uuid references auth.users(id) on delete set null,
  opened_at timestamptz not null default now(),
  opening_cents integer not null default 0 check (opening_cents >= 0),
  closed_by uuid references auth.users(id) on delete set null,
  closed_at timestamptz,
  counted_cents integer check (counted_cents is null or counted_cents >= 0),
  expected_cents integer,
  notes text check (char_length(notes) <= 500)
);
create unique index if not exists cash_sessions_one_open on public.cash_sessions (restaurant_id) where closed_at is null;
create index if not exists cash_sessions_restaurant on public.cash_sessions (restaurant_id, opened_at desc);

create table if not exists public.cash_movements (
  id uuid primary key default gen_random_uuid(),
  session_id uuid not null references public.cash_sessions(id) on delete cascade,
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  kind text not null check (kind in ('sale', 'supply', 'withdrawal')),
  method text not null default 'CASH' check (method in ('CASH', 'CARD', 'PIX')),
  amount_cents integer not null check (amount_cents > 0),
  order_id uuid references public.orders(id) on delete set null,
  note text check (char_length(note) <= 200),
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists cash_movements_session on public.cash_movements (session_id, created_at);

alter table public.cash_sessions enable row level security;
alter table public.cash_movements enable row level security;
revoke all on public.cash_sessions, public.cash_movements from anon;
grant select on public.cash_sessions, public.cash_movements to authenticated;
drop policy if exists cash_sessions_read on public.cash_sessions;
create policy cash_sessions_read on public.cash_sessions for select to authenticated
  using (public.menzu_has_role(restaurant_id, array['OWNER', 'MANAGER', 'ATTENDANT']::public.member_role[]));
drop policy if exists cash_movements_read on public.cash_movements;
create policy cash_movements_read on public.cash_movements for select to authenticated
  using (public.menzu_has_role(restaurant_id, array['OWNER', 'MANAGER', 'ATTENDANT']::public.member_role[]));

create or replace function public.menzu_assert_cashier(p_restaurant_id uuid)
returns void language plpgsql stable security definer set search_path to '' as $$
begin
  if auth.uid() is null or not public.menzu_has_role(p_restaurant_id, array['OWNER', 'MANAGER', 'ATTENDANT']::public.member_role[]) then
    perform public.menzu_raise('FORBIDDEN', 'Você não tem permissão para esta ação.');
  end if;
end $$;
revoke all on function public.menzu_assert_cashier(uuid) from public, anon, authenticated;

create or replace function public.open_cash_session(p_restaurant_id uuid, p_opening_cents integer)
returns uuid language plpgsql security definer set search_path to '' as $$
declare v_id uuid;
begin
  perform public.menzu_assert_cashier(p_restaurant_id);
  if p_opening_cents is null or p_opening_cents < 0 or p_opening_cents > 100000000 then
    perform public.menzu_raise('INVALID_INPUT', 'Informe o valor inicial do caixa.');
  end if;
  if exists (select 1 from public.cash_sessions where restaurant_id = p_restaurant_id and closed_at is null) then
    perform public.menzu_raise('CASH_ALREADY_OPEN', 'O caixa já está aberto.');
  end if;
  insert into public.cash_sessions (restaurant_id, opened_by, opening_cents) values (p_restaurant_id, auth.uid(), p_opening_cents) returning id into v_id;
  insert into public.audit_logs (restaurant_id, actor_id, action, entity, entity_id, data)
  values (p_restaurant_id, auth.uid(), 'cash.opened', 'cash_sessions', v_id, jsonb_build_object('opening_cents', p_opening_cents));
  return v_id;
end $$;

create or replace function public.add_cash_movement(p_restaurant_id uuid, p_kind text, p_amount_cents integer, p_note text)
returns uuid language plpgsql security definer set search_path to '' as $$
declare v_session uuid; v_id uuid;
begin
  perform public.menzu_assert_cashier(p_restaurant_id);
  if p_kind not in ('supply', 'withdrawal') or p_amount_cents is null or p_amount_cents <= 0 or p_amount_cents > 100000000 then
    perform public.menzu_raise('INVALID_INPUT', 'Informe um valor maior que zero.');
  end if;
  select id into v_session from public.cash_sessions where restaurant_id = p_restaurant_id and closed_at is null for update;
  if v_session is null then perform public.menzu_raise('CASH_CLOSED', 'Abra o caixa primeiro.'); end if;
  insert into public.cash_movements (session_id, restaurant_id, kind, method, amount_cents, note, created_by)
  values (v_session, p_restaurant_id, p_kind, 'CASH', p_amount_cents, nullif(left(btrim(coalesce(p_note, '')), 200), ''), auth.uid())
  returning id into v_id;
  return v_id;
end $$;

-- Expected cash in the drawer: opening + cash sales + supplies − withdrawals.
create or replace function public.menzu_cash_expected(p_session uuid)
returns integer language sql stable security definer set search_path to '' as $$
  select s.opening_cents + coalesce(sum(case
      when m.kind = 'sale' and m.method = 'CASH' then m.amount_cents
      when m.kind = 'supply' then m.amount_cents
      when m.kind = 'withdrawal' then -m.amount_cents
      else 0 end), 0)::integer
  from public.cash_sessions s left join public.cash_movements m on m.session_id = s.id
  where s.id = p_session group by s.opening_cents;
$$;
revoke all on function public.menzu_cash_expected(uuid) from public, anon, authenticated;

create or replace function public.close_cash_session(p_restaurant_id uuid, p_counted_cents integer, p_notes text)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare v_session uuid; v_expected integer;
begin
  perform public.menzu_assert_cashier(p_restaurant_id);
  if p_counted_cents is null or p_counted_cents < 0 then perform public.menzu_raise('INVALID_INPUT', 'Informe quanto há no caixa.'); end if;
  select id into v_session from public.cash_sessions where restaurant_id = p_restaurant_id and closed_at is null for update;
  if v_session is null then perform public.menzu_raise('CASH_CLOSED', 'O caixa já está fechado.'); end if;
  v_expected := public.menzu_cash_expected(v_session);
  update public.cash_sessions set closed_at = now(), closed_by = auth.uid(), counted_cents = p_counted_cents,
    expected_cents = v_expected, notes = nullif(left(btrim(coalesce(p_notes, '')), 500), '') where id = v_session;
  insert into public.audit_logs (restaurant_id, actor_id, action, entity, entity_id, data)
  values (p_restaurant_id, auth.uid(), 'cash.closed', 'cash_sessions', v_session,
    jsonb_build_object('expected_cents', v_expected, 'counted_cents', p_counted_cents));
  return jsonb_build_object('session_id', v_session, 'expected_cents', v_expected, 'counted_cents', p_counted_cents, 'difference_cents', p_counted_cents - v_expected);
end $$;

create or replace function public.cash_summary(p_restaurant_id uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
declare s public.cash_sessions%rowtype;
begin
  perform public.menzu_assert_cashier(p_restaurant_id);
  select * into s from public.cash_sessions where restaurant_id = p_restaurant_id and closed_at is null;
  if not found then
    return jsonb_build_object('open', false, 'last', (select jsonb_build_object('closed_at', c.closed_at, 'expected_cents', c.expected_cents, 'counted_cents', c.counted_cents)
      from public.cash_sessions c where c.restaurant_id = p_restaurant_id and c.closed_at is not null order by c.closed_at desc limit 1));
  end if;
  return jsonb_build_object(
    'open', true, 'session_id', s.id, 'opened_at', s.opened_at, 'opening_cents', s.opening_cents,
    'expected_cents', public.menzu_cash_expected(s.id),
    'sales', (select jsonb_object_agg(method, total) from (select m.method, sum(m.amount_cents)::integer total from public.cash_movements m where m.session_id = s.id and m.kind = 'sale' group by m.method) x),
    'supply_cents', (select coalesce(sum(amount_cents), 0)::integer from public.cash_movements where session_id = s.id and kind = 'supply'),
    'withdrawal_cents', (select coalesce(sum(amount_cents), 0)::integer from public.cash_movements where session_id = s.id and kind = 'withdrawal'),
    'movements', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'kind', m.kind, 'method', m.method, 'amount_cents', m.amount_cents, 'note', m.note, 'created_at', m.created_at,
        'order_number', (select o.number from public.orders o where o.id = m.order_id)) order by m.created_at desc)
      from (select * from public.cash_movements where session_id = s.id order by created_at desc limit 50) m), '[]'::jsonb));
end $$;

-- ---------- Counter order ----------
-- Staff sell at the counter: priced by the database, accepted at once, and (when paid now) recorded in the open register.
create or replace function public.create_counter_order(p_restaurant_id uuid, p_payload jsonb, p_paid_now boolean, p_paid_with text)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare
  v_slug text;
  v_payload jsonb;
  v_result jsonb;
  v_order uuid;
  v_session uuid;
  v_method text := case when p_paid_with in ('CASH', 'CARD', 'PIX') then p_paid_with else 'CASH' end;
begin
  perform public.menzu_assert_cashier(p_restaurant_id);
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then perform public.menzu_raise('INVALID_PAYLOAD', 'Pedido inválido.'); end if;
  select slug::text into v_slug from public.restaurants where id = p_restaurant_id;
  -- Paid in person: cash, or card/Pix on the card machine.
  v_payload := (p_payload - 'restaurant_slug' - 'coupon_code' - 'scheduled_for' - 'buyer_user_id')
    || jsonb_build_object('restaurant_slug', v_slug,
       'payment_method', case when v_method = 'CASH' then 'CASH' else 'CARD_ON_DELIVERY' end,
       'type', coalesce(nullif(upper(p_payload ->> 'type'), ''), 'PICKUP'));
  perform set_config('menzu.counter_sale', 'on', true);
  v_result := public.menzu_create_order_core(v_payload);
  perform set_config('menzu.counter_sale', '', true);
  v_order := (v_result ->> 'order_id')::uuid;

  update public.orders set status = 'CONFIRMED', confirmed_at = now() where id = v_order and status = 'PENDING';
  if found then
    insert into public.order_status_history (restaurant_id, order_id, from_status, to_status, actor_id, note)
    values (p_restaurant_id, v_order, 'PENDING', 'CONFIRMED', auth.uid(), 'Pedido no balcão');
  end if;

  if p_paid_now then
    update public.payments set status = 'PAID', paid_at = now() where id = (v_result ->> 'payment_id')::uuid;
    select id into v_session from public.cash_sessions where restaurant_id = p_restaurant_id and closed_at is null;
    if v_session is not null then
      insert into public.cash_movements (session_id, restaurant_id, kind, method, amount_cents, order_id, created_by)
      values (v_session, p_restaurant_id, 'sale', v_method, (v_result ->> 'total_cents')::integer, v_order, auth.uid());
    end if;
  end if;
  insert into public.audit_logs (restaurant_id, actor_id, action, entity, entity_id, data)
  values (p_restaurant_id, auth.uid(), 'order.counter', 'orders', v_order, jsonb_build_object('paid_now', p_paid_now, 'paid_with', v_method));
  return v_result || jsonb_build_object('paid_now', p_paid_now, 'cash_open', v_session is not null);
end $$;

revoke all on function public.open_cash_session(uuid, integer), public.add_cash_movement(uuid, text, integer, text),
  public.close_cash_session(uuid, integer, text), public.cash_summary(uuid), public.create_counter_order(uuid, jsonb, boolean, text) from public, anon;
grant execute on function public.open_cash_session(uuid, integer), public.add_cash_movement(uuid, text, integer, text),
  public.close_cash_session(uuid, integer, text), public.cash_summary(uuid), public.create_counter_order(uuid, jsonb, boolean, text) to authenticated;
