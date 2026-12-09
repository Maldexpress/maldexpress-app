-- Auction winners must pay in time (2026-12-09, the owner's ask).
--
-- The seller picks how long the winner has to pay (12 / 24 / 48 / 72 hours,
-- pay_hours, default 48). The clock starts when the auction ends, or when the
-- item is offered to the next bidder. If the winner hasn't paid by then (no
-- slip sent, not paid, not handed over), the seller may:
--   * offer it to the next bidder at that bidder's own highest bid
--     (auction_lapse_winner(id, 'next')), who can buy it or say no
--     (auction_decline_offer(id)); or
--   * put it up for auction again (auction_lapse_winner(id, 'relist', end)).
-- A winner who didn't pay is recorded in auction_nonpayments; after 2 in 30
-- days they can't bid for 30 days from the last one (trigger
-- auction_bid_block_guard, error bid_blocked). Saying no to a next-bidder
-- offer is not counted.

alter table public.auction_listings add column if not exists pay_hours int not null default 48;
alter table public.auction_listings drop constraint if exists auction_listings_pay_hours_check;
alter table public.auction_listings add constraint auction_listings_pay_hours_check check (pay_hours in (12, 24, 48, 72));
alter table public.auction_listings add column if not exists offer_round int not null default 0;          -- 0 = the winner, 1+ = next bidders
alter table public.auction_listings add column if not exists offer_started_at timestamptz;                 -- null = end_time
alter table public.auction_listings add column if not exists passed_bidders text[] not null default '{}';  -- didn't pay / said no

create table if not exists public.auction_nonpayments (
  id bigserial primary key,
  user_id text not null,
  auction_id text,
  amount numeric,
  created_at timestamptz not null default now()
);
alter table public.auction_nonpayments enable row level security;
drop policy if exists "own nonpayments" on public.auction_nonpayments;
create policy "own nonpayments" on public.auction_nonpayments for select
  using (user_id = public.app_uid() or public.is_admin());
create index if not exists auction_nonpayments_user on public.auction_nonpayments (user_id, created_at);

-- When the current buyer must have paid by.
create or replace function public.auction_pay_deadline(a public.auction_listings)
 returns timestamptz language sql stable
as $$ select coalesce(a.offer_started_at, a.end_time) + make_interval(hours => coalesce(a.pay_hours, 48)) $$;

-- Has the current buyer done their part (paid, slip sent, or handed over)?
create or replace function public.auction_buyer_paid(a public.auction_listings)
 returns boolean language sql stable security definer set search_path to 'public'
as $$
  select a.order_id is not null and exists (
    select 1 from orders o where o.id = a.order_id
      and (o.payment_status in ('paid', 'settled', 'slip_uploaded') or o.status = 'delivered'));
$$;

-- The best bid from someone who hasn't had their turn yet, in this round of bidding.
create or replace function public.auction_next_bidder(p_auction_id text)
 returns table (bidder_id text, amount numeric)
 language sql stable security definer set search_path to 'public'
as $$
  select b.bidder_id, max(b.bid_amount) as amount
    from auction_bids b join auction_listings a on a.id = b.auction_id
   where b.auction_id = p_auction_id
     and b.created_at >= a.start_time
     and b.bidder_id is distinct from a.current_highest_bidder
     and not (b.bidder_id = any (a.passed_bidders))
   group by b.bidder_id
   order by 2 desc, min(b.created_at)
   limit 1;
$$;
grant execute on function public.auction_next_bidder(text) to anon, authenticated;

-- Until when the signed-in person can't bid (null = they can).
create or replace function public.bid_blocked_until(p_user text)
 returns timestamptz language sql stable security definer set search_path to 'public'
as $$
  select case when count(*) >= 2 then max(created_at) + interval '30 days' end
    from auction_nonpayments where user_id = p_user and created_at > now() - interval '30 days';
$$;
create or replace function public.my_bid_block()
 returns timestamptz language sql stable security definer set search_path to 'public'
as $$ select public.bid_blocked_until(public.app_uid()) $$;
grant execute on function public.my_bid_block() to anon, authenticated;
revoke all on function public.bid_blocked_until(text) from public, anon, authenticated;

-- A new bid (bid_count goes up) from a blocked bidder is refused. A trigger,
-- so place_bid() itself stays as it is live.
create or replace function public.auction_bid_block_guard()
 returns trigger language plpgsql set search_path to 'public'
as $$
declare u timestamptz;
begin
  if new.bid_count > coalesce(old.bid_count, 0) and new.current_highest_bidder is not null then
    u := public.bid_blocked_until(new.current_highest_bidder);
    if u is not null and u > now() then
      raise exception 'bid_blocked:%', to_char(u at time zone 'Indian/Maldives', 'YYYY-MM-DD') using errcode = 'P0001';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists auction_bid_block_guard on public.auction_listings;
create trigger auction_bid_block_guard before update on public.auction_listings
  for each row execute function public.auction_bid_block_guard();

-- The seller acts on an unpaid win: 'next' offers it to the next bidder,
-- 'relist' starts a new auction ending at p_end_time (6 hours to 10 days).
create or replace function public.auction_lapse_winner(p_auction_id text, p_action text, p_end_time timestamptz default null)
 returns setof public.auction_listings
 language plpgsql security definer set search_path to 'public'
as $$
declare a auction_listings%rowtype; nb record; was_said_no boolean;
begin
  select * into a from auction_listings where id = p_auction_id for update;
  if not found then raise exception 'auction_not_found' using errcode = 'P0001'; end if;
  if not exists (select 1 from businesses b where b.id = a.business_id and b.owner_id = public.app_uid()) then
    raise exception 'not_your_auction' using errcode = 'P0001';
  end if;
  if a.status = 'active' then raise exception 'auction_running' using errcode = 'P0001'; end if;
  -- the next bidder said no: nothing is owed, the seller can move on at once
  was_said_no := a.current_highest_bidder is null and a.offer_round > 0;
  if not was_said_no then
    if a.current_highest_bidder is null and p_action = 'next' then raise exception 'no_next_bidder' using errcode = 'P0001'; end if;
    if a.current_highest_bidder is not null then
      if public.auction_buyer_paid(a) then raise exception 'buyer_paid' using errcode = 'P0001'; end if;
      if now() < public.auction_pay_deadline(a) then raise exception 'pay_time_not_over' using errcode = 'P0001'; end if;
    end if;
  end if;
  if p_action not in ('next', 'relist') then raise exception 'bad_action' using errcode = 'P0001'; end if;
  if p_action = 'relist' and (p_end_time is null or p_end_time < now() + interval '6 hours' - interval '15 minutes'
                              or p_end_time > now() + interval '10 days' + interval '15 minutes') then
    raise exception 'auction_length' using errcode = 'P0001';
  end if;

  -- end the unpaid buyer's turn
  if a.order_id is not null then
    update orders set status = 'declined', expired_at = now()
     where id = a.order_id and status <> 'declined';
  end if;
  if a.current_highest_bidder is not null then
    insert into auction_nonpayments (user_id, auction_id, amount) values (a.current_highest_bidder, a.id, a.current_highest_bid);
    a.passed_bidders := a.passed_bidders || a.current_highest_bidder;
  end if;

  if p_action = 'next' then
    select * into nb from (
      select b.bidder_id, max(b.bid_amount) as amount, min(b.created_at) as first_at
        from auction_bids b
       where b.auction_id = a.id and b.created_at >= a.start_time
         and not (b.bidder_id = any (a.passed_bidders))
       group by b.bidder_id) t
     order by amount desc, first_at limit 1;
    if nb.bidder_id is null then raise exception 'no_next_bidder' using errcode = 'P0001'; end if;
    update auction_listings
       set status = 'ended', order_id = null, current_highest_bidder = nb.bidder_id, current_highest_bid = nb.amount,
           offer_round = a.offer_round + 1, offer_started_at = now(), passed_bidders = a.passed_bidders
     where id = a.id;
  else
    update auction_listings
       set status = 'active', order_id = null, start_time = now(), end_time = p_end_time,
           current_highest_bid = null, current_highest_bidder = null, bid_count = 0,
           offer_round = 0, offer_started_at = null, passed_bidders = '{}'
     where id = a.id;
  end if;
  return query select * from auction_listings where id = a.id;
end $$;
revoke all on function public.auction_lapse_winner(text, text, timestamptz) from public;
grant execute on function public.auction_lapse_winner(text, text, timestamptz) to anon, authenticated;

-- The next bidder says no thanks (no penalty). The seller then offers it on or relists.
create or replace function public.auction_decline_offer(p_auction_id text)
 returns setof public.auction_listings
 language plpgsql security definer set search_path to 'public'
as $$
declare a auction_listings%rowtype;
begin
  select * into a from auction_listings where id = p_auction_id for update;
  if not found or a.offer_round = 0 or a.status = 'active' or a.current_highest_bidder is distinct from public.app_uid() then return; end if;
  if public.auction_buyer_paid(a) then return; end if;
  if a.order_id is not null then
    update orders set status = 'declined', cancelled_at = now() where id = a.order_id and status <> 'declined';
  end if;
  update auction_listings
     set status = 'ended', order_id = null, current_highest_bidder = null,
         passed_bidders = a.passed_bidders || public.app_uid()
   where id = a.id;
  return query select * from auction_listings where id = a.id;
end $$;
revoke all on function public.auction_decline_offer(text) from public;
grant execute on function public.auction_decline_offer(text) to anon, authenticated;
