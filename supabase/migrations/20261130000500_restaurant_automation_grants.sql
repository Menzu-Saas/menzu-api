-- restaurants uses column-level grants: the automation columns added in plan_lineup need them too,
-- otherwise every page that reads them fails with "permission denied". RLS still limits writes to OWNER/MANAGER.
grant select (auto_accept_orders, auto_print_orders) on public.restaurants to authenticated;
grant update (auto_accept_orders, auto_print_orders) on public.restaurants to authenticated;
