#!/usr/bin/env bash
# 本機測試 easystore-sync：本機 PostgreSQL + PostgREST + 模擬 EasyStore，不會連到正式庫或真的網店。
# 用法：PGHOST=/tmp PGPORT=5433 PGUSER=postgres POSTGREST=/path/to/postgrest DENO="npx -y deno@latest" ./tests/sync/run.sh
set -euo pipefail
cd "$(dirname "$0")"
export PGOPTIONS="-c client_min_messages=warning"
DB=liuliu_pos_e2e
DENO=${DENO:-deno}
SECRET=e2e-test-secret-e2e-test-secret-0123456789
../e2e/setup_db.sh >/dev/null
psql -q -v ON_ERROR_STOP=1 -d $DB -f ../../supabase/migrations/20261213000001_easystore_push.sql >/dev/null
psql -q -v ON_ERROR_STOP=1 -d $DB <<'SQL'
grant service_role to authenticator;
create schema if not exists vault;
create table if not exists vault.decrypted_secrets (name text, decrypted_secret text);
insert into vault.decrypted_secrets values ('easystore_cron_secret', 'cron-secret');
update products set easystore_variant_id = 9001, easystore_product_id = 1, handle = 'pencil', last_easystore_inventory = 10 where barcode = '107521';
update products set easystore_variant_id = 9002, easystore_product_id = 2, handle = 'tape',   last_easystore_inventory = 10 where barcode = '107522';
SQL
jwt() { python3 -I - "$1" "$SECRET" <<'PY'
import sys,json,hmac,hashlib,base64
b=lambda x: base64.urlsafe_b64encode(x).rstrip(b'=').decode()
h=b(json.dumps({"alg":"HS256","typ":"JWT"}).encode()); p=b(json.dumps({"role":sys.argv[1]}).encode())
s=b(hmac.new(sys.argv[2].encode(), f"{h}.{p}".encode(), hashlib.sha256).digest()); print(f"{h}.{p}.{s}")
PY
}
SRK=$(jwt service_role)
pids=()
cleanup() { kill "${pids[@]}" 2>/dev/null || true; pkill -f "run -A mock.ts" 2>/dev/null || true; pkill -f "run -A ../../supabase/functions/easystore-sync" 2>/dev/null || true; }
trap cleanup EXIT
"$POSTGREST" ../e2e/pgrst.conf >/tmp/pgrst-sync.log 2>&1 & pids+=($!)
$DENO run -A mock.ts >/tmp/mock-sync.log 2>&1 & pids+=($!)
EASYSTORE_SHOP=x EASYSTORE_ACCESS_TOKEN=test-token SYNC_SECRET=manual-secret \
  SUPABASE_URL=http://127.0.0.1:3902 SUPABASE_SERVICE_ROLE_KEY=$SRK EASYSTORE_BASE_URL=http://127.0.0.1:3902 \
  $DENO run -A ../../supabase/functions/easystore-sync/index.ts >/tmp/fn-sync.log 2>&1 & pids+=($!)
for i in $(seq 1 60); do curl -s -o /dev/null http://127.0.0.1:8000 && curl -s -o /dev/null http://127.0.0.1:3902/mock/state && curl -s -o /dev/null http://127.0.0.1:3901/ && break; sleep 1; done

call() { curl -s -w '\n%{http_code}' -X POST http://127.0.0.1:8000 -H "x-sync-secret: $1" -H 'Content-Type: application/json' -d "$2"; }
q() { psql -tA -d $DB -c "$1"; }
es() { curl -s http://127.0.0.1:3902/mock/state | python3 -I -c "import sys,json; print(json.load(sys.stdin)['inv']['$1'])"; }
check() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1（預期 $3，實際 $2）"; exit 1; fi; }
sale() { psql -q -d $DB -c "set role authenticated; select t_as_staff(); select public.create_pos_order('$1', $3*65, 'cash', '[{\"product_id\":\"00000000-0000-0000-0000-00000000000$2\",\"barcode\":\"x\",\"name\":\"x\",\"price\":65,\"quantity\":$3,\"subtotal\":$((65*$3))}]', gen_random_uuid())" >/dev/null; }
psql -q -d $DB -c "create or replace function public.t_as_staff() returns void language sql as \$\$ select set_config('request.jwt.claim.sub','00000000-0000-0000-0000-0000000000a2',false), set_config('request.jwt.claim.role','authenticated',false) \$\$; grant execute on function public.t_as_staff() to authenticated;" >/dev/null

check "密鑰錯誤 → 401" "$(call wrong '{}' | tail -1)" 401

sale LL-S-1 1 2
check "店內賣出 2 件 → 待送 −2" "$(q "select adjustment||'/'||status from easystore_outbox")" "-2/pending"
call cron-secret '{"mode":"push"}' >/dev/null
check "排程推送 → 網店庫存 10→8" "$(es 9001)" 8
check "推送完成" "$(q "select status from easystore_outbox")" done
check "送到主要倉庫（location 77）" "$(curl -s http://127.0.0.1:3902/mock/state | python3 -I -c 'import sys,json; print(json.load(sys.stdin)["calls"][0]["location_id"])')" 77
check "網店基準跟著 −2" "$(q "select last_easystore_inventory from products where barcode='107521'")" 8

r=$(call cron-secret '{"dry_run":false}' ) ; check "排程密鑰只能推送（不跑完整同步）" "$(echo "$r" | head -1 | python3 -I -c 'import sys,json; print(json.load(sys.stdin).get("mode"))')" push

# 網店賣出紙膠帶 3 件；店內再賣出鉛筆 1 件（尚未推送）
curl -s -X POST http://127.0.0.1:3902/mock/set -d '{"inv":{"9002":7}}' >/dev/null
sale LL-S-2 1 1
r=$(call manual-secret '{"dry_run":true}')
check "試跑不推送" "$(q "select count(*) from easystore_outbox where status='pending'")" 1
check "試跑不改庫存" "$(q "select inventory from products where barcode='107522'")" 10
r=$(call manual-secret "{}"); code=$(echo "$r" | tail -1); [ "$code" = 200 ] || echo "$r" | head -1
check "手動完整同步成功" "$code" 200
check "完整同步先推送店內賣出 → 網店鉛筆 8→7" "$(es 9001)" 7
check "店內鉛筆庫存 10−2−1 = 7（沒有重複扣）" "$(q "select inventory from products where barcode='107521'")" 7
check "網店賣出 3 件 → 店內紙膠帶 10→7" "$(q "select inventory from products where barcode='107522'")" 7
check "網店變動留紀錄" "$(q "select count(*) from inventory_movements where reason='easystore_sync' and delta=-3")" 1
check "網店變動不會送回網店" "$(q "select count(*) from easystore_outbox")" 2
check "價格以官網為準（紙膠帶 85→99）" "$(q "select price::int from products where barcode='107522'")" 99
check "官網成本價同步成進價（鉛筆 32.5）" "$(q "select cost_price from products where barcode='107521'")" 32.50
check "官網成本價空白 → 進價維持未填" "$(q "select coalesce(cost_price::text,'null') from products where barcode='107522'")" null
check "抓下官網的所有分類" "$(q "select array_to_string(collections, '|') || '/' || collection from products where barcode='107522'")" "NEW 新品|◆ 紙膠帶/NEW 新品"
# 排程完整同步（每 30 分鐘）：用排程密鑰帶 mode=full
curl -s -X POST http://127.0.0.1:3902/mock/set -d '{"inv":{"9002":5}}' >/dev/null
r=$(call cron-secret '{"mode":"full"}'); check "排程完整同步成功" "$(echo "$r" | tail -1)" 200
check "排程完整同步會拉官網庫存（紙膠帶 7→5）" "$(q "select inventory from products where barcode='107522'")" 5
r=$(call cron-secret '{"mode":"full","dry_run":true}'); check "排程不能試跑（一律正式執行）" "$(echo "$r" | head -1 | python3 -I -c 'import sys,json; print(json.load(sys.stdin).get("dry_run"))')" False

# 同時有另一個同步在跑
q "select public.easystore_acquire_lock('other', 60)" >/dev/null
check "另一個同步執行中 → 409" "$(call manual-secret '{}' | tail -1)" 409
q "select public.easystore_release_lock('other')" >/dev/null

# 網店找不到商品 → 標記失敗，不卡住其他項目
curl -s -X POST http://127.0.0.1:3902/mock/set -d '{"failVariant":"9001"}' >/dev/null
sale LL-S-3 1 1
psql -q -d $DB -c "set role authenticated; select t_as_staff(); select public.create_pos_order('LL-S-4', 65, 'cash', '[{\"product_id\":\"00000000-0000-0000-0000-000000000002\",\"barcode\":\"x\",\"name\":\"x\",\"price\":99,\"quantity\":1,\"subtotal\":99}]', gen_random_uuid())" >/dev/null 2>&1 || true
psql -q -d $DB -c "set role authenticated; select t_as_staff(); select public.create_pos_order('LL-S-5', 99, 'cash', '[{\"product_id\":\"00000000-0000-0000-0000-000000000002\",\"barcode\":\"x\",\"name\":\"x\",\"price\":99,\"quantity\":1,\"subtotal\":99}]', gen_random_uuid())" >/dev/null
call cron-secret '{"mode":"push"}' >/dev/null
check "網店回 404 → 標記失敗" "$(q "select status from easystore_outbox where variant_id=9001 order by id desc limit 1")" failed
check "其他商品照常推送（紙膠帶 5→4）" "$(es 9002)" 4
echo "==== sync: all tests passed ===="
