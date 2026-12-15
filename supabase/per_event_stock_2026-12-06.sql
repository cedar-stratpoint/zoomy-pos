-- ============================================================================
-- Per-event stock pools (2026-12-06)
-- Plan: "Per-Event Stock Plan" artifact (Nov 12, re-checked Dec 5/6).
-- Target: Staging first (Pro Coop staging branch aufeohbqrxpvylfdvsps), then
-- prod in one controlled pass. Additive: no Coop original table is touched.
--
-- What changes
--   * Every event gets its own stock location: pos_locations row
--     code 'event-<event_id>', kind 'event', event_id set. Created for every
--     existing event here and by trigger for every new one.
--   * The server picks the pool from the sale's event (old POS builds keep
--     working): sale / edit / unvoid / prize -> the order's event pool, or
--     Office when the order has no event (D3). Free taste -> its event_id when
--     sent, else the only event running that day, else Office.
--   * Changing a sale's event moves its units (D4): edit_pos_order already
--     reverses and redraws, now from the new event's pool; set_pos_order_event
--     does the same and is closed to the public key (dashboard-only).
--   * When a pool has no batch for the product, a placeholder batch is made so
--     an oversell shows as a negative count ("short N", D10/D14) instead of
--     vanishing.
--   * Calls that name the retired shared 'event' location go to the only
--     running event, else they are refused (D13). No location = Office.
--   * pos_inventory_event = total of all event pools (stock alerts, digest and
--     old POS builds keep reading a correct number, D11).
--   * return_event_stock moves an event's leftovers in one go (D2).
--   * Cutover (D5): the shared 'event' batches move to the one running event,
--     or to Office when none or several are running. The shared location is
--     then retired (kept for history).
--
-- Location codes are deterministic ('event-' || event_id) so the POS can work
-- out a pool's code offline from the event it already has.
-- Re-runnable: every step is idempotent (the cutover only moves what is left
-- in the shared location).
-- ============================================================================

begin;

-- ---------------------------------------------------------------------------
-- 1. Schema: link a location to its event
-- ---------------------------------------------------------------------------
alter table public.pos_locations
  add column if not exists event_id uuid references public.pos_events(event_id);

create unique index if not exists pos_locations_event_id_key
  on public.pos_locations (event_id) where event_id is not null;

comment on column public.pos_locations.event_id is
  'Set for kind=event rows: the event this stock pool belongs to (one pool per event).';

-- ---------------------------------------------------------------------------
-- 2. Helpers (internal; called from the SECURITY DEFINER RPCs)
-- ---------------------------------------------------------------------------

-- The event's pool code, creating the pool if it is missing. Null event = Office.
create or replace function public.pos_event_location(p_event_id uuid)
returns text
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_code text;
  v_name text;
begin
  if p_event_id is null then
    return 'office';
  end if;
  v_code := 'event-' || p_event_id::text;
  if not exists (select 1 from pos_locations where code = v_code) then
    select coalesce(nullif(name, ''), 'Event') into v_name from pos_events where event_id = p_event_id;
    if not found then
      raise exception 'unknown event_id: %', p_event_id using errcode = 'foreign_key_violation';
    end if;
    insert into pos_locations (code, name, kind, active, sort, event_id)
    values (v_code, v_name, 'event', true, 100, p_event_id)
    on conflict (code) do nothing;
  end if;
  return v_code;
end;
$$;

-- The pool of the only event running on p_day (Manila date), or null when
-- none or several are running. "Running" = not closed and p_day within its dates.
create or replace function public.pos_running_event_location(p_day date)
returns text
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_ids uuid[];
begin
  select array_agg(event_id) into v_ids
    from pos_events
   where coalesce(status, 'active') <> 'closed'
     and starts_on is not null
     and p_day between starts_on and coalesce(ends_on, starts_on);
  if coalesce(array_length(v_ids, 1), 0) = 1 then
    return pos_event_location(v_ids[1]);
  end if;
  return null;
end;
$$;

-- Resolve a location argument from a caller (dashboard stock tools):
--   null / ''  -> 'office'
--   'event'    -> the only running event's pool, else refused (D13)
--   otherwise  -> must be an active location
create or replace function public.pos_resolve_location(p_location text)
returns text
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_code text;
begin
  if p_location is null or p_location = '' then
    return 'office';
  end if;
  if p_location = 'event' then
    v_code := pos_running_event_location((now() at time zone 'Asia/Manila')::date);
    if v_code is null then
      raise exception 'Pick which event this stock is for.' using errcode = 'check_violation';
    end if;
    return v_code;
  end if;
  if not exists (select 1 from pos_locations where code = p_location and active) then
    raise exception 'unknown location %', p_location;
  end if;
  return p_location;
end;
$$;

-- A batch to overdraw at p_location when FEFO runs out: the earliest batch
-- there, or a new empty placeholder batch so the shortfall shows as a
-- negative count instead of being lost.
create or replace function public.pos_overdraw_lot(p_product_id text, p_location text)
returns uuid
language plpgsql
security definer
set search_path to 'public'
as $$
declare
  v_lot uuid;
begin
  select lot_id into v_lot
    from pos_inventory_lots
   where product_id = p_product_id and location = p_location
   order by expires_on asc nulls last, received_at asc
   limit 1;
  if v_lot is null then
    v_lot := gen_random_uuid();
    insert into pos_inventory_lots (lot_id, product_id, location, lot_code, expires_on, qty_received, qty_on_hand, received_at, updated_at)
    values (v_lot, p_product_id, p_location, 'oversold', null, 0, 0, now(), now());
  end if;
  return v_lot;
end;
$$;

-- Keep each event's pool row in step with the event (create on insert, follow renames).
create or replace function public.pos_events_sync_location()
returns trigger
language plpgsql
security definer
set search_path to 'public'
as $$
begin
  insert into pos_locations (code, name, kind, active, sort, event_id)
  values ('event-' || new.event_id::text, coalesce(nullif(new.name, ''), 'Event'), 'event', true, 100, new.event_id)
  on conflict (code) do update set name = excluded.name;
  return new;
end;
$$;

drop trigger if exists pos_events_sync_location_aiu on public.pos_events;
create trigger pos_events_sync_location_aiu
  after insert or update of name on public.pos_events
  for each row execute function public.pos_events_sync_location();

-- ---------------------------------------------------------------------------
-- 3. Sales: draw from the order's event pool (or Office)
-- ---------------------------------------------------------------------------
create or replace function public.apply_pos_order(p_order jsonb, p_items jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_client_uuid       text := p_order->>'client_uuid';
  v_order_id          uuid;
  v_existing_id        uuid;
  v_existing_oversold  boolean;
  v_oversold          boolean := false;
  v_item              jsonb;
  v_product_id        text;
  v_bundle_id         text;
  v_bundle_group      text;
  v_qty               integer;
  v_unit_price        numeric;
  v_line_total        numeric;
  v_bundle_item       record;
  v_decrement         record;
  v_lot               record;
  v_remaining         integer;
  v_take              integer;
  v_overdraw_lot      uuid;
  v_decrements        jsonb := '{}'::jsonb;
  v_event_id          uuid := nullif(p_order->>'event_id', '')::uuid;
  v_loc               text;
begin
  select id, oversold into v_existing_id, v_existing_oversold
    from pos_orders where client_uuid = v_client_uuid;

  if v_existing_id is not null then
    return jsonb_build_object('order_id', v_existing_id, 'oversold', v_existing_oversold, 'idempotent', true);
  end if;

  v_order_id := gen_random_uuid();

  insert into pos_orders (id, client_uuid, device_id, cashier, customer_handle, subtotal, discount, total, oversold, payment_method, event_id, pet_type, created_at)
  values (
    v_order_id,
    v_client_uuid,
    p_order->>'device_id',
    p_order->>'cashier',
    nullif(p_order->>'customer_handle', ''),
    (p_order->>'subtotal')::numeric,
    nullif(p_order->>'discount', '')::numeric,
    (p_order->>'total')::numeric,
    false,
    coalesce(nullif(p_order->>'payment_method', ''), 'cash'),
    v_event_id,
    nullif(p_order->>'pet_type', ''),
    coalesce((p_order->>'created_at')::timestamptz, now())
  );

  -- Per-event pool (D1); a sale with no event comes out of Office (D3).
  v_loc := pos_event_location(v_event_id);

  for v_item in select * from jsonb_array_elements(p_items)
  loop
    v_product_id   := v_item->>'product_id';
    v_bundle_id    := v_item->>'bundle_id';
    v_bundle_group := v_item->>'bundle_group';
    v_qty          := (v_item->>'qty')::integer;
    v_unit_price   := (v_item->>'unit_price')::numeric;
    v_line_total   := (v_item->>'line_total')::numeric;

    insert into pos_order_items (order_id, product_id, bundle_id, bundle_group, qty, unit_price, line_total)
    values (v_order_id, v_product_id, v_bundle_id, v_bundle_group, v_qty, v_unit_price, v_line_total);

    if v_product_id is not null then
      v_decrements := jsonb_set(
        v_decrements, array[v_product_id],
        to_jsonb(coalesce((v_decrements->>v_product_id)::integer, 0) + v_qty)
      );
    elsif v_bundle_id is not null then
      for v_bundle_item in
        select bi.product_id, bi.qty from pos_bundle_items bi where bi.bundle_id = v_bundle_id
      loop
        v_decrements := jsonb_set(
          v_decrements, array[v_bundle_item.product_id],
          to_jsonb(coalesce((v_decrements->>v_bundle_item.product_id)::integer, 0) + v_bundle_item.qty * v_qty)
        );
      end loop;
    end if;
  end loop;

  for v_decrement in
    select key as product_id, value::integer as qty from jsonb_each_text(v_decrements)
  loop
    v_remaining := v_decrement.qty;

    for v_lot in
      select lot_id, qty_on_hand
      from pos_inventory_lots
      where product_id = v_decrement.product_id and location = v_loc and qty_on_hand > 0
      order by expires_on asc nulls last, received_at asc
      for update
    loop
      exit when v_remaining <= 0;
      v_take := least(v_lot.qty_on_hand, v_remaining);
      update pos_inventory_lots set qty_on_hand = qty_on_hand - v_take, updated_at = now()
        where lot_id = v_lot.lot_id;
      insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at)
      values (v_decrement.product_id, v_lot.lot_id, v_loc, v_order_id, -v_take, 'sale', p_order->>'cashier', now());
      v_remaining := v_remaining - v_take;
    end loop;

    if v_remaining > 0 then
      v_oversold := true;
      v_overdraw_lot := pos_overdraw_lot(v_decrement.product_id, v_loc);
      update pos_inventory_lots set qty_on_hand = qty_on_hand - v_remaining, updated_at = now()
        where lot_id = v_overdraw_lot;
      insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at)
      values (v_decrement.product_id, v_overdraw_lot, v_loc, v_order_id, -v_remaining, 'sale', p_order->>'cashier', now());
    end if;
  end loop;

  if v_oversold then
    update pos_orders set oversold = true where id = v_order_id;
  end if;

  return jsonb_build_object('order_id', v_order_id, 'oversold', v_oversold, 'idempotent', false);
end;
$function$;

-- Edit: units go back to the batches they came from (their pool), then the
-- new lines are drawn from the pool of the order's event AFTER the edit, so a
-- changed event_id moves the units (D4).
create or replace function public.edit_pos_order(p_client_uuid text, p_patch jsonb, p_entries jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_order_id     uuid;
  v_status       text;
  v_discount     numeric;
  v_cur_event    uuid;
  v_new_event    uuid;
  v_loc          text;
  v_oversold     boolean := false;
  v_entry        jsonb;
  v_kind         text;
  v_product_id   text;
  v_qty          integer;
  v_unit_price   numeric;
  v_line_total   numeric;
  v_bundle_id    text;
  v_bprice       numeric;
  v_btype        text;
  v_pick_count   integer;
  v_line_cats    jsonb;
  v_pick         jsonb;
  v_pick_sum     integer;
  v_pick_pid     text;
  v_pick_qty     integer;
  v_cat          text;
  v_group        integer := 0;
  v_grp          text;
  v_bi           record;
  v_decrement    record;
  v_lot          record;
  v_remaining    integer;
  v_take         integer;
  v_overdraw_lot uuid;
  v_decrements   jsonb := '{}'::jsonb;
  v_subtotal     numeric := 0;
  v_total        numeric;
  v_rows         integer;
begin
  select id, status, discount, event_id into v_order_id, v_status, v_discount, v_cur_event
    from pos_orders where client_uuid = p_client_uuid for update;
  if v_order_id is null then return jsonb_build_object('ok', false, 'error', 'order not found'); end if;
  if v_status = 'voided' then return jsonb_build_object('ok', false, 'error', 'cannot edit a voided order'); end if;
  if coalesce(jsonb_array_length(p_entries), 0) = 0 then
    return jsonb_build_object('ok', false, 'error', 'an order needs at least one item');
  end if;

  v_new_event := case when p_patch ? 'event_id' then nullif(p_patch->>'event_id', '')::uuid else v_cur_event end;
  if v_new_event is not null and not exists (select 1 from pos_events where event_id = v_new_event) then
    return jsonb_build_object('ok', false, 'error', 'unknown event');
  end if;

  for v_entry in select * from jsonb_array_elements(p_entries) loop
    if (v_entry->>'kind') = 'bundle' then
      v_bundle_id := v_entry->>'bundle_id';
      if v_bundle_id is null or v_bundle_id = '' then
        continue;
      end if;
      select bundle_type, pick_count, line_categories into v_btype, v_pick_count, v_line_cats
        from pos_bundles where bundle_id = v_bundle_id;
      if v_btype is null then
        return jsonb_build_object('ok', false, 'error', 'unknown bundle: ' || coalesce(v_bundle_id, ''));
      end if;
      if v_btype = 'pick' then
        v_pick_sum := 0;
        for v_pick in select * from jsonb_array_elements(coalesce(v_entry->'picks', '[]'::jsonb)) loop
          v_pick_sum := v_pick_sum + coalesce((v_pick->>'qty')::integer, 0);
          if v_line_cats is not null and jsonb_array_length(v_line_cats) > 0 then
            select category into v_cat from pos_products where product_id = v_pick->>'product_id';
            if v_cat is null or not (v_line_cats ? v_cat) then
              return jsonb_build_object('ok', false, 'error', 'a picked item is not eligible for this bundle');
            end if;
          end if;
        end loop;
        if v_pick_count is not null and v_pick_sum <> v_pick_count then
          return jsonb_build_object('ok', false, 'error', 'this bundle needs exactly ' || v_pick_count || ' items');
        end if;
      end if;
    end if;
  end loop;

  v_loc := pos_event_location(v_new_event);

  update pos_inventory_lots l set qty_on_hand = l.qty_on_hand - agg.net, updated_at = now()
  from (select lot_id, sum(delta) net from pos_stock_movements
        where order_id = v_order_id and lot_id is not null group by lot_id having sum(delta) <> 0) agg
  where l.lot_id = agg.lot_id;

  -- The reversal is booked where the batch is now (it may have moved pools at cutover).
  insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
  select m.product_id, m.lot_id, coalesce(max(l.location), m.location), v_order_id, -sum(m.delta), 'edit-reverse', now()
  from pos_stock_movements m left join pos_inventory_lots l on l.lot_id = m.lot_id
  where m.order_id = v_order_id
  group by m.product_id, m.lot_id, m.location having sum(m.delta) <> 0;

  delete from pos_order_items where order_id = v_order_id;

  for v_entry in select * from jsonb_array_elements(p_entries) loop
    v_kind := coalesce(v_entry->>'kind', 'item');
    if v_kind = 'item' then
      v_product_id := v_entry->>'product_id';
      v_qty        := (v_entry->>'qty')::integer;
      v_unit_price := coalesce((v_entry->>'unit_price')::numeric, 0);
      v_line_total := v_qty * v_unit_price;
      insert into pos_order_items (order_id, product_id, bundle_id, bundle_group, qty, unit_price, line_total)
      values (v_order_id, v_product_id, null, null, v_qty, v_unit_price, v_line_total);
      v_subtotal := v_subtotal + v_line_total;
      if v_product_id is not null then
        v_decrements := jsonb_set(v_decrements, array[v_product_id],
          to_jsonb(coalesce((v_decrements->>v_product_id)::integer, 0) + v_qty));
      end if;
    elsif v_kind = 'bundle' then
      v_bundle_id := v_entry->>'bundle_id';
      v_bprice    := coalesce((v_entry->>'price')::numeric, 0);
      v_group     := v_group + 1;
      v_grp       := v_group::text;
      if v_bundle_id is null or v_bundle_id = '' then
        insert into pos_order_items (order_id, product_id, bundle_id, bundle_group, qty, unit_price, line_total)
        values (v_order_id, null, null, v_grp, 1, v_bprice, v_bprice);
        v_subtotal := v_subtotal + v_bprice;
        for v_pick in select * from jsonb_array_elements(coalesce(v_entry->'picks', '[]'::jsonb)) loop
          v_pick_pid := v_pick->>'product_id';
          v_pick_qty := coalesce((v_pick->>'qty')::integer, 0);
          if v_pick_pid is not null and v_pick_qty > 0 then
            insert into pos_order_items (order_id, product_id, bundle_id, bundle_group, qty, unit_price, line_total)
            values (v_order_id, v_pick_pid, null, v_grp, v_pick_qty, 0, 0);
            v_decrements := jsonb_set(v_decrements, array[v_pick_pid],
              to_jsonb(coalesce((v_decrements->>v_pick_pid)::integer, 0) + v_pick_qty));
          end if;
        end loop;
      else
        select bundle_type into v_btype from pos_bundles where bundle_id = v_bundle_id;
        insert into pos_order_items (order_id, product_id, bundle_id, bundle_group, qty, unit_price, line_total)
        values (v_order_id, null, v_bundle_id, v_grp, 1, v_bprice, v_bprice);
        v_subtotal := v_subtotal + v_bprice;
        if v_btype = 'pick' then
          for v_pick in select * from jsonb_array_elements(coalesce(v_entry->'picks', '[]'::jsonb)) loop
            v_pick_pid := v_pick->>'product_id';
            v_pick_qty := coalesce((v_pick->>'qty')::integer, 0);
            if v_pick_pid is not null and v_pick_qty > 0 then
              insert into pos_order_items (order_id, product_id, bundle_id, bundle_group, qty, unit_price, line_total)
              values (v_order_id, v_pick_pid, null, v_grp, v_pick_qty, 0, 0);
              v_decrements := jsonb_set(v_decrements, array[v_pick_pid],
                to_jsonb(coalesce((v_decrements->>v_pick_pid)::integer, 0) + v_pick_qty));
            end if;
          end loop;
        else
          for v_bi in select product_id, qty from pos_bundle_items where bundle_id = v_bundle_id loop
            v_decrements := jsonb_set(v_decrements, array[v_bi.product_id],
              to_jsonb(coalesce((v_decrements->>v_bi.product_id)::integer, 0) + v_bi.qty));
          end loop;
        end if;
      end if;
    end if;
  end loop;

  for v_decrement in select key as product_id, value::integer as qty from jsonb_each_text(v_decrements) loop
    v_remaining := v_decrement.qty;
    for v_lot in
      select lot_id, qty_on_hand from pos_inventory_lots
      where product_id = v_decrement.product_id and location = v_loc and qty_on_hand > 0
      order by expires_on asc nulls last, received_at asc for update
    loop
      exit when v_remaining <= 0;
      v_take := least(v_lot.qty_on_hand, v_remaining);
      update pos_inventory_lots set qty_on_hand = qty_on_hand - v_take, updated_at = now() where lot_id = v_lot.lot_id;
      insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
      values (v_decrement.product_id, v_lot.lot_id, v_loc, v_order_id, -v_take, 'edit-sale', now());
      v_remaining := v_remaining - v_take;
    end loop;
    if v_remaining > 0 then
      v_oversold := true;
      v_overdraw_lot := pos_overdraw_lot(v_decrement.product_id, v_loc);
      update pos_inventory_lots set qty_on_hand = qty_on_hand - v_remaining, updated_at = now() where lot_id = v_overdraw_lot;
      insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
      values (v_decrement.product_id, v_overdraw_lot, v_loc, v_order_id, -v_remaining, 'edit-sale', now());
    end if;
  end loop;

  v_total := greatest(v_subtotal - coalesce(v_discount, 0), 0);
  update pos_orders set
    payment_method  = coalesce(nullif(p_patch->>'payment_method', ''), payment_method),
    customer_handle = case when p_patch ? 'customer_handle' then nullif(p_patch->>'customer_handle', '') else customer_handle end,
    remarks         = case when p_patch ? 'remarks' then nullif(p_patch->>'remarks', '') else remarks end,
    pet_type        = case when p_patch ? 'pet_type' then nullif(p_patch->>'pet_type', '') else pet_type end,
    event_id        = v_new_event,
    subtotal        = v_subtotal,
    total           = v_total,
    oversold        = v_oversold,
    edited_at       = now()
  where id = v_order_id and status <> 'voided';
  get diagnostics v_rows = row_count;
  if v_rows = 0 then return jsonb_build_object('ok', false, 'error', 'order was voided during edit'); end if;

  return jsonb_build_object('ok', true, 'order_id', v_order_id, 'oversold', v_oversold, 'total', v_total);
end;
$function$;

create or replace function public.unvoid_pos_order(p_client_uuid text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_order_id     uuid;
  v_status       text;
  v_event_id     uuid;
  v_loc          text;
  v_oversold     boolean := false;
  v_decrement    record;
  v_lot          record;
  v_item         record;
  v_remaining    integer;
  v_take         integer;
  v_overdraw_lot uuid;
  v_decrements   jsonb := '{}'::jsonb;
  v_rows         integer;
begin
  select id, status, event_id into v_order_id, v_status, v_event_id
    from pos_orders where client_uuid = p_client_uuid
    for update;

  if v_order_id is null then
    return jsonb_build_object('ok', false, 'error', 'order not found');
  end if;
  if v_status <> 'voided' then
    return jsonb_build_object('ok', false, 'error', 'order is not voided');
  end if;

  v_loc := pos_event_location(v_event_id);

  update pos_inventory_lots l
     set qty_on_hand = l.qty_on_hand - agg.net, updated_at = now()
  from (
    select lot_id, sum(delta) as net
    from pos_stock_movements
    where order_id = v_order_id and lot_id is not null
    group by lot_id
    having sum(delta) <> 0
  ) agg
  where l.lot_id = agg.lot_id;

  insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
  select m.product_id, m.lot_id, coalesce(max(l.location), m.location), v_order_id, -sum(m.delta), 'unvoid-reverse', now()
  from pos_stock_movements m left join pos_inventory_lots l on l.lot_id = m.lot_id
  where m.order_id = v_order_id
  group by m.product_id, m.lot_id, m.location
  having sum(m.delta) <> 0;

  for v_item in
    select product_id, sum(qty)::integer as qty
    from pos_order_items
    where order_id = v_order_id and product_id is not null
    group by product_id
  loop
    v_decrements := jsonb_set(v_decrements, array[v_item.product_id], to_jsonb(v_item.qty));
  end loop;

  for v_decrement in
    select key as product_id, value::integer as qty from jsonb_each_text(v_decrements)
  loop
    v_remaining := v_decrement.qty;

    for v_lot in
      select lot_id, qty_on_hand
      from pos_inventory_lots
      where product_id = v_decrement.product_id and location = v_loc and qty_on_hand > 0
      order by expires_on asc nulls last, received_at asc
      for update
    loop
      exit when v_remaining <= 0;
      v_take := least(v_lot.qty_on_hand, v_remaining);
      update pos_inventory_lots set qty_on_hand = qty_on_hand - v_take, updated_at = now()
        where lot_id = v_lot.lot_id;
      insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
      values (v_decrement.product_id, v_lot.lot_id, v_loc, v_order_id, -v_take, 'unvoid-sale', now());
      v_remaining := v_remaining - v_take;
    end loop;

    if v_remaining > 0 then
      v_oversold := true;
      v_overdraw_lot := pos_overdraw_lot(v_decrement.product_id, v_loc);
      update pos_inventory_lots set qty_on_hand = qty_on_hand - v_remaining, updated_at = now()
        where lot_id = v_overdraw_lot;
      insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
      values (v_decrement.product_id, v_overdraw_lot, v_loc, v_order_id, -v_remaining, 'unvoid-sale', now());
    end if;
  end loop;

  update pos_orders set
    status = 'completed',
    voided_at = null,
    oversold = v_oversold
  where id = v_order_id and status = 'voided';
  get diagnostics v_rows = row_count;
  if v_rows = 0 then
    return jsonb_build_object('ok', false, 'error', 'order changed during unvoid');
  end if;

  return jsonb_build_object('ok', true, 'order_id', v_order_id, 'oversold', v_oversold);
end;
$function$;

-- Void: unchanged math (units go back to the batches they came from); the
-- reversal row now records where the batch is today.
create or replace function public.void_pos_order(p_client_uuid text)
 returns integer
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_order_id uuid;
  v_count integer;
begin
  update pos_orders
     set status = 'voided',
         voided_at = coalesce(voided_at, now())
   where client_uuid = p_client_uuid
     and status <> 'voided'
   returning id into v_order_id;
  get diagnostics v_count = row_count;

  if v_count = 0 then
    return 0;
  end if;

  update pos_inventory_lots l
     set qty_on_hand = l.qty_on_hand - agg.net,
         updated_at = now()
  from (
    select lot_id, sum(delta) as net
    from pos_stock_movements
    where order_id = v_order_id and lot_id is not null
    group by lot_id
    having sum(delta) <> 0
  ) agg
  where l.lot_id = agg.lot_id;

  insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at)
  select m.product_id, m.lot_id, coalesce(max(l.location), m.location), v_order_id, -sum(m.delta), 'void', null, now()
  from pos_stock_movements m left join pos_inventory_lots l on l.lot_id = m.lot_id
  where m.order_id = v_order_id
  group by m.product_id, m.lot_id, m.location
  having sum(m.delta) <> 0;

  return v_count;
end;
$function$;

-- Reassign a sale's event from the dashboard. A live (non-voided) sale's units
-- move: back to the batches they came from, then drawn from the new event's
-- pool (D4). A voided sale holds no stock, so only its label changes.
create or replace function public.set_pos_order_event(p_order_id uuid, p_event_id uuid)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_id           uuid;
  v_status       text;
  v_cur_event    uuid;
  v_loc          text;
  v_held         record;
  v_held_qty     jsonb := '{}'::jsonb;
  v_lot          record;
  v_remaining    integer;
  v_take         integer;
  v_overdraw_lot uuid;
  v_oversold     boolean := false;
begin
  if p_event_id is not null
     and not exists (select 1 from pos_events where event_id = p_event_id) then
    raise exception 'unknown event_id: %', p_event_id using errcode = 'foreign_key_violation';
  end if;

  select id, status, event_id into v_id, v_status, v_cur_event
    from pos_orders where id = p_order_id for update;
  if v_id is null then
    return null;
  end if;

  if v_status <> 'voided' and v_cur_event is distinct from p_event_id then
    v_loc := pos_event_location(p_event_id);

    -- What the sale holds right now, per product (sum of its movements).
    select coalesce(jsonb_object_agg(product_id, held), '{}'::jsonb) into v_held_qty
      from (select product_id, (-sum(delta))::integer as held from pos_stock_movements
             where order_id = v_id group by product_id having sum(delta) < 0) h;

    -- Give the units back to their batches.
    update pos_inventory_lots l set qty_on_hand = l.qty_on_hand - agg.net, updated_at = now()
    from (select lot_id, sum(delta) net from pos_stock_movements
          where order_id = v_id and lot_id is not null group by lot_id having sum(delta) <> 0) agg
    where l.lot_id = agg.lot_id;

    insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
    select m.product_id, m.lot_id, coalesce(max(l.location), m.location), v_id, -sum(m.delta), 'reassign-return', now()
    from pos_stock_movements m left join pos_inventory_lots l on l.lot_id = m.lot_id
    where m.order_id = v_id
    group by m.product_id, m.lot_id, m.location having sum(m.delta) <> 0;

    -- Draw them from the new pool (FEFO, overdraw like a sale).
    for v_held in select key as product_id, value::integer as qty from jsonb_each_text(v_held_qty) loop
      v_remaining := v_held.qty;
      for v_lot in
        select lot_id, qty_on_hand from pos_inventory_lots
         where product_id = v_held.product_id and location = v_loc and qty_on_hand > 0
         order by expires_on asc nulls last, received_at asc for update
      loop
        exit when v_remaining <= 0;
        v_take := least(v_lot.qty_on_hand, v_remaining);
        update pos_inventory_lots set qty_on_hand = qty_on_hand - v_take, updated_at = now() where lot_id = v_lot.lot_id;
        insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
        values (v_held.product_id, v_lot.lot_id, v_loc, v_id, -v_take, 'reassign-sale', now());
        v_remaining := v_remaining - v_take;
      end loop;
      if v_remaining > 0 then
        v_oversold := true;
        v_overdraw_lot := pos_overdraw_lot(v_held.product_id, v_loc);
        update pos_inventory_lots set qty_on_hand = qty_on_hand - v_remaining, updated_at = now() where lot_id = v_overdraw_lot;
        insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_at)
        values (v_held.product_id, v_overdraw_lot, v_loc, v_id, -v_remaining, 'reassign-sale', now());
      end if;
    end loop;

    update pos_orders set event_id = p_event_id, oversold = v_oversold where id = v_id;
  else
    update pos_orders set event_id = p_event_id where id = v_id;
  end if;

  return v_id;
end;
$function$;

-- ---------------------------------------------------------------------------
-- 4. Free tastes and prizes
-- ---------------------------------------------------------------------------
-- Free taste: its event_id when the POS sends one, Office when Coop says so
-- (location 'office'), else the only event running on the day it was opened, else Office.
create or replace function public.record_free_taste(p jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_client_uuid text := nullif(p->>'client_uuid', '');
  v_product_id  text := p->>'product_id';
  v_qty         integer := (p->>'qty')::integer;
  v_id          uuid;
  v_existing_id uuid;
  v_existing_ov boolean;
  v_opened_at   timestamptz := coalesce((p->>'opened_at')::timestamptz, now());
  v_event_id    uuid := nullif(p->>'event_id', '')::uuid;
  v_loc         text;
  v_remaining   integer;
  v_take        integer;
  v_lot         record;
  v_first_lot   uuid;
  v_overdraw    uuid;
  v_oversold    boolean := false;
begin
  if v_client_uuid is not null then
    select id, oversold into v_existing_id, v_existing_ov
      from pos_free_tastes where client_uuid = v_client_uuid;
    if v_existing_id is not null then
      return jsonb_build_object('id', v_existing_id, 'oversold', v_existing_ov, 'idempotent', true);
    end if;
  end if;

  if v_product_id is null or not exists (select 1 from pos_products where product_id = v_product_id) then
    raise exception 'unknown product %', v_product_id;
  end if;
  if v_qty is null or v_qty <= 0 then
    raise exception 'qty must be a positive integer';
  end if;

  if v_event_id is not null and exists (select 1 from pos_events where event_id = v_event_id) then
    v_loc := pos_event_location(v_event_id);
  elsif p->>'location' = 'office' then
    v_loc := 'office'; -- logged from Coop with Office picked
  else
    v_loc := coalesce(pos_running_event_location((v_opened_at at time zone 'Asia/Manila')::date), 'office');
  end if;

  v_id := gen_random_uuid();
  v_remaining := v_qty;

  for v_lot in
    select lot_id, qty_on_hand
    from pos_inventory_lots
    where product_id = v_product_id and location = v_loc and qty_on_hand > 0
    order by expires_on asc nulls last, received_at asc
    for update
  loop
    exit when v_remaining <= 0;
    v_take := least(v_lot.qty_on_hand, v_remaining);
    update pos_inventory_lots set qty_on_hand = qty_on_hand - v_take, updated_at = now()
      where lot_id = v_lot.lot_id;
    insert into pos_stock_movements (product_id, lot_id, location, order_id, free_taste_id, delta, reason, created_by, created_at)
    values (v_product_id, v_lot.lot_id, v_loc, null, v_id, -v_take, 'free_taste', p->>'created_by', v_opened_at);
    v_first_lot := coalesce(v_first_lot, v_lot.lot_id);
    v_remaining := v_remaining - v_take;
  end loop;

  if v_remaining > 0 then
    v_oversold := true;
    v_overdraw := pos_overdraw_lot(v_product_id, v_loc);
    update pos_inventory_lots set qty_on_hand = qty_on_hand - v_remaining, updated_at = now()
      where lot_id = v_overdraw;
    v_first_lot := coalesce(v_first_lot, v_overdraw);
    insert into pos_stock_movements (product_id, lot_id, location, order_id, free_taste_id, delta, reason, created_by, created_at)
    values (v_product_id, v_overdraw, v_loc, null, v_id, -v_remaining, 'free_taste', p->>'created_by', v_opened_at);
  end if;

  insert into pos_free_tastes (id, client_uuid, batch_id, product_id, lot_id, qty, location, oversold, note, created_by, device_id, opened_at)
  values (
    v_id,
    v_client_uuid,
    nullif(p->>'batch_id', '')::uuid,
    v_product_id,
    v_first_lot,
    v_qty,
    v_loc,
    v_oversold,
    nullif(p->>'note', ''),
    p->>'created_by',
    p->>'device_id',
    v_opened_at
  );

  return jsonb_build_object('id', v_id, 'oversold', v_oversold, 'idempotent', false, 'location', v_loc);
end;
$function$;

-- Prize: same pool as the sale it belongs to.
create or replace function public.add_order_prize(p jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_client_uuid text := nullif(p->>'client_uuid', '');
  v_order_cuuid text := nullif(p->>'order_client_uuid', '');
  v_order_id    uuid;
  v_event_id    uuid;
  v_loc         text;
  v_product_id  text := p->>'product_id';
  v_qty         integer := (p->>'qty')::integer;
  v_id          uuid;
  v_existing_id uuid;
  v_existing_ov boolean;
  v_won_at      timestamptz := coalesce((p->>'won_at')::timestamptz, now());
  v_remaining   integer;
  v_take        integer;
  v_lot         record;
  v_first_lot   uuid;
  v_overdraw    uuid;
  v_oversold    boolean := false;
begin
  if v_client_uuid is not null then
    select id, oversold into v_existing_id, v_existing_ov
      from pos_order_prizes where client_uuid = v_client_uuid;
    if v_existing_id is not null then
      return jsonb_build_object('id', v_existing_id, 'oversold', v_existing_ov, 'idempotent', true);
    end if;
  end if;

  if v_order_cuuid is not null then
    select id into v_order_id from pos_orders where client_uuid = v_order_cuuid;
  elsif nullif(p->>'order_id', '') is not null then
    v_order_id := (p->>'order_id')::uuid;
  end if;
  if v_order_id is null or not exists (select 1 from pos_orders where id = v_order_id) then
    raise exception 'order not found (order_client_uuid=%)', v_order_cuuid;
  end if;

  if v_product_id is null or not exists (select 1 from pos_products where product_id = v_product_id) then
    raise exception 'unknown product %', v_product_id;
  end if;
  if v_qty is null or v_qty <= 0 then
    raise exception 'qty must be a positive integer';
  end if;

  select event_id into v_event_id from pos_orders where id = v_order_id;
  v_loc := pos_event_location(v_event_id);

  v_id := gen_random_uuid();
  v_remaining := v_qty;

  for v_lot in
    select lot_id, qty_on_hand
    from pos_inventory_lots
    where product_id = v_product_id and location = v_loc and qty_on_hand > 0
    order by expires_on asc nulls last, received_at asc
    for update
  loop
    exit when v_remaining <= 0;
    v_take := least(v_lot.qty_on_hand, v_remaining);
    update pos_inventory_lots set qty_on_hand = qty_on_hand - v_take, updated_at = now()
      where lot_id = v_lot.lot_id;
    insert into pos_stock_movements (product_id, lot_id, location, order_id, prize_id, delta, reason, created_by, created_at)
    values (v_product_id, v_lot.lot_id, v_loc, null, v_id, -v_take, 'free_item', p->>'created_by', v_won_at);
    v_first_lot := coalesce(v_first_lot, v_lot.lot_id);
    v_remaining := v_remaining - v_take;
  end loop;

  if v_remaining > 0 then
    v_oversold := true;
    v_overdraw := pos_overdraw_lot(v_product_id, v_loc);
    update pos_inventory_lots set qty_on_hand = qty_on_hand - v_remaining, updated_at = now()
      where lot_id = v_overdraw;
    v_first_lot := coalesce(v_first_lot, v_overdraw);
    insert into pos_stock_movements (product_id, lot_id, location, order_id, prize_id, delta, reason, created_by, created_at)
    values (v_product_id, v_overdraw, v_loc, null, v_id, -v_remaining, 'free_item', p->>'created_by', v_won_at);
  end if;

  insert into pos_order_prizes (id, client_uuid, order_id, product_id, lot_id, qty, location, oversold, note, created_by, device_id, won_at)
  values (
    v_id, v_client_uuid, v_order_id, v_product_id, v_first_lot, v_qty, v_loc, v_oversold,
    nullif(p->>'note', ''), p->>'created_by', p->>'device_id', v_won_at
  );

  return jsonb_build_object('id', v_id, 'order_id', v_order_id, 'oversold', v_oversold, 'idempotent', false, 'location', v_loc);
end;
$function$;

create or replace function public.void_free_taste(p_client_uuid text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_id     uuid;
  v_voided timestamptz;
begin
  select id, voided_at into v_id, v_voided
    from pos_free_tastes where client_uuid = p_client_uuid
    for update;

  if v_id is null then
    return jsonb_build_object('ok', false, 'error', 'free taste not found');
  end if;
  if v_voided is not null then
    return jsonb_build_object('ok', true, 'id', v_id, 'idempotent', true);
  end if;

  update pos_inventory_lots l
     set qty_on_hand = l.qty_on_hand - agg.net, updated_at = now()
  from (
    select lot_id, sum(delta) as net
    from pos_stock_movements
    where free_taste_id = v_id and lot_id is not null
    group by lot_id
    having sum(delta) <> 0
  ) agg
  where l.lot_id = agg.lot_id;

  insert into pos_stock_movements (product_id, lot_id, location, order_id, free_taste_id, delta, reason, created_at)
  select m.product_id, m.lot_id, coalesce(max(l.location), m.location), null, v_id, -sum(m.delta), 'free_taste-reverse', now()
  from pos_stock_movements m left join pos_inventory_lots l on l.lot_id = m.lot_id
  where m.free_taste_id = v_id
  group by m.product_id, m.lot_id, m.location
  having sum(m.delta) <> 0;

  update pos_free_tastes set voided_at = now() where id = v_id and voided_at is null;

  return jsonb_build_object('ok', true, 'id', v_id, 'idempotent', false);
end;
$function$;

create or replace function public.void_order_prize(p_client_uuid text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_id     uuid;
  v_voided timestamptz;
begin
  select id, voided_at into v_id, v_voided
    from pos_order_prizes where client_uuid = p_client_uuid
    for update;

  if v_id is null then
    return jsonb_build_object('ok', false, 'error', 'prize not found');
  end if;
  if v_voided is not null then
    return jsonb_build_object('ok', true, 'id', v_id, 'idempotent', true);
  end if;

  update pos_inventory_lots l
     set qty_on_hand = l.qty_on_hand - agg.net, updated_at = now()
  from (
    select lot_id, sum(delta) as net
    from pos_stock_movements
    where prize_id = v_id and lot_id is not null
    group by lot_id
    having sum(delta) <> 0
  ) agg
  where l.lot_id = agg.lot_id;

  insert into pos_stock_movements (product_id, lot_id, location, order_id, prize_id, delta, reason, created_at)
  select m.product_id, m.lot_id, coalesce(max(l.location), m.location), null, v_id, -sum(m.delta), 'free_item-reverse', now()
  from pos_stock_movements m left join pos_inventory_lots l on l.lot_id = m.lot_id
  where m.prize_id = v_id
  group by m.product_id, m.lot_id, m.location
  having sum(m.delta) <> 0;

  update pos_order_prizes set voided_at = now() where id = v_id and voided_at is null;

  return jsonb_build_object('ok', true, 'id', v_id, 'idempotent', false);
end;
$function$;

-- ---------------------------------------------------------------------------
-- 5. Dashboard stock tools: location resolved (D13), default Office
-- ---------------------------------------------------------------------------
create or replace function public.add_pos_stock(p_lines jsonb, p_by text, p_location text default 'office'::text)
 returns integer
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_line   jsonb;
  v_sku    text;
  v_qty    integer;
  v_lot_id uuid;
  v_count  integer := 0;
  v_loc    text;
begin
  if jsonb_typeof(p_lines) is distinct from 'array' then
    raise exception 'lines must be a json array';
  end if;
  v_loc := pos_resolve_location(p_location);

  for v_line in select * from jsonb_array_elements(p_lines)
  loop
    v_sku := v_line->>'sku';
    v_qty := (v_line->>'qty')::integer;

    if v_sku is null or v_qty is null or v_qty <= 0 then
      raise exception 'each line needs a product and a positive quantity';
    end if;
    if not exists (select 1 from pos_products where product_id = v_sku) then
      raise exception 'unknown product %', v_sku;
    end if;

    v_lot_id := gen_random_uuid();
    insert into pos_inventory_lots (lot_id, product_id, location, lot_code, expires_on, qty_received, qty_on_hand, received_at, updated_at)
    values (v_lot_id, v_sku, v_loc, 'coop-add', null, v_qty, v_qty, now(), now());

    insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at)
    values (v_sku, v_lot_id, v_loc, null, v_qty, 'receipt', p_by, now());

    v_count := v_count + 1;
  end loop;

  if v_count = 0 then
    raise exception 'no lines to add';
  end if;
  return v_count;
end;
$function$;

create or replace function public.receive_lot(p_product_id text, p_expires_on date, p_qty integer, p_lot_code text, p_location text default 'office'::text)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_lot_id uuid := gen_random_uuid();
  v_loc    text := pos_resolve_location(p_location);
begin
  insert into pos_inventory_lots (lot_id, product_id, location, lot_code, expires_on, qty_received, qty_on_hand, received_at, updated_at)
  values (v_lot_id, p_product_id, v_loc, p_lot_code, p_expires_on, p_qty, p_qty, now(), now());

  insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at)
  values (p_product_id, v_lot_id, v_loc, null, p_qty, 'receipt', null, now());

  return v_lot_id;
end;
$function$;

create or replace function public.set_product_stock(p_product_id text, p_new_qty integer, p_by text, p_location text default 'office'::text)
 returns void
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_current   integer;
  v_delta     integer;
  v_lot       record;
  v_remaining integer;
  v_take      integer;
  v_target    uuid;
  v_loc       text;
begin
  if p_new_qty < 0 then
    raise exception 'stock cannot be negative';
  end if;

  v_loc := pos_resolve_location(p_location);

  select coalesce(sum(qty_on_hand), 0) into v_current
    from pos_inventory_lots where product_id = p_product_id and location = v_loc;

  v_delta := p_new_qty - v_current;
  if v_delta = 0 then
    return;
  end if;

  if v_delta > 0 then
    -- Prefer a negative (oversold) batch first so a "short N" clears to the
    -- typed count, then the newest batch.
    select lot_id into v_target
      from pos_inventory_lots where product_id = p_product_id and location = v_loc
      order by (qty_on_hand < 0) desc, received_at desc limit 1;
    if v_target is null then
      v_target := gen_random_uuid();
      insert into pos_inventory_lots (lot_id, product_id, location, lot_code, expires_on, qty_received, qty_on_hand, received_at, updated_at)
      values (v_target, p_product_id, v_loc, 'adjust', null, v_delta, v_delta, now(), now());
    else
      update pos_inventory_lots set qty_on_hand = qty_on_hand + v_delta, updated_at = now()
        where lot_id = v_target;
    end if;
  else
    v_remaining := -v_delta;
    for v_lot in
      select lot_id, qty_on_hand from pos_inventory_lots
      where product_id = p_product_id and location = v_loc and qty_on_hand > 0
      order by expires_on asc nulls last, received_at asc
      for update
    loop
      exit when v_remaining <= 0;
      v_take := least(v_lot.qty_on_hand, v_remaining);
      update pos_inventory_lots set qty_on_hand = qty_on_hand - v_take, updated_at = now()
        where lot_id = v_lot.lot_id;
      v_remaining := v_remaining - v_take;
    end loop;
  end if;

  insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at)
  values (p_product_id, null, v_loc, null, v_delta, 'recount', p_by, now());
end;
$function$;

create or replace function public.transfer_stock(p_product_id text, p_qty integer, p_from text, p_to text, p_by text default null::text, p_note text default null::text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_transfer_id uuid := gen_random_uuid();
  v_remaining   integer;
  v_take        integer;
  v_lot         record;
  v_dest_lot    uuid;
  v_from        text;
  v_to          text;
begin
  if p_qty is null or p_qty <= 0 then
    raise exception 'transfer qty must be positive';
  end if;
  if p_from is null or p_to is null then
    raise exception 'from and to locations are required and must differ';
  end if;
  v_from := pos_resolve_location(p_from);
  v_to   := pos_resolve_location(p_to);
  if v_from = v_to then
    raise exception 'from and to locations are required and must differ';
  end if;
  if not exists (select 1 from pos_products where product_id = p_product_id) then
    raise exception 'unknown product %', p_product_id;
  end if;

  v_remaining := p_qty;

  for v_lot in
    select lot_id, lot_code, expires_on, qty_on_hand
    from pos_inventory_lots
    where product_id = p_product_id and location = v_from and qty_on_hand > 0
    order by expires_on asc nulls last, received_at asc
    for update
  loop
    exit when v_remaining <= 0;
    v_take := least(v_lot.qty_on_hand, v_remaining);

    update pos_inventory_lots set qty_on_hand = qty_on_hand - v_take, updated_at = now()
      where lot_id = v_lot.lot_id;

    select lot_id into v_dest_lot
      from pos_inventory_lots
      where product_id = p_product_id and location = v_to
        and coalesce(lot_code, '') = coalesce(v_lot.lot_code, '')
        and expires_on is not distinct from v_lot.expires_on
      limit 1;

    if v_dest_lot is null then
      v_dest_lot := gen_random_uuid();
      insert into pos_inventory_lots (lot_id, product_id, location, lot_code, expires_on, qty_received, qty_on_hand, received_at, updated_at)
      values (v_dest_lot, p_product_id, v_to, v_lot.lot_code, v_lot.expires_on, v_take, v_take, now(), now());
    else
      update pos_inventory_lots set qty_on_hand = qty_on_hand + v_take, updated_at = now()
        where lot_id = v_dest_lot;
    end if;

    insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at, transfer_id)
    values (p_product_id, v_lot.lot_id, v_from, null, -v_take, 'transfer-out', p_by, now(), v_transfer_id);
    insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at, transfer_id)
    values (p_product_id, v_dest_lot, v_to, null, v_take, 'transfer-in', p_by, now(), v_transfer_id);

    v_remaining := v_remaining - v_take;
  end loop;

  if v_remaining > 0 then
    raise exception 'insufficient stock at % for %: short by %', v_from, p_product_id, v_remaining;
  end if;

  return jsonb_build_object('transfer_id', v_transfer_id, 'moved', p_qty, 'from', v_from, 'to', v_to);
end;
$function$;

-- Undo the last Add stock for a product, wherever it went.
create or replace function public.void_last_stock_add(p_product_id text, p_by text)
 returns integer
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_mov      record;
  v_on_hand  integer;
  v_remove   integer;
  v_location text;
begin
  select m.id, m.lot_id, m.delta
    into v_mov
    from pos_stock_movements m
    where m.product_id = p_product_id and m.reason = 'receipt'
    order by m.created_at desc
    limit 1;

  if v_mov.lot_id is null then
    return 0;
  end if;

  select qty_on_hand, location into v_on_hand, v_location
    from pos_inventory_lots where lot_id = v_mov.lot_id for update;
  v_remove := least(coalesce(v_on_hand, 0), v_mov.delta);
  if v_remove <= 0 then
    return 0;
  end if;

  update pos_inventory_lots set qty_on_hand = qty_on_hand - v_remove, updated_at = now()
    where lot_id = v_mov.lot_id;

  insert into pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at)
  values (p_product_id, v_mov.lot_id, v_location, null, -v_remove, 'add-void', p_by, now());

  return v_remove;
end;
$function$;

-- Move everything left at an event to Office or another event in one go (D2).
-- Only positive counts move; a negative ("short") count stays for Edit stock (D10).
create or replace function public.return_event_stock(p_event_id uuid, p_to text default 'office', p_by text default null)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_from     text;
  v_to       text;
  v_row      record;
  v_units    integer := 0;
  v_products integer := 0;
  v_short    integer := 0;
begin
  if p_event_id is null or not exists (select 1 from pos_events where event_id = p_event_id) then
    raise exception 'unknown event_id: %', p_event_id using errcode = 'foreign_key_violation';
  end if;
  v_from := pos_event_location(p_event_id);
  v_to   := pos_resolve_location(coalesce(nullif(p_to, ''), 'office'));
  if v_from = v_to then
    raise exception 'pick a different place to move the stock to';
  end if;

  for v_row in
    select product_id, sum(qty_on_hand)::integer as qty
      from pos_inventory_lots where location = v_from
     group by product_id
  loop
    if v_row.qty > 0 then
      perform transfer_stock(v_row.product_id, v_row.qty, v_from, v_to, p_by, 'event return');
      v_units := v_units + v_row.qty;
      v_products := v_products + 1;
    elsif v_row.qty < 0 then
      v_short := v_short + 1;
    end if;
  end loop;

  return jsonb_build_object('from', v_from, 'to', v_to, 'units', v_units, 'products', v_products, 'short_products', v_short);
end;
$function$;

-- ---------------------------------------------------------------------------
-- 6. Views
-- ---------------------------------------------------------------------------
-- Event total = all event pools (stock-alert, old POS builds, D11).
create or replace view public.pos_inventory_event with (security_invoker = on) as
 select p.product_id,
    coalesce(sum(l.qty_on_hand), (0)::bigint) as stock,
    min(l.expires_on) filter (where l.qty_on_hand > 0) as next_expiry
   from pos_products p
     left join (pos_inventory_lots l join pos_locations loc on loc.code = l.location and loc.kind = 'event')
       on l.product_id = p.product_id
  group by p.product_id;

-- Per location: active locations only (the retired shared row drops out), plus
-- each location's kind and event so readers can map a pool to its event.
create or replace view public.pos_inventory_by_location with (security_invoker = on) as
 select p.product_id,
    loc.code as location,
    coalesce(sum(l.qty_on_hand) filter (where l.location = loc.code), (0)::bigint) as stock,
    min(l.expires_on) filter (where l.location = loc.code and l.qty_on_hand > 0) as next_expiry,
    loc.kind,
    loc.event_id
   from pos_products p
     cross join pos_locations loc
     left join pos_inventory_lots l on l.product_id = p.product_id
  where loc.active
  group by p.product_id, loc.code, loc.kind, loc.event_id;

create or replace view public.coop_chat_stock_by_location as
 select p.product_id,
    loc.code as location,
    coalesce(sum(l.qty_on_hand) filter (where l.location = loc.code), (0)::bigint) as stock
   from pos_products p
     cross join pos_locations loc
     left join pos_inventory_lots l on l.product_id = p.product_id
  where loc.active
  group by p.product_id, loc.code;

-- "Sellable at events" = all event pools together.
create or replace view public.coop_explore_stock_event as
 select product_id, stock from pos_inventory_event;

-- ---------------------------------------------------------------------------
-- 7. Access
-- ---------------------------------------------------------------------------
-- Internal helpers and dashboard-only RPCs: not callable with the public key.
revoke all on function public.pos_event_location(uuid) from public, anon, authenticated;
revoke all on function public.pos_running_event_location(date) from public, anon, authenticated;
revoke all on function public.pos_resolve_location(text) from public, anon, authenticated;
revoke all on function public.pos_overdraw_lot(text, text) from public, anon, authenticated;
revoke all on function public.pos_events_sync_location() from public, anon, authenticated;
revoke all on function public.return_event_stock(uuid, text, text) from public, anon, authenticated;
revoke all on function public.set_pos_order_event(uuid, uuid) from public, anon, authenticated;
grant execute on function public.pos_event_location(uuid) to service_role;
grant execute on function public.pos_running_event_location(date) to service_role;
grant execute on function public.pos_resolve_location(text) to service_role;
grant execute on function public.pos_overdraw_lot(text, text) to service_role;
grant execute on function public.return_event_stock(uuid, text, text) to service_role;
grant execute on function public.set_pos_order_event(uuid, uuid) to service_role;

-- ---------------------------------------------------------------------------
-- 8. Data: a pool per event, then the cutover (D5)
-- ---------------------------------------------------------------------------
insert into public.pos_locations (code, name, kind, active, sort, event_id)
select 'event-' || e.event_id::text, coalesce(nullif(e.name, ''), 'Event'), 'event', true, 100, e.event_id
  from public.pos_events e
on conflict (code) do update set event_id = excluded.event_id, kind = 'event';

-- Bookkeeping moves are not real stock events: no alert emails for them.
alter table public.pos_stock_movements disable trigger pos_stock_movements_alert_ai;

do $$
declare
  v_target   text;
  v_transfer uuid := gen_random_uuid();
  v_lot      record;
  v_moved    integer := 0;
begin
  v_target := coalesce(public.pos_running_event_location((now() at time zone 'Asia/Manila')::date), 'office');

  for v_lot in
    select lot_id, product_id, qty_on_hand from public.pos_inventory_lots where location = 'event' for update
  loop
    if v_lot.qty_on_hand <> 0 then
      insert into public.pos_stock_movements (product_id, lot_id, location, order_id, delta, reason, created_by, created_at, transfer_id)
      values (v_lot.product_id, v_lot.lot_id, 'event', null, -v_lot.qty_on_hand, 'pool-migration', 'per-event-stock', now(), v_transfer),
             (v_lot.product_id, v_lot.lot_id, v_target, null, v_lot.qty_on_hand, 'pool-migration', 'per-event-stock', now(), v_transfer);
      v_moved := v_moved + v_lot.qty_on_hand;
    end if;
    update public.pos_inventory_lots set location = v_target, updated_at = now() where lot_id = v_lot.lot_id;
  end loop;

  raise notice 'per-event-stock cutover: % units from the shared Event pool to %', v_moved, v_target;
end;
$$;

alter table public.pos_stock_movements enable trigger pos_stock_movements_alert_ai;

-- Retire the shared pool: kept for history, never drawn from again.
update public.pos_locations
   set active = false, kind = 'legacy', name = 'Event (shared, retired)'
 where code = 'event';

commit;
