# IdeaHub

A platform for sharing ideas, improving them together, finding teammates and turning ideas into projects.

This bundle has two parts:

1. **`index.html`** is a single-file front end (no build step). Every screen works with built-in sample data.
   Sign-in, email verification, password reset and Messages talk to Supabase once you configure it.
2. **`supabase/migrations/`** holds the database for Supabase: tables, row-level security, secure functions and storage buckets.

This is not the Next.js/TypeScript/next-intl project from the original brief. See "Status" below.

## Run it

Open `index.html` in a browser, or host the file anywhere static (Netlify, Vercel, GitHub Pages, Supabase Storage).
Without Supabase, browsing, search, filters, idea pages, suggestions, comments, the submit form, team finder and the language
switcher all work with sample data (kept in memory; votes, bookmarks, follows and the language persist locally).
Auth screens and Messages will show "Authentication isn't connected yet".

## Connect Supabase

1. Create a project at supabase.com.
2. SQL editor: run the migrations in order: `000_base.sql`, `001_messaging.sql`, `002_workspace_ideas_polls.sql`.
   (000 creates `profiles`, `ideas`, `projects`, `project_members` and a sign-up trigger. Skip or merge it if you already have these tables.)
3. Authentication > Providers: enable Email (turn on "Confirm email"), Google and Apple with your own OAuth credentials.
4. Authentication > URL configuration: set Site URL and add your hosted page URL to Redirect URLs.
5. Email templates: translate the confirmation and recovery templates to az/tr/ru if you want localized emails.
6. In `index.html`, set `window.IDEAHUB_CONFIG={url:'https://YOUR-PROJECT.supabase.co',key:'YOUR-ANON-KEY'}`.
   The anon key is public by design; security comes from row-level security. Never use the service_role key in the page.
7. Database > Replication: confirm `messages`, `message_reactions`, `conversation_members` are in the `supabase_realtime` publication (001 adds them).
8. Host the file on a real URL. Do not rely on a sandboxed preview: its security policy blocks calls to Supabase.

## What is in the page

- Landing, dashboard, explore (search, category filter, 4 sorts), idea detail (support, bookmark, share, report, suggestions with votes and accept/reject, timeline, comments with replies), submit form with validation and preview, projects, team finder, profiles with follow.
- Mock AI panel on idea pages (clearly labelled demo output). Replace `aiAnalyze()` with a call to your own server route; keep provider keys on the server.
- Languages: English, Azerbaijani, Turkish, Russian. Detected from the browser, saved locally and in `profiles.preferred_language` after login. Only navigation, landing hero, auth screens and Messages are translated so far.
- Auth (real Supabase calls): sign up, sign in, Google/Apple buttons, verification screen with resend cooldown, expired-link handling, forgot/reset password, sign out.
- Messages in the left sidebar with a realtime unread badge, collapsible sidebar with tooltips, mobile bottom bar entry, conversation list, chat with optimistic sending and failure states, click-through from message toasts. `startDM(userId)` starts a direct chat.

## Database (see the migration files)

- 001: conversations, members, messages, attachments, reactions, reports, blocks; no duplicate direct chats; per-member unread counts; block check and send rate limit in a trigger; private attachment bucket.
- 002: idea collaborators and visibility helpers; append-only idea versions, events and proposals (`accept_proposal`, `reject_proposal`, `restore_version`); project tasks, milestones, comments, documents, activity feed with role-based policies; polls with duplicate-vote prevention and counts-only results; private project file bucket.
- Email and verification status are read from `auth.users`, not copied into `profiles`.

## Status: not built yet

- The Next.js, TypeScript, Tailwind and next-intl codebase and separate locale files.
- Messaging: typing/online presence, read receipts, replies, reactions, edit/delete, attachments UI, in-chat search, pagination beyond 50 messages, group management UI, last-message preview.
- Screens for the workspace/kanban, collaborative editor, polls and version comparison (the database exists).
- Account settings (change password/email, delete account), 6-digit OTP, notification center and preferences, weekly email digest.
- Phases 3-5: real AI features, launches and waitlists, mentors, funding, reputation, challenges, open source and resources, directory, analytics.
- Full translation of every screen; localized email templates.
- Automated tests: nothing here has been run against a live Supabase project. Test on staging first.

## Security notes

- All authorization must live in row-level security and the SQL functions, never only in the page.
- `project_members` has no client write policy; adding members needs a secure function (not yet written).
- Voting, bookmarks and similar demo data in the page are not stored in the database yet.
- Timestamps and attribution on ideas are records inside the platform, not copyright or patent protection.
