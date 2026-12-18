-- Retire batch enforcement without rewriting existing invitations or release records.
drop trigger z90_r10_check_invite_issuance on public.invite_codes;
drop trigger z90_r10_check_redemption on public.invite_redemptions;
drop trigger z90_r10_check_beta_profile on public.profiles;

drop function public.admin_advance_r10_invite_batch(integer, text);
drop function public.admin_get_r10_invite_batch();
drop function public.admin_list_r10_seat_release_candidates();
drop function public.admin_release_r10_seat(uuid, text);

drop function taiwanbase_internal.r10_check_invite_issuance();
drop function taiwanbase_internal.r10_check_redemption();
drop function taiwanbase_internal.r10_check_beta_profile();
drop function taiwanbase_internal.r10_release_candidates();
drop function taiwanbase_internal.r10_seat_counts(integer);
drop function taiwanbase_internal.r10_lock_batch();

-- The old batch, phase tags, and release records remain for audit. The two
-- approval/activation triggers continue honoring previously released accounts.
