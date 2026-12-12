-- Run against an isolated database after the founder invite limit migration.
begin;
do $$
declare
  founder uuid;
  issued jsonb;
begin
  select id into strict founder from public.profiles where role='L5' and status='active';
  perform set_config('request.jwt.claim.sub',founder::text,true);
  set local role authenticated;
  issued := public.admin_create_invite_code(50, founder);
  if (issued->>'max_uses')::integer is distinct from 50
     or issued->>'code' !~ '^[0123456789ABCDEFGHJKMNPQRSTVWXYZ]{7}$' then
    raise exception 'FAIL: founder could not issue a seven-character, 50-use code';
  end if;

  begin
    perform public.admin_create_invite_code(51, founder);
    raise exception 'FAIL: accepted 51 uses';
  exception when raise_exception then
    if sqlerrm not like '%介於1至50%' then raise; end if;
  end;

  perform set_config('request.jwt.claim.sub',gen_random_uuid()::text,true);
  begin
    perform public.admin_create_invite_code(50, founder);
    raise exception 'FAIL: unauthorized user issued a 50-use code';
  exception when insufficient_privilege then null;
  end;
  reset role;

  if not exists (
    select 1 from public.invite_codes
    where id=(issued->>'invite_code_id')::uuid and max_uses=50
      and used_count=0 and request_id is null
  ) then
    raise exception 'FAIL: 50-use code was not saved correctly';
  end if;
  set constraints all immediate;
end $$;
select 'PASS: founder issued 50; rejected 51 and unauthorized issuance' as result;
rollback;
