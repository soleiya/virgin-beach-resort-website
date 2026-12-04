-- ============================================================================
-- booking-v99 — one-off: approve the Jan–Feb 2027 booking requests (inquiries)
--               as bookings at the pre-increase (2026) rate
--
-- 4 Dec 2026. The 2027 weekend / holiday closures (Accommodation Blocked +
-- "CLOSED OUT DATES" / "ROMMEL MARASIGAN" room blocks) for 1 Jan–28 Feb 2027
-- were released in Cloudbeds first, so these stays can be booked.
--
-- For each request below:
--   * the casita is assigned (booking_villas) and the request becomes a
--     booking awaiting payment (status pending). Status inquiry → pending sends
--     INQUIRY_UPDATE, which send-booking-email ignores, so no email goes out here;
--   * the price is re-quoted at today's (2027 Cloudbeds) rates, and the gap to
--     the request's estimate (2026 rates) is a staff discount "Pre-increase rate
--     honoured", so the guest pays what they were quoted. Where the 2027 price
--     is lower (VBR-27577) the guest pays the lower price and there's no discount;
--   * pay_deadline_from = now() and a staff payment deadline of Mon 7 Dec 2026,
--     11:59 PM (hold_mode 'until'), so nothing auto-cancels before then;
--   * the cloudbeds-sync cron pushes each one to Cloudbeds (room nights at the
--     Cloudbeds rate + folio lines + the discount as an adjustment).
-- VBR-27591 (Maria Frost) is left as a request: the only Deluxe Double Queen is
-- taken 15–17 Jan.
-- The guest emails (approval + Pay now) were sent after the Cloudbeds push
-- (so they carry the final VBR-<Cloudbeds id> reference) with
-- staff_resend_payment_link(id, <custom opening message>): a "pre-increase rate
-- honoured" message, or for VBR-27577 (now VBR-7168231057393) one saying the
-- 2027 price came out lower. Applied and sent 4 Dec 2026, 4:52 PM Manila.
-- ============================================================================

do $$
declare
  r record;
  b booking_requests%rowtype;
  q jsonb;
  v_live numeric;
  v_disc numeric;
  v_total numeric;
  n int := 0;
begin
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  perform set_config('vbr.actor', 'Staff (via Claude)', true);

  for r in
    select * from (values
      ('VBR-27577', '9e27019c-842b-4586-8af8-071be59ac5fd'::uuid),  -- B.Casita 6
      ('VBR-27380', 'ee0b668b-0518-4208-b1d0-bcc827514208'::uuid),  -- Casita 15 (Deluxe King)
      ('VBR-27693', '129ec8ea-8836-43a6-801b-84e2e834f800'::uuid),  -- Casita 12 (Sunrise)
      ('VBR-27616', '420fddbe-ac05-4c76-a748-5bcbf170b928'::uuid),  -- B.Casita 4 (Bamboo King)
      ('VBR-27664', '420fddbe-ac05-4c76-a748-5bcbf170b928'::uuid),  -- B.Casita 4 (Bamboo King)
      ('VBR-27666', '129ec8ea-8836-43a6-801b-84e2e834f800'::uuid),  -- Casita 12 (Sunrise)
      ('VBR-27667', '8841ed63-87a5-4f76-8afd-72821aca1dcf'::uuid),  -- Casita 11 (Sunrise)
      ('VBR-27574', '9e27019c-842b-4586-8af8-071be59ac5fd'::uuid)   -- B.Casita 6
    ) x(code, villa_id)
  loop
    select * into b from booking_requests where order_code = r.code for update;
    if not found then raise exception '% not found', r.code; end if;
    if b.status::text <> 'inquiry' then raise exception '% is % — not a request any more', r.code, b.status; end if;
    if exists (select 1 from booking_villas bv where bv.villa_id = r.villa_id and bv.active
                 and bv.check_in < b.check_out and bv.check_out > b.check_in) then
      raise exception '% — the casita is no longer free for those nights', r.code;
    end if;

    q := quote_overnight(b.check_in, b.check_out, array[r.villa_id], b.adults, b.senior_count, b.children_6_12, b.children_0_5,
                         b.pet_count, coalesce(b.add_ons, '[]'::jsonb), false, null, current_date);
    if not coalesce((q->>'ok')::boolean, false) then raise exception '% — quote failed: %', r.code, q->>'error'; end if;

    v_live  := (q->>'total')::numeric;
    v_disc  := greatest(round(v_live - b.total_amount, 2), 0);
    v_total := v_live - v_disc;

    insert into booking_villas (booking_id, villa_id, check_in, check_out)
    values (b.id, r.villa_id, b.check_in, b.check_out);

    update booking_requests set
      status = 'pending',
      room_slug = (select string_agg(distinct v->>'room_type', ',') from jsonb_array_elements(q->'villas') v),
      room_name = (select string_agg(v->>'unit_label', ', ') from jsonb_array_elements(q->'villas') v),
      extra_beds = coalesce((q->>'extra_beds')::int, 0),
      room_total = (q->>'room_total')::numeric, meal_total = (q->>'meal_total')::numeric,
      extra_bed_total = (q->>'extra_bed_total')::numeric, pet_total = (q->>'pet_total')::numeric,
      subtotal_people = (q->>'meal_total')::numeric, senior_discount = (q->>'senior_discount')::numeric,
      add_on_total = (q->>'add_on_total')::numeric, online_discount = 0,
      discount_type   = case when v_disc > 0 then 'amount' end,
      discount_value  = case when v_disc > 0 then v_disc end,
      discount_amount = v_disc,
      discount_reason = case when v_disc > 0 then 'Pre-increase rate honoured' end,
      total_amount = v_total,
      pay_deadline_from = now(),
      -- payment deadline chosen for these approvals: Mon Dec 7 2026, 11:59 PM Manila
      hold_mode = 'until', hold_until = timestamptz '2026-12-07 23:59:00+08', hold_set_at = now(),
      hold_set_by = 'reservations', hold_note = 'Approved 2027 request at the pre-increase rate — pay by Dec 7',
      staff_notes = concat_ws(E'\n', nullif(staff_notes, ''),
        '[Dec 4 2026: request approved and booked at the pre-increase (2026) rate. 2027 rate ' ||
        to_char(v_live, 'FM999,999,990.00') || ', pre-increase discount ' || to_char(v_disc, 'FM999,999,990.00') ||
        ', total ' || to_char(v_total, 'FM999,999,990.00') || '. Sent to Cloudbeds by the website.]')
    where id = b.id;
    n := n + 1;
    raise notice '% → % · 2027 % · discount % · total % (request estimate %)', r.code,
      (select string_agg(v->>'unit_label', ', ') from jsonb_array_elements(q->'villas') v), v_live, v_disc, v_total, b.total_amount;
  end loop;
  raise notice 'v99: % requests converted', n;
end $$;

-- check
select order_code, status, room_name, check_in, check_out, total_amount, discount_amount, cb_push_state,
       booking_auto_cancel_info(id) ->> 'at' as auto_cancel_at
  from booking_requests
 where order_code in ('VBR-27577','VBR-27380','VBR-27693','VBR-27616','VBR-27664','VBR-27666','VBR-27667','VBR-27574')
 order by check_in;
