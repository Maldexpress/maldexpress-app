-- Delivery switched off for now (2026-12-05, the owner's ask: "Remove the
-- delivery part for now. Maybe I will add it later"). The app hides the rider
-- side and the delivery step (DELIVERY_ON = false in index.html); buyer and
-- seller arrange the handover themselves (pickup or the seller's own delivery).
-- Nothing here removes delivery: turning DELIVERY_ON back on works with these.
--
-- * complete_auction_order: an auction win completed as 'pickup' carries no
--   zone, no delivery fee and no rider payout, and gets the store's address as
--   pickup_location. Person / boat completions are unchanged.
-- * mark_order_handed_over(p_order_id): the store marks a paid Buy now or
--   auction order as handed over (status 'delivered', self_delivery) in one
--   step, without the ready-for-pickup / out-for-delivery steps riders needed.

create or replace function public.complete_auction_order(p_order_id text, p_delivery_zone text, p_payment_method text, p_delivery_target_type text default 'person'::text, p_shipping_enc text default null::text, p_shipping_iv text default null::text, p_shipping_keys jsonb default null::jsonb)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders set
    zone = case when p_delivery_target_type = 'pickup' then null else p_delivery_zone end,
    delivery_fee = case when p_delivery_target_type = 'pickup' then 0
                        else case when delivery_type <> 'free' then case p_delivery_zone when 'hulhumale1' then 20 when 'hulhumale2' then 25 else 15 end else 0 end + coalesce(extra_delivery_fee, 0) end,
    delivery_partner_payout = case when p_delivery_target_type = 'pickup' then 0
                                   else case p_delivery_zone when 'hulhumale1' then 20 when 'hulhumale2' then 25 else 15 end end,
    pickup_location = case when p_delivery_target_type = 'pickup'
                           then coalesce(pickup_location, (select coalesce(nullif(b.address, ''), b.island) from businesses b where b.id = orders.business_id))
                           else pickup_location end,
    payment_method = p_payment_method,
    payment_status = case p_payment_method when 'transfer' then 'pending_transfer' when 'swipe' then 'awaiting_swipe' else 'pending_cash' end,
    delivery_target_type = p_delivery_target_type,
    receiver_name = null,
    receiver_phone = null,
    receiver_address = null,
    shipping_enc = p_shipping_enc,
    shipping_iv = p_shipping_iv,
    shipping_keys = p_shipping_keys
  where id = p_order_id and customer_id = public.app_uid() and payment_status = 'awaiting_completion'
    and p_payment_method in ('transfer','cash_on_pickup','swipe')
    and (p_payment_method <> 'swipe' or exists (select 1 from business_swipe_accounts s where s.business_id = orders.business_id))
    and exists (select 1 from auction_listings al where al.order_id = orders.id and al.current_highest_bidder = public.app_uid())
  returning *;
$function$;

create or replace function public.mark_order_handed_over(p_order_id text)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders o set status = 'delivered', self_delivery = true, ready_for_pickup = false
  where o.id = p_order_id
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
    and o.rental_item_id is null
    and o.delivery_person_id is null
    and o.status is distinct from 'delivered' and o.status is distinct from 'declined'
    and o.payment_status in ('paid','settled')
  returning o.*;
$function$;
revoke all on function public.mark_order_handed_over(text) from public;
grant execute on function public.mark_order_handed_over(text) to anon, authenticated;
