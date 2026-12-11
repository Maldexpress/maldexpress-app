-- When a rental was handed over (picked up / delivered), so the store can see
-- when it's due back (the owner's ask, 2026-12-11). Set once by the database
-- when a rental order first becomes 'delivered'; nobody writes it directly.
alter table public.orders add column if not exists rental_handed_at timestamptz;

create or replace function public.orders_rental_handed_at()
returns trigger language plpgsql as $$
begin
  if new.rental_item_id is not null and new.status = 'delivered'
     and (tg_op = 'INSERT' or old.status is distinct from 'delivered') then
    new.rental_handed_at := coalesce(new.rental_handed_at, now());
  elsif tg_op = 'UPDATE' then
    new.rental_handed_at := old.rental_handed_at;   -- never moved by hand
  end if;
  return new;
end $$;

drop trigger if exists orders_rental_handed_at on public.orders;
create trigger orders_rental_handed_at before insert or update on public.orders
  for each row execute function public.orders_rental_handed_at();
