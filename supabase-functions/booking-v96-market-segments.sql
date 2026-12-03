-- =============================================================================
-- booking-v96: market segment breakdown (staff Executive view + /exec briefing)
--
-- market_segment_group(source)  — maps a Cloudbeds reservation source to one of
--   ten market segments (Website direct, OTAs, Reservations office, Walk-in,
--   Corporate, Weddings & events, Travel expos, Returning guests,
--   Partners & referrals, House use). Unknown sources fall into "Other".
--
-- market_segments(p_from, p_to) → jsonb
--   casitas  : per segment (and per source inside it) for the nights in range —
--              room revenue + other folio revenue (meals, extras), room nights,
--              bookings, ADR, average stay, booking lead time, party size,
--              cancellations (by arrival date) and share of revenue.
--              Revenue follows cb_manager_nights(): audited nights use the
--              Cloudbeds folio (cb_transactions); nights after the last night
--              audit use Cloudbeds' pending room charges (or the room rate when
--              there are none), so the segment totals add up to the Executive
--              casita figures.
--   months   : revenue + room nights per segment per month (stacked chart).
--   daytrips : day-trip bookings (confirmed / completed, website + staff + sheet
--              import; Cloudbeds-owned rows excluded, like exec_briefing) by
--              package type and by booking channel.
-- Staff (authenticated) and service_role only; read-only, safe for view-only staff.
-- =============================================================================

create or replace function public.market_segment_group(p_source text)
returns text language sql immutable as $function$
  select case
    when p_source is null or btrim(p_source) = ''                         then 'Other'
    when p_source ~* '(employee|partners''? ?stay|complimentary|house use)' then 'House use'
    when p_source ~* '(website|booking engine)'                            then 'Website (direct)'
    when p_source ~* '(booking\.com|agoda|expedia|airbnb|traveloka|trip\.com|klook|hotels\.com|\mota\M)' then 'OTAs'
    when p_source ~* '(email|phone|messenger|facebook|instagram|viber|reservation)' then 'Reservations office'
    when p_source ~* 'walk'                                                then 'Walk-in'
    when p_source ~* 'corporate'                                           then 'Corporate'
    when p_source ~* '(wedding|event)'                                     then 'Weddings & events'
    when p_source ~* '(expo|fair)'                                         then 'Travel expos'
    when p_source ~* '(returnee|repeat|returning)'                         then 'Returning guests'
    when p_source ~* '(referral|partner|agent|agency)'                     then 'Partners & referrals'
    else 'Other'
  end
$function$;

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
  return v;
end $function$;

revoke all on function public.market_segments(date, date) from public, anon;
grant execute on function public.market_segments(date, date) to authenticated, service_role;
