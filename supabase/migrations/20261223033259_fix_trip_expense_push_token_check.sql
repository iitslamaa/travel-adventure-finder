-- PostgreSQL's regexp repetition limit is 255. Validate token length
-- separately rather than using an invalid {32,256} quantifier.
alter table public.trip_expense_push_devices
    drop constraint trip_expense_push_devices_token_check,
    add constraint trip_expense_push_devices_token_check
        check (length(token) between 32 and 256 and token ~ '^[a-f0-9]+$');
