-- Booking email outbox. A trigger on skip_bookings queues one row per email;
-- /api/send-booking-emails (service role only) claims rows, sends them through
-- Resend and marks them sent. Recipients and content come from the database,
-- never from the browser.
create table if not exists public.booking_emails (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid not null references public.skip_bookings(id) on delete cascade,
  kind text not null check (kind in (
    'requested', 'confirmed', 'declined', 'permit_approved', 'permit_refused',
    'delivered', 'collection_requested', 'collected', 'cancelled_by_customer', 'cancelled_by_business')),
  recipient text not null check (recipient in ('business', 'customer')),
  status text not null default 'pending' check (status in ('pending', 'sending', 'sent', 'failed')),
  attempts integer not null default 0,
  last_error text,
  created_at timestamptz not null default now(),
  claimed_at timestamptz,
  sent_at timestamptz
);
alter table public.booking_emails enable row level security;
revoke all on public.booking_emails from anon, authenticated;
create index if not exists booking_emails_pending_idx on public.booking_emails (status, created_at);

create or replace function public.queue_booking_emails()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_kind text; v_to text;
begin
  if tg_op = 'INSERT' then
    insert into public.booking_emails (booking_id, kind, recipient) values (new.id, 'requested', 'business');
    return null;
  end if;

  if new.status is distinct from old.status then
    v_kind := case
      when new.status = 'confirmed' then 'confirmed'
      when new.status = 'declined' then 'declined'
      when new.status = 'on_hire' and old.status = 'confirmed' then 'delivered'
      when new.status = 'collection_requested' then 'collection_requested'
      when new.status = 'collected' then 'collected'
      when new.status = 'cancelled' and auth.uid() = old.customer_id then 'cancelled_by_customer'
      when new.status = 'cancelled' then 'cancelled_by_business'
    end;
    if v_kind is not null then
      v_to := case when v_kind in ('collection_requested', 'cancelled_by_customer') then 'business' else 'customer' end;
      insert into public.booking_emails (booking_id, kind, recipient) values (new.id, v_kind, v_to);
    end if;
  end if;

  if new.permit_status is distinct from old.permit_status and new.permit_status in ('approved', 'refused') then
    insert into public.booking_emails (booking_id, kind, recipient)
    values (new.id, 'permit_' || new.permit_status, 'customer');
  end if;
  return null;
end;
$$;

drop trigger if exists skip_bookings_queue_emails on public.skip_bookings;
create trigger skip_bookings_queue_emails after insert or update on public.skip_bookings
  for each row execute function public.queue_booking_emails();

create or replace function public.claim_booking_emails(p_limit integer default 20)
returns table (id uuid, kind text, recipient text, to_email text, attempts integer, booking jsonb)
language sql security definer set search_path = public as $$
  with picked as (
    select e.id from public.booking_emails e
     where e.attempts < 5
       and (e.status = 'pending' or (e.status = 'sending' and e.claimed_at < now() - interval '10 minutes'))
     order by e.created_at
     limit least(greatest(coalesce(p_limit, 20), 1), 50)
     for update skip locked
  ), claimed as (
    update public.booking_emails e
       set status = 'sending', attempts = e.attempts + 1, claimed_at = now()
      from picked where e.id = picked.id
    returning e.*
  )
  select c.id, c.kind, c.recipient,
         case when c.recipient = 'business' then coalesce(nullif(btrim(b.email), ''), bu.email::text) else cu.email::text end,
         c.attempts,
         jsonb_build_object(
           'business_name', b.business_name, 'business_phone', b.phone,
           'contact_name', k.contact_name, 'contact_phone', k.contact_phone, 'customer_email', cu.email,
           'size_yards', k.size_yards, 'hire_days', k.hire_days, 'total_pence', k.total_pence,
           'permit_fee_pence', k.permit_fee_pence, 'placement', k.placement, 'permit_status', k.permit_status,
           'address_line', k.address_line, 'town', k.town, 'postcode', k.postcode, 'access_notes', k.access_notes,
           'delivery_date', k.delivery_date, 'hire_ends_on', coalesce(k.delivered_at::date, k.delivery_date) + k.hire_days,
           'business_note', k.business_note, 'collection_preferred_date', k.collection_preferred_date)
    from claimed c
    join public.skip_bookings k on k.id = c.booking_id
    join public.businesses b on b.id = k.business_id
    left join auth.users bu on bu.id = k.business_id
    left join auth.users cu on cu.id = k.customer_id;
$$;

create or replace function public.finish_booking_email(p_id uuid, p_ok boolean, p_error text)
returns void language sql security definer set search_path = public as $$
  update public.booking_emails
     set status = case when p_ok then 'sent' when attempts >= 5 then 'failed' else 'pending' end,
         sent_at = case when p_ok then now() end,
         last_error = case when p_ok then null else left(p_error, 500) end
   where id = p_id and status = 'sending';
$$;

revoke execute on function public.queue_booking_emails() from public, anon, authenticated;
revoke execute on function public.claim_booking_emails(integer) from public, anon, authenticated;
revoke execute on function public.finish_booking_email(uuid, boolean, text) from public, anon, authenticated;
grant execute on function public.claim_booking_emails(integer) to service_role;
grant execute on function public.finish_booking_email(uuid, boolean, text) to service_role;
