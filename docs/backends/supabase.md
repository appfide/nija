# Supabase

Direct client → Supabase project (PostgREST + Realtime). No server component.

## Sign in with Supabase (easiest)

On the database screen, pick Supabase and tap **Sign in with Supabase**.
Supabase's own page opens in the browser: sign in (or sign up; the free plan
is enough) and approve Nija. Back in the app, choose **Create a new
project** (recommended) or one of your projects, and Nija sets it up:

1. Creates the project in the region Supabase recommends for you, with a
   random database password that nothing needs (reset it in the dashboard
   if you ever want direct database access).
2. Waits until it is running, about two minutes.
3. Creates the tables, indexes and realtime with the setup SQL below, in
   the signed-in mode: row level security lets each row be read only by
   the account that wrote it, and the open policy for the publishable key
   is removed.
4. Creates one **sync account** (`sync-…@nija.invalid`, a reserved domain
   that receives no mail) with a random password. It uses a temporary
   secret key created for this one call and deleted right after, so the
   project's own secret keys are never read.
5. On a project it created, turns off sign-ups (and anonymous sign-ins), so
   the publishable key cannot create accounts. On an existing project the
   sign-in settings are left alone.

Then it withdraws its access (`POST /v1/oauth/revoke`): after setup the app
holds only the project URL, the publishable key and the sync account, and
keeps them in the system credential store. Pairing hands them to your other
devices, which never see Supabase.

What Nija asks Supabase for, through the [Management
API](https://supabase.com/docs/reference/api/introduction) with OAuth and
PKCE: `organizations:read`, `projects:read` and `projects:write` (list and
create projects), `database:write` (run the setup SQL), `secrets:read` and
`secrets:write` (read the publishable key, create and delete the temporary
key) and `auth:write` (turn off sign-ups). The access token stays on the
device and goes only to `api.supabase.com`.

If the project you pick already has Nija tables, the app warns first:
those clips may belong to your other devices, which you join with
**Join with a code** instead. Setting it up again starts a separate group.

Builds without the OAuth app (forks, local builds) do not show the button;
use the steps below.

## 1. Create the schema

Quickest: enter the project URL and key in the app and tap **Check
database**. Then either

- **Open SQL editor**: opens your project's SQL editor with the setup SQL
  already filled in (and on the clipboard); press **Run**, then check
  again; or
- **Set up automatically**: paste a [personal access
  token](https://supabase.com/dashboard/account/tokens) with database write
  access. Nija runs the setup through the Supabase Management API
  (`POST /v1/projects/{ref}/database/query`, currently in beta), sends the
  token only to `api.supabase.com` for that request, and does not store it.
  Revoke the token afterwards if you like; or
- **Copy setup SQL** and paste it into the SQL Editor yourself.

The script is generated for your table names and sign-in mode; it creates
what is missing, upgrades older schemas, sets the row level security policy
and enables realtime, and is safe to run more than once.

Or by hand, run in **SQL Editor** (Dashboard → SQL → New query):

```sql
-- Items -----------------------------------------------------------------
create table if not exists public.clip_items (
  id            uuid primary key,
  owner_id      uuid default auth.uid(),          -- null when using anon key without sign-in
  device_id     text not null,
  device_name   text not null default '',
  content_type  text not null default 'text',
  content       text not null default '',
  blob_ref      text,
  content_hash  text not null,
  size_bytes    integer not null default 0,
  encrypted     boolean not null default false,
  nonce         text,
  created_at    timestamptz not null,
  updated_at    timestamptz not null,
  deleted_at    timestamptz,
  target_device_id text,                             -- "Send to…" one device
  key_version   integer not null default 0,          -- passphrase version
  sig           text                                 -- device signature
);
create index if not exists clip_items_updated_at_idx on public.clip_items (updated_at);
create index if not exists clip_items_owner_idx      on public.clip_items (owner_id);

-- Devices ---------------------------------------------------------------
create table if not exists public.devices (
  id          text primary key,
  owner_id    uuid default auth.uid(),
  name        text not null default '',
  platform    text not null default '',
  last_seen   timestamptz not null,
  app_version text,
  status      text not null default 'active',       -- active | paused | blocked | removed
  role        text not null default 'full',         -- full | send_only | receive_only
  expires_at  timestamptz,
  paired_by   text,
  sign_pub    text,                                 -- device Ed25519 public key
  box_pub     text,                                 -- device X25519 public key
  admin       boolean not null default false,
  admin_pub   text,
  membership_version integer not null default 0,
  membership_sig text,
  key_version integer not null default 0,
  key_envelope text,
  permissions text,                                 -- e.g. clear_history
  admin_envelope text                               -- admin key sealed to box_pub
);

-- Realtime --------------------------------------------------------------
alter publication supabase_realtime add table public.clip_items;
```

### Upgrading from 0.1.0

```sql
alter table public.clip_items
  add column if not exists target_device_id text,
  add column if not exists key_version integer not null default 0,
  add column if not exists sig text;
alter table public.devices
  add column if not exists app_version text,
  add column if not exists status      text not null default 'active',
  add column if not exists role        text not null default 'full',
  add column if not exists expires_at  timestamptz,
  add column if not exists paired_by   text,
  add column if not exists sign_pub    text,
  add column if not exists box_pub     text,
  add column if not exists admin       boolean not null default false,
  add column if not exists admin_pub   text,
  add column if not exists membership_version integer not null default 0,
  add column if not exists membership_sig text,
  add column if not exists key_version integer not null default 0,
  add column if not exists key_envelope text;
```

### Upgrading to 0.5

Needed only to grant permissions or make a member an admin from
*Manage devices*; everything else keeps working without it.

```sql
alter table public.devices
  add column if not exists permissions    text,
  add column if not exists admin_envelope text;
```

## 2. Lock it down (Row Level Security)

**Recommended: one Supabase Auth user per person.** Create the user under
Authentication → Users, then enter that email/password in the app. Rows are
scoped to `auth.uid()`:

```sql
alter table public.clip_items enable row level security;
alter table public.devices    enable row level security;

create policy "own items" on public.clip_items
  for all to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());

create policy "own devices" on public.devices
  for all to authenticated
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());
```

**Not recommended: anon key only** (anyone with the key can read everything).
If you must, at least enable E2E encryption in the app:

```sql
create policy "anon all" on public.clip_items for all to anon using (true) with check (true);
create policy "anon all" on public.devices    for all to anon using (true) with check (true);
```

## 3. Optional: Storage bucket for large images/files

Storage → New bucket `clipboard` (private). Policy for authenticated users:

```sql
create policy "own objects" on storage.objects for all to authenticated
  using (bucket_id = 'clipboard' and owner = auth.uid())
  with check (bucket_id = 'clipboard' and owner = auth.uid());
```

## 4. App settings

| Field | Where to find it |
|---|---|
| Project URL | Settings → API → Project URL |
| Publishable (anon) key | Settings → API → `sb_publishable_…` (or legacy `anon` JWT) |
| Email / Password | The Auth user you created |
| Items table / Devices table | `clip_items` / `devices` unless renamed |
| Storage bucket | `clipboard` or empty |

Never enter the `service_role` / `sb_secret_` key: it bypasses RLS.

## Retention

The app's *purge older than N days* setting deletes rows via the API. To purge
server-side instead, schedule with `pg_cron`:

```sql
select cron.schedule('purge-clips', '0 3 * * *',
  $$delete from public.clip_items where updated_at < now() - interval '30 days'$$);
```
