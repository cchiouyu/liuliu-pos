-- 部分退貨後不滿促銷門檻：收回促銷折扣
do $$
declare
  u uuid := gen_random_uuid();
  p1 uuid := gen_random_uuid(); p2 uuid := gen_random_uuid();
  o uuid := gen_random_uuid();
  i1 uuid; i2 uuid;
  r jsonb;
begin
  insert into auth.users (id, email) values (u, 'promo-back-test@example.com');
  insert into public.staff (user_id, display_name, role) values (u, 'PB', 'staff');
  insert into public.products (id, name, barcode, price, inventory) values
    (p1, 'PB 筆記本', 'PB-1', 320, 10), (p2, 'PB 鋼筆', 'PB-2', 200, 10);
  insert into public.orders (id, order_number, total, payment_method, status) values (o, 'LL-PB-1', 470, 'cash', 'completed');
  insert into public.order_items (order_id, product_id, barcode, name, price, quantity, subtotal) values
    (o, p1, 'PB-1', 'PB 筆記本', 320, 1, 320) returning id into i1;
  insert into public.order_items (order_id, product_id, barcode, name, price, quantity, subtotal) values
    (o, p2, 'PB-2', 'PB 鋼筆', 200, 1, 200) returning id into i2;
  insert into public.order_items (order_id, product_id, barcode, name, price, quantity, subtotal) values
    (o, null, 'PROMO', '促銷：滿 500 折 50', -50, 1, -50);

  perform set_config('request.jwt.claim.sub', u::text, true);

  begin
    perform public.refund_pos_order_items(o, jsonb_build_array(jsonb_build_object('order_item_id', i2, 'return_qty', 1)), 'cash', null, 80);
    raise notice 'FAIL 收回金額超過原本的促銷折扣竟然可以';
  exception when sqlstate '22023' then
    raise notice 'PASS 收回金額不能超過原本的促銷折扣';
  end;

  r := public.refund_pos_order_items(o, jsonb_build_array(jsonb_build_object('order_item_id', i2, 'return_qty', 1)), 'cash', null, 50);
  if (r->>'refund_amount')::numeric = 150 then raise notice 'PASS 退 $200 鋼筆、收回折扣 $50 → 應退 150';
  else raise notice 'FAIL 應退金額 %', r->>'refund_amount'; end if;
  if (select total from public.orders where id = o) = 320 then raise notice 'PASS 訂單剩 320（不再折 50）';
  else raise notice 'FAIL 訂單剩 %', (select total from public.orders where id = o); end if;
  if exists (select 1 from public.order_items where order_id = o and barcode = 'PROMO_BACK' and subtotal = 50) then raise notice 'PASS 明細多一列「促銷折扣收回」+50';
  else raise notice 'FAIL 沒有促銷折扣收回列'; end if;

  begin
    perform public.refund_pos_order_items(o, jsonb_build_array(jsonb_build_object('order_item_id', (select id from public.order_items where order_id = o and barcode = 'PROMO_BACK'), 'return_qty', 1)));
    raise notice 'FAIL 促銷折扣收回列竟然可以退';
  exception when sqlstate '22023' then
    raise notice 'PASS 促銷折扣收回列不能退';
  end;

  r := public.refund_pos_order_items(o, jsonb_build_array(jsonb_build_object('order_item_id', i1, 'return_qty', 1)), 'cash', null, 0);
  if (r->>'refund_amount')::numeric = 320 and r->>'status' = 'voided' then raise notice 'PASS 全部退完 → 退 320、整張作廢';
  else raise notice 'FAIL 全退結果 %', r; end if;
  if (select coalesce(sum(amount), 0) from public.refunds where order_id = o) = 470 then raise notice 'PASS 兩次退款加起來 = 原本收的 470';
  else raise notice 'FAIL 退款合計 %', (select sum(amount) from public.refunds where order_id = o); end if;

  -- 舊版 POS（不帶 p_promo_back）照舊可以退
  perform public.refund_pos_order_items(gen_random_uuid(), '[]'::jsonb);
exception when sqlstate 'P0002' then
  raise notice 'PASS 舊版呼叫方式（不帶收回金額）仍可使用';
  delete from public.inventory_movements where order_id = o;
  delete from public.refunds where order_id = o;
  delete from public.order_items where order_id = o;
  delete from public.orders where id = o;
  delete from public.easystore_outbox where product_id in (p1, p2);
  delete from public.products where id in (p1, p2);
  delete from public.staff where user_id = u;
  delete from auth.users where id = u;
end $$;
