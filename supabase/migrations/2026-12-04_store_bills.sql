-- Monthly bills to stores (2026-12-04, the owner's ask).
-- Customers pay stores directly (Swipe or bank transfer), so Maarukeytu's 1%
-- per paid order is owed by the store (orders.platform_fee_due). At the end of
-- each month (00:10 on the 1st, Maldives time) issue_store_bills() gathers
-- every store's paid, unsettled, not yet billed fees from before the new month
-- into one bill per store (store_bills), due on the 10th. The store sees it in
-- the app (store home + Payouts, printable); the admin marks it paid in
-- Admin -> Fees, which settles its orders. A bill's amount and order list are
-- frozen when it's issued.

create table if not exists store_bills (
  id text primary key,                       -- bill_<business id>_<YYYYMM>
  number text not null unique,               -- shown on the bill, e.g. MX-2611-8XMI6
  business_id text not null references businesses(id) on delete cascade,
  period_start date not null,                -- first day of the billed month
  period_end date not null,                  -- last day of the billed month
  order_ids text[] not null default '{}',
  order_count int not null default 0,
  sales_total numeric not null default 0,    -- what customers paid on those orders
  fee_total numeric not null default 0,      -- what the store owes Maarukeytu
  issued_at timestamptz not null default now(),
  due_date date not null,
  status text not null default 'unpaid' check (status in ('unpaid','paid')),
  paid_at timestamptz,
  unique (business_id, period_start)
);
alter table store_bills enable row level security;
drop policy if exists "store or admin reads bills" on store_bills;
create policy "store or admin reads bills" on store_bills for select
  using (public.is_admin() or exists (select 1 from businesses b where b.id = store_bills.business_id and b.owner_id = public.app_uid()));
-- No insert / update / delete policies: only the functions below write bills.

alter table orders add column if not exists bill_id text references store_bills(id) on delete set null;

-- Issues the bills. Internal: run by pg_cron (and by the admin wrapper below).
create or replace function public.issue_store_bills_job()
returns int
language plpgsql
security definer
set search_path to 'public'
as $$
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
end $$;
revoke all on function public.issue_store_bills_job() from public, anon, authenticated;

-- Admin: issue now (e.g. if the monthly run was missed). Same rules.
create or replace function public.admin_issue_store_bills()
returns int
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  return public.issue_store_bills_job();
end $$;
grant execute on function public.admin_issue_store_bills() to anon, authenticated;

-- Admin: the store paid this bill. Settles its orders' fees too.
create or replace function public.admin_mark_bill_paid(p_bill_id text)
returns setof store_bills
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  if not public.is_admin() then raise exception 'not_admin'; end if;
  update orders set fee_settled_at = coalesce(fee_settled_at, now()) where bill_id = p_bill_id;
  return query update store_bills set status = 'paid', paid_at = now()
    where id = p_bill_id and status = 'unpaid' returning *;
end $$;
grant execute on function public.admin_mark_bill_paid(text) to anon, authenticated;

-- Settling all of a store's fees (Admin -> Fees, "Mark … received") also
-- closes its unpaid bills.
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
end $$;
grant execute on function public.settle_platform_fees(text) to anon, authenticated;

-- Runs at 00:10 on the 1st, Maldives time. That's 19:10 UTC on the last day
-- of the month, and cron has no "last day", so it runs 19:10 UTC on days
-- 28-31 and only acts when it's already the 1st in the Maldives.
select cron.unschedule('issue-store-bills') where exists (select 1 from cron.job where jobname = 'issue-store-bills');
select cron.schedule('issue-store-bills', '10 19 28-31 * *', $cron$
  select public.issue_store_bills_job()
  where extract(day from (now() at time zone 'Indian/Maldives')) = 1;
$cron$);
