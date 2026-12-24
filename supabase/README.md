# 資料庫變更與上線步驟（P0 安全與結帳修正）

這個資料夾放的是 Supabase 資料庫的變更檔。**請依照下面順序上線，不要跳步**，
否則店裡的 iPad 會在營業中突然無法結帳。

| 檔案 | 用途 |
| --- | --- |
| `schema/baseline_2026-12-12.sql` | 2026-12-12 正式庫結構的「快照」，只做紀錄與本機測試用。**不要在正式庫執行。** |
| `migrations/20261212000001_p0_backend.sql` | 第一階段：新增員工名單、退款紀錄、庫存異動紀錄、防重複結帳、列印認領等功能。**只新增、不拿掉任何權限**，舊版畫面照常可用。可重複執行。 |
| `migrations/20261212000002_p0_lockdown.sql` | 第二階段：關掉「未登入也能讀寫資料庫」的大門。**只能在新版畫面上線、所有裝置都登入後執行。** 可重複執行。 |
| `rollback/20261212000002_relax_lockdown.sql` | 緊急放寬：第二階段後若已登入的員工遇到「permission denied」，可暫時放寬（未登入仍然擋住）。 |
| `tests/` | 本機自動測試（89 項）。只連本機測試資料庫。 |

---

## 上線步驟

### 步驟 0｜先備份
Supabase 後台 → Database → Backups，確認有今天的備份（或先手動匯出）。

### 步驟 1｜套用第一階段（舊畫面不受影響）
Supabase 後台 → SQL Editor，貼上 `migrations/20261212000001_p0_backend.sql` 全文執行。
執行完舊版 POS 仍可照常結帳，可以先觀察一兩天。

### 步驟 2｜建立員工帳號、關閉公開註冊
1. Authentication → Users → **Add user** → 每位員工（以及「列印用的筆電」）各建立一個 Email + 密碼帳號，勾選 *Auto Confirm User*。
2. Authentication → Sign In / Providers → **關閉「Allow new users to sign up」**（避免陌生人自己註冊）。
   就算忘了關，沒有列入員工名單的帳號也讀不到任何資料，但仍建議關閉。
3. SQL Editor 執行，把帳號加入員工名單（至少要有一位店長 `manager`）：

```sql
-- 店長
insert into public.staff (user_id, display_name, role)
select id, '店長', 'manager' from auth.users where email = '店長的email';

-- 店員／列印筆電
insert into public.staff (user_id, display_name, role)
select id, '店員小陸', 'staff' from auth.users where email = '店員的email';

-- 確認
select s.display_name, s.role, s.active, u.email
from public.staff s join auth.users u on u.id = s.user_id;
```

員工離職時：`update public.staff set active = false where user_id = (select id from auth.users where email = '...');`
（並到 Authentication → Users 刪除或重設密碼。）

### 步驟 3｜上線新版畫面
把新版 `index.html` 合併到 `main`（GitHub Pages 會自動更新）。
每台 iPad 與列印筆電：重新整理頁面 → 用自己的帳號登入 → 試結一筆小額、試印一張收據。

> 新版畫面需要步驟 1 的新功能，**一定要先做步驟 1 再做步驟 3**。

### 步驟 4｜套用第二階段（關門）
確認 **所有裝置都已登入新版**、至少有一位店長後，在 SQL Editor 執行
`migrations/20261212000002_p0_lockdown.sql`。

### 步驟 5｜驗收
- 在一台**沒有登入**的瀏覽器（例如手機無痕模式）打開 POS 網址：應停在登入畫面、看不到任何商品。
- 已登入的 iPad：結帳、退貨、改商品、進貨／盤點、列印都正常。
- 後台 Advisors → Security 不應再出現「RLS policy always true」之類的警告。

### 出問題時
- **某台裝置突然不能用**：多半是沒登入或帳號不在員工名單 → 重新登入／檢查 `staff` 表。
- **已登入員工某功能出現 permission denied**：執行 `rollback/20261212000002_relax_lockdown.sql` 暫時放寬，回報錯誤畫面，修正後再執行一次第二階段。
- **不要**為了「先能用」而把舊的 `using (true)` 全開放規則加回去，那等於把整個資料庫公開在網路上。

---

## 注意事項
- EasyStore 同步（Edge Function `easystore-sync`，原始碼在 `functions/easystore-sync/`）使用 service role。
  - **店內 → 網店**：每筆店內庫存異動（結帳、退貨、作廢、進貨、盤點）若商品有對應 EasyStore，
    會排入 `easystore_outbox`；pg_cron 每分鐘（有待送項目才）呼叫同步程式，用 EasyStore
    `inventory_levels/adjust` 增減主要倉庫庫存。狀態：pending 待送、done 完成、failed 失敗（網店找不到商品等）、
    review 推送中斷不確定是否已扣（不會自動重送，需人工核對網店庫存）。
  - **網店 → 店內**：品名、價格等以官網為準；網店庫存變動以「差額」在資料庫內套用並留紀錄（`easystore_sync`），
    不會蓋掉同時發生的店內結帳。手動同步按鈕會先推送再拉取。
    另有排程 `easystore-pull` 自動完整同步（先推送再拉取，與推送共用執行鎖）：營業時每小時 07、37 分；POS 暫停營業期間（2026-12-24 起）改成每 6 小時，見 `migrations/20261224000014_cron_housekeeping.sql`。
    排程 `cron-history-cleanup` 每天清掉 7 天前的排程執行紀錄，避免資料庫一直變大。
  - 已對應 EasyStore 的商品，POS 不能改品名／價格／SKU／分類／上架狀態（資料庫觸發器擋下），只能改條碼與進貨／盤點。
  - 檢查待送狀況：`select status, count(*) from easystore_outbox group by 1;`
  - 排程：`select * from cron.job_run_details where jobid = (select jobid from cron.job where jobname = 'easystore-push') order by start_time desc limit 5;`（自動拉取把 `easystore-push` 換成 `easystore-pull`）
- 商品的「庫存」欄位改為只能透過結帳、退貨、「進貨」「盤點」按鈕改變，每次都會留下 `inventory_movements` 紀錄。

## 本機測試（工程師用）
需要本機 PostgreSQL（不要連正式庫）：

```bash
PGHOST=/tmp PGPORT=5433 PGUSER=postgres ./supabase/tests/run_tests.sh   # 資料庫（含網店庫存同步 28 項）
```

畫面端對端測試（Playwright + 本機 PostgREST，攔截所有 Supabase 連線，不會碰到正式庫）見 `tests/e2e/`：

```bash
PGHOST=/tmp PGPORT=5433 PGUSER=postgres ./tests/e2e/setup_db.sh
postgrest tests/e2e/pgrst.conf &          # 監聽 127.0.0.1:3901
python3 -m http.server 8765 --bind 127.0.0.1 &   # 在 repo 根目錄
cd tests/e2e && npm install && node e2e.js       # 64 項
```

同步程式（easystore-sync）測試：本機 PostgREST + 模擬 EasyStore，不會碰到正式庫或真的網店：

```bash
PGHOST=/tmp PGPORT=5433 PGUSER=postgres POSTGREST=/path/to/postgrest ./tests/sync/run.sh   # 19 項，需要 deno
```
