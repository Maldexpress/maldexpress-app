-- 2026-12-10: a review needs a finished purchase: an order with the item that
-- was delivered / handed over AND paid. Before, "handed over, not paid yet"
-- orders (mark_unpaid_order_delivered) were enough. Existing reviews are kept.
create or replace function public.item_review_guard()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $function$
declare p jsonb;
begin
  if coalesce(auth.role(), '') = 'service_role' then return NEW; end if;
  if TG_OP = 'INSERT' then
    NEW.user_id := public.app_uid();
    if NEW.user_id is null then raise exception 'sign_in_required'; end if;
    if not exists (select 1 from orders o
                   where o.customer_id = NEW.user_id and o.status = 'delivered'
                     and o.payment_status in ('paid', 'settled')
                     and o.items @> jsonb_build_array(jsonb_build_object('itemId', NEW.item_id))) then
      raise exception 'review_needs_purchase';
    end if;
    NEW.created_at := now();
  else
    NEW.user_id := OLD.user_id; NEW.item_id := OLD.item_id; NEW.created_at := OLD.created_at;
  end if;
  -- photos: only ones this reviewer uploaded (their own folder in product-images)
  if NEW.photos is not null then
    if jsonb_typeof(NEW.photos) <> 'array' or jsonb_array_length(NEW.photos) > 3 then raise exception 'review_photos_invalid'; end if;
    for p in select * from jsonb_array_elements(NEW.photos) loop
      if jsonb_typeof(p) <> 'string' or position('/storage/v1/object/public/product-images/' || NEW.user_id || '/' in (p #>> '{}')) = 0 then
        raise exception 'review_photos_invalid';
      end if;
    end loop;
    if jsonb_array_length(NEW.photos) = 0 then NEW.photos := null; end if;
  end if;
  NEW.business_id := (select business_id from items where id = NEW.item_id);
  NEW.updated_at := now();
  return NEW;
end; $function$;
