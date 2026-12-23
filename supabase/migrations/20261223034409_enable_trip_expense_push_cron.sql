-- Cron is used for scheduled push dispatch after APNs configuration.
-- The project-specific job is provisioned separately and activated only
-- after testing the environment's Apple credentials.
create extension if not exists pg_cron;
