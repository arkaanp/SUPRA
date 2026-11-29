WITH due AS (
    SELECT r.*, o.label AS origin, d.label AS destination,
           o.latitude AS lat1, o.longitude AS lon1, d.latitude AS lat2, d.longitude AS lon2,
           slot.departure
    FROM routine_trips r
    JOIN saved_places o ON (o.user_id, o.id) = (r.user_id, r.origin_id)
    JOIN saved_places d ON (d.user_id, d.id) = (r.user_id, r.destination_id)
    CROSS JOIN generate_series(-1, 1) AS day_offset(n)
    CROSS JOIN LATERAL (SELECT (now() AT TIME ZONE r.timezone)::date + n AS day) local
    CROSS JOIN LATERAL (SELECT (day + make_interval(mins => r.departure_minute))
                                  AT TIME ZONE r.timezone AS departure) slot
    WHERE r.enabled AND ($1::uuid IS NULL OR r.user_id = $1)
      AND extract(isodow FROM day)::int - 1 = ANY(r.weekdays)
      AND departure >= r.created_at
      AND now() >= departure - make_interval(mins => r.lead_minutes)
      AND now() < departure + interval '4 hours'
), started AS (
    INSERT INTO trips (user_id, name, start_location, destination, planned_departure,
                       confirmed_at, active_until, transport_mode, scheduled_routine_id,
                       start_latitude, start_longitude, destination_latitude, destination_longitude)
    SELECT user_id, label, origin, destination, departure, departure, departure + interval '4 hours',
           mode, id, lat1, lon1, lat2, lon2 FROM due WHERE departure <= now()
    ON CONFLICT (scheduled_routine_id, planned_departure) WHERE scheduled_routine_id IS NOT NULL DO NOTHING
)
INSERT INTO notifications(user_id,title,message_body,severity,event_key,context)
SELECT user_id, 'Jadwal perjalanan: ' || label,
       origin || ' → ' || destination || ' · ' || to_char(departure AT TIME ZONE timezone,'HH24:MI') || ' WIB',
       'low', 'routine:' || id || ':' || extract(epoch FROM departure)::bigint,
       jsonb_build_object('rule','routine','expires_at',departure + interval '4 hours')
FROM due WHERE alerts_enabled
ON CONFLICT(user_id,event_key) WHERE event_key IS NOT NULL DO NOTHING
