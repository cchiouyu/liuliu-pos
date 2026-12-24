# 陸遛ㄦ文具所 POS

店內收銀系統：結帳、商品庫、促銷、報表、收據與條碼標籤列印。商品、庫存和進價會跟官網（EasyStore）自動同步。

- 網站：https://cchiouyu.github.io/liuliu-pos/
- 使用說明（給店員）：https://cchiouyu.github.io/liuliu-pos/guide/
- 展示模式（不用登入、不會寫入資料）：https://cchiouyu.github.io/liuliu-pos/?demo=1

必須用員工帳號登入才能使用；沒有登入的人讀不到任何資料。

## 檔案
| 位置 | 內容 |
| --- | --- |
| `index.html` | 整個收銀系統（單一網頁） |
| `css/` | 畫面樣式；改了畫面要跑 `css/build.sh` 重新產生 `app.css` |
| `guide/` | 使用說明與截圖 |
| `offline-sheet.html` | 斷網時的紙本記帳單 |
| `sounds/`、`*.png` | 提示音、店徽、付款圖示 |
| `supabase/migrations/` | 資料庫變更檔（依日期順序） |
| `supabase/functions/easystore-sync/` | 官網同步程式 |
| `supabase/tests/`、`tests/` | 自動測試（只連本機測試資料庫） |
| `待辦清單.md` | 目前狀態、重新開張前要做的事、待決定事項 |

## 改版規則
見 `CLAUDE.md`：每次改 `index.html` 都要把左上角版本號加 0.01，並寫一筆「更新內容」。

## 測試
- 資料庫：`supabase/tests/run_tests.sh`
- 畫面：`tests/e2e/setup_db.sh` 準備測試資料庫後，在 `tests/e2e` 執行 `node e2e.js`

## 安全
密碼、金鑰都不放在這個程式庫。網頁裡的 Supabase 金鑰是公開用的，資料靠資料庫的權限規則保護。
