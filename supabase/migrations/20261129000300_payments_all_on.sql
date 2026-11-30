-- New restaurants start with every payment method the checkout offers turned on (Pix, card online, cash).
-- Online methods only show to customers once the restaurant's payment account is ready.
alter table public.restaurants alter column payment_methods set default '{PIX,CARD_ONLINE,CASH}'::public.payment_method[];
