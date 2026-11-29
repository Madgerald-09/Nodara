# NODARA production drift review

**Project:** `tpoxqdgbwichiikygndw`  
**Environment:** production  
**Review date:** 2026-11-29  
**Scope:** schema reconciliation, reviewed payment repair, expiry scheduling, and deployment verification. No Paystack or Solana transaction was submitted.

## Actions completed

- Deployed the five locally corrected Solana Devnet functions after explicit user approval: `verify-solana-check-in`, `verify-solana-ticket`, `verify-solana-transfer`, `claim-transferred-ticket`, and `reconcile-solana-tickets`.
- Confirmed each is ACTIVE at the next deployed version (version 10 for the four verifier/claim functions; version 8 for reconciliation). JWT verification remains enabled.
- The corrected Devnet genesis hash is in the five Edge Functions and five corresponding frontend services. This fixes the previous cluster guard, but does not establish that a real ticket operation succeeds.
- Applied only the new migration `202611290002_production_payment_drift_repair.sql` after its dry run showed it was the sole pending version. The remote migration ledger now records it as applied.
- Applied `202611290003_schedule_payment_reservation_expiry.sql`; the named one-minute cron job is active and its first production run succeeded.
- Verified in production that all six payment/expiry tables exist, have RLS enabled, and deny anon/authenticated table access. Service role has the required table privileges.
- Verified payment RPC signatures, SECURITY DEFINER/search_path settings, role grants, and the trusted-finalizer branch in `prepare_booking()`.
- A rollback-only payment smoke test on a disposable database restored from the sanitized production schema passed: create payment attempt, persist checkout URL, finalize trusted payment, confirm booking, issue exactly one ticket.
- No admin allowlist write, Paystack transaction, or Solana transaction was run.

## Migration ledger versus actual objects

`supabase migration list --remote` reports every local version as applied, now through `202611290003`. The ledger previously claimed all versions through `202611290001` were applied even while production objects were missing.

### Missing tables confirmed by the catalog

The initial comparison found 20 missing tables. The payment repair restored six; these 14 remain absent:

`account_deletion_requests`, `ai_provider_rate_limits`, `community_announcement_history`, `community_announcements`, `community_event_highlights`, `community_public_info`, `event_collection_items`, `event_collections`, `notification_deliveries`, `notification_preferences`, `notifications`, `platform_moderators`, `platform_report_actions`, and `platform_reports`.

Confirmed present after the repair: the six payment/expiry tables above, plus `booking_items`, `bookings`, `communities`, `community_members`, `event_review_history`, `event_revisions`, `events`, `platform_admins`, `profiles`, `saved_events`, `solana_reconciliation_audit`, `solana_reconciliation_runs`, `ticket_checkin_history`, `ticket_transfer_history`, `ticket_types`, and `tickets`. RLS is enabled on each of the six newly restored tables. This does not assert that each other table's policies, constraints, indexes, grants, and triggers match its migration.

The production `events` table currently includes `source_url` (58 columns were returned in the live column query). The earlier report of that column being absent is stale; do not add it again based on that report.

### Missing function names confirmed by the catalog

The initial audit found 41 missing function names. The payment repair restored 11; the following 30 remain missing:

- **Payments and refunds:** none of the audited payment RPCs remain missing.
- **Collections:** `remove_unsaved_event_from_collections`.
- **Privacy and moderation:** `cancel_account_deletion`, `is_platform_moderator`, `request_account_deletion`, `review_platform_report`, `submit_platform_report`.
- **Community information:** `archive_community_announcement`, `can_manage_community`, `create_community_announcement`, `edit_community_announcement`, `publish_community_announcement`, `publish_due_community_announcements`, `save_community_public_info`, `schedule_community_announcement`, `set_community_event_highlight`.
- **Notifications:** `claim_notification_email_batch`, `enqueue_due_event_reminders`, `enqueue_user_notification`, `finish_notification_email_delivery`, `notify_booking_state_change`, `notify_community_announcement`, `notify_event_change`, `notify_payment_state_change`, `notify_refund_state_change`, `notify_ticket_issued`, `notify_ticket_owner_or_status_change`, `set_notification_preferences`.
- **Analytics and AI limits:** `get_organiser_analytics`, `consume_ai_provider_request`.
- **Ticketing:** `create_default_ticket_type`.

Some migration files refer to the same missing object in multiple versions because they alter or replace earlier definitions. Reconciliation must use the latest intended definition in migration order, not duplicate every historical statement.

## Migration-to-gap map

| Migration | Relevant observed gap |
|---|---|
| `202611240002_payments_foundation.sql` | Restored by `202611290002_production_payment_drift_repair.sql`: payment tables, finalizer, timestamp function, and booking finalization guard. |
| `202611260002_ticketing.sql` | Missing `create_default_ticket_type`; ticket tables themselves are present. |
| `202611270003_payment_reservation_expiry.sql` | Expiry run/item tables and RPC restored by `202611290002`; recurring job enabled by `202611290003`. |
| `202611270004_paystack_refunds.sql` | Refund items and refund workflow RPCs restored by `202611290002`. |
| `202611270005_payment_initialization_race_guards.sql` | Server-side payment initialization RPCs restored by `202611290002`. |
| `202611270009_personal_event_collections.sql` | Both collection tables and their saved-event cleanup function are missing. |
| `202611270010_privacy_account_safety.sql` | Moderator, report/action, and account-deletion tables plus their RPCs are missing. |
| `202611270011_moderated_community_information.sql` | Community information/announcement/highlight tables and management RPCs are missing. |
| `202611270012_notifications.sql` | Notification tables and delivery/queue RPCs are missing. |
| `202611270013_organiser_analytics.sql` | Organiser analytics RPC is missing. |
| `202611270014_phase12_ai_discovery.sql` | AI provider rate-limit table/RPC are missing. |
| `202611290002_production_payment_drift_repair.sql` | Applied; restores the missing Paystack payment, refund, and expiry schema/RPCs. |
| `202611290003_schedule_payment_reservation_expiry.sql` | Applied; enables `pg_cron` and schedules reservation expiry each minute. |

Migration `202611270008_social_ecosystem.sql` was not used to restore anything and must not be replayed. `notifications` is defined by the later transactional-notification migration; any restoration must use that schema only, not the paused social migration.

## Known mismatches and unresolved checks

- The production 11-argument `record_verified_ticket_checkin` body lacks the NULL-compatible comparison between stored `solana_transfer_count` and the independently verified `p_transfer_count`. Local migration `202611270001_checkin_transfer_count_guard.sql` contains the intended guard, but its effect is not present in the live body.
- The legacy 9-argument check-in overload remains. The catalog shows service-role-only execute grants and no catalog dependencies. Local migrations 006/007 intended its removal. Those facts do not prove that no external client or operator script calls it, so this review does not drop it.
- The existing reconciliation and transfer/check-in RPC security properties were reviewed in the prior catalog report for the listed functions; this new table/function-existence inventory does not prove every production function definition or ACL across migrations 001–014 and 016–029 matches local source.
- The local `supabase db diff --from migrations --to remote` check failed while building its shadow schema at migration `202611260007_solana_reconciliation.sql` (`apply_solana_ticket_reconciliation`, statement 21). It made no production changes. Until the local parser issue is separately resolved and a staging clone exists, that diff cannot validate the proposed restoration.
- The admin allowlist table exists and contains one row (count only; no user identity was retrieved). The intended signed-in admin account cannot be matched from this server-side session. Do not add an unknown or guessed account.

## Repair disposition

The payment-only repair is implemented in `202611290002_production_payment_drift_repair.sql` and has been applied after the CLI dry run showed it was the only pending migration. It restores final definitions from migrations 002, 003, 004, and 005, with a preflight that aborts if target objects already exist or required booking/ticket dependencies differ. It does not replay or reference migration 008.

`202611290003_schedule_payment_reservation_expiry.sql` enables Supabase Cron and installs one named job. The job is active under `postgres`, and its first recorded run succeeded. Supabase documents the `pg_cron` extension setup and named `cron.schedule(job_name, schedule, command)` jobs ([Supabase Cron install](https://supabase.com/docs/guides/cron/install), [pg_cron documentation](https://github.com/citusdata/pg_cron)).

The broader schema drift remains. Prepare separate repairs only after collecting full production definitions, grants, policies, constraints, indexes, and triggers for the other affected areas. Do not replay migration 008 or alter prior migration files.

## Admin access

One allowlist entry exists. If `/admin` still denies the intended operator, compare the logged-in account against that existing entry in Supabase as a trusted operator. If it is the wrong account, add only the explicitly selected `auth.users.id` through the approved operator workflow. Do not share the ID in chat. The local Vercel SPA rewrite for `/admin` exists; the hosted Vercel deployment will not use it until the branch containing `vercel.json` is pushed and redeployed.

## Verification and limitations

- Frontend: `npm test` passed (18/18 files), `npm run lint` passed, `npm run build` passed, `git diff --check` passed.
- Edge Function deployment: five functions deployed and then read-only listed as ACTIVE at updated versions.
- Deno is unavailable, so Deno tests did not run. Supabase's server-side bundling succeeded during deployment.
- The payment repair executed atomically against a disposable PostgreSQL instance restored from the sanitized production schema snapshot, then was applied to production. Production catalog verification passed. The local rollback-only payment lifecycle smoke test passed.
- The cron migration's named-job creation and repeat-run behavior passed a local schema-mock check; production confirms the job is active and its first run succeeded (`1 row`).
- Existing pgTAP suites could not be run because pgTAP is not installed in the local PostgreSQL environment. No production payment rows, Paystack transactions, or Solana transactions were created.
- Production `pg_cron` is enabled. The one-minute reservation expiry job is active and its first run succeeded.
- No live authenticated checkout request was made. Confirm `PAYSTACK_SECRET_KEY` is a test key in Supabase secrets; never share it. Retry with a new paid booking if the existing reservation has expired.
- Firecrawl remains cache-only. ElevenLabs secret names are absent in the project configuration observed previously. Provider integrations therefore are not all live-ready.
