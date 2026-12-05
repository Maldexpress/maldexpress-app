-- Maarukeytu's 1% on Buy now and rental orders is switched off for now
-- (2026-12-05, the owner's ask: "Remove the swipe part and 1% charge to the
-- app per transaction part from the app for now"). Auction wins keep 5%.
-- approve_order_payment (bank transfer / cash) reads its rate from here, so
-- orders paid from now on record no fee; fees already recorded are untouched.
-- To bring the 1% back, return 0.01 for the else branch again (and set
-- APP_FEE_ON = true in index.html and PLATFORM_FEE_RATE in swipe-order-webhook).
-- Swipe itself is off through platform_settings.swipe_enabled = false and
-- SWIPE_ON = false in index.html; nothing here changes it.
create or replace function public.platform_fee_rate(p_order_id text)
 returns numeric
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select case when exists (select 1 from auction_listings al where al.order_id = p_order_id) then 0.05 else 0 end;
$function$;
