-- Header ads (2026-12-10, the owner's ask): the main header of the app (the
-- phone Home banner and the PC Home banner) is an advertising panel that can
-- be bought. An ad costs header_ad_price (MVR 50) per header_ad_days (5 days),
-- is shown to every viewer for header_ad_seconds (10 s) once in every
-- header_ad_every_min (30 min), several ads shuffled; with no ad due the
-- app's own header shows.
--
-- Stores and personal sellers buy one from the app (bank transfer slip to
-- Maarukeytu, like Featured); the super admin approves it (it runs from the
-- approval) or adds an ad directly for an outside advertiser.

alter table public.platform_settings
  add column if not exists header_ad_price numeric(12,2) not null default 50,
  add column if not exists header_ad_days int not null default 5,
  add column if not exists header_ad_seconds int not null default 10,
  add column if not exists header_ad_every_min int not null default 30,
  add column if not exists header_ad_slots int not null default 100;

create table if not exists public.header_ads (
  id text primary key,
  business_id text references public.businesses(id) on delete cascade,
  owner_id text,
  image_url text not null,
  title text,
  link_type text not null default 'none' check (link_type in ('none','store','item','url')),
  link_value text,
  periods int not null default 1 check (periods between 1 and 12),
  days int not null default 5,
  amount numeric(12,2) not null default 0,
  payment_method text not null default 'bank_transfer',
  slip_url text,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  source text not null default 'paid' check (source in ('paid','admin')),
  note text,
  created_at timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_by text,
  starts_at timestamptz,
  ends_at timestamptz
);
create index if not exists header_ads_live on public.header_ads (status, ends_at);
alter table public.header_ads enable row level security;
grant select, insert, update on public.header_ads to anon, authenticated;

-- Everyone can read the ads that are on now; the owner and admins also see
-- pending / rejected ones. Approving clears the slip, so live ads carry none.
drop policy if exists "read live header ads" on public.header_ads;
create policy "read live header ads" on public.header_ads for select using (
  (status = 'approved' and ends_at > now())
  or public.is_admin()
  or owner_id = public.app_uid()
);
drop policy if exists "owner insert header ad" on public.header_ads;
create policy "owner insert header ad" on public.header_ads for insert with check (
  public.is_admin()
  or exists (select 1 from public.businesses b where b.id = header_ads.business_id and b.owner_id = public.app_uid())
);
drop policy if exists "admin update header ads" on public.header_ads;
create policy "admin update header ads" on public.header_ads for update using (public.is_admin()) with check (public.is_admin());

create or replace function public.header_ad_slots_used() returns int
language sql stable security definer set search_path = public as $$
  select count(*)::int from header_ads where status = 'approved' and ends_at > now();
$$;

-- New ads: sellers' ads wait for approval at the price in Settings; the
-- admin's own ads go live at once (if a spot is free).
create or replace function public.header_ads_fill() returns trigger
language plpgsql security definer set search_path = public as $$
declare s platform_settings;
begin
  select * into s from platform_settings where id = 1;
  NEW.periods := least(greatest(coalesce(NEW.periods,1),1),12);
  NEW.days := NEW.periods * coalesce(s.header_ad_days,5);
  NEW.created_at := now();
  NEW.resolved_at := null; NEW.resolved_by := null;
  if NEW.link_type = 'url' and coalesce(NEW.link_value,'') !~* '^https?://' then
    raise exception 'ad_bad_link' using errcode = 'P0001';
  end if;
  if public.is_admin() and NEW.status = 'approved' then
    if header_ad_slots_used() >= coalesce(s.header_ad_slots,100) then raise exception 'ads_full' using errcode = 'P0001'; end if;
    NEW.source := 'admin'; NEW.amount := 0; NEW.slip_url := null;
    NEW.owner_id := coalesce(NEW.owner_id, public.app_uid());
    NEW.starts_at := now(); NEW.ends_at := now() + make_interval(days => NEW.days);
    NEW.resolved_at := now(); NEW.resolved_by := public.app_uid();
    return NEW;
  end if;
  if NEW.business_id is null then raise exception 'ad_needs_store' using errcode = 'P0001'; end if;
  if exists (select 1 from header_ads a where a.business_id = NEW.business_id and a.status = 'pending') then
    raise exception 'ad_request_pending' using errcode = 'P0001';
  end if;
  NEW.owner_id := public.app_uid();
  NEW.status := 'pending'; NEW.source := 'paid'; NEW.note := null;
  NEW.amount := NEW.periods * coalesce(s.header_ad_price,50);
  NEW.starts_at := null; NEW.ends_at := null;
  if coalesce(NEW.slip_url,'') = '' then raise exception 'ad_needs_slip' using errcode = 'P0001'; end if;
  return NEW;
end; $$;
drop trigger if exists header_ads_fill on public.header_ads;
create trigger header_ads_fill before insert on public.header_ads for each row execute function public.header_ads_fill();

create or replace function public.admin_approve_header_ad(p_id text)
returns setof public.header_ads language plpgsql security definer set search_path = public as $$
declare r header_ads; s platform_settings;
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  select * into r from header_ads where id = p_id and status = 'pending' for update;
  if not found then return; end if;
  select * into s from platform_settings where id = 1;
  if header_ad_slots_used() >= coalesce(s.header_ad_slots,100) then raise exception 'ads_full' using errcode = 'P0001'; end if;
  -- The slip isn't needed once the payment is checked, and live ads are public.
  return query update header_ads set status = 'approved', slip_url = null, resolved_at = now(), resolved_by = public.app_uid(),
    starts_at = now(), ends_at = now() + make_interval(days => r.days)
    where id = p_id returning *;
end; $$;
create or replace function public.admin_reject_header_ad(p_id text, p_note text)
returns setof public.header_ads language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  return query update header_ads set status = 'rejected', note = nullif(trim(p_note),''), slip_url = null, resolved_at = now(), resolved_by = public.app_uid()
    where id = p_id and status = 'pending' returning *;
end; $$;
-- Add days to a live ad, or end it now (p_days 0).
create or replace function public.admin_extend_header_ad(p_id text, p_days int)
returns setof public.header_ads language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'not_admin' using errcode = 'P0001'; end if;
  if coalesce(p_days,0) <= 0 then
    return query update header_ads set ends_at = now() where id = p_id and status = 'approved' returning *;
  else
    return query update header_ads set ends_at = greatest(ends_at, now()) + make_interval(days => p_days), days = days + p_days
      where id = p_id and status = 'approved' returning *;
  end if;
end; $$;
grant execute on function public.header_ad_slots_used() to anon, authenticated;
grant execute on function public.admin_approve_header_ad(text) to anon, authenticated;
grant execute on function public.admin_reject_header_ad(text, text) to anon, authenticated;
grant execute on function public.admin_extend_header_ad(text, int) to anon, authenticated;
