-- Ended events: leftover stock goes back to the Office on its own (Dec 15, 2026).
-- Plan: MobilePOS/docs/plans/2026-12-15-event-stock-auto-return.md. Builds on
-- per_event_stock_2026-12-06.sql (each event has its own pool, `event-<event_id>`).
--
-- Owner decisions (Dec 15):
--   * Every day at 6:00 AM Manila, events that have ended (closed, or end date before
--     today; per-event D9) send their leftovers to the Office. This reverses per-event D2
--     ("nothing moves on its own").
--   * A "Keep at event" switch (pos_events.keep_stock) skips an event; its leftovers wait
--     for a person, as before.
--   * Short (negative) products are never moved (per-event D10); return_event_stock
--     already skips them.
--   * The trail is the movements transfer_stock writes (transfer-out at the event,
--     transfer-in at the Office, one transfer_id), by "Coop (automatic)".
--
-- Additive only. Safe to re-run.

-- ---------------------------------------------------------------------------
-- 1. Keep at event
-- ---------------------------------------------------------------------------
alter table public.pos_events add column if not exists keep_stock boolean not null default false;
comment on column public.pos_events.keep_stock is
  'Keep leftovers at this event after it ends (skip the 6:00 AM automatic return to Office).';

-- The dashboard's switch (service role). upsert_pos_event never touches keep_stock, so a
-- POS edit of the event keeps the choice.
create or replace function public.set_pos_event_keep_stock(p_event_id uuid, p_keep boolean)
 returns boolean
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
begin
  update pos_events set keep_stock = coalesce(p_keep, false), updated_at = now() where event_id = p_event_id;
  if not found then
    raise exception 'unknown event_id: %', p_event_id using errcode = 'foreign_key_violation';
  end if;
  return coalesce(p_keep, false);
end;
$function$;

-- ---------------------------------------------------------------------------
-- 2. The automatic return
-- ---------------------------------------------------------------------------
-- Returns every ended, not-kept event's positive leftovers to the Office through
-- return_event_stock (so the trail and lot handling match the manual button). One
-- event failing is reported and does not stop the others. Running it twice moves
-- nothing the second time.
create or replace function public.pos_auto_return_ended_events(p_today date default ((now() at time zone 'Asia/Manila'))::date)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_ev       record;
  v_res      jsonb;
  v_events   jsonb := '[]'::jsonb;
  v_failed   jsonb := '[]'::jsonb;
  v_units    integer := 0;
  v_products integer := 0;
  v_short    integer := 0;
begin
  for v_ev in
    select e.event_id, e.name
      from pos_events e
     where not e.keep_stock
       and (lower(coalesce(e.status, '')) = 'closed' or coalesce(e.ends_on, e.starts_on) < p_today)
       and exists (
         select 1 from pos_inventory_lots l
          where l.location = pos_event_location(e.event_id)
          group by l.product_id
         having sum(l.qty_on_hand) > 0)
     order by coalesce(e.ends_on, e.starts_on), e.name
  loop
    begin
      v_res := return_event_stock(v_ev.event_id, 'office', 'Coop (automatic)');
      v_units := v_units + coalesce((v_res->>'units')::integer, 0);
      v_products := v_products + coalesce((v_res->>'products')::integer, 0);
      v_short := v_short + coalesce((v_res->>'short_products')::integer, 0);
      v_events := v_events || jsonb_build_object('event_id', v_ev.event_id, 'name', v_ev.name,
        'units', v_res->'units', 'products', v_res->'products', 'short_products', v_res->'short_products');
    exception when others then
      v_failed := v_failed || jsonb_build_object('event_id', v_ev.event_id, 'name', v_ev.name, 'error', sqlerrm);
    end;
  end loop;

  return jsonb_build_object('today', p_today, 'events', v_events, 'units', v_units,
    'products', v_products, 'short_products', v_short, 'failed', v_failed);
end;
$function$;

-- ---------------------------------------------------------------------------
-- 3. Access
-- ---------------------------------------------------------------------------
revoke all on function public.set_pos_event_keep_stock(uuid, boolean) from public, anon, authenticated;
revoke all on function public.pos_auto_return_ended_events(date) from public, anon, authenticated;
grant execute on function public.set_pos_event_keep_stock(uuid, boolean) to service_role;
grant execute on function public.pos_auto_return_ended_events(date) to service_role;

-- ---------------------------------------------------------------------------
-- 4. Schedule: 6:00 AM Manila = 22:00 UTC the day before
-- ---------------------------------------------------------------------------
select cron.schedule('pos-event-auto-return', '0 22 * * *', $cron$select public.pos_auto_return_ended_events()$cron$);
