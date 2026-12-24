-- =============================================================================
-- 排程整理（2026-12-24，POS 暫停營業期間）
--
-- 1. 每天清掉 7 天前的排程執行紀錄（cron.job_run_details）。
--    每分鐘的推送檢查都會留一筆紀錄，從沒清過的話會一直變大，
--    最後撐爆免費方案的 500MB 資料庫上限（資料庫變成只能讀、不能結帳）。
--    時間：每天台灣 03:23（UTC 19:23），避開整點。
--
-- 2. 官網完整同步改成每 6 小時一次（台灣 02:07、08:07、14:07、20:07）。
--    POS 暫停期間不需要每 30 分鐘同步。
--    重新開張時改回每 30 分鐘：
--      select cron.alter_job((select jobid from cron.job where jobname = 'easystore-pull'), schedule := '7,37 * * * *');
--    並把 index.html 的 AUTO_SYNC 改回 { minutes: [7, 37], hourStep: 1, every: '30 分鐘' }。
--
-- 只在 Supabase 正式庫執行（本機測試環境沒有 pg_cron）。可重複執行。
-- =============================================================================
select cron.schedule(
  'cron-history-cleanup',
  '23 19 * * *',
  $job$ delete from cron.job_run_details where end_time < now() - interval '7 days' $job$
);

select cron.alter_job(
  (select jobid from cron.job where jobname = 'easystore-pull'),
  schedule := '7 */6 * * *'
);
