-- =============================================================================
-- 每分鐘把「待送網店」的店內庫存異動送到 EasyStore
-- 只在 easystore_outbox 有待送項目時才呼叫同步程式（沒有就不呼叫）。
-- 呼叫用的密鑰在 Vault（easystore_cron_secret），由資料庫隨機產生，不出現在任何程式碼。
-- 只在 Supabase 正式庫執行（本機測試環境沒有 pg_cron / pg_net / vault）。
-- =============================================================================
create extension if not exists pg_cron;

do $$
begin
  if not exists (select 1 from vault.secrets where name = 'easystore_cron_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'easystore_cron_secret',
                                'easystore-sync 排程呼叫用密鑰');
  end if;
end $$;

select cron.unschedule('easystore-push') where exists (select 1 from cron.job where jobname = 'easystore-push');
select cron.schedule(
  'easystore-push',
  '* * * * *',
  $job$
  select net.http_post(
    url := 'https://woothajzstivaydxmdcd.supabase.co/functions/v1/easystore-sync',
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'x-sync-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'easystore_cron_secret')),
    body := '{"mode":"push"}'::jsonb,
    timeout_milliseconds := 55000)
  where exists (select 1 from public.easystore_outbox where status = 'pending');
  $job$
);
