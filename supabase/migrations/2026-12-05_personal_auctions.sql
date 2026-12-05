-- Personal sellers and auctions (2026-12-05, the owner's ask).
-- * A personal seller (businesses.kind = 'personal') may list 1 auction per
--   calendar month (Maldives time). businesses.last_auction_at remembers the
--   last one, so deleting an auction and listing another doesn't reset it.
-- * Maarukeytu takes 5% of the auction win (platform_fee_rate(), from
--   2026-12-05_auction_fee_5pct.sql). While a personal seller has an auction
--   fee that isn't settled (platform_fee_due > 0, fee_settled_at null on an
--   order an auction_listings row points to), they can't list anything new:
--   no Buy now, auction or rental item (auction_fee_unpaid). Editing existing
--   items still works. It lifts when the admin marks the fee received
--   (settle_platform_fees / admin_mark_bill_paid set fee_settled_at).
-- * A personal seller can't become a store to get round an unpaid auction fee.
-- * Owners can no longer change extension_until / items_held_at /
--   last_auction_at themselves (only item_limit was guarded before).
-- * Fix: the app saves items with an upsert, and Postgres runs BEFORE INSERT
--   triggers even when the row already exists (it then becomes an update).
--   items_store_limit therefore refused every edit once a seller was at its
--   limit (a personal seller with 5 of 5 items couldn't edit any of them).
--   Both triggers now treat an existing id as an edit.

alter table public.businesses add column if not exists last_auction_at timestamptz;

create or replace function public.auction_fee_unpaid(p_business_id text)
returns numeric
language sql
stable
security definer
set search_path to 'public'
as $$
  select coalesce(sum(o.platform_fee_due), 0)
  from orders o
  join auction_listings al on al.order_id = o.id
  where o.business_id = p_business_id
    and o.platform_fee_due > 0
    and o.fee_settled_at is null;
$$;
revoke all on function public.auction_fee_unpaid(text) from public, anon, authenticated;

create or replace function public.items_personal_rules()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  b businesses%rowtype;
  old_type text;
  month_start timestamptz := date_trunc('month', now() at time zone 'Indian/Maldives') at time zone 'Indian/Maldives';
begin
  select * into b from businesses where id = NEW.business_id;
  if not found or b.kind is distinct from 'personal' then return NEW; end if;
  if TG_OP = 'UPDATE' then
    old_type := OLD.listing_type;
  else
    select i.listing_type into old_type from items i where i.id = NEW.id;   -- upsert of an existing item
  end if;
  if (TG_OP = 'UPDATE' or old_type is not null) and NEW.listing_type is not distinct from old_type then return NEW; end if;

  if public.auction_fee_unpaid(NEW.business_id) > 0 then
    raise exception 'auction_fee_unpaid';
  end if;

  if NEW.listing_type = 'auction' then
    if b.last_auction_at >= month_start
       or exists (select 1 from items i
                  where i.business_id = NEW.business_id and i.listing_type = 'auction'
                    and i.id <> NEW.id and i.created_at >= month_start) then
      raise exception 'personal_auction_monthly';
    end if;
    update businesses set last_auction_at = now() where id = NEW.business_id;
  end if;
  return NEW;
end $$;

drop trigger if exists items_personal_rules on public.items;
create trigger items_personal_rules
  before insert or update of listing_type on public.items
  for each row execute function public.items_personal_rules();

create or replace function public.businesses_limit_guard()
 returns trigger
 language plpgsql
 set search_path to 'public'
as $function$
begin
  if current_user not in ('anon', 'authenticated') or public.is_admin() then return NEW; end if;
  if TG_OP = 'INSERT' then
    NEW.item_limit := null; NEW.extension_until := null; NEW.items_held_at := null; NEW.last_auction_at := null;
  else
    NEW.item_limit := OLD.item_limit;
    NEW.extension_until := OLD.extension_until;
    NEW.items_held_at := OLD.items_held_at;
    NEW.last_auction_at := OLD.last_auction_at;
    if OLD.kind = 'personal' and NEW.kind is distinct from 'personal'
       and exists (select 1 from orders o join auction_listings al on al.order_id = o.id
                   where o.business_id = OLD.id and o.platform_fee_due > 0 and o.fee_settled_at is null) then
      raise exception 'auction_fee_unpaid';
    end if;
  end if;
  return NEW;
end; $function$;

create or replace function public.items_store_limit()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare lim integer;
begin
  if exists (select 1 from items where id = NEW.id) then return NEW; end if;   -- an edit sent as an upsert
  select case when item_limit is not null and (extension_until is null or extension_until > now()) then item_limit
              when kind = 'personal' then 5 else 50 end
    into lim from businesses where id = NEW.business_id;
  if (select count(*) from items where business_id = NEW.business_id) >= coalesce(lim, 50) then
    raise exception 'item_limit_reached';
  end if;
  return NEW;
end; $function$;
