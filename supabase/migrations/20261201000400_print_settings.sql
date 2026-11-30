-- Receipt (comanda) settings: header, footer, paper width, copies and what each receipt shows.
alter table public.restaurants add column if not exists print_settings jsonb not null default '{}'::jsonb
  check (jsonb_typeof(print_settings) = 'object' and pg_column_size(print_settings) < 4000);
grant select (print_settings) on public.restaurants to authenticated;
grant update (print_settings) on public.restaurants to authenticated;
