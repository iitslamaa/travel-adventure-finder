-- Keep the cron's worker credential entirely inside Vault. No application or
-- deployer needs to copy a bearer secret out of the database.
select vault.create_secret(
    replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
    'trip_expense_push_worker_secret',
    'Private authorization for the expense push cron worker'
)
where not exists (select 1 from vault.secrets where name = 'trip_expense_push_worker_secret');

create function public.authorize_trip_expense_push_worker(p_secret text)
returns boolean language sql stable security definer set search_path = '' as $$
    select exists (
        select 1 from vault.decrypted_secrets s
        where s.name = 'trip_expense_push_worker_secret'
          and s.decrypted_secret = p_secret
    );
$$;
revoke all on function public.authorize_trip_expense_push_worker(text) from public, anon, authenticated;
grant execute on function public.authorize_trip_expense_push_worker(text) to service_role;
