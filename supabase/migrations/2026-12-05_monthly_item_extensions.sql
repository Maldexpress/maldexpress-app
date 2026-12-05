-- Item extensions are monthly, not one-time (2026-12-05, the owner's ask).
-- Up to 100 items MVR 100 a month, 150 items MVR 150, 200 items MVR 200.
-- The charge goes on the store's monthly bill (store_bills), for the days the
-- store had the extension that month: price x days / days in the month. The
-- Super Admin starts, changes or ends an extension with admin_set_item_limit();
-- each change closes the running period and opens a new one, so a change
-- mid-month is billed fairly. A limit without a price (e.g. a custom one the
-- admin grants for free) is never charged.
-- Run after 2026-12-05_personal_sellers_comments.sql (uses businesses.kind).

alter table businesses add column if not exists extension_price numeric;   -- current monthly price, for display

create table if not exists store_extension_periods (
  id bigserial primary key,
  business_id text not null references businesses(id) on delete cascade,
  item_limit int not null,
  monthly_price numeric not null check (monthly_price > 0),
  started_at timestamptz not null default now(),
  ended_at timestamptz
);
create index if not exists store_extension_periods_biz_idx on store_extension_periods (business_id, started_at);
alter table store_extension_periods enable row level security;
drop policy if exists "store or admin reads extension periods" on store_extension_periods;
create policy "store or admin reads extension periods" on store_extension_periods for select
  using (public.is_admin() or exists (select 1 from businesses b where b.id = store_extension_periods.business_id and b.owner_id = public.app_uid()));

alter table store_bills add column if not exists extension_fee numeric not null default 0;
alter table store_bills add column if not exists extension_lines jsonb;   -- [{limit, price, from, to, amount}]

-- p_price: monthly price; NULL = the standard price for 100 / 150 / 200, else free.
drop function if exists public.admin_set_item_limit(text, integer);
create or replace function public.admin_set_item_limit(p_business_id text, p_limit integer, p_price numeric default null)
 returns businesses
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare b public.businesses; v_default int; v_price numeric;
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  if p_limit is not null and (p_limit < 1 or p_limit > 10000) then
    raise exception 'bad_limit' using errcode = 'P0001';
  end if;
  select case when kind = 'personal' then 5 else 50 end into v_default from businesses where id = p_business_id;
  if v_default is null then raise exception 'not_found' using errcode = 'P0001'; end if;
  v_price := case when p_limit is null or p_limit <= v_default then null
                  when p_price is not null then nullif(p_price, 0)
                  when p_limit = 100 then 100 when p_limit = 150 then 150 when p_limit = 200 then 200
                  else null end;
  -- close the running period, open a new one if this limit is paid
  update store_extension_periods set ended_at = now() where business_id = p_business_id and ended_at is null;
  if v_price is not null then
    insert into store_extension_periods (business_id, item_limit, monthly_price) values (p_business_id, p_limit, v_price);
  end if;
  update businesses set item_limit = nullif(p_limit, v_default), extension_price = v_price
    where id = p_business_id returning * into b;
  return b;
end; $function$;
grant execute on function public.admin_set_item_limit(text, integer, numeric) to anon, authenticated;

-- Monthly bills now include the extension charge for the month billed.
create or replace function public.issue_store_bills_job()
returns int
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_cut timestamptz := (date_trunc('month', now() at time zone 'Indian/Maldives')) at time zone 'Indian/Maldives';
  v_from timestamptz := (date_trunc('month', now() at time zone 'Indian/Maldives') - interval '1 month') at time zone 'Indian/Maldives';
  v_start date := ((date_trunc('month', now() at time zone 'Indian/Maldives')) - interval '1 month')::date;
  v_end date := ((date_trunc('month', now() at time zone 'Indian/Maldives')) - interval '1 day')::date;
  v_due date := (date_trunc('month', now() at time zone 'Indian/Maldives'))::date + 9;
  v_secs numeric := extract(epoch from (v_cut - v_from));
  r record; v_id text; n int := 0;
  v_ids text[]; v_cnt int; v_sales numeric; v_fees numeric; v_ext numeric; v_lines jsonb;
begin
  for r in
    select distinct business_id from (
      select o.business_id from orders o
       where o.platform_fee_due > 0 and o.fee_settled_at is null and o.bill_id is null and coalesce(o.paid_at, o.created_at) < v_cut
      union
      select p.business_id from store_extension_periods p
       where p.started_at < v_cut and coalesce(p.ended_at, v_cut) > v_from
    ) x
  loop
    select coalesce(array_agg(o.id order by o.id), '{}'), count(*), coalesce(round(sum(coalesce(o.total,0)), 2), 0), coalesce(round(sum(o.platform_fee_due), 2), 0)
      into v_ids, v_cnt, v_sales, v_fees
      from orders o
     where o.business_id = r.business_id and o.platform_fee_due > 0 and o.fee_settled_at is null and o.bill_id is null and coalesce(o.paid_at, o.created_at) < v_cut;
    select coalesce(sum(amt), 0), coalesce(jsonb_agg(jsonb_build_object('limit', item_limit, 'price', monthly_price, 'from', (f at time zone 'Indian/Maldives')::date, 'to', ((t - interval '1 second') at time zone 'Indian/Maldives')::date, 'amount', amt) order by f), '[]'::jsonb)
      into v_ext, v_lines
      from (
        select p.item_limit, p.monthly_price,
               greatest(p.started_at, v_from) f, least(coalesce(p.ended_at, v_cut), v_cut) t,
               round(p.monthly_price * extract(epoch from (least(coalesce(p.ended_at, v_cut), v_cut) - greatest(p.started_at, v_from))) / v_secs, 2) amt
          from store_extension_periods p
         where p.business_id = r.business_id and p.started_at < v_cut and coalesce(p.ended_at, v_cut) > v_from
      ) s where amt > 0;
    continue when v_fees + v_ext <= 0;
    v_id := 'bill_' || r.business_id || '_' || to_char(v_start, 'YYYYMM');
    insert into store_bills (id, number, business_id, period_start, period_end, order_ids, order_count, sales_total, fee_total, due_date, extension_fee, extension_lines)
    values (v_id, 'MX-' || to_char(v_start, 'YYMM') || '-' || upper(right(r.business_id, 5)), r.business_id, v_start, v_end,
            v_ids, v_cnt, v_sales, round(v_fees + v_ext, 2), v_due, v_ext, nullif(v_lines, '[]'::jsonb))
    on conflict (business_id, period_start) do nothing;
    if found then
      update orders set bill_id = v_id where id = any(v_ids);
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function public.issue_store_bills_job() from public, anon, authenticated;
