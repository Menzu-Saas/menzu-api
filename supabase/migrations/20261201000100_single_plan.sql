-- One plan with everything: "Menzu Completo", R$ 99/month or R$ 990/year. The old Básico/Pro/Premium stop being
-- sold and every restaurant moves to the new plan (all features, no limits).

insert into public.plans (slug, name, description, price_monthly_cents, price_yearly_cents, commission_bps, trial_days, is_active, is_public, support_level, sort_order)
values ('completo', 'Menzu Completo', 'Tudo o que o seu restaurante precisa, em um plano só.', 9900, 99000,
        coalesce((select commission_bps from public.plans where slug = 'basico'), 0), 14, true, true, 'Suporte todos os dias, exceto feriados', 10)
on conflict (slug) do update set name = excluded.name, description = excluded.description,
  price_monthly_cents = excluded.price_monthly_cents, price_yearly_cents = excluded.price_yearly_cents,
  is_active = true, is_public = true, sort_order = 10, updated_at = now();

insert into public.plan_features (plan_id, feature_key, enabled, limit_value)
select p.id, f.key, true, null from public.plans p cross join public.features f
where p.slug = 'completo'
on conflict (plan_id, feature_key) do update set enabled = true, limit_value = null, updated_at = now();

update public.plans set is_public = false, updated_at = now() where slug in ('basico', 'pro', 'premium');

update public.restaurant_subscriptions
set plan_id = (select id from public.plans where slug = 'completo'), updated_at = now()
where plan_id in (select id from public.plans where slug in ('basico', 'pro', 'premium'));

update public.menzu_settings set value = to_jsonb('completo'::text) where key = 'default_plan_slug';

-- Subscribing chooses the cycle: monthly or yearly (price from the plan).
create or replace function public.begin_asaas_subscription(p_restaurant_id uuid, p_plan_id uuid, p_provider_subscription_id text, p_cycle text)
returns void
language plpgsql security definer set search_path to ''
as $$
declare
  v_plan public.plans%rowtype;
  v_sub public.restaurant_subscriptions%rowtype;
  v_id text := nullif(left(btrim(coalesce(p_provider_subscription_id, '')), 200), '');
  v_cycle text := case when p_cycle = 'yearly' then 'yearly' else 'monthly' end;
  v_price integer;
begin
  select * into v_plan from public.plans where id = p_plan_id and is_active and is_public;
  if not found or v_id is null then
    perform public.menzu_raise('INVALID_INPUT', 'Plano ou assinatura inválidos.');
  end if;
  v_price := case when v_cycle = 'yearly' then v_plan.price_yearly_cents else v_plan.price_monthly_cents end;
  if v_price is null or v_price <= 0 then
    perform public.menzu_raise('INVALID_INPUT', 'Este plano não tem cobrança anual.');
  end if;
  select * into v_sub from public.restaurant_subscriptions where restaurant_id = p_restaurant_id for update;
  if not found then
    insert into public.restaurant_subscriptions (restaurant_id, plan_id, status, billing_cycle, provider, price_cents, trial_ends_at)
    values (p_restaurant_id, v_plan.id, 'trialing', 'monthly', 'manual', v_plan.price_monthly_cents, now())
    returning * into v_sub;
  end if;
  update public.restaurant_subscriptions
  set pending_plan_id = v_plan.id, pending_billing_cycle = v_cycle,
      pending_price_cents = v_price, pending_provider_subscription_id = v_id, updated_at = now()
  where id = v_sub.id;
  insert into public.subscription_events (restaurant_id, subscription_id, event, to_plan_id, data)
  values (p_restaurant_id, v_sub.id, 'subscription_created', v_plan.id,
    jsonb_build_object('provider', 'asaas', 'provider_subscription_id', v_id, 'price_cents', v_price, 'cycle', v_cycle));
end;
$$;
revoke all on function public.begin_asaas_subscription(uuid, uuid, text, text) from public, anon, authenticated;
grant execute on function public.begin_asaas_subscription(uuid, uuid, text, text) to service_role;

-- A paid yearly plan lasts a year.
do $$
declare
  v_def text := pg_get_functiondef('public.apply_asaas_subscription_payment(text,text,text,integer,text,jsonb)'::regprocedure);
  v_new text;
begin
  v_new := replace(v_def,
    'current_period_end = greatest(coalesce(current_period_end, now()), now()) + interval ''1 month'',',
    'current_period_end = greatest(coalesce(current_period_end, now()), now())
          + case when (case when v_pending then coalesce(pending_billing_cycle, ''monthly'') else billing_cycle end) = ''yearly''
                 then interval ''1 year'' else interval ''1 month'' end,');
  if v_new = v_def then raise exception 'apply_asaas_subscription_payment changed: yearly period not applied'; end if;
  execute v_new;
end $$;
