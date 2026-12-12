-- 本機測試輔助函式
create schema if not exists t;
grant usage on schema t to anon, authenticated;
create or replace function t.expect_error(p_sql text, p_code text, p_label text)
returns void language plpgsql as $$
begin
  begin
    execute p_sql;
  exception when others then
    if sqlstate = p_code then
      raise notice 'PASS  %', p_label;
      return;
    end if;
    raise exception 'FAIL  % : expected % got % (%)', p_label, p_code, sqlstate, sqlerrm;
  end;
  raise exception 'FAIL  % : expected error % but succeeded', p_label, p_code;
end $$;
create or replace function t.ok(p_cond boolean, p_label text)
returns void language plpgsql as $$
begin
  if p_cond is distinct from true then
    raise exception 'FAIL  %', p_label;
  end if;
  raise notice 'PASS  %', p_label;
end $$;
grant execute on all functions in schema t to anon, authenticated;
-- 以指定身份執行：anon / 某位使用者
create or replace function t.as_anon() returns void language plpgsql as $$
begin perform set_config('request.jwt.claim.sub', '', false); perform set_config('request.jwt.claim.role', 'anon', false); end $$;
create or replace function t.as_user(p uuid) returns void language plpgsql as $$
begin perform set_config('request.jwt.claim.sub', p::text, false); perform set_config('request.jwt.claim.role', 'authenticated', false); end $$;
grant execute on all functions in schema t to anon, authenticated;
