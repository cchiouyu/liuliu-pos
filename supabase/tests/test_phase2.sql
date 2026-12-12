-- 第二階段（20261212000002 上鎖）套用後的測試
\set ON_ERROR_STOP on
\set P1 '00000000-0000-0000-0000-000000000001'
\set STAFF '00000000-0000-0000-0000-0000000000a2'
\set STRANGER '00000000-0000-0000-0000-0000000000a3'

-- ---------- 匿名身份：全部擋下 ----------
set role anon;
select t.as_anon();
select t.expect_error($$select * from public.products$$, '42501', '匿名不能讀商品');
select t.expect_error($$select * from public.orders$$, '42501', '匿名不能讀訂單');
select t.expect_error($$update public.products set price = 0$$, '42501', '匿名不能改價格');
select t.expect_error($$delete from public.orders$$, '42501', '匿名不能刪訂單');
select t.expect_error($$insert into public.print_jobs (job_type, payload) values ('receipt', '{}')$$, '42501', '匿名不能塞列印工作');
select t.expect_error($$select * from public.print_jobs$$, '42501', '匿名不能讀收據內容');
select t.expect_error($$select * from public.daily_closings$$, '42501', '匿名不能讀日結');
select t.expect_error($$delete from public.promotions$$, '42501', '匿名不能刪促銷');
select t.expect_error($$select public.create_pos_order('X', 65, 'cash', '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]')$$, '42501', '匿名不能結帳');
select t.expect_error($$select public.void_pos_order('00000000-0000-0000-0000-000000000000')$$, '42501', '匿名不能作廢');
select t.expect_error($$select public.refund_pos_order_items('00000000-0000-0000-0000-000000000000', '[]')$$, '42501', '匿名不能退貨');
reset role;

-- ---------- 已登入但不在員工名單（例如有人自行註冊）：看不到、不能動 ----------
set role authenticated;
select t.as_user(:'STRANGER');
select t.ok((select count(*) from public.products) = 0, '非員工讀商品 → 0 筆');
select t.ok((select count(*) from public.orders) = 0, '非員工讀訂單 → 0 筆');
select t.ok((select count(*) from public.promotions) = 0, '非員工讀促銷 → 0 筆');
update public.products set name = '被竄改';
select t.expect_error($$insert into public.products (name, barcode) values ('x', '999999')$$, '42501', '非員工不能新增商品');
select t.expect_error($$select public.create_pos_order('X', 65, 'cash', '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]')$$, '42501', '非員工不能結帳');
select t.expect_error($$select public.void_pos_order((select id from public.orders limit 1))$$, '42501', '非員工不能作廢');
reset role;
select t.ok((select count(*) from products where name = '被竄改') = 0, '非員工的更新沒有生效');

-- ---------- 員工：正常營業操作 ----------
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((select count(*) from public.products) = 3, '員工可讀商品');
select t.ok((public.create_pos_order('LL-T-0100', 65, 'line_pay',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]',
  '33333333-3333-3333-3333-333333333333') ->> 'duplicate')::boolean = false, '員工可結帳');
select t.ok((select count(*) from public.orders) >= 1, '員工可讀訂單');
update public.products set name = '鉛筆（新包裝）', price = 70 where id = :'P1';
select t.ok((select name from public.products where id = :'P1') = '鉛筆（新包裝）', '員工可改品名與價格');
select t.expect_error($$update public.products set inventory = 999 where id = '00000000-0000-0000-0000-000000000001'$$, '42501', '員工不能直接改庫存數字（要用進貨/盤點）');
select t.expect_error($$update public.products set last_easystore_inventory = 0$$, '42501', '員工不能改官網同步專用欄位');
select t.expect_error($$delete from public.products$$, '42501', '員工不能刪商品');
select t.expect_error($$insert into public.orders (order_number, total) values ('FAKE', 1)$$, '42501', '員工不能繞過函式直接寫訂單');
select t.expect_error($$update public.orders set total = 0$$, '42501', '員工不能直接改訂單金額');
select t.expect_error($$delete from public.orders$$, '42501', '員工不能刪訂單');
select t.expect_error($$update public.print_jobs set status = 'printed'$$, '42501', '列印狀態只能透過列印函式更新');
insert into public.print_jobs (job_type, payload) values ('receipt', '{"order_number":"LL-T-0100"}');
select t.expect_error($$insert into public.print_jobs (job_type, payload, status) values ('receipt', '{}', 'printed')$$, '42501', '新增列印工作只能是待印狀態');
select t.ok((public.adjust_inventory(:'P1', 2, null, 'restock') ->> 'delta')::int = 2, '員工可用進貨功能調庫存');
insert into public.daily_closings (closing_date, total_revenue, transaction_count) values ('2026-12-12', 65, 1)
  on conflict (closing_date) do update set total_revenue = excluded.total_revenue;
insert into public.promotions (name, promo_type) values ('測試促銷', 'spend_off');
delete from public.promotions where name = '測試促銷';
select t.ok(true, '員工可寫日結、可新增刪除促銷');
select t.ok((select count(*) from public.refunds) >= 1 and (select count(*) from public.inventory_movements) >= 1, '員工可讀退款與庫存異動紀錄');
select t.ok((select count(*) from public.staff) = 1, '一般員工只看得到自己的員工資料');
reset role;
set role authenticated;
select t.as_user('00000000-0000-0000-0000-0000000000a1');
select t.ok((select count(*) from public.staff) = 2, '店長可看到全部員工');
reset role;

-- ---------- 員工停用後立即失效 ----------
update staff set active = false where user_id = :'STAFF';
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((select count(*) from public.products) = 0, '停用的員工讀不到資料');
select t.expect_error($$select * from public.claim_print_job('x')$$, '42501', '停用的員工不能列印');
reset role;
update staff set active = true where user_id = :'STAFF';

\echo '==== phase 2: all tests passed ===='
