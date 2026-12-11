-- Notifications read on one device stay read on every device (2026-12-11, the
-- owner's ask: "These are read notifications before"). The app used to keep
-- read notifications only in that browser's storage, so opening the app from
-- WhatsApp, Safari or the home-screen icon showed them as new again.
-- One row per person per notification key (the app's notifKey(): id + text).
-- Own rows only; the newest 500 per person are kept.
create table if not exists public.notif_reads (
  user_id text not null default public.app_uid(),
  key text not null,
  seen_at timestamptz not null default now(),
  primary key (user_id, key)
);
create index if not exists notif_reads_user_idx on public.notif_reads (user_id, seen_at desc);
alter table public.notif_reads enable row level security;
drop policy if exists "notif reads own read" on public.notif_reads;
create policy "notif reads own read" on public.notif_reads for select using (user_id = public.app_uid());
drop policy if exists "notif reads own insert" on public.notif_reads;
create policy "notif reads own insert" on public.notif_reads for insert with check (public.app_uid() is not null and user_id = public.app_uid());
drop policy if exists "notif reads own delete" on public.notif_reads;
create policy "notif reads own delete" on public.notif_reads for delete using (user_id = public.app_uid());
grant select, insert, delete on public.notif_reads to anon, authenticated;

create or replace function public.notif_reads_trim()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  delete from public.notif_reads r
   where r.user_id = new.user_id
     and r.key not in (select key from public.notif_reads where user_id = new.user_id order by seen_at desc limit 500);
  return null;
end $$;
drop trigger if exists notif_reads_trim on public.notif_reads;
create trigger notif_reads_trim after insert on public.notif_reads
  for each row execute function public.notif_reads_trim();
