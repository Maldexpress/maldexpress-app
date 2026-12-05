-- Rentals can be declined / cancelled, unpaid rentals let go of their unit,
-- and money paid after an order was declined is marked for a refund
-- (2026-12-05, after the ordering audit). Apply after 2026-12-05_order_safety.sql.
--
-- * A rental's unit is taken by the database when the order is placed
--   (orders_rental_take_unit, refused with out_of_stock when none is left) and
--   given back whenever the order ends without being handed over
--   (orders_rental_release). decrement_rental_stock() no longer changes stock
--   (it let any signed-in person lower any item's stock); it only returns the item.
-- * decline_order_request: a store can decline a rental that isn't handed over
--   yet, whatever the payment method (Swipe, transfer, cash), as long as it
--   isn't paid. With a slip already sent the order becomes refund_due.
-- * cancel_order_by_customer: the customer can cancel an unpaid rental too.
-- * expire_unpaid_rentals_job (hourly): a transfer / Swipe rental still unpaid
--   48 hours after it was placed ends (status declined, expired_at), so its
--   unit is free again. Cash rentals are paid at pickup and don't expire.
-- * orders_refund_due: if a payment lands on a declined / cancelled order
--   (a Swipe link paid after the store declined), the order is marked
--   refund_due with no Maarukeytu fee, never paid; nothing is sold or billed.
-- * mark_order_refunded(p_order_id): the store says it gave the money back.

alter table public.orders add column if not exists expired_at timestamptz;
alter table public.orders add column if not exists refund_due_at timestamptz;
alter table public.orders add column if not exists refunded_at timestamptz;

-- ---------- Rental unit: taken on insert, given back when the order ends ----------
create or replace function public.orders_rental_take_unit()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if NEW.rental_item_id is null then return NEW; end if;
  update items set stock = stock - 1 where id = NEW.rental_item_id and coalesce(stock, 0) > 0;
  if not found then raise exception 'out_of_stock' using errcode = 'P0001'; end if;
  return NEW;
end $function$;
drop trigger if exists orders_rental_take_unit on public.orders;
create trigger orders_rental_take_unit after insert on public.orders
  for each row execute function public.orders_rental_take_unit();

create or replace function public.orders_rental_release()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if NEW.rental_item_id is not null
     and NEW.status in ('declined', 'cancelled')
     and OLD.status is distinct from 'declined' and OLD.status is distinct from 'cancelled'
     and OLD.status is distinct from 'delivered'
     and OLD.rental_returned_at is null then
    update items set stock = stock + 1 where id = NEW.rental_item_id;
  end if;
  return NEW;
end $function$;
drop trigger if exists orders_rental_release on public.orders;
create trigger orders_rental_release after update of status on public.orders
  for each row execute function public.orders_rental_release();

-- Old app copies still call this after placing a rental; the unit is already taken.
create or replace function public.decrement_rental_stock(p_item_id text)
 returns setof items
 language sql
 security definer
 set search_path to 'public'
as $function$
  select * from items where id = p_item_id and public.app_uid() is not null;
$function$;

-- ---------- Store declines ----------
create or replace function public.decline_order_request(p_order_id text)
 returns setof orders
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r orders%rowtype;
begin
  update orders o set
    status = 'declined',
    payment_status = case when o.payment_status = 'slip_uploaded' then 'refund_due' else o.payment_status end,
    refund_due_at = case when o.payment_status = 'slip_uploaded' then now() else o.refund_due_at end
  where o.id = p_order_id
    and o.status is distinct from 'declined' and o.status is distinct from 'cancelled' and o.status is distinct from 'delivered'
    and not exists (select 1 from auction_listings a where a.order_id = o.id)
    and (
      (o.rental_item_id is null and (
         (o.payment_method = 'swipe' and o.payment_status in ('awaiting_approval','awaiting_swipe'))
         or (o.payment_method = 'transfer' and o.payment_status in ('awaiting_approval','pending_transfer'))))
      or (o.rental_item_id is not null and o.delivery_person_id is null
          and o.payment_status in ('awaiting_approval','awaiting_swipe','pending_transfer','pending_cash','slip_uploaded'))
    )
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
  returning o.* into r;
  if r.id is null then return; end if;
  return next r;
end $function$;

-- ---------- Customer cancels ----------
create or replace function public.cancel_order_by_customer(p_order_id text)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders o set status = 'declined', cancelled_at = now()
  where o.id = p_order_id
    and o.customer_id = public.app_uid()
    and o.status is distinct from 'declined' and o.status is distinct from 'cancelled' and o.status is distinct from 'delivered'
    and not exists (select 1 from auction_listings a where a.order_id = o.id)
    and (
      (o.rental_item_id is null and (
         (o.payment_method = 'swipe'    and o.payment_status in ('awaiting_approval','awaiting_swipe'))
         or (o.payment_method = 'transfer' and o.payment_status in ('awaiting_approval','pending_transfer'))))
      or (o.rental_item_id is not null and o.delivery_person_id is null
          and o.payment_status in ('awaiting_approval','awaiting_swipe','pending_transfer','pending_cash'))
    )
  returning o.*;
$function$;

-- ---------- Unpaid transfer / Swipe rentals end after 48 hours ----------
create or replace function public.expire_unpaid_rentals_job()
 returns integer
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare n integer;
begin
  update orders o set status = 'declined', expired_at = now()
  where o.rental_item_id is not null
    and o.status = 'placed'
    and o.delivery_person_id is null
    and o.payment_method in ('transfer', 'swipe')
    and o.payment_status in ('pending_transfer', 'awaiting_swipe')
    and o.created_at < now() - interval '48 hours';
  get diagnostics n = row_count;
  return n;
end $function$;
revoke all on function public.expire_unpaid_rentals_job() from public, anon, authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'expire-unpaid-rentals';
select cron.schedule('expire-unpaid-rentals', '35 * * * *', 'select public.expire_unpaid_rentals_job()');

-- ---------- Money that lands on a declined order is refunded, never "paid" ----------
create or replace function public.orders_refund_due()
 returns trigger
 language plpgsql
 set search_path to 'public'
as $function$
begin
  if NEW.status in ('declined', 'cancelled')
     and NEW.payment_status in ('paid', 'settled')
     and OLD.payment_status not in ('paid', 'settled', 'refund_due', 'refunded') then
    NEW.payment_status := 'refund_due';
    NEW.refund_due_at := now();
    NEW.platform_fee := 0;
    NEW.platform_fee_due := 0;
  end if;
  return NEW;
end $function$;
drop trigger if exists orders_refund_due on public.orders;
create trigger orders_refund_due before update on public.orders
  for each row execute function public.orders_refund_due();

create or replace function public.mark_order_refunded(p_order_id text)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders o set payment_status = 'refunded', refunded_at = now()
  where o.id = p_order_id
    and o.payment_status = 'refund_due'
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
  returning o.*;
$function$;
revoke all on function public.mark_order_refunded(text) from public;
grant execute on function public.mark_order_refunded(text) to anon, authenticated;
