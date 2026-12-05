-- Item extensions last 1, 2 or 3 months (2026-12-05, the owner's ask).
-- A store pays once, up front, by bank transfer to Maarukeytu: MVR 100 / 150 /
-- 200 per month for up to 100 / 150 / 200 items, times the months chosen.
-- After the Super Admin confirms the payment, admin_set_item_limit() sets the
-- limit and businesses.extension_until. When that date passes the store is back
-- on its free limit (50; 5 for a personal seller): its items stay, but it
-- can't add more until it renews or is under the limit. A limit set without
-- months never ends (e.g. GREENLINK's 2000).
-- Run after 2026-12-05_personal_sellers_comments.sql (uses businesses.kind).

alter table businesses add column if not exists extension_until timestamptz;

create or replace function public.items_store_limit()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare lim integer;
begin
  select case when item_limit is not null and (extension_until is null or extension_until > now()) then item_limit
              when kind = 'personal' then 5 else 50 end
    into lim from businesses where id = NEW.business_id;
  if (select count(*) from items where business_id = NEW.business_id) >= coalesce(lim, 50) then
    raise exception 'item_limit_reached';
  end if;
  return NEW;
end; $function$;


-- ---------------------------------------------------------------------------
-- Unpaid renewals (2026-12-05, the owner's ask). When an extension ends the
-- store has 15 days to pay for a renewal. If it hasn't by then (day 16), the
-- first items it added stay listed up to its free limit (50; 5 for a personal
-- seller) and the rest go ON HOLD: hidden from customers, still visible to the
-- store and admins. One month after that, held items are deleted from the
-- database. Renewing brings held items back (oldest first, up to the new
-- limit). Limits with no end date (e.g. GREENLINK's 2000) are never touched.
-- ---------------------------------------------------------------------------
alter table items add column if not exists created_at timestamptz;
update items set created_at = coalesce(submitted_at, now()) where created_at is null;
alter table items alter column created_at set default now();
alter table items alter column created_at set not null;
alter table items add column if not exists held_at timestamptz;
create index if not exists items_held_idx on items (held_at) where held_at is not null;
alter table businesses add column if not exists items_held_at timestamptz;

-- Stores can't set or clear held_at / created_at themselves.
create or replace function public.items_hold_guard()
returns trigger
language plpgsql
set search_path to 'public'
as $$
begin
  if current_user in ('anon', 'authenticated') and not public.is_admin() then
    if TG_OP = 'INSERT' then
      NEW.held_at := null; NEW.created_at := now();
    else
      NEW.held_at := OLD.held_at; NEW.created_at := OLD.created_at;
    end if;
  end if;
  return NEW;
end $$;
drop trigger if exists items_hold_guard on items;
create trigger items_hold_guard before insert or update on items for each row execute function public.items_hold_guard();

-- Customers don't see held items.
drop policy if exists "public read items" on items;
create policy "public read items" on items for select using (
  ((approval_status = 'approved') and (not paused) and held_at is null)
  or exists (select 1 from businesses b where b.id = items.business_id and b.owner_id = public.app_uid())
  or public.is_admin());

-- Brings held items back after a renewal, oldest first, up to the limit.
create or replace function public.release_held_items(p_business_id text)
returns int
language plpgsql
security definer
set search_path to 'public'
as $$
declare v_lim int; v_live int; n int;
begin
  select public.store_item_limit_now(p_business_id) into v_lim;
  select count(*) into v_live from items where business_id = p_business_id and held_at is null;
  with r as (
    select id from items where business_id = p_business_id and held_at is not null
    order by created_at, id limit greatest(v_lim - v_live, 0))
  update items i set held_at = null from r where i.id = r.id;
  get diagnostics n = row_count;
  update businesses set items_held_at = null
    where id = p_business_id and not exists (select 1 from items where business_id = p_business_id and held_at is not null);
  return n;
end $$;
revoke all on function public.release_held_items(text) from public, anon, authenticated;

create or replace function public.store_item_limit_now(p_business_id text)
returns int
language sql
stable
security definer
set search_path to 'public'
as $$
  select case when item_limit is not null and (extension_until is null or extension_until > now()) then item_limit
              when kind = 'personal' then 5 else 50 end
  from businesses where id = p_business_id;
$$;
revoke all on function public.store_item_limit_now(text) from public, anon, authenticated;

-- Daily job: hold on day 16, delete one month after the hold.
create or replace function public.enforce_item_extensions_job()
returns text
language plpgsql
security definer
set search_path to 'public'
as $$
declare b record; it record; v_free int; v_held int := 0; v_n int; v_del int := 0; v_kept int := 0;
begin
  for b in select * from businesses
           where item_limit is not null and extension_until is not null
             and extension_until <= now() - interval '15 days'
  loop
    v_free := case when b.kind = 'personal' then 5 else 50 end;
    with keep as (select id from items where business_id = b.id order by created_at, id limit v_free)
    update items set held_at = now()
      where business_id = b.id and held_at is null and id not in (select id from keep);
    get diagnostics v_n = row_count;
    v_held := v_held + v_n;
    update businesses set item_limit = null, extension_until = null,
      items_held_at = case when v_n > 0 then coalesce(items_held_at, now()) else items_held_at end
      where id = b.id;
  end loop;

  for it in select id, business_id from items where held_at <= now() - interval '1 month' loop
    begin
      delete from items where id = it.id;
      v_del := v_del + 1;
    exception when others then
      v_kept := v_kept + 1;   -- e.g. an auction with bids: try again tomorrow
    end;
  end loop;
  update businesses bz set items_held_at = null
    where bz.items_held_at is not null and not exists (select 1 from items i where i.business_id = bz.id and i.held_at is not null);
  return format('held %s, deleted %s, kept for now %s', v_held, v_del, v_kept);
end $$;
revoke all on function public.enforce_item_extensions_job() from public, anon, authenticated;

-- 00:20 every day, Maldives time (19:20 UTC).
select cron.unschedule('enforce-item-extensions') where exists (select 1 from cron.job where jobname = 'enforce-item-extensions');
select cron.schedule('enforce-item-extensions', '20 19 * * *', $cron$ select public.enforce_item_extensions_job(); $cron$);

-- p_months: 1-3 = an extension that ends after that many months (renewing the
-- same limit before it ends adds the months to the current end date, but
-- never more than 3 months ahead of today);
-- NULL = no end date. A limit at or below the free one clears the extension.
drop function if exists public.admin_set_item_limit(text, integer);
create or replace function public.admin_set_item_limit(p_business_id text, p_limit integer, p_months integer default null)
 returns businesses
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare b public.businesses; v_default int; v_from timestamptz;
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  if p_limit is not null and (p_limit < 1 or p_limit > 10000) then
    raise exception 'bad_limit' using errcode = 'P0001';
  end if;
  if p_months is not null and (p_months < 1 or p_months > 3) then
    raise exception 'bad_months' using errcode = 'P0001';
  end if;
  select * into b from businesses where id = p_business_id;
  if b.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  v_default := case when b.kind = 'personal' then 5 else 50 end;
  if p_limit is null or p_limit <= v_default then
    update businesses set item_limit = null, extension_until = null where id = p_business_id returning * into b;
  else
    v_from := case when b.item_limit = p_limit and b.extension_until > now() then b.extension_until else now() end;
    if p_months is not null and v_from + make_interval(months => p_months) > now() + interval '3 months' + interval '1 day' then
      raise exception 'max_3_months' using errcode = 'P0001';   -- an extension never runs more than 3 months ahead
    end if;
    update businesses set item_limit = p_limit,
      extension_until = case when p_months is null then null else v_from + make_interval(months => p_months) end
      where id = p_business_id returning * into b;
    perform public.release_held_items(p_business_id);
    select * into b from businesses where id = p_business_id;
  end if;
  return b;
end; $function$;
grant execute on function public.admin_set_item_limit(text, integer, integer) to anon, authenticated;
