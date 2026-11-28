-- Remove a legacy permissive policy that would OR with the approval-aware
-- policy and expose pending, declined, or unpublished events to anon users.
drop policy if exists "Allow public read access on events" on public.events;
