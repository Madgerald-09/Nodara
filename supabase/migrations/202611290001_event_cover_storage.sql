-- Publicly readable event cover images with owner-scoped uploads.
-- Uploads are stored under <auth.uid()>/<random-name> and served as public
-- assets because published event cards and event pages are public.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'event-covers',
  'event-covers',
  true,
  5242880,
  array['image/jpeg', 'image/png', 'image/webp', 'image/avif']::text[]
)
on conflict (id) do update
set name = excluded.name,
    public = excluded.public,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

create policy "nodara event covers are publicly readable"
on storage.objects for select to public
using (bucket_id = 'event-covers');

create policy "organisers upload event covers to their own folder"
on storage.objects for insert to authenticated
with check (
  bucket_id = 'event-covers'
  and (storage.foldername(name))[1] = (select auth.uid())::text
);

create policy "organisers update their own event covers"
on storage.objects for update to authenticated
using (
  bucket_id = 'event-covers'
  and (storage.foldername(name))[1] = (select auth.uid())::text
)
with check (
  bucket_id = 'event-covers'
  and (storage.foldername(name))[1] = (select auth.uid())::text
);

create policy "organisers delete their own event covers"
on storage.objects for delete to authenticated
using (
  bucket_id = 'event-covers'
  and (storage.foldername(name))[1] = (select auth.uid())::text
);
