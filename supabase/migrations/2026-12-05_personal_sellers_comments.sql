-- Personal sellers, item condition, and questions / price offers under items
-- (2026-12-05, the owner's ask).
--
-- 1. Personal sellers: anyone can list a used item (a phone, a bike, fishing
--    gear) without registering a store. They are a businesses row with
--    kind = 'personal', created by the app's short "Sell an item" form, and go
--    through the same item approval, orders, payments, 1% fee and 50-item
--    limit as a store.
-- 2. items.condition: new / like_new / good / fair (optional for stores).
-- 3. item_comments: public questions and price offers under an item. The
--    seller answers questions and accepts or declines offers; an accepted offer
--    lets that buyer buy one at the offered price.

alter table businesses add column if not exists kind text not null default 'store';
alter table businesses drop constraint if exists businesses_kind_check;
alter table businesses add constraint businesses_kind_check check (kind in ('store','personal'));

alter table items add column if not exists condition text;
alter table items drop constraint if exists items_condition_check;
alter table items add constraint items_condition_check check (condition is null or condition in ('new','like_new','good','fair'));

create table if not exists item_comments (
  id text primary key,
  item_id text not null references items(id) on delete cascade,
  business_id text not null references businesses(id) on delete cascade,
  author_id text not null,
  author_name text not null default 'Customer',
  kind text not null check (kind in ('question','offer')),
  body text check (body is null or char_length(body) <= 500),
  offer_amount numeric check (offer_amount is null or offer_amount > 0),
  offer_status text check (offer_status is null or offer_status in ('pending','accepted','declined','withdrawn')),
  reply text check (reply is null or char_length(reply) <= 500),
  replied_at timestamptz,
  decided_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists item_comments_item_idx on item_comments (item_id, created_at desc);
create index if not exists item_comments_biz_idx on item_comments (business_id, created_at desc);
create index if not exists item_comments_author_idx on item_comments (author_id, created_at desc);

alter table item_comments enable row level security;
drop policy if exists "comments read" on item_comments;
create policy "comments read" on item_comments for select using (
  exists (select 1 from items i where i.id = item_comments.item_id and i.approval_status = 'approved' and not i.paused)
  or author_id = public.app_uid()
  or exists (select 1 from businesses b where b.id = item_comments.business_id and b.owner_id = public.app_uid())
  or public.is_admin());
drop policy if exists "comments insert" on item_comments;
create policy "comments insert" on item_comments for insert with check (public.app_uid() is not null and author_id = public.app_uid());
drop policy if exists "comments delete" on item_comments;
create policy "comments delete" on item_comments for delete using (
  (author_id = public.app_uid() and coalesce(offer_status,'') <> 'accepted')
  or exists (select 1 from businesses b where b.id = item_comments.business_id and b.owner_id = public.app_uid())
  or public.is_admin());
-- No update policy: replies and offer decisions go through the functions below.

-- Checks every new comment and fills in what the app must not choose.
create or replace function public.item_comment_guard()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare it record; v_owner text; v_recent int;
begin
  select i.*, b.owner_id into it from items i join businesses b on b.id = i.business_id where i.id = new.item_id;
  if not found or it.approval_status <> 'approved' or it.paused or it.held_at is not null then raise exception 'item_not_listed'; end if;
  v_owner := it.owner_id;
  if new.author_id is distinct from public.app_uid() then raise exception 'not_signed_in'; end if;
  if v_owner = new.author_id then raise exception 'own_item'; end if;
  select count(*) into v_recent from item_comments where author_id = new.author_id and created_at > now() - interval '1 hour';
  if v_recent >= 30 then raise exception 'too_many_comments'; end if;
  new.business_id := it.business_id;
  new.author_name := left(coalesce(nullif(trim(new.author_name), ''), 'Customer'), 60);
  new.reply := null; new.replied_at := null; new.decided_at := null; new.created_at := now();
  new.body := nullif(trim(coalesce(new.body, '')), '');
  if new.kind = 'question' then
    if new.body is null then raise exception 'empty_question'; end if;
    new.offer_amount := null; new.offer_status := null;
  else
    if coalesce(it.listing_type, 'buy_now') <> 'buy_now' then raise exception 'offers_buy_now_only'; end if;
    if new.offer_amount is null or new.offer_amount <= 0 then raise exception 'offer_amount'; end if;
    new.offer_amount := round(new.offer_amount, 2);
    if new.offer_amount >= it.price then raise exception 'offer_not_below_price'; end if;
    if exists (select 1 from item_comments c where c.item_id = new.item_id and c.author_id = new.author_id and c.kind = 'offer' and c.offer_status = 'pending') then
      raise exception 'offer_pending';
    end if;
    new.offer_status := 'pending';
  end if;
  return new;
end $$;
drop trigger if exists item_comment_guard on item_comments;
create trigger item_comment_guard before insert on item_comments for each row execute function public.item_comment_guard();

-- Seller (or admin) answers a question or an offer.
create or replace function public.reply_item_comment(p_id text, p_reply text)
returns setof item_comments
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if not exists (select 1 from item_comments c join businesses b on b.id = c.business_id
                 where c.id = p_id and (b.owner_id = public.app_uid() or public.is_admin())) then
    raise exception 'not_seller';
  end if;
  return query update item_comments set reply = nullif(left(trim(coalesce(p_reply, '')), 500), ''), replied_at = now()
    where id = p_id returning *;
end $$;
grant execute on function public.reply_item_comment(text, text) to anon, authenticated;

-- Seller accepts or declines a pending offer.
create or replace function public.decide_item_offer(p_id text, p_accept boolean)
returns setof item_comments
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if not exists (select 1 from item_comments c join businesses b on b.id = c.business_id
                 where c.id = p_id and b.owner_id = public.app_uid()) then
    raise exception 'not_seller';
  end if;
  return query update item_comments set offer_status = case when p_accept then 'accepted' else 'declined' end, decided_at = now()
    where id = p_id and kind = 'offer' and offer_status = 'pending' returning *;
end $$;
grant execute on function public.decide_item_offer(text, boolean) to anon, authenticated;

-- Buyer takes back an offer the seller hasn't answered yet.
create or replace function public.withdraw_item_offer(p_id text)
returns setof item_comments
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  return query update item_comments set offer_status = 'withdrawn', decided_at = now()
    where id = p_id and author_id = public.app_uid() and kind = 'offer' and offer_status = 'pending' returning *;
end $$;
grant execute on function public.withdraw_item_offer(text) to anon, authenticated;

-- 4. Offers are private (2026-12-05, the owner's ask): an offer and its note
--    are seen only by the buyer who made it and the seller (and admins).
--    Questions stay public under the item.
drop policy if exists "comments read" on item_comments;
create policy "comments read" on item_comments for select using (
  (kind = 'question' and exists (select 1 from items i where i.id = item_comments.item_id and i.approval_status = 'approved' and not i.paused))
  or author_id = public.app_uid()
  or exists (select 1 from businesses b where b.id = item_comments.business_id and b.owner_id = public.app_uid())
  or public.is_admin());

-- 5. Likes (the heart) are saved, with the price when the item was liked, so
--    the app can tell the buyer when the price drops.
create table if not exists item_likes (
  user_id text not null,
  item_id text not null references items(id) on delete cascade,
  price_at_like numeric,
  created_at timestamptz not null default now(),
  primary key (user_id, item_id)
);
alter table item_likes enable row level security;
drop policy if exists "likes own" on item_likes;
create policy "likes own" on item_likes for all
  using (user_id = public.app_uid()) with check (user_id = public.app_uid());

-- 6. Like counts shown next to the heart on every item card. Likes themselves
--    stay private; this returns only how many each item has.
create or replace function public.item_like_counts()
returns table(item_id text, likes bigint)
language sql
stable
security definer
set search_path to 'public'
as $$
  select l.item_id, count(*) from item_likes l group by l.item_id;
$$;
grant execute on function public.item_like_counts() to anon, authenticated;

-- 7. Offers only where the seller allows them (2026-12-05, the owner's ask):
--    each item has an "Accept price offers" switch (off by default).
alter table items add column if not exists offers_enabled boolean not null default false;
create or replace function public.item_comment_offer_allowed()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if new.kind = 'offer' and not exists (select 1 from items i where i.id = new.item_id and i.offers_enabled) then
    raise exception 'offers_off';
  end if;
  return new;
end $$;
drop trigger if exists item_comment_offer_allowed on item_comments;
create trigger item_comment_offer_allowed before insert on item_comments for each row execute function public.item_comment_offer_allowed();
-- An offer still waiting when the seller switches offers off can still be
-- answered by the seller; new ones are refused.

-- 8. Personal sellers list up to 5 items (2026-12-05, the owner's ask). To
--    sell more they register a store (the app turns their profile into
--    kind = 'store', keeping their items): 50 items free, then paid item
--    extensions. A limit the Super Admin sets (item_limit) still wins.
create or replace function public.items_store_limit()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare lim integer;
begin
  select coalesce(item_limit, case when kind = 'personal' then 5 else 50 end) into lim from businesses where id = NEW.business_id;
  if (select count(*) from items where business_id = NEW.business_id) >= coalesce(lim, 50) then
    raise exception 'item_limit_reached';
  end if;
  return NEW;
end; $function$;

create or replace function public.admin_set_item_limit(p_business_id text, p_limit integer)
 returns businesses
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare b public.businesses;
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  if p_limit is not null and (p_limit < 1 or p_limit > 10000) then
    raise exception 'bad_limit' using errcode = 'P0001';
  end if;
  update businesses set item_limit = nullif(p_limit, case when kind = 'personal' then 5 else 50 end) where id = p_business_id returning * into b;
  if b.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  return b;
end; $function$;
