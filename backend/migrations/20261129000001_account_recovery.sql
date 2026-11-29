CREATE SCHEMA IF NOT EXISTS supra_private;
REVOKE ALL ON SCHEMA supra_private FROM PUBLIC;
CREATE TABLE supra_private.recovery_codes (
    user_id uuid PRIMARY KEY REFERENCES public.users(id) ON DELETE CASCADE,
    digest bytea NOT NULL
);
ALTER TABLE supra_private.recovery_codes ENABLE ROW LEVEL SECURITY;
