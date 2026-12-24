-- Supabase may grant explicit privileges to API roles by default. Revoking
-- PUBLIC alone does not revoke these role-specific grants.
revoke execute on function public.claim_trip_expense_push_events(integer) from public, anon, authenticated;
revoke execute on function public.enqueue_trip_expense_push() from public, anon, authenticated;
revoke execute on function public.register_trip_expense_push_device(text,text) from public, anon;
revoke execute on function public.unregister_trip_expense_push_device(text) from public, anon;
revoke execute on function public.list_trip_expense_inbox() from public, anon;
revoke execute on function public.mark_trip_expense_inbox_read(uuid) from public, anon;
