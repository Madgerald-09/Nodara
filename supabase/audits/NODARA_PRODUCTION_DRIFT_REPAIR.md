# NODARA production drift review

**Project:** `tpoxqdgbwichiikygndw`  
**Environment:** production  
**Review date:** 2026-11-29  
**Scope:** read-only schema reconciliation and deployment verification; no migration was applied.

## Actions completed

- Deployed the five locally corrected Solana Devnet functions after explicit user approval: `verify-solana-check-in`, `verify-solana-ticket`, `verify-solana-transfer`, `claim-transferred-ticket`, and `reconcile-solana-tickets`.
- Confirmed each is ACTIVE at the next deployed version (version 10 for the four verifier/claim functions; version 8 for reconciliation). JWT verification remains enabled.
- The corrected Devnet genesis hash is in the five Edge Functions and five corresponding frontend services. This fixes the previous cluster guard, but does not establish that a real ticket operation succeeds.
- No migration, SQL repair, admin allowlist write, payment, or Solana transaction was run.

## Migration ledger versus actual objects

`supabase migration list --remote` reports every local version as applied, through `202611290001`. There are no pending versions. The ledger therefore cannot be used to recover production: a read-only catalog comparison found substantial missing objects despite those rows being present.

### Missing tables confirmed by the catalog

The following 20 of 36 expected public tables were absent:

`account_deletion_requests`, `ai_provider_rate_limits`, `booking_reservation_expiry_items`, `booking_reservation_expiry_runs`, `community_announcement_history`, `community_announcements`, `community_event_highlights`, `community_public_info`, `event_collection_items`, `event_collections`, `notification_deliveries`, `notification_preferences`, `notifications`, `payment_refund_items`, `payment_refunds`, `payment_webhook_events`, `payments`, `platform_moderators`, `platform_report_actions`, and `platform_reports`.

Confirmed present in the audited set: `booking_items`, `bookings`, `communities`, `community_members`, `event_review_history`, `event_revisions`, `events`, `platform_admins`, `profiles`, `saved_events`, `solana_reconciliation_audit`, `solana_reconciliation_runs`, `ticket_checkin_history`, `ticket_transfer_history`, `ticket_types`, and `tickets`. RLS was enabled on each present table in the table-existence audit. This statement does not assert that each table's policies, constraints, indexes, grants, and triggers match its migration.

The production `events` table currently includes `source_url` (58 columns were returned in the live column query). The earlier report of that column being absent is stale; do not add it again based on that report.

### Missing function names confirmed by the catalog

There are 41 expected function names with zero overloads in the live function audit:

- **Payments and refunds:** `finalize_verified_payment`, `payments_updated_at`, `expire_expired_payment_reservations`, `fail_unsubmitted_paystack_refund`, `finalize_verified_paystack_refund`, `get_event_attendee_refunds`, `guard_ticket_refund_reservation`, `record_paystack_refund_initiation`, `request_paystack_refund`, `create_pending_paystack_payment`, `save_paystack_initialization`.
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
| `202611240002_payments_foundation.sql` | `payments`, `payment_webhook_events`, `payment_refunds`; missing `finalize_verified_payment` and payment timestamp function. |
| `202611260002_ticketing.sql` | Missing `create_default_ticket_type`; ticket tables themselves are present. |
| `202611270003_payment_reservation_expiry.sql` | Missing expiry run/item tables and expiry RPC. |
| `202611270004_paystack_refunds.sql` | Missing refund items and refund workflow RPCs; it also extends the missing payment/refund foundation. |
| `202611270005_payment_initialization_race_guards.sql` | Missing server-side payment initialization RPCs. |
| `202611270009_personal_event_collections.sql` | Both collection tables and their saved-event cleanup function are missing. |
| `202611270010_privacy_account_safety.sql` | Moderator, report/action, and account-deletion tables plus their RPCs are missing. |
| `202611270011_moderated_community_information.sql` | Community information/announcement/highlight tables and management RPCs are missing. |
| `202611270012_notifications.sql` | Notification tables and delivery/queue RPCs are missing. |
| `202611270013_organiser_analytics.sql` | Organiser analytics RPC is missing. |
| `202611270014_phase12_ai_discovery.sql` | AI provider rate-limit table/RPC are missing. |

Migration `202611270008_social_ecosystem.sql` was not used to restore anything and must not be replayed. `notifications` is defined by the later transactional-notification migration; any restoration must use that schema only, not the paused social migration.

## Known mismatches and unresolved checks

- The production 11-argument `record_verified_ticket_checkin` body lacks the NULL-compatible comparison between stored `solana_transfer_count` and the independently verified `p_transfer_count`. Local migration `202611270001_checkin_transfer_count_guard.sql` contains the intended guard, but its effect is not present in the live body.
- The legacy 9-argument check-in overload remains. The catalog shows service-role-only execute grants and no catalog dependencies. Local migrations 006/007 intended its removal. Those facts do not prove that no external client or operator script calls it, so this review does not drop it.
- The existing reconciliation and transfer/check-in RPC security properties were reviewed in the prior catalog report for the listed functions; this new table/function-existence inventory does not prove every production function definition or ACL across migrations 001–014 and 016–029 matches local source.
- The local `supabase db diff --from migrations --to remote` check failed while building its shadow schema at migration `202611260007_solana_reconciliation.sql` (`apply_solana_ticket_reconciliation`, statement 21). It made no production changes. Until the local parser issue is separately resolved and a staging clone exists, that diff cannot validate the proposed restoration.
- The admin allowlist table exists and contains one row (count only; no user identity was retrieved). The intended signed-in admin account cannot be matched from this server-side session. Do not add an unknown or guessed account.

## Safe repair disposition

**No executable repair migration is included in this review.** Recreating the confirmed-absent tables and functions is plausible, but a safe production repair also needs a complete comparison of each existing dependent table's constraints, indexes, triggers, policies, grants, columns, and function signatures/definitions. The current existence audit does not establish all of those. Several restored functions attach triggers to existing tables and alter payment/ticket/event behavior; deploying them without validating those dependencies could duplicate triggers, break booking flows, or weaken RLS.

The repair should be a new, uniquely versioned, additive migration after `202611290001`, tested on a production clone. It should:

1. Restore only confirmed-absent tables from the final intended definitions, in dependency order, with RLS, grants, policies, constraints, and indexes from their originating migrations.
2. Restore only absent RPCs, using the latest definition and exact signatures; preserve service-role-only authorization and safe `search_path` settings.
3. Add missing triggers only after checking by name and target table; do not duplicate existing triggers.
4. Add the transfer-count equality guard to the 11-argument check-in RPC, accepting a NULL stored count and rejecting a non-NULL mismatch; preserve the existing ownership, idempotency, program, network, PDA, and status checks.
5. Decide legacy 9-argument overload removal only after checking external callers. Do not grant client execution.
6. Run migration tests, full catalog comparison, RLS/ACL tests, and payment/ticket flow tests on staging before asking for production application approval.

Do not run `supabase db push` to repair this state. It sees no pending versions and would not restore the missing effects. Do not alter migration history or replay 008.

## Admin access

One allowlist entry exists. If `/admin` still denies the intended operator, compare the logged-in account against that existing entry in Supabase as a trusted operator. If it is the wrong account, add only the explicitly selected `auth.users.id` through the approved operator workflow. Do not share the ID in chat. The local Vercel SPA rewrite for `/admin` exists; the hosted Vercel deployment will not use it until the branch containing `vercel.json` is pushed and redeployed.

## Verification and limitations

- Frontend: `npm test` passed (18/18 files), `npm run lint` passed, `npm run build` passed, `git diff --check` passed.
- Edge Function deployment: five functions deployed and then read-only listed as ACTIVE at updated versions.
- Deno is unavailable, so Deno tests did not run. Supabase's server-side bundling succeeded during deployment.
- No SQL repair tests, production migration, production data writes, Paystack transaction, or Solana transaction were run.
- Firecrawl remains cache-only. ElevenLabs secret names are absent in the project configuration observed previously. Provider integrations therefore are not all live-ready.
