-- Run only on the R10 isolated project. This uses synthetic auth rows under rollback.
-- It exercises DB triggers; it does not call the HTTP Auth API or send mail.
begin;
create function pg_temp.r10_signup(p_code text,p_confirmed boolean default true,p_bad boolean default false)
returns uuid language plpgsql as $$
declare id uuid := gen_random_uuid();
begin
 perform set_config('request.jwt.claim.sub',id::text,true);
 insert into auth.users(id,email,email_confirmed_at,raw_user_meta_data)
 values(id,'r10-qa-'||id||'@example.invalid',case when p_confirmed then now() end,
 jsonb_build_object('display_name','R10 QA','invite_code',p_code,'membership_application',
 jsonb_build_object('reason',case when p_bad then '' else 'R10 fixture' end,
 'community_rules_agreement',true,'taiwan_values_agreement',true)));
 return id;
end; $$;
do $$
declare founder uuid; c1 text;c2 text;c3 text;expired text; uid uuid; first_users uuid[]:='{}';
id_request uuid; r10_revoked_code text; code text; phase2_codes text[]:='{}'; n integer; k integer;
begin
 select id into strict founder from public.profiles where role='L5' and status='active';
 perform set_config('request.jwt.claim.sub',founder::text,true);
 insert into public.management_permissions(permission_key,display_name,category)
 values('invite.review','R10 fixture','invite'),('invite.revoke','R10 fixture','invite') on conflict (permission_key) do nothing;
 perform public.admin_advance_r10_invite_batch(1,'R10 rollback QA');
 begin
   perform public.admin_advance_r10_invite_batch(2,'Early phase');
   raise exception 'FAIL: early phase unexpectedly enabled';
 exception when others then if sqlerrm not like '%須有 25 名%' then raise; end if; end;
 expired := upper(substr(replace(gen_random_uuid()::text,'-',''),1,7));
 insert into public.invite_codes(code,created_by,max_uses,expires_at) values(expired,founder,1,clock_timestamp()+interval '1 second');
 perform pg_sleep(1.1);
 begin
   perform pg_temp.r10_signup(expired);
   raise exception 'FAIL: expired accepted';
 exception when others then if sqlerrm not like '%過期%' then raise; end if; end;
 r10_revoked_code := public.admin_create_invite_code(1)->>'code';
 perform public.admin_revoke_invite_code((select id from public.invite_codes where invite_codes.code=r10_revoked_code),'R10 test unused revocation');
 begin
   perform pg_temp.r10_signup(r10_revoked_code);
   raise exception 'FAIL: revoked accepted';
 exception when others then if sqlerrm not like '%撤銷%' then raise; end if; end;
 perform set_config('request.jwt.claim.sub',founder::text,true);
 c1 := public.admin_create_invite_code(10)->>'code';
 c2 := public.admin_create_invite_code(10)->>'code';
 c3 := public.admin_create_invite_code(5)->>'code';
 begin
   perform public.admin_create_invite_code(1);
   raise exception 'FAIL: over allocation';
 exception when others then if sqlerrm not like '%名額不足%' then raise; end if; end;
 begin
   perform pg_temp.r10_signup(c1,true,true);
   raise exception 'FAIL: invalid application accepted';
 exception when others then if sqlerrm not like '%必要同意%' then raise; end if; end;
 if (select occupied from taiwanbase_internal.r10_seat_counts(1))<>0 then raise exception 'FAIL: rollback lost seat'; end if;
 for n in 1..25 loop
   uid := pg_temp.r10_signup(case when n<=10 then c1 when n<=20 then c2 else c3 end,n<>25);
   first_users := array_append(first_users,uid);
 end loop;
 if (select occupied from taiwanbase_internal.r10_seat_counts(1))<>25 then raise exception 'FAIL: 25 seats'; end if;
 begin
   perform pg_temp.r10_signup(c3);
   raise exception 'FAIL: 26 accepted';
 exception when others then if sqlerrm not like '%上限%' then raise; end if; end;
 perform set_config('request.jwt.claim.sub',founder::text,true);
 for n in 1..24 loop
   perform public.review_membership_application((select id from public.membership_applications where user_id=first_users[n]),'approved','QA');
 end loop;
 begin
   perform public.review_membership_application((select id from public.membership_applications where user_id=first_users[25]),'approved','QA');
   raise exception 'FAIL: no email accepted';
 exception when insufficient_privilege then if sqlerrm not like '%Email%' then raise; end if; end;
 begin
   perform public.admin_advance_r10_invite_batch(2,'Early phase');
   raise exception 'FAIL: 24 approvals enabled stage 2';
 exception when others then if sqlerrm not like '%須有 25 名%' then raise; end if; end;
 update auth.users set email_confirmed_at=now() where id=first_users[25];
 perform public.review_membership_application((select id from public.membership_applications where user_id=first_users[25]),'approved','QA');
 perform public.admin_advance_r10_invite_batch(2,'25 approved QA');
 begin
   perform public.admin_create_invite_code(1);
   raise exception 'FAIL: direct phase 2 accepted';
 exception when others then if sqlerrm not like '%申領案件%' then raise; end if; end;
 for n in 1..3 loop
   perform set_config('request.jwt.claim.sub',first_users[n]::text,true);
   insert into public.invite_code_requests(user_id,requested_quantity,reason)
   values(first_users[n],case when n=3 then 5 else 10 end,'R10 fixture invite request') returning id into id_request;
   perform set_config('request.jwt.claim.sub',founder::text,true);
   code := public.review_invite_code_request(id_request,'approved','QA')->>'code';
   if code is null then select c.code into strict code from public.invite_codes c where c.request_id=id_request; end if;
   phase2_codes := array_append(phase2_codes,code);
 end loop;
 for n in 1..25 loop
   uid := pg_temp.r10_signup(phase2_codes[case when n<=10 then 1 when n<=20 then 2 else 3 end]);
   if n=25 then
     perform set_config('request.jwt.claim.sub',founder::text,true);
     perform public.review_membership_application((select id from public.membership_applications where user_id=uid),'rejected','QA rejection keeps seat');
   end if;
 end loop;
 if (select occupied from taiwanbase_internal.r10_seat_counts(2))<>25 then raise exception 'FAIL: 50 or rejected seat'; end if;
 begin
   perform pg_temp.r10_signup(phase2_codes[3]);
   raise exception 'FAIL: 51 accepted';
 exception when others then if sqlerrm not like '%上限%' then raise; end if; end;
end $$;
select 'PASS: R10 allocation, signup 25/50, reject 26/51, rollback, expiry/revocation reclamation, confirmation gate, phase 2 invite review, rejected seat retained' as result;
rollback;