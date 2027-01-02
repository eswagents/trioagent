# Private WHOOP Cloud Relay Setup (`mark-e`)

This guide explains how to deploy your own free Cloudflare Worker WHOOP relay and pair it with `mark-e` on your iPhone so you can fetch WHOOP Recovery and 90-day Workouts without depending on your Mac mini.

> **Important safety and privacy rules**
> - **Never** commit your `CLIENT_ID`, `CLIENT_SECRET`, `RELAY_KEY`, or Worker URL to git (`eswagents/mark-e` is a public repository).
> - Recovery and workout review data are **read-only / informational only** (`WhoopRecovery.approvedForDosing == false`) and never alter insulin delivery.
> - Keep `Config.xcconfig`, `ENABLE_NUKE_CERTS`, `FORCE_NUKE_CERTS`, and `SCHEDULED_SYNC` unchanged.

---

## 1. Create a WHOOP Developer App (once)

1. Sign in to the WHOOP Developer Dashboard.
2. Create an OAuth 2.0 application (or open your existing personal relay app).
3. Add your Worker callback URL as an allowed Redirect URI:
   - `https://<your-worker-name>.<your-subdomain>.workers.dev/callback`
   - **Warning:** Do **not** put a trailing `/` at the end of `ORIGIN` when configuring secrets below.
4. Copy your **Client ID** and **Client Secret** (keep them private).

---

## 2. Generate a strong `RELAY_KEY`

Run this in Terminal to generate a 64-character hex `RELAY_KEY` (validates cleanly against `^[A-Za-z0-9_-]{43,128}$` with no `+`, `/`, or `=` characters):

```bash
openssl rand -hex 32
```

Save the output somewhere safe (such as Apple Passwords / 1Password) so you can paste it both into Cloudflare Secrets and into `mark-e` on your iPhone.

---

## 3. Deploy the Cloudflare Worker (Free Plan)

The standalone Worker lives at `~/whoop-relay` and uses:
- **Free plan only** (`workers_dev = true`, `observability.enabled = false`, `preview_urls = false`)
- **One SQLite-backed Durable Object** (`WhoopRelayOwner` via `new_sqlite_classes`) — **no Cloudflare KV**
- **Hard rolling rate limits:** 24 requests / rolling minute and 2,000 requests / rolling day (including token refreshes and retries)

1. Run the local tests and dry-run smoke suite first:

```bash
cd ~/whoop-relay
pnpm test
pnpm smoke
```

2. Log in to Cloudflare with Wrangler (opens a browser):

```bash
npx wrangler login
npx wrangler whoami
```

3. Deploy the Worker to get your `workers.dev` URL:

```bash
npx wrangler deploy
```

4. Note the deployed URL printed by Wrangler, e.g. `https://mark-e-whoop-relay.<your-subdomain>.workers.dev`.
   Enter `ORIGIN` **without** a trailing slash!

5. Store the four encrypted secrets in Cloudflare:

```bash
cd ~/whoop-relay
npx wrangler secret put ORIGIN
# Paste: https://mark-e-whoop-relay.<your-subdomain>.workers.dev   (NO trailing slash!)

npx wrangler secret put CLIENT_ID
# Paste your WHOOP OAuth Client ID

npx wrangler secret put CLIENT_SECRET
# Paste your WHOOP OAuth Client Secret

npx wrangler secret put RELAY_KEY
# Paste the 64-character hex string from `openssl rand -hex 32`
```

6. Verify the Worker is live and configured:

```bash
curl -s https://mark-e-whoop-relay.<your-subdomain>.workers.dev/health
# Expected: {"ok":true,"configured":true}
```

---

## 4. Pair `mark-e` on your iPhone

1. Open **mark-e** → **Settings** → **WHOOP** → **Recovery and sleep**.
2. Under **Private WHOOP relay**:
   - **Worker address:** enter `mark-e-whoop-relay.<your-subdomain>.workers.dev` (or full `https://...workers.dev` URL).
   - **Private relay key:** paste your 64-character `RELAY_KEY` (stored only in your iPhone's Keychain with `AfterFirstUnlockThisDeviceOnly`).
3. Tap **Connect WHOOP**.
4. Sign in to WHOOP in Safari and approve read access (`offline read:workout read:cycles read:recovery read:sleep`).
5. When you see `"WHOOP connected. Return to mark-e and tap Refresh."`, switch back to **mark-e** and tap **Refresh WHOOP Recovery** (or **Refresh workouts** in **Workouts → Workout review**).

---

## 5. Troubleshooting

- **`Private relay key rejected` (HTTP 403):** Confirm the `RELAY_KEY` in iPhone Keychain matches `npx wrangler secret put RELAY_KEY` with no extra spaces or newlines.
- **`WHOOP sign-in expired` (HTTP 401):** Tap **Sign in to WHOOP** in **Settings → WHOOP → Recovery and sleep** to re-authorize OAuth.
- **`WHOOP rate limit reached` (HTTP 429 / 503):** Wait until the displayed retry time. `mark-e` enforces the Worker's `Retry-After` / `retryAt` cooldown locally so repeat taps do not burn extra requests.
- **`Relay is not configured` (HTTP 503):** Ensure all four Cloudflare Secrets (`ORIGIN`, `CLIENT_ID`, `CLIENT_SECRET`, `RELAY_KEY`) are set and `ORIGIN` starts with `https://` with no trailing `/`.
- **Switch back to Mac mini or Apple Health:** Tap **Forget on this phone only** (keeps cloud tokens) or **Disconnect relay** (revokes cloud tokens too).
