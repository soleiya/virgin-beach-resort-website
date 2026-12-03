-- =============================================================================
-- booking-v98: booking sources + inferred customer segments, split into the two
-- businesses — OVERNIGHT VILLAS and DAY TRIPPERS (staff Executive view + /exec).
--
-- villa_booking_channel(source) — where a Cloudbeds reservation was booked:
--   'Old website → Cloudbeds engine'  Website/Booking Engine, Website / OTA Extension
--                                     (the old site's BOOK button opened Cloudbeds)
--   'New website · guest'             New Website – Guest (guest booked it themselves)
--   'New website · staff'             New Website – Staff (staff keyed it on the site)
--   'OTA'                             Booking.com, Agoda, Expedia …
--   'Cloudbeds · staff'               keyed straight into Cloudbeds by staff; the
--                                     officer's tag (Email, Walk-In, Corporate,
--                                     Returnee …) is kept as detail only
--   'House use'                       Employee / Partners' stay (left out of segments)
--
-- daytrip_booking_channel(origin)    — where a day-trip booking came from:
--   'New website · guest' (site_guest), 'New website · staff' (site_staff, detail =
--   walk-in / messenger / phone / email), 'Reservations sheet · staff' (the old
--   sheet: every day trip before the new website went live on Nov 6, 2026).
--
-- exec_customer_mix(p_from, p_to) → jsonb { cutover, villas{…}, daytrips{…} }
--   channels      stays / visits in range by booking channel (revenue, bookings …),
--                 with the officer's tags as detail, and bookings made before vs
--                 since the Nov 6 cutover
--   made_by_month villas: reservations by the month they were MADE, per channel;
--                 day trips: bookings by VISIT month, per channel (sheet rows carry
--                 the import time, not the booking time)
--   personas      who the guest is, inferred from the booking: corporate/groups,
--                 families, barkada, couples, solo — one per booking, in that order
--   behaviours    how they buy (overlapping flags): regulars, big spenders, deal
--                 seekers, last-minute, weekday-only, long stays / lounge cabanas,
--                 seniors, pets; top_persona = the group (30+ bookings) where the
--                 behaviour is most common, with its rate
--   Villa revenue follows market_segments() (audited folio, then Cloudbeds'
--   forecast), so totals match the casita figures. Deal seeker (villa) = paid
--   ≤ 85% of the median nightly rate for that room type, month and weekend/weekday;
--   (day trip) = a discount, code or flash sale, or paid < 90% of list after the
--   senior/PWD discount. Big spender = top 20% spend per room-night (villas) / per guest among
--   parties of a similar size (day trips).
--   Regular = an earlier stay or visit by the same guest (phone, else email, else
--   Cloudbeds guest id / day trips: name) or tagged Returnee.
--
-- market_segments() now also returns this as "mix" (the exec-briefing edge function
-- passes it through unchanged — no redeploy needed).
-- Staff (authenticated) and service_role only; read-only.
-- =============================================================================

create or replace function public.villa_booking_channel(p_source text)
returns text language sql immutable as $function$
  select case
    when p_source is null or btrim(p_source) = ''                                   then 'Cloudbeds · staff'
    when p_source ~* '(employee|partners''? ?stay|complimentary|house use)'           then 'House use'
    when p_source ~* 'new website' and p_source ~* 'staff'                           then 'New website · staff'
    when p_source ~* 'new website'                                                   then 'New website · guest'
    when p_source ~* '(website|booking engine)'                                      then 'Old website → Cloudbeds engine'
    when p_source ~* '(booking\.com|agoda|expedia|airbnb|traveloka|trip\.com|klook|hotels\.com|\mota\M)' then 'OTA'
    else 'Cloudbeds · staff'
  end
$function$;

create or replace function public.daytrip_booking_channel(p_origin text, p_source text)
returns text language sql immutable as $function$
  select case
    when p_origin = 'site_guest' then 'New website · guest'
    when p_origin = 'site_staff' then 'New website · staff'
    when p_origin = 'sheet' or p_source = 'sheet_import' then 'Reservations sheet · staff'
    when p_source = 'website' then 'New website · guest'
    else 'New website · staff'
  end
$function$;

create or replace function public.exec_customer_mix(p_from date, p_to date)
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $function$
declare
  v_cut date := date '2026-11-06';       -- new website live: guest + staff bookings on the site
  v_audit date;
  v_has_pending boolean;
  v_villas jsonb;
  v_days jsonb;
  c_company constant text := '\m(inc|corp|corporation|company|co|ltd|llc|bank|school|university|college|foundation|association|dept|department|agency|services|holdings|enterprises?|team|office)\M';
begin
  if coalesce(auth.role(), '') not in ('authenticated', 'service_role') then raise exception 'Staff only'; end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 400 then raise exception 'Pick a range of up to 400 days'; end if;
  select max(t.service_date) into v_audit from cb_transactions t where t.code = '1000';
  select exists (select 1 from cb_pending_transactions) into v_has_pending;

  -- ======================================================= OVERNIGHT VILLAS
  with res as materialized (
    select r.id, r.status, coalesce(nullif(btrim(r.source), ''), 'Unknown') source,
           villa_booking_channel(r.source) chan, r.check_in, r.check_out,
           (r.created_at at time zone 'Asia/Manila')::date made,
           r.status in ('confirmed', 'not_confirmed', 'checked_in', 'checked_out') live
      from cb_reservations r where not coalesce(r.deleted, false)
  ),
  nights as materialized (   -- every live room night (any date): party, typical prices
    select n.reservation_id id, n.night, n.room_id, n.room_type_id, coalesce(n.rate, 0) rate,
           coalesce(n.adults, 0) adults, coalesce(n.children, 0) children,
           extract(isodow from n.night) in (5, 6) wkend
      from cb_room_nights n join res on res.id = n.reservation_id and res.live
     where coalesce(n.room_status, '') <> 'cancelled'
  ),
  rn as (
    select id, night, count(*)::int rooms, sum(rate) rate from nights where night between p_from and p_to group by 1, 2
  ),
  tx as (
    select t.reservation_id id, t.service_date night,
           sum(t.amount) filter (where t.code ~ '^1[012]00[AV]?$') room,
           sum(t.amount) filter (where t.code ~ '^[2345]000[AV]?$') other
      from cb_transactions t
     where t.reservation_id is not null and t.routed_from is null
       and t.service_date between p_from and least(p_to, coalesce(v_audit, p_from - 1))
     group by 1, 2
  ),
  pend as (
    select t.reservation_id id, t.service_date night,
           sum(t.amount) filter (where t.code ~ '^1[012]00[AV]?$') room,
           sum(t.amount) filter (where t.code ~ '^[2345]000[AV]?$') other
      from cb_pending_transactions t
     where t.reservation_id is not null and t.routed_from is null
       and t.service_date between greatest(p_from, coalesce(v_audit, p_from - 1) + 1) and p_to
     group by 1, 2
  ),
  rev as (
    select coalesce(tx.id, rn.id) id, coalesce(tx.room, 0) + coalesce(tx.other, 0) amt, coalesce(rn.rooms, 0) rooms
      from tx full join rn on rn.id = tx.id and rn.night = tx.night
     where coalesce(tx.night, rn.night) <= coalesce(v_audit, p_from - 1)
    union all
    select coalesce(pe.id, rn.id),
           case when v_has_pending then coalesce(pe.room, 0) else coalesce(rn.rate, 0) end + coalesce(pe.other, 0),
           coalesce(rn.rooms, 0)
      from rn full join pend pe on pe.id = rn.id and pe.night = rn.night
     where coalesce(rn.night, pe.night) > coalesce(v_audit, p_from - 1)
  ),
  per_res as (select id, sum(amt) revenue, sum(rooms)::int room_nights from rev group by id),
  typ as (
    select room_type_id, date_trunc('month', night) mo, wkend, percentile_cont(0.5) within group (order by rate) med
      from nights where rate > 0 group by 1, 2, 3
  ),
  shape as (
    select n.id,
           count(distinct n.room_id)::int rooms,
           max(n.adults + n.children) filter (where true) max_room_pax,
           bool_and(not n.wkend) weekday_only,
           sum(n.rate) filter (where n.night between p_from and p_to and n.rate > 0)
             / nullif(sum(t.med) filter (where n.night between p_from and p_to and n.rate > 0), 0) price_ratio
      from nights n
      left join typ t on t.room_type_id = n.room_type_id and t.mo = date_trunc('month', n.night) and t.wkend = n.wkend
     group by 1
  ),
  party as (   -- guests per room = the busiest night of that room; party = all rooms
    select id, sum(a)::int adults, sum(c)::int kids from (
      select id, room_id, max(adults) a, max(children) c from nights group by 1, 2) q group by 1
  ),
  guest as materialized (   -- the same guest across stays: phone, else a real email (not an OTA relay), else Cloudbeds guest id
    select reservation_id id,
           coalesce(max(nullif(right(regexp_replace(coalesce(phone, ''), '\D', '', 'g'), 10), ''))
                      filter (where is_main and length(regexp_replace(coalesce(phone, ''), '\D', '', 'g')) >= 7),
                    max(lower(btrim(email))) filter (where is_main and email ~ '@'
                      and email !~* '@(guest\.booking\.com|agoda-messaging\.com|messaging\.agoda\.com|guest\.trip\.com|guest\.airbnb\.com|m\.expediapartnercentral\.com|virginbeachresort\.com|staff\.local)$'),
                    max(guest_id) filter (where is_main), max(guest_id)) gid,
           coalesce(max(name) filter (where is_main), max(name)) nm
      from cb_guest_contacts group by 1
  ),
  gkey as (   -- ignore keys shared by many bookings (the front desk's own phone / email)
    select gid from guest where gid is not null group by 1 having count(*) <= 12
  ),
  firsts as materialized (   -- each guest's first live stay
    select g.gid, min(res.check_in) first_in
      from guest g join res on res.id = g.id and res.live
     where g.gid in (select gid from gkey) group by 1
  ),
  val as materialized (select id, sum(rate) val from nights group by 1),
  vr0 as materialized (
    select res.id, res.source, res.chan, res.check_in, res.check_out, res.made,
           greatest(res.check_in - res.made, 0) lead, res.check_out - res.check_in los,
           p.revenue, p.room_nights, coalesce(sh.rooms, 1) rooms, coalesce(pa.adults, 0) adults, coalesce(pa.kids, 0) kids,
           sh.weekday_only, sh.price_ratio, g.gid, g.nm,
           res.source ~* '(returnee|repeat|returning)' or coalesce(res.check_in > fs.first_in, false) regular
      from per_res p join res on res.id = p.id
      left join shape sh on sh.id = p.id left join party pa on pa.id = p.id left join guest g on g.id = p.id
      left join firsts fs on fs.gid = g.gid
     where p.room_nights > 0
  ),
  vr as materialized (
    select v.*,
           case
             when v.chan = 'House use' then null
             when v.source ~* '(corporate|wedding|event|expo|fair)' or v.rooms >= 3 or coalesce(v.nm, '') ~* c_company
               then 'Groups, corporate & events'
             when v.kids > 0 then 'Families'
             when v.adults >= 3 then 'Barkada (friends)'
             when v.adults = 2 then 'Couples'
             else 'Solo travellers'
           end persona,
           v.revenue / v.room_nights per_night
      from vr0 v
  ),
  cut as (select percentile_cont(0.8) within group (order by per_night) p80 from vr where persona is not null and per_night > 0),
  vf as materialized (
    select vr.*,
           vr.per_night >= (select p80 from cut) big,
           coalesce(vr.price_ratio <= 0.85, false) deal,
           vr.lead <= 3 lastmin,
           coalesce(vr.weekday_only, false) weekday,
           vr.los >= 3 longstay
      from vr where vr.persona is not null
  ),
  vtot as (select sum(revenue) rev, count(*) n from vf),
  -- channels: every live reservation with nights in range (house use included, shown last)
  vch as (
    select v.chan, round(sum(v.revenue), 2) revenue, sum(v.room_nights)::int room_nights, count(*)::int bookings,
           round(avg(v.lead), 0) avg_lead,
           round(sum(v.revenue) / nullif(sum(v.room_nights), 0), 0) per_night,
           (select jsonb_agg(jsonb_build_object('tag', t.source, 'revenue', round(t.rv, 2), 'bookings', t.n) order by t.rv desc)
              from (select v2.source, sum(v2.revenue) rv, count(*) n from vr v2 where v2.chan = v.chan group by 1) t) tags
      from vr v group by 1
  ),
  vcx as (
    select chan, count(*)::int n from res where status in ('canceled', 'cancelled', 'no_show') and check_in between p_from and p_to group by 1
  ),
  -- how bookings were MADE (reservations created in range), before vs since the cutover
  made as (
    select res.chan, res.made, res.live, coalesce(va.val, 0) val
      from res left join val va on va.id = res.id where res.made between p_from and p_to
  ),
  vsplit as (
    select chan,
           count(*) filter (where live and made < v_cut)::int before_n,
           round(coalesce(sum(val) filter (where live and made < v_cut), 0), 0) before_val,
           count(*) filter (where live and made >= v_cut)::int since_n,
           round(coalesce(sum(val) filter (where live and made >= v_cut), 0), 0) since_val,
           count(*) filter (where not live and made >= v_cut)::int since_cancelled
      from made group by 1
  ),
  vmon as (
    select to_char(made, 'YYYY-MM') mo, chan, count(*)::int n, round(sum(val), 0) val from made where live group by 1, 2
  ),
  vper as (
    select f.persona,
           count(*)::int bookings, round(sum(f.revenue), 2) revenue, sum(f.room_nights)::int room_nights,
           round(avg(f.adults + f.kids), 1) party, round(avg(f.lead), 0) avg_lead, round(avg(f.los), 1) avg_los,
           round(avg(f.rooms), 1) rooms,
           round(100.0 * avg(f.weekday::int), 0) weekday_pct, round(100.0 * avg(f.deal::int), 0) deal_pct,
           round(100.0 * avg(f.big::int), 0) big_pct, round(100.0 * avg(f.regular::int), 0) regular_pct,
           round(100.0 * avg(f.lastmin::int), 0) lastmin_pct,
           round(100.0 * avg((f.chan in ('New website · guest', 'Old website → Cloudbeds engine'))::int), 0) online_pct,
           round(100.0 * avg((f.chan = 'OTA')::int), 0) ota_pct,
           (select jsonb_agg(m order by m) from (select extract(month from f2.check_in)::int m from vf f2 where f2.persona = f.persona
               group by 1 order by count(*) desc limit 3) q) top_months
      from vf f group by 1
  ),
  vbeh as (
    select b.key, b.label, b.rule, count(f.id)::int bookings, round(coalesce(sum(f.revenue), 0), 2) revenue,
           (select jsonb_build_object('persona', q.persona, 'pct', q.pct) from (
              select f3.persona, round(100.0 * avg((case b.key when 'regular' then f3.regular when 'big' then f3.big when 'deal' then f3.deal
                     when 'lastmin' then f3.lastmin when 'weekday' then f3.weekday else f3.longstay end)::int), 0) pct
                from vf f3 group by 1 having count(*) >= 30 order by 2 desc limit 1) q) top_persona,
           round(avg(f.revenue), 0) per_booking
      from (values ('regular', 'Regulars', 'Stayed with us before (same phone or email) or tagged Returnee'),
                   ('big', 'Big spenders', 'Top 20% spend per room-night, meals and extras included'),
                   ('deal', 'Deal seekers', 'Paid ≤85% of the usual rate for that villa, month and day type'),
                   ('lastmin', 'Last-minute', 'Booked 3 days or less before arrival'),
                   ('weekday', 'Weekday-only', 'Every night Sunday–Thursday'),
                   ('long', 'Long stays', '3 nights or more')) b(key, label, rule)
      left join vf f on case b.key when 'regular' then f.regular when 'big' then f.big when 'deal' then f.deal
                   when 'lastmin' then f.lastmin when 'weekday' then f.weekday else f.longstay end
     group by 1, 2, 3
  )
  select jsonb_build_object(
    'total_revenue', round(coalesce((select rev from vtot), 0), 2),
    'bookings', coalesce((select n from vtot), 0),
    'big_spender_per_night', round((select p80 from cut)::numeric, 0),
    'channels', coalesce((select jsonb_agg(jsonb_build_object(
        'channel', c.chan, 'revenue', c.revenue, 'room_nights', c.room_nights, 'bookings', c.bookings,
        'per_night', c.per_night, 'avg_lead', c.avg_lead, 'cancelled', coalesce(x.n, 0),
        'cancel_rate', case when c.bookings + coalesce(x.n, 0) > 0 then round(100.0 * coalesce(x.n, 0) / (c.bookings + coalesce(x.n, 0)), 1) end,
        'tags', c.tags,
        'made_before', coalesce(s.before_n, 0), 'made_before_value', coalesce(s.before_val, 0),
        'made_since', coalesce(s.since_n, 0), 'made_since_value', coalesce(s.since_val, 0),
        'made_since_cancelled', coalesce(s.since_cancelled, 0)
      ) order by c.revenue desc) from vch c left join vcx x on x.chan = c.chan left join vsplit s on s.chan = c.chan), '[]'::jsonb),
    'made_by_month', coalesce((select jsonb_agg(jsonb_build_object('month', q.mo, 'channels', q.ch) order by q.mo)
        from (select mo, jsonb_object_agg(chan, jsonb_build_object('bookings', n, 'value', val)) ch from vmon group by mo) q), '[]'::jsonb),
    'personas', coalesce((select jsonb_agg(to_jsonb(p) || jsonb_build_object(
        'share', round(100.0 * p.revenue / nullif((select rev from vtot), 0), 1),
        'per_booking', round(p.revenue / nullif(p.bookings, 0), 0),
        'per_night', round(p.revenue / nullif(p.room_nights, 0), 0)) order by p.revenue desc) from vper p), '[]'::jsonb),
    'behaviours', coalesce((select jsonb_agg(to_jsonb(b) || jsonb_build_object(
        'share', round(100.0 * b.revenue / nullif((select rev from vtot), 0), 1),
        'booking_share', round(100.0 * b.bookings / nullif((select n from vtot), 0), 1))) from vbeh b), '[]'::jsonb)
  ) into v_villas;

  -- ======================================================= DAY TRIPPERS
  with dall as materialized (
    select b.id, b.check_in, b.stay_type, b.booking_origin, b.source,
           daytrip_booking_channel(b.booking_origin, b.source) chan,
           case when b.booking_origin = 'sheet' or b.source = 'sheet_import' then 'Reservations sheet'
                when b.source = 'walk_in' then 'Walk-in' when b.source = 'messenger' then 'Messenger'
                when b.source = 'phone' then 'Phone' when b.source = 'email' then 'Email'
                when b.source = 'website' then 'Website' else 'Other' end tag,
           coalesce(b.total_amount, 0) amt,
           coalesce(b.adults, 0) adults, coalesce(b.children_6_12, 0) + coalesce(b.children_0_5, 0) kids,
           coalesce(b.adults, 0) + coalesce(b.children_6_12, 0) + coalesce(b.children_0_5, 0) pax,
           coalesce(b.senior_count, 0) seniors, coalesce(b.pet_count, 0) pets, coalesce(b.lounge_cabanas, 0) lounge,
           case when b.booking_origin in ('site_guest', 'site_staff') then greatest(b.check_in - (b.created_at at time zone 'Asia/Manila')::date, 0) end lead,
           coalesce(b.discount_amount, 0) + coalesce(b.code_discount, 0) + coalesce(b.online_discount, 0) > 0
             or nullif(btrim(b.discount_code), '') is not null or b.stay_type = 'flash_sale'
             or (b.stay_type = 'day_trip' and b.total_amount < 0.9 * (
                   coalesce(b.adults, 0) * 1250 + coalesce(b.children_6_12, 0) * 825 + coalesce(b.pet_count, 0) * 750
                   + coalesce(b.dining_cabanas, 0) * 1500 + coalesce(b.lounge_cabanas, 0) * 2000 - coalesce(b.senior_count, 0) * 357)) deal,
           b.stay_type = 'corporate' or b.source in ('corporate', 'events') or b.occasion = 'team_building'
             or coalesce(b.guest_name, '') ~* c_company corp,
           coalesce(nullif(right(regexp_replace(coalesce(b.guest_phone, ''), '\D', '', 'g'), 10), ''),
                    nullif(lower(btrim(b.guest_email)), ''),
                    nullif(regexp_replace(lower(coalesce(b.guest_name, '')), '[^a-z]', '', 'g'), '')) idk
      from booking_requests b
     where b.stay_type <> 'overnight' and not coalesce(b.cb_owned, false) and b.status in ('confirmed', 'completed')
  ),
  dr as materialized (
    select d.*,
           case
             when d.corp or d.pax >= 20 then 'Corporate & big groups'
             when d.kids > 0 and d.pax >= 8 then 'Extended families (8+)'
             when d.kids > 0 then 'Families'
             when d.adults >= 3 then 'Barkada (friends)'
             when d.adults = 2 then 'Couples'
             else 'Solo / unspecified'
           end persona,
           length(coalesce(d.idk, '')) >= 5 and d.check_in > d.first_in regular,
           extract(isodow from d.check_in) <= 5 weekday,
           case when d.pax > 0 then d.amt / d.pax end per_guest
      from (select d0.*, min(d0.check_in) over (partition by d0.idk) first_in from dall d0) d   -- first visit, any year
     where d.check_in between p_from and p_to
  ),
  dband as (   -- spend per guest is only comparable between parties of a similar size
    select dr.id, case when dr.pax <= 2 then 1 when dr.pax <= 7 then 2 when dr.pax <= 19 then 3 else 4 end band,
           percent_rank() over (partition by case when dr.pax <= 2 then 1 when dr.pax <= 7 then 2 when dr.pax <= 19 then 3 else 4 end
                                order by dr.per_guest) pr
      from dr where dr.per_guest > 0
  ),
  df as materialized (
    select dr.*, coalesce(b.pr >= 0.8, false) big, coalesce(dr.lead <= 1, false) lastmin
      from dr left join dband b on b.id = dr.id
  ),
  dtot as (select sum(amt) rev, count(*) n, sum(pax) g from df),
  dch as (
    select f.chan, round(sum(f.amt), 2) revenue, count(*)::int bookings, sum(f.pax)::int guests,
           round(avg(f.lead), 0) avg_lead,
           count(*) filter (where f.check_in < v_cut)::int before_n, round(sum(f.amt) filter (where f.check_in < v_cut), 2) before_rev,
           count(*) filter (where f.check_in >= v_cut)::int since_n, round(sum(f.amt) filter (where f.check_in >= v_cut), 2) since_rev,
           (select jsonb_agg(jsonb_build_object('tag', t.tag, 'revenue', round(t.rv, 2), 'bookings', t.n) order by t.rv desc)
              from (select f2.tag, sum(f2.amt) rv, count(*) n from df f2 where f2.chan = f.chan group by 1) t) tags
      from df f group by 1
  ),
  dmon as (
    select to_char(check_in, 'YYYY-MM') mo, chan, count(*)::int n, round(sum(amt), 0) val from df group by 1, 2
  ),
  dper as (
    select f.persona, count(*)::int bookings, round(sum(f.amt), 2) revenue, sum(f.pax)::int guests,
           round(sum(f.amt) filter (where f.pax > 0) / nullif(sum(f.pax), 0), 0) per_guest,
           round(avg(f.pax) filter (where f.pax > 0), 1) party, round(avg(f.lead), 0) avg_lead,
           round(100.0 * avg(f.weekday::int), 0) weekday_pct, round(100.0 * avg(f.deal::int), 0) deal_pct,
           round(100.0 * avg(f.big::int), 0) big_pct, round(100.0 * avg(f.regular::int), 0) regular_pct,
           round(100.0 * avg((f.lounge > 0)::int), 0) lounge_pct, round(100.0 * avg((f.seniors > 0)::int), 0) senior_pct,
           round(100.0 * avg((f.pets > 0)::int), 0) pet_pct,
           round(100.0 * avg((f.chan = 'New website · guest')::int) filter (where f.check_in >= v_cut), 0) online_pct,
           (select jsonb_agg(m order by m) from (select extract(month from f2.check_in)::int m from df f2 where f2.persona = f.persona
               group by 1 order by count(*) desc limit 3) q) top_months
      from df f group by 1
  ),
  dbeh as (
    select b.key, b.label, b.rule, count(f.id)::int bookings, round(coalesce(sum(f.amt), 0), 2) revenue,
           round(avg(f.amt), 0) per_booking,
           (select jsonb_build_object('persona', q.persona, 'pct', q.pct) from (
              select f3.persona, round(100.0 * avg((case b.key when 'regular' then f3.regular when 'big' then f3.big when 'deal' then f3.deal
                     when 'lounge' then f3.lounge > 0 when 'senior' then f3.seniors > 0 when 'pet' then f3.pets > 0 else f3.weekday end)::int), 0) pct
                from df f3 group by 1 having count(*) >= 30 order by 2 desc limit 1) q) top_persona
      from (values ('regular', 'Regulars', 'Visited before (same phone, email or name)'),
                   ('big', 'Big spenders', 'Top 20% spend per guest among parties of a similar size'),
                   ('deal', 'Deal seekers', 'Discount, promo code or flash sale, or paid under 90% of list'),
                   ('lounge', 'Lounge cabana takers', 'Booked at least one lounge cabana'),
                   ('senior', 'With seniors / PWD', 'At least one senior or PWD discount'),
                   ('pet', 'With pets', 'Brought a pet'),
                   ('weekday', 'Weekday visitors', 'Visit Monday–Friday')) b(key, label, rule)
      left join df f on case b.key when 'regular' then f.regular when 'big' then f.big when 'deal' then f.deal
                   when 'lounge' then f.lounge > 0 when 'senior' then f.seniors > 0 when 'pet' then f.pets > 0 else f.weekday end
     group by 1, 2, 3
  )
  select jsonb_build_object(
    'total_revenue', round(coalesce((select rev from dtot), 0), 2),
    'bookings', coalesce((select n from dtot), 0),
    'guests', coalesce((select g from dtot), 0),
    'channels', coalesce((select jsonb_agg(jsonb_build_object(
        'channel', c.chan, 'revenue', c.revenue, 'bookings', c.bookings, 'guests', c.guests, 'avg_lead', c.avg_lead,
        'per_guest', round(c.revenue / nullif(c.guests, 0), 0),
        'before_bookings', c.before_n, 'before_revenue', coalesce(c.before_rev, 0),
        'since_bookings', c.since_n, 'since_revenue', coalesce(c.since_rev, 0),
        'tags', c.tags) order by c.revenue desc) from dch c), '[]'::jsonb),
    'by_month', coalesce((select jsonb_agg(jsonb_build_object('month', q.mo, 'channels', q.ch) order by q.mo)
        from (select mo, jsonb_object_agg(chan, jsonb_build_object('bookings', n, 'value', val)) ch from dmon group by mo) q), '[]'::jsonb),
    'personas', coalesce((select jsonb_agg(to_jsonb(p) || jsonb_build_object(
        'share', round(100.0 * p.revenue / nullif((select rev from dtot), 0), 1),
        'per_booking', round(p.revenue / nullif(p.bookings, 0), 0)) order by p.revenue desc) from dper p), '[]'::jsonb),
    'behaviours', coalesce((select jsonb_agg(to_jsonb(b) || jsonb_build_object(
        'share', round(100.0 * b.revenue / nullif((select rev from dtot), 0), 1),
        'booking_share', round(100.0 * b.bookings / nullif((select n from dtot), 0), 1))) from dbeh b), '[]'::jsonb)
  ) into v_days;

  return jsonb_build_object('range', jsonb_build_object('from', p_from, 'to', p_to), 'cutover', v_cut,
                            'audited_through', v_audit, 'villas', v_villas, 'daytrips', v_days);
end $function$;

revoke all on function public.exec_customer_mix(date, date) from public, anon;
grant execute on function public.exec_customer_mix(date, date) to authenticated, service_role;

-- market_segments() as in v96, plus "mix" = exec_customer_mix(p_from, p_to)
create or replace function public.market_segments(p_from date, p_to date)
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $function$
declare
  v_audit date;
  v_has_pending boolean;
  v_today date := (now() at time zone 'Asia/Manila')::date;
  v jsonb;
begin
  if coalesce(auth.role(), '') not in ('authenticated', 'service_role') then raise exception 'Staff only'; end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 400 then raise exception 'Pick a range of up to 400 days'; end if;
  select max(t.service_date) into v_audit from cb_transactions t where t.code = '1000';
  select exists (select 1 from cb_pending_transactions) into v_has_pending;

  with res as materialized (
    select r.id, r.status, coalesce(nullif(btrim(r.source), ''), 'Unknown') source,
           market_segment_group(r.source) seg, r.check_in, r.check_out, r.created_at
      from cb_reservations r where not coalesce(r.deleted, false)
  ),
  -- booked room nights in range (same rules as cb_manager_nights)
  rn as (
    select n.reservation_id id, n.night, count(*)::int rooms, sum(coalesce(n.rate, 0)) rate,
           sum(coalesce(n.adults, 0) + coalesce(n.children, 0))::int pax
      from cb_room_nights n join res on res.id = n.reservation_id
     where n.night between p_from and p_to
       and res.status in ('confirmed', 'not_confirmed', 'checked_in', 'checked_out')
       and coalesce(n.room_status, '') <> 'cancelled'
     group by 1, 2
  ),
  tx as (   -- audited folio, by reservation and night
    select t.reservation_id id, t.service_date night,
           sum(t.amount) filter (where t.code ~ '^1[012]00[AV]?$') room,
           sum(t.amount) filter (where t.code ~ '^[2345]000[AV]?$') other
      from cb_transactions t
     where t.reservation_id is not null and t.routed_from is null
       and t.service_date between p_from and least(p_to, coalesce(v_audit, p_from - 1))
     group by 1, 2
  ),
  pend as (  -- Cloudbeds' forecast for nights not yet audited
    select t.reservation_id id, t.service_date night,
           sum(t.amount) filter (where t.code ~ '^1[012]00[AV]?$') room,
           sum(t.amount) filter (where t.code ~ '^[2345]000[AV]?$') other
      from cb_pending_transactions t
     where t.reservation_id is not null and t.routed_from is null
       and t.service_date between greatest(p_from, coalesce(v_audit, p_from - 1) + 1) and p_to
     group by 1, 2
  ),
  rev as materialized (
    select coalesce(tx.id, rn.id) id, coalesce(tx.night, rn.night) night,
           coalesce(tx.room, 0) room, coalesce(tx.other, 0) other, coalesce(rn.rooms, 0) rooms, coalesce(rn.pax, 0) pax
      from tx full join rn on rn.id = tx.id and rn.night = tx.night
     where coalesce(tx.night, rn.night) <= coalesce(v_audit, p_from - 1)
    union all
    select coalesce(pe.id, rn.id), coalesce(rn.night, pe.night),
           case when v_has_pending then coalesce(pe.room, 0) else coalesce(rn.rate, 0) end,
           coalesce(pe.other, 0), coalesce(rn.rooms, 0), coalesce(rn.pax, 0)
      from rn full join pend pe on pe.id = rn.id and pe.night = rn.night
     where coalesce(rn.night, pe.night) > coalesce(v_audit, p_from - 1)
  ),
  per_res as (
    select res.id, res.seg, res.source, res.check_in, res.check_out, res.created_at,
           a.room_rev, a.other_rev, a.room_nights, a.guest_nights,
           res.check_in between p_from and p_to as arrives
      from (select id, sum(room) room_rev, sum(other) other_rev, sum(rooms) room_nights, sum(pax) guest_nights
              from rev group by id) a
      join res on res.id = a.id
  ),
  cx as (   -- cancellations by arrival date in range
    select res.seg, res.source, count(*)::int n from res
     where res.status in ('canceled', 'cancelled', 'no_show') and res.check_in between p_from and p_to
     group by 1, 2
  ),
  src as (
    select p.seg, p.source,
           round(sum(p.room_rev), 2) room_rev, round(sum(p.other_rev), 2) other_rev,
           sum(p.room_nights)::int room_nights, sum(p.guest_nights)::int guest_nights,
           count(*) filter (where p.room_nights > 0)::int bookings,
           count(*) filter (where p.arrives and p.room_nights > 0)::int arrivals,
           round(avg(p.check_out - p.check_in) filter (where p.arrives and p.room_nights > 0), 1) avg_los,
           round(avg(greatest(p.check_in - (p.created_at at time zone 'Asia/Manila')::date, 0)) filter (where p.arrives and p.room_nights > 0 and p.created_at is not null), 0) avg_lead
      from per_res p group by 1, 2
  ),
  src2 as (
    select coalesce(s.seg, c.seg) seg, coalesce(s.source, c.source) source,
           coalesce(s.room_rev, 0) room_rev, coalesce(s.other_rev, 0) other_rev,
           coalesce(s.room_nights, 0) room_nights, coalesce(s.guest_nights, 0) guest_nights,
           coalesce(s.bookings, 0) bookings, coalesce(s.arrivals, 0) arrivals,
           s.avg_los, s.avg_lead, coalesce(c.n, 0) cancelled
      from src s full join cx c on c.seg = s.seg and c.source = s.source
  ),
  seg as (
    select s.seg,
           sum(s.room_rev) room_rev, sum(s.other_rev) other_rev, sum(s.room_nights)::int room_nights,
           sum(s.guest_nights)::int guest_nights, sum(s.bookings)::int bookings, sum(s.arrivals)::int arrivals,
           sum(s.cancelled)::int cancelled,
           round(sum(s.avg_los * s.arrivals) / nullif(sum(s.arrivals) filter (where s.avg_los is not null), 0), 1) avg_los,
           round(sum(s.avg_lead * s.arrivals) / nullif(sum(s.arrivals) filter (where s.avg_lead is not null), 0), 0) avg_lead,
           jsonb_agg(jsonb_build_object(
             'source', s.source, 'room_rev', s.room_rev, 'other_rev', s.other_rev, 'revenue', s.room_rev + s.other_rev,
             'room_nights', s.room_nights, 'bookings', s.bookings, 'cancelled', s.cancelled,
             'adr', case when s.room_nights > 0 then round(s.room_rev / s.room_nights, 0) end,
             'avg_los', s.avg_los, 'avg_lead', s.avg_lead
           ) order by s.room_rev + s.other_rev desc, s.room_nights desc) sources
      from src2 s group by 1
  ),
  tot as (select sum(room_rev + other_rev) rev, sum(room_nights) rn from seg),
  mon as (
    select to_char(r2.night, 'YYYY-MM') mo, res.seg, sum(r2.room + r2.other) revenue, sum(r2.rooms) room_nights
      from rev r2 join res on res.id = r2.id
     group by 1, 2
  ),
  dt as materialized (
    select b.stay_type, b.stay_type_label, b.booking_origin, b.source, b.total_amount,
           coalesce(b.adults, 0) + coalesce(b.children_6_12, 0) + coalesce(b.children_0_5, 0) pax,
           b.check_in, b.created_at,
           case
             when b.stay_type = 'day_trip' then 'Full-day trip'
             when b.stay_type = 'half_day' then 'Half-day trip'
             when b.stay_type = 'flash_sale' then 'Flash sale'
             when b.stay_type like 'all_inclusive%' then 'All-inclusive packages'
             when b.stay_type = 'corporate' then 'Corporate day trip'
             else 'Other / add-ons'
           end typ,
           case
             when b.booking_origin = 'site_guest' then 'Website (direct)'
             when b.booking_origin = 'sheet' or b.source = 'sheet_import' then 'Old reservations sheet'
             when b.source = 'walk_in' then 'Walk-in'
             when b.source in ('messenger', 'phone', 'email') then 'Reservations office'
             when b.source = 'website' then 'Website (direct)'
             else 'Other'
           end chan
      from booking_requests b
     where b.stay_type <> 'overnight' and not coalesce(b.cb_owned, false)
       and b.status in ('confirmed', 'completed')
       and b.check_in between p_from and p_to
  )
  select jsonb_build_object(
    'range', jsonb_build_object('from', p_from, 'to', p_to),
    'today', v_today,
    'audited_through', v_audit,
    'generated_at', now(),
    'casitas', jsonb_build_object(
      'total_revenue', round(coalesce((select rev from tot), 0), 2),
      'total_room_nights', coalesce((select rn from tot), 0),
      'segments', coalesce((select jsonb_agg(jsonb_build_object(
          'segment', s.seg,
          'revenue', round(s.room_rev + s.other_rev, 2), 'room_rev', round(s.room_rev, 2), 'other_rev', round(s.other_rev, 2),
          'share', case when (select rev from tot) > 0 then round((s.room_rev + s.other_rev) / (select rev from tot) * 100, 1) else 0 end,
          'room_nights', s.room_nights,
          'night_share', case when (select rn from tot) > 0 then round(s.room_nights::numeric / (select rn from tot) * 100, 1) else 0 end,
          'bookings', s.bookings, 'arrivals', s.arrivals, 'cancelled', s.cancelled,
          'cancel_rate', case when s.arrivals + s.cancelled > 0 then round(s.cancelled::numeric / (s.arrivals + s.cancelled) * 100, 1) end,
          'adr', case when s.room_nights > 0 then round(s.room_rev / s.room_nights, 0) end,
          'rev_per_night', case when s.room_nights > 0 then round((s.room_rev + s.other_rev) / s.room_nights, 0) end,
          'party', case when s.room_nights > 0 then round(s.guest_nights::numeric / s.room_nights, 1) end,
          'avg_los', s.avg_los, 'avg_lead', s.avg_lead,
          'sources', s.sources
        ) order by s.room_rev + s.other_rev desc, s.room_nights desc) from seg s), '[]'::jsonb)
    ),
    'months', coalesce((select jsonb_agg(jsonb_build_object('month', x.mo, 'segments', x.segs) order by x.mo)
                          from (select mo, jsonb_object_agg(seg, jsonb_build_object('revenue', round(revenue, 2), 'room_nights', room_nights)) segs
                                  from mon group by mo) x), '[]'::jsonb),
    'daytrips', jsonb_build_object(
      'total_revenue', round(coalesce((select sum(total_amount) from dt), 0), 2),
      'bookings', (select count(*) from dt),
      'guests', coalesce((select sum(pax) from dt), 0),
      'by_type', coalesce((select jsonb_agg(jsonb_build_object('segment', typ, 'revenue', round(rv, 2), 'bookings', n, 'guests', g,
                                   'per_guest', case when g > 0 then round(rv / g, 0) end) order by rv desc nulls last)
                             from (select typ, sum(total_amount) rv, count(*) n, sum(pax) g from dt group by typ) q), '[]'::jsonb),
      'by_channel', coalesce((select jsonb_agg(jsonb_build_object('segment', chan, 'revenue', round(rv, 2), 'bookings', n, 'guests', g,
                                   'avg_lead', lead) order by rv desc nulls last)
                             from (select chan, sum(total_amount) rv, count(*) n, sum(pax) g,
                                          round(avg(greatest(check_in - (created_at at time zone 'Asia/Manila')::date, 0)) filter (where chan <> 'Old reservations sheet'), 0) lead
                                     from dt group by chan) q), '[]'::jsonb)
    )
  ) into v;
  -- v98: booking sources + inferred customer segments (villas vs day trippers)
  v := v || jsonb_build_object('mix', exec_customer_mix(p_from, p_to));
  return v;
end $function$;

revoke all on function public.market_segments(date, date) from public, anon;
grant execute on function public.market_segments(date, date) to authenticated, service_role;
