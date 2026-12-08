-- Every auction has an end time the seller picks, 6 hours to 10 days away
-- (2026-12-08, the owner's ask: "Every auction must set an ending time ...
-- minimum 6 hours and maximum 10 days"). The app asks for the end date and
-- time (Add item: "Auction ends"; Upload a list: auction_ends).
--
-- * auction_listings_time_guard: a new auction from the app starts now and
--   must end 6 hours to 10 days from now (a few minutes of slack for the
--   time between the form and the save), else 'auction_length'.
-- * admin_approve_items: the seller's end time is kept when it is still at
--   least 6 hours away at approval; otherwise the auction runs for the length
--   the seller chose (at least 6 hours, at most 10 days) from the approval.

create or replace function public.auction_listings_time_guard()
returns trigger
language plpgsql
set search_path to 'public'
as $$
begin
  if current_user not in ('anon', 'authenticated') then return NEW; end if;
  NEW.start_time := now();
  if NEW.end_time is null
     or NEW.end_time < now() + interval '6 hours' - interval '15 minutes'
     or NEW.end_time > now() + interval '10 days' + interval '15 minutes' then
    raise exception 'auction_length' using errcode = 'P0001';
  end if;
  return NEW;
end $$;
drop trigger if exists auction_listings_time_guard on public.auction_listings;
create trigger auction_listings_time_guard before insert on public.auction_listings
  for each row execute function public.auction_listings_time_guard();

create or replace function public.admin_approve_items(p_ids text[])
 returns setof items
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  -- The seller's end time stands if it is still 6+ hours away; otherwise the
  -- auction gets the length the seller chose, counted from now (6 h to 10 days).
  update auction_listings a set
    end_time = case when a.end_time >= now() + interval '6 hours' then least(a.end_time, now() + interval '10 days')
                    else now() + least(greatest(a.end_time - a.start_time, interval '6 hours'), interval '10 days') end,
    start_time = now()
   where a.item_id = any(p_ids) and a.status = 'active' and coalesce(a.bid_count,0) = 0
     and exists (select 1 from items i where i.id = a.item_id and i.approval_status <> 'approved');
  return query update items set approval_status = 'approved', approval_note = null where id = any(p_ids) returning *;
end; $function$;
