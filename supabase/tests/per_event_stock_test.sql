-- Scenario test for per_event_stock_2026-12-06.sql. Runs in a transaction and
-- ROLLS BACK: leaves no data. The result comes back as the error message
-- 'TESTRESULT {...}' (raise exception is how a DO block returns values here).
-- Expected (Dec 6 run on Pro Staging): t02 office 12/A 5/B 3, t03 A 3/B -2/office 11,
-- t04 A 5/B -4, t05 A 4/B 1, t06 5, t07 4, t08 4, t09 A, t10 office, t11 true,
-- t12 'Pick which event...', t13 4, t14 true, t17 3 units, t18 1 unit + 1 short, t19 0/0.
begin;
do $$
declare
  p text; p2 text;
  ea uuid; eb uuid; la text; lb text;
  r jsonb; out jsonb := '{}'::jsonb;
  o1 jsonb; o3 jsonb; o4 jsonb; oid4 uuid; oid1 uuid;
  today date := (now() at time zone 'Asia/Manila')::date;
  err text;
  function_stock int;
begin
  select product_id into p from pos_products order by product_id limit 1;
  select product_id into p2 from pos_products order by product_id offset 1 limit 1;

  ea := upsert_pos_event(jsonb_build_object('name','TEST Ayala','starts_on',today,'ends_on',today+1));
  eb := upsert_pos_event(jsonb_build_object('name','TEST SM Aura','starts_on',today,'ends_on',today+2));
  la := 'event-'||ea; lb := 'event-'||eb;
  out := out || jsonb_build_object('t01_pools_created', (select count(*) from pos_locations where code in (la,lb) and kind='event' and active));

  -- start from a known count for p in each place
  perform set_product_stock(p, 20, 'test', 'office');
  perform transfer_stock(p, 5, 'office', la, 'test');
  perform transfer_stock(p, 3, 'office', lb, 'test');
  out := out || jsonb_build_object('t02_after_moves', jsonb_build_object(
     'office',(select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p and location='office'),
     'A',(select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p and location=la),
     'B',(select coalesce(sum(qty_on_hand),0) from pos_inventory_lots where product_id=p and location=lb)));

  -- sale at A (2), untagged sale (1), oversell at B (5 of 3)
  o1 := apply_pos_order(jsonb_build_object('client_uuid','t-o1','cashier','t','subtotal',2,'total',2,'event_id',ea), jsonb_build_array(jsonb_build_object('product_id',p,'qty',2,'unit_price',1,'line_total',2)));
  perform apply_pos_order(jsonb_build_object('client_uuid','t-o2','cashier','t','subtotal',1,'total',1), jsonb_build_array(jsonb_build_object('product_id',p,'qty',1,'unit_price',1,'line_total',1)));
  o3 := apply_pos_order(jsonb_build_object('client_uuid','t-o3','cashier','t','subtotal',5,'total',5,'event_id',eb), jsonb_build_array(jsonb_build_object('product_id',p,'qty',5,'unit_price',1,'line_total',5)));
  out := out || jsonb_build_object('t03_after_sales', jsonb_build_object(
     'office',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location='office'),
     'A',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=la),
     'B',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=lb),
     'B_oversold', o3->'oversold'));

  -- reassign sale o1 (2 units) A -> B
  oid1 := (o1->>'order_id')::uuid;
  perform set_pos_order_event(oid1, eb);
  out := out || jsonb_build_object('t04_after_reassign_A_to_B', jsonb_build_object(
     'A',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=la),
     'B',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=lb),
     'order_event_is_B',(select event_id=eb from pos_orders where id=oid1)));

  -- POS edit-sale: o3 moves to A with qty 1
  r := edit_pos_order('t-o3', jsonb_build_object('event_id',ea::text), jsonb_build_array(jsonb_build_object('kind','item','product_id',p,'qty',1,'unit_price',1)));
  out := out || jsonb_build_object('t05_after_edit_o3_to_A_qty1', jsonb_build_object('ok',r->'ok',
     'A',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=la),
     'B',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=lb)));

  -- void o3 then unvoid it
  perform void_pos_order('t-o3');
  out := out || jsonb_build_object('t06_after_void_o3_A', (select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=la));
  r := unvoid_pos_order('t-o3');
  out := out || jsonb_build_object('t07_after_unvoid_o3_A', (select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=la));

  -- voided sale reassigned: label only
  perform void_pos_order('t-o2');
  perform set_pos_order_event((select id from pos_orders where client_uuid='t-o2'), ea);
  out := out || jsonb_build_object('t08_voided_reassign_A_unchanged', (select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=la));

  -- free tastes: with event_id -> A; without (two running today) -> Office
  r := record_free_taste(jsonb_build_object('client_uuid','t-ft1','product_id',p,'qty',1,'event_id',ea));
  out := out || jsonb_build_object('t09_taste_with_event', r->'location');
  r := record_free_taste(jsonb_build_object('client_uuid','t-ft2','product_id',p,'qty',1));
  out := out || jsonb_build_object('t10_taste_no_event_two_running', r->'location');

  -- prize on a B sale -> B
  r := add_order_prize(jsonb_build_object('client_uuid','t-pz1','order_client_uuid','t-o1','product_id',p2,'qty',1));
  out := out || jsonb_build_object('t11_prize_location_is_B', (r->>'location') = lb, 'p2_B', (select sum(qty_on_hand) from pos_inventory_lots where product_id=p2 and location=lb));

  -- old-dashboard calls naming 'event' while two events run -> refused
  begin perform add_pos_stock(jsonb_build_array(jsonb_build_object('sku',p,'qty',1)),'t','event'); err := 'NOT refused';
  exception when others then err := sqlerrm; end;
  out := out || jsonb_build_object('t12_event_refused', err);
  -- no location -> Office
  function_stock := (select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location='office');
  perform add_pos_stock(jsonb_build_array(jsonb_build_object('sku',p,'qty',4)),'t');
  out := out || jsonb_build_object('t13_add_default_office_plus4', (select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location='office') - function_stock);

  -- totals
  out := out || jsonb_build_object('t14_event_view_equals_pools', (select stock from pos_inventory_event where product_id=p) =
       (select sum(l.qty_on_hand) from pos_inventory_lots l join pos_locations c on c.code=l.location and c.kind='event' where l.product_id=p));
  out := out || jsonb_build_object('t15_by_location_has_A', (select count(*) from pos_inventory_by_location where location=la and event_id=ea));

  -- return leftovers: A -> Office; B is short so it stays
  out := out || jsonb_build_object('t16_before_return', jsonb_build_object(
     'A',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=la),
     'B',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=lb)));
  out := out || jsonb_build_object('t17_return_A', return_event_stock(ea,'office','t'));
  out := out || jsonb_build_object('t18_return_B', return_event_stock(eb,'office','t'));
  out := out || jsonb_build_object('t19_after_return', jsonb_build_object(
     'A',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=la),
     'B',(select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=lb)));

  -- Edit stock clears a short to the typed count
  perform set_product_stock(p, 0, 't', lb);
  out := out || jsonb_build_object('t20_short_cleared_B', (select sum(qty_on_hand) from pos_inventory_lots where product_id=p and location=lb));

  -- rename follows
  perform upsert_pos_event(jsonb_build_object('event_id',ea,'name','TEST Ayala Renamed'));
  out := out || jsonb_build_object('t21_rename', (select name from pos_locations where code=la));

  raise exception 'TESTRESULT %', out;
end $$;
rollback;
