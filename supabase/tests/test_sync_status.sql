-- 20261214000008 官網同步時間記錄 的測試
\set ON_ERROR_STOP on
\set STAFF '00000000-0000-0000-0000-0000000000a2'
\set STRANGER '00000000-0000-0000-0000-0000000000a3'
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((public.easystore_sync_info() ->> 'last_attempt_at') is null, '還沒同步過 → 沒有時間');
select t.expect_error($$select public.easystore_record_sync(true, 'manual', 'x')$$, '42501', '店員不能自己寫同步紀錄');
select t.as_user(:'STRANGER');
select t.expect_error($$select public.easystore_sync_info()$$, '42501', '不在員工名單 → 看不到同步狀態');
reset role;
set role service_role;
select public.easystore_record_sync(true, 'auto', '新增 0、更新 3、庫存調整 1');
select public.easystore_record_sync(false, 'manual', '連線逾時');
reset role;
set role authenticated;
select t.as_user(:'STAFF');
select t.ok((select (i ->> 'last_attempt_ok')::boolean = false and i ->> 'last_attempt_note' = '連線逾時'
                    and i ->> 'last_attempt_source' = 'manual' and (i ->> 'last_success_at') is not null
                    and (i ->> 'running')::boolean = false
             from (select public.easystore_sync_info() i) x), '失敗也記錄，但保留上次成功的時間');
reset role;
