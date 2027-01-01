# BlitzKVM relay

A Cloudflare Worker that carries remote approvals between a JetKVM's broker and its approvers (BlitzKVM on a Mac, the iPhone app) when they can't reach each other directly, and wakes iPhones with APNs. It implements the Relay section of [`approval/PROTOCOL.md`](../approval/PROTOCOL.md). One Durable Object (SQLite-backed) holds each broker's state.

**Contents:** [Rules](#rules) · [Development](#development) · [Deploy](#deploy) · [What the relay sees](#what-the-relay-sees) · [Endpoints](#endpoints) · [Limits](#limits)

## Rules

- **Ask the owner before you deploy, roll back or change a secret.** One deployed relay serves every JetKVM whose roster names it, and each of these steps goes live at once.
- **Never commit its URL, the account id or subdomain, a broker id, or a key.** The repository is public. A terminal that ran `wrangler deploy` or `wrangler tail` shows some of them, so don't paste its output into an issue, commit or document.
- **Logs carry ids, counts and statuses, never boxes, tokens or keys** (`src/log.ts`). Keep invocation logs off in `wrangler.jsonc`: they would store each request's URL, headers and client address.
- **Change the protocol in all its places:** `approval/PROTOCOL.md`, `src/`, `approval/broker/relay.go` and ApprovalKit's `Channels.swift`. Installed JetKVMs and apps update later than the relay, so a new relay must keep serving them.

## Development

In `relay/`, with Node 24 as in CI (Wrangler needs 22.19 or later):

```sh
npm ci
npm test              # vitest in the Workers runtime (@cloudflare/vitest-plugin), APNs mocked
npm run typecheck
npm run dev           # wrangler dev: a local relay with local storage, no account needed
```

The tests check `approval/testdata/vectors.json` (made by `approval/wire`) and sign the way the Go code does, with keys made in each test. A local relay sends no pushes without the secrets; BlitzKVM takes an `http` relay URL only for this Mac.

**Storage:** `src/store.ts` creates its tables with `CREATE TABLE IF NOT EXISTS`, which changes nothing in an object that has them already. A new column needs an `ALTER TABLE` that runs on existing objects, and the code before it must still work on the result, since a rollback doesn't touch the data.

**Updating dependencies:** `npm outdated`, then `npm update` (or edit `package.json` for a major version), then the tests, the type check and `npx wrangler deploy --dry-run`, and commit `package-lock.json` with it. Nothing but the source itself ships in the Worker; every package is a development dependency.

**`compatibility_date`** in `wrangler.jsonc` pins the runtime's behavior, and a deployed relay keeps it until the next deploy. Nothing forces you to move it. When you do, read [what changed up to the new date](https://developers.cloudflare.com/workers/configuration/compatibility-flags/), pick a date the installed runtime knows (update the dependencies first), run the tests, and deploy it apart from other changes.

## Deploy

Needs the owner's go-ahead, a Cloudflare account (the free plan runs SQLite-backed Durable Objects) and, for pushes, an APNs auth key (`.p8`) from the Apple Developer account. Everything runs in `relay/`.

### Log in and choose the account

```sh
npx wrangler login                 # opens the browser; or export CLOUDFLARE_API_TOKEN=… instead
npx wrangler whoami                # the accounts this login reaches, with their ids
export CLOUDFLARE_ACCOUNT_ID=…     # the relay's account, when there is more than one
```

Without `CLOUDFLARE_ACCOUNT_ID` Wrangler asks which account to use, or fails where it can't ask. A deploy to the wrong account makes a second relay that nobody uses. Keep the token and the account id in the shell, not in a file here.

### First deploy

```sh
npm ci && npm test && npm run typecheck
npx wrangler deploy
npx wrangler secret put APNS_KEY < AuthKey_XXXXXXXXXX.p8
npx wrangler secret put APNS_KEY_ID     # the key's 10-character id
npx wrangler secret put APNS_TEAM_ID    # the Apple Developer team id
npx wrangler secret put APNS_TOPIC      # optional, the app's bundle id; default com.fmdlabs.blitzkvm
npx wrangler secret list                # names only
```

Without the first three the relay queues boxes and sends no pushes, and says so once in the log. The deploy prints the Worker's URL (`https://blitzkvm-relay.<subdomain>.workers.dev`). Enter it in BlitzKVM › Settings › Approvals › Relay and click Save: that signs it into the roster of every JetKVM this Mac owns, and the iPhones learn it from there. Then [check it](#check-it).

**To serve only your own JetKVMs,** set `BROKERS` to their broker ids, separated by spaces or commas; others get 404. Without it any broker key may use the relay, within its own limits. Set it with `npx wrangler secret put BROKERS`. A variable from the dashboard is deleted by the next deploy, and one in `wrangler.jsonc` would be public.

### Update a deployed relay

```sh
git status --short && git log -1 --oneline      # deploy a clean, pushed commit
npm ci && npm test && npm run typecheck
npx wrangler deploy --dry-run                   # builds it; lists one binding, env.RELAY
npx wrangler deployments status                 # the version that runs now: note its id for a rollback
npx wrangler deploy --message "$(git rev-parse --short HEAD)"
```

Secrets stay, and so does what the Durable Objects hold: allow lists, push tokens and queued boxes. Their WebSockets close. JetKVMs and Macs reconnect by themselves, after 1 s at first and up to a minute apart, and boxes sent meanwhile wait in the queue for 2 minutes.

### Check it

These requests need no key and store nothing. The broker id is made up:

```sh
RELAY=https://…            # no trailing slash
curl -i $RELAY/                                            # 404 {"error":"not found"}
curl -i $RELAY/v1/b/000000000000000000000000/ws            # 426 {"error":"WebSocket only"}
curl -i $RELAY/v1/b/000000000000000000000000/inbox         # 405 {"error":"POST only"}
curl -i -X POST $RELAY/v1/b/000000000000000000000000/inbox # 404 {"error":"unknown broker"}, from the Durable Object
```

With `BROKERS` set, the last one says `not found` and doesn't reach a Durable Object.

Then watch the parties come back with `npx wrangler tail`:

- `{"event":"connected","role":"broker",…}` for each JetKVM that is on, within a minute or so, followed by `allow` with its number of approvers.
- `{"event":"connected","role":"approver",…}` for each Mac that runs BlitzKVM.
- `auth failed` again and again means a party can't log in.

For the whole path, have the owner answer one harmless request (`blitzkvm-remote confirm "Relay test?"` on a remote Mac) on an iPhone: the log shows `push` with status 200. `push` with another status carries Apple's reason.

### Roll back

```sh
npx wrangler deployments list
npx wrangler rollback <version-id> --message "why"      # without an id: the version before this one
```

Then [check it](#check-it) again. A rollback replaces the code and the configuration, not the data:

- **Stored data stays as the newer version left it.** Before you roll back over a change to `src/store.ts`, make sure the older code can read it.
- **Cloudflare refuses a rollback across a Durable Object migration** (`migrations` in `wrangler.jsonc`: a class added, renamed or deleted). Fix forward instead. So deploy a migration on its own. Add it as an entry with a new tag and leave deployed entries as they are, since the tags tell Cloudflare which ones it applied. Code changes inside `Relay`, its tables included, need no migration.
- Changing a secret makes a version too. If the last change was a secret, set it again instead of rolling back.

Losing the objects' data isn't fatal: a broker sends its allow list on every connection. Push tokens come back only when the iPhone app is launched again, so until then that iPhone gets no notification.

Cloudflare's rules: [rollbacks](https://developers.cloudflare.com/workers/versions-and-deployments/rollbacks/), [Durable Object migrations](https://developers.cloudflare.com/durable-objects/reference/durable-objects-migrations/) (read on 2027-01-01).

### Change the APNs key

1. Make a new key in the Apple Developer account, with APNs for both sandbox and production: development builds of the iPhone app register sandbox tokens. Leave the old key active.
2. Set the key and its id together, because one without the other makes Apple refuse every push:

   ```sh
   jq -n --rawfile key AuthKey_XXXXXXXXXX.p8 --arg id XXXXXXXXXX \
     '{APNS_KEY: $key, APNS_KEY_ID: $id}' | npx wrangler secret bulk
   ```

3. Trigger a request and look for `push` with status 200 in `npx wrangler tail`. The relay stops using the old key's cached token by itself.
4. Revoke the old key at Apple, store the new `.p8` in a password manager and delete the file: Apple offers the download once.

## What the relay sees

Boxes (HPKE, sealed end to end to the recipient's seal key), the broker id, approver ids, their transport public keys and platforms (the broker's allow list), APNs device tokens, and when each party connects. It never sees inside a box: no requests, decisions, secrets or rosters. It holds no roster of its own and trusts nobody by name: the broker proves the key whose kid is the broker id, approvers prove the transport key the broker allowed.

## Endpoints

| Path | Who | What |
|---|---|---|
| `GET /v1/b/{broker}/ws` (WebSocket) | the broker | `hello`/`auth` (`t = "relay"`, `role: "broker"`, `endpoint: "socket"`) → `ready`, then `allow` (who may use this relay), `pairing` (a live pairing's hash: enrollments go only to these) and `send` (to an approver's socket, else queued for 2 minutes and, when `send` has `push`, pushed to its phones; `push.quiet` without sound, `push.repeat` for a repeat). The relay sends `from` |
| `GET /v1/b/{broker}/approver/{id}` (WebSocket) | Macs | `hello`/`auth` (`role: "approver"`, `endpoint: "socket"`, signed by the transport key) → `ready`, then `box` both ways |
| `POST /v1/b/{broker}/inbox` | phones | a signed `relay` envelope (`endpoint: "inbox"`) with `box`, for the broker → `{"ok":true}` |
| `POST /v1/b/{broker}/devices` | phones | a signed envelope (`endpoint: "devices"`) with `apns: {token, env}` to add a token, `apns: {remove: true, token?}` to remove one (or all of the approver's) → `{"ok":true}` |
| `POST /v1/b/{broker}/outbox` | phones | a signed envelope (`endpoint: "outbox"`) with `ack` (the previous answer's `last`, 0 at first) → `{"boxes":[…],"last":n}`, oldest first; boxes stay until a later request acknowledges them. Without `ack` they go as they are read |
| `POST /v1/b/{broker}/enroll` | a new device | `{"box":…,"pairing":…}`, unauthenticated, only for a pairing the broker announced; to the broker as `from` with `"from":""` → `{"ok":true}` |

**Errors** are 4xx with `{"error":"…"}`, and 503 when the object has too many sockets:

- Until a broker has authenticated at an id, every endpoint but its own socket answers 404, and the relay keeps no state for it.
- A phone request signed by a key that isn't on the allow list gets `403 not an approver`. One whose signature, time or nonce doesn't check out gets `401 unauthorized`, without saying which. It must be issued within 120 s of the relay's clock and use its nonce once.
- An enrollment for a pairing that isn't live, or took its share, gets `403 no such pairing`. Too many boxes or enrollments get 429, a body over its limit 413.

**Sockets:**

- Every socket may send `{"op":"ping"}` and gets `{"op":"pong"}` without waking the object. After `auth`, unknown ops are ignored.
- One whose first message isn't `auth`, or that doesn't authenticate within 10 s, is closed. With 16 waiting, the oldest makes room.
- A newer socket of the same party replaces the older.
- One that has been silent for 75 s is taken for gone when the next box is for it: the relay closes it and queues the box.
- When the broker drops an approver from the allow list, the approver's socket, queued boxes and phone tokens go. When its transport key changes, only its socket closes.
- A broker not seen for 90 days is forgotten with everything it had.

## Limits

`src/limits.ts` has them all.

- **Size:** 64 KiB per message or request body (192 KiB on the broker's socket, whose boxes may carry a screen; 8 KiB for `enroll`). Queued boxes, the newest kept: at most 64 per recipient and sender, 1 MiB per recipient and 8 MiB per broker. 64 approvers, and 4 APNs tokens per approver (the newest).
- **Sockets:** 16 waiting to authenticate and 81 in all per broker.
- **Pushes:** 360 an hour per broker (one per `send` that pushes), of which 300 repeats, and 2000 a day per device token. After 12 alerts a minute or 120 an hour, a device's pushes arrive quietly. A request normally takes up to 7 pushes per iPhone, and one more when the approved action fails or is cancelled.
- **To the broker:** 60 boxes a minute per approver.
- **Enrollments:** 3 per pairing, 30 an hour per broker and 5 per client (IPv4 address or IPv6 /64, stored hashed with a per-broker salt).

**APNs:** a box that makes the payload larger than 3500 bytes is left out of it, and the app then fetches its outbox. Requests time out after 10 s, and a provider token Apple turns down is made again once. Tokens APNs reports as gone (410, `BadDeviceToken`, `Unregistered`, `DeviceTokenNotForTopic`) are dropped, so a wrong `APNS_TOPIC` empties the list of phones.
