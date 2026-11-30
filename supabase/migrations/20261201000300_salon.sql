-- Salão: tables and tabs (comandas) with an open bill (conta), orders placed by the staff from the floor,
-- service fee, and closing the bill (paid in person, into the open cash register).

-- ---------- Counter mode: floor orders may have no phone and may be for a tab instead of a table ----------
do $$
declare
  v_counter text := 'coalesce(current_setting(''menzu.counter_sale'', true), '''') = ''on''';
  v_def text; v_new text;
begin
  v_def := pg_get_functiondef('public.menzu_create_order_core(jsonb)'::regprocedure);
  v_new := replace(v_def, '     or v_phone !~ ''^[1-9][1-9][0-9]{8,9}$''',
    '     or (v_phone !~ ''^[1-9][1-9][0-9]{8,9}$'' and not (' || v_counter || ' and v_phone = ''''))');
  v_new := replace(v_new, '  insert into public.customers (restaurant_id, name, phone, email)
  values (v_rid, v_name, v_phone, v_email)
  on conflict (restaurant_id, phone) do update
    set email = coalesce(public.customers.email, excluded.email)
  returning id into v_customer_id;', '  if v_phone <> '''' then
  insert into public.customers (restaurant_id, name, phone, email)
  values (v_rid, v_name, v_phone, v_email)
  on conflict (restaurant_id, phone) do update
    set email = coalesce(public.customers.email, excluded.email)
  returning id into v_customer_id;
  end if;');
  if (length(v_new) - length(v_def)) < 80 then raise exception 'menzu_create_order_core changed: floor orders not applied'; end if;
  execute v_new;

  v_def := pg_get_functiondef('public.menzu_price_cart_core(jsonb)'::regprocedure);
  v_new := replace(v_def, '  if v_type = ''DINE_IN'' then
    if coalesce(p_payload ->> ''table_number'', '''') !~',
    '  if v_type = ''DINE_IN'' and not (' || v_counter || ' and p_payload ? ''tab_number'') then
    if coalesce(p_payload ->> ''table_number'', '''') !~');
  if v_new = v_def then raise exception 'menzu_price_cart_core changed: tabs not applied'; end if;
  execute v_new;
end $$;

-- ---------- Service fee ----------
alter table public.restaurants
  add column if not exists service_fee_enabled boolean not null default false,
  add column if not exists service_fee_bps integer not null default 1000 check (service_fee_bps between 0 and 2000);
grant select (service_fee_enabled, service_fee_bps) on public.restaurants to authenticated;
grant update (service_fee_enabled, service_fee_bps) on public.restaurants to authenticated;

-- ---------- Tabs and bills ----------
create table if not exists public.restaurant_tabs (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  number integer not null check (number between 1 and 9999),
  created_at timestamptz not null default now(),
  unique (restaurant_id, number)
);

create table if not exists public.dine_checks (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  table_id uuid references public.restaurant_tables(id) on delete set null,
  tab_id uuid references public.restaurant_tabs(id) on delete set null,
  status text not null default 'open' check (status in ('open', 'closing', 'closed')),
  opened_at timestamptz not null default now(),
  opened_by uuid references auth.users(id) on delete set null,
  closed_at timestamptz,
  closed_by uuid references auth.users(id) on delete set null,
  subtotal_cents integer, service_fee_cents integer, total_cents integer,
  paid_with text check (paid_with in ('CASH', 'CARD', 'PIX')),
  check ((table_id is null) <> (tab_id is null) or status = 'closed')
);
create unique index if not exists dine_checks_open_table on public.dine_checks (table_id) where status <> 'closed' and table_id is not null;
create unique index if not exists dine_checks_open_tab on public.dine_checks (tab_id) where status <> 'closed' and tab_id is not null;
create index if not exists dine_checks_restaurant on public.dine_checks (restaurant_id, opened_at desc);

alter table public.orders add column if not exists check_id uuid references public.dine_checks(id) on delete set null;
create index if not exists orders_check on public.orders (check_id) where check_id is not null;

alter table public.restaurant_tabs enable row level security;
alter table public.dine_checks enable row level security;
revoke all on public.restaurant_tabs, public.dine_checks from anon;
grant select on public.restaurant_tabs, public.dine_checks to authenticated;
drop policy if exists restaurant_tabs_read on public.restaurant_tabs;
create policy restaurant_tabs_read on public.restaurant_tabs for select to authenticated using (public.menzu_is_member(restaurant_id));
drop policy if exists dine_checks_read on public.dine_checks;
create policy dine_checks_read on public.dine_checks for select to authenticated using (public.menzu_is_member(restaurant_id));

-- Tabs: create the next N numbers; remove one without an open bill.
create or replace function public.create_tabs(p_restaurant_id uuid, p_count integer)
returns integer language plpgsql security definer set search_path to '' as $$
declare v_start integer;
begin
  if auth.uid() is null or not public.menzu_has_role(p_restaurant_id, array['OWNER', 'MANAGER']::public.member_role[]) then
    perform public.menzu_raise('FORBIDDEN', 'Só o dono ou o gerente cria comandas.');
  end if;
  if p_count is null or p_count < 1 or p_count > 200 then perform public.menzu_raise('INVALID_INPUT', 'Crie de 1 a 200 comandas por vez.'); end if;
  select coalesce(max(number), 0) into v_start from public.restaurant_tabs where restaurant_id = p_restaurant_id;
  if v_start + p_count > 9999 then perform public.menzu_raise('INVALID_INPUT', 'Limite de comandas atingido.'); end if;
  insert into public.restaurant_tabs (restaurant_id, number) select p_restaurant_id, v_start + g from generate_series(1, p_count) g;
  return p_count;
end $$;

create or replace function public.delete_tab(p_restaurant_id uuid, p_tab_id uuid)
returns void language plpgsql security definer set search_path to '' as $$
begin
  if auth.uid() is null or not public.menzu_has_role(p_restaurant_id, array['OWNER', 'MANAGER']::public.member_role[]) then
    perform public.menzu_raise('FORBIDDEN', 'Só o dono ou o gerente exclui comandas.');
  end if;
  if exists (select 1 from public.dine_checks c where c.tab_id = p_tab_id and c.status <> 'closed') then
    perform public.menzu_raise('TAB_IN_USE', 'Feche a conta desta comanda antes de excluir.');
  end if;
  delete from public.restaurant_tabs where id = p_tab_id and restaurant_id = p_restaurant_id;
end $$;

-- Floor overview: every table and tab, with its bill.
create or replace function public.salon_board(p_restaurant_id uuid)
returns jsonb language plpgsql stable security definer set search_path to '' as $$
begin
  if not public.menzu_is_member(p_restaurant_id) then perform public.menzu_raise('FORBIDDEN', 'Você não tem permissão para esta ação.'); end if;
  return jsonb_build_object(
    'service_fee', (select jsonb_build_object('enabled', r.service_fee_enabled, 'bps', r.service_fee_bps) from public.restaurants r where r.id = p_restaurant_id),
    'tables', coalesce((select jsonb_agg(x order by (x ->> 'number')::int) from (
      select jsonb_build_object('id', t.id, 'number', t.number, 'label', coalesce(t.label, 'Mesa ' || t.number), 'check', public.menzu_check_json(c.id)) x
      from public.restaurant_tables t left join public.dine_checks c on c.table_id = t.id and c.status <> 'closed'
      where t.restaurant_id = p_restaurant_id) s), '[]'::jsonb),
    'tabs', coalesce((select jsonb_agg(x order by (x ->> 'number')::int) from (
      select jsonb_build_object('id', b.id, 'number', b.number, 'label', 'Comanda ' || b.number, 'check', public.menzu_check_json(c.id)) x
      from public.restaurant_tabs b left join public.dine_checks c on c.tab_id = b.id and c.status <> 'closed'
      where b.restaurant_id = p_restaurant_id) s), '[]'::jsonb));
end $$;

-- A bill with its orders (null when there is none).
create or replace function public.menzu_check_json(p_check uuid)
returns jsonb language sql stable security definer set search_path to '' as $$
  select case when c.id is null then null else jsonb_build_object(
    'id', c.id, 'status', c.status, 'opened_at', c.opened_at,
    'subtotal_cents', coalesce((select sum(o.total_cents) from public.orders o where o.check_id = c.id and o.status <> 'CANCELLED'), 0),
    'orders', coalesce((select jsonb_agg(jsonb_build_object('id', o.id, 'number', o.number, 'status', o.status, 'total_cents', o.total_cents,
        'items', (select coalesce(jsonb_agg(jsonb_build_object('name', i.product_name, 'quantity', i.quantity) order by i.created_at), '[]'::jsonb) from public.order_items i where i.order_id = o.id))
        order by o.created_at) from public.orders o where o.check_id = c.id and o.status <> 'CANCELLED'), '[]'::jsonb)) end
  from (select p_check as id) k left join public.dine_checks c on c.id = k.id;
$$;
revoke all on function public.menzu_check_json(uuid) from public, anon, authenticated;

-- An order placed from the floor for a table or a tab: opens the bill if needed, accepted at once.
create or replace function public.salon_order(p_restaurant_id uuid, p_table_id uuid, p_tab_id uuid, p_payload jsonb)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare
  v_slug text; v_check uuid; v_table integer; v_tab integer; v_label text; v_payload jsonb; v_result jsonb; v_order uuid;
begin
  if auth.uid() is null or not public.menzu_has_role(p_restaurant_id, array['OWNER', 'MANAGER', 'ATTENDANT']::public.member_role[]) then
    perform public.menzu_raise('FORBIDDEN', 'Você não tem permissão para esta ação.');
  end if;
  if (p_table_id is null) = (p_tab_id is null) then perform public.menzu_raise('INVALID_INPUT', 'Escolha uma mesa ou uma comanda.'); end if;
  select slug::text into v_slug from public.restaurants where id = p_restaurant_id;
  if p_table_id is not null then
    select number into v_table from public.restaurant_tables where id = p_table_id and restaurant_id = p_restaurant_id;
    if v_table is null then perform public.menzu_raise('TABLE_NOT_FOUND', 'Mesa não encontrada.'); end if;
    v_label := 'Mesa ' || v_table;
    select id into v_check from public.dine_checks where table_id = p_table_id and status <> 'closed' for update;
  else
    select number into v_tab from public.restaurant_tabs where id = p_tab_id and restaurant_id = p_restaurant_id;
    if v_tab is null then perform public.menzu_raise('TAB_NOT_FOUND', 'Comanda não encontrada.'); end if;
    v_label := 'Comanda ' || v_tab;
    select id into v_check from public.dine_checks where tab_id = p_tab_id and status <> 'closed' for update;
  end if;
  if v_check is null then
    insert into public.dine_checks (restaurant_id, table_id, tab_id, opened_by) values (p_restaurant_id, p_table_id, p_tab_id, auth.uid()) returning id into v_check;
  end if;

  v_payload := (coalesce(p_payload, '{}'::jsonb) - 'restaurant_slug' - 'coupon_code' - 'scheduled_for' - 'buyer_user_id' - 'table_number' - 'tab_number' - 'type' - 'payment_method')
    || jsonb_build_object('restaurant_slug', v_slug, 'type', 'DINE_IN', 'payment_method', 'CASH',
       'customer', jsonb_build_object('name', coalesce(nullif(btrim(p_payload -> 'customer' ->> 'name'), ''), v_label), 'phone', coalesce(p_payload -> 'customer' ->> 'phone', '')))
    || case when v_table is not null then jsonb_build_object('table_number', v_table) else jsonb_build_object('tab_number', v_tab) end;
  if v_tab is not null then
    v_payload := v_payload || jsonb_build_object('notes', btrim(v_label || '. ' || coalesce(p_payload ->> 'notes', '')));
  end if;
  perform set_config('menzu.counter_sale', 'on', true);
  v_result := public.menzu_create_order_core(v_payload);
  perform set_config('menzu.counter_sale', '', true);
  v_order := (v_result ->> 'order_id')::uuid;

  update public.orders set check_id = v_check where id = v_order;
  update public.orders set status = 'CONFIRMED', confirmed_at = now() where id = v_order and status = 'PENDING';
  if found then
    insert into public.order_status_history (restaurant_id, order_id, from_status, to_status, actor_id, note)
    values (p_restaurant_id, v_order, 'PENDING', 'CONFIRMED', auth.uid(), 'Pedido do salão: ' || v_label);
  end if;
  update public.dine_checks set status = 'open' where id = v_check and status = 'closing';
  return v_result || jsonb_build_object('check_id', v_check, 'label', v_label);
end $$;

-- "Fechando conta": the bill is being paid (the board shows it in yellow).
create or replace function public.set_check_closing(p_restaurant_id uuid, p_check_id uuid, p_closing boolean)
returns void language plpgsql security definer set search_path to '' as $$
begin
  perform public.menzu_assert_cashier(p_restaurant_id);
  update public.dine_checks set status = case when p_closing then 'closing' else 'open' end
  where id = p_check_id and restaurant_id = p_restaurant_id and status <> 'closed';
end $$;

-- Close the bill: service fee (if on), payment in person, orders marked paid, sale into the open register.
create or replace function public.close_check(p_restaurant_id uuid, p_check_id uuid, p_paid_with text, p_service_fee boolean)
returns jsonb language plpgsql security definer set search_path to '' as $$
declare
  c public.dine_checks%rowtype; v_sub integer; v_fee integer := 0; v_bps integer; v_enabled boolean; v_session uuid;
  v_method text := case when p_paid_with in ('CASH', 'CARD', 'PIX') then p_paid_with else 'CASH' end;
begin
  perform public.menzu_assert_cashier(p_restaurant_id);
  select * into c from public.dine_checks where id = p_check_id and restaurant_id = p_restaurant_id for update;
  if not found or c.status = 'closed' then perform public.menzu_raise('CHECK_NOT_FOUND', 'Conta não encontrada ou já fechada.'); end if;
  select coalesce(sum(total_cents), 0)::integer into v_sub from public.orders where check_id = c.id and status <> 'CANCELLED';
  select service_fee_enabled, service_fee_bps into v_enabled, v_bps from public.restaurants where id = p_restaurant_id;
  if p_service_fee and v_enabled then v_fee := (v_sub::bigint * v_bps / 10000)::integer; end if;
  update public.dine_checks set status = 'closed', closed_at = now(), closed_by = auth.uid(), subtotal_cents = v_sub,
    service_fee_cents = v_fee, total_cents = v_sub + v_fee, paid_with = v_method where id = c.id;
  update public.payments p set status = 'PAID', paid_at = now(), method = case when v_method = 'CASH' then 'CASH'::public.payment_method else 'CARD_ON_DELIVERY'::public.payment_method end
  from public.orders o where o.check_id = c.id and o.status <> 'CANCELLED' and p.order_id = o.id and p.status in ('PENDING', 'PROCESSING');
  update public.orders set status = 'DELIVERED', delivered_at = now() where check_id = c.id and status = 'READY';
  select id into v_session from public.cash_sessions where restaurant_id = p_restaurant_id and closed_at is null;
  if v_session is not null and v_sub + v_fee > 0 then
    insert into public.cash_movements (session_id, restaurant_id, kind, method, amount_cents, note, created_by)
    values (v_session, p_restaurant_id, 'sale', v_method, v_sub + v_fee,
      'Conta ' || coalesce((select 'mesa ' || number from public.restaurant_tables where id = c.table_id), (select 'comanda ' || number from public.restaurant_tabs where id = c.tab_id), ''), auth.uid());
  end if;
  insert into public.audit_logs (restaurant_id, actor_id, action, entity, entity_id, data)
  values (p_restaurant_id, auth.uid(), 'check.closed', 'dine_checks', c.id, jsonb_build_object('subtotal_cents', v_sub, 'service_fee_cents', v_fee, 'paid_with', v_method));
  return jsonb_build_object('subtotal_cents', v_sub, 'service_fee_cents', v_fee, 'total_cents', v_sub + v_fee, 'cash_open', v_session is not null);
end $$;

revoke all on function public.create_tabs(uuid, integer), public.delete_tab(uuid, uuid), public.salon_board(uuid),
  public.salon_order(uuid, uuid, uuid, jsonb), public.set_check_closing(uuid, uuid, boolean), public.close_check(uuid, uuid, text, boolean) from public, anon;
grant execute on function public.create_tabs(uuid, integer), public.delete_tab(uuid, uuid), public.salon_board(uuid),
  public.salon_order(uuid, uuid, uuid, jsonb), public.set_check_closing(uuid, uuid, boolean), public.close_check(uuid, uuid, text, boolean) to authenticated;

-- A floor order for a tab has no table: it carries the tab number instead.
alter table public.orders add column if not exists tab_number integer check (tab_number between 1 and 9999);
alter table public.orders drop constraint if exists orders_dine_in_table;
alter table public.orders add constraint orders_dine_in_table check (type <> 'DINE_IN' or table_number is not null or tab_number is not null);

create or replace function public.menzu_order_tab_number_trg()
returns trigger language plpgsql set search_path to '' as $$
declare v text := nullif(current_setting('menzu.tab_number', true), '');
begin
  if new.type = 'DINE_IN' and new.table_number is null and v ~ '^[0-9]{1,4}$' then new.tab_number := v::integer; end if;
  return new;
end $$;
revoke all on function public.menzu_order_tab_number_trg() from public, anon, authenticated;
drop trigger if exists order_tab_number on public.orders;
create trigger order_tab_number before insert on public.orders for each row execute function public.menzu_order_tab_number_trg();

do $$
declare v_def text := pg_get_functiondef('public.salon_order(uuid,uuid,uuid,jsonb)'::regprocedure); v_new text;
begin
  v_new := replace(v_def, '  perform set_config(''menzu.counter_sale'', ''on'', true);
  v_result := public.menzu_create_order_core(v_payload);
  perform set_config(''menzu.counter_sale'', '''', true);',
  '  perform set_config(''menzu.counter_sale'', ''on'', true);
  perform set_config(''menzu.tab_number'', coalesce(v_tab::text, ''''), true);
  v_result := public.menzu_create_order_core(v_payload);
  perform set_config(''menzu.counter_sale'', '''', true);
  perform set_config(''menzu.tab_number'', '''', true);');
  if v_new = v_def then raise exception 'salon_order changed'; end if;
  execute v_new;
end $$;
