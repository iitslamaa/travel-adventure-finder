-- Per-installation APNs registrations. Clients cannot read other users' tokens.
create table public.trip_expense_push_devices (
    token text primary key check (token ~ '^[a-f0-9]{32,256}$'),
    user_id uuid not null references auth.users(id) on delete cascade,
    environment text not null check (environment in ('sandbox', 'production')),
    updated_at timestamptz not null default now()
);
alter table public.trip_expense_push_devices enable row level security;
revoke all on public.trip_expense_push_devices from anon, authenticated;
grant all on public.trip_expense_push_devices to service_role;

create function public.register_trip_expense_push_device(p_token text, p_environment text)
returns void language plpgsql security definer set search_path = '' as $$
begin
    if auth.uid() is null then raise exception 'Not authenticated'; end if;
    insert into public.trip_expense_push_devices(token, user_id, environment)
    values (p_token, auth.uid(), p_environment)
    on conflict (token) do update set user_id = excluded.user_id,
        environment = excluded.environment, updated_at = now();
end;
$$;
revoke all on function public.register_trip_expense_push_device(text,text) from public;
grant execute on function public.register_trip_expense_push_device(text,text) to authenticated;

create function public.unregister_trip_expense_push_device(p_token text)
returns void language sql security definer set search_path = '' as $$
    delete from public.trip_expense_push_devices where token = p_token and user_id = auth.uid();
$$;
revoke all on function public.unregister_trip_expense_push_device(text) from public;
grant execute on function public.unregister_trip_expense_push_device(text) to authenticated;

-- Durable, idempotent queue: the collaboration RPC writes a copy for every
-- group member; only new expense IDs on the recipient's existing copy notify.
create table public.trip_expense_push_events (
    id uuid primary key default gen_random_uuid(),
    recipient_id uuid not null references auth.users(id) on delete cascade,
    actor_id uuid not null references auth.users(id) on delete cascade,
    trip_id uuid not null,
    expense_id text not null,
    message text not null,
    avatar_url text,
    created_at timestamptz not null default now(),
    claimed_at timestamptz,
    delivered_at timestamptz,
    unique(recipient_id, trip_id, expense_id)
);
alter table public.trip_expense_push_events enable row level security;
revoke all on public.trip_expense_push_events from anon, authenticated;
grant all on public.trip_expense_push_events to service_role;
create index trip_expense_push_pending on public.trip_expense_push_events(created_at) where delivered_at is null;

create table public.trip_expense_push_deliveries (
    event_id uuid not null references public.trip_expense_push_events(id) on delete cascade,
    token text not null,
    primary key(event_id, token)
);
alter table public.trip_expense_push_deliveries enable row level security;
revoke all on public.trip_expense_push_deliveries from anon, authenticated;
grant all on public.trip_expense_push_deliveries to service_role;

create function public.enqueue_trip_expense_push() returns trigger
language plpgsql security definer set search_path = '' as $$
declare
    actor uuid := auth.uid();
    actor_name text;
    actor_avatar text;
    expense jsonb;
begin
    -- On initial sharing, old expenses are history, not new notifications.
    if actor is null or actor = new.user_id or
        jsonb_typeof(new.trip_data->'expenses') is distinct from 'array' or
        not (lower(coalesce(old.trip_data->>'ownerId','')) = actor::text or exists (
            select 1 from jsonb_array_elements_text(case when jsonb_typeof(old.trip_data->'friendIds') = 'array'
                then old.trip_data->'friendIds' else '[]'::jsonb end) friend
            where lower(friend) = actor::text
        )) then
        return new;
    end if;
    select coalesce(nullif(trim(p.first_name), ''), nullif(trim(p.full_name), ''), nullif(trim(p.username), ''), 'A traveler'),
        p.avatar_url into actor_name, actor_avatar from public.profiles p where p.id = actor;
    for expense in select value from jsonb_array_elements(new.trip_data->'expenses') loop
        if nullif(expense->>'id', '') is null or exists (
            select 1 from jsonb_array_elements(
                case when jsonb_typeof(old.trip_data->'expenses') = 'array'
                    then old.trip_data->'expenses' else '[]'::jsonb end
            ) previous where lower(previous->>'id') = lower(expense->>'id')
        ) then continue; end if;
        insert into public.trip_expense_push_events(recipient_id, actor_id, trip_id, expense_id, message, avatar_url)
        values (new.user_id, actor, new.trip_id, lower(expense->>'id'),
            left(coalesce(actor_name,'A traveler'), 80) || ' added ' ||
            left(coalesce(nullif(expense->>'title',''), 'an expense'), 130) || ' to ' ||
            left(coalesce(nullif(new.trip_data->>'title',''), 'your group trip'), 100),
            actor_avatar)
        on conflict (recipient_id, trip_id, expense_id) do nothing;
    end loop;
    return new;
end;
$$;
revoke all on function public.enqueue_trip_expense_push() from public;
create trigger enqueue_trip_expense_push after update of trip_data on public.user_trip_plans
for each row when (old.trip_data is distinct from new.trip_data)
execute function public.enqueue_trip_expense_push();

-- Worker lease prevents overlapping cron executions from sending the same event.
create function public.claim_trip_expense_push_events(p_limit integer default 30)
returns setof public.trip_expense_push_events language sql security definer set search_path = '' as $$
    update public.trip_expense_push_events e set claimed_at = now()
    where e.id in (
        select q.id from public.trip_expense_push_events q
        where q.delivered_at is null
          and q.created_at > now() - interval '7 days'
          and (q.claimed_at is null or q.claimed_at < now() - interval '5 minutes')
        order by q.created_at limit greatest(1, least(p_limit,100)) for update skip locked
    ) returning e.*;
$$;
revoke all on function public.claim_trip_expense_push_events(integer) from public;
grant execute on function public.claim_trip_expense_push_events(integer) to service_role;

-- In-app notification center. The recipient can read/mark only their own
-- events through these narrow RPCs; the APNs delivery queue remains private.
alter table public.trip_expense_push_events add column read_at timestamptz;
create index trip_expense_inbox_recipient on public.trip_expense_push_events(recipient_id, created_at desc);

create function public.list_trip_expense_inbox()
returns table(id uuid, trip_id uuid, message text, avatar_url text, read_at timestamptz, created_at timestamptz)
language sql stable security definer set search_path = '' as $$
    select e.id, e.trip_id, e.message, e.avatar_url, e.read_at, e.created_at
    from public.trip_expense_push_events e
    where e.recipient_id = auth.uid()
      and exists (select 1 from public.user_trip_plans t
                  where t.user_id = auth.uid() and t.trip_id = e.trip_id)
    order by e.created_at desc limit 100;
$$;
revoke all on function public.list_trip_expense_inbox() from public;
grant execute on function public.list_trip_expense_inbox() to authenticated;

create function public.mark_trip_expense_inbox_read(p_event_id uuid)
returns void language sql security definer set search_path = '' as $$
    update public.trip_expense_push_events set read_at = coalesce(read_at, now())
    where id = p_event_id and recipient_id = auth.uid();
$$;
revoke all on function public.mark_trip_expense_inbox_read(uuid) from public;
grant execute on function public.mark_trip_expense_inbox_read(uuid) to authenticated;
