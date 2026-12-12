-- 第一階段（20261212000001）套用後、上鎖前的測試
\set ON_ERROR_STOP on
\set P1 '00000000-0000-0000-0000-000000000001'
\set P2 '00000000-0000-0000-0000-000000000002'
\set P3 '00000000-0000-0000-0000-000000000003'
\set MGR '00000000-0000-0000-0000-0000000000a1'
\set STAFF '00000000-0000-0000-0000-0000000000a2'
\set STRANGER '00000000-0000-0000-0000-0000000000a3'

-- ---------- 過渡期相容：舊版網頁（匿名、4 個參數）仍可結帳 ----------
set role anon;
select t.as_anon();
select t.ok((public.create_pos_order('LL-T-0001', 130, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":2,"subtotal":130}]'::jsonb)
  ->> 'order_number') = 'LL-T-0001', '舊版網頁匿名 4 參數結帳仍可成功');
reset role;
select t.ok((select inventory from products where id = :'P1') = 8, '結帳扣庫存 10 → 8');
select t.ok((select count(*) from inventory_movements where product_id = :'P1' and reason = 'sale') = 1, '結帳寫入庫存異動紀錄');
select t.ok((select cash_received = 130 and change_amount = 0 from orders where order_number = 'LL-T-0001'), '未提供收現時記為剛好收足');

-- ---------- 金額與明細驗算 ----------
set role authenticated;
select t.as_user(:'STAFF');
select t.expect_error($$select public.create_pos_order('LL-T-0002', 1, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000003","barcode":"107523","name":"筆記本","price":320,"quantity":1,"subtotal":320}]')$$,
  '22023', '總額與明細不符 → 拒絕');
select t.expect_error($$select public.create_pos_order('LL-T-0003', -65, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":-1,"subtotal":-65}]')$$,
  '22023', '負數量 → 拒絕（不能用來灌庫存）');
select t.expect_error($$select public.create_pos_order('LL-T-0004', 65, 'bitcoin',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]')$$,
  '22023', '付款方式不在允許清單 → 拒絕');
select t.expect_error($$select public.create_pos_order('LL-T-0005', 15, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65},
    {"product_id":null,"barcode":"FREE","name":"偷改","price":-50,"quantity":1,"subtotal":-50}]')$$,
  '22023', '非 PROMO/DISCOUNT 的負金額列 → 拒絕');
select t.expect_error($$select public.create_pos_order('LL-T-0006', 0, 'cash', '[]')$$,
  '22023', '空訂單 → 拒絕');
select t.expect_error($$select public.create_pos_order('LL-T-0007', 65, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000001","barcode":"107521","name":"鉛筆","price":65,"quantity":1,"subtotal":65}]', null, 50)$$,
  '22023', '收現不足 → 拒絕');
select t.expect_error($$select public.create_pos_order('LL-T-0008', 65, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-0000000000ff","barcode":"X","name":"不存在","price":65,"quantity":1,"subtotal":65}]')$$,
  '22023', '商品不存在 → 拒絕');
reset role;
select t.ok((select count(*) from orders) = 1, '被拒絕的訂單都沒有寫入');
select t.ok((select inventory from products where id = :'P1') = 8, '被拒絕的訂單沒有動到庫存');

-- ---------- 防重複結帳（同一交易序號） ----------
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((public.create_pos_order('LL-T-0010', 485, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000002","barcode":"107522","name":"紙膠帶","price":85,"quantity":1,"subtotal":85},
    {"product_id":"00000000-0000-0000-0000-000000000003","barcode":"107523","name":"筆記本","price":320,"quantity":2,"subtotal":640},
    {"product_id":null,"barcode":"PROMO","name":"促銷：滿500折50","price":-50,"quantity":1,"subtotal":-50},
    {"product_id":null,"barcode":"DISCOUNT","name":"折扣","price":-190,"quantity":1,"subtotal":-190}]',
  '11111111-1111-1111-1111-111111111111', 500) ->> 'duplicate')::boolean = false, '第一次結帳成功（含促銷＋折扣列）');
select t.ok((public.create_pos_order('LL-T-0011', 485, 'cash',
  '[{"product_id":"00000000-0000-0000-0000-000000000002","barcode":"107522","name":"紙膠帶","price":85,"quantity":1,"subtotal":85},
    {"product_id":"00000000-0000-0000-0000-000000000003","barcode":"107523","name":"筆記本","price":320,"quantity":2,"subtotal":640},
    {"product_id":null,"barcode":"PROMO","name":"促銷：滿500折50","price":-50,"quantity":1,"subtotal":-50},
    {"product_id":null,"barcode":"DISCOUNT","name":"折扣","price":-190,"quantity":1,"subtotal":-190}]',
  '11111111-1111-1111-1111-111111111111', 500) ->> 'order_number') = 'LL-T-0010', '同一序號重送 → 回傳第一次的單號');
select t.ok((public.get_pos_order_by_tx('11111111-1111-1111-1111-111111111111') ->> 'order_number') = 'LL-T-0010', '可用序號查詢訂單是否成立');
select t.ok(public.get_pos_order_by_tx('22222222-2222-2222-2222-222222222222') is null, '查無序號回傳 null');
reset role;
select t.ok((select count(*) from orders where client_tx_id = '11111111-1111-1111-1111-111111111111') = 1, '同一序號只成立 1 張訂單');
select t.ok((select inventory from products where id = :'P3') = 8, '重送沒有重複扣庫存（10 → 8）');
select t.ok((select change_amount from orders where order_number = 'LL-T-0010') = 15, '找零 500 − 485 = 15');
select t.ok((select created_by from orders where order_number = 'LL-T-0010') = :'STAFF', '記錄結帳人員');

-- ---------- 新函式只限員工 ----------
set role anon;
select t.as_anon();
select t.expect_error($$select public.adjust_inventory('00000000-0000-0000-0000-000000000001', 5)$$, '42501', '匿名不能呼叫 adjust_inventory');
select t.expect_error($$select * from public.claim_print_job('x')$$, '42501', '匿名不能認領列印');
select t.expect_error($$select * from public.refunds$$, '42501', '匿名不能讀退款紀錄');
reset role;
set role authenticated;
select t.as_user(:'STRANGER');
select t.expect_error($$select public.adjust_inventory('00000000-0000-0000-0000-000000000001', 5)$$, '42501', '已登入但不在員工名單 → 不能調庫存');
select t.expect_error($$select * from public.claim_print_job('x')$$, '42501', '已登入但不在員工名單 → 不能認領列印');
reset role;

-- ---------- 進貨／盤點 ----------
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((public.adjust_inventory(:'P1', 5, null, 'restock') ->> 'inventory')::int = 13, '進貨 +5：8 → 13');
select t.ok((public.adjust_inventory(:'P1', null, 11, 'stocktake') ->> 'delta')::int = -2, '盤點實際 11 件 → 記錄差異 −2');
select t.expect_error($$select public.adjust_inventory('00000000-0000-0000-0000-000000000001', 1, 1, 'restock')$$, '22023', '同時給增減與盤點數 → 拒絕');
select t.expect_error($$select public.adjust_inventory('00000000-0000-0000-0000-000000000001', 1, null, 'sale')$$, '22023', '不允許手動以「銷售」名義調整');
reset role;
select t.ok((select inventory from products where id = :'P1') = 11, '盤點後庫存 11');

-- ---------- 部分退貨 ----------
set role authenticated;
select t.as_user(:'STAFF');
select t.expect_error(format($$select public.refund_pos_order_items(%L, %L)$$,
  (select id from orders where order_number = 'LL-T-0010'),
  jsonb_build_array(jsonb_build_object('order_item_id', (select oi.id from order_items oi join orders o on o.id = oi.order_id where o.order_number = 'LL-T-0010' and oi.barcode = 'DISCOUNT'), 'return_qty', 1))),
  '22023', '不能「退」折扣列');
select t.expect_error(format($$select public.refund_pos_order_items(%L, '[]')$$, (select id from orders where order_number = 'LL-T-0010')),
  '22023', '沒有選任何退貨數量 → 拒絕');
select t.ok((public.refund_pos_order_items(
  (select id from orders where order_number = 'LL-T-0010'),
  jsonb_build_array(jsonb_build_object('order_item_id', (select oi.id from order_items oi join orders o on o.id = oi.order_id where o.order_number = 'LL-T-0010' and oi.barcode = '107523'), 'return_qty', 1)),
  'transfer', '尺寸不合') ->> 'refund_amount')::numeric = 320, '退 1 本筆記本 → 退款 320');
reset role;
select t.ok((select total from orders where order_number = 'LL-T-0010') = 165, '訂單總額 485 → 165');
select t.ok((select status from orders where order_number = 'LL-T-0010') = 'partial_refund', '狀態為部分退貨');
select t.ok((select count(*) = 1 and min(refund_method) = 'transfer' and min(reason) = '尺寸不合' from refunds where kind = 'partial'), '退款紀錄含方式與原因');
select t.ok((select inventory from products where id = :'P3') = 9, '退貨回補庫存 8 → 9');

-- ---------- 作廢 ----------
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((public.void_pos_order((select id from orders where order_number = 'LL-T-0010'), '客人取消') ->> 'refund_amount')::numeric = 165, '作廢退款金額 = 目前總額 165');
select t.expect_error(format($$select public.void_pos_order(%L)$$, (select id from orders where order_number = 'LL-T-0010')), '22023', '重複作廢 → 拒絕');
reset role;
select t.ok((select inventory from products where id = :'P3') = 10 and (select inventory from products where id = :'P2') = 10, '作廢只回補未退的數量（不重複回補）');
select t.ok((select count(*) from refunds where kind = 'void') = 1, '作廢寫入退款紀錄');

-- ---------- 列印佇列 ----------
insert into print_jobs (id, job_type, payload, status, created_at, queued_at) values
  ('00000000-0000-0000-0000-0000000000b1', 'receipt', '{"order_number":"OLD"}', 'pending', now() - interval '2 days', now() - interval '2 days'),
  ('00000000-0000-0000-0000-0000000000b2', 'receipt', '{"order_number":"NEW1"}', 'pending', now() - interval '1 minute', now() - interval '1 minute'),
  ('00000000-0000-0000-0000-0000000000b3', 'receipt', '{"order_number":"NEW2"}', 'pending', now(), now());
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((select payload->>'order_number' from public.claim_print_job('筆電A')) = 'NEW1', '依排入順序認領最早的新工作');
select t.ok((select payload->>'order_number' from public.claim_print_job('筆電B')) = 'NEW2', '第二台認領到下一張，不會搶到同一張');
select t.ok((select count(*) from public.claim_print_job('筆電A')) = 0, '兩天前的舊工作不會被自動列印');
select public.finish_print_job('00000000-0000-0000-0000-0000000000b2', true);
select public.finish_print_job('00000000-0000-0000-0000-0000000000b3', false, '印表機沒紙');
select public.finish_print_job('00000000-0000-0000-0000-0000000000b2', false, '重複回報');
reset role;
select t.ok((select status = 'printed' and processed_at is not null from print_jobs where id = '00000000-0000-0000-0000-0000000000b2'), '成功 → printed（重複回報不會改掉）');
select t.ok((select status = 'failed' and error = '印表機沒紙' from print_jobs where id = '00000000-0000-0000-0000-0000000000b3'), '失敗 → failed 並記錄原因');
set role authenticated;
select t.as_user(:'STAFF');
select public.requeue_print_job('00000000-0000-0000-0000-0000000000b1');
select t.ok((select payload->>'order_number' from public.claim_print_job('筆電A')) = 'OLD', '手動重新排入的舊工作可以被列印');
reset role;

-- ---------- 新規則：員工可讀寫、非員工看不到 ----------
set role authenticated;
select t.as_user(:'STRANGER');
-- 過渡期舊規則仍在，所以非員工此時仍看得到（第二階段後才擋）
select t.ok((select count(*) from products) = 3, '過渡期：舊全開規則仍有效（預期中）');
reset role;

\echo '==== phase 1: all tests passed ===='
