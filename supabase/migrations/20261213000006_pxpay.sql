-- 付款方式新增「全支付」（pxpay）。
-- 舊的「轉帳」（transfer）仍然接受，讓還沒更新的裝置和舊訂單照常運作；新版 POS 只提供 現金／LINE Pay／全支付。

-- 1. 退款紀錄的付款方式
alter table public.refunds drop constraint if exists refunds_refund_method_check;
alter table public.refunds add constraint refunds_refund_method_check
  check (refund_method in ('cash', 'line_pay', 'transfer', 'pxpay'));

-- 2. 日結多一欄全支付合計
alter table public.daily_closings add column if not exists pxpay_total numeric not null default 0;

-- 3. 結帳、退貨、作廢的函式：允許 pxpay（只改付款方式清單，其餘不動）
do $$
declare
  f record;
  def text;
  newdef text;
begin
  for f in
    select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in ('create_pos_order', 'refund_pos_order_items', 'void_pos_order')
  loop
    def := pg_get_functiondef(f.oid);
    newdef := replace(def, $q$('cash', 'line_pay', 'transfer')$q$, $q$('cash', 'line_pay', 'transfer', 'pxpay')$q$);
    if newdef <> def then
      execute newdef;
    end if;
  end loop;
  if exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in ('create_pos_order', 'refund_pos_order_items', 'void_pos_order')
      and pg_get_functiondef(p.oid) like $q$%('cash', 'line_pay', 'transfer')%$q$
  ) then
    raise exception 'pxpay migration: some payment method lists were not updated';
  end if;
end $$;
