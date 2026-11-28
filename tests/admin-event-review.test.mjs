import test from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const migration = await readFile(new URL('../supabase/migrations/202611280001_event_approval_admin_portal.sql', import.meta.url), 'utf8')
const revisionsMigration = await readFile(new URL('../supabase/migrations/202611280002_admin_revisions_and_booking_eligibility.sql', import.meta.url), 'utf8')
const service = await readFile(new URL('../src/services/eventService.ts', import.meta.url), 'utf8')
const adminUi = await readFile(new URL('../src/pages/AdminPortal.tsx', import.meta.url), 'utf8')
const organiserUi = await readFile(new URL('../src/pages/OrganiserApp.tsx', import.meta.url), 'utf8')

test('event review migration uses explicit database-backed admin allowlisting and protected RPCs', () => {
  assert.match(migration, /create table if not exists public\.platform_admins/)
  assert.match(migration, /revoke all on public\.platform_admins from public, anon, authenticated/i)
  assert.match(migration, /public\.is_platform_admin\(\)/)
  assert.match(migration, /administrator access required/)
  assert.match(migration, /set search_path = ''/)
  assert.match(migration, /revoke all on function public\.review_event_submission\(uuid, text, text\) from public, anon/i)
})

test('organiser event mutations submit for review instead of directly publishing', () => {
  assert.match(service, /submit_event_for_review/)
  assert.match(service, /p_resubmission: true/)
  assert.match(organiserUi, /Submit for review/)
  assert.match(organiserUi, /currently being reviewed by the NODARA administration team/)
  assert.match(organiserUi, /decline_reason/)
})

test('approval workflow guards public event visibility and records decisions', () => {
  assert.match(migration, /events_public_approved_or_legacy/)
  assert.match(migration, /review_status is null or review_status='approved'/)
  assert.match(migration, /event_review_history/)
  assert.match(migration, /administrators cannot review their own event/)
  assert.match(migration, /reason required/)
  assert.match(migration, /submit approved event changes for administrator review/)
})

test('admin UI verifies access before loading private administrative data', () => {
  assert.match(adminUi, /rpc\('is_platform_admin'\)/)
  assert.match(adminUi, /if \(!supabase \|\| !isAdmin\) return/)
  assert.match(adminUi, /get_admin_event_overview/)
  assert.match(adminUi, /get_admin_organiser_summary_page/)
  assert.match(adminUi, /p_limit: pathname === '\/admin\/organisers' \? 25 : 500/)
  assert.match(revisionsMigration, /create function public\.get_admin_organiser_summary_page/)
  assert.match(revisionsMigration, /revoke all on function public\.get_admin_organiser_summaries\(\) from public, anon, authenticated/i)
})

test('approved event edits are stored as private revisions until administrator approval', () => {
  assert.match(revisionsMigration, /create table public\.event_revisions/)
  assert.match(revisionsMigration, /create or replace function public\.save_event_revision/)
  assert.match(revisionsMigration, /create or replace function public\.review_event_revision/)
  assert.match(revisionsMigration, /event_revisions_owner_or_admin_read/)
  assert.match(revisionsMigration, /status='pending_review'/)
  assert.match(revisionsMigration, /title=v_payload->>'title'/)
  assert.match(revisionsMigration, /old\.review_status='approved' or old\.review_status is null/)
  assert.match(service, /save_event_revision/)
})

test('bookable inventory and booking RPCs independently require approved or legacy events', () => {
  assert.match(revisionsMigration, /e\.status='published'\s+and \(e\.review_status is null or e\.review_status='approved'\)/)
  assert.match(revisionsMigration, /where id=p_event_id and status='published'\s+and \(review_status is null or review_status='approved'\) for update/i)
  assert.match(revisionsMigration, /Published approved ticket types are public/)
})
