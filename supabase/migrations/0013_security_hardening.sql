-- =============================================================================
-- Rideva — Security hardening
-- =============================================================================
-- Closes the holes found in the security audit. Every section says what was
-- possible before and what stops it now.
--
-- Safe to re-run: everything is CREATE OR REPLACE / DROP IF EXISTS / guarded.
-- Runs in ONE transaction: if any statement fails, nothing is changed.
-- Run once in the Supabase SQL Editor, after 0012.
-- =============================================================================

begin;

-- =============================================================================
-- 1. Sign-up could create an ADMIN
-- =============================================================================
-- Before: the trigger copied `role` from the sign-up metadata, which the client
-- controls. Calling auth.signUp with data: { role: 'admin' } created an admin,
-- and is_admin() then opened every table.
-- Now: only 'driver' is honoured; everything else becomes 'passenger'. Admins
-- are made by hand:  update public.profiles set role = 'admin' where email = …;
--
-- Also fixed here: a duplicate phone or licence plate made sign-up fail with an
-- opaque "Database error saving new user". Those values are now dropped instead
-- (the user can add them later in Edit profile).
create or replace function public.tg_handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_role  user_role;
  v_class vehicle_class;
  v_name  text;
  v_phone text;
  v_plate text;
  v_make  text;
begin
  v_role := case
    when lower(coalesce(new.raw_user_meta_data->>'role', '')) = 'driver' then 'driver'::user_role
    else 'passenger'::user_role
  end;

  v_name := left(coalesce(
    nullif(trim(new.raw_user_meta_data->>'full_name'), ''),
    nullif(split_part(coalesce(new.email, ''), '@', 1), ''),
    'Rideva user'), 120);

  v_phone := left(nullif(trim(new.raw_user_meta_data->>'phone'), ''), 32);
  if v_phone is not null and exists (select 1 from public.profiles where phone = v_phone) then
    v_phone := null;
  end if;

  insert into public.profiles (id, role, full_name, email, phone)
  values (new.id, v_role, v_name, new.email, v_phone)
  on conflict (id) do nothing;

  if v_role = 'driver' then
    begin
      v_class := coalesce((new.raw_user_meta_data->>'vehicle_class')::vehicle_class, 'economy');
    exception when others then v_class := 'economy';
    end;
    v_plate := left(nullif(trim(new.raw_user_meta_data->>'license_plate'), ''), 20);
    v_make  := left(nullif(trim(new.raw_user_meta_data->>'vehicle_make'), ''), 80);
    if v_plate is not null and exists (select 1 from public.drivers where license_plate = v_plate) then
      v_plate := null;
    end if;

    -- Drivers are still auto-verified (demo behaviour, see README "Known gaps").
    insert into public.drivers (id, vehicle_class, is_verified, status, license_plate, vehicle_make)
    values (new.id, v_class, true, 'offline', v_plate, v_make)
    on conflict (id) do nothing;
  end if;

  return new;
end$$;

-- =============================================================================
-- 2. Users could rewrite protected columns on their own rows
-- =============================================================================
-- The "update own" policies had no column limits, so a signed-in user could run
--   update profiles set role = 'admin', rating_avg = 5 …
--   update drivers  set is_verified = true, total_trips = 9999 …
-- Guard triggers now reject those changes when they come straight from the API.
-- `current_user` is 'authenticated' for API calls and the function owner inside
-- our SECURITY DEFINER functions, so server-side logic (rating aggregation,
-- accept_bid, complete_ride …) is not affected.

create or replace function public.is_api_caller()
returns boolean language sql stable as $$
  select current_user in ('authenticated', 'anon');
$$;

create or replace function public.tg_guard_profile_update()
returns trigger language plpgsql as $$
begin
  if not public.is_api_caller() or public.is_admin() then return new; end if;

  if new.id           is distinct from old.id
  or new.role         is distinct from old.role
  or new.status       is distinct from old.status
  or new.email        is distinct from old.email
  or new.rating_avg   is distinct from old.rating_avg
  or new.rating_count is distinct from old.rating_count
  or new.created_at   is distinct from old.created_at then
    raise exception 'You can only change your name, phone, photo and push token'
      using errcode = '42501';
  end if;
  return new;
end$$;

drop trigger if exists profiles_guard_update on public.profiles;
create trigger profiles_guard_update before update on public.profiles
  for each row execute function public.tg_guard_profile_update();

create or replace function public.tg_guard_driver_update()
returns trigger language plpgsql as $$
begin
  if not public.is_api_caller() or public.is_admin() then return new; end if;

  if new.id          is distinct from old.id
  or new.is_verified is distinct from old.is_verified
  or new.total_trips is distinct from old.total_trips
  or new.created_at  is distinct from old.created_at then
    raise exception 'You cannot change verification or trip counters'
      using errcode = '42501';
  end if;

  -- 'on_trip' is set by accept_bid and cleared by complete_ride / cancellation.
  if new.status is distinct from old.status and new.status = 'on_trip' then
    raise exception 'on_trip is set by the system' using errcode = '42501';
  end if;

  if new.status = 'online' and old.status <> 'online' and not exists (
    select 1 from public.profiles p where p.id = new.id and p.status = 'active'
  ) then
    raise exception 'Your account is not active' using errcode = '42501';
  end if;
  return new;
end$$;

drop trigger if exists drivers_guard_update on public.drivers;
create trigger drivers_guard_update before update on public.drivers
  for each row execute function public.tg_guard_driver_update();

-- =============================================================================
-- 3. Rides: forged inserts and free-form updates
-- =============================================================================
-- Before (insert): a passenger could insert a ride that already named a driver
-- and was already 'completed'. That let them read that driver's private profile
-- (through the counterparty policy) and leave 1-star ratings on any driver,
-- as many times as they liked.
-- Now: a new ride must be a clean request — no driver, status 'requested', no
-- agreed fare, no lifecycle timestamps — from an active passenger account.
drop policy if exists "rides: passenger create" on public.rides;
create policy "rides: passenger create" on public.rides for insert
  with check (
    passenger_id = auth.uid()
    and exists (select 1 from public.profiles p
                where p.id = auth.uid() and p.role = 'passenger' and p.status = 'active')
    and driver_id is null
    and status = 'requested'
    and fare_final is null
    and surge_multiplier = 1
    and accepted_at is null and arrived_at is null and started_at is null
    and completed_at is null and cancelled_at is null and cancelled_by is null
    and coalesce(offered_fare, 1) > 0
  );

-- Before (update): either participant could change ANY column: the passenger
-- could lower fare_final after agreeing a price, the driver could raise it,
-- either could mark the ride 'completed' without complete_ride (no payment, no
-- earnings row) or point the ride at another user.
-- Now: from the API only the status may move, and only along these edges:
--   passenger: requested | matching | accepted | arriving | arrived → cancelled
--   driver   : accepted → arriving,  accepted | arriving → arrived,
--              arrived → in_progress, accepted | arriving | arrived → cancelled
-- 'completed' can only be reached through complete_ride(). Timestamps and
-- cancelled_by are set here, not trusted from the client.
create or replace function public.tg_guard_ride_update()
returns trigger language plpgsql as $$
declare
  v_uid     uuid := auth.uid();
  v_mutable text[] := array['status', 'arrived_at', 'started_at', 'cancelled_at',
                            'cancelled_by', 'cancellation_reason', 'updated_at'];
begin
  if not public.is_api_caller() or public.is_admin() then return new; end if;

  if (to_jsonb(new) - v_mutable) is distinct from (to_jsonb(old) - v_mutable) then
    raise exception 'Only the ride status can be changed' using errcode = '42501';
  end if;

  -- never trust client timestamps
  new.arrived_at   := old.arrived_at;
  new.started_at   := old.started_at;
  new.cancelled_at := old.cancelled_at;
  new.cancelled_by := old.cancelled_by;

  if new.status is not distinct from old.status then
    new.cancellation_reason := old.cancellation_reason;
    return new;
  end if;

  if v_uid is not null and v_uid = old.passenger_id
     and new.status = 'cancelled'
     and old.status in ('requested', 'matching', 'accepted', 'arriving', 'arrived') then
    new.cancelled_at := now();
    new.cancelled_by := 'passenger';

  elsif v_uid is not null and v_uid = old.driver_id then
    if new.status = 'arriving' and old.status = 'accepted' then
      null;
    elsif new.status = 'arrived' and old.status in ('accepted', 'arriving') then
      new.arrived_at := now();
    elsif new.status = 'in_progress' and old.status = 'arrived' then
      new.started_at := now();
    elsif new.status = 'cancelled' and old.status in ('accepted', 'arriving', 'arrived') then
      new.cancelled_at := now();
      new.cancelled_by := 'driver';
    else
      raise exception 'Ride cannot go from % to %', old.status, new.status using errcode = '42501';
    end if;

  else
    raise exception 'Ride cannot go from % to %', old.status, new.status using errcode = '42501';
  end if;

  new.cancellation_reason := left(new.cancellation_reason, 500);
  return new;
end$$;

drop trigger if exists rides_guard_update on public.rides;
create trigger rides_guard_update before update on public.rides
  for each row execute function public.tg_guard_ride_update();

-- Bug fix: when a ride was cancelled after a driver was assigned, the driver
-- stayed 'on_trip' forever and the other bids stayed 'pending'. Clean up, and
-- tell the other party.
create or replace function public.tg_ride_after_close()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.status in ('cancelled', 'no_drivers') and old.status is distinct from new.status then
    update public.ride_offers
       set status = 'cancelled', responded_at = now()
     where ride_id = new.id and status in ('pending', 'accepted');

    if new.driver_id is not null then
      update public.drivers set status = 'online'
       where id = new.driver_id and status = 'on_trip';
    end if;

    if new.status = 'cancelled' and new.cancelled_by = 'passenger' and new.driver_id is not null then
      insert into public.notifications (user_id, type, title, body, data)
      values (new.driver_id, 'ride_cancelled', 'Ride cancelled',
              'The passenger cancelled this ride.', jsonb_build_object('ride_id', new.id));
    elsif new.status = 'cancelled' and new.cancelled_by = 'driver' and new.passenger_id is not null then
      insert into public.notifications (user_id, type, title, body, data)
      values (new.passenger_id, 'ride_cancelled', 'Ride cancelled',
              'Your driver cancelled this ride.', jsonb_build_object('ride_id', new.id));
    end if;
  end if;
  return null;
end$$;

drop trigger if exists rides_after_close on public.rides;
create trigger rides_after_close after update of status on public.rides
  for each row execute function public.tg_ride_after_close();

-- Sanity limits on money entered by users. NOT VALID: applies to new rows and
-- does not fail on rows that already exist.
do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'rides_offered_fare_positive') then
    alter table public.rides add constraint rides_offered_fare_positive
      check (offered_fare is null or (offered_fare > 0 and offered_fare <= 100000000)) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'ride_offers_bid_amount_positive') then
    alter table public.ride_offers add constraint ride_offers_bid_amount_positive
      check (bid_amount is null or (bid_amount > 0 and bid_amount <= 100000000)) not valid;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'ratings_not_self') then
    alter table public.ratings add constraint ratings_not_self
      check (rater_id <> ratee_id) not valid;
  end if;
end $$;

-- =============================================================================
-- 4. Bidding
-- =============================================================================
-- Before:
--   * submit_bid had no checks on the caller. A passenger could bid on a ride
--     (even their own), which also let them read the full ride row of a
--     stranger through the "offered driver" policy.
--   * drivers could UPDATE their own ride_offers rows freely, including moving
--     an offer to another ride (ride_id) or reviving an expired one.
--   * accept_bid accepted offers that were expired, already answered, or had no
--     price, and assigned drivers who were already on another trip.
--   * bids never expired in practice: the 3-minute expiry was stored but no
--     query looked at it.
-- Now: only an active, verified, online driver of the right vehicle class can
-- bid, never on their own ride; offers are written only through submit_bid;
-- accept_bid takes only a live, priced offer from a free driver.

drop policy if exists "ride_offers: driver respond" on public.ride_offers;

create or replace function public.submit_bid(p_ride uuid, p_amount integer)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_uid    uuid := auth.uid();
  v_ride   public.rides%rowtype;
  v_driver public.drivers%rowtype;
  v_dist   integer;
begin
  if v_uid is null then raise exception 'Not signed in'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 100000000 then
    raise exception 'Invalid amount';
  end if;

  select d.* into v_driver
    from public.drivers d
    join public.profiles p on p.id = d.id
   where d.id = v_uid and p.role = 'driver' and p.status = 'active';
  if not found then raise exception 'Only active drivers can send offers'; end if;
  if not v_driver.is_verified then raise exception 'Your driver account is not verified yet'; end if;
  if v_driver.status <> 'online' then raise exception 'Go online to send offers'; end if;

  select * into v_ride from public.rides where id = p_ride for update;
  if not found then raise exception 'Ride not found'; end if;
  if v_ride.passenger_id = v_uid then raise exception 'You cannot bid on your own ride'; end if;
  if v_ride.driver_id is not null or v_ride.status not in ('requested', 'matching') then
    return jsonb_build_object('ok', false, 'reason', 'closed');
  end if;
  if v_ride.vehicle_class <> v_driver.vehicle_class then
    raise exception 'This request is for a different vehicle type';
  end if;

  v_dist := coalesce(st_distance(v_driver.current_location, v_ride.pickup_point)::int, 0);

  insert into public.ride_offers (ride_id, driver_id, status, bid_amount, distance_m, eta_s, expires_at)
  values (p_ride, v_uid, 'pending', p_amount, v_dist, (v_dist / 8.33)::int, now() + interval '3 minutes')
  on conflict (ride_id, driver_id) do update
    set bid_amount = excluded.bid_amount, status = 'pending',
        distance_m = excluded.distance_m, eta_s = excluded.eta_s,
        expires_at = excluded.expires_at, offered_at = now(), responded_at = null;

  update public.rides set status = 'matching' where id = p_ride and status = 'requested';

  insert into public.notifications (user_id, type, title, body, data)
  values (v_ride.passenger_id, 'ride_requested', 'New driver offer',
          'A driver sent you an offer', jsonb_build_object('ride_id', p_ride));
  return jsonb_build_object('ok', true);
end$$;

create or replace function public.accept_bid(p_offer uuid)
returns boolean language plpgsql security definer set search_path = public as $$
declare
  v_offer public.ride_offers%rowtype;
  v_ride  public.rides%rowtype;
begin
  if auth.uid() is null then raise exception 'Not signed in'; end if;

  select * into v_offer from public.ride_offers where id = p_offer for update;
  if not found then raise exception 'offer not found'; end if;
  select * into v_ride from public.rides where id = v_offer.ride_id for update;
  if v_ride.passenger_id is distinct from auth.uid() then raise exception 'not your ride'; end if;

  if v_ride.driver_id is not null or v_ride.status not in ('requested', 'matching') then
    return false;
  end if;
  -- only a live offer that carries a price the driver chose
  if v_offer.status <> 'pending' or v_offer.expires_at < now() or v_offer.bid_amount is null then
    return false;
  end if;
  -- the driver must still be free
  if not exists (select 1 from public.drivers d where d.id = v_offer.driver_id and d.status = 'online')
     or exists (select 1 from public.rides r
                where r.driver_id = v_offer.driver_id
                  and r.status in ('accepted', 'arriving', 'arrived', 'in_progress')) then
    update public.ride_offers set status = 'expired', responded_at = now() where id = p_offer;
    return false;
  end if;

  update public.rides
     set driver_id = v_offer.driver_id, status = 'accepted',
         accepted_at = now(), fare_final = v_offer.bid_amount
   where id = v_ride.id;

  update public.ride_offers set status = 'accepted', responded_at = now() where id = p_offer;
  update public.ride_offers set status = 'expired',  responded_at = now()
   where ride_id = v_ride.id and id <> p_offer and status = 'pending';
  update public.ride_offers set status = 'expired', responded_at = now()
   where driver_id = v_offer.driver_id and ride_id <> v_ride.id and status = 'pending';

  update public.drivers set status = 'on_trip' where id = v_offer.driver_id;

  insert into public.notifications (user_id, type, title, body, data)
  values (v_offer.driver_id, 'ride_accepted', 'Offer accepted!',
          'Your offer was accepted — head to pickup.', jsonb_build_object('ride_id', v_ride.id));
  return true;
end$$;

-- Passenger's list of offers: hide expired ones (they can no longer be accepted).
create or replace function public.ride_bids(p_ride uuid)
returns table (
  offer_id uuid, driver_id uuid, bid_amount integer, distance_m integer, eta_s integer,
  driver_name text, rating numeric, total_trips integer,
  vehicle_make text, vehicle_model text, vehicle_color text, license_plate text
)
language sql stable security definer set search_path = public as $$
  select o.id, o.driver_id, o.bid_amount, o.distance_m, o.eta_s,
         p.full_name, p.rating_avg, coalesce(d.total_trips, 0),
         d.vehicle_make, d.vehicle_model, d.vehicle_color, d.license_plate
  from public.ride_offers o
  join public.rides r    on r.id = o.ride_id
  join public.profiles p on p.id = o.driver_id
  left join public.drivers d on d.id = o.driver_id
  where o.ride_id = p_ride and r.passenger_id = auth.uid()
    and o.status = 'pending' and o.expires_at > now() and o.bid_amount is not null
  order by o.bid_amount asc, o.distance_m asc;
$$;

-- Driver's request feed: only for online, verified, active drivers; radius is
-- capped; a request comes back once the driver's own offer on it has expired.
create or replace function public.nearby_open_rides(p_radius_m integer default 10000)
returns table (
  ride_id uuid, pickup_address text, dropoff_address text,
  offered_fare integer, currency char(3),
  trip_distance_m integer, trip_duration_s integer,
  pickup_distance_m integer, eta_s integer,
  vehicle_class vehicle_class, requested_at timestamptz
)
language sql stable security definer set search_path = public as $$
  select r.id, r.pickup_address, r.dropoff_address,
         r.offered_fare, r.currency, r.distance_m, r.duration_s,
         st_distance(d.current_location, r.pickup_point)::int,
         (st_distance(d.current_location, r.pickup_point) / 8.33)::int,
         r.vehicle_class, r.requested_at
  from public.rides r
  join public.drivers d  on d.id = auth.uid()
  join public.profiles p on p.id = d.id and p.status = 'active'
  where r.status in ('requested', 'matching')
    and r.driver_id is null
    and r.passenger_id is distinct from auth.uid()
    and d.status = 'online'
    and d.is_verified
    and r.vehicle_class = d.vehicle_class
    and d.current_location is not null
    and st_dwithin(d.current_location, r.pickup_point, least(greatest(coalesce(p_radius_m, 10000), 100), 25000))
    and not exists (
      select 1 from public.ride_offers o
      where o.ride_id = r.id and o.driver_id = auth.uid()
        and (o.status = 'accepted' or (o.status = 'pending' and o.expires_at > now()))
    )
  order by r.requested_at desc
  limit 25;
$$;

-- A driver who bid could read the full ride row for ever, even after the ride
-- went to someone else. Now only while their offer is live or accepted.
create or replace function public.is_offered_driver(p_ride uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.ride_offers o
    where o.ride_id = p_ride and o.driver_id = auth.uid()
      and (o.status = 'accepted' or (o.status = 'pending' and o.expires_at > now()))
  );
$$;

-- =============================================================================
-- 5. The old auto-dispatch path could assign a driver without consent
-- =============================================================================
-- request_dispatch() (from the pre-bidding model) was still callable by any
-- passenger. It created a pending offer for the nearest driver; accept_bid on
-- that offer then assigned the driver to a ride they never agreed to.
-- find_nearby_drivers() also handed out driver ids near any point.
-- The app does not use these. They stay for the service role (edge function)
-- only. accept_bid now also refuses offers without a price (see section 4).
revoke execute on function public.request_dispatch(uuid) from public, anon, authenticated;
revoke execute on function public.find_nearby_drivers(uuid, geography, vehicle_class, integer, integer)
  from public, anon, authenticated;
revoke execute on function public.accept_ride_offer(uuid) from public, anon, authenticated;

-- =============================================================================
-- 6. Driver location
-- =============================================================================
-- Before: anyone signed in could write location points tagged with ANY ride id
-- (through update_driver_location or a direct insert). The passenger's map shows
-- "latest point for this ride", so a third party could move the car on someone
-- else's screen.
-- Now: only drivers can report a location, and a point is tagged with a ride
-- only when the caller is that ride's driver.
create or replace function public.update_driver_location(
  p_lng       double precision,
  p_lat       double precision,
  p_heading   numeric default null,
  p_speed_kmh numeric default null,
  p_ride_id   uuid default null
)
returns void
language plpgsql security definer set search_path = public as $$
declare
  v_uid   uuid := auth.uid();
  v_point geography;
  v_ride  uuid;
begin
  if v_uid is null then raise exception 'Not signed in'; end if;
  if p_lat is null or p_lng is null or p_lat not between -90 and 90 or p_lng not between -180 and 180 then
    raise exception 'Invalid coordinates';
  end if;
  if not exists (select 1 from public.drivers where id = v_uid) then
    raise exception 'Only drivers can report a location';
  end if;

  v_point := st_setsrid(st_makepoint(p_lng, p_lat), 4326)::geography;

  select r.id into v_ride from public.rides r
   where r.id = p_ride_id and r.driver_id = v_uid
     and r.status in ('accepted', 'arriving', 'arrived', 'in_progress');

  update public.drivers
     set current_location = v_point,
         heading = case when p_heading between 0 and 360 then p_heading end,
         speed_kmh = case when p_speed_kmh between 0 and 400 then p_speed_kmh end,
         location_updated_at = now()
   where id = v_uid;

  insert into public.driver_locations (driver_id, ride_id, point, heading, speed_kmh)
  values (v_uid, v_ride, v_point,
          case when p_heading between 0 and 360 then p_heading end,
          case when p_speed_kmh between 0 and 400 then p_speed_kmh end);
end$$;

create or replace function public.is_ride_driver(p_ride uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.rides r where r.id = p_ride and r.driver_id = auth.uid());
$$;

drop policy if exists "driver_locations: driver insert own" on public.driver_locations;
create policy "driver_locations: driver insert own" on public.driver_locations for insert
  with check (driver_id = auth.uid() and (ride_id is null or public.is_ride_driver(ride_id)));

-- The passenger map could ask for every online driver on earth by passing a
-- huge radius. Cap it.
create or replace function public.nearby_drivers(
  p_lng double precision, p_lat double precision, p_class vehicle_class, p_radius_m integer default 6000
)
returns table (driver_id uuid, lat double precision, lng double precision, vehicle_class vehicle_class, heading numeric)
language sql stable security definer set search_path = public as $$
  select d.id,
         st_y(d.current_location::geometry),
         st_x(d.current_location::geometry),
         d.vehicle_class, d.heading
  from public.drivers d
  where d.status in ('online', 'on_trip')
    and d.current_location is not null
    and d.vehicle_class = p_class
    and st_dwithin(d.current_location, st_setsrid(st_makepoint(p_lng, p_lat), 4326)::geography,
                   least(greatest(coalesce(p_radius_m, 6000), 100), 10000))
  limit 40;
$$;

-- =============================================================================
-- 7. Ratings
-- =============================================================================
-- Before: the insert policy checked the rater but not the ratee, so a rider on
-- one completed ride could rate ANY user in the system.
-- Now: you can only rate the other person on your own completed ride.
create or replace function public.can_rate(p_ride uuid, p_ratee uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.rides r
    where r.id = p_ride and r.status = 'completed'
      and ((r.passenger_id = auth.uid() and r.driver_id = p_ratee)
        or (r.driver_id = auth.uid() and r.passenger_id = p_ratee))
  );
$$;

drop policy if exists "ratings: rater create" on public.ratings;
create policy "ratings: rater create" on public.ratings for insert
  with check (rater_id = auth.uid() and public.can_rate(ride_id, ratee_id));

-- Keep the average right when ratings disappear (account deletion, section 10).
create or replace function public.tg_recompute_rating()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  v_ratee uuid;
  v_avg   numeric(3,2);
  v_cnt   integer;
begin
  if tg_op = 'DELETE' then v_ratee := old.ratee_id; else v_ratee := new.ratee_id; end if;

  select round(avg(score)::numeric, 2), count(*)
    into v_avg, v_cnt
    from public.ratings where ratee_id = v_ratee;

  update public.profiles
     set rating_avg = coalesce(v_avg, 0.00), rating_count = v_cnt
   where id = v_ratee;
  return null;
end$$;

drop trigger if exists ratings_recompute on public.ratings;
create trigger ratings_recompute after insert or delete on public.ratings
  for each row execute function public.tg_recompute_rating();

-- =============================================================================
-- 8. Private profile data leaked to ride counterparties
-- =============================================================================
-- Before: anyone who ever shared a ride with you could SELECT your whole
-- profiles row (email, phone, push token) and your whole drivers row (licence
-- number, live location), for ever.
-- Now: those two policies are gone. The app reads the other person through
-- ride_counterparty(), which returns only what the ride screen shows. The phone
-- number is included only while the ride is live.
--
-- ORDER: ship the app update that calls ride_counterparty() together with this
-- migration. An older app build still works, but shows no driver card.
drop policy if exists "profiles: read ride counterparty" on public.profiles;
drop policy if exists "drivers: passenger of ride can read" on public.drivers;

create or replace function public.ride_counterparty(p_ride uuid)
returns table (
  user_id uuid, role user_role, full_name text, avatar_url text,
  rating_avg numeric, rating_count integer, phone text,
  vehicle_class vehicle_class, vehicle_make text, vehicle_model text,
  vehicle_color text, license_plate text
)
language sql stable security definer set search_path = public as $$
  select p.id, p.role, p.full_name, p.avatar_url, p.rating_avg, p.rating_count,
         case when r.status in ('accepted', 'arriving', 'arrived', 'in_progress') then p.phone end,
         d.vehicle_class, d.vehicle_make, d.vehicle_model, d.vehicle_color, d.license_plate
  from public.rides r
  join public.profiles p
    on p.id = case when r.passenger_id = auth.uid() then r.driver_id
                   when r.driver_id    = auth.uid() then r.passenger_id end
  left join public.drivers d on d.id = p.id and p.id = r.driver_id
  where r.id = p_ride
    and auth.uid() is not null
    and (r.passenger_id = auth.uid() or r.driver_id = auth.uid());
$$;

-- =============================================================================
-- 9. Reports
-- =============================================================================
-- Before: a report could be filed against any ride id. Now: only your own rides.
drop policy if exists "ride_reports: reporter create" on public.ride_reports;
create policy "ride_reports: reporter create" on public.ride_reports for insert
  with check (reporter_id = auth.uid() and public.is_ride_participant(ride_id));

-- =============================================================================
-- 10. Account deletion (App Store / Play requirement)
-- =============================================================================
-- rides.passenger_id and payments.payer_id were NOT NULL + ON DELETE RESTRICT,
-- so a user with even one ride could never be deleted. They now become NULL
-- when the user goes, which keeps the driver's trip and earnings history.
alter table public.rides    alter column passenger_id drop not null;
alter table public.payments alter column payer_id     drop not null;

alter table public.rides drop constraint if exists rides_passenger_id_fkey;
alter table public.rides add constraint rides_passenger_id_fkey
  foreign key (passenger_id) references public.profiles(id) on delete set null;

alter table public.payments drop constraint if exists payments_payer_id_fkey;
alter table public.payments add constraint payments_payer_id_fkey
  foreign key (payer_id) references public.profiles(id) on delete set null;

-- Deletes the caller's own account. Refused while a ride is live. Removing the
-- auth user cascades to the profile, driver row, saved places, offers, location
-- history, ratings given/received, reports and notifications.
create or replace function public.delete_my_account()
returns void language plpgsql security definer set search_path = public as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then raise exception 'Not signed in'; end if;

  if exists (
    select 1 from public.rides
    where (passenger_id = v_uid or driver_id = v_uid)
      and status in ('requested', 'matching', 'accepted', 'arriving', 'arrived', 'in_progress')
  ) then
    raise exception 'Finish or cancel your current ride before deleting your account';
  end if;

  delete from auth.users where id = v_uid;
end$$;

-- =============================================================================
-- 11. Who may call what
-- =============================================================================
-- Postgres lets PUBLIC execute every new function, and Supabase also grants
-- execute to `anon`. So a visitor WITHOUT an account could call nearby_drivers()
-- and read live driver positions. Lock the RPCs to signed-in users.
do $$
declare
  f text;
  v_rpcs text[] := array[
    'public.calculate_fare(vehicle_class, integer, integer, numeric)',
    'public.complete_ride(uuid, integer, integer)',
    'public.update_driver_location(double precision, double precision, numeric, numeric, uuid)',
    'public.nearby_open_rides(integer)',
    'public.submit_bid(uuid, integer)',
    'public.ride_bids(uuid)',
    'public.accept_bid(uuid)',
    'public.nearby_drivers(double precision, double precision, vehicle_class, integer)',
    'public.ride_counterparty(uuid)',
    'public.delete_my_account()'
  ];
  -- trigger functions are never called directly
  v_triggers text[] := array[
    'public.tg_set_updated_at()', 'public.tg_handle_new_user()', 'public.tg_recompute_rating()',
    'public.tg_guard_profile_update()', 'public.tg_guard_driver_update()',
    'public.tg_guard_ride_update()', 'public.tg_ride_after_close()'
  ];
begin
  foreach f in array v_rpcs loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated, service_role', f);
  end loop;
  foreach f in array v_triggers loop
    execute format('revoke execute on function %s from public, anon, authenticated', f);
  end loop;
end $$;

-- Helpers used inside policies must stay callable by the API roles.
grant execute on function
  public.is_api_caller(), public.is_admin(), public.app_role(),
  public.is_ride_participant(uuid), public.is_ride_passenger(uuid), public.is_ride_driver(uuid),
  public.is_offered_driver(uuid), public.shares_ride_with(uuid),
  public.can_rate_ride(uuid), public.can_rate(uuid, uuid)
  to anon, authenticated, service_role;

commit;
