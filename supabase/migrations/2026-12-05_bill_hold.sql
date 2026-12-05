-- Unpaid monthly bills use the same hold rule as unpaid item extensions
-- (2026-12-05, the owner's ask). A bill is due on the 10th. If it is still
-- unpaid 15 days after its due date (from day 16), the daily job keeps the
-- store's first-added items up to its free limit (50; 5 for a personal seller)
-- and puts the rest on hold (hidden from customers). Items still on hold one
-- month later are deleted. When the bill is marked paid, held items come back,
-- oldest first, up to the store's limit. The store's paid extension is left
-- as it is. Stores whose limit has no end date (GREENLINK) are never held.
-- Run after 2026-12-05_item_extension_terms.sql.

-- A bill unpaid for more than 15 days after its due date (Maldives dates).
create or replace function public.store_bill_overdue(p_business_id text)
returns boolean
language sql
stable
security definer
set search_path to 'public'
as $$
  select exists (select 1 from store_bills sb
                 where sb.business_id = p_business_id and sb.status = 'unpaid'
                   and sb.due_date + 15 < (now() at time zone 'Indian/Maldives')::date);
$$;
revoke all on function public.store_bill_overdue(text) from public, anon, authenticated;

-- Held items come back only while no bill is overdue (else only up to the free limit).
create or replace function public.release_held_items(p_business_id text)
returns int
language plpgsql
security definer
set search_path to 'public'
as $$
declare v_lim int; v_live int; n int;
begin
  if public.store_bill_overdue(p_business_id) then
    select case when kind = 'personal' then 5 else 50 end into v_lim from businesses where id = p_business_id;
  else
    select public.store_item_limit_now(p_business_id) into v_lim;
  end if;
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

-- Daily job (same cron entry, enforce-item-extensions): extensions, then bills, then deletes.
create or replace function public.enforce_item_extensions_job()
returns text
language plpgsql
security definer
set search_path to 'public'
as $$
declare b record; it record; v_free int; v_held int := 0; v_n int; v_del int := 0; v_kept int := 0;
begin
  -- 1. Extensions not renewed within 15 days of ending.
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

  -- 2. Monthly bills unpaid 15 days after their due date.
  --    Stores with a limit that never ends (GREENLINK's 2000) are left as they are.
  for b in select * from businesses bz
           where public.store_bill_overdue(bz.id)
             and not (bz.item_limit is not null and bz.extension_until is null) loop
    v_free := case when b.kind = 'personal' then 5 else 50 end;
    with keep as (select id from items where business_id = b.id order by created_at, id limit v_free)
    update items set held_at = now()
      where business_id = b.id and held_at is null and id not in (select id from keep);
    get diagnostics v_n = row_count;
    v_held := v_held + v_n;
    if v_n > 0 then
      update businesses set items_held_at = coalesce(items_held_at, now()) where id = b.id;
    end if;
  end loop;

  -- 3. Delete items on hold for a month.
  for it in select id from items where held_at <= now() - interval '1 month' loop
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

-- Paying a bill (or settling all fees) brings held items back.
create or replace function public.admin_mark_bill_paid(p_bill_id text)
returns setof store_bills
language plpgsql
security definer
set search_path to 'public'
as $$
declare v_biz text;
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  update orders set fee_settled_at = coalesce(fee_settled_at, now()) where bill_id = p_bill_id;
  return query update store_bills set status = 'paid', paid_at = now()
    where id = p_bill_id and status = 'unpaid' returning *;
  select business_id into v_biz from store_bills where id = p_bill_id;
  if v_biz is not null then perform public.release_held_items(v_biz); end if;
end $$;
grant execute on function public.admin_mark_bill_paid(text) to anon, authenticated;

create or replace function public.settle_platform_fees(p_business_id text)
returns setof orders
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if not public.is_admin() then return; end if;
  update store_bills set status = 'paid', paid_at = now()
    where business_id = p_business_id and status = 'unpaid';
  return query update orders o set fee_settled_at = now()
    where o.business_id = p_business_id
      and o.platform_fee_due is not null and o.fee_settled_at is null
    returning o.*;
  perform public.release_held_items(p_business_id);
end $$;
grant execute on function public.settle_platform_fees(text) to anon, authenticated;
