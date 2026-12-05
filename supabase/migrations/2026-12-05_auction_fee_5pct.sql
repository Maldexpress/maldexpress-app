-- Auction wins pay Maarukeytu 5% (2026-12-05, the owner's ask). Buy now and
-- rental orders stay at 1%. Booking charges (refunded) have no fee.
-- An auction order is one an auction_listings row points to (order_id).
-- platform_fee_rate() is used by approve_order_payment() (bank transfer and
-- cash to the store) and mirrored in swipe-order-webhook (Swipe) and the app
-- (AUCTION_FEE_RATE / feeRateFor()). Orders already paid keep their fee.
-- The fee is never more than what the store receives (total minus Swipe's
-- charge), as before.

create or replace function public.platform_fee_rate(p_order_id text)
returns numeric
language sql
stable
security definer
set search_path to 'public'
as $$
  select case when exists (select 1 from auction_listings al where al.order_id = p_order_id) then 0.05 else 0.01 end;
$$;
revoke all on function public.platform_fee_rate(text) from public, anon, authenticated;

create or replace function public.approve_order_payment(p_order_id text)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders o
  set payment_status = 'paid', payment_review = 'approved', payment_problem_reason = null,
      paid_at = case when o.payment_method in ('transfer','cash_on_pickup') then coalesce(o.paid_at, now()) else o.paid_at end,
      swipe_fee = case when o.payment_method in ('transfer','cash_on_pickup') then 0 else o.swipe_fee end,
      platform_fee = case when o.payment_method in ('transfer','cash_on_pickup') and o.platform_fee_due is null
                          then round(greatest(coalesce(o.total,0), 0) * public.platform_fee_rate(o.id), 2) else o.platform_fee end,
      platform_fee_due = case when o.payment_method in ('transfer','cash_on_pickup') and o.platform_fee_due is null
                              then round(greatest(coalesce(o.total,0), 0) * public.platform_fee_rate(o.id), 2) else o.platform_fee_due end
  where o.id = p_order_id
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
  returning o.*;
$function$;
