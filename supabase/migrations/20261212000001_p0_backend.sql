-- =============================================================================
-- P0 第一階段：新增功能（相容舊版網頁，可先上線）
--
-- 內容：
--   1. 員工名單 staff ＋ is_staff() / is_manager() 判斷
--   2. 退款紀錄 refunds、庫存異動紀錄 inventory_movements
--   3. orders 新增 client_tx_id（防重複結帳）、cash_received、change_amount、created_by
--   4. print_jobs 新增認領欄位，及 claim / finish / requeue 三個列印函式
--   5. 改版 create_pos_order / refund_pos_order_items / void_pos_order（加入驗算與紀錄）
--   6. 新增 adjust_inventory（進貨／盤點）、get_pos_order_by_tx（查詢結帳是否成立）
--   7. 「只限員工」的新權限規則（舊的全開規則暫時保留，第二階段才移除）
--
-- 相容性：舊版網頁（未登入）在本階段仍可結帳、退貨、作廢；
--         新函式與新資料表一律只開放給已登入且在員工名單中的帳號。
-- 本檔可重複執行（idempotent）。
-- =============================================================================

begin;

-- -----------------------------------------------------------------------------
-- 1. 員工名單
-- -----------------------------------------------------------------------------
create table if not exists public.staff (
  user_id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '',
  role text not null default 'staff' check (role in ('manager', 'staff')),
  active boolean not null default true,
  created_at timestamptz not null default now()
);
alter table public.staff enable row level security;

create or replace function public.is_staff()
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.staff s where s.user_id = auth.uid() and s.active);
$$;

create or replace function public.is_manager()
returns boolean language sql stable security definer set search_path = public
as $$
  select exists (select 1 from public.staff s where s.user_id = auth.uid() and s.active and s.role = 'manager');
$$;

-- 交易函式的存取檢查。過渡期間允許舊版網頁（未登入）呼叫；
-- 第二階段（20261212000002_p0_lockdown.sql）會改成「只限員工」。
create or replace function public.pos_require_access()
returns void language plpgsql stable security definer set search_path = public
as $$
begin
  return;  -- TRANSITION: lockdown migration replaces this body
end;
$$;

create or replace function public.pos_require_staff()
returns void language plpgsql stable security definer set search_path = public
as $$
begin
  if not public.is_staff() then
    raise exception '此帳號未被授權使用 POS' using errcode = '42501';
  end if;
end;
$$;

drop policy if exists "staff read own or manager" on public.staff;
create policy "staff read own or manager" on public.staff
  for select to authenticated using (user_id = auth.uid() or public.is_manager());

-- -----------------------------------------------------------------------------
-- 2. 退款紀錄、庫存異動紀錄
-- -----------------------------------------------------------------------------
create table if not exists public.refunds (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete restrict,
  kind text not null check (kind in ('partial', 'void')),
  amount numeric not null check (amount >= 0),
  refund_method text not null check (refund_method in ('cash', 'line_pay', 'transfer')),
  reason text,
  items jsonb,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid()
);
create index if not exists idx_refunds_created_at on public.refunds (created_at);
create index if not exists idx_refunds_order_id on public.refunds (order_id);
alter table public.refunds enable row level security;

create table if not exists public.inventory_movements (
  id uuid primary key default gen_random_uuid(),
  product_id uuid not null references public.products(id) on delete cascade,
  delta integer not null,
  inventory_after integer not null,
  reason text not null check (reason in ('sale', 'refund', 'void', 'restock', 'stocktake', 'correction', 'damage', 'easystore_sync')),
  order_id uuid references public.orders(id) on delete set null,
  note text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid()
);
create index if not exists idx_inventory_movements_product on public.inventory_movements (product_id, created_at);
alter table public.inventory_movements enable row level security;

-- 新資料表不開放給匿名身份（Supabase 預設會自動授權，這裡收回）
revoke all on public.staff, public.refunds, public.inventory_movements from anon;
revoke all on public.staff, public.refunds, public.inventory_movements from authenticated;
grant select on public.staff, public.refunds, public.inventory_movements to authenticated;

drop policy if exists "staff read refunds" on public.refunds;
create policy "staff read refunds" on public.refunds for select to authenticated using (public.is_staff());
drop policy if exists "staff read inventory_movements" on public.inventory_movements;
create policy "staff read inventory_movements" on public.inventory_movements for select to authenticated using (public.is_staff());

-- -----------------------------------------------------------------------------
-- 3. orders 新欄位
-- -----------------------------------------------------------------------------
alter table public.orders add column if not exists client_tx_id uuid;
alter table public.orders add column if not exists cash_received numeric;
alter table public.orders add column if not exists change_amount numeric;
alter table public.orders add column if not exists created_by uuid default auth.uid();
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'orders_client_tx_id_key') then
    alter table public.orders add constraint orders_client_tx_id_key unique (client_tx_id);
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- 4. 列印佇列
-- -----------------------------------------------------------------------------
alter table public.print_jobs add column if not exists queued_at timestamptz;
update public.print_jobs set queued_at = created_at where queued_at is null;
alter table public.print_jobs alter column queued_at set default now();
alter table public.print_jobs alter column queued_at set not null;
alter table public.print_jobs add column if not exists claimed_by text;
alter table public.print_jobs add column if not exists claimed_at timestamptz;
alter table public.print_jobs add column if not exists attempts integer not null default 0;
alter table public.print_jobs add column if not exists error text;
alter table public.print_jobs add column if not exists created_by uuid default auth.uid();
create index if not exists idx_print_jobs_pending on public.print_jobs (queued_at) where status = 'pending';

-- 認領一張待印工作（一次一張；兩台電腦不會搶到同一張；太舊的工作不自動列印）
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
      order by q.queued_at
      for update skip locked
      limit 1)
  returning j.*;
end;
$$;

-- 回報列印結果
create or replace function public.finish_print_job(p_id uuid, p_ok boolean, p_error text default null)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  perform public.pos_require_staff();
  update public.print_jobs
     set status = case when p_ok then 'printed' else 'failed' end,
         processed_at = now(),
         error = case when p_ok then null else left(coalesce(p_error, ''), 500) end
   where id = p_id and status = 'printing';
end;
$$;

-- 手動重新排入（失敗、逾期未印、或要再印一次）
create or replace function public.requeue_print_job(p_id uuid)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  perform public.pos_require_staff();
  update public.print_jobs
     set status = 'pending', queued_at = now(), claimed_by = null, claimed_at = null, error = null
   where id = p_id;
  if not found then
    raise exception '找不到列印工作 %', p_id using errcode = 'P0002';
  end if;
end;
$$;

-- -----------------------------------------------------------------------------
-- 5. 交易函式
-- -----------------------------------------------------------------------------
create or replace function public._pos_order_result(p_order_id uuid, p_duplicate boolean)
returns jsonb language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'order_id', o.id,
    'order_number', o.order_number,
    'total', o.total,
    'duplicate', p_duplicate,
    'inventories', coalesce((
      select jsonb_agg(jsonb_build_object('product_id', p.id, 'inventory', p.inventory))
        from public.products p
       where p.id in (select oi.product_id from public.order_items oi where oi.order_id = o.id and oi.product_id is not null)
    ), '[]'::jsonb))
  from public.orders o where o.id = p_order_id;
$$;

drop function if exists public.create_pos_order(text, numeric, text, jsonb);
create or replace function public.create_pos_order(
  p_order_number text,
  p_total numeric,
  p_payment_method text,
  p_items jsonb,
  p_client_tx_id uuid default null,
  p_cash_received numeric default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_order_id uuid;
  v_item jsonb;
  v_pid uuid;
  v_qty integer;
  v_price numeric;
  v_sub numeric;
  v_barcode text;
  v_sum numeric := 0;
  v_product_lines integer := 0;
  v_new_inv integer;
  v_locked integer;
  v_expected integer;
begin
  perform public.pos_require_access();

  -- 防重複：同一個交易序號只會成立一次，第二次直接回傳第一次的結果
  if p_client_tx_id is not null then
    select id into v_order_id from public.orders where client_tx_id = p_client_tx_id;
    if found then
      return public._pos_order_result(v_order_id, true);
    end if;
  end if;

  if coalesce(p_payment_method, '') not in ('cash', 'line_pay', 'transfer') then
    raise exception '付款方式不正確：%', p_payment_method using errcode = '22023';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception '訂單沒有任何明細' using errcode = '22023';
  end if;
  if p_total is null or p_total < 0 then
    raise exception '訂單總額不正確' using errcode = '22023';
  end if;

  -- 逐行檢查明細
  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_pid := nullif(v_item->>'product_id', '')::uuid;
    v_qty := (v_item->>'quantity')::integer;
    v_price := (v_item->>'price')::numeric;
    v_sub := (v_item->>'subtotal')::numeric;
    v_barcode := coalesce(v_item->>'barcode', '');
    if v_qty is null or v_price is null or v_sub is null then
      raise exception '明細缺少數量、單價或小計' using errcode = '22023';
    end if;
    if v_pid is not null then
      if v_qty <= 0 then
        raise exception '商品數量必須大於 0' using errcode = '22023';
      end if;
      if v_price < 0 then
        raise exception '商品單價不可為負數' using errcode = '22023';
      end if;
      v_product_lines := v_product_lines + 1;
    else
      if v_barcode not in ('PROMO', 'DISCOUNT') then
        raise exception '非商品明細只能是折扣或促銷' using errcode = '22023';
      end if;
      if v_qty <> 1 or v_price > 0 then
        raise exception '折扣明細格式不正確' using errcode = '22023';
      end if;
    end if;
    if v_sub <> v_price * v_qty then
      raise exception '明細小計與單價×數量不符' using errcode = '22023';
    end if;
    v_sum := v_sum + v_sub;
  end loop;

  if v_product_lines = 0 then
    raise exception '訂單至少要有一件商品' using errcode = '22023';
  end if;
  if v_sum <> p_total then
    raise exception '訂單總額 % 與明細加總 % 不符', p_total, v_sum using errcode = '22023';
  end if;
  if p_payment_method = 'cash' and p_cash_received is not null and p_cash_received < p_total then
    raise exception '收現金額不足' using errcode = '22023';
  end if;

  -- 依商品 id 排序先鎖定，避免兩筆訂單互相等待；同時確認商品都存在
  select count(*) into v_expected
    from (select distinct nullif(e->>'product_id', '')::uuid as pid
            from jsonb_array_elements(p_items) e) d
   where d.pid is not null;
  select count(*) into v_locked from (
    select id from public.products
     where id in (select nullif(e->>'product_id', '')::uuid from jsonb_array_elements(p_items) e)
     order by id
     for update) l;
  if v_locked <> v_expected then
    raise exception '訂單中有商品不存在' using errcode = '22023';
  end if;

  insert into public.orders (order_number, total, payment_method, status, client_tx_id, cash_received, change_amount, created_by)
  values (
    p_order_number, p_total, p_payment_method, 'completed', p_client_tx_id,
    case when p_payment_method = 'cash' then coalesce(p_cash_received, p_total) end,
    case when p_payment_method = 'cash' then coalesce(p_cash_received, p_total) - p_total else 0 end,
    auth.uid())
  on conflict (client_tx_id) do nothing
  returning id into v_order_id;

  if v_order_id is null then
    -- 另一個相同交易序號的請求剛好先完成
    select id into v_order_id from public.orders where client_tx_id = p_client_tx_id;
    return public._pos_order_result(v_order_id, true);
  end if;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_pid := nullif(v_item->>'product_id', '')::uuid;
    v_qty := (v_item->>'quantity')::integer;
    insert into public.order_items (order_id, product_id, barcode, name, variant_name, price, quantity, subtotal)
    values (v_order_id, v_pid, v_item->>'barcode', v_item->>'name', coalesce(v_item->>'variant_name', ''),
            (v_item->>'price')::numeric, v_qty, (v_item->>'subtotal')::numeric);

    if v_pid is not null then
      update public.products
         set inventory = inventory - v_qty, updated_at = now()
       where id = v_pid
      returning inventory into v_new_inv;
      insert into public.inventory_movements (product_id, delta, inventory_after, reason, order_id)
      values (v_pid, -v_qty, v_new_inv, 'sale', v_order_id);
    end if;
  end loop;

  return public._pos_order_result(v_order_id, false);
end;
$$;

-- 查詢某個交易序號是否已成立（網路中斷後確認用）
create or replace function public.get_pos_order_by_tx(p_client_tx_id uuid)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  v_order_id uuid;
begin
  perform public.pos_require_staff();
  select id into v_order_id from public.orders where client_tx_id = p_client_tx_id;
  if v_order_id is null then
    return null;
  end if;
  return public._pos_order_result(v_order_id, true);
end;
$$;

drop function if exists public.refund_pos_order_items(uuid, jsonb);
create or replace function public.refund_pos_order_items(
  p_order_id uuid,
  p_returns jsonb,
  p_refund_method text default null,
  p_reason text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_order record;
  v_ret jsonb;
  v_item record;
  v_return_qty integer;
  v_inventories jsonb := '[]'::jsonb;
  v_new_inv integer;
  v_new_total numeric;
  v_remaining_units integer;
  v_new_status text;
  v_refund_amount numeric;
  v_method text;
  v_any boolean := false;
begin
  perform public.pos_require_access();

  select id, status, total, payment_method into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'order not found: %', p_order_id using errcode = 'P0002';
  end if;
  if v_order.status = 'voided' then
    raise exception 'order already voided: %', p_order_id using errcode = '22023';
  end if;

  v_method := coalesce(nullif(p_refund_method, ''), v_order.payment_method, 'cash');
  if v_method not in ('cash', 'line_pay', 'transfer') then
    raise exception '退款方式不正確：%', v_method using errcode = '22023';
  end if;

  if p_returns is null or jsonb_typeof(p_returns) <> 'array' then
    raise exception '退貨內容格式不正確' using errcode = '22023';
  end if;

  for v_ret in select * from jsonb_array_elements(p_returns)
  loop
    v_return_qty := (v_ret->>'return_qty')::integer;
    if v_return_qty is null or v_return_qty <= 0 then
      continue;
    end if;

    select id, product_id, price, quantity, coalesce(refunded_qty, 0) as refunded_qty
      into v_item
      from public.order_items
     where id = (v_ret->>'order_item_id')::uuid and order_id = p_order_id
     for update;

    if not found then
      raise exception 'order item not found: %', v_ret->>'order_item_id' using errcode = 'P0002';
    end if;
    if v_item.product_id is null or v_item.price < 0 then
      raise exception '只能退商品，不能退折扣或促銷列' using errcode = '22023';
    end if;
    if v_item.refunded_qty + v_return_qty > v_item.quantity then
      raise exception 'refund exceeds quantity for item %', v_item.id using errcode = '22023';
    end if;

    v_any := true;
    update public.order_items set refunded_qty = coalesce(refunded_qty, 0) + v_return_qty where id = v_item.id;

    update public.products
       set inventory = inventory + v_return_qty, updated_at = now()
     where id = v_item.product_id
    returning inventory into v_new_inv;
    if found then
      insert into public.inventory_movements (product_id, delta, inventory_after, reason, order_id)
      values (v_item.product_id, v_return_qty, v_new_inv, 'refund', p_order_id);
      v_inventories := v_inventories || jsonb_build_object('product_id', v_item.product_id, 'inventory', v_new_inv);
    end if;
  end loop;

  if not v_any then
    raise exception '沒有選擇任何退貨數量' using errcode = '22023';
  end if;

  select greatest(0, coalesce(sum((quantity - coalesce(refunded_qty, 0)) * price), 0)),
         coalesce(sum(case when product_id is not null then quantity - coalesce(refunded_qty, 0) else 0 end), 0)
    into v_new_total, v_remaining_units
    from public.order_items
   where order_id = p_order_id;

  v_refund_amount := greatest(0, coalesce(v_order.total, 0) - v_new_total);

  if v_remaining_units <= 0 then
    v_new_status := 'voided';
    update public.orders set total = v_new_total, status = 'voided', voided_at = now() where id = p_order_id;
  else
    v_new_status := 'partial_refund';
    update public.orders set total = v_new_total, status = 'partial_refund' where id = p_order_id;
  end if;

  insert into public.refunds (order_id, kind, amount, refund_method, reason, items)
  values (p_order_id, case when v_new_status = 'voided' then 'void' else 'partial' end,
          v_refund_amount, v_method, nullif(p_reason, ''), p_returns);

  return jsonb_build_object(
    'order_id', p_order_id,
    'status', v_new_status,
    'total', v_new_total,
    'refund_amount', v_refund_amount,
    'refund_method', v_method,
    'inventories', v_inventories);
end;
$$;

drop function if exists public.void_pos_order(uuid);
create or replace function public.void_pos_order(
  p_order_id uuid,
  p_reason text default null,
  p_refund_method text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_order record;
  v_row record;
  v_inventories jsonb := '[]'::jsonb;
  v_new_inv integer;
  v_method text;
begin
  perform public.pos_require_access();

  select id, status, total, payment_method into v_order from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'order not found: %', p_order_id using errcode = 'P0002';
  end if;
  if v_order.status = 'voided' then
    raise exception 'order already voided: %', p_order_id using errcode = '22023';
  end if;

  v_method := coalesce(nullif(p_refund_method, ''), v_order.payment_method, 'cash');
  if v_method not in ('cash', 'line_pay', 'transfer') then
    raise exception '退款方式不正確：%', v_method using errcode = '22023';
  end if;

  for v_row in
    select product_id, (quantity - coalesce(refunded_qty, 0)) as remaining
      from public.order_items
     where order_id = p_order_id and product_id is not null and (quantity - coalesce(refunded_qty, 0)) > 0
     order by product_id
  loop
    update public.products
       set inventory = inventory + v_row.remaining, updated_at = now()
     where id = v_row.product_id
    returning inventory into v_new_inv;
    if found then
      insert into public.inventory_movements (product_id, delta, inventory_after, reason, order_id)
      values (v_row.product_id, v_row.remaining, v_new_inv, 'void', p_order_id);
      v_inventories := v_inventories || jsonb_build_object('product_id', v_row.product_id, 'inventory', v_new_inv);
    end if;
  end loop;

  update public.orders set status = 'voided', voided_at = now() where id = p_order_id;

  insert into public.refunds (order_id, kind, amount, refund_method, reason)
  values (p_order_id, 'void', greatest(0, coalesce(v_order.total, 0)), v_method, nullif(p_reason, ''));

  return jsonb_build_object(
    'order_id', p_order_id,
    'status', 'voided',
    'refund_amount', greatest(0, coalesce(v_order.total, 0)),
    'refund_method', v_method,
    'inventories', v_inventories);
end;
$$;

-- -----------------------------------------------------------------------------
-- 6. 進貨／盤點調整庫存（取代「編輯商品直接改庫存數字」）
-- -----------------------------------------------------------------------------
create or replace function public.adjust_inventory(
  p_product_id uuid,
  p_delta integer default null,
  p_counted integer default null,
  p_reason text default 'correction',
  p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_current integer;
  v_delta integer;
  v_new integer;
begin
  perform public.pos_require_staff();

  if (p_delta is null) = (p_counted is null) then
    raise exception '請擇一提供「增減數量」或「盤點實際數量」' using errcode = '22023';
  end if;
  if coalesce(p_reason, '') not in ('restock', 'stocktake', 'correction', 'damage') then
    raise exception '調整原因不正確：%', p_reason using errcode = '22023';
  end if;

  select inventory into v_current from public.products where id = p_product_id for update;
  if not found then
    raise exception '找不到商品 %', p_product_id using errcode = 'P0002';
  end if;

  v_delta := coalesce(p_delta, p_counted - v_current);
  if v_delta = 0 then
    return jsonb_build_object('product_id', p_product_id, 'inventory', v_current, 'delta', 0);
  end if;

  update public.products set inventory = inventory + v_delta, updated_at = now()
   where id = p_product_id
  returning inventory into v_new;

  insert into public.inventory_movements (product_id, delta, inventory_after, reason, note)
  values (p_product_id, v_delta, v_new, p_reason, nullif(p_note, ''));

  return jsonb_build_object('product_id', p_product_id, 'inventory', v_new, 'delta', v_delta);
end;
$$;

-- -----------------------------------------------------------------------------
-- 7. 權限：函式執行權
-- -----------------------------------------------------------------------------
-- 內部輔助函式：不開放直接呼叫
revoke all on function public.pos_require_access() from public, anon, authenticated;
revoke all on function public.pos_require_staff() from public, anon, authenticated;
revoke all on function public._pos_order_result(uuid, boolean) from public, anon, authenticated;
-- is_staff / is_manager 供權限規則使用
revoke all on function public.is_staff() from public, anon;
revoke all on function public.is_manager() from public, anon;
grant execute on function public.is_staff(), public.is_manager() to authenticated;

-- 新函式：只開放已登入者（函式內再檢查是否為員工）
revoke all on function public.claim_print_job(text, integer) from public, anon;
revoke all on function public.finish_print_job(uuid, boolean, text) from public, anon;
revoke all on function public.requeue_print_job(uuid) from public, anon;
revoke all on function public.get_pos_order_by_tx(uuid) from public, anon;
revoke all on function public.adjust_inventory(uuid, integer, integer, text, text) from public, anon;
grant execute on function public.claim_print_job(text, integer) to authenticated;
grant execute on function public.finish_print_job(uuid, boolean, text) to authenticated;
grant execute on function public.requeue_print_job(uuid) to authenticated;
grant execute on function public.get_pos_order_by_tx(uuid) to authenticated;
grant execute on function public.adjust_inventory(uuid, integer, integer, text, text) to authenticated;

-- 三個交易函式：過渡期間舊版網頁仍需使用，暫時保留 anon（第二階段收回）
revoke all on function public.create_pos_order(text, numeric, text, jsonb, uuid, numeric) from public;
revoke all on function public.refund_pos_order_items(uuid, jsonb, text, text) from public;
revoke all on function public.void_pos_order(uuid, text, text) from public;
grant execute on function public.create_pos_order(text, numeric, text, jsonb, uuid, numeric) to anon, authenticated;
grant execute on function public.refund_pos_order_items(uuid, jsonb, text, text) to anon, authenticated;
grant execute on function public.void_pos_order(uuid, text, text) to anon, authenticated;

-- -----------------------------------------------------------------------------
-- 8. 「只限員工」的資料表權限規則（與舊規則並存，第二階段移除舊規則）
-- -----------------------------------------------------------------------------
drop policy if exists "staff select products" on public.products;
drop policy if exists "staff insert products" on public.products;
drop policy if exists "staff update products" on public.products;
create policy "staff select products" on public.products for select to authenticated using (public.is_staff());
create policy "staff insert products" on public.products for insert to authenticated with check (public.is_staff());
create policy "staff update products" on public.products for update to authenticated using (public.is_staff()) with check (public.is_staff());

drop policy if exists "staff select orders" on public.orders;
create policy "staff select orders" on public.orders for select to authenticated using (public.is_staff());

drop policy if exists "staff select order_items" on public.order_items;
create policy "staff select order_items" on public.order_items for select to authenticated using (public.is_staff());

drop policy if exists "staff select daily_closings" on public.daily_closings;
drop policy if exists "staff insert daily_closings" on public.daily_closings;
drop policy if exists "staff update daily_closings" on public.daily_closings;
create policy "staff select daily_closings" on public.daily_closings for select to authenticated using (public.is_staff());
create policy "staff insert daily_closings" on public.daily_closings for insert to authenticated with check (public.is_staff());
create policy "staff update daily_closings" on public.daily_closings for update to authenticated using (public.is_staff()) with check (public.is_staff());

drop policy if exists "staff select print_jobs" on public.print_jobs;
drop policy if exists "staff insert print_jobs" on public.print_jobs;
create policy "staff select print_jobs" on public.print_jobs for select to authenticated using (public.is_staff());
create policy "staff insert print_jobs" on public.print_jobs for insert to authenticated with check (public.is_staff() and status = 'pending');

drop policy if exists "staff all promotions" on public.promotions;
create policy "staff all promotions" on public.promotions for all to authenticated using (public.is_staff()) with check (public.is_staff());

commit;
