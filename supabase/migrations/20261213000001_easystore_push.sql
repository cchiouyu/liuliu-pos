-- =============================================================================
-- 店內庫存異動 → 同步扣／加網店（EasyStore）庫存
--
-- 1. easystore_outbox：每筆店內庫存異動（結帳、退貨、作廢、進貨、盤點…）
--    只要商品有對應 EasyStore，就自動排入「待送網店」清單。
-- 2. 同步程式（Edge Function easystore-sync）每分鐘把待送項目用 EasyStore
--    「增減庫存」接口送出，成功後同步調整 last_easystore_inventory，
--    避免下次從網店拉庫存時重複計算。
-- 3. 從網店拉庫存改用 apply_easystore_inventory()：在資料庫內鎖定商品後
--    以「差額」加減，不再整筆覆寫，不會蓋掉同時發生的店內結帳；並留下異動紀錄。
-- 4. easystore_sync_state：同一時間只允許一個同步程式執行（推送與拉取不重疊）。
-- 5. 價格以官網為準：已對應 EasyStore 的商品，POS 端不能改品名、價格等官網欄位。
--
-- 本檔可重複執行。
-- =============================================================================

begin;

-- ---------------------------------------------------------------------------
-- 1. 待送網店清單
-- ---------------------------------------------------------------------------
create table if not exists public.easystore_outbox (
  id bigint generated always as identity primary key,
  movement_id uuid unique references public.inventory_movements(id) on delete set null,
  product_id uuid not null references public.products(id) on delete cascade,
  variant_id bigint not null,
  adjustment integer not null check (adjustment <> 0),
  reason text not null,
  status text not null default 'pending'
    check (status in ('pending', 'sending', 'done', 'failed', 'review')),
  attempts integer not null default 0,
  last_error text,
  created_at timestamptz not null default now(),
  sent_at timestamptz
);
create index if not exists idx_easystore_outbox_pending
  on public.easystore_outbox (id) where status in ('pending', 'sending');
alter table public.easystore_outbox enable row level security;
revoke all on public.easystore_outbox from public, anon, authenticated;
grant select on public.easystore_outbox to authenticated;
drop policy if exists "staff read easystore_outbox" on public.easystore_outbox;
create policy "staff read easystore_outbox" on public.easystore_outbox
  for select to authenticated using (public.is_staff());

create or replace function public._easystore_enqueue_movement()
returns trigger language plpgsql security definer set search_path = public
as $$
declare
  v_variant bigint;
begin
  if new.reason = 'easystore_sync' or new.delta = 0 then
    return new;
  end if;
  select easystore_variant_id into v_variant from public.products where id = new.product_id;
  if v_variant is not null then
    insert into public.easystore_outbox (movement_id, product_id, variant_id, adjustment, reason)
    values (new.id, new.product_id, v_variant, new.delta, new.reason)
    on conflict (movement_id) do nothing;
  end if;
  return new;
end;
$$;
revoke all on function public._easystore_enqueue_movement() from public, anon, authenticated;

drop trigger if exists trg_easystore_enqueue on public.inventory_movements;
create trigger trg_easystore_enqueue
  after insert on public.inventory_movements
  for each row execute function public._easystore_enqueue_movement();

-- ---------------------------------------------------------------------------
-- 2. 同步程式的執行鎖（租約）
-- ---------------------------------------------------------------------------
create table if not exists public.easystore_sync_state (
  id integer primary key check (id = 1),
  locked_by text,
  locked_until timestamptz
);
insert into public.easystore_sync_state (id) values (1) on conflict (id) do nothing;
alter table public.easystore_sync_state enable row level security;
revoke all on public.easystore_sync_state from public, anon, authenticated;

create or replace function public.easystore_acquire_lock(p_owner text, p_seconds integer)
returns boolean language plpgsql security definer set search_path = public
as $$
begin
  update public.easystore_sync_state
     set locked_by = p_owner,
         locked_until = now() + make_interval(secs => greatest(p_seconds, 10))
   where id = 1
     and (locked_until is null or locked_until < now() or locked_by = p_owner);
  return found;
end;
$$;

create or replace function public.easystore_release_lock(p_owner text)
returns void language sql security definer set search_path = public
as $$
  update public.easystore_sync_state
     set locked_by = null, locked_until = null
   where id = 1 and locked_by = p_owner;
$$;

-- ---------------------------------------------------------------------------
-- 3. 推送：領取待送項目、回報結果
-- ---------------------------------------------------------------------------
create or replace function public.easystore_claim_outbox(p_limit integer default 50)
returns setof public.easystore_outbox
language plpgsql security definer set search_path = public
as $$
begin
  -- 上一次執行中斷、不確定網店是否已扣的項目，改為「待人工確認」，不自動重送（避免重複扣）
  update public.easystore_outbox
     set status = 'review', last_error = coalesce(last_error, '') || ' [推送中斷，請確認網店庫存]'
   where status = 'sending';

  return query
  update public.easystore_outbox o
     set status = 'sending', attempts = o.attempts + 1
   where o.id in (
     select id from public.easystore_outbox
      where status = 'pending'
      order by id
      limit greatest(p_limit, 1)
      for update skip locked)
  returning o.*;
end;
$$;

-- p_result: 'ok' 成功；'retry' 暫時失敗，稍後重送；'failed' 不會成功（例如網店找不到商品）
create or replace function public.easystore_finish_outbox(p_id bigint, p_result text, p_error text default null)
returns void language plpgsql security definer set search_path = public
as $$
declare
  v_row public.easystore_outbox;
begin
  select * into v_row from public.easystore_outbox where id = p_id for update;
  if not found or v_row.status <> 'sending' then
    return;
  end if;

  if p_result = 'ok' then
    update public.easystore_outbox set status = 'done', sent_at = now(), last_error = null where id = p_id;
    -- 網店庫存已跟著變動：基準值一起調整，下次拉庫存才不會把這筆再算一次
    update public.products
       set last_easystore_inventory = last_easystore_inventory + v_row.adjustment
     where id = v_row.product_id and last_easystore_inventory is not null;
  elsif p_result = 'retry' and v_row.attempts < 20 then
    update public.easystore_outbox set status = 'pending', last_error = p_error where id = p_id;
  else
    update public.easystore_outbox set status = 'failed', last_error = p_error where id = p_id;
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. 拉取：以差額套用網店庫存變動
-- p_rows: [{"id": "<product uuid>", "es_inventory": 12}, ...]
-- ---------------------------------------------------------------------------
create or replace function public.apply_easystore_inventory(p_rows jsonb)
returns jsonb language plpgsql security definer set search_path = public
as $$
declare
  v_item jsonb;
  v_id uuid;
  v_es integer;
  v_last integer;
  v_delta integer;
  v_new integer;
  v_applied integer := 0;
  v_baselined integer := 0;
begin
  for v_item in select * from jsonb_array_elements(coalesce(p_rows, '[]'::jsonb))
  loop
    v_id := (v_item->>'id')::uuid;
    v_es := (v_item->>'es_inventory')::integer;
    continue when v_id is null or v_es is null;

    select last_easystore_inventory into v_last from public.products where id = v_id for update;
    continue when not found;

    if v_last is null then
      update public.products set last_easystore_inventory = v_es where id = v_id;
      v_baselined := v_baselined + 1;
    elsif v_last <> v_es then
      v_delta := v_es - v_last;
      update public.products
         set inventory = inventory + v_delta, last_easystore_inventory = v_es, updated_at = now()
       where id = v_id
      returning inventory into v_new;
      insert into public.inventory_movements (product_id, delta, inventory_after, reason, note, created_by)
      values (v_id, v_delta, v_new, 'easystore_sync', '網店庫存變動', null);
      v_applied := v_applied + 1;
    end if;
  end loop;
  return jsonb_build_object('applied', v_applied, 'baselined', v_baselined);
end;
$$;

-- 排程（pg_cron）呼叫同步程式時使用的密鑰：存在 Supabase Vault（名稱 easystore_cron_secret），
-- 同步程式透過此函式比對，密鑰本身不會出現在程式碼或設定中。
create or replace function public.easystore_check_cron_secret(p_secret text)
returns boolean language plpgsql stable security definer set search_path = public
as $$
declare
  v_secret text;
begin
  if coalesce(p_secret, '') = '' then
    return false;
  end if;
  select decrypted_secret into v_secret from vault.decrypted_secrets where name = 'easystore_cron_secret' limit 1;
  return v_secret is not null and v_secret = p_secret;
end;
$$;

revoke all on function public.easystore_check_cron_secret(text) from public, anon, authenticated;
grant execute on function public.easystore_check_cron_secret(text) to service_role;
revoke all on function public.easystore_acquire_lock(text, integer) from public, anon, authenticated;
revoke all on function public.easystore_release_lock(text) from public, anon, authenticated;
revoke all on function public.easystore_claim_outbox(integer) from public, anon, authenticated;
revoke all on function public.easystore_finish_outbox(bigint, text, text) from public, anon, authenticated;
revoke all on function public.apply_easystore_inventory(jsonb) from public, anon, authenticated;
grant execute on function public.easystore_acquire_lock(text, integer),
                          public.easystore_release_lock(text),
                          public.easystore_claim_outbox(integer),
                          public.easystore_finish_outbox(bigint, text, text),
                          public.apply_easystore_inventory(jsonb)
  to service_role;

-- ---------------------------------------------------------------------------
-- 5. 價格以官網為準：已對應 EasyStore 的商品，POS 端不能改官網欄位
--    （同步程式用 service role 更新，不受限制）
-- ---------------------------------------------------------------------------
create or replace function public._guard_easystore_fields()
returns trigger language plpgsql set search_path = public
as $$
begin
  if current_user in ('authenticated', 'anon') and old.easystore_variant_id is not null then
    if new.name is distinct from old.name
       or new.variant_name is distinct from old.variant_name
       or new.option_name is distinct from old.option_name
       or new.handle is distinct from old.handle
       or new.price is distinct from old.price
       or new.sku is distinct from old.sku
       or new.image_url is distinct from old.image_url
       or new.collection is distinct from old.collection
       or new.published is distinct from old.published
       or new.enabled is distinct from old.enabled then
      raise exception '此商品由官網（EasyStore）同步，品名、價格等請到 EasyStore 後台修改' using errcode = '42501';
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_guard_easystore_fields on public.products;
create trigger trg_guard_easystore_fields
  before update on public.products
  for each row execute function public._guard_easystore_fields();

commit;
