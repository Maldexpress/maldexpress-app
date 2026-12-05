-- Maarukeytu's 1% fee on rentals and auction wins too (2026-12-05, the owner's
-- ask). Before, only Buy now orders paid by bank transfer (and every Swipe
-- order, through swipe-order-webhook) recorded the fee. Now every paid order
-- does, whatever the payment method: bank transfer and cash to the store are
-- confirmed by the store with approve_order_payment(), which records the 1%
-- (platform_fee / platform_fee_due) for Buy now, rental and auction orders.
-- Swipe orders keep going through the webhook (already 1% on everything).
-- The fee goes on the monthly bill like any other.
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
                          then round(greatest(coalesce(o.total,0), 0) * 0.01, 2) else o.platform_fee end,
      platform_fee_due = case when o.payment_method in ('transfer','cash_on_pickup') and o.platform_fee_due is null
                              then round(greatest(coalesce(o.total,0), 0) * 0.01, 2) else o.platform_fee_due end
  where o.id = p_order_id
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
  returning o.*;
$function$;
