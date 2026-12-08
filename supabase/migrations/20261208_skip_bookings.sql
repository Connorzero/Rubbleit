-- Direct skip bookings: fixed price lists, driveway/road placement (company arranges
-- road permits), and a customer-facing "skip on hire" lifecycle with "ready to collect".
-- All client access goes through the security-definer functions below; the tables
-- themselves grant nothing to anon/authenticated.

alter table public.listings
  add column if not exists accepts_bookings boolean not null default false,
  add column if not exists road_permit_fee_pence integer
    check (road_permit_fee_pence is null or road_permit_fee_pence between 0 and 50000);

create table if not exists public.skip_prices (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  size_yards integer not null check (size_yards in (2, 3, 4, 6, 8, 10, 12, 14, 16, 20, 40)),
  price_pence integer not null check (price_pence between 1000 and 500000),
  hire_days integer not null default 14 check (hire_days between 1 and 90),
  updated_at timestamptz not null default now(),
  unique (business_id, size_yards)
);
alter table public.skip_prices enable row level security;
revoke all on public.skip_prices from anon, authenticated;

create table if not exists public.skip_bookings (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references auth.users(id) on delete cascade,
  business_id uuid not null references public.businesses(id) on delete cascade,
  listing_id uuid not null references public.listings(id) on delete cascade,
  size_yards integer not null,
  hire_days integer not null,
  skip_price_pence integer not null check (skip_price_pence >= 0),
  permit_fee_pence integer not null default 0 check (permit_fee_pence >= 0),
  total_pence integer generated always as (skip_price_pence + permit_fee_pence) stored,
  placement text not null check (placement in ('driveway', 'road')),
  permit_status text not null check (permit_status in ('not_needed', 'pending', 'approved', 'refused')),
  address_line text not null check (char_length(address_line) between 3 and 200),
  town text not null check (char_length(town) between 1 and 80),
  postcode text not null check (char_length(postcode) between 5 and 8),
  access_notes text check (access_notes is null or char_length(access_notes) <= 500),
  contact_name text not null check (char_length(contact_name) between 1 and 80),
  contact_phone text not null check (contact_phone ~ '^0[0-9]{9,10}$'),
  delivery_date date not null,
  status text not null default 'requested'
    check (status in ('requested', 'confirmed', 'declined', 'on_hire', 'collection_requested', 'collected', 'cancelled')),
  business_note text check (business_note is null or char_length(business_note) <= 500),
  collection_preferred_date date,
  -- Reserved for a later card-payment launch; unused while customers pay the company directly.
  payment_method text not null default 'pay_company' check (payment_method in ('pay_company', 'card')),
  payment_status text not null default 'not_collected' check (payment_status in ('not_collected', 'pending', 'paid', 'refunded')),
  platform_fee_pence integer not null default 0 check (platform_fee_pence >= 0),
  stripe_payment_intent_id text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  confirmed_at timestamptz,
  delivered_at timestamptz,
  collection_requested_at timestamptz,
  collected_at timestamptz,
  closed_at timestamptz
);
alter table public.skip_bookings enable row level security;
revoke all on public.skip_bookings from anon, authenticated;

create index if not exists skip_bookings_customer_idx on public.skip_bookings (customer_id, created_at desc);
create index if not exists skip_bookings_business_idx on public.skip_bookings (business_id, status, delivery_date);

create or replace function public.skip_bookings_touch()
returns trigger language plpgsql set search_path = public as $$
begin new.updated_at := now(); return new; end;
$$;
drop trigger if exists skip_bookings_touch on public.skip_bookings;
create trigger skip_bookings_touch before update on public.skip_bookings
  for each row execute function public.skip_bookings_touch();

-- Public: price list for a published listing that takes bookings.
create or replace function public.listing_booking_options(p_listing_id uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select case when l.id is null then null else jsonb_build_object(
    'accepts_bookings', true,
    'road_placement', l.road_permit_fee_pence is not null,
    'road_permit_fee_pence', l.road_permit_fee_pence,
    'prices', coalesce((select jsonb_agg(jsonb_build_object(
                 'size_yards', p.size_yards, 'price_pence', p.price_pence, 'hire_days', p.hire_days)
                 order by p.size_yards)
               from public.skip_prices p where p.business_id = l.business_id), '[]'::jsonb),
    'business_name', b.business_name)
  end
  from public.listings l
  join public.businesses b on b.id = l.business_id
  where l.id = p_listing_id and l.is_published and l.accepts_bookings
    and exists (select 1 from public.skip_prices p where p.business_id = l.business_id);
$$;

-- Business: read and replace own booking settings.
create or replace function public.my_booking_settings()
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'accepts_bookings', coalesce(l.accepts_bookings, false),
    'road_permit_fee_pence', l.road_permit_fee_pence,
    'has_listing', l.id is not null,
    'prices', coalesce((select jsonb_agg(jsonb_build_object(
                 'size_yards', p.size_yards, 'price_pence', p.price_pence, 'hire_days', p.hire_days)
                 order by p.size_yards)
               from public.skip_prices p where p.business_id = auth.uid()), '[]'::jsonb))
  from (select 1) one
  left join lateral (select * from public.listings x where x.business_id = auth.uid()
                     order by x.created_at limit 1) l on true
  where auth.uid() is not null
    and exists (select 1 from public.businesses where id = auth.uid());
$$;

create or replace function public.set_booking_settings(p_accepts boolean, p_road_permit_fee_pence integer, p_prices jsonb)
returns text language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_item jsonb; v_size int; v_price int; v_days int; v_listing uuid;
begin
  if v_uid is null or not exists (select 1 from public.businesses where id = v_uid) then raise exception 'forbidden'; end if;
  select id into v_listing from public.listings where business_id = v_uid order by created_at limit 1;
  if v_listing is null then raise exception 'no_listing'; end if;
  if p_road_permit_fee_pence is not null and p_road_permit_fee_pence not between 0 and 50000 then raise exception 'invalid_permit_fee'; end if;
  if p_prices is null or jsonb_typeof(p_prices) <> 'array' or jsonb_array_length(p_prices) > 11 then raise exception 'invalid_prices'; end if;
  if coalesce(p_accepts, false) and jsonb_array_length(p_prices) = 0 then raise exception 'prices_required'; end if;

  delete from public.skip_prices where business_id = v_uid;
  for v_item in select * from jsonb_array_elements(p_prices) loop
    begin
      v_size := (v_item->>'size_yards')::int;
      v_price := (v_item->>'price_pence')::int;
      v_days := coalesce((v_item->>'hire_days')::int, 14);
    exception when others then raise exception 'invalid_prices';
    end;
    if v_size not in (2, 3, 4, 6, 8, 10, 12, 14, 16, 20, 40) then raise exception 'invalid_size'; end if;
    if v_price not between 1000 and 500000 then raise exception 'invalid_price'; end if;
    if v_days not between 1 and 90 then raise exception 'invalid_hire_days'; end if;
    insert into public.skip_prices (business_id, size_yards, price_pence, hire_days)
    values (v_uid, v_size, v_price, v_days)
    on conflict (business_id, size_yards) do update set price_pence = excluded.price_pence, hire_days = excluded.hire_days, updated_at = now();
  end loop;

  update public.listings
     set accepts_bookings = coalesce(p_accepts, false), road_permit_fee_pence = p_road_permit_fee_pence, updated_at = now()
   where id = v_listing;
  return 'saved';
end;
$$;

-- Customer: create a booking. Price, hire period and permit fee are copied from the
-- company's current price list, never taken from the client.
create or replace function public.create_skip_booking(
  p_listing_id uuid, p_size_yards integer, p_placement text, p_delivery_date date,
  p_address_line text, p_town text, p_postcode text, p_contact_name text, p_contact_phone text, p_access_notes text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
  v_l record; v_p record;
  v_postcode text := upper(regexp_replace(btrim(coalesce(p_postcode, '')), '\s+', ' ', 'g'));
  v_phone text := public.normalize_uk_phone(p_contact_phone);
  v_addr text := btrim(coalesce(p_address_line, ''));
  v_town text := btrim(coalesce(p_town, ''));
  v_name text := btrim(coalesce(p_contact_name, ''));
  v_notes text := nullif(btrim(coalesce(p_access_notes, '')), '');
  v_min_date date;
  v_id uuid;
begin
  if v_uid is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from auth.users where id = v_uid and email_confirmed_at is not null) then raise exception 'email_unconfirmed'; end if;

  select l.id, l.business_id, l.road_permit_fee_pence into v_l
    from public.listings l where l.id = p_listing_id and l.is_published and l.accepts_bookings;
  if not found then raise exception 'not_bookable'; end if;
  if v_l.business_id = v_uid then raise exception 'own_business'; end if;

  select * into v_p from public.skip_prices where business_id = v_l.business_id and size_yards = p_size_yards;
  if not found then raise exception 'size_unavailable'; end if;

  if p_placement not in ('driveway', 'road') then raise exception 'invalid_placement'; end if;
  if p_placement = 'road' and v_l.road_permit_fee_pence is null then raise exception 'road_unavailable'; end if;

  v_min_date := current_date + case when p_placement = 'road' then 5 else 1 end;
  if p_delivery_date is null or p_delivery_date < v_min_date then
    raise exception '%', case when p_placement = 'road' then 'date_too_soon_road' else 'date_too_soon' end;
  end if;
  if p_delivery_date > current_date + 90 then raise exception 'date_too_far'; end if;

  if char_length(v_addr) not between 3 and 200 then raise exception 'invalid_address'; end if;
  if char_length(v_town) not between 1 and 80 then raise exception 'invalid_town'; end if;
  if v_postcode !~ '^[A-Z]{1,2}[0-9][A-Z0-9]? [0-9][A-Z]{2}$' then
    v_postcode := regexp_replace(replace(v_postcode, ' ', ''), '^(.+)([0-9][A-Z]{2})$', '\1 \2');
    if v_postcode !~ '^[A-Z]{1,2}[0-9][A-Z0-9]? [0-9][A-Z]{2}$' then raise exception 'invalid_postcode'; end if;
  end if;
  if char_length(v_name) not between 1 and 80 then raise exception 'invalid_name'; end if;
  if v_phone is null or v_phone !~ '^0[0-9]{9,10}$' then raise exception 'invalid_phone'; end if;
  if v_notes is not null and char_length(v_notes) > 500 then raise exception 'notes_too_long'; end if;

  perform pg_advisory_xact_lock(hashtext('skip_booking:' || v_uid::text));
  if (select count(*) from public.skip_bookings where customer_id = v_uid and status = 'requested') >= 3 then
    raise exception 'too_many_open';
  end if;
  if (select count(*) from public.skip_bookings where customer_id = v_uid and created_at > now() - interval '24 hours') >= 5 then
    raise exception 'rate_limited';
  end if;

  insert into public.skip_bookings (
    customer_id, business_id, listing_id, size_yards, hire_days, skip_price_pence, permit_fee_pence,
    placement, permit_status, address_line, town, postcode, access_notes, contact_name, contact_phone, delivery_date)
  values (
    v_uid, v_l.business_id, v_l.id, v_p.size_yards, v_p.hire_days, v_p.price_pence,
    case when p_placement = 'road' then v_l.road_permit_fee_pence else 0 end,
    p_placement, case when p_placement = 'road' then 'pending' else 'not_needed' end,
    v_addr, v_town, v_postcode, v_notes, v_name, v_phone, p_delivery_date)
  returning id into v_id;

  return jsonb_build_object('booking_id', v_id, 'status', 'requested');
end;
$$;

create or replace function public.my_skip_bookings()
returns table (
  id uuid, business_name text, business_phone text, listing_slug text,
  size_yards integer, hire_days integer, skip_price_pence integer, permit_fee_pence integer, total_pence integer,
  placement text, permit_status text, address_line text, town text, postcode text, access_notes text,
  delivery_date date, hire_ends_on date, status text, business_note text, collection_preferred_date date,
  created_at timestamptz, delivered_at timestamptz, collection_requested_at timestamptz, collected_at timestamptz
)
language sql stable security definer set search_path = public as $$
  select k.id, b.business_name,
         case when k.status in ('confirmed', 'on_hire', 'collection_requested') then b.phone end,
         l.slug, k.size_yards, k.hire_days, k.skip_price_pence, k.permit_fee_pence, k.total_pence,
         k.placement, k.permit_status, k.address_line, k.town, k.postcode, k.access_notes,
         k.delivery_date, (coalesce(k.delivered_at::date, k.delivery_date) + k.hire_days),
         k.status, k.business_note, k.collection_preferred_date,
         k.created_at, k.delivered_at, k.collection_requested_at, k.collected_at
    from public.skip_bookings k
    join public.businesses b on b.id = k.business_id
    left join public.listings l on l.id = k.listing_id
   where k.customer_id = auth.uid()
   order by (k.status in ('declined', 'collected', 'cancelled')), k.delivery_date desc, k.created_at desc
   limit 100;
$$;

create or replace function public.customer_update_booking(p_booking_id uuid, p_action text, p_preferred_date date)
returns text language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_k record;
begin
  if v_uid is null then raise exception 'not_signed_in'; end if;
  select * into v_k from public.skip_bookings where id = p_booking_id and customer_id = v_uid for update;
  if not found then raise exception 'booking_not_found'; end if;

  if p_action = 'ready_to_collect' then
    if v_k.status <> 'on_hire' then raise exception 'invalid_transition'; end if;
    if p_preferred_date is not null and (p_preferred_date < current_date or p_preferred_date > current_date + 60) then
      raise exception 'invalid_date';
    end if;
    update public.skip_bookings
       set status = 'collection_requested', collection_requested_at = now(), collection_preferred_date = p_preferred_date
     where id = v_k.id;
  elsif p_action = 'undo_ready' then
    if v_k.status <> 'collection_requested' then raise exception 'invalid_transition'; end if;
    update public.skip_bookings
       set status = 'on_hire', collection_requested_at = null, collection_preferred_date = null
     where id = v_k.id;
  elsif p_action = 'cancel' then
    if v_k.status not in ('requested', 'confirmed') then raise exception 'invalid_transition'; end if;
    update public.skip_bookings set status = 'cancelled', closed_at = now() where id = v_k.id;
  else
    raise exception 'invalid_action';
  end if;
  return p_action;
end;
$$;

create or replace function public.business_skip_bookings()
returns table (
  id uuid, customer_email text, contact_name text, contact_phone text,
  size_yards integer, hire_days integer, total_pence integer, permit_fee_pence integer,
  placement text, permit_status text, address_line text, town text, postcode text, access_notes text,
  delivery_date date, hire_ends_on date, status text, business_note text, collection_preferred_date date,
  created_at timestamptz, delivered_at timestamptz, collection_requested_at timestamptz, collected_at timestamptz
)
language sql stable security definer set search_path = public as $$
  select k.id, u.email::text, k.contact_name, k.contact_phone,
         k.size_yards, k.hire_days, k.total_pence, k.permit_fee_pence,
         k.placement, k.permit_status, k.address_line, k.town, k.postcode, k.access_notes,
         k.delivery_date, (coalesce(k.delivered_at::date, k.delivery_date) + k.hire_days),
         k.status, k.business_note, k.collection_preferred_date,
         k.created_at, k.delivered_at, k.collection_requested_at, k.collected_at
    from public.skip_bookings k
    left join auth.users u on u.id = k.customer_id
   where k.business_id = auth.uid()
   order by (k.status in ('declined', 'collected', 'cancelled')),
            (k.status = 'collection_requested') desc, k.delivery_date, k.created_at
   limit 300;
$$;

create or replace function public.business_update_booking(p_booking_id uuid, p_action text, p_note text)
returns text language plpgsql security definer set search_path = public as $$
declare v_uid uuid := auth.uid(); v_k record; v_note text := nullif(btrim(coalesce(p_note, '')), '');
begin
  if v_uid is null then raise exception 'not_signed_in'; end if;
  if v_note is not null and char_length(v_note) > 500 then raise exception 'note_too_long'; end if;
  select * into v_k from public.skip_bookings where id = p_booking_id and business_id = v_uid for update;
  if not found then raise exception 'booking_not_found'; end if;

  if p_action = 'confirm' then
    if v_k.status <> 'requested' then raise exception 'invalid_transition'; end if;
    update public.skip_bookings set status = 'confirmed', confirmed_at = now(), business_note = coalesce(v_note, business_note) where id = v_k.id;
  elsif p_action = 'decline' then
    if v_k.status <> 'requested' then raise exception 'invalid_transition'; end if;
    if v_note is null then raise exception 'reason_required'; end if;
    update public.skip_bookings set status = 'declined', business_note = v_note, closed_at = now() where id = v_k.id;
  elsif p_action in ('permit_approved', 'permit_refused') then
    if v_k.placement <> 'road' or v_k.status not in ('requested', 'confirmed') then raise exception 'invalid_transition'; end if;
    update public.skip_bookings
       set permit_status = case when p_action = 'permit_approved' then 'approved' else 'refused' end,
           business_note = coalesce(v_note, business_note)
     where id = v_k.id;
  elsif p_action = 'delivered' then
    if v_k.status <> 'confirmed' then raise exception 'invalid_transition'; end if;
    if v_k.placement = 'road' and v_k.permit_status <> 'approved' then raise exception 'permit_not_approved'; end if;
    update public.skip_bookings set status = 'on_hire', delivered_at = now() where id = v_k.id;
  elsif p_action = 'collected' then
    if v_k.status not in ('on_hire', 'collection_requested') then raise exception 'invalid_transition'; end if;
    update public.skip_bookings set status = 'collected', collected_at = now(), closed_at = now() where id = v_k.id;
  elsif p_action = 'cancel' then
    if v_k.status <> 'confirmed' then raise exception 'invalid_transition'; end if;
    if v_note is null then raise exception 'reason_required'; end if;
    update public.skip_bookings set status = 'cancelled', business_note = v_note, closed_at = now() where id = v_k.id;
  else
    raise exception 'invalid_action';
  end if;
  return p_action;
end;
$$;

revoke execute on function public.skip_bookings_touch() from public, anon, authenticated;
revoke execute on function public.listing_booking_options(uuid) from public;
revoke execute on function public.my_booking_settings() from public, anon;
revoke execute on function public.set_booking_settings(boolean, integer, jsonb) from public, anon;
revoke execute on function public.create_skip_booking(uuid, integer, text, date, text, text, text, text, text, text) from public, anon;
revoke execute on function public.my_skip_bookings() from public, anon;
revoke execute on function public.customer_update_booking(uuid, text, date) from public, anon;
revoke execute on function public.business_skip_bookings() from public, anon;
revoke execute on function public.business_update_booking(uuid, text, text) from public, anon;

grant execute on function public.listing_booking_options(uuid) to anon, authenticated;
grant execute on function public.my_booking_settings() to authenticated;
grant execute on function public.set_booking_settings(boolean, integer, jsonb) to authenticated;
grant execute on function public.create_skip_booking(uuid, integer, text, date, text, text, text, text, text, text) to authenticated;
grant execute on function public.my_skip_bookings() to authenticated;
grant execute on function public.customer_update_booking(uuid, text, date) to authenticated;
grant execute on function public.business_skip_bookings() to authenticated;
grant execute on function public.business_update_booking(uuid, text, text) to authenticated;
