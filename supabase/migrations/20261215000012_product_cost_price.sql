-- 商品進價（成本價）：由官網 EasyStore 的「成本價」同步進來，報表用來估算毛利。
-- 沒填（不知道）就是 null，報表不會把它算進毛利。
alter table public.products
  add column if not exists cost_price numeric(12, 2);

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'products_cost_price_nonneg') then
    alter table public.products
      add constraint products_cost_price_nonneg check (cost_price is null or cost_price >= 0);
  end if;
end $$;

comment on column public.products.cost_price is '進價（成本價），從官網同步；null = 還沒填';
