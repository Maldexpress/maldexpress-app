-- Every store lists up to 50 items for free (was 250). Stores that need more
-- buy a one-time item extension (100 / 150 / 200 items for MVR 100 / 150 /
-- 200) through Live support, and the Super Admin raises businesses.item_limit
-- with admin_set_item_limit(). A store's own item_limit still wins (GREENLINK
-- keeps 2000). Items a store already has are never removed; it just can't add
-- more while it's at or over its limit.
create or replace function public.items_store_limit()
 returns trigger
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare lim integer;
begin
  select coalesce(item_limit, 50) into lim from businesses where id = NEW.business_id;
  if (select count(*) from items where business_id = NEW.business_id) >= coalesce(lim, 50) then
    raise exception 'item_limit_reached';
  end if;
  return NEW;
end; $function$;

-- Setting a store back to the default stores NULL (now 50, was 250).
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
  update businesses set item_limit = nullif(p_limit, 50) where id = p_business_id returning * into b;
  if b.id is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  return b;
end; $function$;
