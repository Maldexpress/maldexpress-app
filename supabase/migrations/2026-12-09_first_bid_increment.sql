-- The first bid must also beat the listed (starting) price by the increment
-- (2026-12-09, the owner's ask: "First bid must be listed amount + 100 not
-- listed amount"). Any amount at or above the minimum is accepted, as before.
create or replace function public.place_bid(p_auction_id text, p_bid_amount numeric)
 returns setof auction_listings
 language sql
 security definer
 set search_path to 'public'
as $function$
  with updated as (
    update auction_listings
    set current_highest_bid = p_bid_amount, current_highest_bidder = public.app_uid(), bid_count = coalesce(bid_count,0) + 1
    where id = p_auction_id
      and status = 'active'
      and end_time > now()
      and public.app_uid() is not null
      and not exists (select 1 from businesses b where b.id = auction_listings.business_id and b.owner_id = public.app_uid())
      and p_bid_amount >= coalesce(current_highest_bid, starting_price) + coalesce(bid_increment, 0)
    returning *
  ),
  ins as (
    insert into auction_bids (id, auction_id, bidder_id, bid_amount)
    select 'bid_' || replace(gen_random_uuid()::text, '-', ''), p_auction_id, public.app_uid(), p_bid_amount
    from updated
    returning 1
  )
  select * from updated;
$function$;
