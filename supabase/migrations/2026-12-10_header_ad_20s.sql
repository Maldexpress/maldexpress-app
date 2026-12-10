-- Header ads are shown for 20 seconds each (the owner's ask, 2026-12-10; was 10).
alter table public.platform_settings alter column header_ad_seconds set default 20;
update public.platform_settings set header_ad_seconds = 20 where header_ad_seconds = 10;
