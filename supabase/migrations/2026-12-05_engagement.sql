-- Buy again / Recently viewed, deal timers, following stores and review photos
-- (2026-12-05, the owner's ask after comparing with the AliExpress and Amazon
-- apps: "Make 1 2 3 5").
--
-- 1. item_views: each signed-in person's recently viewed items (own rows only;
--    the newest 60 per person are kept). Buy again needs nothing new: it is
--    worked out from the person's own orders.
-- 2. items.discount_until: a sale can have an end time. After it the discount
--    no longer counts, here (orders_price_guard) and in the app.
-- 3. store_follows: people follow stores (own rows only); store_follower_counts()
--    gives totals without showing who follows whom.
-- 4. item_reviews.photos: up to 3 photos with a review, only ones the reviewer
--    uploaded themselves (their own folder in product-images).

-- ---------- 1. Recently viewed ----------
create table if not exists public.item_views (
  user_id text not null,
  item_id text not null references public.items(id) on delete cascade,
  viewed_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
create index if not exists item_views_user_idx on public.item_views (user_id, viewed_at desc);
alter table public.item_views enable row level security;
drop policy if exists "views own read" on public.item_views;
create policy "views own read" on public.item_views for select using (user_id = public.app_uid());
drop policy if exists "views own insert" on public.item_views;
create policy "views own insert" on public.item_views for insert with check (public.app_uid() is not null and user_id = public.app_uid());
drop policy if exists "views own update" on public.item_views;
create policy "views own update" on public.item_views for update using (user_id = public.app_uid()) with check (user_id = public.app_uid());
drop policy if exists "views own delete" on public.item_views;
create policy "views own delete" on public.item_views for delete using (user_id = public.app_uid());
grant select, insert, update, delete on public.item_views to anon, authenticated;

create or replace function public.item_views_trim()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  delete from item_views v where v.user_id = NEW.user_id
    and v.item_id not in (select item_id from item_views where user_id = NEW.user_id order by viewed_at desc limit 60);
  return null;
end $$;
drop trigger if exists item_views_trim on public.item_views;
create trigger item_views_trim after insert on public.item_views
  for each row execute function public.item_views_trim();

-- ---------- 2. Sale end time ----------
alter table public.items add column if not exists discount_until timestamptz;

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
     or abs(coalesce(NEW.total, 0) - (v_sum + coalesce(NEW.delivery_fee, 0) + coalesce(NEW.extra_delivery_fee, 0))) > 0.01 then
    raise exception 'order_total_mismatch' using errcode = 'P0001';
  end if;
  return NEW;
end $function$;

-- ---------- 3. Following stores ----------
create table if not exists public.store_follows (
  user_id text not null,
  business_id text not null references public.businesses(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (user_id, business_id)
);
create index if not exists store_follows_biz_idx on public.store_follows (business_id);
alter table public.store_follows enable row level security;
drop policy if exists "follows own read" on public.store_follows;
create policy "follows own read" on public.store_follows for select using (user_id = public.app_uid());
drop policy if exists "follows own insert" on public.store_follows;
create policy "follows own insert" on public.store_follows for insert with check (public.app_uid() is not null and user_id = public.app_uid());
drop policy if exists "follows own delete" on public.store_follows;
create policy "follows own delete" on public.store_follows for delete using (user_id = public.app_uid());
grant select, insert, delete on public.store_follows to anon, authenticated;

create or replace function public.store_follows_guard()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  NEW.created_at := now();
  if (select count(*) from store_follows where user_id = NEW.user_id) >= 500 then raise exception 'too_many_follows'; end if;
  return NEW;
end $$;
drop trigger if exists store_follows_guard on public.store_follows;
create trigger store_follows_guard before insert on public.store_follows
  for each row execute function public.store_follows_guard();

-- Totals only: who follows whom stays private.
create or replace function public.store_follower_counts()
returns table (business_id text, followers bigint)
language sql
stable
security definer
set search_path to 'public'
as $$ select f.business_id, count(*) from store_follows f group by f.business_id $$;
revoke all on function public.store_follower_counts() from public;
grant execute on function public.store_follower_counts() to anon, authenticated;

-- ---------- 4. Review photos ----------
alter table public.item_reviews add column if not exists photos jsonb;
alter table public.item_reviews drop constraint if exists item_reviews_photos_check;
alter table public.item_reviews add constraint item_reviews_photos_check
  check (photos is null or (jsonb_typeof(photos) = 'array' and jsonb_array_length(photos) <= 3));

create or replace function public.item_review_guard()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare p jsonb;
begin
  if coalesce(auth.role(), '') = 'service_role' then return NEW; end if;
  if TG_OP = 'INSERT' then
    NEW.user_id := public.app_uid();
    if NEW.user_id is null then raise exception 'sign_in_required'; end if;
    if not exists (select 1 from orders o
                   where o.customer_id = NEW.user_id and o.status = 'delivered'
                     and o.items @> jsonb_build_array(jsonb_build_object('itemId', NEW.item_id))) then
      raise exception 'review_needs_purchase';
    end if;
    NEW.created_at := now();
  else
    NEW.user_id := OLD.user_id; NEW.item_id := OLD.item_id; NEW.created_at := OLD.created_at;
  end if;
  -- photos: only ones this reviewer uploaded (their own folder in product-images)
  if NEW.photos is not null then
    if jsonb_typeof(NEW.photos) <> 'array' or jsonb_array_length(NEW.photos) > 3 then raise exception 'review_photos_invalid'; end if;
    for p in select * from jsonb_array_elements(NEW.photos) loop
      if jsonb_typeof(p) <> 'string' or position('/storage/v1/object/public/product-images/' || NEW.user_id || '/' in (p #>> '{}')) = 0 then
        raise exception 'review_photos_invalid';
      end if;
    end loop;
    if jsonb_array_length(NEW.photos) = 0 then NEW.photos := null; end if;
  end if;
  NEW.business_id := (select business_id from items where id = NEW.item_id);
  NEW.updated_at := now();
  return NEW;
end; $function$;
