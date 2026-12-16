# Firebase Firestore

The app uses the Firestore **REST API** with Firebase Authentication tokens,
so it works on every platform (the official plugin has no Linux support).
Polling only: no realtime.

## 1. Create the project

1. [console.firebase.google.com](https://console.firebase.google.com) → Add project.
2. Build → Firestore Database → Create database (production mode).
3. Build → Authentication → Sign-in method → enable **Email/Password**
   (and optionally **Anonymous**).
4. Authentication → Users → Add user.

Collections are created lazily; no schema to import. Documents:

- `users/{uid}/clip_items/{uuid}`: canonical fields (including `target_device_id`, `key_version`, `sig`), timestamps as `timestamp` values
- `users/{uid}/devices/{uuid}`: presence, membership, key and signature fields (see the schema reference in [devices.md](../devices.md)); no migration needed from 0.1.0

## 2. Security rules

In the app, *Check database* reports the missing rules; *Open Firestore
rules* copies them and opens the console page, where you paste them over the
existing ones and press **Publish**. Only the Firebase console (or the
Firebase CLI) can publish rules; the Web API key cannot.

The app keeps every document under `users/{uid}/…`, so the rules give each
signed-in user their own subtree:

```
rules_version = '2';
service cloud.firestore {
  match /databases/{database}/documents {
    match /users/{uid}/{document=**} {
      allow read, write: if request.auth != null && request.auth.uid == uid;
    }
  }
}
```

Rules for top-level `clip_items` and `devices` collections (shown here in
earlier versions of this guide) do not match where the app writes and deny
every request; replace them with the rules above.

If you rely on **anonymous** sign-in (no email/password in settings), every
device gets its own uid and so its own subtree: the devices do not see each
other. Use email/password so all your devices share one uid.

## 3. Index

Queries order by `updated_at` only; the automatic single-field index is enough.

## 4. App settings

| Field | Where to find it |
|---|---|
| Project ID | Project settings → General |
| Web API key | Project settings → General → Web API Key |
| Email / Password | The Auth user you created |
| Items / Devices collection | `clip_items` / `devices` |

The Web API key is not a secret in Firebase's model, but the app still stores
it in the OS keychain and the repo's secret scanner rejects it in source.

## Retention

Enable a TTL policy: Firestore → *Time-to-live* → collection `clip_items`,
field `updated_at`… no, TTL requires a dedicated field. Use the app's purge
setting, or set a Cloud Function on a schedule (outside this project's scope).
