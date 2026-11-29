begin;
create extension if not exists pgtap with schema extensions;
set local search_path = extensions, public;
select plan(5);

select ok(exists (
  select 1 from storage.buckets
  where id = 'event-covers' and public
    and file_size_limit = 5242880
    and allowed_mime_types @> array['image/jpeg','image/png','image/webp','image/avif']::text[]
), 'event cover bucket is public-read, type-restricted, and limited to 5 MB');

select ok(exists (
  select 1 from pg_policies
  where schemaname = 'storage' and tablename = 'objects'
    and policyname = 'nodara event covers are publicly readable'
    and 'public' = any(roles) and cmd = 'SELECT'
    and qual like '%event-covers%'
), 'public users can read event cover files');

select ok(exists (
  select 1 from pg_policies
  where schemaname = 'storage' and tablename = 'objects'
    and policyname = 'organisers upload event covers to their own folder'
    and 'authenticated' = any(roles) and cmd = 'INSERT'
    and with_check like '%auth.uid%'
), 'authenticated uploads must use the current user folder');

select ok(exists (
  select 1 from pg_policies
  where schemaname = 'storage' and tablename = 'objects'
    and policyname = 'organisers update their own event covers'
    and 'authenticated' = any(roles) and cmd = 'UPDATE'
    and qual like '%auth.uid%' and with_check like '%auth.uid%'
), 'organisers can only update files in their own folder');

select ok(exists (
  select 1 from pg_policies
  where schemaname = 'storage' and tablename = 'objects'
    and policyname = 'organisers delete their own event covers'
    and 'authenticated' = any(roles) and cmd = 'DELETE'
    and qual like '%auth.uid%'
), 'organisers can only delete files in their own folder');

select * from finish();
rollback;
