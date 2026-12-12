-- =============================================================================
-- 收據樣式（明細收據上方的店家資料、結尾文字）
-- 可以存多份（例如「平常」「市集擺攤」），其中一份是「使用中」，所有裝置共用。
-- 結帳時會把使用中的樣式內容一起放進列印工作，補印舊單也維持原本印出的內容。
-- 可重複執行。
-- =============================================================================
create table if not exists public.receipt_templates (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(btrim(name)) between 1 and 40),
  store jsonb not null default '{}'::jsonb
    check (jsonb_typeof(store) = 'object' and length(store::text) <= 4000),
  is_active boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid()
);
create unique index if not exists receipt_templates_one_active on public.receipt_templates (is_active) where is_active;

alter table public.receipt_templates enable row level security;
revoke all on public.receipt_templates from anon;
grant select, insert, update, delete on public.receipt_templates to authenticated;

drop policy if exists receipt_templates_staff_select on public.receipt_templates;
create policy receipt_templates_staff_select on public.receipt_templates for select to authenticated using (public.is_staff());
drop policy if exists receipt_templates_staff_insert on public.receipt_templates;
create policy receipt_templates_staff_insert on public.receipt_templates for insert to authenticated with check (public.is_staff());
drop policy if exists receipt_templates_staff_update on public.receipt_templates;
create policy receipt_templates_staff_update on public.receipt_templates for update to authenticated using (public.is_staff()) with check (public.is_staff());
drop policy if exists receipt_templates_staff_delete on public.receipt_templates;
create policy receipt_templates_staff_delete on public.receipt_templates for delete to authenticated using (public.is_staff());

-- 使用中的樣式不能刪除（要先把別份設為使用中）
create or replace function public._receipt_templates_guard_delete()
returns trigger language plpgsql set search_path = public
as $$
begin
  if old.is_active then
    raise exception '使用中的收據樣式不能刪除，請先把其他樣式設為使用中' using errcode = '23514';
  end if;
  return old;
end;
$$;
drop trigger if exists trg_receipt_templates_guard_delete on public.receipt_templates;
create trigger trg_receipt_templates_guard_delete before delete on public.receipt_templates
  for each row execute function public._receipt_templates_guard_delete();

-- 切換使用中的樣式（一次完成，不會出現兩份同時使用中或都沒有的情況）
create or replace function public.set_active_receipt_template(p_id uuid)
returns void language plpgsql security invoker set search_path = public
as $$
begin
  if not public.is_staff() then
    raise exception '只有員工可以切換收據樣式' using errcode = '42501';
  end if;
  if not exists (select 1 from public.receipt_templates where id = p_id) then
    raise exception '找不到這份收據樣式' using errcode = 'P0002';
  end if;
  update public.receipt_templates set is_active = false where is_active and id <> p_id;
  update public.receipt_templates set is_active = true, updated_at = now(), updated_by = auth.uid() where id = p_id;
end;
$$;
revoke all on function public.set_active_receipt_template(uuid) from public, anon;
grant execute on function public.set_active_receipt_template(uuid) to authenticated;

-- 第一份樣式：目前收據上的內容
insert into public.receipt_templates (name, store, is_active)
select '平常', jsonb_build_object(
  'name', '陸遛ㄦ文具所',
  'ig', '@666_sasa',
  'address', '台中市西區忠仁街94號一樓',
  'hours1', '週一至六 13:00–19:00',
  'hours2', '週日 13:00–18:00',
  'note', '',
  'thanks', '謝謝你來玩'), true
where not exists (select 1 from public.receipt_templates);
