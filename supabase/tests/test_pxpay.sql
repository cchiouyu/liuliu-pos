-- 20261213000006 全支付、20261213000007 拿掉轉帳 的測試
\set ON_ERROR_STOP on
\set STAFF '00000000-0000-0000-0000-0000000000a2'
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((public.create_pos_order('LL-PX-0001', 65, 'pxpay',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]'::jsonb)
  ->> 'order_number') = 'LL-PX-0001', '全支付可以結帳');
select t.expect_error($$select public.create_pos_order('LL-PX-0002', 65, 'transfer',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]')$$,
  '22023', '轉帳已經拿掉 → 拒絕');
select t.expect_error($$select public.create_pos_order('LL-PX-0003', 65, 'bitcoin',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]')$$,
  '22023', '其他付款方式仍然拒絕');
reset role;
select t.ok((select payment_method = 'pxpay' and cash_received is null and change_amount = 0 from public.orders where order_number = 'LL-PX-0001'), '全支付訂單不記收現與找零');
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((public.void_pos_order((select id from public.orders where order_number = 'LL-PX-0001'))) is not null, '全支付訂單可以作廢');
reset role;
select t.ok((select refund_method = 'pxpay' from public.refunds r join public.orders o on o.id = r.order_id where o.order_number = 'LL-PX-0001'), '作廢退款方式記為全支付');
insert into public.daily_closings (closing_date, total_revenue, transaction_count, pxpay_total) values ('2026-12-20', 65, 1, 65);
select t.ok((select pxpay_total = 65 from public.daily_closings where closing_date = '2026-12-20'), '日結可以記全支付合計');
select t.expect_error($$insert into public.refunds (order_id, kind, amount, refund_method) select id, 'partial', 1, 'transfer' from public.orders limit 1$$, '23514', '退款方式不能是轉帳');
