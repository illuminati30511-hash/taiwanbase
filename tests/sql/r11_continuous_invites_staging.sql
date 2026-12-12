-- Run after the R11 migration in the isolated database. No HTTP or email.
begin;

create function pg_temp.r11_signup(invite text, address text, reason text default 'R11 fixture')
returns uuid language plpgsql as $$
declare member_id uuid := gen_random_uuid();
begin
  perform set_config('request.jwt.claim.sub',member_id::text,true);
  insert into auth.users(id,email,is_sso_user,raw_user_meta_data)
  values(member_id,address,false,jsonb_build_object(
    'display_name','R11 QA','invite_code',invite,'membership_application',
    jsonb_build_object('reason',reason,'community_rules_agreement',true,'taiwan_values_agreement',true)));
  return member_id;
end;
$$;

do $$
declare
  founder uuid;
  issued jsonb;
  invite text;
  expired text;
  revoked text;
  member_id uuid;
  other_member uuid;
  application_id uuid;
  request_id uuid;
  fixture_address text := 'r11-qa-' || gen_random_uuid()::text || '@example.invalid';
begin
  if public.get_site_setting('operation_mode') #>> '{}' not in ('development','production') then
    raise exception 'Expected an invite-only operation mode';
  end if;

  select id into strict founder from public.profiles where role='L5' and status='active';
  perform set_config('request.jwt.claim.sub',founder::text,true);
  -- The isolated project can lack these production permission definitions.
  insert into public.management_permissions(permission_key,display_name,category)
  values ('invite.review','R11 fixture','invite'),('invite.revoke','R11 fixture','invite')
  on conflict (permission_key) do nothing;

  -- Allocate a total of 52 uses without creating 52 users.
  for i in 1..5 loop
    issued := public.admin_create_invite_code(10);
    if issued->>'code' !~ '^[0123456789ABCDEFGHJKMNPQRSTVWXYZ]{7}$' then
      raise exception 'Invalid seven-character invite';
    end if;
  end loop;
  issued := public.admin_create_invite_code(2);
  invite := issued->>'code';

  begin
    perform public.admin_create_invite_code(11);
    raise exception 'Accepted an out-of-range invite';
  exception when raise_exception then
    if sqlerrm not like '%介於1至10%' then raise; end if;
  end;

  expired := upper(substr(replace(gen_random_uuid()::text,'-',''),1,7));
  insert into public.invite_codes(code,created_by,max_uses,expires_at)
  values(expired,founder,1,clock_timestamp()+interval '100 milliseconds');
  perform pg_sleep(0.2);
  revoked := public.admin_create_invite_code(1)->>'code';
  perform public.admin_revoke_invite_code((select id from public.invite_codes where code=revoked),'R11 fixture');

  begin
    perform pg_temp.r11_signup(expired,fixture_address);
    raise exception 'Accepted expired invite';
  exception when raise_exception then
    if sqlerrm not like '%過期%' then raise; end if;
  end;
  begin
    perform pg_temp.r11_signup(revoked,fixture_address);
    raise exception 'Accepted revoked invite';
  exception when raise_exception then
    if sqlerrm not like '%撤銷%' then raise; end if;
  end;
  begin
    perform pg_temp.r11_signup('',fixture_address);
    raise exception 'Accepted missing invite';
  exception when raise_exception then
    if sqlerrm not like '%請提供邀請碼%' then raise; end if;
  end;
  begin
    perform pg_temp.r11_signup(invite,fixture_address,'');
    raise exception 'Accepted invalid application';
  exception when raise_exception then
    if sqlerrm not like '%必要同意%' then raise; end if;
  end;

  member_id := pg_temp.r11_signup(invite,fixture_address);
  begin
    perform pg_temp.r11_signup(invite,fixture_address);
    raise exception 'Inserted duplicate email';
  exception when unique_violation then
    if sqlerrm not like '%users_email_partial_key%' then raise; end if;
  end;
  if (select used_count from public.invite_codes where code=invite) is distinct from 1 then
    raise exception 'Failed signup or same email used another redemption';
  end if;

  other_member := pg_temp.r11_signup(invite,'other-' || fixture_address);
  if (select used_count from public.invite_codes where code=invite) is distinct from 2 then
    raise exception 'Different email did not use a redemption';
  end if;
  begin
    perform pg_temp.r11_signup(invite,'extra-' || fixture_address);
    raise exception 'Accepted exhausted invite';
  exception when raise_exception then
    if sqlerrm not like '%使用次數已達上限%' then raise; end if;
  end;

  select id into strict application_id from public.membership_applications
  where user_id=member_id and status='pending';
  update auth.users set email_confirmed_at=now() where id=other_member;
  perform set_config('request.jwt.claim.sub',other_member::text,true);
  set local role authenticated;
  begin
    perform public.submit_community_content('proposal','R11 QA','R11 fixture','small','low','R11 fixture');
    raise exception 'Pending account has full-member access';
  exception when raise_exception then
    if sqlerrm not like '%已啟用會員%' then raise; end if;
  end;
  begin
    perform public.admin_create_invite_code(1);
    raise exception 'Pending account can issue invites';
  exception when insufficient_privilege then null;
  end;
  begin
    perform public.review_membership_application(application_id,'approved','R11 fixture');
    raise exception 'Pending account can approve membership';
  exception when insufficient_privilege then null;
  end;
  reset role;

  perform set_config('request.jwt.claim.sub',founder::text,true);
  set local role authenticated;
  begin
    perform public.review_membership_application(application_id,'approved','R11 fixture');
    raise exception 'Approved an unverified account';
  exception when insufficient_privilege then
    if sqlerrm not like '%Email%' then raise; end if;
  end;
  reset role;
  update auth.users set email_confirmed_at=now() where id=member_id;
  set local role authenticated;
  perform public.review_membership_application(application_id,'approved','R11 fixture');
  perform set_config('request.jwt.claim.sub',member_id::text,true);
  perform public.submit_community_content('proposal','R11 QA','R11 fixture','small','low','R11 fixture');
  reset role;

  insert into public.invite_code_requests(user_id,requested_quantity,reason)
  values(member_id,1,'R11 fixture') returning id into request_id;
  perform set_config('request.jwt.claim.sub',founder::text,true);
  set local role authenticated;
  issued := public.review_invite_code_request(request_id,'approved','R11 fixture');
  reset role;
  if issued->>'code' !~ '^[0123456789ABCDEFGHJKMNPQRSTVWXYZ]{7}$' then
    raise exception 'Reviewed request did not issue a seven-character code';
  end if;
end $$;

select 'PASS: continuous issuance, invite protections, per-email redemption, pending/verified review and invite request' as result;
rollback;
