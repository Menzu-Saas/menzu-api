-- Wallet: the Pix key that receives withdrawals and the record of each withdrawal.
-- Only the server (service role) reads or writes these tables; the key is stored encrypted.

create table if not exists public.restaurant_payout_accounts (
  restaurant_id uuid primary key references public.restaurants(id) on delete cascade,
  pix_key_type text not null check (pix_key_type in ('CPF', 'CNPJ', 'EMAIL', 'PHONE', 'EVP')),
  encrypted_pix_key text not null,
  key_hint text not null check (char_length(key_hint) <= 60),
  updated_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now(),
  -- A new or changed key can only receive money after this moment (protects against a stolen login).
  available_at timestamptz not null default now() + interval '24 hours'
);
alter table public.restaurant_payout_accounts enable row level security;
revoke all on public.restaurant_payout_accounts from anon, authenticated;
grant select, insert, update, delete on public.restaurant_payout_accounts to service_role;

create table if not exists public.wallet_withdrawals (
  id uuid primary key default gen_random_uuid(),
  restaurant_id uuid not null references public.restaurants(id) on delete cascade,
  amount_cents integer not null check (amount_cents > 0),
  status text not null default 'requested' check (status in ('requested', 'pending', 'done', 'failed', 'unknown')),
  provider_transfer_id text,
  error text,
  requested_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.wallet_withdrawals enable row level security;
revoke all on public.wallet_withdrawals from anon, authenticated;
grant select, insert, update on public.wallet_withdrawals to service_role;
create index if not exists wallet_withdrawals_restaurant on public.wallet_withdrawals (restaurant_id, created_at desc);
