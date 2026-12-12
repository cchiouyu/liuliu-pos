-- =============================================================================
-- 正式資料庫結構快照（2026-12-12，依 Supabase 唯讀查詢結果整理）
--
-- 用途：紀錄「修改前」的正式資料庫長什麼樣子，並供本機測試重建。
-- ⚠️ 請勿在正式資料庫執行本檔：這些表與函式在正式庫都已存在。
-- 函式內容與正式庫相同，只整理了縮排。
-- =============================================================================

create table public.products (
  id uuid primary key default gen_random_uuid(),
  handle text,
  name text not null,
  variant_name text,
  option_name text,
  barcode text not null unique,
  price numeric not null default 0,
  inventory integer not null default 0,
  sku text,
  image_url text,
  collection text,
  published boolean not null default true,
  enabled boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  easystore_product_id bigint,
  easystore_variant_id bigint,
  last_easystore_inventory integer,
  factory_barcode text
);
create unique index products_easystore_variant_id_key on public.products (easystore_variant_id) where (easystore_variant_id is not null);
create unique index products_factory_barcode_unique on public.products (factory_barcode) where ((factory_barcode is not null) and (factory_barcode <> ''::text));

create table public.orders (
  id uuid primary key default gen_random_uuid(),
  order_number text unique,
  total numeric not null default 0,
  payment_method text,
  created_at timestamptz not null default now(),
  status text default 'completed'::text,
  voided_at timestamptz
);
create index idx_orders_created_at on public.orders (created_at);

create table public.order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  product_id uuid references public.products(id),
  barcode text,
  name text,
  variant_name text,
  price numeric not null default 0,
  quantity integer not null default 1,
  subtotal numeric not null default 0,
  created_at timestamptz not null default now(),
  refunded_qty integer default 0
);
create index idx_order_items_order_id on public.order_items (order_id);

create table public.daily_closings (
  id uuid primary key default gen_random_uuid(),
  closing_date date not null unique,
  total_revenue numeric not null default 0,
  transaction_count integer not null default 0,
  created_at timestamptz not null default now(),
  cash_total numeric default 0,
  linepay_total numeric default 0,
  transfer_total numeric default 0
);

create table public.print_jobs (
  id uuid primary key default gen_random_uuid(),
  job_type text not null,
  payload jsonb not null,
  status text not null default 'pending'::text,
  created_at timestamptz not null default now(),
  processed_at timestamptz
);

create table public.promotions (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  promo_type text not null check (promo_type = any (array['spend_off','spend_percent','buy_n_get_m','nth_discount'])),
  threshold_amount integer,
  discount_amount integer,
  buy_qty integer,
  free_qty integer,
  discount_rate integer,
  scope_type text not null default 'all' check (scope_type = any (array['all','collection','barcodes'])),
  scope_value text default '',
  start_date date,
  end_date date,
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

-- RLS：6 張表都已啟用，但都只有一條「所有人無條件全部允許」的規則
alter table public.products enable row level security;
alter table public.orders enable row level security;
alter table public.order_items enable row level security;
alter table public.daily_closings enable row level security;
alter table public.print_jobs enable row level security;
alter table public.promotions enable row level security;
create policy "pos allow all products" on public.products for all using (true) with check (true);
create policy "pos allow all orders" on public.orders for all using (true) with check (true);
create policy "pos allow all order_items" on public.order_items for all using (true) with check (true);
create policy "pos allow all daily_closings" on public.daily_closings for all using (true) with check (true);
create policy "pos allow all print_jobs" on public.print_jobs for all using (true) with check (true);
create policy "Allow POS full access on promotions" on public.promotions for all using (true) with check (true);

alter publication supabase_realtime add table public.print_jobs;

-- ---------------------------------------------------------------------------
-- 原始 RPC（修改前版本）
-- ---------------------------------------------------------------------------
create or replace function public.create_pos_order(p_order_number text, p_total numeric, p_payment_method text, p_items jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_order_id uuid;
  v_item jsonb;
  v_inventories jsonb := '[]'::jsonb;
  v_new_inv integer;
begin
  insert into public.orders (order_number, total, payment_method, status)
  values (p_order_number, p_total, p_payment_method, 'completed')
  returning id into v_order_id;

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    insert into public.order_items (order_id, product_id, barcode, name, variant_name, price, quantity, subtotal)
    values (
      v_order_id,
      nullif(v_item->>'product_id', '')::uuid,
      v_item->>'barcode',
      v_item->>'name',
      coalesce(v_item->>'variant_name', ''),
      (v_item->>'price')::numeric,
      (v_item->>'quantity')::integer,
      (v_item->>'subtotal')::numeric
    );

    if nullif(v_item->>'product_id', '') is not null then
      update public.products
      set inventory = inventory - (v_item->>'quantity')::integer, updated_at = now()
      where id = (v_item->>'product_id')::uuid
      returning inventory into v_new_inv;

      v_inventories := v_inventories || jsonb_build_object('product_id', v_item->>'product_id', 'inventory', v_new_inv);
    end if;
  end loop;

  return jsonb_build_object('order_id', v_order_id, 'order_number', p_order_number, 'inventories', v_inventories);
end;
$function$;

create or replace function public.refund_pos_order_items(p_order_id uuid, p_returns jsonb)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_status text;
  v_ret jsonb;
  v_item record;
  v_return_qty integer;
  v_inventories jsonb := '[]'::jsonb;
  v_new_inv integer;
  v_new_total numeric;
  v_remaining_units integer;
  v_new_status text;
begin
  select status into v_status from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'order not found: %', p_order_id;
  end if;
  if v_status = 'voided' then
    raise exception 'order already voided: %', p_order_id;
  end if;

  for v_ret in select * from jsonb_array_elements(p_returns)
  loop
    v_return_qty := (v_ret->>'return_qty')::integer;
    if v_return_qty is null or v_return_qty <= 0 then
      continue;
    end if;

    select id, product_id, quantity, coalesce(refunded_qty, 0) as refunded_qty
    into v_item
    from public.order_items
    where id = (v_ret->>'order_item_id')::uuid and order_id = p_order_id
    for update;

    if not found then
      raise exception 'order item not found: %', v_ret->>'order_item_id';
    end if;
    if v_item.refunded_qty + v_return_qty > v_item.quantity then
      raise exception 'refund exceeds quantity for item %', v_item.id;
    end if;

    update public.order_items set refunded_qty = coalesce(refunded_qty, 0) + v_return_qty where id = v_item.id;

    if v_item.product_id is not null then
      update public.products set inventory = inventory + v_return_qty, updated_at = now()
      where id = v_item.product_id
      returning inventory into v_new_inv;
      v_inventories := v_inventories || jsonb_build_object('product_id', v_item.product_id, 'inventory', v_new_inv);
    end if;
  end loop;

  select greatest(0, coalesce(sum((quantity - coalesce(refunded_qty, 0)) * price), 0)),
         coalesce(sum(case when product_id is not null then quantity - coalesce(refunded_qty, 0) else 0 end), 0)
  into v_new_total, v_remaining_units
  from public.order_items
  where order_id = p_order_id;

  if v_remaining_units <= 0 then
    v_new_status := 'voided';
    update public.orders set total = v_new_total, status = 'voided', voided_at = now() where id = p_order_id;
  else
    v_new_status := 'partial_refund';
    update public.orders set total = v_new_total, status = 'partial_refund' where id = p_order_id;
  end if;

  return jsonb_build_object('order_id', p_order_id, 'status', v_new_status, 'total', v_new_total, 'inventories', v_inventories);
end;
$function$;

create or replace function public.void_pos_order(p_order_id uuid)
 returns jsonb language plpgsql security definer set search_path to 'public'
as $function$
declare
  v_status text;
  v_row record;
  v_inventories jsonb := '[]'::jsonb;
  v_new_inv integer;
begin
  select status into v_status from public.orders where id = p_order_id for update;
  if not found then
    raise exception 'order not found: %', p_order_id;
  end if;
  if v_status = 'voided' then
    raise exception 'order already voided: %', p_order_id;
  end if;

  for v_row in
    select product_id, (quantity - coalesce(refunded_qty, 0)) as remaining
    from public.order_items
    where order_id = p_order_id and product_id is not null and (quantity - coalesce(refunded_qty, 0)) > 0
  loop
    update public.products set inventory = inventory + v_row.remaining, updated_at = now()
    where id = v_row.product_id
    returning inventory into v_new_inv;
    v_inventories := v_inventories || jsonb_build_object('product_id', v_row.product_id, 'inventory', v_new_inv);
  end loop;

  update public.orders set status = 'voided', voided_at = now() where id = p_order_id;

  return jsonb_build_object('order_id', p_order_id, 'status', 'voided', 'inventories', v_inventories);
end;
$function$;
