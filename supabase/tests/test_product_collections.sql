-- 20261213000005 商品所有分類 的測試
\set ON_ERROR_STOP on
\set STAFF '00000000-0000-0000-0000-0000000000a2'
select t.ok((select bool_and(collections = case when coalesce(btrim(collection), '') = '' then '{}'::text[] else array[collection] end) from public.products), '既有商品的分類補進 collections');
update public.products set easystore_variant_id = 9101 where id = '00000000-0000-0000-0000-000000000003';
set role authenticated;
select t.as_user(:'STAFF');
select t.expect_error($$update public.products set collections = array['x'] where id = '00000000-0000-0000-0000-000000000003'$$, '42501', '官網商品的分類不能在 POS 改');
reset role;
update public.products set easystore_variant_id = null where id = '00000000-0000-0000-0000-000000000003';
