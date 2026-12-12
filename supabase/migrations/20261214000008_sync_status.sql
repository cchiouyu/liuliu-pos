-- v1.14：記錄「官網商品同步」最後一次的時間與結果，讓 POS 的同步視窗顯示
-- 自動同步（每 30 分鐘）和手動同步都會記錄；試跑（dry run）與只推送庫存的排程不記錄。

alter table public.easystore_sync_state
  add column if not exists last_attempt_at timestamptz,
  add column if not exists last_attempt_ok boolean,
  add column if not exists last_attempt_source text,
  add column if not exists last_attempt_note text,
  add column if not exists last_success_at timestamptz;

-- 只有同步程式（service_role）能寫入
create or replace function public.easystore_record_sync(p_ok boolean, p_source text, p_note text)
returns void language sql security definer set search_path = public
as $$
  update public.easystore_sync_state
     set last_attempt_at = now(),
         last_attempt_ok = p_ok,
         last_attempt_source = left(coalesce(p_source, ''), 20),
         last_attempt_note = left(coalesce(p_note, ''), 500),
         last_success_at = case when p_ok then now() else last_success_at end
   where id = 1;
$$;
revoke all on function public.easystore_record_sync(boolean, text, text) from public, anon, authenticated;
grant execute on function public.easystore_record_sync(boolean, text, text) to service_role;

-- 員工可讀：上次同步時間、結果、是否正在同步
create or replace function public.easystore_sync_info()
returns jsonb language plpgsql stable security definer set search_path = public
as $$
declare
  s public.easystore_sync_state;
begin
  if not public.is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;
  select * into s from public.easystore_sync_state where id = 1;
  return jsonb_build_object(
    'last_attempt_at', s.last_attempt_at,
    'last_attempt_ok', s.last_attempt_ok,
    'last_attempt_source', s.last_attempt_source,
    'last_attempt_note', s.last_attempt_note,
    'last_success_at', s.last_success_at,
    'running', coalesce(s.locked_until > now(), false)
  );
end;
$$;
revoke all on function public.easystore_sync_info() from public, anon;
grant execute on function public.easystore_sync_info() to authenticated;
