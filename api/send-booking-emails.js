// Drains the booking_emails queue (filled by a trigger on skip_bookings) and
// sends each message through Resend. Safe to call by anyone, any number of
// times: it can only send emails that the database has already queued, and
// claim_booking_emails locks rows so concurrent calls never double-send.

const SUPABASE_URL = process.env.SUPABASE_URL || process.env.NEXT_PUBLIC_SUPABASE_URL;
const SERVICE_KEY = process.env.SUPABASE_SERVICE_ROLE_KEY;
const RESEND_KEY = process.env.RESEND_API_KEY;
const FROM_DOMAIN = process.env.RESEND_EMAIL_DOMAIN;
const SITE = process.env.VERCEL_PROJECT_PRODUCTION_URL ? `https://${process.env.VERCEL_PROJECT_PRODUCTION_URL}` : '';

const esc = (v) => String(v ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const money = (p) => `£${(Number(p || 0) / 100).toFixed(2).replace(/\.00$/, '')}`;
const day = (d) => (d ? new Date(`${String(d).slice(0, 10)}T12:00:00Z`).toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', year: 'numeric', timeZone: 'Europe/London' }) : '');

async function rpc(fn, args) {
  const res = await fetch(`${SUPABASE_URL}/rest/v1/rpc/${fn}`, {
    method: 'POST',
    headers: { apikey: SERVICE_KEY, Authorization: `Bearer ${SERVICE_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify(args),
  });
  if (!res.ok) throw new Error(`${fn} ${res.status}: ${(await res.text()).slice(0, 300)}`);
  const text = await res.text();
  return text ? JSON.parse(text) : null;
}

function details(b) {
  const rows = [
    ['Skip', `${b.size_yards} yard, ${b.hire_days} day hire`],
    ['Delivery', day(b.delivery_date)],
    ['Address', `${b.address_line}, ${b.town} ${b.postcode}`],
    ['Placement', b.placement === 'road' ? 'On the road (council permit needed)' : 'Driveway / private land'],
    ['Total', `${money(b.total_pence)}${b.permit_fee_pence ? ` incl. ${money(b.permit_fee_pence)} permit` : ''}, paid to the company`],
  ];
  return `<table style="border-collapse:collapse;margin:16px 0;font-size:14px">${rows
    .map(([k, v]) => `<tr><td style="padding:4px 16px 4px 0;color:#6b6b6b;vertical-align:top">${esc(k)}</td><td style="padding:4px 0">${esc(v)}</td></tr>`)
    .join('')}</table>`;
}

const note = (b, label) => (b.business_note ? `<p><strong>${esc(label)}:</strong> ${esc(b.business_note)}</p>` : '');
const link = (path, label) => (SITE ? `<p><a href="${SITE}${path}" style="display:inline-block;background:#1f2a24;color:#ffffff;padding:10px 18px;border-radius:6px;text-decoration:none">${esc(label)}</a></p>` : '');

function compose(kind, b) {
  const biz = b.business_name || 'the skip company';
  const acct = link('/account', 'View your booking');
  const dash = link('/dashboard', 'Open your dashboard');
  switch (kind) {
    case 'requested':
      return [`New skip booking: ${b.size_yards} yard for ${day(b.delivery_date)}`,
        `<p>You have a new booking request from ${esc(b.contact_name)}. Please confirm or decline it in your dashboard.</p>${details(b)}
         <p><strong>Customer:</strong> ${esc(b.contact_name)}, ${esc(b.contact_phone)}, ${esc(b.customer_email)}</p>
         ${b.access_notes ? `<p><strong>Access notes:</strong> ${esc(b.access_notes)}</p>` : ''}
         ${b.placement === 'road' ? '<p>This skip goes on the road, so you will need to apply for the council permit.</p>' : ''}${dash}`];
    case 'confirmed':
      return [`Your skip booking with ${biz} is confirmed`,
        `<p>Good news: ${esc(biz)} has confirmed your skip.</p>${details(b)}${note(b, 'Message from the company')}
         ${b.placement === 'road' ? '<p>They are arranging the council permit and will let you know once it is approved.</p>' : ''}
         <p>Questions? Call ${esc(biz)} on ${esc(b.business_phone)}.</p>${acct}`];
    case 'declined':
      return [`${biz} couldn't take your skip booking`,
        `<p>Sorry, ${esc(biz)} isn't able to take this booking.</p>${note(b, 'Reason')}${details(b)}<p>You can book with another company on Rubbleit.</p>${acct}`];
    case 'permit_approved':
      return ['Your skip permit has been approved',
        `<p>The council permit for your skip has been approved, so ${esc(biz)} can deliver it to the road as planned.</p>${details(b)}${acct}`];
    case 'permit_refused':
      return ['Your skip permit was refused',
        `<p>The council refused the road permit for your skip. ${esc(biz)} will be in touch about other options.</p>${note(b, 'Message from the company')}
         <p>You can reach them on ${esc(b.business_phone)}.</p>${acct}`];
    case 'delivered':
      return ['Your skip has been delivered',
        `<p>${esc(biz)} has marked your skip as delivered. Your hire runs until <strong>${esc(day(b.hire_ends_on))}</strong>.</p>
         <p>When you've finished, press <strong>Ready to collect</strong> in your account and they'll be notified.</p>${acct}`];
    case 'collection_requested':
      return [`Skip ready to collect: ${b.address_line}, ${b.postcode}`,
        `<p>${esc(b.contact_name)} says their skip is ready to collect${b.collection_preferred_date ? `, ideally on <strong>${esc(day(b.collection_preferred_date))}</strong>` : ''}.</p>
         ${details(b)}<p><strong>Customer:</strong> ${esc(b.contact_name)}, ${esc(b.contact_phone)}</p>${dash}`];
    case 'collected':
      return ['Your skip has been collected',
        `<p>${esc(biz)} has collected your skip. Thanks for booking through Rubbleit.</p><p>You can leave them a review from your account.</p>${acct}`];
    case 'cancelled_by_customer':
      return [`Booking cancelled: ${b.address_line}, ${b.postcode}`,
        `<p>${esc(b.contact_name)} has cancelled their booking. No action is needed.</p>${details(b)}${dash}`];
    case 'cancelled_by_business':
      return [`${biz} cancelled your skip booking`,
        `<p>${esc(biz)} has cancelled your booking.</p>${note(b, 'Reason')}${details(b)}<p>Call them on ${esc(b.business_phone)} if you have questions.</p>${acct}`];
    default:
      return null;
  }
}

function wrap(body) {
  return `<!doctype html><html><body style="margin:0;background:#f5f5f3;font-family:Arial,Helvetica,sans-serif;color:#1f2a24;line-height:1.5">
  <div style="max-width:560px;margin:0 auto;padding:24px"><div style="background:#ffffff;border-radius:8px;padding:24px">
  <p style="font-weight:bold;font-size:18px;margin:0 0 16px">Rubbleit</p>${body}</div>
  <p style="font-size:12px;color:#6b6b6b;text-align:center">You're receiving this because of a skip booking on Rubbleit.</p></div></body></html>`;
}

async function sendOne(email) {
  const composed = compose(email.kind, email.booking || {});
  if (!composed || !email.to_email) throw new Error(`cannot compose ${email.kind} (recipient ${email.to_email ? 'ok' : 'missing'})`);
  const [subject, body] = composed;
  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: `Bearer ${RESEND_KEY}`, 'Content-Type': 'application/json', 'Idempotency-Key': `booking-email-${email.id}` },
    body: JSON.stringify({ from: `Rubbleit <bookings@${FROM_DOMAIN}>`, to: [email.to_email], subject, html: wrap(body) }),
  });
  if (!res.ok) throw new Error(`resend ${res.status}: ${(await res.text()).slice(0, 300)}`);
}

export default async function handler(req, res) {
  if (req.method !== 'POST' && req.method !== 'GET') return res.status(405).json({ error: 'method_not_allowed' });
  if (!SUPABASE_URL || !SERVICE_KEY || !RESEND_KEY || !FROM_DOMAIN) {
    console.error('send-booking-emails: missing configuration');
    return res.status(500).json({ error: 'not_configured' });
  }
  let sent = 0, failed = 0;
  try {
    const batch = (await rpc('claim_booking_emails', { p_limit: 20 })) || [];
    for (const email of batch) {
      try {
        await sendOne(email);
        await rpc('finish_booking_email', { p_id: email.id, p_ok: true, p_error: null });
        sent++;
      } catch (err) {
        failed++;
        console.error('booking email failed:', email.id, email.kind, err.message);
        await rpc('finish_booking_email', { p_id: email.id, p_ok: false, p_error: err.message }).catch(() => {});
      }
    }
  } catch (err) {
    console.error('send-booking-emails:', err.message);
    return res.status(500).json({ error: 'send_failed' });
  }
  return res.status(200).json({ sent, failed });
}
