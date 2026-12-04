-- Maarukeytu's fee is 1% of each paid Buy now order (was 5%). On Swipe
-- orders the store also bears Swipe's whole 1% charge (taken from the
-- payment by Swipe), so the store owes Maarukeytu just the 1%
-- (swipe-order-webhook records it).
-- Here: bank-transfer orders, recorded when the store confirms the slip.
-- Orders already paid keep the fee they were recorded with.
create or replace function public.approve_order_payment(p_order_id text)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders o
  set payment_status = 'paid', payment_review = 'approved', payment_problem_reason = null,
      paid_at = case when o.payment_method = 'transfer' and o.rental_item_id is null
                      and not exists (select 1 from auction_listings a where a.order_id = o.id)
                     then coalesce(o.paid_at, now()) else o.paid_at end,
      swipe_fee = case when o.payment_method = 'transfer' and o.rental_item_id is null
                        and not exists (select 1 from auction_listings a where a.order_id = o.id)
                       then 0 else o.swipe_fee end,
      platform_fee = case when o.payment_method = 'transfer' and o.rental_item_id is null
                           and not exists (select 1 from auction_listings a where a.order_id = o.id)
                          then round(greatest(coalesce(o.total,0), 0) * 0.01, 2) else o.platform_fee end,
      platform_fee_due = case when o.payment_method = 'transfer' and o.rental_item_id is null
                               and not exists (select 1 from auction_listings a where a.order_id = o.id)
                              then round(greatest(coalesce(o.total,0), 0) * 0.01, 2) else o.platform_fee_due end
  where o.id = p_order_id
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
  returning o.*;
$function$;
