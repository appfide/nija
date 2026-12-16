<img src="docs/icon.png" width="96" alt="Nija">

# Nija: Self-hosted Clipboard

[![CI](https://github.com/appfide/nija/actions/workflows/ci.yml/badge.svg)](https://github.com/appfide/nija/actions/workflows/ci.yml)
[![Release](https://github.com/appfide/nija/actions/workflows/release.yml/badge.svg)](https://github.com/appfide/nija/releases)
[![Latest release](https://img.shields.io/github/v/release/appfide/nija?label=latest)](https://github.com/appfide/nija/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

> **निज** *(nija)* is Sanskrit for **"one's own"**: what is innate to you and belongs to nobody else.
> That is the whole product: your clipboard, on your database, under your keys.

Clipboard history that syncs across **macOS, Windows, Linux, Android, iOS and iPadOS** through a database **you** provide.

**Your data stays in your own database, not on anyone else's server.** There is no Appfide server and no Nija account: the app talks directly to your Supabase, PocketBase, CouchDB, Firestore or MongoDB with the credentials you enter in Settings, and with end-to-end encryption that database only ever holds ciphertext. Nothing is collected and nothing is tracked; see the [privacy policy](PRIVACY.md).

- **Bring your own database**: each backend has its own schema and settings form; setup guides in [`docs/backends/`](docs/backends).
- **End-to-end encryption** (optional): Argon2id-derived AES-256-GCM; the database only ever sees ciphertext.
- **Desktop-native**: runs in the tray, global hotkey, start at login.
- **Devices**: pair a new device with a PIN-protected QR code, give it a role (send-only / receive-only), temporary access, pause, block or remove it, or send a clip to one device only. The admin can let a member clear the database or make it an admin too, and any device can leave the group or start a new one on the same database. See [`docs/devices.md`](docs/devices.md).
- **Your history, your call**: delete a clip everywhere from the device that copied it, clear this device, or empty the database for the whole group; switch database sync off on one device while it keeps recording locally.
- **Fast to use**: filter history by text, links, images or pinned; drive it from the keyboard (arrows and Enter, `⌘1` to `⌘9`, `⇧Enter` to preview); preview any clip in full with character, word and line counts, and copy it back as one line, trimmed, or in another case. Colour codes show a swatch, and the newest clips sit in the tray menu one click away.
- **Privacy filters**: honours password-manager "do not record" hints, can skip anything that looks like a key or token, and capture can be paused from the tray. On macOS and iOS, copies that arrive through Universal Clipboard are left to the device they came from, so every clip keeps its real device name.
- **Get it on the next device**: *About → Get it on your other devices* lists the current release's installer for macOS, Windows, Linux, Android and iOS, with a QR code per link so a phone can scan it straight off the desktop screen.
- **Local-only mode**: works as a plain clipboard manager with no database at all.
- **Enterprise repo hygiene**: secret scanning on every commit and in CI, SHA-pinned Actions, reproducible release builds with checksums.

## Screenshots

| History (desktop) | Settings (dark) | About |
|---|---|---|
| ![History](docs/screenshots/history-desktop-light.png) | ![Settings](docs/screenshots/settings-desktop-dark.png) | ![About](docs/screenshots/about-desktop-light.png) |

| Onboarding (phone) | History (phone, dark) | Database picker |
|---|---|---|
| ![Onboarding](docs/screenshots/onboarding-phone-light.png) | ![History phone](docs/screenshots/history-phone-dark.png) | ![Backend](docs/screenshots/backend-desktop-light.png) |

| Devices (desktop) | Devices (phone, dark) | Downloads |
|---|---|---|
| ![Devices](docs/screenshots/devices-desktop-light.png) | ![Devices phone](docs/screenshots/devices-phone-dark.png) | ![Downloads](docs/screenshots/downloads-desktop-light.png) |

## Install

- **Mac, iPhone and iPad**: the [App Store](https://apps.apple.com/app/id6815114824) (paid; it funds development and gets you builds signed by Apple with automatic updates).
- **Every platform**: the latest installer from [Releases](https://github.com/appfide/nija/releases): `.dmg`, `.exe`, `.deb` / `.AppImage`, `.apk`, unsigned `.ipa`. See [docs/release.md](docs/release.md#installing-unsigned-builds) for opening unsigned builds.

Copies from either source sync with each other.

## Set up a database

Pick one and follow its guide:

| Backend | Realtime | Guide |
|---|---|---|
| Supabase | ✅ | [docs/backends/supabase.md](docs/backends/supabase.md) |
| PocketBase | ✅ | [docs/backends/pocketbase.md](docs/backends/pocketbase.md) |
| CouchDB / Cloudant | ✅ | [docs/backends/couchdb.md](docs/backends/couchdb.md) |
| Firebase Firestore | polling | [docs/backends/firestore.md](docs/backends/firestore.md) |
| MongoDB | polling | [docs/backends/mongodb.md](docs/backends/mongodb.md) |

### Quick start for each database

Every option below has a free tier or runs on your own machine. The app shows these steps too, under *Getting started* on the database screen, and after you enter the address it checks the database and offers **Set up automatically** to create what is missing. The full guides add row level security, retention and upgrade notes.

**Supabase** (hosted Postgres, realtime; the quickest)

In Nija: *Choose a database → Supabase → Sign in with Supabase*. Sign in on supabase.com (or sign up, free) and approve Nija; it creates a project in your account, sets up the tables, a private sync account and row level security, turns off sign-ups for anyone else, then gives back its access. Nothing to copy or paste. [What it does, step by step](docs/backends/supabase.md#sign-in-with-supabase-easiest).

Or connect a project yourself:
1. Create a project at [supabase.com](https://supabase.com/dashboard/new).
2. In Nija: *Choose a database → Supabase*, paste the Project URL and the publishable key from *Project Settings → API Keys*. Optionally add a user from *Authentication → Users* (tick *Auto confirm*) and enter its email and password, so row level security scopes the rows to it.
3. Tap *Check database*, then either *Open SQL editor* (the setup SQL is already in it; press *Run*) or *Set up automatically* with a [personal access token](https://supabase.com/dashboard/account/tokens), used once and not stored.

**PocketBase** (one self-hosted binary, realtime)
1. Download [PocketBase](https://pocketbase.io/docs/), run `./pocketbase serve`, and create the superuser on its admin page (`/_/`).
2. Collections → `users` → *New record* with an email and password.
3. In Nija: *PocketBase*, enter the server URL (for example `http://192.168.1.10:8090`) and that user. *Check database*, then *Set up automatically* with the superuser login, used once and not stored. Or import the JSON from [the guide](docs/backends/pocketbase.md) yourself.

**CouchDB or IBM Cloudant** (realtime)
1. Install CouchDB 3 (or create a Cloudant instance) and create a non-admin user.
2. In Nija: *CouchDB*, enter the server URL, `nija` and that user. *Check database*, then *Set up automatically*: it creates the database and its index with the admin login, used once and not stored, and makes your user a member. The `curl` commands in [the guide](docs/backends/couchdb.md) do the same.

**Firebase Firestore** (polling)
1. Create a project at [console.firebase.google.com](https://console.firebase.google.com), then a Firestore database in production mode.
2. Authentication → enable *Email/Password* and add a user. Use the same user on every device.
3. In Nija: *Firestore*, enter the Project ID, the Web API key and that user. *Check database*, then *Open Firestore rules*: the rules are on your clipboard; paste them over the existing ones and press *Publish*. Firebase lets only its console publish rules.

**MongoDB Atlas or self-hosted** (polling)
1. Create a database user with `readWrite` on a database named `nija`, and allow your devices' IP addresses.
2. In Nija: *MongoDB*, paste the connection string `mongodb+srv://USER:PASSWORD@cluster…/nija`. *Check database*, then *Set up automatically* creates the collections and indexes with that same user. The `mongosh` lines in [the guide](docs/backends/mongodb.md) do the same.

Saving checks the database first and says what is still missing. A new group is encrypted and signed by default; add the other devices from *Settings → Devices → Add a device*, which hands them the key through the PIN-protected pairing code, and on the other device tap *Join with a code*.

## Platform notes

| | Capture | Notes |
|---|---|---|
| macOS / Windows / Linux | Automatic, in background | Tray icon, `⌘⇧V` / `Ctrl+Shift+V` opens history. Linux runs under XWayland by default (native Wayland restricts clipboard access). |
| Android | When the app is open | Android 10+ blocks background clipboard access. Copy, then open the app or tap *Capture*. |
| iOS | When the app is open | iOS asks "Allow Paste?" unless you set *Settings → Nija → Paste from Other Apps → Allow*. No background capture is possible. |

Details, prompts and data-protection notes: [docs/platforms.md](docs/platforms.md). Settings → *Permissions* has a live clipboard-access test.

## The name

**निज** (*nija*) is Sanskrit for "one's own": that which is innate, personal, not borrowed from anyone.

The name is the architecture. Every other clipboard sync app puts a company between you and your own text: their server, their account, their retention policy, their breach. Nija has no server to breach. You point the app at a database you already control (a Supabase project, a PocketBase binary on a home server, a CouchDB instance, Firestore, MongoDB), and the devices talk to it directly. Turn on end-to-end encryption and even that database only ever holds ciphertext it cannot read.

Nothing of yours passes through Appfide. There is nothing to sign up for, nothing to cancel, and nothing for us to lose.

## Development

```sh
git clone https://github.com/appfide/nija.git && cd nija
./scripts/bootstrap.sh                      # pre-commit hooks, deps
cd packages/nija_core && dart test          # core: models, crypto, sync engine, adapters
cd ../../apps/nija && flutter run -d macos
```

See [CONTRIBUTING.md](CONTRIBUTING.md), [docs/architecture.md](docs/architecture.md) and [SECURITY.md](SECURITY.md).

## License

MIT © Appfide
