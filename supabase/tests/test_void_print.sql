-- 20261214000009 作廢訂單不再印收據 的測試
\set ON_ERROR_STOP on
\set STAFF '00000000-0000-0000-0000-0000000000a2'
set role authenticated;
select t.as_user(:'STAFF');
select public.create_pos_order('LL-VP-0001', 65, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]'::jsonb, null, 100);
select public.create_pos_order('LL-VP-0002', 65, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]'::jsonb, null, 100);
insert into public.print_jobs (job_type, payload) values ('receipt', '{"order_number":"LL-VP-0001"}'), ('receipt', '{"order_number":"LL-VP-0002"}');
select public.void_pos_order((select id from public.orders where order_number = 'LL-VP-0001'));
reset role;
select t.ok((select status = 'cancelled' from public.print_jobs where payload ->> 'order_number' = 'LL-VP-0001'), '作廢訂單 → 還沒印的收據自動取消');
select t.ok((select status = 'pending' from public.print_jobs where payload ->> 'order_number' = 'LL-VP-0002'), '沒作廢的訂單收據照常待印');
-- 第二道保險：就算收據還是 pending，筆電也不會認領已作廢訂單的收據
update public.print_jobs set status = 'printed' where status = 'pending' and coalesce(payload ->> 'order_number', '') not like 'LL-VP-%';
update public.print_jobs set status = 'pending' where payload ->> 'order_number' = 'LL-VP-0001';
update public.print_jobs set queued_at = now() - interval '1 minute' where payload ->> 'order_number' = 'LL-VP-0001';
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((select payload ->> 'order_number' from public.claim_print_job('筆電-test', 10) limit 1) = 'LL-VP-0002', '筆電認領時跳過已作廢訂單的收據');
select t.ok((select count(*) from public.claim_print_job('筆電-test', 10)) = 0, '已作廢訂單的收據不會被印');
select t.expect_error(format('select public.requeue_print_job(%L)', (select id from public.print_jobs where payload ->> 'order_number' = 'LL-VP-0001')),
  '22023', '已作廢訂單的收據不能重印');
reset role;
