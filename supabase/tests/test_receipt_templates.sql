-- 20261213000004 收據樣式 的測試
\set ON_ERROR_STOP on
\set STAFF '00000000-0000-0000-0000-0000000000a2'
\set STRANGER '00000000-0000-0000-0000-0000000000a3'

select t.ok((select count(*) = 1 and bool_and(is_active) and min(name) = '平常' from public.receipt_templates), '建立第一份樣式「平常」並設為使用中');
select t.ok((select store->>'address' = '台中市西區忠仁街94號一樓' from public.receipt_templates where is_active), '第一份樣式帶入目前收據的地址');

set role anon;
select t.as_anon();
select t.expect_error($$select 1 from public.receipt_templates$$, '42501', '未登入讀不到收據樣式');
select t.expect_error($$insert into public.receipt_templates (name) values ('x')$$, '42501', '未登入不能新增收據樣式');
reset role;

set role authenticated;
select t.as_user(:'STRANGER');
select t.ok((select count(*) = 0 from public.receipt_templates), '非員工讀不到收據樣式');
select t.expect_error($$insert into public.receipt_templates (name) values ('x')$$, '42501', '非員工不能新增收據樣式');
select t.expect_error($$select public.set_active_receipt_template((select id from public.receipt_templates limit 1))$$, '42501', '非員工不能切換收據樣式');

select t.as_user(:'STAFF');
insert into public.receipt_templates (name, store) values ('市集擺攤', '{"name":"陸遛ㄦ文具所","address":"審計新村 B12 攤位","thanks":"市集見！"}');
select t.ok((select count(*) = 2 from public.receipt_templates), '員工可以新增第二份樣式');
update public.receipt_templates set store = store || '{"note":"週末限定"}' where name = '市集擺攤';
select t.ok((select store->>'note' = '週末限定' from public.receipt_templates where name = '市集擺攤'), '員工可以修改樣式內容');
select public.set_active_receipt_template((select id from public.receipt_templates where name = '市集擺攤'));
select t.ok((select count(*) = 1 and min(name) = '市集擺攤' from public.receipt_templates where is_active), '切換使用中：只有一份使用中');
select t.expect_error($$update public.receipt_templates set is_active = true where name = '平常'$$, '23505', '不能同時有兩份使用中');
select t.expect_error($$delete from public.receipt_templates where name = '市集擺攤'$$, '23514', '使用中的樣式不能刪除');
delete from public.receipt_templates where name = '平常';
select t.ok((select count(*) = 1 from public.receipt_templates), '不是使用中的樣式可以刪除');
select t.expect_error($$insert into public.receipt_templates (name) values ('   ')$$, '23514', '樣式名稱不能空白');
select t.expect_error($$insert into public.receipt_templates (name, store) values ('x', '"abc"')$$, '23514', '樣式內容格式必須正確');
reset role;
