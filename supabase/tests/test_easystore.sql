-- 20261213000001 店內庫存 → 網店 的測試（在第二階段之後執行）
\set ON_ERROR_STOP on
\set P1 '00000000-0000-0000-0000-000000000001'
\set P2 '00000000-0000-0000-0000-000000000002'
\set STAFF '00000000-0000-0000-0000-0000000000a2'

grant usage on schema t to service_role;
grant execute on all functions in schema t to service_role;
-- 準備：P1 已對應 EasyStore（網店庫存基準 = 目前 POS 庫存），P2 沒有對應
update public.products set easystore_variant_id = 9001, last_easystore_inventory = inventory where id = :'P1';
delete from public.easystore_outbox;
select inventory as p1_start from public.products where id = :'P1' \gset

-- ---------- 員工結帳：自動排入待送網店 ----------
set role authenticated;
select t.as_user(:'STAFF');
select public.create_pos_order('LL-ES-0001', 130, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":2,"subtotal":130}]',
  '55555555-5555-5555-5555-555555555501') \gset es_
select public.create_pos_order('LL-ES-0002', 85, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000002","barcode":"107522","name":"紙膠帶","price":85,"quantity":1,"subtotal":85}]',
  '55555555-5555-5555-5555-555555555502') \gset es2_
select t.ok((select count(*) from public.easystore_outbox) = 1, '員工可讀待送清單；只有已對應網店的商品會排入');
select t.ok((select adjustment from public.easystore_outbox) = -2 and (select reason from public.easystore_outbox) = 'sale', '結帳 2 件 → 待送 −2');
select t.expect_error($$insert into public.easystore_outbox (product_id, variant_id, adjustment, reason) values ('00000000-0000-0000-0000-000000000001', 1, 1, 'x')$$, '42501', '員工不能自己塞待送項目');
select t.expect_error($$update public.easystore_outbox set status = 'done'$$, '42501', '員工不能改待送狀態');
select t.expect_error($$select public.easystore_claim_outbox(10)$$, '42501', '員工不能呼叫推送函式');
select t.expect_error($$select public.apply_easystore_inventory('[]')$$, '42501', '員工不能呼叫拉庫存函式');

-- ---------- 價格以官網為準 ----------
select t.expect_error($$update public.products set price = 1 where id = '00000000-0000-0000-0000-000000000001'$$, '42501', '已對應網店的商品不能在 POS 改價格');
select t.expect_error($$update public.products set name = 'x' where id = '00000000-0000-0000-0000-000000000001'$$, '42501', '已對應網店的商品不能在 POS 改品名');
update public.products set barcode = '107521' where id = :'P1';
select t.ok(true, '已對應網店的商品仍可改店內條碼');
update public.products set price = 90 where id = :'P2';
select t.ok((select price from public.products where id = :'P2') = 90, '未對應網店的商品可在 POS 改價格');
reset role;

-- ---------- 同步程式（service role）：推送 ----------
set role service_role;
select t.ok(public.easystore_acquire_lock('A', 60), '同步程式 A 取得執行鎖');
select t.ok(not public.easystore_acquire_lock('B', 60), '同步程式 B 等 A 結束（不重疊）');
select t.ok((select count(*) from public.easystore_claim_outbox(10)) = 1, '領取 1 筆待送');
select t.ok((select status from public.easystore_outbox) = 'sending', '狀態改為傳送中');
select public.easystore_finish_outbox((select id from public.easystore_outbox), 'ok');
select t.ok((select status from public.easystore_outbox) = 'done', '送出成功 → 完成');
select t.ok((select last_easystore_inventory from public.products where id = :'P1') = :p1_start - 2, '網店基準跟著 −2');

-- 拉庫存：網店數字等於基準 → 不重複扣
select public.apply_easystore_inventory(format('[{"id":"%s","es_inventory":%s}]', :'P1', :p1_start - 2)::jsonb);
select t.ok((select inventory from public.products where id = :'P1') = :p1_start - 2, '拉庫存時不會把店內賣出再扣一次');

-- 網店賣出 3 件
select public.apply_easystore_inventory(format('[{"id":"%s","es_inventory":%s}]', :'P1', :p1_start - 5)::jsonb);
select t.ok((select inventory from public.products where id = :'P1') = :p1_start - 5, '網店賣出 3 件 → POS 跟著 −3');
select t.ok((select count(*) from public.inventory_movements where product_id = :'P1' and reason = 'easystore_sync' and delta = -3) = 1, '網店變動有留異動紀錄');
select t.ok((select count(*) from public.easystore_outbox) = 1, '網店來的變動不會再送回網店（不循環）');

-- 拉庫存期間有店內結帳：差額套用，不會蓋掉
reset role;
set role authenticated;
select t.as_user(:'STAFF');
select public.create_pos_order('LL-ES-0003', 65, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]',
  '55555555-5555-5555-5555-555555555503') \gset es3_
reset role;
set role service_role;
select public.apply_easystore_inventory(format('[{"id":"%s","es_inventory":%s}]', :'P1', :p1_start - 6)::jsonb);
select t.ok((select inventory from public.products where id = :'P1') = :p1_start - 7, '店內結帳 −1 與網店賣出 −1 都有算到');

-- 失敗處理
select count(*) from public.easystore_claim_outbox(10);
select public.easystore_finish_outbox((select max(id) from public.easystore_outbox), 'retry', 'HTTP 503');
select t.ok((select status from public.easystore_outbox where id = (select max(id) from public.easystore_outbox)) = 'pending', '暫時失敗 → 稍後重送');
select t.ok((select last_easystore_inventory from public.products where id = :'P1') = :p1_start - 6, '失敗時不動網店基準');
select count(*) from public.easystore_claim_outbox(10);
-- 模擬中斷：沒有回報結果就結束，下一次領取時改為待確認、不重送
select t.ok((select count(*) from public.easystore_claim_outbox(10)) = 0, '中斷的項目不會被自動重送');
select t.ok((select status from public.easystore_outbox where id = (select max(id) from public.easystore_outbox)) = 'review', '中斷的項目改為待人工確認');

-- 服務端可以更新官網欄位
update public.products set price = 70 where id = :'P1';
select t.ok((select price from public.products where id = :'P1') = 70, '同步程式可更新官網價格');

select public.easystore_release_lock('A');
select t.ok(public.easystore_acquire_lock('B', 60), 'A 釋放後 B 可執行');
select public.easystore_release_lock('B');
reset role;

-- ---------- 作廢：加回網店 ----------
set role authenticated;
select t.as_user(:'STAFF');
select public.void_pos_order((select id from public.orders where order_number = 'LL-ES-0001'), '測試作廢', 'cash');
select t.ok((select adjustment from public.easystore_outbox order by id desc limit 1) = 2, '作廢 → 待送 +2（加回網店）');
reset role;

\echo '==== easystore: all tests passed ===='
