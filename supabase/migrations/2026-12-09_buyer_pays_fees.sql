-- Buyer pays the fees (2026-12-09, the owner's ask: "Make the buyer pay the fees").
-- On Buy now and rental orders the buyer pays a service fee on top of the
-- price that covers Maarukeytu's fee (app_fee_rate()) and, when paying by
-- Swipe, Swipe's own 1% charge, so the store keeps the full price
-- (items + delivery). Auction wins are unchanged: the seller still pays 5%.
-- While app_fee_rate() is 0 and Swipe is off (both switched off 2026-12-05)
-- the service fee is 0. To bring the 1% back, return 0.01 from app_fee_rate()
-- and set APP_FEE_ON in index.html.

alter table public.orders add column if not exists service_fee numeric not null default 0;

-- Maarukeytu's fee on Buy now and rental orders (keep in sync with PLATFORM_FEE_RATE).
create or replace function public.app_fee_rate()
returns numeric language sql immutable as $$ select 0::numeric $$;

-- The service fee a buyer pays on top of p_base (items + delivery): the app
-- fee, plus Swipe's 1% grossed up so the store still keeps p_base after Swipe
-- takes its share. Same sum as serviceFeeFor() in index.html.
create or replace function public.order_service_fee(p_base numeric, p_method text)
returns numeric language sql immutable set search_path = public as $$
  select case when coalesce(p_base, 0) <= 0 then 0 else
    round(p_base * public.app_fee_rate(), 2)
    + case when p_method = 'swipe'
           then round((p_base + round(p_base * public.app_fee_rate(), 2)) * 0.01 / 0.99, 2) else 0 end
  end;
$$;

create or replace function public.platform_fee_rate(p_order_id text)
 returns numeric language sql stable security definer set search_path to 'public' as $$
  select case when exists (select 1 from auction_listings al where al.order_id = p_order_id) then 0.05
              else public.app_fee_rate() end;
$$;

-- When an order function rewrites the total (a store-set delivery charge, a
-- discount) it writes items + delivery; this adds the service fee back on the
-- new amount. Also when the payment method changes. Auction orders are left alone.
create or replace function public.orders_service_fee_sync()
returns trigger language plpgsql set search_path = public as $$
declare v_base numeric; v_fee numeric;
begin
  if exists (select 1 from auction_listings al where al.order_id = NEW.id) then return NEW; end if;
  if NEW.total is distinct from OLD.total then
    v_base := coalesce(NEW.total, 0);
  elsif NEW.payment_method is distinct from OLD.payment_method then
    v_base := coalesce(OLD.total, 0) - coalesce(OLD.service_fee, 0);
  else
    return NEW;
  end if;
  v_fee := public.order_service_fee(v_base, NEW.payment_method);
  NEW.service_fee := v_fee;
  NEW.total := v_base + v_fee;
  return NEW;
end $$;
drop trigger if exists orders_service_fee_sync on public.orders;
create trigger orders_service_fee_sync before update of total, payment_method on public.orders
  for each row execute function public.orders_service_fee_sync();

-- Orders are checked against the live listing, now including the service fee.
CREATE OR REPLACE FUNCTION public.orders_price_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
declare
  ln jsonb; it record; v_expected numeric; v_qty numeric; v_sum numeric := 0; v_extra_max numeric := 0;
  v_rate numeric; v_rent numeric; v_dep numeric; v_base numeric;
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
    v_base := NEW.items_total + coalesce(NEW.extra_delivery_fee, 0);
    if abs(coalesce(NEW.service_fee, 0) - public.order_service_fee(v_base, NEW.payment_method)) > 0.02
       or abs(coalesce(NEW.total, 0) - (v_base + coalesce(NEW.service_fee, 0))) > 0.05 then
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
      -- a sale with an end time counts only until then
      v_expected := case when coalesce(it.discount_percent, 0) > 0 and (it.discount_until is null or it.discount_until > now())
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
     or abs(coalesce(NEW.service_fee, 0) - public.order_service_fee(v_sum + coalesce(NEW.delivery_fee, 0) + coalesce(NEW.extra_delivery_fee, 0), NEW.payment_method)) > 0.02
     or abs(coalesce(NEW.total, 0) - (v_sum + coalesce(NEW.delivery_fee, 0) + coalesce(NEW.extra_delivery_fee, 0) + coalesce(NEW.service_fee, 0))) > 0.02 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;
  return NEW;
end $function$;

-- The fee is worked out on what the store keeps (total minus the service fee).
CREATE OR REPLACE FUNCTION public.approve_order_payment(p_order_id text)
 RETURNS SETOF orders
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  update orders o
  set payment_status = 'paid', payment_review = 'approved', payment_problem_reason = null,
      paid_at = coalesce(o.paid_at, now()),
      swipe_fee = 0,
      platform_fee = case when o.platform_fee_due is null
                          then round(greatest(coalesce(o.total,0) - coalesce(o.service_fee,0), 0) * public.platform_fee_rate(o.id), 2) else o.platform_fee end,
      platform_fee_due = case when o.platform_fee_due is null
                              then round(greatest(coalesce(o.total,0) - coalesce(o.service_fee,0), 0) * public.platform_fee_rate(o.id), 2) else o.platform_fee_due end
  where o.id = p_order_id
    and o.payment_method in ('transfer', 'cash_on_pickup')
    and o.payment_status in ('slip_uploaded', 'pending_transfer', 'pending_cash')
    and o.status is distinct from 'declined' and o.status is distinct from 'cancelled'
    and exists (select 1 from businesses b where b.id = o.business_id and b.owner_id = public.app_uid())
  returning o.*;
$function$;

-- Bills show sales without the buyer's service fee.
CREATE OR REPLACE FUNCTION public.issue_store_bills_job()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_cut timestamptz := (date_trunc('month', now() at time zone 'Indian/Maldives')) at time zone 'Indian/Maldives';
  v_start date := ((date_trunc('month', now() at time zone 'Indian/Maldives')) - interval '1 month')::date;
  v_end date := ((date_trunc('month', now() at time zone 'Indian/Maldives')) - interval '1 day')::date;
  v_due date := (date_trunc('month', now() at time zone 'Indian/Maldives'))::date + 9;
  r record; v_id text; n int := 0;
begin
  for r in
    select o.business_id, array_agg(o.id order by o.id) ids, count(*) cnt,
           round(sum(coalesce(o.total,0) - coalesce(o.service_fee,0)), 2) sales, round(sum(o.platform_fee_due), 2) fees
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
