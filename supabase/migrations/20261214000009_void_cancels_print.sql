-- v1.16：作廢的訂單不再印收據
-- 1. 訂單作廢時，還沒印的收據（pending）改成 cancelled
-- 2. 筆電認領列印工作時，跳過已作廢訂單的收據（第二道保險）
-- 3. 已作廢訂單的收據不能再「重印」
-- 4. 把目前已作廢訂單卡在 pending 的收據改成 cancelled

create or replace function public._cancel_print_jobs_on_void()
returns trigger language plpgsql security definer set search_path = public
as $$
begin
  if new.status = 'voided' and old.status is distinct from 'voided' then
    update public.print_jobs
       set status = 'cancelled', processed_at = now(), error = '訂單已作廢'
     where status = 'pending'
       and payload ->> 'order_number' = new.order_number;
  end if;
  return new;
end;
$$;
revoke all on function public._cancel_print_jobs_on_void() from public, anon, authenticated;

drop trigger if exists trg_cancel_print_jobs_on_void on public.orders;
create trigger trg_cancel_print_jobs_on_void
  after update of status on public.orders
  for each row execute function public._cancel_print_jobs_on_void();

create or replace function public.claim_print_job(p_device text, p_max_age_minutes integer default 10)
returns setof public.print_jobs
language plpgsql security definer set search_path = public
as $$
begin
  perform public.pos_require_staff();
  return query
  update public.print_jobs j
     set status = 'printing', claimed_by = left(coalesce(p_device, ''), 80), claimed_at = now(), attempts = j.attempts + 1
   where j.id = (
     select q.id from public.print_jobs q
      where q.status = 'pending'
        and q.queued_at > now() - make_interval(mins => greatest(1, least(coalesce(p_max_age_minutes, 10), 1440)))
        and not exists (select 1 from public.orders o
                         where o.order_number = q.payload ->> 'order_number' and o.status = 'voided')
      order by q.queued_at
      for update skip locked
      limit 1)
  returning j.*;
end;
$$;

create or replace function public.requeue_print_job(p_id uuid)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  perform public.pos_require_staff();
  if exists (select 1 from public.print_jobs j join public.orders o on o.order_number = j.payload ->> 'order_number'
              where j.id = p_id and o.status = 'voided') then
    raise exception '這張訂單已作廢，不能再印收據' using errcode = '22023';
  end if;
  update public.print_jobs
     set status = 'pending', queued_at = now(), claimed_by = null, claimed_at = null, error = null
   where id = p_id;
  if not found then
    raise exception '找不到列印工作 %', p_id using errcode = 'P0002';
  end if;
end;
$$;

update public.print_jobs j
   set status = 'cancelled', processed_at = now(), error = '訂單已作廢'
  from public.orders o
 where j.status = 'pending'
   and o.order_number = j.payload ->> 'order_number'
   and o.status = 'voided';
