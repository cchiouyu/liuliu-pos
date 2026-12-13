-- 部分退貨後不滿促銷門檻時，把促銷折扣收回。
-- refund_pos_order_items 多一個參數 p_promo_back（要收回的促銷折扣金額，預設 0）：
--   由 POS 依原本的促銷規則重算剩下的商品，算出要收回多少；資料庫檢查不會超過這張單還沒收回的促銷折扣，
--   並在明細加一列正數「促銷折扣收回」（barcode = PROMO_BACK），應退金額自動少退這筆。
-- 還沒更新的舊版 POS 不帶這個參數，行為和以前一樣。

drop function if exists public.refund_pos_order_items(uuid, jsonb, text, text);

CREATE OR REPLACE FUNCTION public.refund_pos_order_items(p_order_id uuid, p_returns jsonb, p_refund_method text DEFAULT NULL::text, p_reason text DEFAULT NULL::text, p_promo_back numeric DEFAULT 0)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  v_promo_back numeric := coalesce(p_promo_back, 0);
  v_promo_left numeric;
  v_units_left integer;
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
  if v_method not in ('cash', 'line_pay', 'pxpay') then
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

  -- 退貨後不滿促銷門檻：把原本折掉的促銷金額收回（加一列正數「促銷折扣收回」）
  if v_promo_back < 0 then
    raise exception '收回的促銷折扣不能是負數' using errcode = '22023';
  end if;
  if v_promo_back > 0 then
    select coalesce(sum(case when barcode = 'PROMO' then -subtotal else 0 end), 0)
           - coalesce(sum(case when barcode = 'PROMO_BACK' then subtotal else 0 end), 0),
           coalesce(sum(case when product_id is not null then quantity - coalesce(refunded_qty, 0) else 0 end), 0)
      into v_promo_left, v_units_left
      from public.order_items
     where order_id = p_order_id;
    if v_promo_back > v_promo_left + 0.001 then
      raise exception '收回的促銷折扣（%）超過這張單還沒收回的促銷折扣（%）', v_promo_back, v_promo_left using errcode = '22023';
    end if;
    if v_units_left > 0 then
      insert into public.order_items (order_id, product_id, barcode, name, variant_name, price, quantity, subtotal)
      values (p_order_id, null, 'PROMO_BACK', '促銷折扣收回（退貨後未達門檻）', '', v_promo_back, 1, v_promo_back);
    else
      v_promo_back := 0;
    end if;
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
    'promo_back', v_promo_back,
    'inventories', v_inventories);
end;
$function$;

revoke all on function public.refund_pos_order_items(uuid, jsonb, text, text, numeric) from public, anon;
grant execute on function public.refund_pos_order_items(uuid, jsonb, text, text, numeric) to authenticated;
