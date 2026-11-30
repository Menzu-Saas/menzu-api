-- Plano (mensalidade): estorno e contestação tiram o acesso na hora; exclusão no Asaas encerra o plano no
-- fim do período pago; o dono pode cancelar (reembolso integral em até 7 dias do primeiro pagamento);
-- trocar de plano não deixa a assinatura antiga cobrando. Não altera dados existentes.

-- Fila de ações no Asaas (excluir a assinatura e, quando houver, reembolsar). A API a processa a cada
-- rodada do varredor. Ninguém lê nem grava direto: só as funções abaixo e o service_role.
create table public.asaas_subscription_cancellations (
  provider_subscription_id text primary key check (char_length(provider_subscription_id) between 1 and 200),
  restaurant_id uuid not null references public.restaurants (id) on delete cascade,
  reason text not null check (reason in ('owner_cancelled', 'plan_replaced', 'refunded')),
  refund_payment_id text check (refund_payment_id is null or char_length(refund_payment_id) between 1 and 200),
  refunded_at timestamptz,
  requested_at timestamptz not null default now(),
  done_at timestamptz,
  attempts integer not null default 0,
  last_error text
);
alter table public.asaas_subscription_cancellations enable row level security;
revoke all on table public.asaas_subscription_cancellations from public, anon, authenticated;
grant select, insert, update on table public.asaas_subscription_cancellations to service_role;

create or replace function public.menzu_queue_subscription_cancellation(
  p_restaurant_id uuid, p_provider_subscription_id text, p_reason text, p_refund_payment_id text default null
) returns void
language sql security definer set search_path to ''
as $$
  insert into public.asaas_subscription_cancellations (provider_subscription_id, restaurant_id, reason, refund_payment_id)
  select p_provider_subscription_id, p_restaurant_id, p_reason, p_refund_payment_id
  where nullif(btrim(coalesce(p_provider_subscription_id, '')), '') is not null
  on conflict (provider_subscription_id) do update
    set refund_payment_id = coalesce(public.asaas_subscription_cancellations.refund_payment_id, excluded.refund_payment_id),
        done_at = case when excluded.refund_payment_id is not null and public.asaas_subscription_cancellations.refunded_at is null
                       then null else public.asaas_subscription_cancellations.done_at end;
$$;

-- Applies one subscription payment state confirmed with Asaas. Idempotent per event id.
create or replace function public.apply_asaas_subscription_payment(
  p_provider_subscription_id text, p_provider_payment_id text, p_status text,
  p_amount_cents integer, p_event_id text, p_raw jsonb
) returns text
language plpgsql security definer set search_path to ''
as $$
declare
  s public.restaurant_subscriptions%rowtype;
  v_prev text;
  v_pending boolean;
begin
  if p_status not in ('pending', 'approved', 'rejected', 'refunded', 'cancelled')
     or p_amount_cents is null or p_amount_cents < 0 then
    perform public.menzu_raise('INVALID_INPUT', 'Pagamento de assinatura inválido.');
  end if;
  select * into s from public.restaurant_subscriptions
  where provider_subscription_id = p_provider_subscription_id or pending_provider_subscription_id = p_provider_subscription_id
  for update;
  if not found then
    return 'unknown_subscription';
  end if;

  insert into public.billing_events (provider, event_id, restaurant_id, subscription_id, payload, result, processed_at)
  values ('asaas', left(p_event_id, 200), s.restaurant_id, s.id, coalesce(p_raw, '{}'::jsonb), p_status, now())
  on conflict (provider, event_id) do nothing;
  if not found then
    return 'duplicate';
  end if;

  select status into v_prev from public.subscription_payments where provider = 'asaas' and provider_payment_id = p_provider_payment_id;
  insert into public.subscription_payments (subscription_id, restaurant_id, provider, provider_payment_id, amount_cents, status, paid_at, raw)
  values (s.id, s.restaurant_id, 'asaas', p_provider_payment_id, p_amount_cents, p_status,
          case when p_status = 'approved' then now() end, coalesce(p_raw, '{}'::jsonb))
  on conflict (provider, provider_payment_id) do update
  set status = excluded.status, amount_cents = excluded.amount_cents, raw = excluded.raw,
      paid_at = coalesce(public.subscription_payments.paid_at, excluded.paid_at), updated_at = now();

  -- coalesce: sem assinatura pendente a comparação daria NULL e "not v_pending" nunca seria verdadeiro.
  v_pending := coalesce(s.pending_provider_subscription_id = p_provider_subscription_id, false);
  if p_status = 'approved' and v_prev is distinct from 'approved' then
    -- Plan replaced: the previous Asaas subscription must stop charging.
    if v_pending and s.provider = 'asaas' and s.provider_subscription_id is not null
       and s.provider_subscription_id <> p_provider_subscription_id then
      perform public.menzu_queue_subscription_cancellation(s.restaurant_id, s.provider_subscription_id, 'plan_replaced');
    end if;
    update public.restaurant_subscriptions
    set plan_id = case when v_pending then pending_plan_id else plan_id end,
        price_cents = case when v_pending then pending_price_cents else price_cents end,
        billing_cycle = case when v_pending then coalesce(pending_billing_cycle, 'monthly') else billing_cycle end,
        provider = 'asaas',
        provider_subscription_id = p_provider_subscription_id,
        pending_plan_id = case when v_pending then null else pending_plan_id end,
        pending_billing_cycle = case when v_pending then null else pending_billing_cycle end,
        pending_price_cents = case when v_pending then null else pending_price_cents end,
        pending_provider_subscription_id = case when v_pending then null else pending_provider_subscription_id end,
        status = 'active',
        current_period_start = now(),
        current_period_end = greatest(coalesce(current_period_end, now()), now()) + interval '1 month',
        past_due_since = null, grace_ends_at = null, suspended_at = null,
        cancelled_at = null, cancel_at_period_end = false, updated_at = now()
    where id = s.id;
    insert into public.subscription_events (restaurant_id, subscription_id, event, to_plan_id, data)
    values (s.restaurant_id, s.id, case when v_pending then 'subscription_upgraded' else 'subscription_renewed' end,
      case when v_pending then s.pending_plan_id else s.plan_id end,
      jsonb_build_object('provider_payment_id', p_provider_payment_id, 'amount_cents', p_amount_cents));
  elsif p_status in ('refunded', 'cancelled') and v_prev = 'approved' and not v_pending
        and (s.status <> 'cancelled' or s.current_period_end is null or s.current_period_end > now()) then
    -- Money returned (refund or chargeback): the plan ends now and the subscription stops charging.
    update public.restaurant_subscriptions
    set status = 'cancelled', current_period_end = now(), cancelled_at = coalesce(cancelled_at, now()),
        cancel_at_period_end = false, updated_at = now()
    where id = s.id
    returning * into s;
    perform public.menzu_queue_subscription_cancellation(s.restaurant_id, p_provider_subscription_id, 'refunded');
    perform public.menzu_subscription_log(s, 'subscription_cancelled', null, s.plan_id, s.plan_id,
      jsonb_build_object('reason', 'payment_' || p_status, 'provider_payment_id', p_provider_payment_id), 'subscription.refunded');
  elsif p_status = 'rejected' and not v_pending and s.status = 'active' then
    update public.restaurant_subscriptions
    set status = 'past_due', past_due_since = coalesce(past_due_since, now()), updated_at = now()
    where id = s.id;
    insert into public.subscription_events (restaurant_id, subscription_id, event, data)
    values (s.restaurant_id, s.id, 'subscription_past_due', jsonb_build_object('provider_payment_id', p_provider_payment_id));
  end if;
  return p_status;
end;
$$;

-- The subscription was deleted or inactivated at Asaas (checked with the Menzu key). A plan in use
-- stays until the paid period ends; one still waiting for its first payment is dropped.
create or replace function public.apply_asaas_subscription_ended(p_provider_subscription_id text, p_reason text)
returns text
language plpgsql security definer set search_path to ''
as $$
declare
  s public.restaurant_subscriptions%rowtype;
begin
  select * into s from public.restaurant_subscriptions
  where provider_subscription_id = p_provider_subscription_id or pending_provider_subscription_id = p_provider_subscription_id
  for update;
  if not found then
    return 'unknown_subscription';
  end if;
  -- Asaas already removed it: nothing left to delete there.
  update public.asaas_subscription_cancellations set done_at = coalesce(done_at, now())
  where provider_subscription_id = p_provider_subscription_id and (refund_payment_id is null or refunded_at is not null);

  if s.pending_provider_subscription_id = p_provider_subscription_id then
    update public.restaurant_subscriptions
    set pending_plan_id = null, pending_billing_cycle = null, pending_price_cents = null,
        pending_provider_subscription_id = null, updated_at = now()
    where id = s.id;
    return 'pending_cleared';
  end if;
  if s.status = 'cancelled' then
    return 'duplicate';
  end if;
  update public.restaurant_subscriptions
  set status = 'cancelled', cancelled_at = now(), cancel_at_period_end = false, updated_at = now()
  where id = s.id
  returning * into s;
  perform public.menzu_subscription_log(s, 'subscription_cancelled', null, s.plan_id, s.plan_id,
    jsonb_build_object('reason', left(coalesce(p_reason, 'asaas_inactive'), 50)), 'subscription.ended_at_asaas');
  return 'cancelled';
end;
$$;

-- Owner cancels the plan. Within 7 days of the first payment (direito de arrependimento) the last
-- payment is refunded and the plan ends now; afterwards it stays until the paid period ends.
create or replace function public.cancel_restaurant_subscription(p_restaurant_id uuid, p_actor_id uuid)
returns jsonb
language plpgsql security definer set search_path to ''
as $$
declare
  s public.restaurant_subscriptions%rowtype;
  v_first_paid timestamptz;
  v_refund text;
  v_mode text;
begin
  if not public.menzu_is_owner(p_restaurant_id, p_actor_id) then
    perform public.menzu_raise('FORBIDDEN', 'Só o dono pode cancelar o plano.');
  end if;
  s := public.menzu_lock_subscription(p_restaurant_id);

  -- Waiting for the first payment only: drop it.
  if s.pending_provider_subscription_id is not null and (s.provider <> 'asaas' or s.status not in ('active', 'past_due')) then
    perform public.menzu_queue_subscription_cancellation(s.restaurant_id, s.pending_provider_subscription_id, 'owner_cancelled');
    update public.restaurant_subscriptions
    set pending_plan_id = null, pending_billing_cycle = null, pending_price_cents = null,
        pending_provider_subscription_id = null, updated_at = now()
    where id = s.id;
    return jsonb_build_object('mode', 'pending_cancelled');
  end if;
  if s.provider <> 'asaas' or s.provider_subscription_id is null or s.status not in ('active', 'past_due') then
    perform public.menzu_raise('NOT_FOUND', 'Não há plano pago ativo para cancelar.');
  end if;

  select min(paid_at) into v_first_paid from public.subscription_payments
  where restaurant_id = s.restaurant_id and provider = 'asaas' and status = 'approved';
  if v_first_paid is not null and v_first_paid > now() - interval '7 days' then
    select provider_payment_id into v_refund from public.subscription_payments
    where restaurant_id = s.restaurant_id and provider = 'asaas' and status = 'approved'
    order by paid_at desc limit 1;
    v_mode := 'refunded_now';
    update public.restaurant_subscriptions
    set status = 'cancelled', current_period_end = now(), cancelled_at = now(), cancel_at_period_end = false, updated_at = now()
    where id = s.id
    returning * into s;
  else
    v_mode := 'at_period_end';
    update public.restaurant_subscriptions
    set status = 'cancelled', cancelled_at = now(), cancel_at_period_end = true, updated_at = now()
    where id = s.id
    returning * into s;
  end if;
  perform public.menzu_queue_subscription_cancellation(s.restaurant_id, s.provider_subscription_id, 'owner_cancelled', v_refund);
  if s.pending_provider_subscription_id is not null then
    perform public.menzu_queue_subscription_cancellation(s.restaurant_id, s.pending_provider_subscription_id, 'owner_cancelled');
    update public.restaurant_subscriptions
    set pending_plan_id = null, pending_billing_cycle = null, pending_price_cents = null, pending_provider_subscription_id = null
    where id = s.id;
  end if;
  perform public.menzu_subscription_log(s, 'subscription_cancelled', p_actor_id, s.plan_id, s.plan_id,
    jsonb_build_object('reason', 'owner', 'mode', v_mode, 'refund_payment_id', v_refund), 'subscription.cancelled');
  return jsonb_build_object('mode', v_mode, 'period_end', s.current_period_end);
end;
$$;

revoke all on function public.menzu_queue_subscription_cancellation(uuid, text, text, text) from public, anon, authenticated;
revoke all on function public.apply_asaas_subscription_payment(text, text, text, integer, text, jsonb) from public, anon, authenticated;
revoke all on function public.apply_asaas_subscription_ended(text, text) from public, anon, authenticated;
revoke all on function public.cancel_restaurant_subscription(uuid, uuid) from public, anon, authenticated;
grant execute on function public.apply_asaas_subscription_payment(text, text, text, integer, text, jsonb) to service_role;
grant execute on function public.apply_asaas_subscription_ended(text, text) to service_role;
grant execute on function public.cancel_restaurant_subscription(uuid, uuid) to service_role;
