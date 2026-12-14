-- 20261215000013 裝置上次上線時間 的測試
\set ON_ERROR_STOP on
\set STAFF '00000000-0000-0000-0000-0000000000a2'
\set STRANGER '00000000-0000-0000-0000-0000000000a3'
set role authenticated;
select t.as_user(:'STAFF');
select t.ok(jsonb_array_length(public.pos_devices_recent()) = 0, '還沒有裝置回報 → 清單是空的');
select public.pos_device_heartbeat('ipad01', 'iPad', false);
select public.pos_device_heartbeat('laptop1', '電腦', true);
select public.pos_device_heartbeat('ipad01', 'iPad', false);
select t.ok((select jsonb_array_length(r) = 2 and r -> 0 ->> 'device_id' = 'ipad01' and r -> 0 ->> 'staff' <> ''
             and (r -> 1 ->> 'bridge')::boolean from (select public.pos_devices_recent() r) x),
            '同一台回報兩次只算一台；最近回報的排前面；記錄員工名稱和列印橋接');
select t.expect_error($$select public.pos_device_heartbeat('', 'iPad', false)$$, '22023', '沒有裝置代號 → 拒絕');
select t.expect_error($$select count(*) from public.pos_devices$$, '42501', '不能直接讀裝置表');
select t.as_user(:'STRANGER');
select t.expect_error($$select public.pos_device_heartbeat('x1', 'iPad', false)$$, '42501', '不在員工名單 → 不能回報');
select t.expect_error($$select public.pos_devices_recent()$$, '42501', '不在員工名單 → 看不到裝置');
reset role;
