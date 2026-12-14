#!/usr/bin/env bash
# 在「本機」PostgreSQL 建立一個全新的測試資料庫，依序套用：
#   Supabase 模擬環境 → 正式庫結構快照 → 第一階段 → 測試 → 第二階段 → 測試
# 用法：PGHOST=/tmp PGPORT=5433 PGUSER=postgres ./supabase/tests/run_tests.sh
# ⚠️ 只連本機測試資料庫，請勿指向 Supabase 正式庫。
set -euo pipefail
cd "$(dirname "$0")/.."
DB=liuliu_pos_test
psql -q -d postgres -c "drop database if exists $DB" -c "create database $DB" >/dev/null
run() { psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$1" 2>&1 | grep -v '^$' | grep -vE '^ (as_anon|as_user|ok|expect_error)? *$|^-+$|^\(1 row\)$|^ *$' || true; }
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/supabase_shim.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f schema/baseline_2026-12-12.sql >/dev/null
echo "== 第一階段 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261212000001_p0_backend.sql >/dev/null
echo "== 第一階段 migration 重複執行（應無錯誤）=="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261212000001_p0_backend.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_helpers.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/seed.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_phase1.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 同一交易序號同時送出兩次（併發）=="
TX=44444444-4444-4444-4444-444444444444
ITEMS='[{"product_id":"00000000-0000-0000-0000-000000000002","barcode":"107522","name":"紙膠帶","price":85,"quantity":1,"subtotal":85}]'
before=$(psql -tA -d "$DB" -c "select inventory from products where barcode='107522'")
( psql -q -d "$DB" -c "begin; set local role authenticated; select t.as_user('00000000-0000-0000-0000-0000000000a2'); select public.create_pos_order('LL-T-C1', 85, 'cash', '$ITEMS', '$TX'); select pg_sleep(2); commit;" >/dev/null ) &
sleep 0.5
r2=$(psql -tA -d "$DB" -c "set role authenticated; select t.as_user('00000000-0000-0000-0000-0000000000a2'); select public.create_pos_order('LL-T-C2', 85, 'cash', '$ITEMS', '$TX')" | tail -1)
wait
after=$(psql -tA -d "$DB" -c "select inventory from products where barcode='107522'")
cnt=$(psql -tA -d "$DB" -c "select count(*) from orders where client_tx_id='$TX'")
echo "$r2" | grep -q '"duplicate": true' && echo "PASS  第二個請求等待第一個完成後，回傳 duplicate" || { echo "FAIL  併發重送：$r2"; exit 1; }
[ "$cnt" = 1 ] && echo "PASS  併發重送只成立 1 張訂單" || { echo "FAIL  訂單數 $cnt"; exit 1; }
[ $((before - after)) = 1 ] && echo "PASS  併發重送只扣 1 次庫存" || { echo "FAIL  庫存 $before → $after"; exit 1; }
echo "== 第二階段 migration（上鎖）=="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261212000002_p0_lockdown.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261212000002_p0_lockdown.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_phase2.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 店內庫存 → 網店 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000001_easystore_push.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000001_easystore_push.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_easystore.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 收據樣式 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000004_receipt_templates.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000004_receipt_templates.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_receipt_templates.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 商品所有分類 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000005_product_collections.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000005_product_collections.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_product_collections.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000006_pxpay.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000006_pxpay.sql >/dev/null
# 前面的測試留下的「轉帳」測試資料先改成現金（正式資料庫沒有任何轉帳資料）
psql -q -v ON_ERROR_STOP=1 -d "$DB" -c "update public.refunds set refund_method='cash' where refund_method='transfer'; update public.orders set payment_method='cash' where payment_method='transfer';" >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000007_drop_transfer.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261213000007_drop_transfer.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_pxpay.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 官網同步時間記錄 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261214000008_sync_status.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261214000008_sync_status.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_sync_status.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 作廢訂單不再印收據 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261214000009_void_cancels_print.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261214000009_void_cancels_print.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_void_print.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 程式開發身分 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261214000010_developer_role.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261214000010_developer_role.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_developer_role.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 退貨收回促銷折扣 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261214000011_refund_promo_back.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261214000011_refund_promo_back.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261215000012_product_cost_price.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261215000012_product_cost_price.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_refund_promo_back.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
echo "== 裝置上次上線時間 migration =="
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261215000013_pos_devices.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f migrations/20261215000013_pos_devices.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d "$DB" -f tests/test_pos_devices.sql 2>&1 | grep -E 'PASS|FAIL|ERROR|====' | sed 's/^psql:[^:]*:[0-9]*: NOTICE:  //'
