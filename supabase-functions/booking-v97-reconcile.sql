-- =============================================================================
-- booking-v97: line /exec and the staff Accounting tab up with Cloudbeds,
-- StoreHub and the day-trip sheet (audit of Dec 3, 2026).
--
-- 1. exec_fnb(year): each month also returns room_net, the part of StoreHub
--    net sales charged to a room. Since Jul 2026 those charges are posted to
--    the guest's Cloudbeds folio (ITEM_POS), so they are already in the
--    casita "other revenue". /exec now adds only net - room_net as F&B, so
--    nothing is counted twice and casitas still equal Cloudbeds' Manager's
--    Report.
--
-- 2. cb_folio_totals(rids): per Cloudbeds reservation, what Cloudbeds posted:
--    charges incl. taxes (every code except 9xxx payments), payments, and the
--    room / other / tax split. The Accounting tab uses it for bookings that
--    live in Cloudbeds, instead of the stored reservation total (stale for 12
--    Jan-Feb stays) or the website quote (misses on-site extras), and for
--    "collected" (Cloudbeds-owned stays never had amount_paid filled in).
--
-- 3. acct_reconcile(from, to): the /exec figures for any period, so the
--    Accounting tab can show them next to its own: casitas net of taxes by
--    night (Cloudbeds Manager's Report definitions), day trips, F&B outlets
--    (excl. charged to rooms), plus when each source last synced.
--
-- Read-only functions; staff (authenticated) and service_role only.
-- =============================================================================

create or replace function public.exec_fnb(p_year integer)
returns jsonb
language sql stable security definer
set search_path to 'public'
as $function$
  select jsonb_build_object(
    'synced_at', (select max(synced_at) from sh_transactions),
    'last_business_date', (select max(business_date) from sh_transactions),
    'first_date', (select min(business_date) from sh_transactions),
    'months', coalesce((select jsonb_agg(jsonb_build_object('year', y, 'month', m, 'net', net, 'gross', gross,
                 'service_charge', sc, 'charge_to_room', ctr, 'room_net', room_net, 'sales', n) order by y, m) from (
        select y, m,
               round(sum(sg * (total - tax - service_charge)), 2) net,
               round(sum(sg * total), 2) gross,
               round(sum(sg * service_charge), 2) sc,
               round(sum(sg * ctr), 2) ctr,
               round(sum(sg * (total - tax - service_charge) * case when total > 0 then least(1, greatest(0, ctr / total)) else 0 end), 2) room_net,
               sum(txn_count) filter (where sg = 1) n
          from (select extract(year from x.business_date)::int y, extract(month from x.business_date)::int m,
                       public.sh_sign(x) sg, x.total, x.tax, x.service_charge, x.txn_count,
                       (select coalesce(sum((pm->>'amount')::numeric), 0) from jsonb_array_elements(x.payments) pm
                         where pm->>'paymentMethod' ilike '%room%') ctr
                  from public.sh_rows(make_date(p_year - 3, 1, 1), make_date(p_year, 12, 31)) x) r
         group by 1, 2) q), '[]'))
$function$;

create or replace function public.cb_folio_totals(p_rids text[])
returns table(rid text, charges numeric, paid numeric, room numeric, other numeric, tax numeric)
language sql stable security definer
set search_path to 'public'
as $function$
  select t.reservation_id,
         round(coalesce(sum(t.amount) filter (where t.code !~ '^9'), 0), 2),
         round(coalesce(-sum(t.amount) filter (where t.code ~ '^9'), 0), 2),
         round(coalesce(sum(t.amount) filter (where t.code ~ '^1[012]00[AV]?$'), 0), 2),
         round(coalesce(sum(t.amount) filter (where t.code ~ '^[2345]000[AV]?$'), 0), 2),
         round(coalesce(sum(t.amount) filter (where t.code ~ '^8'), 0), 2)
    from cb_transactions t
   where t.routed_from is null and t.reservation_id = any(p_rids)
     and coalesce(auth.role(), '') in ('authenticated', 'service_role')
   group by 1
$function$;

create or replace function public.acct_reconcile(p_from date, p_to date)
returns jsonb
language plpgsql stable security definer
set search_path to 'public'
as $function$
declare v jsonb;
begin
  if coalesce(auth.role(), '') not in ('authenticated', 'service_role') then raise exception 'Staff only'; end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 400 then raise exception 'Pick a range of up to 400 days'; end if;
  with cb as (
    select coalesce(sum(room_revenue), 0) room, coalesce(sum(other_revenue), 0) other, coalesce(sum(rooms_sold), 0) sold,
           bool_or(forecast) has_forecast
      from cb_manager_nights(p_from, p_to)
  ), dt as (
    select coalesce(sum(total_amount), 0) total, count(*) n
      from booking_requests
     where stay_type <> 'overnight' and not coalesce(cb_owned, false)
       and status in ('confirmed', 'completed') and check_in between p_from and p_to
  ), fnb as (
    select coalesce(sum(sg * (total - tax - service_charge)), 0) net,
           coalesce(sum(sg * (total - tax - service_charge) * case when total > 0 then least(1, greatest(0, ctr / total)) else 0 end), 0) room_net
      from (select public.sh_sign(x) sg, x.total, x.tax, x.service_charge,
                   (select coalesce(sum((pm->>'amount')::numeric), 0) from jsonb_array_elements(x.payments) pm
                     where pm->>'paymentMethod' ilike '%room%') ctr
              from public.sh_rows(p_from, p_to) x) r
  )
  select jsonb_build_object(
    'from', p_from, 'to', p_to,
    'casita_room', round(cb.room, 2), 'casita_other', round(cb.other, 2), 'room_nights', cb.sold,
    'casita_forecast', coalesce(cb.has_forecast, false),
    'daytrip', round(dt.total, 2), 'daytrip_bookings', dt.n,
    'fnb_net', round(fnb.net, 2), 'fnb_room_net', round(fnb.room_net, 2),
    'fnb_outlets', round(fnb.net - fnb.room_net, 2),
    'total', round(cb.room + cb.other + dt.total + fnb.net - fnb.room_net, 2),
    'audited_through', (select max(service_date) from cb_transactions where code = '1000'),
    'cloudbeds_synced_at', (select max(synced_at) from cb_transactions),
    'storehub_synced_at', (select max(synced_at) from sh_transactions),
    'storehub_last_day', (select max(business_date) from sh_transactions)
  ) into v
  from cb, dt, fnb;
  return v;
end $function$;

revoke all on function public.cb_folio_totals(text[]) from public, anon;
revoke all on function public.acct_reconcile(date, date) from public, anon;
grant execute on function public.cb_folio_totals(text[]) to authenticated, service_role;
grant execute on function public.acct_reconcile(date, date) to authenticated, service_role;
