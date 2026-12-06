-- Verified reviews: customer accounts review completed jobs.
-- Eligibility (enforced in submit_review / my_review_jobs, never in the browser):
--   signed in + confirmed email that matches the job's customer email,
--   job status 'completed' with customer_went_ahead = true,
--   accepted quote from the reviewed business, one review per job.

-- ── reviews table ──
alter table public.reviews
  add column if not exists user_id uuid references auth.users(id) on delete set null,
  add column if not exists status text not null default 'pending',
  add column if not exists updated_at timestamptz not null default now(),
  add column if not exists moderated_at timestamptz,
  add column if not exists moderated_by uuid references auth.users(id) on delete set null,
  add column if not exists moderation_note text;

alter table public.reviews
  add column if not exists verified boolean generated always as (job_id is not null) stored;

alter table public.reviews
  alter column created_at set not null,
  alter column listing_id set not null,
  alter column rating set not null,
  alter column body set not null,
  alter column reviewer_name set not null;

alter table public.reviews
  add constraint reviews_status_check check (status in ('pending', 'approved', 'rejected')),
  add constraint reviews_rating_check check (rating between 1 and 5),
  add constraint reviews_body_length check (char_length(btrim(body)) between 50 and 1000),
  add constraint reviews_name_length check (char_length(btrim(reviewer_name)) between 1 and 60),
  add constraint reviews_job_unique unique (job_id);

create index if not exists reviews_listing_status_created_idx on public.reviews (listing_id, status, created_at desc);
create index if not exists reviews_user_idx on public.reviews (user_id);

-- ── review reports ──
create table if not exists public.review_reports (
  id uuid primary key default gen_random_uuid(),
  review_id uuid not null references public.reviews(id) on delete cascade,
  reporter_id uuid not null references auth.users(id) on delete cascade,
  reason text not null check (reason in ('inappropriate', 'misleading', 'spam', 'not_genuine', 'other')),
  details text check (details is null or char_length(details) <= 500),
  status text not null default 'open' check (status in ('open', 'resolved')),
  created_at timestamptz not null default now(),
  resolved_at timestamptz,
  resolved_by uuid references auth.users(id) on delete set null,
  unique (review_id, reporter_id)
);
alter table public.review_reports enable row level security;

-- ── permissions: reviews are written only through the functions below ──
revoke all on public.reviews from anon, authenticated;
grant select (id, listing_id, reviewer_name, rating, body, created_at, updated_at, status, verified)
  on public.reviews to anon, authenticated;

drop policy if exists reviews_public_select on public.reviews;
create policy reviews_visible on public.reviews for select to anon, authenticated
  using (status = 'approved' or (auth.uid() is not null and (user_id = auth.uid() or public.is_admin())));

revoke all on public.review_reports from anon, authenticated;

-- Businesses could previously write their own rating / review_count.
revoke insert, update, delete, truncate, trigger, references on public.listings from anon;
revoke insert, update, truncate, trigger, references on public.listings from authenticated;
grant insert (business_id, slug, description, services, coverage_areas, photos, photo_urls, is_published, updated_at)
  on public.listings to authenticated;
grant update (business_id, slug, description, services, coverage_areas, photos, photo_urls, is_published, updated_at)
  on public.listings to authenticated;

-- ── rating aggregates, maintained from approved reviews only ──
create or replace function public.refresh_listing_rating(p_listing_id uuid)
returns void language sql security definer set search_path = public as $$
  update public.listings l
     set rating = coalesce((select round(avg(r.rating)::numeric, 2) from public.reviews r
                             where r.listing_id = p_listing_id and r.status = 'approved'), 0),
         review_count = (select count(*) from public.reviews r
                          where r.listing_id = p_listing_id and r.status = 'approved')
   where l.id = p_listing_id;
$$;

create or replace function public.reviews_after_change()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op in ('UPDATE', 'DELETE') then perform public.refresh_listing_rating(old.listing_id); end if;
  if tg_op = 'INSERT' or (tg_op = 'UPDATE' and new.listing_id is distinct from old.listing_id) then
    perform public.refresh_listing_rating(new.listing_id);
  end if;
  return null;
end;
$$;

create or replace function public.reviews_touch_updated_at()
returns trigger language plpgsql set search_path = public as $$
begin new.updated_at := now(); return new; end;
$$;

drop trigger if exists reviews_after_change on public.reviews;
create trigger reviews_after_change after insert or update or delete on public.reviews
  for each row execute function public.reviews_after_change();
drop trigger if exists reviews_touch_updated_at on public.reviews;
create trigger reviews_touch_updated_at before update on public.reviews
  for each row execute function public.reviews_touch_updated_at();

-- Reset placeholder aggregates to real values.
select public.refresh_listing_rating(id) from public.listings;

-- ── customer: jobs they can review ──
create or replace function public.my_review_jobs()
returns table (
  job_id uuid, listing_id uuid, listing_slug text, business_name text,
  waste_type text, town text, completed_at timestamptz,
  review_id uuid, review_status text, review_rating integer,
  can_review boolean, reason text
)
language sql stable security definer set search_path = public as $$
  with me as (
    select u.id, lower(btrim(u.email)) as email from auth.users u
     where u.id = auth.uid() and u.email_confirmed_at is not null
  )
  select j.id, l.id, l.slug, b.business_name, j.waste_type, j.town, j.customer_confirmed_at,
         r.id, r.status, r.rating,
         (r.id is null and l.id is not null and coalesce(l.is_published, false) and q.business_id <> me.id),
         case when r.id is not null then 'already_reviewed'
              when q.business_id = me.id then 'own_business'
              when l.id is null or not coalesce(l.is_published, false) then 'listing_unavailable'
         end
    from me
    join public.jobs j on true
    left join public.job_contacts c on c.job_id = j.id
    join public.quotes q on q.id = j.accepted_quote_id and q.job_id = j.id and q.status = 'accepted'
    join public.businesses b on b.id = q.business_id
    left join lateral (select * from public.listings x where x.business_id = q.business_id
                        order by x.created_at limit 1) l on true
    left join public.reviews r on r.job_id = j.id
   where lower(btrim(coalesce(c.customer_email, j.customer_email))) = me.email
     and j.status = 'completed'
     and j.customer_went_ahead is true
     and j.customer_confirmed_at is not null
   order by j.customer_confirmed_at desc;
$$;

-- ── customer: submit a review ──
create or replace function public.submit_review(p_job_id uuid, p_rating integer, p_body text, p_display_name text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_body text := btrim(coalesce(p_body, ''));
  v_name text := btrim(coalesce(p_display_name, ''));
  v_job record;
  v_recent integer;
  v_id uuid;
begin
  if v_uid is null then raise exception 'not_signed_in'; end if;
  if p_rating is null or p_rating not between 1 and 5 then raise exception 'invalid_rating'; end if;
  if char_length(v_body) < 50 or char_length(v_body) > 1000 then raise exception 'invalid_body'; end if;
  if char_length(v_name) < 1 or char_length(v_name) > 60 then raise exception 'invalid_name'; end if;
  if v_body ~* '(https?://|www\.)' then raise exception 'links_not_allowed'; end if;

  perform pg_advisory_xact_lock(hashtext('review:' || p_job_id::text));

  select * into v_job from public.my_review_jobs() m where m.job_id = p_job_id;
  if not found then raise exception 'not_eligible'; end if;
  if v_job.review_id is not null then raise exception 'already_reviewed'; end if;
  if not v_job.can_review then raise exception '%', coalesce(v_job.reason, 'not_eligible'); end if;

  select count(*) into v_recent from public.reviews
   where user_id = v_uid and created_at > now() - interval '24 hours';
  if v_recent >= 5 then raise exception 'rate_limited'; end if;

  if exists (select 1 from public.reviews where user_id = v_uid and lower(btrim(body)) = lower(v_body)) then
    raise exception 'duplicate_text';
  end if;

  insert into public.reviews (listing_id, user_id, job_id, reviewer_name, rating, body, status)
  values (v_job.listing_id, v_uid, p_job_id, v_name, p_rating, v_body, 'pending')
  returning id into v_id;

  return jsonb_build_object('review_id', v_id, 'status', 'pending');
exception when unique_violation then
  raise exception 'already_reviewed';
end;
$$;

-- ── public: rating summary for a listing ──
create or replace function public.listing_review_summary(p_listing_id uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'average', coalesce(round(avg(r.rating)::numeric, 1), 0),
    'count', count(r.id),
    'distribution', jsonb_build_object(
      '5', count(r.id) filter (where r.rating = 5),
      '4', count(r.id) filter (where r.rating = 4),
      '3', count(r.id) filter (where r.rating = 3),
      '2', count(r.id) filter (where r.rating = 2),
      '1', count(r.id) filter (where r.rating = 1)))
    from public.listings l
    left join public.reviews r on r.listing_id = l.id and r.status = 'approved'
   where l.id = p_listing_id and l.is_published;
$$;

-- ── signed-in users: report a review ──
create or replace function public.report_review(p_review_id uuid, p_reason text, p_details text)
returns text language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_owner uuid; v_recent integer;
begin
  if v_uid is null then raise exception 'not_signed_in'; end if;
  if p_reason not in ('inappropriate', 'misleading', 'spam', 'not_genuine', 'other') then raise exception 'invalid_reason'; end if;
  if p_details is not null and char_length(p_details) > 500 then raise exception 'details_too_long'; end if;
  select user_id into v_owner from public.reviews where id = p_review_id and status = 'approved';
  if not found then raise exception 'review_not_found'; end if;
  if v_owner = v_uid then raise exception 'own_review'; end if;
  select count(*) into v_recent from public.review_reports
   where reporter_id = v_uid and created_at > now() - interval '24 hours';
  if v_recent >= 20 then raise exception 'rate_limited'; end if;
  insert into public.review_reports (review_id, reporter_id, reason, details)
  values (p_review_id, v_uid, p_reason, nullif(btrim(p_details), ''))
  on conflict (review_id, reporter_id) do nothing;
  return 'reported';
end;
$$;

-- ── admin: moderation queue + decisions ──
create or replace function public.admin_review_queue(p_status text default 'pending')
returns table (
  id uuid, listing_id uuid, business_name text, reviewer_name text, reviewer_email text,
  rating integer, body text, status text, created_at timestamptz, moderation_note text,
  open_reports integer, report_reasons text[]
)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  return query
    select r.id, r.listing_id, b.business_name, r.reviewer_name, u.email::text,
           r.rating, r.body, r.status, r.created_at, r.moderation_note,
           (select count(*)::int from public.review_reports rr where rr.review_id = r.id and rr.status = 'open'),
           (select array_agg(distinct rr.reason) from public.review_reports rr where rr.review_id = r.id and rr.status = 'open')
      from public.reviews r
      join public.listings l on l.id = r.listing_id
      left join public.businesses b on b.id = l.business_id
      left join auth.users u on u.id = r.user_id
     where (p_status = 'reported' and exists (select 1 from public.review_reports rr where rr.review_id = r.id and rr.status = 'open'))
        or (p_status <> 'reported' and r.status = p_status)
     order by r.created_at desc
     limit 200;
end;
$$;

create or replace function public.moderate_review(p_review_id uuid, p_status text, p_note text)
returns text language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'forbidden'; end if;
  if p_status not in ('approved', 'rejected') then raise exception 'invalid_status'; end if;
  update public.reviews
     set status = p_status, moderated_at = now(), moderated_by = auth.uid(),
         moderation_note = nullif(btrim(coalesce(p_note, '')), '')
   where id = p_review_id;
  if not found then raise exception 'review_not_found'; end if;
  update public.review_reports set status = 'resolved', resolved_at = now(), resolved_by = auth.uid()
   where review_id = p_review_id and status = 'open';
  return p_status;
end;
$$;

-- ── function execute grants ──
revoke execute on function public.refresh_listing_rating(uuid) from public, anon, authenticated;
revoke execute on function public.reviews_after_change() from public, anon, authenticated;
revoke execute on function public.my_review_jobs() from public, anon;
revoke execute on function public.submit_review(uuid, integer, text, text) from public, anon;
revoke execute on function public.report_review(uuid, text, text) from public, anon;
revoke execute on function public.admin_review_queue(text) from public, anon;
revoke execute on function public.moderate_review(uuid, text, text) from public, anon;
revoke execute on function public.listing_review_summary(uuid) from public;

grant execute on function public.my_review_jobs() to authenticated;
grant execute on function public.submit_review(uuid, integer, text, text) to authenticated;
grant execute on function public.report_review(uuid, text, text) to authenticated;
grant execute on function public.admin_review_queue(text) to authenticated;
grant execute on function public.moderate_review(uuid, text, text) to authenticated;
grant execute on function public.listing_review_summary(uuid) to anon, authenticated;
