# Licence platform — context for Claude Code

Licence manager/tracker on Supabase. Three layers: app owner (`super_admin`) → business owner → users.
Read `docs/adl/ADL-033-supabase-phase1-licence-recording.md` first, then `README.md`.

## Where things are
- `supabase/migrations/` — DB (apply in order, A→R). `supabase/tests/foundation.sql` — SQL test suite (ends with `raise exception 'ALL TESTS PASSED (n checks)'`, i.e. it rolls back on purpose).
- `supabase/functions/{register,claim-profile,enrol-user}` — Deno Edge Functions (verify_jwt on, Google/OAuth only via JWT `amr`). `record-payment` is the exception: verify_jwt off, authenticates by API key. Tests (all pass, each rolls back): `foundation.sql`, `payments.sql`, `per_person.sql`, `register.sql`, `limits.sql`, `edition.sql`, `duplicates.sql`.
- `admin-dashboard/` — Vite + React 18 + TS dashboard, hash routing, IST dates. Installable PWA (vite-plugin-pwa, `src/pwa.tsx`): app files cached for a fast start, Supabase data never cached (online-only, offline notice); icons in `public/` (source `public/icon.svg`). Env: `VITE_SUPABASE_URL`, `VITE_SUPABASE_KEY` (publishable key only).
- Supabase project ref: `qeiqtmxrjcweiysunkww`. Hosted on Vercel project `licence-desk` (root dir `licence-platform/admin-dashboard`). Branch: `supabase-licence-platform`.

## People and businesses (migration F)
- `users` = the person (one Google login); platform role is `super_admin` or `user`.
- `memberships` = one person in one business with a role (`business_owner` | `user`). A person can hold many, e.g. user in A and owner of B and C.
- Access is per business: `private.access_state(user, business)`. Locked owner => only that business locked. Holds can target `licence`, `business`, `user` (person, all businesses) or `membership` (one person in one business).
- Removing someone from a business = `cmd_remove_member` (migration R): soft-deletes that membership, soft-deletes their licence in that business and releases any open hold on the membership, all audited. Payments stay (append-only ledger). Restoring a membership does not bring the licence back; they need a new paid licence. Never delete the login for this. Test: `supabase/tests/remove_member.sql`.
- An existing person added to another business is added directly (no invite). New logins get invites; `claim-profile` turns every open invite into a membership.
- Limits are set by the app owner in Licence Desk → Limits (migration O, table `platform_settings`, one row, audited, `cmd_update_platform_settings`): businesses per person (default none), users per business excluding owners (default none), free trial days (default 14), registration attempts per IP per hour (default 5; empty = none). Overrides: `users.max_businesses` (`cmd_set_person_limit`) and `businesses.max_staff` (`cmd_update_business`, admin only); null = overall default, 0 = no limit. Enforced in `app_register_business`, `app_create_invite` (owners only; the app owner is not held to it) and `app_rate_limit` (bucket `register`); the Edge Functions' own numbers are only fallbacks. Lowering a limit never removes existing businesses or users. Test: `supabase/tests/limits.sql`.
- The Supabase auth user cannot be deleted while a `users` row exists (FK is ON DELETE RESTRICT, by design).
- Edition (migration K): `businesses.edition` = `offline` (mobile app) | `online` (web app, Easy Collection PWA) | `both`. Existing businesses default to `offline`. Only `super_admin` changes it (`cmd_update_business`); `cmd_create_business` takes it in `p_profile.edition`; `register` accepts `edition` = offline|online. `my_context()` returns it per business. Apps must refuse a business whose edition does not cover them. Test: `supabase/tests/edition.sql`.
- No duplicates (migration L): a person appears once per business. `cmd_restore` refuses to restore an invite that was accepted, whose email already has an open invite there, whose person already belongs to the business or whose account is deleted; and a membership when a live one exists. `app_create_invite` refuses an email whose account is deleted (`account_deleted`, logged). The dashboard lists only open invites (accepted ones are history). Test: `supabase/tests/duplicates.sql`.
- Self-registration (migration M): `app_register_business` creates the profile when the person has none (`u.id is null`; it used `if not found`, which tested the count of owned businesses, so new people always failed). Migration N drops the 3-business cap. Test: `supabase/tests/register.sql`.

## Rules that must not be broken
- NO hard deletes. Soft delete only (`deleted_at`); triggers block DELETE.
- Everything is audited: `audit_log` (data changes), `event_log` (attempts, denials, registrations). Denials are returned as results AND logged.
- Writes only via functions: `cmd_*` (authenticated, role checked inside) for the dashboard; `app_*` (service_role only) for Edge Functions. Tables are read-only to clients via RLS. After adding functions run `select private.lock_api_functions();`.
- Security-definer functions use `set search_path = ''` and fully qualified names.
- Audit context uses GUCs: `app.actor_id/actor_type/source/request_id/ip/reason/client_id`, `app.break_glass`.
- Licences are per person per business (migration P): `licences.membership_id` (or `invite_id` for someone invited who has not signed in). At most ONE active licence per membership (`licences_one_active_per_membership`). `cmd_create_licence(p_membership, p_plan, p_start, p_expiry, p_reason, p_invite)` supersedes it (revoked, audited). Trial: owners only, once per person (`private.grant_owner_trial` on registration / first sign-in); users never get a trial. If the owner's licence is missing, expired or held, every user in that business is blocked (`owner_licence_lapsed`); an owner is read-only. A user with no/pending licence is blocked. Payments name the person with `user_email` (none = the owner); for an invited person who has not signed in the payment is kept as prepaid credit (`credit_months`) that starts when they join. Existing users got a free paid month in migration P. A user can only register (claim an invite) once the owner has paid for them: an invite with no paid licence or prepaid credit is refused with `licence_required` (migration Q, `private.invite_is_paid`); owners are never refused. There is no user limit by default (Limits page can still set one). A person added directly to a business they are not yet in is blocked there until paid. Test: `supabase/tests/per_person.sql`.
- Access is derived, never stored: `access_state` = full | read_only | blocked + reason. Owner locked => whole business locked only. Admin can hold any licence.
- Holds/rollover: held days are added back to expiry (partial days round up, Asia/Kolkata). Uses `range_agg` for merged hold intervals. (Confirmed by the product owner: rollover stays.)
- Payments come via API only; this app just records them and applies the paid period to the licence (Phase 2, built: Edge Function `record-payment` with per-app API keys, `app_record_payment`, append-only ledger with reversal rows; see `docs/payments-api.md`). Ledger rows are never edited or deleted. `event_log.outcome` must be one of succeeded|failed|blocked|denied|info.
- Google-only sign-in. Lock-down of non-Google logins is pending until real Google sign-in is confirmed.

## Status
Phase 1 done (DB, holds/rollover, commands, Edge Functions, tests, dashboard). Pending: Supabase Auth Site URL/Redirect URLs + Google provider, payments dashboard screens (API clients, payment list, reverse), licence-check API (Phase 3), audit retention policy, consider making the repo private.

## Working style
- Check advisors after DB changes (`get_advisors` security + performance).
- Add a SQL test for every new rule; keep migrations additive (new file, never edit old ones).
- Commit messages: short, imperative.
