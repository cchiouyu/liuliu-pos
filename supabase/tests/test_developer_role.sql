-- 程式開發身分：可以存、而且算店長權限
do $$
declare u1 uuid := gen_random_uuid(); u2 uuid := gen_random_uuid(); ok boolean;
begin
  insert into auth.users (id, email) values (u1, 'dev-role-test@example.com'), (u2, 'staff-role-test@example.com');
  insert into public.staff (user_id, display_name, role) values (u1, 'DEV', 'developer'), (u2, 'ST', 'staff');
  raise notice 'PASS developer 身分可以存入';

  perform set_config('request.jwt.claim.sub', u1::text, true);
  select public.is_manager() into ok;
  if ok then raise notice 'PASS 程式開發算店長權限'; else raise notice 'FAIL 程式開發不算店長權限'; end if;

  perform set_config('request.jwt.claim.sub', u2::text, true);
  select public.is_manager() into ok;
  if not ok then raise notice 'PASS 店員不算店長權限'; else raise notice 'FAIL 店員被當成店長'; end if;

  begin
    insert into public.staff (user_id, display_name, role) values (gen_random_uuid(), 'X', 'boss');
    raise notice 'FAIL 不明身分竟然能存';
  exception when others then
    raise notice 'PASS 不明身分會被擋下';
  end;

  delete from public.staff where user_id in (u1, u2);
  delete from auth.users where id in (u1, u2);
end $$;
