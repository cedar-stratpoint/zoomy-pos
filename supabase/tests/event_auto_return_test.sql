-- Scenario test for event_auto_return_2026-12-15.sql. Runs in a transaction and
-- ROLLS BACK: leaves no data. The result comes back as the error message
-- 'TESTRESULT {...}' (raise exception is how a DO block returns values here).
-- Expected: t01 A 0, t02 A short -1 kept, t03 B 3 (kept), t04 C 2 (running),
-- t05 D 0 (closed), t06 2 automatic returns logged, t07 second run 0 units,
-- t08 B 0 after the switch is turned off, t09 summary lists A and D.
begin;
do $$
declare
  p text; p2 text;
  ea uuid; eb uuid; ec uuid; ed uuid; la text; lb text; lc text; ld text;
  today date := (now() at time zone 'Asia/Manila')::date;
  r1 jsonb; r2 jsonb; r3 jsonb;
  out jsonb := '{}'::jsonb;
  at_ text;
begin
  select product_id into p from pos_products order by product_id limit 1;
  select product_id into p2 from pos_products order by product_id offset 1 limit 1;

  ea := upsert_pos_event(jsonb_build_object('name','TEST ended','starts_on',today-2,'ends_on',today-1));
  eb := upsert_pos_event(jsonb_build_object('name','TEST ended kept','starts_on',today-2,'ends_on',today-1));
  ec := upsert_pos_event(jsonb_build_object('name','TEST running','starts_on',today,'ends_on',today+1));
  ed := upsert_pos_event(jsonb_build_object('name','TEST closed early','starts_on',today,'ends_on',today+1,'status','closed'));
  la := pos_event_location(ea); lb := pos_event_location(eb); lc := pos_event_location(ec); ld := pos_event_location(ed);
  perform set_pos_event_keep_stock(eb, true);

  perform set_product_stock(p, 40, 'test', 'office');
  perform transfer_stock(p, 5, 'office', la, 'test');
  perform transfer_stock(p, 3, 'office', lb, 'test');
  perform transfer_stock(p, 2, 'office', lc, 'test');
  perform transfer_stock(p, 1, 'office', ld, 'test');
  -- p2 oversold at A: short 1
  perform apply_pos_order(jsonb_build_object('client_uuid','t-ar-1','cashier','t','subtotal',1,'total',1,'event_id',ea),
    jsonb_build_array(jsonb_build_object('product_id',p2,'qty',1,'unit_price',1,'line_total',1)));

  r1 := pos_auto_return_ended_events(today);

  out := out || jsonb_build_object(
    't01_A_p', (select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p and location=la),
    't02_A_p2_short', (select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p2 and location=la),
    't03_B_kept', (select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p and location=lb),
    't04_C_running', (select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p and location=lc),
    't05_D_closed', (select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p and location=ld),
    't06_auto_logged', (select count(*) from pos_stock_movements
                         where product_id=p and reason='transfer-out' and created_by='Coop (automatic)' and location in (la, ld)));

  r2 := pos_auto_return_ended_events(today);
  out := out || jsonb_build_object('t07_second_run_units_from_test_events',
    (select coalesce(sum((e->>'units')::int),0) from jsonb_array_elements(r2->'events') e
      where (e->>'event_id')::uuid in (ea, eb, ec, ed)));

  perform set_pos_event_keep_stock(eb, false);
  r3 := pos_auto_return_ended_events(today);
  out := out || jsonb_build_object('t08_B_after_switch_off',
    (select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p and location=lb));

  out := out || jsonb_build_object('t09_first_run_test_events',
    (select jsonb_agg(e->>'name' order by e->>'name') from jsonb_array_elements(r1->'events') e
      where (e->>'event_id')::uuid in (ea, eb, ec, ed)),
    't10_failed', r1->'failed');

  raise exception 'TESTRESULT %', out;
end $$;
rollback;
