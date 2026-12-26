# RepoPrompt Remote notification relay

This small Node 20 service forwards the opaque notification envelope produced by
the desktop gateway to APNs or FCM. It does not decrypt envelopes and does not
receive prompts, paths, commands, transcript text, or secrets in plaintext.

Run locally:

    npm test
    npm start

For an optional local development check, leave `APNS_PRODUCTION` unset so APNs
uses the sandbox, and make `APNS_BUNDLE_ID` match the development-signed iOS
app. Configure CE on the Mac with
`http://127.0.0.1:8787/v1/notify`; the Mac resolves that loopback address and
calls the relay. A notification signals the phone to reconnect to the paired
Mac over Iroh for authoritative state. Testing APNs requires a registered
device, development provisioning with `aps-environment=development`, and local
APNs credentials; never commit the key, team, or provisioning values.

Local loopback HTTP is a development-only exception. It does not validate a
deployed relay, production APNs, or FCM, and APNs/physical-device acceptance
remains environment-dependent.

The desktop relay URL should be the deployed service URL ending in
`/v1/notify`. `GET /healthz` is a provider-independent health check and does not
require authentication.

## Authentication and rate limiting

- `RELAY_AUTH_TOKEN` — **Recommended for all production deployments.** When set,
  `POST /v1/notify` requires an `Authorization: Bearer <token>` header validated
  in constant time (`crypto.timingSafeEqual`) and returns HTTP `401` otherwise.
  Leaving it unset is intended only for local development or deployments already
  gated by an authenticating private reverse proxy.
- `RELAY_RATE_LIMIT_MAX` — Maximum `POST /v1/notify` requests per client IP per
  window (default: `60`). Exceeding the limit returns HTTP `429` with a
  `Retry-After` header.
- `RELAY_RATE_LIMIT_WINDOW_MS` — Rate-limit window duration in milliseconds
  (default: `60000`).
- `RELAY_TRUST_PROXY` — Set to `1` only when deployed behind a trusted reverse
  proxy so the leftmost `X-Forwarded-For` address is used for per-IP rate
  limiting. Otherwise the direct socket remote address is used.

The relay validates APNs device tokens as strict even-length hex strings,
enforces the 4 KB (`4096`-byte) APNs payload limit, and forwards only
allowlisted fields from `envelope`. Client validation errors return HTTP `400`,
missing or invalid server configuration returns HTTP `500` (logged server-side),
and upstream delivery errors return HTTP `502`.

## APNs

Set these environment variables:

- `APNS_KEY_ID`
- `APNS_TEAM_ID`
- `APNS_BUNDLE_ID` (`com.repoprompt.remote` for the bundled app)
- `APNS_PRIVATE_KEY` (the `.p8` contents; use `\n` for line breaks)
- `APNS_PRODUCTION=1` for production, otherwise the sandbox endpoint is used

The relay reuses persistent HTTP/2 sessions per APNs origin, caches the signed
ES256 provider JWT for 45 minutes (below Apple's 60-minute limit), constructs a
generic alert from the authenticated envelope category, and forwards the
allowlisted envelope in the custom `remoteEnvelope` field.

## FCM

Set `FCM_SERVICE_ACCOUNT_JSON` to the service-account JSON and optionally set
`FCM_PROJECT_ID` to override its `project_id`. The service account is used only
to mint a short-lived OAuth token (cached until 60 seconds before expiry) and
send the data message with request timeouts; it is never returned to the desktop
or phone.

Deploy behind HTTPS and a private access control layer (and set
`RELAY_AUTH_TOKEN`). Provider credentials must be injected by the deployment
environment, never committed to this repository. The relay is not an authority
boundary: the phone authenticates the envelope and reconnects to the paired Mac
for authoritative state.
