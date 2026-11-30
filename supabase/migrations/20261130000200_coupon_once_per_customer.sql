-- Coupons: each customer uses a coupon once, unless the restaurant set another per-customer limit (Premium).
-- The customer is the phone of the order and, when signed in, the account too (a new phone does not reset it).
do $$
declare
  v_def text := pg_get_functiondef('public.menzu_price_cart_core(jsonb)'::regprocedure);
  v_new text;
begin
  v_new := replace(v_def,
    'if v_coupon.per_customer_limit is not null and v_phone <> '''' then',
    'if v_phone <> '''' or auth.uid() is not null then');
  v_new := replace(v_new,
    'where cr.coupon_id = v_coupon.id and cu.restaurant_id = r.id and cu.phone = v_phone;',
    'where cr.coupon_id = v_coupon.id and cu.restaurant_id = r.id
        and ((v_phone <> '''' and cu.phone = v_phone)
          or (auth.uid() is not null and exists (select 1 from public.orders ord where ord.id = cr.order_id and ord.buyer_user_id = auth.uid())));');
  v_new := replace(v_new,
    'if v_used >= v_coupon.per_customer_limit then',
    'if v_used >= coalesce(v_coupon.per_customer_limit, 1) then');
  if v_new = v_def or position('coalesce(v_coupon.per_customer_limit, 1)' in v_new) = 0 then
    raise exception 'menzu_price_cart_core changed: coupon rule not applied';
  end if;
  execute v_new;
end $$;
