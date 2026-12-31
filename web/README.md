# Macaveli — web

Marketing landing page for the Macaveli macOS app. Next.js 15 (App Router) +
TypeScript + Tailwind v4.

## Develop

```sh
cd web
npm install
npm run dev
```

Open http://localhost:3000.

## Build

```sh
npm run build
npm run start
```

## Deploy

Live on Vercel. The landing page and changelog are static; share links
(`/s/<id>` and `/api/share`) need server functions and the variables below.

## Share links

The Mac app uploads a capture and gets a link back. Files sit in a **private**
Cloudflare R2 bucket: uploads and views go straight to R2 through short-lived
signed URLs, never through Vercel.

### Variables

| Name | Needed | What it is |
|---|---|---|
| `R2_ACCESS_KEY_ID` | yes | R2 token with object read/write on the bucket |
| `R2_SECRET_ACCESS_KEY` | yes | Its secret. IP hashes are keyed from it too, so changing it resets that day's per-IP limits |
| `R2_ENDPOINT`, `R2_BUCKET` | no | Point at another S3-compatible server for local work. They default to the production bucket |

Without the two keys the site still builds and every other page works; the share
API answers 503 `unavailable`. They are set for Vercel Production only.

### Storage

Everything is under the prefix `s/`, which a bucket lifecycle rule deletes after
30 days. The code also refuses links past their expiry, since that rule can lag.
**Anything written outside `s/` would be kept forever.** The bucket also needs a
rule that aborts incomplete multipart uploads (R2 adds a 7-day one by default):
the 30-day rule does not cover the parts of unfinished recordings.

- `s/files/<id>/file` — the capture
- `s/files/<id>/share.json` — status, type, size, dates, hash of the delete token, and keyed hashes of who reported it
- `s/limits/<day>/…` — daily counters (UTC), updated with conditional writes

Raw IP addresses are never stored, only keyed hashes. Uploads are refused if the
counters cannot be read or written.

### Limits

All are named constants in `lib/share/config.ts`.

| Limit | Value |
|---|---|
| Types | PNG, JPEG, GIF, MP4 |
| Size | 25 MB per PNG or JPEG, 5 GB per GIF or MP4 |
| Per IP, per day | 100 uploads, 10 GB, 20 reports |
| Whole service, per day | 100 GB |
| Reports that hide a file | 3, from different IPs |

Space counts from the moment an upload is reserved, finished or not. An upload
must be completed within 24 hours. An IPv6 `/56` counts as one IP. R2 takes about one write a second per object, so the
service-wide counter also caps new uploads at roughly one a second; bursts wait
and retry.

### API

| Request | Answer |
|---|---|
| `POST /api/share` `{ contentType, size, kind }` | 201 `{ id, url, deleteToken, expiresAt }`, plus `uploadUrl` and `uploadHeaders`, or `multipart: { partSize, partCount }` |
| `POST /api/share/<id>/parts` `{ partNumbers: [1, 2] }` (up to 100) | 200 `{ parts: [{ partNumber, size, uploadUrl }] }` |
| `POST /api/share/<id>/complete` | 200 `{ id, url, expiresAt }` |
| `DELETE /api/share/<id>` | 204, also when repeated |
| `POST /api/share/<id>/report` | 204 (used by the share page) |

`parts`, `complete` and `DELETE` need `Authorization: Bearer <deleteToken>`.

- **Up to 50 MB, or any PNG or JPEG:** `PUT` the file to `uploadUrl` within 15
  minutes with every header in `uploadHeaders`. A 412 answer means the file is
  already there, so go on to `complete`.
- **GIF or MP4 over 50 MB:** ask for part URLs in batches (each lasts an hour),
  `PUT` exactly `size` bytes to each, and keep each response's `ETag`. Retry a
  failed part alone. Then send `{ "parts": [{ "partNumber": 1, "etag": "…" }] }`
  with all the parts to `complete`. If that answers 503, send it again.

Errors are `{ error, message }`: `too_large`, `unsupported_type`, `daily_limit`,
`service_full`, `not_found`, `unauthorized`, `unavailable`, or `invalid_request`
for a malformed call.

## Files

- `app/page.tsx` — the landing page ("Bento Tactile"; see `/DESIGN.md`).
- `app/changelog/` — the changelog page + its release data.
- `app/components/site.tsx` — shared Nav, Footer, keycaps and links (reads `version.json`).
- `app/components/site-effects.tsx` — the only client JS: scroll reveal, nav hairline, hero keycaps.
- `app/s/[id]/` — the share page, its 404, and the media and download redirects.
- `app/api/share/` — the share API; the logic is in `lib/share/`.
- `app/layout.tsx` — root layout + `<head>` metadata.
- `app/globals.css` — design tokens (light + dark) and all site styles.
- `postcss.config.mjs` — wires `@tailwindcss/postcss`.
