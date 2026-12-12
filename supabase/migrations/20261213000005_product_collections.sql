-- =============================================================================
-- 商品的「所有分類」：官網上一個商品可以同時在好幾個分類（例如「NEW」和「◆ 紙膠帶」），
-- 原本 POS 只記第一個（collection 欄位）。新增 collections 陣列記全部分類，由官網同步填入；
-- collection 欄位保留（=第一個分類），舊版網頁照常可用。可重複執行。
-- =============================================================================
alter table public.products add column if not exists collections text[] not null default '{}';

-- 先用現有的單一分類補上，等下一次官網同步再補齊全部分類
update public.products
   set collections = array[collection]
 where collections = '{}' and coalesce(btrim(collection), '') <> '';

-- 官網商品的分類也以官網為準（POS 不能改）
create or replace function public._guard_easystore_fields()
returns trigger language plpgsql set search_path = public
as $$
begin
  if current_user in ('authenticated', 'anon') and old.easystore_variant_id is not null then
    if new.name is distinct from old.name
       or new.variant_name is distinct from old.variant_name
       or new.option_name is distinct from old.option_name
       or new.handle is distinct from old.handle
       or new.price is distinct from old.price
       or new.sku is distinct from old.sku
       or new.image_url is distinct from old.image_url
       or new.collection is distinct from old.collection
       or new.collections is distinct from old.collections
       or new.published is distinct from old.published
       or new.enabled is distinct from old.enabled then
      raise exception '此商品由官網（EasyStore）同步，品名、價格等請到 EasyStore 後台修改' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;
