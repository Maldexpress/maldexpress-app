-- Order, payment and auction safety (2026-12-05, from the owner's "check for
-- any errors in ordering, payment taking, confirmation, cancelling and
-- billing" audit). Every hole below was reproduced on the live database in a
-- rolled-back transaction before this fix.
--
-- 1. Orders could be edited directly by their customer or store: a customer
--    could mark their own order paid or change its total, and a store could
--    wipe its Maarukeytu fee (platform_fee_due / fee_settled_at). The old
--    column lock (only delivery_person_id / delivery_person_name updatable)
--    had been lost. Direct updates are now limited to the columns the app
--    really writes itself: the receiver's name / phone / address (customer,
--    before a rider or handover) and a rider claiming an open job.
--    Everything else goes through the SECURITY DEFINER functions as before.
-- 2. Prices were never checked on the server: a customer could place an order
--    at any price. New orders are now checked against the live listing
--    (price after discount, or the buyer's own accepted offer, used once;
--    rental rate x days + deposit), stock, and the order's own sums.
-- 3. Buy now stock never went down when something sold. It now goes down
--    once, when an order is first paid or handed over (orders.stock_taken_at).
-- 4. approve_order_payment had no status check: a store could "confirm
--    payment" on a cancelled / declined order (and get billed a fee for it)
--    or on a Swipe order. It now only confirms transfer / cash orders that
--    are waiting for payment and not cancelled.
-- 5. Auctions: any signed-in user could edit any live auction (end it early,
--    make themselves the top bidder), and the winner's order was created by
--    their own browser with any price. Bids already go through place_bid();
--    closing and settling now go through close_auction() and
--    settle_auction_win(), which builds the order from the winning bid.
--    Direct updates to auction_listings are closed.
-- 6. complete_auction_order never added the delivery fee to the total (with
--    delivery on); now total = bid + delivery fee + extra fee. Pickup: 0.
-- 7. Small ones: the encrypted submit_transfer_slip accepted a slip on a
--    declined order; apply_order_discount worked on declined orders; monthly
--    bills could include a declined order; a store could decline an auction
--    win paid by Swipe (it couldn't for transfer); declining a rental never
--    gave its unit back.

-- ---------------------------------------------------------------- 1. column lock
revoke update on public.orders from anon, authenticated;
grant update (receiver_name, receiver_phone, receiver_address, delivery_person_id, delivery_person_name)
  on public.orders to anon, authenticated;

-- Security invoker on purpose: current_user is the caller for a direct API
-- update, and the function owner inside the SECURITY DEFINER order functions.
create or replace function public.orders_direct_edit_guard()
 returns trigger
 language plpgsql
 set search_path to 'public'
as $function$
begin
  if current_user not in ('anon', 'authenticated') then return NEW; end if;
  if NEW.delivery_person_id is distinct from OLD.delivery_person_id then
    if OLD.delivery_person_id is not null
       or not exists (select 1 from delivery_persons d where d.id = NEW.delivery_person_id and d.user_id = public.app_uid()) then
      raise exception 'not_allowed' using errcode = 'P0001';
    end if;
  end if;
  if (NEW.receiver_name, NEW.receiver_phone, NEW.receiver_address)
     is distinct from (OLD.receiver_name, OLD.receiver_phone, OLD.receiver_address) then
    if OLD.customer_id is distinct from public.app_uid()
       or OLD.delivery_person_id is not null
       or OLD.status in ('out_for_delivery', 'delivered', 'declined', 'cancelled') then
      raise exception 'not_allowed' using errcode = 'P0001';
    end if;
  end if;
  return NEW;
end $function$;

drop trigger if exists orders_direct_edit_guard on public.orders;
create trigger orders_direct_edit_guard before update on public.orders
  for each row execute function public.orders_direct_edit_guard();

-- ---------------------------------------------------------------- 2. price check
create or replace function public.orders_price_guard()
 returns trigger
 language plpgsql
 set search_path to 'public'
as $function$
declare
  ln jsonb; it record; v_expected numeric; v_qty numeric; v_sum numeric := 0; v_extra_max numeric := 0;
  v_rate numeric; v_rent numeric; v_dep numeric;
begin
  if current_user not in ('anon', 'authenticated') then return NEW; end if;

  if NEW.payment_status = 'awaiting_completion' then
    raise exception 'use_settle_auction_win' using errcode = 'P0001';   -- auction orders come from settle_auction_win()
  end if;
  if coalesce(NEW.discount_amount, 0) <> 0 or coalesce(NEW.delivery_fee, 0) < 0 or coalesce(NEW.extra_delivery_fee, 0) < 0 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;

  if NEW.rental_item_id is not null then
    select i.* into it from items i where i.id = NEW.rental_item_id;
    if not found or it.business_id is distinct from NEW.business_id or it.listing_type <> 'rental'
       or it.approval_status <> 'approved' or coalesce(it.paused, false) or it.held_at is not null then
      raise exception 'item_unavailable' using errcode = 'P0001';
    end if;
    if coalesce(NEW.rental_days, 0) < 1 then raise exception 'order_total_mismatch' using errcode = 'P0001'; end if;
    v_rate := case when it.rental_rate_period = 'month' then it.price / 30 else it.price end;
    v_rent := v_rate * NEW.rental_days;
    v_dep := coalesce(it.rental_deposit, 0);
    if NEW.rental_fee_timing = 'on_return' and v_dep > 0 then
      v_expected := v_dep;
      if abs(coalesce(NEW.rental_fee_amount, 0) - v_rent) > 0.05 then raise exception 'price_changed' using errcode = 'P0001'; end if;
    else
      v_expected := v_rent + v_dep;
    end if;
    if abs(coalesce(NEW.items_total, 0) - v_expected) > 0.05 then raise exception 'price_changed' using errcode = 'P0001'; end if;
    if coalesce(NEW.extra_delivery_fee, 0) > coalesce(it.extra_delivery_fee, 0) + 0.01 then
      raise exception 'order_total_mismatch' using errcode = 'P0001';
    end if;
    if abs(coalesce(NEW.total, 0) - (NEW.items_total + coalesce(NEW.extra_delivery_fee, 0))) > 0.05 then
      raise exception 'order_total_mismatch' using errcode = 'P0001';
    end if;
    return NEW;
  end if;

  -- Buy now: every line against the live listing.
  if jsonb_typeof(NEW.items) <> 'array' or jsonb_array_length(NEW.items) = 0 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;
  for ln in select * from jsonb_array_elements(NEW.items) loop
    select i.* into it from items i where i.id = ln->>'itemId';
    if not found or it.business_id is distinct from NEW.business_id or coalesce(it.listing_type, 'buy_now') <> 'buy_now'
       or it.approval_status <> 'approved' or coalesce(it.paused, false) or it.held_at is not null then
      raise exception 'item_unavailable' using errcode = 'P0001';
    end if;
    v_qty := (ln->>'qty')::numeric;
    if v_qty is null or v_qty < 1 or v_qty <> trunc(v_qty) then raise exception 'order_total_mismatch' using errcode = 'P0001'; end if;
    if v_qty > coalesce(it.stock, 0) then raise exception 'out_of_stock' using errcode = 'P0001'; end if;
    v_expected := null;
    if ln ? 'offerId' then
      select c.offer_amount into v_expected from item_comments c
       where c.id = ln->>'offerId' and c.item_id = it.id and c.kind = 'offer'
         and c.offer_status = 'accepted' and c.author_id = NEW.customer_id;
      if v_expected is null or v_qty <> 1
         or exists (select 1 from orders o where o.status not in ('declined', 'cancelled')
                    and o.items @> jsonb_build_array(jsonb_build_object('offerId', ln->>'offerId'))) then
        raise exception 'offer_unavailable' using errcode = 'P0001';
      end if;
    else
      v_expected := case when coalesce(it.discount_percent, 0) > 0
                         then round(it.price * (1 - it.discount_percent / 100.0), 2) else it.price end;
    end if;
    if abs(coalesce((ln->>'price')::numeric, -1) - v_expected) > 0.01 then
      raise exception 'price_changed' using errcode = 'P0001';
    end if;
    v_sum := v_sum + (ln->>'price')::numeric * v_qty;
    v_extra_max := v_extra_max + coalesce(it.extra_delivery_fee, 0);
  end loop;
  if abs(coalesce(NEW.items_total, 0) - v_sum) > 0.01
     or coalesce(NEW.delivery_fee, 0) not in (0, 15, 20, 25)
     or coalesce(NEW.extra_delivery_fee, 0) > v_extra_max + 0.01
     or abs(coalesce(NEW.total, 0) - (v_sum + coalesce(NEW.delivery_fee, 0) + coalesce(NEW.extra_delivery_fee, 0))) > 0.01 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;
  return NEW;
end $function$;

drop trigger if exists orders_price_guard on public.orders;
create trigger orders_price_guard before insert on public.orders
  for each row execute function public.orders_price_guard();

-- ---------------------------------------------------------------- 3. stock
alter table public.orders add column if not exists stock_taken_at timestamptz;
-- Orders already paid or handed over before this change: don't take stock again.
update public.orders set stock_taken_at = coalesce(paid_at, created_at)
 where stock_taken_at is null and (payment_status in ('paid', 'settled') or status = 'delivered');

create or replace function public.orders_take_stock()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare ln jsonb;
begin
  if NEW.stock_taken_at is not null or NEW.rental_item_id is not null
     or NEW.status in ('declined', 'cancelled')
     or not (NEW.payment_status in ('paid', 'settled') or NEW.status = 'delivered')
     or exists (select 1 from auction_listings a where a.order_id = NEW.id) then
    return NEW;
  end if;
  for ln in select * from jsonb_array_elements(coalesce(NEW.items, '[]'::jsonb)) loop
    update items set stock = greatest(0, coalesce(stock, 0) - coalesce((ln->>'qty')::int, 0))
     where id = ln->>'itemId' and business_id = NEW.business_id;
  end loop;
  NEW.stock_taken_at := now();
  return NEW;
end $function$;

drop trigger if exists orders_take_stock on public.orders;
create trigger orders_take_stock before update on public.orders
  for each row execute function public.orders_take_stock();

-- ---------------------------------------------------------------- 4. confirming payment
create or replace function public.approve_order_payment(p_order_id text)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders o
  set payment_status = 'paid', payment_review = 'approved', payment_problem_reason = null,
      paid_at = coalesce(o.paid_at, now()),
      swipe_fee = 0,
      platform_fee = case when o.platform_fee_due is null
                          then round(greatest(coalesce(o.total,0), 0) * public.platform_fee_rate(o.id), 2) else o.platform_fee end,
      platform_fee_due = case when o.platform_fee_due is null
                              then round(greatest(coalesce(o.total,0), 0) * public.platform_fee_rate(o.id), 2) else o.platform_fee_due end
  where o.id = p_order_id
    and o.payment_method in ('transfer', 'cash_on_pickup')
    and o.payment_status in ('slip_uploaded', 'pending_transfer', 'pending_cash')
    and o.status is distinct from 'declined' and o.status is distinct from 'cancelled'
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
  returning o.*;
$function$;

-- ---------------------------------------------------------------- 5. auctions
drop policy if exists "signed-in update auction" on public.auction_listings;
revoke update on public.auction_listings from anon, authenticated;

create or replace function public.close_auction(p_auction_id text)
 returns setof auction_listings
 language sql
 security definer
 set search_path to 'public'
as $function$
  update auction_listings set status = 'ended'
   where id = p_auction_id and status = 'active' and end_time <= now()
  returning *;
$function$;
grant execute on function public.close_auction(text) to anon, authenticated;

create or replace function public.settle_auction_win(p_auction_id text, p_order_id text, p_customer_name text default null, p_customer_email text default null)
 returns setof orders
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare a auction_listings%rowtype; it items%rowtype; b businesses%rowtype;
begin
  if public.app_uid() is null or p_order_id !~ '^ord_[A-Za-z0-9_]{3,40}$' then return; end if;
  select * into a from auction_listings where id = p_auction_id for update;
  if not found or a.order_id is not null or a.current_highest_bidder is distinct from public.app_uid()
     or a.current_highest_bid is null
     or not (a.status = 'ended' or (a.status = 'active' and a.end_time <= now())) then
    return;
  end if;
  select * into it from items where id = a.item_id;
  select * into b from businesses where id = a.business_id;
  if b.id is null then return; end if;
  insert into orders (id, business_id, business_name, customer_id, customer_email, customer_name, customer_phone,
                      items, items_total, delivery_fee, extra_delivery_fee, total, zone,
                      delivery_type, delivery_partner_payout, delivery_target_type,
                      payment_method, payment_status, status, created_at)
  values (p_order_id, b.id, b.name, public.app_uid(), p_customer_email, coalesce(nullif(p_customer_name, ''), 'Customer'), '',
          jsonb_build_array(jsonb_build_object('itemId', a.item_id, 'name', coalesce(it.name, 'Auction item'), 'price', a.current_highest_bid, 'qty', 1)),
          a.current_highest_bid, 0, coalesce(it.extra_delivery_fee, 0), a.current_highest_bid, null,
          case when coalesce(it.free_delivery, true) then 'free' else 'zone' end, null, 'person',
          null, 'awaiting_completion', 'placed', now());
  update auction_listings set status = 'settled', order_id = p_order_id where id = a.id;
  return query select * from orders where id = p_order_id;
end $function$;
revoke all on function public.settle_auction_win(text, text, text, text) from public;
grant execute on function public.settle_auction_win(text, text, text, text) to anon, authenticated;

-- ---------------------------------------------------------------- 6. auction completion total
create or replace function public.complete_auction_order(p_order_id text, p_delivery_zone text, p_payment_method text, p_delivery_target_type text default 'person'::text, p_shipping_enc text default null::text, p_shipping_iv text default null::text, p_shipping_keys jsonb default null::jsonb)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  update orders set
    zone = case when p_delivery_target_type = 'pickup' then null else p_delivery_zone end,
    delivery_fee = case when p_delivery_target_type = 'pickup' or delivery_type = 'free' then 0
                        else case p_delivery_zone when 'hulhumale1' then 20 when 'hulhumale2' then 25 else 15 end end,
    extra_delivery_fee = case when p_delivery_target_type = 'pickup' then 0 else coalesce(extra_delivery_fee, 0) end,
    total = coalesce(items_total, 0)
            + case when p_delivery_target_type = 'pickup' then 0
                   else (case when delivery_type = 'free' then 0
                              else case p_delivery_zone when 'hulhumale1' then 20 when 'hulhumale2' then 25 else 15 end end)
                        + coalesce(extra_delivery_fee, 0) end,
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

-- ---------------------------------------------------------------- 7. small ones
create or replace function public.submit_transfer_slip(p_order_id text, p_slip_enc text, p_slip_iv text, p_slip_keys jsonb, p_amount numeric, p_account text)
 returns setof orders
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_total numeric; v_acct text;
begin
  select o.total, b.account_number into v_total, v_acct
    from orders o join businesses b on b.id = o.business_id
   where o.id = p_order_id and o.customer_id = public.app_uid();
  if v_total is null then return; end if;
  if abs(coalesce(p_amount,-1) - v_total) > 0.01 then raise exception 'slip_amount_mismatch' using errcode = 'P0001'; end if;
  if regexp_replace(coalesce(p_account,''), '\s', '', 'g') is distinct from regexp_replace(coalesce(v_acct,''), '\s', '', 'g') then
    raise exception 'slip_account_mismatch' using errcode = 'P0001';
  end if;
  return query
    update orders o set
      payment_status = 'slip_uploaded', payment_method = 'transfer',
      payment_review = case when o.payment_review = 'problem' then 'resubmitted' else o.payment_review end,
      slip_url = null, slip_enc = p_slip_enc, slip_iv = p_slip_iv, slip_keys = p_slip_keys
    where o.id = p_order_id and o.customer_id = public.app_uid()
      and o.status not in ('declined', 'cancelled')
      and (o.payment_status in ('pending_transfer','pending_cash') or (o.payment_status = 'slip_uploaded' and o.payment_review = 'problem'))
    returning o.*;
end $function$;

create or replace function public.apply_order_discount(p_order_id text, p_discount numeric)
 returns setof orders
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_capped numeric;
begin
  select greatest(0, least(coalesce(p_discount,0), coalesce(o.items_total,0))) into v_capped from orders o where o.id = p_order_id;
  return query
    update orders o set
      discount_amount = v_capped,
      total = greatest(0, coalesce(o.items_total,0) - v_capped) + coalesce(o.delivery_fee,0) + coalesce(o.extra_delivery_fee,0)
    where o.id = p_order_id
      and o.rental_item_id is null
      and o.status not in ('declined', 'cancelled')
      and o.payment_status in ('pending_transfer','pending_cash')
      and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
    returning o.*;
end $function$;

-- Declining gives a rental's unit back (it was taken when the order was placed).
create or replace function public.decline_order_request(p_order_id text)
 returns setof orders
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare r orders%rowtype;
begin
  update orders o set status = 'declined'
  where o.id = p_order_id
    and o.status is distinct from 'declined' and o.status is distinct from 'delivered'
    and not exists (select 1 from auction_listings a where a.order_id = o.id)
    and (
      (o.payment_method = 'swipe' and o.payment_status in ('awaiting_approval','awaiting_swipe'))
      or (o.payment_method = 'transfer' and o.payment_status in ('awaiting_approval','pending_transfer') and o.rental_item_id is null)
    )
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
  returning o.* into r;
  if r.id is null then return; end if;
  if r.rental_item_id is not null then update items set stock = stock + 1 where id = r.rental_item_id; end if;
  return next r;
end $function$;

create or replace function public.decline_swipe_order(p_order_id text)
 returns setof orders
 language sql
 security definer
 set search_path to 'public'
as $function$
  select * from public.decline_order_request(p_order_id) where payment_method = 'swipe';
$function$;

create or replace function public.issue_store_bills_job()
 returns integer
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_cut timestamptz := (date_trunc('month', now() at time zone 'Indian/Maldives')) at time zone 'Indian/Maldives';
  v_start date := ((date_trunc('month', now() at time zone 'Indian/Maldives')) - interval '1 month')::date;
  v_end date := ((date_trunc('month', now() at time zone 'Indian/Maldives')) - interval '1 day')::date;
  v_due date := (date_trunc('month', now() at time zone 'Indian/Maldives'))::date + 9;
  r record; v_id text; n int := 0;
begin
  for r in
    select o.business_id, array_agg(o.id order by o.id) ids, count(*) cnt,
           round(sum(coalesce(o.total,0)), 2) sales, round(sum(o.platform_fee_due), 2) fees
    from orders o
    where o.platform_fee_due > 0 and o.fee_settled_at is null and o.bill_id is null
      and o.status not in ('declined', 'cancelled')
      and coalesce(o.paid_at, o.created_at) < v_cut
    group by o.business_id
  loop
    v_id := 'bill_' || r.business_id || '_' || to_char(v_start, 'YYYYMM');
    insert into store_bills (id, number, business_id, period_start, period_end, order_ids, order_count, sales_total, fee_total, due_date)
    values (v_id, 'MX-' || to_char(v_start, 'YYMM') || '-' || upper(right(r.business_id, 5)), r.business_id, v_start, v_end,
            r.ids, r.cnt, r.sales, r.fees, v_due)
    on conflict (business_id, period_start) do nothing;
    if found then
      update orders set bill_id = v_id where id = any(r.ids);
      n := n + 1;
    end if;
  end loop;
  return n;
end $function$;
