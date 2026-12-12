alter table taiwanbase_internal.backdrop_images
  add column promotion boolean not null default false,
  add column promotion_url text,
  add constraint backdrop_promotion_url check (promotion_url is null or
    (promotion and char_length(promotion_url)<=2048 and promotion_url ~* '^https?://[a-z0-9][a-z0-9.:-]*([/?#]|$)' and promotion_url !~ '[[:space:][:cntrl:]]' and strpos(promotion_url, chr(92))=0));

create function taiwanbase_internal.submit_backdrop(p_description text,p_jpeg text,p_promotion boolean,p_url text)
returns uuid language plpgsql security definer set search_path='' as $$
declare actor uuid := auth.uid(); result uuid;
begin
  perform public.assert_full_member(actor);
  if public.has_active_sanction(actor,array['temporary_mute']) then raise exception '禁言期間無法投稿圖片'; end if;
  perform pg_advisory_xact_lock(42570,1);
  if (select count(*) from taiwanbase_internal.backdrop_images where status='pending') >= 100 then raise exception '待審圖片已滿，請稍後再試'; end if;
  if (select count(*) from taiwanbase_internal.backdrop_images where author_id=actor and (status='pending' or created_at>now()-interval '1 day')) >= 3 then raise exception '每天或同時待審最多三張圖片'; end if;
  insert into taiwanbase_internal.backdrop_images(author_id,description,original_jpeg,promotion,promotion_url)
  values(actor,btrim(p_description),taiwanbase_internal.decode_backdrop_jpeg(p_jpeg),p_promotion,nullif(btrim(p_url),''))
  returning id into result;
  return result;
end $$;
revoke all on function taiwanbase_internal.submit_backdrop(text,text,boolean,text) from public,anon,authenticated;

create or replace function public.submit_backdrop_image(p_description text,p_jpeg text)
returns uuid language sql security definer set search_path='' as $$
select taiwanbase_internal.submit_backdrop(p_description,p_jpeg,false,null);
$$;
create function public.submit_backdrop_promotion(p_description text,p_jpeg text,p_url text)
returns uuid language sql security definer set search_path='' as $$
select taiwanbase_internal.submit_backdrop(p_description,p_jpeg,true,p_url);
$$;
revoke all on function public.submit_backdrop_promotion(text,text,text) from public,anon,authenticated;
grant execute on function public.submit_backdrop_promotion(text,text,text) to authenticated;

create function public.list_backdrop_entries(p_scope text default 'public',p_offset int default 0,p_promotion boolean default null)
returns table(id uuid,description text,status text,created_at timestamptz,promotion boolean,promotion_url text,expires_at timestamptz)
language sql stable security definer set search_path='' as $$
  select b.id,b.description,b.status,b.created_at,b.promotion,b.promotion_url,
    case when b.promotion and b.status='published' then b.reviewed_at+interval '720 hours' end
  from taiwanbase_internal.backdrop_images b
  where (p_promotion is null or p_promotion=b.promotion)
    and ((p_scope='public' and b.status='published' and (not b.promotion or b.reviewed_at+interval '720 hours'>now()))
      or (p_scope='mine' and b.author_id=(select auth.uid()))
      or (p_scope='manage' and public.is_founder() and b.status in ('pending','published')))
  order by (b.status='pending') desc,b.created_at desc,b.id
  limit case when p_scope='public' and p_promotion is false then 8 else 20 end
  offset case when p_scope='public' and p_promotion is false then 0 else greatest(0,least(coalesce(p_offset,0),10000)) end;
$$;
revoke all on function public.list_backdrop_entries(text,int,boolean) from public,anon,authenticated;
grant execute on function public.list_backdrop_entries(text,int,boolean) to anon,authenticated;

create or replace function public.list_backdrop_images(p_scope text default 'public',p_offset int default 0)
returns table(id uuid,description text,status text,created_at timestamptz)
language sql stable security definer set search_path='' as $$
select e.id,e.description,e.status,e.created_at from public.list_backdrop_entries(p_scope,p_offset,false) e;
$$;

create or replace function public.get_backdrop_image(p_id uuid)
returns text language sql stable security definer set search_path='' as $$
  select encode(case when b.status='published' then b.public_jpeg else b.original_jpeg end,'base64')
  from taiwanbase_internal.backdrop_images b
  where b.id=p_id and ((b.status='published' and (not b.promotion or b.reviewed_at+interval '720 hours'>now()
    or b.author_id=(select auth.uid()) or public.is_founder()))
    or (b.status='pending' and (b.author_id=(select auth.uid()) or public.is_founder())));
$$;