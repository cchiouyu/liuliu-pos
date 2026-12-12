-- =============================================================================
-- P0 第二階段：上鎖（移除對外全開的權限）
--
-- ⚠️ 執行前提：
--   1. 第一階段 20261212000001_p0_backend.sql 已執行。
--   2. 新版網頁（有登入畫面）已上線，所有 iPad 與列印筆電都已用員工帳號登入。
--   3. staff 名單中至少有一位 manager。
-- 執行後，舊版網頁（未登入）將無法再讀寫任何資料。
-- 本檔可重複執行（idempotent）。
-- =============================================================================

begin;

-- 1. 交易函式改為「只限員工」
create or replace function public.pos_require_access()
returns void language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_staff() then
    raise exception '此帳號未被授權使用 POS' using errcode = '42501';
  end if;
end;
$$;
revoke all on function public.pos_require_access() from public, anon, authenticated;

-- 2. 移除舊的「所有人無條件全部允許」規則
drop policy if exists "pos allow all products" on public.products;
drop policy if exists "pos allow all orders" on public.orders;
drop policy if exists "pos allow all order_items" on public.order_items;
drop policy if exists "pos allow all daily_closings" on public.daily_closings;
drop policy if exists "pos allow all print_jobs" on public.print_jobs;
drop policy if exists "Allow POS full access on promotions" on public.promotions;

-- 3. 匿名身份：收回全部資料表與函式權限
revoke all on public.products, public.orders, public.order_items, public.daily_closings,
              public.print_jobs, public.promotions, public.staff, public.refunds,
              public.inventory_movements from anon;
revoke all on function public.create_pos_order(text, numeric, text, jsonb, uuid, numeric) from public, anon;
revoke all on function public.refund_pos_order_items(uuid, jsonb, text, text) from public, anon;
revoke all on function public.void_pos_order(uuid, text, text) from public, anon;

-- 4. 已登入者：只保留 POS 需要的最小權限
revoke all on public.products, public.orders, public.order_items, public.daily_closings,
              public.print_jobs, public.promotions from authenticated;

grant select, insert on public.products to authenticated;
-- 庫存只能透過 adjust_inventory / 交易函式異動；EasyStore 對應欄位只由同步程式維護
grant update (handle, name, variant_name, option_name, barcode, price, sku, image_url,
              collection, published, enabled, updated_at, factory_barcode)
  on public.products to authenticated;

grant select on public.orders, public.order_items to authenticated;          -- 寫入只能透過交易函式
grant select, insert, update on public.daily_closings to authenticated;
grant select, insert on public.print_jobs to authenticated;                   -- 狀態更新只能透過列印函式
grant select, insert, update, delete on public.promotions to authenticated;

-- 5. 之後新建立的資料表／函式，預設不再自動開放給匿名身份
alter default privileges in schema public revoke all on tables from anon;
alter default privileges in schema public revoke all on functions from anon;
alter default privileges in schema public revoke all on sequences from anon;

commit;
