# liuliu-pos 給 Claude 的說明

- **版本號**：每次更新網站（`index.html` 有改動）都要把左上角的 `POS v1.xx` 加 0.01。
  這也是「有新版本，點此更新」提示的依據：版本號沒改，裝置就不會提示更新。
  位置：`index.html` 裡 `POS v1.` 那一行。
  同時要在 `index.html` 的 `APP_CHANGELOG` 最上面加一筆該版本的更新內容（白話、店員看得懂），更新後裝置會跳出來顯示。
  上一版由 Gemini 更新到 v1.04，Claude 從 v1.05 接手。
- **樣式檔**：畫面樣式（Tailwind）是事先做好的 `css/app.css`，不是線上即時版。
  改了 `index.html` 的畫面（用到新的 class）後要跑 `css/build.sh` 重新產生，並一起 commit。
  `index.html` 裡 `css/app.css?v=1.xx` 的版本號要跟 `POS v1.xx` 一起改，裝置才會拿到新的樣式檔（e2e 會檢查這兩件事）。
- 與店長溝通用繁體中文、白話，避免術語。
- 上線進度見 `待辦清單.md`，資料庫步驟見 `supabase/README.md`。
