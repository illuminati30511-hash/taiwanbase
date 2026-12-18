create table taiwanbase_internal.r10_invite_batch (
  singleton boolean primary key default true check (singleton),
  phase smallint not null default 0 check (phase between 0 and 2),
  revision bigint not null default 0
);
insert into taiwanbase_internal.r10_invite_batch default values;
revoke all on taiwanbase_internal.r10_invite_batch from public, anon, authenticated;

alter table public.invite_codes add column r10_phase smallint check (r10_phase in (1,2));

create function taiwanbase_internal.r10_seat_counts(p_phase integer)
returns table(occupied integer, reserved integer, approved integer)
language sql volatile security definer set search_path='' as $$
  select
    (select coalesce(sum(c.used_count),0)::integer from public.invite_codes c where c.r10_phase=p_phase),
    (select coalesce(sum(c.max_uses-c.used_count),0)::integer from public.invite_codes c
      where c.r10_phase=p_phase and c.revoked_at is null and c.expires_at>clock_timestamp()),
    (select count(distinct r.user_id)::integer from public.invite_redemptions r
      join public.invite_codes c on c.id=r.invite_code_id
      join public.membership_applications a on a.user_id=r.user_id and a.status='approved'
      where c.r10_phase=p_phase);
$$;

-- Writing the singleton also makes a stale repeatable-read transaction fail
-- serialization rather than acting on an outdated count after waiting.
create function taiwanbase_internal.r10_lock_batch()
returns smallint language sql volatile security definer set search_path='' as $$
  update taiwanbase_internal.r10_invite_batch
     set revision=revision+1 where singleton returning phase;
$$;

create function taiwanbase_internal.r10_check_invite_issuance()
returns trigger language plpgsql security definer set search_path='' as $$
declare current_phase smallint; counts record;
begin
  current_phase := taiwanbase_internal.r10_lock_batch();
  new.r10_phase := null;
  if current_phase=0 then return new; end if;
  if current_phase=1 and new.request_id is not null then
    raise exception 'R10 第一階段僅接受管理員直接核發';
  end if;
  if current_phase=2 then
    if new.request_id is null or new.assigned_to is null then
      raise exception 'R10 第二階段須從已啟用會員的申領案件核發';
    end if;
    perform public.assert_full_member(new.assigned_to);
  end if;
  select * into counts from taiwanbase_internal.r10_seat_counts(current_phase);
  if counts.occupied + counts.reserved + new.max_uses > 25 then
    raise exception 'R10 本階段可核發名額不足';
  end if;
  new.r10_phase := current_phase;
  return new;
end;
$$;
create trigger z90_r10_check_invite_issuance before insert on public.invite_codes
for each row execute function taiwanbase_internal.r10_check_invite_issuance();

create function taiwanbase_internal.r10_check_redemption()
returns trigger language plpgsql security definer set search_path='' as $$
declare current_phase smallint; invite record; counts record;
begin
  select c.r10_phase,c.expires_at,c.revoked_at,c.used_count,c.max_uses into strict invite
    from public.invite_codes c where c.id=new.invite_code_id for update;
  current_phase := taiwanbase_internal.r10_lock_batch();
  if current_phase=0 then return new; end if;
  if invite.r10_phase is distinct from current_phase then
    raise exception '邀請碼不屬於目前開放的 R10 階段';
  end if;
  if invite.revoked_at is not null or invite.expires_at<=clock_timestamp()
     or invite.used_count>=invite.max_uses then
    raise exception 'R10 邀請碼已失效或用盡';
  end if;
  select * into counts from taiwanbase_internal.r10_seat_counts(current_phase);
  if counts.occupied>=25 then raise exception 'R10 本階段註冊名額已滿'; end if;
  return new;
end;
$$;
create trigger z90_r10_check_redemption before insert on public.invite_redemptions
for each row execute function taiwanbase_internal.r10_check_redemption();

create function taiwanbase_internal.r10_check_beta_profile()
returns trigger language plpgsql security definer set search_path='' as $$
begin
  if taiwanbase_internal.r10_lock_batch()<>0 then
    raise exception 'R10 封閉測試期間須使用邀請碼';
  end if;
  return new;
end;
$$;
create trigger z90_r10_check_beta_profile before insert on public.profiles
for each row when (new.registration_source='public_beta')
execute function taiwanbase_internal.r10_check_beta_profile();

create function public.admin_get_r10_invite_batch()
returns jsonb language plpgsql security definer set search_path='' as $$
declare current_phase smallint; phases jsonb;
begin
  if not public.is_founder() then raise exception '僅最高管理員可操作' using errcode='42501'; end if;
  select b.phase into strict current_phase from taiwanbase_internal.r10_invite_batch b where b.singleton;
  select jsonb_agg(jsonb_build_object('phase',n,'limit',25,'reserved',s.reserved,
    'occupied',s.occupied,'approved',s.approved,'available',greatest(25-s.occupied-s.reserved,0),
    'needs_resolution',s.occupied-s.approved) order by n) into phases
    from generate_series(1,2) n cross join lateral taiwanbase_internal.r10_seat_counts(n) s;
  return jsonb_build_object('phase',current_phase,'phases',phases,
    'pending_invite_requests',(select count(*) from public.invite_code_requests where status='pending'));
end;
$$;

create function public.admin_advance_r10_invite_batch(p_target integer,p_reason text)
returns jsonb language plpgsql security definer set search_path='' as $$
declare old_phase smallint; counts record;
begin
  if not public.is_founder() then raise exception '僅最高管理員可操作' using errcode='42501'; end if;
  if p_reason is null or char_length(btrim(p_reason)) not between 1 and 3000 then
    raise exception '請填寫階段切換理由';
  end if;
  old_phase := taiwanbase_internal.r10_lock_batch();
  if p_target is null or p_target not in (1,2) or p_target<>old_phase+1 then
    raise exception '不得跳過或重複開啟階段';
  end if;
  if p_target=2 then
    select * into counts from taiwanbase_internal.r10_seat_counts(1);
    if counts.occupied<>25 or counts.approved<>25 then
      raise exception '第一階段須有 25 名已核准會員';
    end if;
  end if;
  update taiwanbase_internal.r10_invite_batch set phase=p_target where singleton;
  insert into public.admin_audit_logs(admin_id,action,target_type,target_id,old_data,new_data,reason)
  values(auth.uid(),'advance_r10_invite_batch','r10_invite_batch','R10',
    jsonb_build_object('phase',old_phase),jsonb_build_object('phase',p_target),btrim(p_reason));
  return public.admin_get_r10_invite_batch();
end;
$$;

revoke all on function taiwanbase_internal.r10_seat_counts(integer),
  taiwanbase_internal.r10_lock_batch(),taiwanbase_internal.r10_check_invite_issuance(),
  taiwanbase_internal.r10_check_redemption(),taiwanbase_internal.r10_check_beta_profile()
  from public,anon,authenticated;
revoke all on function public.admin_get_r10_invite_batch(),
  public.admin_advance_r10_invite_batch(integer,text) from public,anon,authenticated;
grant execute on function public.admin_get_r10_invite_batch(),
  public.admin_advance_r10_invite_batch(integer,text) to authenticated;