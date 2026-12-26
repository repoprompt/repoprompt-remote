import { createServer } from "node:http";
import { connect as http2Connect } from "node:http2";
import { createHash, createSign, timingSafeEqual } from "node:crypto";
import { pathToFileURL } from "node:url";

export const MAX_BODY_BYTES = 128 * 1024;
export const MAX_APNS_PAYLOAD_BYTES = 4_096;
export const APNS_REQUEST_TIMEOUT_MS = 10_000;
export const FCM_REQUEST_TIMEOUT_MS = 10_000;
export const APNS_TOKEN_TTL_SECONDS = 45 * 60;
export const FCM_TOKEN_REFRESH_BUFFER_SECONDS = 60;
export const DEFAULT_RATE_LIMIT_MAX = 60;
export const DEFAULT_RATE_LIMIT_WINDOW_MS = 60_000;

const DEFAULT_FCM_TOKEN_EXPIRES_IN_SECONDS = 3_600;
const MAX_RATE_LIMIT_BUCKETS = 10_000;
const MAX_TOKEN_CACHE_ENTRIES = 64;
const APNS_DEVICE_TOKEN_PATTERN = /^(?:[0-9a-fA-F]{2}){32,256}$/;

const NOTIFICATION_CATEGORIES = new Set([
  "agent_needs_input",
  "approval_required",
  "completed",
  "failed"
]);

const defaultApnsSessionCache = new Map();
const defaultApnsTokenCache = new Map();
const defaultFcmTokenCache = new Map();
const fcmTokenInFlight = new WeakMap();

export class RelayValidationError extends Error {
  constructor(message) {
    super(message);
    this.name = "RelayValidationError";
  }
}

export class RelayConfigurationError extends Error {
  constructor(message) {
    super(message);
    this.name = "RelayConfigurationError";
  }
}

function base64url(value) {
  return Buffer.from(value)
    .toString("base64")
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replaceAll("=", "");
}

function hashKey(parts) {
  const hash = createHash("sha256");
  for (const part of parts) {
    hash.update(String(part));
    hash.update("\0");
  }
  return hash.digest("hex");
}

function requireString(value, name, maximum = 512) {
  if (typeof value !== "string" || value.length === 0 || value.length > maximum) {
    throw new RelayValidationError("Invalid " + name + ".");
  }
  return value;
}

function requireConfigString(value, name, maximum = 512) {
  if (typeof value !== "string" || value.trim().length === 0 || value.length > maximum) {
    throw new RelayConfigurationError("Missing or invalid configuration: " + name + ".");
  }
  return value;
}

function parsePositiveIntegerConfig(value, name, fallback) {
  if (value === undefined || value === null || value === "") {
    return fallback;
  }
  const parsed = Number(value);
  if (!Number.isInteger(parsed) || parsed <= 0) {
    throw new RelayConfigurationError("Invalid configuration: " + name + ".");
  }
  return parsed;
}

function validateAPNsDeviceToken(token) {
  if (typeof token !== "string" || !APNS_DEVICE_TOKEN_PATTERN.test(token)) {
    throw new RelayValidationError("Invalid APNs device token.");
  }
  return token;
}

function validateCreatedAt(value) {
  if (typeof value === "string") {
    if (value.length === 0 || value.length > 64) {
      throw new RelayValidationError("Invalid envelope.createdAt.");
    }
    return value;
  }
  if (typeof value === "number" && Number.isFinite(value)) {
    return value;
  }
  throw new RelayValidationError("Invalid envelope.createdAt.");
}

function sanitizeEnvelope(envelope) {
  if (!envelope || typeof envelope !== "object" || Array.isArray(envelope)) {
    throw new RelayValidationError("Invalid envelope.");
  }
  if (envelope.version !== 1 && envelope.version !== 2) {
    throw new RelayValidationError("Unsupported notification envelope version.");
  }
  const category = envelope.category;
  if (!NOTIFICATION_CATEGORIES.has(category)) {
    throw new RelayValidationError("Unsupported notification category.");
  }
  const envelopeID = requireString(envelope.envelopeID, "envelope.envelopeID", 4_096);
  const desktopInstanceID = requireString(
    envelope.desktopInstanceID,
    "envelope.desktopInstanceID",
    4_096
  );
  const deviceID = requireString(envelope.deviceID, "envelope.deviceID", 4_096);
  const nonce = requireString(envelope.nonce, "envelope.nonce", 4_096);
  const ciphertext = requireString(envelope.ciphertext, "envelope.ciphertext", 100_000);
  const authenticationTag = requireString(
    envelope.authenticationTag,
    "envelope.authenticationTag",
    4_096
  );

  const sanitized = {
    version: envelope.version,
    envelopeID,
    desktopInstanceID,
    deviceID,
    category
  };
  if (envelope.sessionID !== undefined) {
    sanitized.sessionID = envelope.sessionID === null
      ? null
      : requireString(envelope.sessionID, "envelope.sessionID", 128);
  }
  if (envelope.createdAt !== undefined) {
    sanitized.createdAt = validateCreatedAt(envelope.createdAt);
  }
  sanitized.nonce = nonce;
  sanitized.ciphertext = ciphertext;
  sanitized.authenticationTag = authenticationTag;
  return sanitized;
}

export function validateDeliveryRequest(value) {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new RelayValidationError("The delivery request must be an object.");
  }
  const platform = requireString(value.platform, "platform", 8);
  if (platform !== "apns" && platform !== "fcm") {
    throw new RelayValidationError("Unsupported notification platform.");
  }
  const desktopInstanceID = requireString(value.desktopInstanceID, "desktopInstanceID");
  const deviceID = requireString(value.deviceID, "deviceID");
  const rawDeviceToken = requireString(value.deviceToken, "deviceToken", 4_096);
  const deviceToken = platform === "apns"
    ? validateAPNsDeviceToken(rawDeviceToken)
    : rawDeviceToken;
  const envelope = sanitizeEnvelope(value.envelope);
  if (envelope.desktopInstanceID !== desktopInstanceID) {
    throw new RelayValidationError("The desktop identity does not match the envelope.");
  }
  if (envelope.deviceID !== deviceID) {
    throw new RelayValidationError("The device identity does not match the envelope.");
  }
  if (platform === "apns") {
    const serialized = JSON.stringify(apnsPayload(envelope));
    if (Buffer.byteLength(serialized, "utf8") > MAX_APNS_PAYLOAD_BYTES) {
      throw new RelayValidationError(
        "APNs payload exceeds the " + MAX_APNS_PAYLOAD_BYTES + "-byte limit."
      );
    }
  }
  return {
    platform,
    deviceToken,
    desktopInstanceID,
    deviceID,
    envelope
  };
}

export function notificationContent(category) {
  switch (category) {
    case "agent_needs_input":
      return {
        title: "RepoPrompt needs your input",
        body: "Open RepoPrompt Remote to continue."
      };
    case "approval_required":
      return {
        title: "RepoPrompt needs approval",
        body: "Review the pending approval on your paired Mac."
      };
    case "completed":
      return {
        title: "RepoPrompt run completed",
        body: "A remote run is complete."
      };
    case "failed":
      return {
        title: "RepoPrompt run failed",
        body: "A remote run needs attention."
      };
    default:
      throw new RelayValidationError("Unsupported notification category.");
  }
}

export function apnsPayload(envelope) {
  const sanitized = sanitizeEnvelope(envelope);
  const content = notificationContent(sanitized.category);
  return {
    aps: {
      alert: content,
      category: "REPOPROMPT_" + sanitized.category.toUpperCase(),
      sound: "default"
    },
    remoteEnvelope: sanitized
  };
}

function apnsProviderToken({ keyID, teamID, privateKey, now = Math.floor(Date.now() / 1_000) }) {
  const header = base64url(JSON.stringify({ alg: "ES256", kid: keyID }));
  const payload = base64url(JSON.stringify({ iss: teamID, iat: now }));
  const signingInput = header + "." + payload;
  try {
    const signer = createSign("sha256");
    signer.update(signingInput);
    signer.end();
    const signature = signer.sign({
      key: privateKey.replaceAll("\\n", "\n"),
      dsaEncoding: "ieee-p1363"
    });
    return signingInput + "." + base64url(signature);
  } catch {
    throw new RelayConfigurationError("Invalid configuration: APNS_PRIVATE_KEY.");
  }
}

function apnsTokenCacheKey({ keyID, teamID, privateKey }) {
  return hashKey([keyID, teamID, privateKey]);
}

function getCachedAPNsToken({
  keyID,
  teamID,
  privateKey,
  now = Date.now,
  tokenCache = defaultApnsTokenCache
}) {
  const nowSeconds = Math.floor(now() / 1_000);
  const cacheKey = apnsTokenCacheKey({ keyID, teamID, privateKey });
  const cached = tokenCache.get(cacheKey);
  if (cached && nowSeconds < cached.expiresAtSeconds) {
    return cached.token;
  }
  const token = apnsProviderToken({ keyID, teamID, privateKey, now: nowSeconds });
  if (tokenCache.size >= MAX_TOKEN_CACHE_ENTRIES && !tokenCache.has(cacheKey)) {
    const oldestKey = tokenCache.keys().next().value;
    if (oldestKey !== undefined) tokenCache.delete(oldestKey);
  }
  tokenCache.set(cacheKey, {
    token,
    expiresAtSeconds: nowSeconds + APNS_TOKEN_TTL_SECONDS
  });
  return token;
}

function getOrCreateAPNsSession(
  authority,
  { connect = http2Connect, sessionCache = defaultApnsSessionCache } = {}
) {
  const existing = sessionCache.get(authority);
  if (existing && !existing.client.destroyed && !existing.client.closed) {
    return existing;
  }
  if (existing) {
    sessionCache.delete(authority);
  }
  const client = connect(authority);
  const entry = {
    client,
    inFlight: new Set()
  };

  const evict = () => {
    if (sessionCache.get(authority) === entry) {
      sessionCache.delete(authority);
    }
  };

  const failInFlight = error => {
    const listeners = Array.from(entry.inFlight);
    entry.inFlight.clear();
    for (const listener of listeners) {
      listener(error);
    }
  };

  client.on("error", error => {
    evict();
    failInFlight(error);
    if (!client.destroyed) {
      client.destroy();
    }
  });

  client.on("close", () => {
    evict();
    failInFlight(new Error("APNs HTTP/2 session closed before completing the request."));
  });

  client.on("goaway", () => {
    evict();
    if (!client.closed && !client.destroyed) {
      client.close();
    }
  });

  sessionCache.set(authority, entry);
  return entry;
}

export function destroyAPNsSessions(sessionCache = defaultApnsSessionCache) {
  for (const [authority, entry] of sessionCache.entries()) {
    sessionCache.delete(authority);
    if (!entry.client.destroyed) {
      entry.client.destroy();
    }
  }
}

export function resetRelayCaches() {
  destroyAPNsSessions(defaultApnsSessionCache);
  defaultApnsTokenCache.clear();
  defaultFcmTokenCache.clear();
}

export async function deliverAPNs(request, environment, options = {}) {
  const deviceToken = validateAPNsDeviceToken(request.deviceToken);
  const body = JSON.stringify(apnsPayload(request.envelope));
  if (Buffer.byteLength(body, "utf8") > MAX_APNS_PAYLOAD_BYTES) {
    throw new RelayValidationError(
      "APNs payload exceeds the " + MAX_APNS_PAYLOAD_BYTES + "-byte limit."
    );
  }

  const keyID = requireConfigString(environment.APNS_KEY_ID, "APNS_KEY_ID", 128);
  const teamID = requireConfigString(environment.APNS_TEAM_ID, "APNS_TEAM_ID", 128);
  const bundleID = requireConfigString(environment.APNS_BUNDLE_ID, "APNS_BUNDLE_ID", 256);
  const privateKey = requireConfigString(environment.APNS_PRIVATE_KEY, "APNS_PRIVATE_KEY", 16_384);

  const {
    connect = http2Connect,
    timeoutMs = APNS_REQUEST_TIMEOUT_MS,
    now = Date.now,
    sessionCache = defaultApnsSessionCache,
    tokenCache = defaultApnsTokenCache
  } = options;

  const host = environment.APNS_PRODUCTION === "1"
    ? "api.push.apple.com"
    : "api.sandbox.push.apple.com";
  const authority = options.authority ?? ("https://" + host);
  const token = getCachedAPNsToken({ keyID, teamID, privateKey, now, tokenCache });
  const entry = getOrCreateAPNsSession(authority, { connect, sessionCache });
  const { client } = entry;

  return new Promise((resolve, reject) => {
    let settled = false;
    let status = 0;
    let responseBody = "";
    let providerRequest = null;

    const cleanup = () => {
      clearTimeout(timeout);
      entry.inFlight.delete(onSessionFailure);
    };

    const fail = (error, { destroySession = false } = {}) => {
      if (settled) return;
      settled = true;
      cleanup();
      if (destroySession) {
        if (sessionCache.get(authority) === entry) {
          sessionCache.delete(authority);
        }
        try {
          providerRequest?.destroy?.();
        } catch {
          // Ignore stream destroy errors during teardown.
        }
        if (!client.destroyed) {
          client.destroy();
        }
      }
      reject(error);
    };

    const succeed = value => {
      if (settled) return;
      settled = true;
      cleanup();
      resolve(value);
    };

    const onSessionFailure = error => {
      fail(error, { destroySession: true });
    };

    const timeout = setTimeout(() => {
      fail(new Error("APNs request timed out."), { destroySession: true });
    }, timeoutMs);

    entry.inFlight.add(onSessionFailure);

    try {
      providerRequest = client.request({
        ":method": "POST",
        ":path": "/3/device/" + encodeURIComponent(deviceToken),
        "authorization": "bearer " + token,
        "apns-topic": bundleID,
        "apns-push-type": "alert",
        "apns-priority": "10",
        "content-type": "application/json"
      });
    } catch (error) {
      fail(error, { destroySession: true });
      return;
    }

    providerRequest.setEncoding("utf8");
    providerRequest.on("response", headers => {
      status = headers[":status"] ?? 0;
    });
    providerRequest.on("data", chunk => {
      responseBody += chunk;
    });
    providerRequest.on("error", error => {
      fail(error, { destroySession: Boolean(client.destroyed || client.closed) });
    });
    providerRequest.on("end", () => {
      if (status !== 200) {
        if (status === 403) {
          const cacheKey = apnsTokenCacheKey({ keyID, teamID, privateKey });
          if (tokenCache.get(cacheKey)?.token === token) {
            tokenCache.delete(cacheKey);
          }
        }
        fail(new Error("APNs returned HTTP " + (status || "unknown") + "."));
        return;
      }
      succeed({ provider: "apns", responseBody });
    });
    providerRequest.on("close", () => {
      if (!settled) {
        fail(new Error("APNs stream closed before completing."));
      }
    });
    providerRequest.end(body);
  });
}

function serviceAccount(environment) {
  const raw = requireConfigString(
    environment.FCM_SERVICE_ACCOUNT_JSON,
    "FCM_SERVICE_ACCOUNT_JSON",
    32_768
  );
  let parsed;
  try {
    parsed = JSON.parse(raw);
  } catch {
    throw new RelayConfigurationError("FCM_SERVICE_ACCOUNT_JSON is not valid JSON.");
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new RelayConfigurationError("FCM_SERVICE_ACCOUNT_JSON must be a JSON object.");
  }
  return {
    clientEmail: requireConfigString(parsed.client_email, "service account client_email", 512),
    privateKey: requireConfigString(parsed.private_key, "service account private_key", 16_384),
    projectID: requireConfigString(
      environment.FCM_PROJECT_ID || parsed.project_id,
      "FCM_PROJECT_ID",
      256
    )
  };
}

async function mintFCMAccessToken(account, { fetchImpl, timeoutMs, nowSeconds }) {
  const header = base64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const payload = base64url(JSON.stringify({
    iss: account.clientEmail,
    scope: "https://www.googleapis.com/auth/firebase.messaging",
    aud: "https://oauth2.googleapis.com/token",
    iat: nowSeconds,
    exp: nowSeconds + DEFAULT_FCM_TOKEN_EXPIRES_IN_SECONDS
  }));
  const signingInput = header + "." + payload;
  let assertion;
  try {
    const signer = createSign("RSA-SHA256");
    signer.update(signingInput);
    signer.end();
    assertion = signingInput + "." + base64url(
      signer.sign(account.privateKey.replaceAll("\\n", "\n"))
    );
  } catch {
    throw new RelayConfigurationError("Invalid configuration: service account private_key.");
  }
  const response = await fetchImpl("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion
    }),
    signal: AbortSignal.timeout(timeoutMs)
  });
  if (!response.ok) throw new Error("Google OAuth returned HTTP " + response.status + ".");
  const body = await response.json();
  if (typeof body.access_token !== "string" || body.access_token.length === 0) {
    throw new Error("Google OAuth response did not include an access token.");
  }
  const rawExpiresIn = Number(body.expires_in);
  const expiresInSeconds = Number.isFinite(rawExpiresIn) && rawExpiresIn > 0
    ? rawExpiresIn
    : DEFAULT_FCM_TOKEN_EXPIRES_IN_SECONDS;
  return {
    accessToken: body.access_token,
    refreshAfterSeconds: nowSeconds + expiresInSeconds - FCM_TOKEN_REFRESH_BUFFER_SECONDS
  };
}

function fcmTokenCacheKey(account) {
  return hashKey([account.clientEmail, account.privateKey]);
}

async function getCachedFCMAccessToken(
  account,
  {
    fetchImpl = globalThis.fetch,
    timeoutMs = FCM_REQUEST_TIMEOUT_MS,
    now = Date.now,
    tokenCache = defaultFcmTokenCache
  } = {}
) {
  const nowSeconds = Math.floor(now() / 1_000);
  const cacheKey = fcmTokenCacheKey(account);
  const cached = tokenCache.get(cacheKey);
  if (cached && nowSeconds < cached.refreshAfterSeconds) {
    return cached.accessToken;
  }

  let inFlightMap = fcmTokenInFlight.get(tokenCache);
  if (!inFlightMap) {
    inFlightMap = new Map();
    fcmTokenInFlight.set(tokenCache, inFlightMap);
  }
  let pending = inFlightMap.get(cacheKey);
  if (!pending) {
    pending = mintFCMAccessToken(account, { fetchImpl, timeoutMs, nowSeconds })
      .then(entry => {
        if (tokenCache.size >= MAX_TOKEN_CACHE_ENTRIES && !tokenCache.has(cacheKey)) {
          const oldestKey = tokenCache.keys().next().value;
          if (oldestKey !== undefined) tokenCache.delete(oldestKey);
        }
        tokenCache.set(cacheKey, entry);
        return entry.accessToken;
      })
      .finally(() => {
        if (inFlightMap.get(cacheKey) === pending) {
          inFlightMap.delete(cacheKey);
        }
      });
    inFlightMap.set(cacheKey, pending);
  }
  return pending;
}

export async function deliverFCM(request, environment, options = {}) {
  const {
    fetchImpl = globalThis.fetch,
    timeoutMs = FCM_REQUEST_TIMEOUT_MS,
    now = Date.now,
    tokenCache = defaultFcmTokenCache
  } = options;
  const account = serviceAccount(environment);
  const accessToken = await getCachedFCMAccessToken(account, {
    fetchImpl,
    timeoutMs,
    now,
    tokenCache
  });
  const envelope = sanitizeEnvelope(request.envelope);
  const content = notificationContent(envelope.category);
  const response = await fetchImpl(
    "https://fcm.googleapis.com/v1/projects/" +
      encodeURIComponent(account.projectID) +
      "/messages:send",
    {
      method: "POST",
      headers: {
        authorization: "Bearer " + accessToken,
        "content-type": "application/json"
      },
      body: JSON.stringify({
        message: {
          token: request.deviceToken,
          notification: content,
          data: {
            category: envelope.category,
            sessionID: envelope.sessionID ?? "",
            remoteEnvelope: JSON.stringify(envelope)
          }
        }
      }),
      signal: AbortSignal.timeout(timeoutMs)
    }
  );
  if (!response.ok) {
    if (response.status === 401) {
      const cacheKey = fcmTokenCacheKey(account);
      if (tokenCache.get(cacheKey)?.accessToken === accessToken) {
        tokenCache.delete(cacheKey);
      }
    }
    throw new Error("FCM returned HTTP " + response.status + ".");
  }
  return { provider: "fcm" };
}

export async function deliverNotification(request, environment = process.env, options = {}) {
  if (request.platform === "apns") return deliverAPNs(request, environment, options);
  if (request.platform === "fcm") return deliverFCM(request, environment, options);
  throw new RelayValidationError("Unsupported notification platform.");
}

async function readJSON(request) {
  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    const buffer = Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    size += buffer.length;
    if (size > MAX_BODY_BYTES) throw new RelayValidationError("Request body is too large.");
    chunks.push(buffer);
  }
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw new RelayValidationError("Request body is not valid JSON.");
  }
}

function sendJSON(response, status, value, extraHeaders = {}) {
  const body = JSON.stringify(value);
  response.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "content-length": Buffer.byteLength(body),
    "cache-control": "no-store",
    connection: "close",
    ...extraHeaders
  });
  response.end(body);
}

function getHeader(headers, name) {
  if (!headers || typeof headers !== "object") return undefined;
  const direct = headers[name];
  if (direct !== undefined) return direct;
  const lower = name.toLowerCase();
  for (const [key, value] of Object.entries(headers)) {
    if (key.toLowerCase() === lower) return value;
  }
  return undefined;
}

function extractBearerToken(headers) {
  const raw = getHeader(headers, "authorization");
  if (typeof raw !== "string") return null;
  const match = /^Bearer\s+(\S+)$/i.exec(raw.trim());
  return match ? match[1] : null;
}

function timingSafeTokenEqual(provided, expected) {
  if (typeof provided !== "string" || typeof expected !== "string") return false;
  const providedDigest = createHash("sha256").update(provided, "utf8").digest();
  const expectedDigest = createHash("sha256").update(expected, "utf8").digest();
  return timingSafeEqual(providedDigest, expectedDigest);
}

function resolveClientIP(request, environment) {
  if (environment.RELAY_TRUST_PROXY === "1") {
    const forwarded = getHeader(request.headers, "x-forwarded-for");
    const first = Array.isArray(forwarded) ? forwarded[0] : forwarded;
    if (typeof first === "string") {
      const candidate = first.split(",")[0]?.trim();
      if (candidate) {
        return candidate.startsWith("::ffff:") ? candidate.slice(7) : candidate;
      }
    }
  }
  const remote = request.socket?.remoteAddress || request.connection?.remoteAddress || "unknown";
  return remote.startsWith("::ffff:") ? remote.slice(7) : remote;
}

function createRateLimiter({ now = Date.now } = {}) {
  const buckets = new Map();
  let nextSweepAt = 0;

  const prune = currentTime => {
    for (const [ip, bucket] of buckets.entries()) {
      if (currentTime >= bucket.resetAt) {
        buckets.delete(ip);
      }
    }
    while (buckets.size >= MAX_RATE_LIMIT_BUCKETS) {
      const oldest = buckets.keys().next().value;
      if (oldest === undefined) break;
      buckets.delete(oldest);
    }
  };

  return {
    consume(ip, { maxRequests, windowMs }) {
      const currentTime = now();
      if (currentTime >= nextSweepAt || buckets.size >= MAX_RATE_LIMIT_BUCKETS) {
        prune(currentTime);
        nextSweepAt = currentTime + windowMs;
      }
      const bucket = buckets.get(ip);
      if (!bucket || currentTime >= bucket.resetAt) {
        buckets.set(ip, { count: 1, resetAt: currentTime + windowMs });
        return { allowed: true, retryAfterSeconds: 0 };
      }
      if (bucket.count < maxRequests) {
        bucket.count += 1;
        return { allowed: true, retryAfterSeconds: 0 };
      }
      return {
        allowed: false,
        retryAfterSeconds: Math.max(1, Math.ceil((bucket.resetAt - currentTime) / 1_000))
      };
    }
  };
}

export function createRelayRequestHandler({
  environment = process.env,
  deliver = deliverNotification,
  logger = console,
  now = Date.now
} = {}) {
  const rateLimiter = createRateLimiter({ now });

  return async (request, response) => {
    if (request.method === "GET" && request.url === "/healthz") {
      sendJSON(response, 200, { status: "ok" });
      return;
    }
    if (request.method !== "POST" || request.url !== "/v1/notify") {
      sendJSON(response, 404, { error: "not_found" });
      return;
    }
    try {
      const maxRequests = parsePositiveIntegerConfig(
        environment.RELAY_RATE_LIMIT_MAX,
        "RELAY_RATE_LIMIT_MAX",
        DEFAULT_RATE_LIMIT_MAX
      );
      const windowMs = parsePositiveIntegerConfig(
        environment.RELAY_RATE_LIMIT_WINDOW_MS,
        "RELAY_RATE_LIMIT_WINDOW_MS",
        DEFAULT_RATE_LIMIT_WINDOW_MS
      );
      const rawAuthToken = environment.RELAY_AUTH_TOKEN;
      if (
        rawAuthToken !== undefined &&
        rawAuthToken !== "" &&
        (typeof rawAuthToken !== "string" || rawAuthToken.trim().length === 0)
      ) {
        throw new RelayConfigurationError("Invalid configuration: RELAY_AUTH_TOKEN.");
      }

      const clientIP = resolveClientIP(request, environment);
      const rateLimit = rateLimiter.consume(clientIP, { maxRequests, windowMs });
      if (!rateLimit.allowed) {
        sendJSON(
          response,
          429,
          { error: "rate_limited" },
          { "retry-after": String(rateLimit.retryAfterSeconds) }
        );
        return;
      }

      if (rawAuthToken) {
        const providedToken = extractBearerToken(request.headers);
        if (!providedToken || !timingSafeTokenEqual(providedToken, rawAuthToken)) {
          sendJSON(
            response,
            401,
            { error: "unauthorized" },
            { "www-authenticate": 'Bearer realm="repoprompt-remote-relay"' }
          );
          return;
        }
      }

      const validated = validateDeliveryRequest(await readJSON(request));
      await deliver(validated, environment);
      logger.info?.(
        "Delivered " +
          validated.platform +
          " " +
          validated.envelope.category +
          " envelope " +
          validated.envelope.envelopeID +
          "."
      );
      sendJSON(response, 202, { accepted: true });
    } catch (error) {
      if (error instanceof RelayValidationError) {
        sendJSON(response, 400, { error: "invalid_request" });
        return;
      }
      if (error instanceof RelayConfigurationError) {
        logger.error?.("Relay configuration error: " + error.message);
        sendJSON(response, 500, { error: "server_misconfigured" });
        return;
      }
      logger.error?.(
        "Notification provider delivery failed: " + (error?.message ?? String(error))
      );
      sendJSON(response, 502, { error: "provider_unavailable" });
    }
  };
}

export function createRelayServer(options = {}) {
  const server = createServer(createRelayRequestHandler(options));
  server.on("close", () => {
    destroyAPNsSessions();
  });
  return server;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const port = Number(process.env.PORT || 8787);
  const server = createRelayServer();
  const shutdown = () => {
    server.close(() => {
      destroyAPNsSessions();
    });
    destroyAPNsSessions();
  };
  process.once("SIGINT", shutdown);
  process.once("SIGTERM", shutdown);
  server.listen(port, "0.0.0.0", () => {
    console.log("RepoPrompt Remote relay listening on port " + port + ".");
  });
}
