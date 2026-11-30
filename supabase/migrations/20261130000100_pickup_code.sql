-- Pickup code: every pickup order gets a short code (shown to the customer with a QR code). The restaurant
-- scans or types it; the database checks it belongs to this restaurant and hands the order over once.

alter table public.orders
  add column if not exists pickup_code text check (pickup_code ~ '^[A-HJ-NP-Z2-9]{6}$'),
  add column if not exists pickup_verified_at timestamptz;
create unique index if not exists orders_pickup_code_unique on public.orders (restaurant_id, pickup_code) where pickup_code is not null;

-- 6 characters without look-alikes (no 0/O, 1/I): about 887 million combinations.
create or replace function public.menzu_new_pickup_code()
returns text
language sql volatile set search_path to ''
as $$
  select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ23456789', 1 + floor(random() * 32)::int, 1), '')
  from generate_series(1, 6);
$$;

create or replace function public.menzu_pickup_code_trg()
returns trigger
language plpgsql security definer set search_path to ''
as $$
declare
  v_code text;
begin
  if new.type <> 'PICKUP' or new.pickup_code is not null then return new; end if;
  for i in 1..10 loop
    v_code := public.menzu_new_pickup_code();
    if not exists (select 1 from public.orders o where o.restaurant_id = new.restaurant_id and o.pickup_code = v_code) then
      new.pickup_code := v_code;
      return new;
    end if;
  end loop;
  return new;
end;
$$;
revoke all on function public.menzu_pickup_code_trg() from public, anon, authenticated;
drop trigger if exists pickup_code_on_insert on public.orders;
create trigger pickup_code_on_insert before insert or update of type on public.orders
  for each row execute function public.menzu_pickup_code_trg();

-- Customer side: the code and whether it was used, with the same receipt token as the order page.
create or replace function public.get_public_pickup(p_order_id uuid, p_token text)
returns jsonb
language plpgsql stable security definer set search_path to ''
as $$
declare
  o public.orders%rowtype;
begin
  select * into o from public.orders where id = p_order_id;
  if not found or p_token is null or o.public_token <> p_token or o.type <> 'PICKUP' then
    perform public.menzu_raise('ORDER_NOT_FOUND', 'Pedido não encontrado.');
  end if;
  return jsonb_build_object('number', o.number, 'code', o.pickup_code, 'status', o.status, 'verified_at', o.pickup_verified_at);
end;
$$;
revoke all on function public.get_public_pickup(uuid, text) from public;
grant execute on function public.get_public_pickup(uuid, text) to anon, authenticated;

-- Restaurant side: check a code and hand the order over. Only members of the restaurant.
create or replace function public.verify_pickup_code(p_restaurant_id uuid, p_code text)
returns jsonb
language plpgsql security definer set search_path to ''
as $$
declare
  v_uid uuid := auth.uid();
  v_code text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  o public.orders%rowtype;
  v_items jsonb;
begin
  if v_uid is null or not public.menzu_has_role(p_restaurant_id, array['OWNER', 'MANAGER', 'ATTENDANT', 'KITCHEN']::public.member_role[]) then
    perform public.menzu_raise('FORBIDDEN', 'Você não tem permissão para esta ação.');
  end if;
  -- QR payload is "MENZU:<code>"; a typed code has only the 6 characters.
  if length(v_code) = 11 and v_code like 'MENZU%' then v_code := substr(v_code, 6); end if;
  if v_code !~ '^[A-HJ-NP-Z2-9]{6}$' then
    return jsonb_build_object('result', 'invalid');
  end if;
  select * into o from public.orders
  where restaurant_id = p_restaurant_id and pickup_code = v_code and type = 'PICKUP'
  for update;
  if not found then return jsonb_build_object('result', 'invalid'); end if;

  select coalesce(jsonb_agg(jsonb_build_object('name', i.product_name, 'quantity', i.quantity) order by i.created_at), '[]'::jsonb)
  into v_items from public.order_items i where i.order_id = o.id;

  if o.status = 'CANCELLED' then
    return jsonb_build_object('result', 'cancelled', 'number', o.number);
  end if;
  if o.pickup_verified_at is not null or o.status = 'DELIVERED' then
    return jsonb_build_object('result', 'already_used', 'number', o.number, 'verified_at', o.pickup_verified_at);
  end if;
  if o.status <> 'READY' then
    return jsonb_build_object('result', 'not_ready', 'number', o.number, 'status', o.status, 'items', v_items);
  end if;

  update public.orders set status = 'DELIVERED', delivered_at = now(), pickup_verified_at = now() where id = o.id;
  insert into public.order_status_history (restaurant_id, order_id, from_status, to_status, actor_id, note)
  values (o.restaurant_id, o.id, o.status, 'DELIVERED', v_uid, 'Retirada confirmada pelo código');
  insert into public.audit_logs (restaurant_id, actor_id, action, entity, entity_id, data)
  values (o.restaurant_id, v_uid, 'order.pickup_verified', 'orders', o.id, jsonb_build_object('number', o.number));
  return jsonb_build_object('result', 'approved', 'number', o.number, 'customer', split_part(o.customer_name, ' ', 1), 'items', v_items);
end;
$$;
revoke all on function public.verify_pickup_code(uuid, text) from public, anon;
grant execute on function public.verify_pickup_code(uuid, text) to authenticated;

-- Pickup board: orders waiting and ready to pick up today, for any member of the restaurant.
create or replace function public.pickup_board(p_restaurant_id uuid)
returns jsonb
language plpgsql stable security definer set search_path to ''
as $$
begin
  if not public.menzu_is_member(p_restaurant_id) then
    perform public.menzu_raise('FORBIDDEN', 'Você não tem permissão para esta ação.');
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', o.id, 'number', o.number, 'status', o.status, 'customer', split_part(o.customer_name, ' ', 1),
      'created_at', o.created_at, 'ready_at', o.ready_at, 'delivered_at', o.delivered_at, 'verified_at', o.pickup_verified_at,
      'items', (select coalesce(jsonb_agg(jsonb_build_object('name', i.product_name, 'quantity', i.quantity) order by i.created_at), '[]'::jsonb)
                from public.order_items i where i.order_id = o.id)
    ) order by o.created_at)
    from public.orders o
    where o.restaurant_id = p_restaurant_id and o.type = 'PICKUP'
      and o.created_at > now() - interval '18 hours'
      and (o.status in ('PENDING', 'CONFIRMED', 'PREPARING', 'READY') or (o.status = 'DELIVERED' and o.delivered_at > now() - interval '2 hours'))
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.pickup_board(uuid) from public, anon;
grant execute on function public.pickup_board(uuid) to authenticated;
