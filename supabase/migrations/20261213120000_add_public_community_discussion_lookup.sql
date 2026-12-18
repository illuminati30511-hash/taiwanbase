-- Resolve the exact entry referred to by a chat message, using public visibility.
create function public.get_public_community_discussion(p_id uuid)
returns table (
  kind text, title text, body text, scale text, risk text, method text, source_url text
)
language sql stable security definer set search_path = ''
as $$
  select c.kind, c.title, c.body, c.scale, c.risk, c.method, c.source_url
  from public.community_content c
  where c.id = p_id
    and c.status = 'published'
    and c.starts_at <= now()
    and (c.ends_at is null or c.ends_at > now());
$$;

revoke all on function public.get_public_community_discussion(uuid) from public, anon, authenticated;
grant execute on function public.get_public_community_discussion(uuid) to anon, authenticated;
