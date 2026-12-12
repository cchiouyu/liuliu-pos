-- 拿掉「轉帳」付款方式（店裡沒用過，資料庫裡沒有任何轉帳訂單／退款）。
-- 付款方式只剩：現金（cash）、LINE Pay（line_pay）、全支付（pxpay）。
-- daily_closings.transfer_total 欄位先保留（都是 0），讓還沒更新的舊版 POS 按日結不會出錯。

do $$
begin
  if exists (select 1 from public.orders where payment_method = 'transfer')
     or exists (select 1 from public.refunds where refund_method = 'transfer') then
    raise exception 'drop_transfer: 已有轉帳資料，不能移除';
  end if;
end $$;

alter table public.refunds drop constraint if exists refunds_refund_method_check;
alter table public.refunds add constraint refunds_refund_method_check
  check (refund_method in ('cash', 'line_pay', 'pxpay'));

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
    newdef := replace(def, $q$('cash', 'line_pay', 'transfer', 'pxpay')$q$, $q$('cash', 'line_pay', 'pxpay')$q$);
    if newdef <> def then
      execute newdef;
    end if;
  end loop;
  if exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname in ('create_pos_order', 'refund_pos_order_items', 'void_pos_order')
      and pg_get_functiondef(p.oid) like '%''transfer''%'
  ) then
    raise exception 'drop_transfer: some payment method lists still contain transfer';
  end if;
end $$;
