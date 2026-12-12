-- =============================================================================
-- 緊急放寬：第二階段（lockdown）套用後，若「已登入的員工」某個功能出現
-- 「permission denied」而影響營業，可執行本檔暫時放寬。
--
-- 放寬的範圍：只把資料表權限還給「已登入帳號」(authenticated)；
--   * 匿名（未登入）仍然完全擋住；
--   * 各資料表仍只允許「員工名單」上的帳號（RLS 的 is_staff() 規則不變）。
-- 也就是說，這不會把資料庫重新開放給全世界。
--
-- 執行後請把出錯的畫面與訊息回報，修好後再重新執行第二階段 migration 收緊。
-- 本檔可重複執行。
-- =============================================================================
begin;
grant select, insert, update, delete on
  public.products, public.orders, public.order_items,
  public.daily_closings, public.print_jobs, public.promotions
  to authenticated;
grant select on public.refunds, public.inventory_movements, public.staff to authenticated;
commit;
