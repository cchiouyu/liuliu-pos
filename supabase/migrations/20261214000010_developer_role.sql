-- 新增「程式開發」身分（role = 'developer'），權限與店長相同。
-- 可重複執行。

alter table public.staff drop constraint if exists staff_role_check;
alter table public.staff add constraint staff_role_check
  check (role in ('manager', 'staff', 'developer'));

-- 店長權限判斷：程式開發也算
create or replace function public.is_manager()
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.staff s
    where s.user_id = auth.uid() and s.active and s.role in ('manager', 'developer')
  );
$$;
revoke all on function public.is_manager() from public, anon;
grant execute on function public.is_manager() to authenticated;
