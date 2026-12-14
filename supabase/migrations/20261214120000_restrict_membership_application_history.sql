-- Reviewers may read the pending queue. The applicant retains access to their own rows.
alter policy "Admins can view all applications" on public.membership_applications
  using (
    (select public.is_founder())
    or (status = 'pending' and public.can_read_management_target(user_id, 'membership.review'))
  );

create function public.admin_get_approved_membership_applications(p_user_id uuid)
returns table (
  reason text,
  participation_experience text,
  community_rules_agreement boolean,
  taiwan_values_agreement boolean,
  created_at timestamptz,
  reviewed_at timestamptz,
  reviewer_member_no text,
  reviewer_display_name text,
  review_note text
)
language plpgsql stable security invoker set search_path = ''
as $$
begin
  if public.is_founder() is not true then
    raise exception '僅已啟用的 L5 最高管理員可以複查會員申請' using errcode = '42501';
  end if;

  return query
  select a.reason, a.participation_experience, a.community_rules_agreement,
    a.taiwan_values_agreement, a.created_at, a.reviewed_at,
    p.member_no::text, p.display_name::text, a.review_note
  from public.membership_applications as a
  left join public.profiles as p on p.id = a.reviewed_by
  where a.user_id = p_user_id and a.status = 'approved'
  order by a.reviewed_at desc nulls last, a.created_at desc, a.id desc;
end;
$$;

revoke execute on function public.admin_get_approved_membership_applications(uuid)
  from public, anon, authenticated;
grant execute on function public.admin_get_approved_membership_applications(uuid)
  to authenticated;
