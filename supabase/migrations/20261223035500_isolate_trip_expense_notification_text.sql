-- The notification sentence is English; isolate names and titles so mixed
-- Arabic/Hebrew and Latin text cannot reorder the surrounding sentence.
create or replace function public.enqueue_trip_expense_push() returns trigger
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
            U&'\2066' || U&'\2068' || left(coalesce(actor_name,'A traveler'), 80) || U&'\2069' || ' added ' ||
            U&'\2068' || left(coalesce(nullif(expense->>'title',''), 'an expense'), 130) || U&'\2069' || ' to ' ||
            U&'\2068' || left(coalesce(nullif(new.trip_data->>'title',''), 'your group trip'), 100) || U&'\2069' || U&'\2069',
            actor_avatar)
        on conflict (recipient_id, trip_id, expense_id) do nothing;
    end loop;
    return new;
end;
$$;
