ALTER TABLE trips ADD COLUMN scheduled_routine_id UUID;
CREATE UNIQUE INDEX trips_routine_departure
    ON trips (scheduled_routine_id, planned_departure)
    WHERE scheduled_routine_id IS NOT NULL;
