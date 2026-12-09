create or replace function taiwanbase_internal.r10_release_candidates()
returns table(user_id uuid, phase smallint, member_no text, display_name text, eligibility text)
language sql stable security definer set search_path='' as $$
  select u.id,c.r10_phase,p.member_no::text,p.display_name,
    case when exists(select 1 from public.membership_applications a where a.user_id=u.id and a.status='rejected')
      then 'rejected' else 'unverified_7_days' end
  from public.invite_redemptions r
  join public.invite_codes c on c.id=r.invite_code_id and c.r10_phase is not null
  join auth.users u on u.id=r.user_id
  join public.profiles p on p.id=u.id
  where p.role='L1' and p.status in ('pending','suspended')
    and not exists(select 1 from taiwanbase_internal.r10_seat_releases s where s.user_id=u.id)
    and not exists(select 1 from public.membership_applications a where a.user_id=u.id and a.status='approved')
    and (
      exists(select 1 from public.membership_applications a where a.user_id=u.id and a.status='rejected')
      or (p.status='pending' and u.email_confirmed_at is null and u.created_at<=statement_timestamp()-interval '168 hours')
    );
$$;

