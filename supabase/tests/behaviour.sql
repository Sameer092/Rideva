-- =============================================================================
-- Behaviour tests for the database rules.
-- Each test runs one statement AS a given user (through the same roles the API
-- uses) and states whether it must be allowed or blocked.
--   allow = the statement succeeds and touches at least one row
--   block = it raises an error OR touches no row (row level security hides it)
-- Run through run.sh. Results land in t.results.
-- =============================================================================

create schema t;
grant usage on schema t to anon, authenticated;

create table t.results (
  id serial primary key, name text, expect text, pass boolean, detail text
);
create table t.ids (k text primary key, v uuid);
grant select on t.ids to anon, authenticated;

create function t.id(p text) returns uuid language sql stable as $$ select v from t.ids where k = p $$;

create function t.login(p uuid) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', coalesce(p::text, ''), false);
  perform set_config('role', case when p is null then 'anon' else 'authenticated' end, false);
end$$;

create function t.logout() returns void language plpgsql as $$
begin
  perform set_config('role', 'none', false);
  perform set_config('request.jwt.claim.sub', '', false);
end$$;
grant execute on all functions in schema t to anon, authenticated;

-- run p_sql as user p_who (null = not signed in)
create function t.run(p_name text, p_expect text, p_who uuid, p_sql text) returns void
language plpgsql as $$
declare
  v_rows bigint := 0;
  v_err  text;
begin
  perform t.login(p_who);
  begin
    execute p_sql;
    get diagnostics v_rows = row_count;
  exception when others then
    v_err := sqlerrm;
  end;
  perform t.logout();

  insert into t.results (name, expect, pass, detail) values (
    p_name, p_expect,
    case p_expect when 'allow' then v_err is null and v_rows > 0
                  else v_err is not null or v_rows = 0 end,
    coalesce(v_err, v_rows || ' row(s)'));
end$$;

-- run a query returning one value as p_who and compare it
create function t.eq(p_name text, p_who uuid, p_sql text, p_want text) returns void
language plpgsql as $$
declare
  v_got text;
  v_err text;
begin
  perform t.login(p_who);
  begin
    execute p_sql into v_got;
  exception when others then
    v_err := sqlerrm;
  end;
  perform t.logout();
  insert into t.results (name, expect, pass, detail)
  values (p_name, '= ' || p_want, v_err is null and v_got is not distinct from p_want,
          coalesce(v_err, 'got ' || coalesce(v_got, 'null')));
end$$;

create function t.pt(lng double precision, lat double precision) returns geography
language sql as $$ select st_setsrid(st_makepoint(lng, lat), 4326)::geography $$;
grant execute on function t.pt(double precision, double precision) to anon, authenticated;

-- ---------------------------------------------------------------------------
-- Users (created the way sign-up does: a row in auth.users + metadata)
-- ---------------------------------------------------------------------------
insert into auth.users (email, raw_user_meta_data) values
  ('pat@test.dev',   '{"full_name":"Pat Passenger","role":"passenger","phone":"+100"}'),
  ('quinn@test.dev', '{"full_name":"Quinn Passenger","role":"passenger"}'),
  ('dana@test.dev',  '{"full_name":"Dana Driver","role":"driver","vehicle_class":"economy","license_plate":"AAA-1"}'),
  ('drew@test.dev',  '{"full_name":"Drew Driver","role":"driver","vehicle_class":"economy","license_plate":"BBB-2"}'),
  ('max@test.dev',   '{"full_name":"Max Moto","role":"driver","vehicle_class":"motorcycle"}'),
  ('eve@test.dev',   '{"full_name":"Eve Attacker","role":"admin"}'),
  ('dup@test.dev',   '{"full_name":"Dup Phone","role":"driver","phone":"+100","license_plate":"AAA-1"}'),
  ('root@test.dev',  '{"full_name":"Real Admin"}');

insert into t.ids select split_part(email, '@', 1), id from auth.users;
update public.profiles set role = 'admin' where id = t.id('root');   -- how admins are really made

-- ===========================================================================
-- Sign-up
-- ===========================================================================
select t.eq('signup: role "admin" in metadata becomes passenger', null,
  $$select role::text from public.profiles where email = 'eve@test.dev'$$, null);  -- anon sees nothing
insert into t.results (name, expect, pass, detail)
  select 'signup: role "admin" in metadata becomes passenger (as owner)', '= passenger',
         role = 'passenger', role::text from public.profiles where id = t.id('eve');
insert into t.results (name, expect, pass, detail)
  select 'signup: driver gets a drivers row', '= 1', count(*) = 1, count(*)::text
    from public.drivers where id = t.id('dana');
insert into t.results (name, expect, pass, detail)
  select 'signup: duplicate phone / plate does not break sign-up', 'allow',
         p.phone is null and d.license_plate is null, coalesce(p.phone, 'null') || ' / ' || coalesce(d.license_plate, 'null')
    from public.profiles p join public.drivers d on d.id = p.id where p.id = t.id('dup');

-- ===========================================================================
-- Profiles
-- ===========================================================================
select t.run('profile: edit own name and phone', 'allow', t.id('pat'),
  $$update public.profiles set full_name = 'Pat P', phone = '+111' where id = t.id('pat')$$);
select t.run('profile: make myself admin', 'block', t.id('eve'),
  $$update public.profiles set role = 'admin' where id = t.id('eve')$$);
select t.run('profile: set my own rating', 'block', t.id('eve'),
  $$update public.profiles set rating_avg = 5, rating_count = 99 where id = t.id('eve')$$);
select t.run('profile: un-suspend myself (status)', 'block', t.id('eve'),
  $$update public.profiles set status = 'pending' where id = t.id('eve')$$);
select t.run('profile: edit someone else', 'block', t.id('eve'),
  $$update public.profiles set full_name = 'hacked' where id = t.id('pat')$$);
select t.eq('profile: stranger cannot read another profile', t.id('eve'),
  $$select count(*) from public.profiles where id = t.id('pat')$$, '0');
select t.eq('profile: anonymous reads nothing', null,
  $$select count(*) from public.profiles$$, '0');
select t.run('profile: real admin can suspend a user', 'allow', t.id('root'),
  $$update public.profiles set status = 'suspended' where id = t.id('quinn')$$);
select t.run('profile: real admin can restore a user', 'allow', t.id('root'),
  $$update public.profiles set status = 'active' where id = t.id('quinn')$$);

-- ===========================================================================
-- Drivers
-- ===========================================================================
select t.run('driver: go online', 'allow', t.id('dana'),
  $$update public.drivers set status = 'online' where id = t.id('dana')$$);
select t.run('driver: go online (second driver)', 'allow', t.id('drew'),
  $$update public.drivers set status = 'online' where id = t.id('drew')$$);
select t.run('driver: go online (motorcycle)', 'allow', t.id('max'),
  $$update public.drivers set status = 'online' where id = t.id('max')$$);
select t.run('driver: edit own vehicle', 'allow', t.id('dana'),
  $$update public.drivers set vehicle_make = 'White Corolla' where id = t.id('dana')$$);
select t.run('driver: change is_verified', 'block', t.id('dana'),
  $$update public.drivers set is_verified = false where id = t.id('dana')$$);
select t.run('driver: inflate total_trips', 'block', t.id('dana'),
  $$update public.drivers set total_trips = 999 where id = t.id('dana')$$);
select t.run('driver: set on_trip by hand', 'block', t.id('dana'),
  $$update public.drivers set status = 'on_trip' where id = t.id('dana')$$);
select t.run('driver: report location', 'allow', t.id('dana'),
  $$select public.update_driver_location(-122.4194, 37.7749)$$);
select t.run('driver: report location (second driver)', 'allow', t.id('drew'),
  $$select public.update_driver_location(-122.4180, 37.7755)$$);
select t.run('driver: report location (motorcycle)', 'allow', t.id('max'),
  $$select public.update_driver_location(-122.4185, 37.7750)$$);
select t.run('location: passenger calls update_driver_location', 'block', t.id('pat'),
  $$select public.update_driver_location(-122.41, 37.77)$$);
select t.run('location: impossible coordinates', 'block', t.id('dana'),
  $$select public.update_driver_location(500, 500)$$);
select t.run('location: anonymous reads nearby_drivers', 'block', null,
  $$select * from public.nearby_drivers(-122.4194, 37.7749, 'economy', 6000)$$);
select t.eq('location: passenger sees nearby drivers of the class', t.id('pat'),
  $$select count(*) from public.nearby_drivers(-122.4194, 37.7749, 'economy', 6000)$$, '2');
select t.eq('location: huge radius is capped (far point finds nobody)', t.id('pat'),
  $$select count(*) from public.nearby_drivers(-0.1276, 51.5072, 'economy', 2000000000)$$, '0');

-- ===========================================================================
-- Ride requests
-- ===========================================================================
select t.run('ride: passenger requests a ride', 'allow', t.id('pat'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point,
      vehicle_class, distance_m, duration_s, fare_estimate, offered_fare, payment_method, status)
    values (t.id('pat'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900),
      'economy', 3000, 400, 900, 900, 'cash', 'requested')$$);
insert into t.ids select 'ride1', id from public.rides where passenger_id = t.id('pat');

select t.run('ride: second live ride for the same passenger', 'block', t.id('pat'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point, offered_fare)
    values (t.id('pat'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900), 900)$$);
select t.run('ride: insert already completed with a chosen driver', 'block', t.id('eve'),
  $$insert into public.rides (passenger_id, driver_id, status, pickup_address, pickup_point, dropoff_address, dropoff_point)
    values (t.id('eve'), t.id('dana'), 'completed', 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900))$$);
select t.run('ride: insert in the name of another passenger', 'block', t.id('eve'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point)
    values (t.id('pat'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900))$$);
select t.run('ride: driver account requests a ride', 'block', t.id('dana'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point)
    values (t.id('dana'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900))$$);
select t.run('ride: zero offer', 'block', t.id('quinn'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point, offered_fare)
    values (t.id('quinn'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900), 0)$$);
select t.eq('ride: stranger cannot read the ride', t.id('eve'),
  $$select count(*) from public.rides where id = t.id('ride1')$$, '0');

-- ===========================================================================
-- Bidding
-- ===========================================================================
select t.eq('bid: matching driver sees the request in the feed', t.id('dana'),
  $$select count(*) from public.nearby_open_rides(12000)$$, '1');
select t.eq('bid: other vehicle class does not see it', t.id('max'),
  $$select count(*) from public.nearby_open_rides(12000)$$, '0');
select t.run('bid: other vehicle class cannot bid', 'block', t.id('max'),
  $$select public.submit_bid(t.id('ride1'), 800)$$);
select t.run('bid: a passenger cannot bid', 'block', t.id('eve'),
  $$select public.submit_bid(t.id('ride1'), 800)$$);
select t.run('bid: passenger cannot bid on own ride', 'block', t.id('pat'),
  $$select public.submit_bid(t.id('ride1'), 1)$$);
select t.run('bid: negative amount', 'block', t.id('dana'),
  $$select public.submit_bid(t.id('ride1'), -5)$$);
select t.run('bid: old auto-dispatch (request_dispatch) is closed', 'block', t.id('pat'),
  $$select public.request_dispatch(t.id('ride1'))$$);
select t.run('bid: find_nearby_drivers is closed to clients', 'block', t.id('pat'),
  $$select * from public.find_nearby_drivers(t.id('ride1'), t.pt(-122.4194, 37.7749), 'economy', 5000, 10)$$);
insert into t.results (name, expect, pass, detail)
  select 'bid: nobody was offered the ride without bidding', '= 0', count(*) = 0, count(*)::text
    from public.ride_offers where ride_id = t.id('ride1');

select t.run('bid: driver sends an offer', 'allow', t.id('dana'),
  $$select public.submit_bid(t.id('ride1'), 1000)$$);
select t.run('bid: second driver sends an offer', 'allow', t.id('drew'),
  $$select public.submit_bid(t.id('ride1'), 950)$$);
insert into t.ids select 'offer_dana', id from public.ride_offers where driver_id = t.id('dana');
insert into t.ids select 'offer_drew', id from public.ride_offers where driver_id = t.id('drew');

select t.eq('bid: passenger sees both offers', t.id('pat'),
  $$select count(*) from public.ride_bids(t.id('ride1'))$$, '2');
select t.eq('bid: stranger sees no offers', t.id('eve'),
  $$select count(*) from public.ride_bids(t.id('ride1'))$$, '0');
select t.eq('bid: bidding driver can read the ride', t.id('dana'),
  $$select count(*) from public.rides where id = t.id('ride1')$$, '1');
select t.run('bid: driver edits the offer row directly', 'block', t.id('dana'),
  $$update public.ride_offers set bid_amount = 1, status = 'accepted' where id = t.id('offer_dana')$$);
select t.run('bid: driver inserts an offer row directly', 'block', t.id('max'),
  $$insert into public.ride_offers (ride_id, driver_id, bid_amount, expires_at)
    values (t.id('ride1'), t.id('max'), 1, now() + interval '1 hour')$$);
select t.run('bid: stranger accepts an offer', 'block', t.id('eve'),
  $$select public.accept_bid(t.id('offer_dana'))$$);
select t.run('bid: driver accepts own offer', 'block', t.id('dana'),
  $$select public.accept_bid(t.id('offer_dana'))$$);

-- expired offers cannot be accepted
update public.ride_offers set expires_at = now() - interval '1 minute' where id = t.id('offer_drew');
select t.eq('bid: accepting an expired offer returns false', t.id('pat'),
  $$select public.accept_bid(t.id('offer_drew'))::text$$, 'false');
select t.eq('bid: expired offer is hidden from the passenger', t.id('pat'),
  $$select count(*) from public.ride_bids(t.id('ride1'))$$, '1');
select t.eq('bid: driver with an expired offer loses access to the ride', t.id('drew'),
  $$select count(*) from public.rides where id = t.id('ride1')$$, '0');
select t.eq('bid: ...and sees the request in the feed again', t.id('drew'),
  $$select count(*) from public.nearby_open_rides(12000)$$, '1');

select t.eq('bid: passenger accepts a live offer', t.id('pat'),
  $$select public.accept_bid(t.id('offer_dana'))::text$$, 'true');
insert into t.results (name, expect, pass, detail)
  select 'bid: ride is assigned at the agreed price, driver on_trip', 'allow',
         r.driver_id = t.id('dana') and r.status = 'accepted' and r.fare_final = 1000 and d.status = 'on_trip',
         r.status || ' / ' || r.fare_final || ' / ' || d.status
    from public.rides r join public.drivers d on d.id = t.id('dana') where r.id = t.id('ride1');

-- ===========================================================================
-- Counterparty privacy
-- ===========================================================================
select t.eq('privacy: passenger gets driver card through ride_counterparty', t.id('pat'),
  $$select full_name || ' / ' || license_plate from public.ride_counterparty(t.id('ride1'))$$, 'Dana Driver / AAA-1');
select t.eq('privacy: driver gets passenger name through ride_counterparty', t.id('dana'),
  $$select full_name from public.ride_counterparty(t.id('ride1'))$$, 'Pat P');
select t.eq('privacy: passenger cannot select the driver profile row (email, push token)', t.id('pat'),
  $$select count(*) from public.profiles where id = t.id('dana')$$, '0');
select t.eq('privacy: passenger cannot select the drivers row', t.id('pat'),
  $$select count(*) from public.drivers where id = t.id('dana')$$, '0');
select t.eq('privacy: stranger gets nothing from ride_counterparty', t.id('eve'),
  $$select count(*) from public.ride_counterparty(t.id('ride1'))$$, '0');

-- ===========================================================================
-- Ride state machine
-- ===========================================================================
select t.run('state: passenger lowers the agreed fare', 'block', t.id('pat'),
  $$update public.rides set fare_final = 1 where id = t.id('ride1')$$);
select t.run('state: driver raises the agreed fare', 'block', t.id('dana'),
  $$update public.rides set fare_final = 999999 where id = t.id('ride1')$$);
select t.run('state: driver hands the ride to someone else', 'block', t.id('dana'),
  $$update public.rides set driver_id = t.id('drew') where id = t.id('ride1')$$);
select t.run('state: driver marks completed without complete_ride', 'block', t.id('dana'),
  $$update public.rides set status = 'completed' where id = t.id('ride1')$$);
select t.run('state: driver skips straight to in_progress', 'block', t.id('dana'),
  $$update public.rides set status = 'in_progress' where id = t.id('ride1')$$);
select t.run('state: passenger sets arrived', 'block', t.id('pat'),
  $$update public.rides set status = 'arrived' where id = t.id('ride1')$$);
select t.run('state: other driver touches the ride', 'block', t.id('drew'),
  $$update public.rides set status = 'arrived' where id = t.id('ride1')$$);
select t.run('state: complete before the trip started', 'block', t.id('dana'),
  $$select public.complete_ride(t.id('ride1'), 3000, 400)$$);

select t.run('location: driver tags points with the live ride', 'allow', t.id('dana'),
  $$select public.update_driver_location(-122.4190, 37.7750, 90, 30, t.id('ride1'))$$);
select t.run('location: other driver tags points with this ride (rpc)', 'allow', t.id('drew'),
  $$select public.update_driver_location(-100, 40, 0, 0, t.id('ride1'))$$);
select t.run('location: other driver inserts a point for this ride', 'block', t.id('drew'),
  $$insert into public.driver_locations (driver_id, ride_id, point) values (t.id('drew'), t.id('ride1'), t.pt(-100, 40))$$);
insert into t.results (name, expect, pass, detail)
  select 'location: only the real driver''s points carry the ride id', '= 1', count(*) = 1, count(*)::text
    from public.driver_locations where ride_id = t.id('ride1');
select t.eq('location: passenger reads the driver track', t.id('pat'),
  $$select count(*) from public.driver_locations where ride_id = t.id('ride1')$$, '1');
select t.eq('location: stranger reads no track', t.id('eve'),
  $$select count(*) from public.driver_locations$$, '0');

select t.run('state: driver arrives (client sends a fake timestamp)', 'allow', t.id('dana'),
  $$update public.rides set status = 'arrived', arrived_at = '2000-01-01' where id = t.id('ride1')$$);
insert into t.results (name, expect, pass, detail)
  select 'state: arrived_at is set by the server', 'allow', arrived_at > now() - interval '1 minute', arrived_at::text
    from public.rides where id = t.id('ride1');
select t.run('state: driver starts the trip', 'allow', t.id('dana'),
  $$update public.rides set status = 'in_progress', started_at = now() where id = t.id('ride1')$$);
select t.run('state: passenger cancels mid-trip', 'block', t.id('pat'),
  $$update public.rides set status = 'cancelled' where id = t.id('ride1')$$);
select t.run('rating: rate before the ride is completed', 'block', t.id('pat'),
  $$insert into public.ratings (ride_id, rater_id, ratee_id, score) values (t.id('ride1'), t.id('pat'), t.id('dana'), 5)$$);
select t.run('state: passenger completes the ride', 'block', t.id('pat'),
  $$select public.complete_ride(t.id('ride1'), 3000, 400)$$);
select t.run('state: driver completes the ride', 'allow', t.id('dana'),
  $$select public.complete_ride(t.id('ride1'), 3000, 400)$$);
insert into t.results (name, expect, pass, detail)
  select 'state: payment + earnings written at the agreed price, driver back online', 'allow',
         p.total_amount = 1000 and e.gross_amount = 1000 and e.net_amount = 800 and d.status = 'online' and d.total_trips = 1,
         p.total_amount || ' / ' || e.net_amount || ' / ' || d.status
    from public.payments p, public.earnings e, public.drivers d
   where p.ride_id = t.id('ride1') and e.ride_id = t.id('ride1') and d.id = t.id('dana');
select t.run('state: completed ride cannot be reopened', 'block', t.id('dana'),
  $$update public.rides set status = 'in_progress' where id = t.id('ride1')$$);

-- ===========================================================================
-- Money tables are read-only for clients
-- ===========================================================================
select t.eq('money: driver reads own earnings', t.id('dana'),
  $$select count(*) from public.earnings$$, '1');
select t.eq('money: other driver reads no earnings', t.id('drew'),
  $$select count(*) from public.earnings$$, '0');
select t.run('money: driver edits earnings', 'block', t.id('dana'),
  $$update public.earnings set net_amount = 999999 where driver_id = t.id('dana')$$);
select t.run('money: driver inserts earnings', 'block', t.id('dana'),
  $$insert into public.earnings (driver_id, ride_id, gross_amount, net_amount) values (t.id('dana'), t.id('ride1'), 5, 5)$$);
select t.run('money: passenger edits payment', 'block', t.id('pat'),
  $$update public.payments set total_amount = 0 where ride_id = t.id('ride1')$$);
select t.run('money: client edits pricing', 'block', t.id('dana'),
  $$update public.pricing_config set base_fare = 0$$);
select t.eq('money: fare estimate works for signed-in users', t.id('pat'),
  $$select (total_amount > 0)::text from public.calculate_fare('economy', 3000, 400, 1)$$, 'true');

-- ===========================================================================
-- Ratings
-- ===========================================================================
select t.run('rating: rate a user who was not on the ride', 'block', t.id('pat'),
  $$insert into public.ratings (ride_id, rater_id, ratee_id, score) values (t.id('ride1'), t.id('pat'), t.id('drew'), 1)$$);
select t.run('rating: rate myself', 'block', t.id('pat'),
  $$insert into public.ratings (ride_id, rater_id, ratee_id, score) values (t.id('ride1'), t.id('pat'), t.id('pat'), 5)$$);
select t.run('rating: stranger rates the driver', 'block', t.id('eve'),
  $$insert into public.ratings (ride_id, rater_id, ratee_id, score) values (t.id('ride1'), t.id('eve'), t.id('dana'), 1)$$);
select t.run('rating: rate in someone else''s name', 'block', t.id('eve'),
  $$insert into public.ratings (ride_id, rater_id, ratee_id, score) values (t.id('ride1'), t.id('pat'), t.id('dana'), 1)$$);
select t.run('rating: passenger rates the driver', 'allow', t.id('pat'),
  $$insert into public.ratings (ride_id, rater_id, ratee_id, score) values (t.id('ride1'), t.id('pat'), t.id('dana'), 4)$$);
select t.run('rating: driver rates the passenger', 'allow', t.id('dana'),
  $$insert into public.ratings (ride_id, rater_id, ratee_id, score) values (t.id('ride1'), t.id('dana'), t.id('pat'), 5)$$);
select t.run('rating: rate the same ride twice', 'block', t.id('pat'),
  $$insert into public.ratings (ride_id, rater_id, ratee_id, score) values (t.id('ride1'), t.id('pat'), t.id('dana'), 1)$$);
insert into t.results (name, expect, pass, detail)
  select 'rating: driver average recomputed', '= 4.00 / 1', rating_avg = 4.00 and rating_count = 1,
         rating_avg || ' / ' || rating_count from public.profiles where id = t.id('dana');

-- ===========================================================================
-- Cancellation
-- ===========================================================================
select t.run('cancel: passenger requests another ride', 'allow', t.id('pat'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point, vehicle_class, offered_fare)
    values (t.id('pat'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900), 'economy', 700)$$);
insert into t.ids select 'ride2', id from public.rides where passenger_id = t.id('pat') and status = 'requested';
select t.run('cancel: driver bids', 'allow', t.id('dana'),
  $$select public.submit_bid(t.id('ride2'), 700)$$);
insert into t.ids select 'offer2', id from public.ride_offers where ride_id = t.id('ride2');
select t.eq('cancel: passenger accepts', t.id('pat'),
  $$select public.accept_bid(t.id('offer2'))::text$$, 'true');
select t.run('cancel: stranger cancels the ride', 'block', t.id('eve'),
  $$update public.rides set status = 'cancelled' where id = t.id('ride2')$$);
select t.run('cancel: passenger cancels (claims the driver did it)', 'allow', t.id('pat'),
  $$update public.rides set status = 'cancelled', cancelled_by = 'driver' where id = t.id('ride2')$$);
insert into t.results (name, expect, pass, detail)
  select 'cancel: recorded as passenger, driver freed, offer closed, driver notified', 'allow',
         r.cancelled_by = 'passenger' and r.cancelled_at is not null and d.status = 'online'
           and o.status = 'cancelled'
           and exists (select 1 from public.notifications n where n.user_id = t.id('dana') and n.type = 'ride_cancelled'),
         r.cancelled_by || ' / ' || d.status || ' / ' || o.status
    from public.rides r, public.drivers d, public.ride_offers o
   where r.id = t.id('ride2') and d.id = t.id('dana') and o.id = t.id('offer2');
select t.run('cancel: cancelled ride cannot be revived', 'block', t.id('pat'),
  $$update public.rides set status = 'requested' where id = t.id('ride2')$$);

-- driver-side cancel
select t.run('cancel: passenger requests a third ride', 'allow', t.id('pat'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point, vehicle_class, offered_fare)
    values (t.id('pat'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900), 'economy', 700)$$);
insert into t.ids select 'ride3', id from public.rides where passenger_id = t.id('pat') and status = 'requested';
select t.run('cancel: driver bids again', 'allow', t.id('dana'),
  $$select public.submit_bid(t.id('ride3'), 700)$$);
insert into t.ids select 'offer3', id from public.ride_offers where ride_id = t.id('ride3');
select t.eq('cancel: passenger accepts again', t.id('pat'),
  $$select public.accept_bid(t.id('offer3'))::text$$, 'true');
select t.run('cancel: driver on a trip cannot bid elsewhere', 'block', t.id('dana'),
  $$select public.submit_bid(t.id('ride1'), 700)$$);
select t.run('cancel: driver cancels before pickup', 'allow', t.id('dana'),
  $$update public.rides set status = 'cancelled' where id = t.id('ride3')$$);
insert into t.results (name, expect, pass, detail)
  select 'cancel: recorded as driver, passenger notified', 'allow',
         r.cancelled_by = 'driver'
           and exists (select 1 from public.notifications n where n.user_id = t.id('pat') and n.type = 'ride_cancelled'),
         r.cancelled_by::text
    from public.rides r where r.id = t.id('ride3');

-- ===========================================================================
-- Suspended accounts
-- ===========================================================================
update public.profiles set status = 'suspended' where id in (t.id('quinn'), t.id('drew'));
update public.drivers set status = 'offline' where id = t.id('drew');
select t.run('suspended: passenger requests a ride', 'block', t.id('quinn'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point, offered_fare)
    values (t.id('quinn'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900), 500)$$);
select t.run('suspended: driver goes online', 'block', t.id('drew'),
  $$update public.drivers set status = 'online' where id = t.id('drew')$$);
update public.profiles set status = 'active' where id in (t.id('quinn'), t.id('drew'));

-- ===========================================================================
-- Other tables
-- ===========================================================================
select t.run('saved place: add my own', 'allow', t.id('pat'),
  $$insert into public.saved_locations (user_id, label, address, point) values (t.id('pat'), 'Home', '1 Main St', t.pt(-122.41, 37.77))$$);
select t.run('saved place: add one for another user', 'block', t.id('eve'),
  $$insert into public.saved_locations (user_id, label, address, point) values (t.id('pat'), 'Trap', 'x', t.pt(-122.41, 37.77))$$);
select t.eq('saved place: stranger reads none', t.id('eve'),
  $$select count(*) from public.saved_locations$$, '0');
select t.run('saved place: delete my own', 'allow', t.id('pat'),
  $$delete from public.saved_locations where user_id = t.id('pat')$$);
select t.run('report: participant reports own ride', 'allow', t.id('pat'),
  $$insert into public.ride_reports (ride_id, reporter_id, category, description) values (t.id('ride1'), t.id('pat'), 'safety', 'test')$$);
select t.run('report: stranger reports a ride they were not on', 'block', t.id('eve'),
  $$insert into public.ride_reports (ride_id, reporter_id, category, description) values (t.id('ride1'), t.id('eve'), 'spam', 'x')$$);
select t.run('notification: client forges a notification', 'block', t.id('eve'),
  $$insert into public.notifications (user_id, type, title, body) values (t.id('pat'), 'system', 'Hi', 'phish')$$);
select t.eq('notification: user reads only their own', t.id('eve'),
  $$select count(*) from public.notifications$$, '0');
select t.eq('admin: real admin can read every profile', t.id('root'),
  $$select (count(*) >= 8)::text from public.profiles$$, 'true');

-- ===========================================================================
-- Avatars (storage)
-- ===========================================================================
select t.run('avatar: upload into my own folder', 'allow', t.id('pat'),
  $$insert into storage.objects (bucket_id, name, owner) values ('avatars', t.id('pat') || '/avatar.jpg', t.id('pat'))$$);
select t.run('avatar: upload into another user''s folder', 'block', t.id('eve'),
  $$insert into storage.objects (bucket_id, name, owner) values ('avatars', t.id('pat') || '/evil.jpg', t.id('eve'))$$);
select t.run('avatar: overwrite another user''s file', 'block', t.id('eve'),
  $$update storage.objects set owner = t.id('eve') where name = t.id('pat') || '/avatar.jpg'$$);
select t.run('avatar: delete another user''s file', 'block', t.id('eve'),
  $$delete from storage.objects where name = t.id('pat') || '/avatar.jpg'$$);

-- ===========================================================================
-- Account deletion
-- ===========================================================================
select t.run('delete account: not signed in', 'block', null,
  $$select public.delete_my_account()$$);
select t.run('delete account: refused while a ride is live', 'allow', t.id('quinn'),
  $$insert into public.rides (passenger_id, pickup_address, pickup_point, dropoff_address, dropoff_point, offered_fare)
    values (t.id('quinn'), 'A', t.pt(-122.4194, 37.7749), 'B', t.pt(-122.4000, 37.7900), 500)$$);
select t.run('delete account: refused while a ride is live (the call)', 'block', t.id('quinn'),
  $$select public.delete_my_account()$$);
select t.run('delete account: passenger with ride history deletes', 'allow', t.id('pat'),
  $$select public.delete_my_account()$$);
insert into t.results (name, expect, pass, detail)
  select 'delete account: user gone, driver keeps the trip and earnings', 'allow',
         not exists (select 1 from auth.users where id = t.id('pat'))
           and not exists (select 1 from public.profiles where id = t.id('pat'))
           and (select passenger_id is null and driver_id = t.id('dana') from public.rides where id = t.id('ride1'))
           and (select count(*) = 1 from public.earnings where driver_id = t.id('dana')),
         (select count(*)::text from public.rides where driver_id = t.id('dana'));
insert into t.results (name, expect, pass, detail)
  select 'delete account: other users are untouched', '= 7', count(*) = 7, count(*)::text from auth.users;
