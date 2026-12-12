-- =============================================================================
-- 每 30 分鐘自動從官網（EasyStore）完整同步一次：先推送店內異動，再拉官網的
-- 商品資料（品名、價格…）與庫存變動。時間錯開在每小時的 07 分、37 分，
-- 避開整點的系統尖峰。與每分鐘的推送共用執行鎖，不會同時進行。
-- 只在 Supabase 正式庫執行（本機測試環境沒有 pg_cron / pg_net / vault）。
-- =============================================================================
select cron.unschedule('easystore-pull') where exists (select 1 from cron.job where jobname = 'easystore-pull');
select cron.schedule(
  'easystore-pull',
  '7,37 * * * *',
  $job$
  select net.http_post(
    url := 'https://woothajzstivaydxmdcd.supabase.co/functions/v1/easystore-sync',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-sync-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'easystore_cron_secret')),
    body := '{"mode":"full"}'::jsonb,
    timeout_milliseconds := 150000);
  $job$
);
