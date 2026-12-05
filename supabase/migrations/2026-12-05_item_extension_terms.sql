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
  end if;
  return b;
end; $function$;
grant execute on function public.admin_set_item_limit(text, integer, integer) to anon, authenticated;
