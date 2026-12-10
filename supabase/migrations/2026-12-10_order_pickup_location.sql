-- 2026-12-10: the store can change where the buyer collects an order.
--
-- Items listed as pickup only carry a pickup place (items.pickup_location,
-- the store's address unless the seller typed another), and checkout copies it
-- onto the order. The store may change it when it approves the order, or later
-- until the order is handed over. Direct updates to orders are closed
-- (orders_direct_edit_guard), so this goes through a SECURITY DEFINER function.

create or replace function public.set_order_pickup_location(p_order_id text, p_location text)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders o set pickup_location = left(btrim(p_location), 300)
  where o.id = p_order_id
    and length(btrim(coalesce(p_location, ''))) > 0
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
    and o.delivery_target_type = 'pickup'
    and o.status is distinct from 'delivered'
    and o.status is distinct from 'declined'
    and o.status is distinct from 'cancelled'
    and o.cancelled_at is null
  returning o.*;
$function$;
revoke all on function public.set_order_pickup_location(text, text) from public;
grant execute on function public.set_order_pickup_location(text, text) to anon, authenticated;
