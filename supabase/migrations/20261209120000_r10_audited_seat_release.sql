create table taiwanbase_internal.r10_seat_releases (
  user_id uuid primary key,
  phase smallint not null check (phase in (1,2)),
  released_at timestamptz not null default clock_timestamp(),
  released_by uuid not null,
  eligibility text not null check (eligibility in ('rejected','unverified_7_days')),
  reason text not null check (char_length(btrim(reason)) between 1 and 3000)
);
revoke all on taiwanbase_internal.r10_seat_releases from public,anon,authenticated;

create or replace function taiwanbase_internal.r10_seat_counts(p_phase integer)
returns table(occupied integer, reserved integer, approved integer)
language sql volatile security definer set search_path='' as $$
  select
    (select coalesce(sum(c.used_count),0)::integer from public.invite_codes c where c.r10_phase=p_phase)
      -(select count(*)::integer from taiwanbase_internal.r10_seat_releases s where s.phase=p_phase),
    (select coalesce(sum(c.max_uses-c.used_count),0)::integer from public.invite_codes c
      where c.r10_phase=p_phase and c.revoked_at is null and c.expires_at>clock_timestamp()),
    (select count(distinct r.user_id)::integer from public.invite_redemptions r
      join public.invite_codes c on c.id=r.invite_code_id
      join public.membership_applications a on a.user_id=r.user_id and a.status='approved'
      where c.r10_phase=p_phase and not exists
        (select 1 from taiwanbase_internal.r10_seat_releases s where s.user_id=r.user_id));
$$;

create function taiwanbase_internal.r10_release_candidates()
returns table(user_id uuid, phase smallint, member_no text, display_name text, eligibility text)
language sql stable security definer set search_path='' as $$
  select u.id,c.r10_phase,p.member_no::text,p.display_name,
    case when exists(select 1 from public.membership_applications a where a.user_id=u.id and a.status='rejected')
      then 'rejected' else 'unverified_7_days' end
  from public.invite_redemptions r
  join public.invite_codes c on c.id=r.invite_code_id and c.r10_phase is not null
  join auth.users u on u.id=r.user_id
  join public.profiles p on p.id=u.id
  where p.role='L1' and p.status in ('pending','rejected')
    and not exists(select 1 from taiwanbase_internal.r10_seat_releases s where s.user_id=u.id)
    and not exists(select 1 from public.membership_applications a where a.user_id=u.id and a.status='approved')
    and (
      exists(select 1 from public.membership_applications a where a.user_id=u.id and a.status='rejected')
      or (u.email_confirmed_at is null and u.created_at<=statement_timestamp()-interval '168 hours')
    );
$$;

create function public.admin_list_r10_seat_release_candidates()
returns table(user_id uuid, phase smallint, member_no text, display_name text, eligibility text)
language plpgsql security definer set search_path='' as $$
begin
  if public.is_founder() is distinct from true then raise exception '僅最高管理員可操作' using errcode='42501'; end if;
  return query select c.* from taiwanbase_internal.r10_release_candidates() c order by c.phase,c.member_no;
end;
$$;

create function public.admin_release_r10_seat(p_user_id uuid,p_reason text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare candidate record;
begin
  if public.is_founder() is distinct from true then raise exception '僅最高管理員可操作' using errcode='42501'; end if;
  if p_reason is null or char_length(btrim(p_reason)) not between 1 and 3000 then
    raise exception '請填寫釋出名額理由';
  end if;

  -- Serialize against email confirmation and member review before the batch.
  perform 1 from auth.users where id=p_user_id for update;
  perform 1 from public.profiles where id=p_user_id for update;
  perform 1 from public.membership_applications where user_id=p_user_id order by id for update;
  perform taiwanbase_internal.r10_lock_batch();
  if exists(select 1 from taiwanbase_internal.r10_seat_releases where user_id=p_user_id) then
    raise exception '此名額已釋出';
  end if;
  select c.* into candidate from taiwanbase_internal.r10_release_candidates() c where c.user_id=p_user_id;
  if not found then raise exception '不符合 R10 名額釋出條件'; end if;

  insert into taiwanbase_internal.r10_seat_releases(user_id,phase,released_by,eligibility,reason)
  values(p_user_id,candidate.phase,auth.uid(),candidate.eligibility,btrim(p_reason));
  insert into public.admin_audit_logs(admin_id,action,target_type,target_id,old_data,new_data,reason)
  values(auth.uid(),'release_r10_seat','profiles',p_user_id::text,null,
    jsonb_build_object('phase',candidate.phase,'eligibility',candidate.eligibility),btrim(p_reason));
  return jsonb_build_object('phase',candidate.phase,'eligibility',candidate.eligibility);
end;
$$;

create function taiwanbase_internal.r10_block_released_approval()
returns trigger language plpgsql security definer set search_path='' as $$
declare member_id uuid;
begin
  if tg_table_name='profiles' then member_id := new.id;
  else member_id := new.user_id; end if;
  if exists(select 1 from taiwanbase_internal.r10_seat_releases where user_id=member_id) then
    raise exception '此會員的 R10 名額已釋出，不能核准';
  end if;
  return new;
end;
$$;
create trigger z90_r10_block_released_member_activation before update of status on public.profiles
for each row when (new.status='active' and old.status is distinct from new.status)
execute function taiwanbase_internal.r10_block_released_approval();
create trigger z90_r10_block_released_application_approval before insert or update of status on public.membership_applications
for each row when (new.status='approved')
execute function taiwanbase_internal.r10_block_released_approval();

revoke all on function taiwanbase_internal.r10_release_candidates(),
  taiwanbase_internal.r10_block_released_approval(),
  public.admin_list_r10_seat_release_candidates(),
  public.admin_release_r10_seat(uuid,text) from public,anon,authenticated;
grant execute on function public.admin_list_r10_seat_release_candidates(),
  public.admin_release_r10_seat(uuid,text) to authenticated;