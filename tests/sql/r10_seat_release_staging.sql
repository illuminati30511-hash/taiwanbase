-- Isolated Supabase only. Synthetic accounts and seat changes are rolled back.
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
declare founder uuid; code text; uid uuid; second_uid uuid; fresh uuid; app_id uuid;
begin
 select id into strict founder from public.profiles where role='L5' and status='active';
 perform set_config('request.jwt.claim.sub',founder::text,true);
 perform public.admin_advance_r10_invite_batch(1,'release regression');
 code := public.admin_create_invite_code(5)->>'code';
 perform public.admin_create_invite_code(10);
 perform public.admin_create_invite_code(10);
 uid := pg_temp.r10_signup(code,false);
 fresh := pg_temp.r10_signup(code,true);
 second_uid := pg_temp.r10_signup(code,true);
 select id into strict app_id from public.membership_applications where user_id=uid;
 perform set_config('request.jwt.claim.sub',uid::text,true);
 begin
  perform public.admin_release_r10_seat(uid,'unauthorized');
  raise exception 'non-founder released seat';
 exception when insufficient_privilege then null; end;
 perform set_config('request.jwt.claim.sub',founder::text,true);
 begin
  perform public.admin_release_r10_seat(uid,'before seven days');
  raise exception 'fresh unverified seat released';
 exception when others then if sqlerrm not like '%不符合%' then raise; end if; end;
 update auth.users set created_at=now()-interval '168 hours'-interval '1 second' where id=uid;
 update auth.users set created_at=now()-interval '8 days' where id=fresh;
 begin
  perform public.admin_release_r10_seat(fresh,'verified');
  raise exception 'verified pending seat released';
 exception when others then if sqlerrm not like '%不符合%' then raise; end if; end;
 begin
  perform public.admin_release_r10_seat(uid,' ');
  raise exception 'blank reason accepted';
 exception when others then if sqlerrm not like '%理由%' then raise; end if; end;
 perform public.admin_release_r10_seat(uid,'aged unverified');
 begin
  perform public.admin_release_r10_seat(uid,'duplicate');
  raise exception 'double release';
 exception when others then if sqlerrm not like '%已釋出%' then raise; end if; end;
 update auth.users set email_confirmed_at=now() where id=uid;
 begin
  perform public.review_membership_application(app_id,'approved','must fail');
  raise exception 'released application approved';
 exception when others then if sqlerrm not like '%已釋出%' then raise; end if; end;
 perform public.review_membership_application((select id from public.membership_applications where user_id=second_uid),'rejected','QA rejection');
 perform public.admin_release_r10_seat(second_uid,'rejected applicant');
 if (select occupied from taiwanbase_internal.r10_seat_counts(1))<>1 or
    (select reserved from taiwanbase_internal.r10_seat_counts(1))<>22 then raise exception 'bad capacity'; end if;
 if (select count(*) from auth.users where id in(uid,second_uid))<>2 or
    (select count(*) from public.invite_redemptions where user_id in(uid,second_uid))<>2 or
    (select count(*) from public.membership_applications where user_id in(uid,second_uid))<>2 or
    (select count(*) from public.admin_audit_logs where action='release_r10_seat' and target_id in(uid::text,second_uid::text))<>2 then raise exception 'history not preserved'; end if;
 code:=public.admin_create_invite_code(1)->>'code';
 perform public.admin_create_invite_code(1);
 begin
  perform public.admin_create_invite_code(1);
  raise exception 'more than the two released seats allocated';
 exception when others then if sqlerrm not like '%名額不足%' then raise; end if; end;
 perform pg_temp.r10_signup(code);
 if (select occupied from taiwanbase_internal.r10_seat_counts(1))<>2 then raise exception 'replacement not counted'; end if;
end $$;
select 'PASS: authority, 7-day/verified gate, reason, duplicate, approval block, rejected release, history/audit, replacement' as result;
rollback;