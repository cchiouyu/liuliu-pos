-- v1.39：記錄每台裝置「上次上線時間」，讓連線狀態視窗顯示已離線裝置最後一次出現的時間。
-- 收銀頁開著時，每台裝置約每 2 分鐘回報一次（畫面切到背景時不回報）。
-- 只存裝置代號、種類、最後登入的員工名稱、是否開列印橋接和時間，不存其他資料。

create table if not exists public.pos_devices (
  device_id   text primary key check (char_length(device_id) between 1 and 40),
  kind        text not null default '',
  staff_name  text not null default '',
  staff_user_id uuid,
  bridge      boolean not null default false,
  first_seen  timestamptz not null default now(),
  last_seen   timestamptz not null default now()
);
alter table public.pos_devices enable row level security;
revoke all on public.pos_devices from public, anon, authenticated;

-- 員工回報「這台還在線上」
create or replace function public.pos_device_heartbeat(p_device_id text, p_kind text, p_bridge boolean)
returns void language plpgsql security definer set search_path = public
as $$
declare
  v_name text;
begin
  if not public.is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;
  if coalesce(p_device_id, '') = '' or char_length(p_device_id) > 40 then
    raise exception 'bad device id' using errcode = '22023';
  end if;
  select coalesce(display_name, '') into v_name from public.staff where user_id = auth.uid();
  insert into public.pos_devices as d (device_id, kind, staff_name, staff_user_id, bridge, last_seen)
  values (p_device_id, left(coalesce(p_kind, ''), 20), coalesce(v_name, ''), auth.uid(), coalesce(p_bridge, false), now())
  on conflict (device_id) do update
    set kind = excluded.kind, staff_name = excluded.staff_name, staff_user_id = excluded.staff_user_id,
        bridge = excluded.bridge, last_seen = now();
end;
$$;
revoke all on function public.pos_device_heartbeat(text, text, boolean) from public, anon;
grant execute on function public.pos_device_heartbeat(text, text, boolean) to authenticated;

-- 員工可讀：最近 60 天出現過的裝置（最多 30 台），最近的在前面
create or replace function public.pos_devices_recent()
returns jsonb language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'device_id', device_id, 'kind', kind, 'staff', staff_name,
             'bridge', bridge, 'last_seen', last_seen) order by last_seen desc)
      from (select * from public.pos_devices
             where last_seen > now() - interval '60 days'
             order by last_seen desc limit 30) x
  ), '[]'::jsonb);
end;
$$;
revoke all on function public.pos_devices_recent() from public, anon;
grant execute on function public.pos_devices_recent() to authenticated;
