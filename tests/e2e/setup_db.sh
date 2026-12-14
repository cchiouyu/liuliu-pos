#!/usr/bin/env bash
# 建立本機端對端測試資料庫 liuliu_pos_e2e（套用兩階段 migration + 測試資料）
# 用法：PGHOST=/tmp PGPORT=5433 PGUSER=postgres ./tests/e2e/setup_db.sh
# ⚠️ 只連本機測試資料庫，請勿指向 Supabase 正式庫。
set -euo pipefail
export PGOPTIONS="-c client_min_messages=warning"
cd "$(dirname "$0")/../../supabase"
DB=liuliu_pos_e2e
psql -q -d postgres -c "drop database if exists $DB with (force)" -c "create database $DB" >/dev/null
for f in tests/supabase_shim.sql schema/baseline_2026-12-12.sql \
         migrations/20261212000001_p0_backend.sql migrations/20261212000002_p0_lockdown.sql \
         migrations/20261213000001_easystore_push.sql migrations/20261213000004_receipt_templates.sql migrations/20261213000005_product_collections.sql migrations/20261213000006_pxpay.sql migrations/20261213000007_drop_transfer.sql migrations/20261214000008_sync_status.sql migrations/20261214000009_void_cancels_print.sql migrations/20261214000010_developer_role.sql migrations/20261214000011_refund_promo_back.sql migrations/20261215000012_product_cost_price.sql migrations/20261215000013_pos_devices.sql; do
  psql -q -v ON_ERROR_STOP=1 -d "$DB" -f "$f" >/dev/null
done
psql -q -v ON_ERROR_STOP=1 -d "$DB" <<'SQL'
do $$ begin create role authenticator login noinherit; exception when duplicate_object then null; end $$;
grant anon, authenticated to authenticator;
insert into auth.users (id, email) values
  ('00000000-0000-0000-0000-0000000000a2', 'staff@test'),
  ('00000000-0000-0000-0000-0000000000a3', 'stranger@test');
insert into public.staff (user_id, display_name, role) values
  ('00000000-0000-0000-0000-0000000000a2', '小陸', 'staff');
insert into public.products (id, name, barcode, price, inventory) values
  ('00000000-0000-0000-0000-000000000001', '鉛筆', '107521', 65, 10),
  ('00000000-0000-0000-0000-000000000002', '紙膠帶', '107522', 85, 10),
  ('00000000-0000-0000-0000-000000000003', '筆記本', '107523', 320, 10);
insert into public.promotions (name, promo_type, threshold_amount, discount_amount, scope_type, active)
  values ('滿 500 折 50', 'spend_off', 500, 50, 'all', true);
SQL
echo "liuliu_pos_e2e ready"
