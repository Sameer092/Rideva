-- =============================================================================
-- Fallback used ONLY when the test database has no PostGIS (run.sh detects it).
-- Implements the handful of PostGIS names the migrations use on top of the
-- built-in `point` type, so the security rules can still be exercised.
-- Distances are haversine metres, close enough for behaviour tests.
-- CI runs the same tests against real PostGIS.
-- =============================================================================

create domain public.geography as point;
create domain public.geometry  as point;

create or replace function public.st_makepoint(double precision, double precision)
returns point language sql immutable as $$ select point($1, $2) $$;

create or replace function public.st_setsrid(point, integer)
returns point language sql immutable as $$ select $1 $$;

create or replace function public.st_x(point) returns double precision
language sql immutable as $$ select $1[0] $$;

create or replace function public.st_y(point) returns double precision
language sql immutable as $$ select $1[1] $$;

create or replace function public.st_distance(a point, b point) returns double precision
language sql immutable as $$
  select 2 * 6371000 * asin(least(1, sqrt(
    power(sin(radians(b[1] - a[1]) / 2), 2) +
    cos(radians(a[1])) * cos(radians(b[1])) * power(sin(radians(b[0] - a[0]) / 2), 2)
  )));
$$;

create or replace function public.st_dwithin(a point, b point, r double precision) returns boolean
language sql immutable as $$ select public.st_distance(a, b) <= r $$;
