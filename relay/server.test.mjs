import assert from "node:assert/strict";
import { generateKeyPairSync, verify } from "node:crypto";
import { EventEmitter } from "node:events";
import { createServer as createHttp2Server } from "node:http2";
import { Readable } from "node:stream";
import test from "node:test";
import {
  APNS_TOKEN_TTL_SECONDS,
  FCM_TOKEN_REFRESH_BUFFER_SECONDS,
  MAX_APNS_PAYLOAD_BYTES,
  MAX_BODY_BYTES,
  RelayConfigurationError,
  RelayValidationError,
  apnsPayload,
  createRelayRequestHandler,
  createRelayServer,
  deliverAPNs,
  deliverFCM,
  deliverNotification,
  destroyAPNsSessions,
  notificationContent,
  resetRelayCaches,
  validateDeliveryRequest
} from "./server.mjs";

const EC_KEY_PAIR = generateKeyPairSync("ec", { namedCurve: "P-256" });
const APNS_TEST_PRIVATE_KEY = EC_KEY_PAIR.privateKey.export({
  type: "pkcs8",
  format: "pem"
}).toString();
const APNS_TEST_PUBLIC_KEY = EC_KEY_PAIR.publicKey.export({
  type: "spki",
  format: "pem"
}).toString();

const RSA_KEY_PAIR = generateKeyPairSync("rsa", { modulusLength: 2048 });
const FCM_TEST_PRIVATE_KEY = RSA_KEY_PAIR.privateKey.export({
  type: "pkcs8",
  format: "pem"
}).toString();

function apnsEnv(overrides = {}) {
  return {
    APNS_KEY_ID: "KEY1234567",
    APNS_TEAM_ID: "TEAM123456",
    APNS_BUNDLE_ID: "com.repoprompt.remote",
    APNS_PRIVATE_KEY: APNS_TEST_PRIVATE_KEY,
    ...overrides
  };
}

function fcmEnv(overrides = {}) {
  return {
    FCM_SERVICE_ACCOUNT_JSON: JSON.stringify({
      client_email: "relay@test-project.iam.gserviceaccount.com",
      private_key: FCM_TEST_PRIVATE_KEY,
      project_id: "test-project"
    }),
    ...overrides
  };
}

function requestBody(overrides = {}) {
  return {
    platform: "apns",
    deviceToken: "a".repeat(64),
    desktopInstanceID: "desktop-1",
    deviceID: "device-1",
    envelope: {
      version: 1,
      envelopeID: "00000000-0000-0000-0000-000000000001",
      desktopInstanceID: "desktop-1",
      deviceID: "device-1",
      category: "agent_needs_input",
      sessionID: "00000000-0000-0000-0000-000000000002",
      createdAt: "2026-07-21T00:00:00Z",
      nonce: "nonce",
      ciphertext: "ciphertext",
      authenticationTag: "tag"
    },
    ...overrides
  };
}

async function invoke(handler, { method, url, body = "", headers = {}, remoteAddress = "127.0.0.1" }) {
  const request = Readable.from([Buffer.from(body)]);
  request.method = method;
  request.url = url;
  request.headers = headers;
  request.socket = { remoteAddress };
  let status;
  let responseHeaders;
  let responseBody = "";
  const response = {
    writeHead(nextStatus, nextHeaders) {
      status = nextStatus;
      responseHeaders = nextHeaders;
    },
    end(value = "") {
      responseBody = value;
    }
  };
  await handler(request, response);
  return { status, headers: responseHeaders, body: JSON.parse(responseBody) };
}

class FakeHttp2Stream extends EventEmitter {
  constructor() {
    super();
    this.endedBody = "";
    this.destroyed = false;
  }

  setEncoding() {}

  end(chunk = "") {
    this.endedBody = chunk;
    this.emit("ended", chunk);
  }

  destroy() {
    this.destroyed = true;
    this.emit("close");
  }
}

class FakeHttp2Session extends EventEmitter {
  constructor(onRequest) {
    super();
    this.destroyed = false;
    this.closed = false;
    this.destroyCalls = 0;
    this.closeCalls = 0;
    this.onRequest = onRequest;
  }

  request(headers) {
    const stream = new FakeHttp2Stream();
    this.onRequest(headers, stream, this);
    return stream;
  }

  close() {
    this.closeCalls += 1;
    this.closed = true;
    queueMicrotask(() => this.emit("close"));
  }

  destroy() {
    this.destroyCalls += 1;
    this.destroyed = true;
    this.closed = true;
    queueMicrotask(() => this.emit("close"));
  }
}

async function startLocalHttp2Server(onStream) {
  const server = createHttp2Server();
  const sockets = new Set();
  server.on("session", session => {
    sockets.add(session);
    session.on("close", () => sockets.delete(session));
  });
  server.on("stream", onStream);
  await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return {
    authority: "http://127.0.0.1:" + port,
    server,
    async close() {
      for (const session of sockets) {
        if (!session.destroyed) session.destroy();
      }
      await new Promise(resolve => server.close(resolve));
    }
  };
}

test("validates opaque delivery requests without inspecting plaintext", () => {
  const validatedV1 = validateDeliveryRequest(requestBody());
  assert.equal(validatedV1.envelope.version, 1);
  assert.equal(validatedV1.envelope.ciphertext, "ciphertext");

  const validatedV2 = validateDeliveryRequest(requestBody({
    envelope: { ...requestBody().envelope, version: 2 }
  }));
  assert.equal(validatedV2.envelope.version, 2);
  assert.equal(apnsPayload(validatedV2.envelope).remoteEnvelope.version, 2);

  for (const unsupportedVersion of [0, 3]) {
    assert.throws(
      () => validateDeliveryRequest(requestBody({
        envelope: { ...requestBody().envelope, version: unsupportedVersion }
      })),
      /version/
    );
  }
  assert.throws(
    () => validateDeliveryRequest(requestBody({ platform: "smtp" })),
    /platform/
  );
  assert.throws(
    () => validateDeliveryRequest(requestBody({
      deviceID: "other-device"
    })),
    /device identity/
  );

  // Swift's default JSONEncoder encodes Date as a finite JSON number.
  const numericCreatedAt = validateDeliveryRequest(requestBody({
    envelope: { ...requestBody().envelope, createdAt: 774748800.5 }
  }));
  assert.equal(numericCreatedAt.envelope.createdAt, 774748800.5);
});

test("allowlists only expected envelope fields", async () => {
  const body = requestBody({
    envelope: {
      ...requestBody().envelope,
      extraField: "should-not-forward",
      aps: { alert: "spoofed" },
      plaintext: "secret"
    }
  });
  const validated = validateDeliveryRequest(body);
  assert.deepEqual(Object.keys(validated.envelope).sort(), [
    "authenticationTag",
    "category",
    "ciphertext",
    "createdAt",
    "desktopInstanceID",
    "deviceID",
    "envelopeID",
    "nonce",
    "sessionID",
    "version"
  ]);
  assert.equal("extraField" in validated.envelope, false);
  assert.equal("aps" in validated.envelope, false);
  assert.equal("plaintext" in validated.envelope, false);

  const payload = apnsPayload(body.envelope);
  assert.equal("extraField" in payload.remoteEnvelope, false);
  assert.equal("plaintext" in payload.remoteEnvelope, false);

  let delivered;
  const handler = createRelayRequestHandler({
    environment: {},
    deliver: async value => {
      delivered = value;
    },
    logger: { info() {}, error() {} }
  });
  const response = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify(body)
  });
  assert.equal(response.status, 202);
  assert.equal("extraField" in delivered.envelope, false);
  assert.equal("plaintext" in delivered.envelope, false);
});

test("validates APNs hex device tokens and 4 KB APNs payload size limit", async () => {
  // Valid lowercase/uppercase even-length hex tokens pass.
  assert.equal(
    validateDeliveryRequest(requestBody({ deviceToken: "0123456789abcdef".repeat(4) })).deviceToken.length,
    64
  );
  assert.equal(
    validateDeliveryRequest(requestBody({ deviceToken: "ABCDEF0123456789".repeat(8) })).deviceToken.length,
    128
  );

  // Invalid APNs tokens fail with RelayValidationError.
  for (const badToken of [
    "z".repeat(64),
    "a".repeat(63),
    "a".repeat(65),
    "../" + "a".repeat(64),
    "a".repeat(32) + " " + "a".repeat(31),
    "short"
  ]) {
    assert.throws(
      () => validateDeliveryRequest(requestBody({ deviceToken: badToken })),
      RelayValidationError
    );
  }

  // FCM tokens are not restricted to hex.
  const fcmValidated = validateDeliveryRequest(requestBody({
    platform: "fcm",
    deviceToken: "cXaMpLe_Token:APA91b-12345"
  }));
  assert.equal(fcmValidated.platform, "fcm");

  // 4 KB APNs payload limit enforced in validateDeliveryRequest and deliverAPNs.
  const oversized = requestBody({
    envelope: {
      ...requestBody().envelope,
      ciphertext: "a".repeat(MAX_APNS_PAYLOAD_BYTES)
    }
  });
  assert.throws(() => validateDeliveryRequest(oversized), RelayValidationError);
  await assert.rejects(
    () => deliverAPNs(oversized, apnsEnv()),
    RelayValidationError
  );

  // Multi-byte UTF-8 characters are counted by byte length, not JS string length.
  const multibyteOversized = requestBody({
    envelope: {
      ...requestBody().envelope,
      ciphertext: "\u2603".repeat(1_400) // 4200 UTF-8 bytes
    }
  });
  assert.throws(() => validateDeliveryRequest(multibyteOversized), RelayValidationError);

  // Boundary check: exact 4096-byte payload succeeds.
  const baseBody = requestBody({
    envelope: { ...requestBody().envelope, ciphertext: "x" }
  });
  const baseBytes = Buffer.byteLength(JSON.stringify(apnsPayload(baseBody.envelope)), "utf8");
  const exactCiphertextLength = 1 + (MAX_APNS_PAYLOAD_BYTES - baseBytes);
  const exactBody = requestBody({
    envelope: { ...requestBody().envelope, ciphertext: "x".repeat(exactCiphertextLength) }
  });
  assert.equal(
    Buffer.byteLength(JSON.stringify(apnsPayload(exactBody.envelope)), "utf8"),
    MAX_APNS_PAYLOAD_BYTES
  );
  assert.equal(validateDeliveryRequest(exactBody).platform, "apns");

  const oneOver = requestBody({
    envelope: { ...requestBody().envelope, ciphertext: "x".repeat(exactCiphertextLength + 1) }
  });
  assert.throws(() => validateDeliveryRequest(oneOver), RelayValidationError);
});

test("builds generic provider content and forwards the encrypted envelope", () => {
  assert.deepEqual(notificationContent("completed"), {
    title: "RepoPrompt run completed",
    body: "A remote run is complete."
  });
  const payload = apnsPayload(requestBody().envelope);
  assert.equal(payload.aps.alert.title, "RepoPrompt needs your input");
  assert.deepEqual(payload.remoteEnvelope, requestBody().envelope);
});

test("relay health and notification endpoint return bounded responses", async () => {
  const calls = [];
  const handler = createRelayRequestHandler({
    environment: {},
    deliver: async value => {
      calls.push(value);
    },
    logger: { info() {}, error() {} }
  });
  const health = await invoke(handler, { method: "GET", url: "/healthz" });
  assert.equal(health.status, 200);
  assert.deepEqual(health.body, { status: "ok" });

  const response = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify(requestBody())
  });
  assert.equal(response.status, 202);
  assert.deepEqual(response.body, { accepted: true });
  assert.equal(calls.length, 1);

  const oversized = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify({
      ...requestBody(),
      deviceToken: "x".repeat(MAX_BODY_BYTES)
    })
  });
  assert.equal(oversized.status, 400);
});

test("deliverAPNs reuses HTTP/2 sessions, caches ES256 JWTs, and destroys sessions cleanly", async () => {
  const receivedHeaders = [];
  const server = await startLocalHttp2Server((stream, headers) => {
    receivedHeaders.push(headers);
    let data = "";
    stream.setEncoding("utf8");
    stream.on("data", chunk => { data += chunk; });
    stream.on("end", () => {
      assert.ok(JSON.parse(data).remoteEnvelope);
      stream.respond({ ":status": 200 });
      stream.end('{"ok":true}');
    });
  });

  const sessionCache = new Map();
  const tokenCache = new Map();
  let currentTimeMs = 1_700_000_000_000;
  let connectCount = 0;

  const { connect: realConnect } = await import("node:http2");
  const countingConnect = authority => {
    connectCount += 1;
    return realConnect(authority);
  };

  try {
    const req = validateDeliveryRequest(requestBody());
    const env = apnsEnv();

    const first = await deliverAPNs(req, env, {
      authority: server.authority,
      connect: countingConnect,
      now: () => currentTimeMs,
      sessionCache,
      tokenCache
    });
    assert.equal(first.provider, "apns");
    assert.equal(connectCount, 1);

    // Advance 30 minutes (within 45-minute TTL): same HTTP/2 session AND same JWT.
    currentTimeMs += 30 * 60 * 1_000;
    await deliverAPNs(req, env, {
      authority: server.authority,
      connect: countingConnect,
      now: () => currentTimeMs,
      sessionCache,
      tokenCache
    });
    assert.equal(connectCount, 1);
    assert.equal(receivedHeaders[0].authorization, receivedHeaders[1].authorization);

    // Verify JWT structure and ES256 signature.
    const jwt = receivedHeaders[0].authorization.replace(/^bearer /, "");
    const [encodedHeader, encodedPayload, encodedSig] = jwt.split(".");
    assert.deepEqual(JSON.parse(Buffer.from(encodedHeader, "base64url").toString("utf8")), {
      alg: "ES256",
      kid: "KEY1234567"
    });
    assert.deepEqual(JSON.parse(Buffer.from(encodedPayload, "base64url").toString("utf8")), {
      iss: "TEAM123456",
      iat: 1_700_000_000
    });
    const validSig = verify(
      "sha256",
      Buffer.from(encodedHeader + "." + encodedPayload),
      { key: APNS_TEST_PUBLIC_KEY, dsaEncoding: "ieee-p1363" },
      Buffer.from(encodedSig, "base64url")
    );
    assert.equal(validSig, true);

    // Advance past 45-minute TTL: same HTTP/2 session, freshly minted JWT.
    currentTimeMs = 1_700_000_000_000 + APNS_TOKEN_TTL_SECONDS * 1_000;
    await deliverAPNs(req, env, {
      authority: server.authority,
      connect: countingConnect,
      now: () => currentTimeMs,
      sessionCache,
      tokenCache
    });
    assert.equal(connectCount, 1);
    assert.notEqual(receivedHeaders[1].authorization, receivedHeaders[2].authorization);

    // Explicit cleanup destroys the cached session.
    const cachedEntry = sessionCache.get(server.authority);
    assert.ok(cachedEntry);
    destroyAPNsSessions(sessionCache);
    assert.equal(sessionCache.size, 0);
    assert.equal(cachedEntry.client.destroyed, true);
  } finally {
    destroyAPNsSessions(sessionCache);
    await server.close();
  }
});

test("deliverAPNs handles session errors, goaway, and timeouts by destroying and recreating sessions", async () => {
  const req = validateDeliveryRequest(requestBody());
  const env = apnsEnv();
  const sessionCache = new Map();
  const tokenCache = new Map();
  const sessions = [];

  // 1) Session error while in-flight destroys client without crashing Node and recovers on retry.
  let mode = "error-in-flight";
  const fakeConnect = () => {
    const session = new FakeHttp2Session((_headers, stream, owner) => {
      stream.on("ended", () => {
        if (mode === "error-in-flight") {
          queueMicrotask(() => owner.emit("error", new Error("ECONNRESET")));
        } else if (mode === "timeout") {
          // Intentionally never respond so timeout triggers.
        } else if (mode === "goaway-after-ok") {
          queueMicrotask(() => {
            stream.emit("response", { ":status": 200 });
            stream.emit("end");
            owner.emit("goaway", 0, 0, Buffer.alloc(0));
          });
        } else {
          queueMicrotask(() => {
            stream.emit("response", { ":status": 200 });
            stream.emit("end");
          });
        }
      });
    });
    sessions.push(session);
    return session;
  };

  await assert.rejects(
    () => deliverAPNs(req, env, {
      authority: "https://apns.test",
      connect: fakeConnect,
      sessionCache,
      tokenCache
    }),
    /ECONNRESET/
  );
  assert.equal(sessions.length, 1);
  assert.equal(sessions[0].destroyCalls, 1);
  assert.equal(sessions[0].destroyed, true);
  assert.equal(sessionCache.size, 0);

  // 2) Timeout destroys the client (not only close) and evicts the session.
  mode = "timeout";
  await assert.rejects(
    () => deliverAPNs(req, env, {
      authority: "https://apns.test",
      connect: fakeConnect,
      timeoutMs: 25,
      sessionCache,
      tokenCache
    }),
    /timed out/
  );
  assert.equal(sessions.length, 2);
  assert.equal(sessions[1].destroyCalls, 1);
  assert.equal(sessions[1].closeCalls, 0);
  assert.equal(sessions[1].destroyed, true);
  assert.equal(sessionCache.size, 0);

  // 3) GOAWAY evicts session so next request creates a new session; idle session errors don't throw.
  mode = "goaway-after-ok";
  const ok1 = await deliverAPNs(req, env, {
    authority: "https://apns.test",
    connect: fakeConnect,
    sessionCache,
    tokenCache
  });
  assert.equal(ok1.provider, "apns");
  assert.equal(sessions.length, 3);
  assert.equal(sessions[2].closeCalls, 1);
  assert.equal(sessionCache.size, 0);

  mode = "ok";
  const ok2 = await deliverAPNs(req, env, {
    authority: "https://apns.test",
    connect: fakeConnect,
    sessionCache,
    tokenCache
  });
  assert.equal(ok2.provider, "apns");
  assert.equal(sessions.length, 4);
  assert.equal(sessionCache.size, 1);

  // Idle session emits error -> caught by session error listener, destroyed, evicted.
  sessions[3].emit("error", new Error("idle socket error"));
  assert.equal(sessions[3].destroyCalls, 1);
  assert.equal(sessionCache.size, 0);

  // Next request transparently creates a fresh 5th session.
  const ok3 = await deliverAPNs(req, env, {
    authority: "https://apns.test",
    connect: fakeConnect,
    sessionCache,
    tokenCache
  });
  assert.equal(ok3.provider, "apns");
  assert.equal(sessions.length, 5);

  destroyAPNsSessions(sessionCache);
  assert.equal(sessions[4].destroyed, true);
});

test("deliverFCM caches OAuth tokens until refresh buffer and enforces fetch timeouts", async () => {
  const tokenCache = new Map();
  let currentTimeMs = 1_700_000_000_000;
  let oauthCalls = 0;
  let fcmCalls = 0;
  const seenSignals = [];
  const seenAuthHeaders = [];
  const seenPayloads = [];

  const fetchImpl = async (url, init) => {
    seenSignals.push(init.signal);
    if (url === "https://oauth2.googleapis.com/token") {
      oauthCalls += 1;
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            access_token: "token-" + oauthCalls,
            expires_in: 3_600
          };
        }
      };
    }
    fcmCalls += 1;
    seenAuthHeaders.push(init.headers.authorization);
    seenPayloads.push(JSON.parse(init.body));
    return { ok: true, status: 200 };
  };

  const req = validateDeliveryRequest(requestBody({
    platform: "fcm",
    deviceToken: "fcm-device-token:APA91b_test",
    envelope: {
      ...requestBody().envelope,
      injectedKey: "must-be-stripped"
    }
  }));
  const env = fcmEnv();

  // First call fetches OAuth token + sends FCM message.
  await deliverFCM(req, env, { fetchImpl, now: () => currentTimeMs, tokenCache });
  assert.equal(oauthCalls, 1);
  assert.equal(fcmCalls, 1);
  assert.equal(seenAuthHeaders[0], "Bearer token-1");
  assert.ok(seenSignals[0] instanceof AbortSignal);
  assert.ok(seenSignals[1] instanceof AbortSignal);

  // Allowlisted envelope in FCM payload.
  const forwardedEnvelope = JSON.parse(seenPayloads[0].message.data.remoteEnvelope);
  assert.equal("injectedKey" in forwardedEnvelope, false);

  // 1 second before refresh threshold (3600 - 60 - 1 = 3539s): cached token reused.
  currentTimeMs += (3_600 - FCM_TOKEN_REFRESH_BUFFER_SECONDS - 1) * 1_000;
  await deliverFCM(req, env, { fetchImpl, now: () => currentTimeMs, tokenCache });
  assert.equal(oauthCalls, 1);
  assert.equal(fcmCalls, 2);
  assert.equal(seenAuthHeaders[1], "Bearer token-1");

  // At refresh threshold (60s before expiry): fresh OAuth token minted.
  currentTimeMs += 1_000;
  await deliverFCM(req, env, { fetchImpl, now: () => currentTimeMs, tokenCache });
  assert.equal(oauthCalls, 2);
  assert.equal(fcmCalls, 3);
  assert.equal(seenAuthHeaders[2], "Bearer token-2");

  // Concurrent cold-cache calls share a single OAuth token fetch.
  const concurrentCache = new Map();
  let concurrentOauthCalls = 0;
  let concurrentFcmCalls = 0;
  const concurrentFetch = async url => {
    if (url === "https://oauth2.googleapis.com/token") {
      concurrentOauthCalls += 1;
      await new Promise(resolve => setTimeout(resolve, 10));
      return {
        ok: true,
        status: 200,
        async json() {
          return { access_token: "shared-token", expires_in: 3_600 };
        }
      };
    }
    concurrentFcmCalls += 1;
    return { ok: true, status: 200 };
  };
  await Promise.all([
    deliverFCM(req, env, { fetchImpl: concurrentFetch, now: () => currentTimeMs, tokenCache: concurrentCache }),
    deliverFCM(req, env, { fetchImpl: concurrentFetch, now: () => currentTimeMs, tokenCache: concurrentCache })
  ]);
  assert.equal(concurrentOauthCalls, 1);
  assert.equal(concurrentFcmCalls, 2);

  // OAuth timeout aborts via AbortSignal.timeout.
  const abortingFetch = (url, init) => new Promise((_resolve, reject) => {
    init.signal.addEventListener("abort", () => reject(init.signal.reason), { once: true });
  });
  await assert.rejects(
    () => deliverFCM(req, env, {
      fetchImpl: abortingFetch,
      timeoutMs: 20,
      now: () => currentTimeMs,
      tokenCache: new Map()
    }),
    error => error?.name === "TimeoutError" || error?.name === "AbortError"
  );

  // FCM send timeout aborts via AbortSignal.timeout even when OAuth token is cached.
  await assert.rejects(
    () => deliverFCM(req, env, {
      fetchImpl: abortingFetch,
      timeoutMs: 20,
      now: () => currentTimeMs,
      tokenCache
    }),
    error => error?.name === "TimeoutError" || error?.name === "AbortError"
  );
});

test("distinguishes RelayConfigurationError (500 + logged) from RelayValidationError (400) and provider error (502)", async () => {
  // Missing APNs configuration -> RelayConfigurationError -> HTTP 500 + logged.
  const configErrors = [];
  const handlerWithRealDeliver = createRelayRequestHandler({
    environment: {},
    deliver: deliverNotification,
    logger: {
      info() {},
      error(msg) {
        configErrors.push(msg);
      }
    }
  });

  const missingApns = await invoke(handlerWithRealDeliver, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify(requestBody({ platform: "apns" }))
  });
  assert.equal(missingApns.status, 500);
  assert.deepEqual(missingApns.body, { error: "server_misconfigured" });
  assert.equal(configErrors.length, 1);
  assert.match(configErrors[0], /APNS_KEY_ID/);

  // Invalid APNs private key -> RelayConfigurationError -> HTTP 500.
  await assert.rejects(
    () => deliverAPNs(validateDeliveryRequest(requestBody()), apnsEnv({
      APNS_PRIVATE_KEY: "not-a-valid-pem-key"
    }), { tokenCache: new Map() }),
    RelayConfigurationError
  );

  // Invalid FCM JSON -> RelayConfigurationError -> HTTP 500 + logged.
  const fcmErrors = [];
  const badFcmHandler = createRelayRequestHandler({
    environment: { FCM_SERVICE_ACCOUNT_JSON: "{not-json" },
    deliver: deliverNotification,
    logger: {
      info() {},
      error(msg) {
        fcmErrors.push(msg);
      }
    }
  });
  const badFcm = await invoke(badFcmHandler, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify(requestBody({
      platform: "fcm",
      deviceToken: "fcm-token-123"
    }))
  });
  assert.equal(badFcm.status, 500);
  assert.deepEqual(badFcm.body, { error: "server_misconfigured" });
  assert.equal(fcmErrors.length, 1);
  assert.match(fcmErrors[0], /FCM_SERVICE_ACCOUNT_JSON/);

  // Client validation error -> HTTP 400 and NO server error log.
  const validationErrors = [];
  const validationHandler = createRelayRequestHandler({
    environment: {},
    deliver: async () => {},
    logger: {
      info() {},
      error(msg) {
        validationErrors.push(msg);
      }
    }
  });
  const invalidReq = await invoke(validationHandler, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify(requestBody({ deviceToken: "not-hex" }))
  });
  assert.equal(invalidReq.status, 400);
  assert.deepEqual(invalidReq.body, { error: "invalid_request" });
  assert.equal(validationErrors.length, 0);

  // Upstream provider error -> HTTP 502 + logged.
  const providerErrors = [];
  const failingProviderHandler = createRelayRequestHandler({
    environment: {},
    deliver: async () => {
      throw new Error("APNs returned HTTP 503.");
    },
    logger: {
      info() {},
      error(msg) {
        providerErrors.push(msg);
      }
    }
  });
  const failedDelivery = await invoke(failingProviderHandler, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify(requestBody())
  });
  assert.equal(failedDelivery.status, 502);
  assert.deepEqual(failedDelivery.body, { error: "provider_unavailable" });
  assert.equal(providerErrors.length, 1);

  // Invalid rate-limit env config -> HTTP 500 + logged.
  const rateConfigErrors = [];
  const badRateConfigHandler = createRelayRequestHandler({
    environment: { RELAY_RATE_LIMIT_MAX: "0" },
    deliver: async () => {},
    logger: {
      info() {},
      error(msg) {
        rateConfigErrors.push(msg);
      }
    }
  });
  const badRateConfig = await invoke(badRateConfigHandler, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify(requestBody())
  });
  assert.equal(badRateConfig.status, 500);
  assert.deepEqual(badRateConfig.body, { error: "server_misconfigured" });
  assert.equal(rateConfigErrors.length, 1);
});

test("enforces bearer-token authentication on /v1/notify when RELAY_AUTH_TOKEN is configured", async () => {
  const delivered = [];
  const handler = createRelayRequestHandler({
    environment: { RELAY_AUTH_TOKEN: "super-secret-relay-token" },
    deliver: async value => {
      delivered.push(value);
    },
    logger: { info() {}, error() {} }
  });

  // /healthz remains unauthenticated.
  const health = await invoke(handler, { method: "GET", url: "/healthz" });
  assert.equal(health.status, 200);

  // Missing Authorization header -> 401.
  const missingAuth = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: JSON.stringify(requestBody())
  });
  assert.equal(missingAuth.status, 401);
  assert.deepEqual(missingAuth.body, { error: "unauthorized" });
  assert.match(missingAuth.headers["www-authenticate"], /^Bearer /);

  // Wrong token (same length and different length) and wrong scheme -> 401.
  for (const authHeader of [
    "Bearer wrong-secret-relay-token",
    "Bearer short",
    "Basic c3VwZXI6c2VjcmV0"
  ]) {
    const unauthorized = await invoke(handler, {
      method: "POST",
      url: "/v1/notify",
      headers: { authorization: authHeader },
      body: JSON.stringify(requestBody())
    });
    assert.equal(unauthorized.status, 401);
  }
  assert.equal(delivered.length, 0);

  // Valid bearer token -> 202.
  const authorized = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    headers: { Authorization: "Bearer super-secret-relay-token" },
    body: JSON.stringify(requestBody())
  });
  assert.equal(authorized.status, 202);
  assert.deepEqual(authorized.body, { accepted: true });
  assert.equal(delivered.length, 1);
});

test("rate limits /v1/notify per IP with Retry-After and resets after window", async () => {
  let currentTimeMs = 1_700_000_000_000;
  const handler = createRelayRequestHandler({
    environment: {
      RELAY_RATE_LIMIT_MAX: "2",
      RELAY_RATE_LIMIT_WINDOW_MS: "10000"
    },
    deliver: async () => {},
    logger: { info() {}, error() {} },
    now: () => currentTimeMs
  });

  const payload = JSON.stringify(requestBody());
  const first = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.1"
  });
  const second = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.1"
  });
  assert.equal(first.status, 202);
  assert.equal(second.status, 202);

  // 3rd request from same IP within window -> 429 with Retry-After.
  currentTimeMs += 2_500;
  const limited = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.1"
  });
  assert.equal(limited.status, 429);
  assert.deepEqual(limited.body, { error: "rate_limited" });
  assert.equal(limited.headers["retry-after"], "8");

  // Spoofing X-Forwarded-For does not bypass rate limit when RELAY_TRUST_PROXY is unset.
  const spoofed = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.1",
    headers: { "x-forwarded-for": "203.0.113.9" }
  });
  assert.equal(spoofed.status, 429);

  // Different IP is unaffected.
  const otherIP = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.2"
  });
  assert.equal(otherIP.status, 202);

  // /healthz is unaffected by rate limit.
  const health = await invoke(handler, {
    method: "GET",
    url: "/healthz",
    remoteAddress: "10.0.0.1"
  });
  assert.equal(health.status, 200);

  // After window expires, 10.0.0.1 can send again.
  currentTimeMs += 7_500;
  const afterWindow = await invoke(handler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.1"
  });
  assert.equal(afterWindow.status, 202);

  // When RELAY_TRUST_PROXY=1, rate limiting keys on the leftmost X-Forwarded-For IP.
  const proxyHandler = createRelayRequestHandler({
    environment: {
      RELAY_RATE_LIMIT_MAX: "1",
      RELAY_RATE_LIMIT_WINDOW_MS: "10000",
      RELAY_TRUST_PROXY: "1"
    },
    deliver: async () => {},
    logger: { info() {}, error() {} },
    now: () => currentTimeMs
  });
  const proxied1 = await invoke(proxyHandler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.99",
    headers: { "x-forwarded-for": "198.51.100.10, 10.0.0.99" }
  });
  const proxied2 = await invoke(proxyHandler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.99",
    headers: { "x-forwarded-for": "198.51.100.10, 10.0.0.99" }
  });
  const proxiedOtherClient = await invoke(proxyHandler, {
    method: "POST",
    url: "/v1/notify",
    body: payload,
    remoteAddress: "10.0.0.99",
    headers: { "x-forwarded-for": "198.51.100.11, 10.0.0.99" }
  });
  assert.equal(proxied1.status, 202);
  assert.equal(proxied2.status, 429);
  assert.equal(proxiedOtherClient.status, 202);
});

test("deliverAPNs recovers from real HTTP/2 GOAWAY and selects production vs sandbox authority", async () => {
  let serverSessionCount = 0;
  const h2Server = await startLocalHttp2Server(stream => {
    stream.respond({ ":status": 200 });
    stream.end("{}");
    if (serverSessionCount === 1) {
      stream.session.goaway(0);
    }
  });
  h2Server.server.on("session", () => {
    serverSessionCount += 1;
  });

  const sessionCache = new Map();
  const tokenCache = new Map();
  try {
    const req = validateDeliveryRequest(requestBody());
    const env = apnsEnv();
    await deliverAPNs(req, env, { authority: h2Server.authority, sessionCache, tokenCache });
    // Wait a tick for the GOAWAY frame to arrive over loopback.
    await new Promise(resolve => setTimeout(resolve, 25));
    await deliverAPNs(req, env, { authority: h2Server.authority, sessionCache, tokenCache });
    assert.equal(serverSessionCount, 2);

    // Authority selection defaults to sandbox unless APNS_PRODUCTION=1.
    const seenAuthorities = [];
    const stubConnect = authority => {
      seenAuthorities.push(authority);
      return new FakeHttp2Session((_headers, stream) => {
        stream.on("ended", () => {
          queueMicrotask(() => {
            stream.emit("response", { ":status": 200 });
            stream.emit("end");
          });
        });
      });
    };
    const authCache = new Map();
    await deliverAPNs(req, apnsEnv(), { connect: stubConnect, sessionCache: authCache, tokenCache });
    await deliverAPNs(req, apnsEnv({ APNS_PRODUCTION: "1" }), {
      connect: stubConnect,
      sessionCache: authCache,
      tokenCache
    });
    assert.deepEqual(seenAuthorities, [
      "https://api.sandbox.push.apple.com",
      "https://api.push.apple.com"
    ]);
    destroyAPNsSessions(authCache);
  } finally {
    destroyAPNsSessions(sessionCache);
    await h2Server.close();
  }
});

test("deliverAPNs evicts cached JWT on HTTP 403 so the next request re-signs immediately", async () => {
  const req = validateDeliveryRequest(requestBody());
  const env = apnsEnv();
  const sessionCache = new Map();
  const tokenCache = new Map();
  let currentTimeMs = 1_700_000_000_000;
  const statuses = [200, 503, 403, 200];
  const seenAuthHeaders = [];

  const fakeConnect = () => new FakeHttp2Session((headers, stream) => {
    seenAuthHeaders.push(headers.authorization);
    const nextStatus = statuses.shift();
    stream.on("ended", () => {
      queueMicrotask(() => {
        stream.emit("response", { ":status": nextStatus });
        stream.emit("end");
      });
    });
  });

  try {
    // 1) Initial 200 caches the JWT.
    await deliverAPNs(req, env, {
      authority: "https://apns.test",
      connect: fakeConnect,
      now: () => currentTimeMs,
      sessionCache,
      tokenCache
    });
    assert.equal(tokenCache.size, 1);

    // 2) Non-403 failure (503) keeps the cached JWT.
    currentTimeMs += 10_000;
    await assert.rejects(
      () => deliverAPNs(req, env, {
        authority: "https://apns.test",
        connect: fakeConnect,
        now: () => currentTimeMs,
        sessionCache,
        tokenCache
      }),
      /HTTP 503/
    );
    assert.equal(tokenCache.size, 1);
    assert.equal(seenAuthHeaders[1], seenAuthHeaders[0]);

    // 3) HTTP 403 evicts the cached JWT before throwing.
    currentTimeMs += 10_000;
    await assert.rejects(
      () => deliverAPNs(req, env, {
        authority: "https://apns.test",
        connect: fakeConnect,
        now: () => currentTimeMs,
        sessionCache,
        tokenCache
      }),
      /HTTP 403/
    );
    assert.equal(tokenCache.size, 0);
    assert.equal(seenAuthHeaders[2], seenAuthHeaders[0]);

    // 4) Next call (well within 45-min TTL) immediately re-signs a fresh JWT.
    currentTimeMs += 10_000;
    await deliverAPNs(req, env, {
      authority: "https://apns.test",
      connect: fakeConnect,
      now: () => currentTimeMs,
      sessionCache,
      tokenCache
    });
    assert.equal(tokenCache.size, 1);
    assert.notEqual(seenAuthHeaders[3], seenAuthHeaders[0]);
    const payload = JSON.parse(
      Buffer.from(seenAuthHeaders[3].replace(/^bearer /, "").split(".")[1], "base64url").toString("utf8")
    );
    assert.equal(payload.iat, Math.floor(currentTimeMs / 1_000));
  } finally {
    destroyAPNsSessions(sessionCache);
  }
});

test("deliverFCM evicts cached OAuth token on HTTP 401 so the next request fetches a fresh token", async () => {
  const req = validateDeliveryRequest(requestBody({
    platform: "fcm",
    deviceToken: "fcm-device-token:APA91b_401"
  }));
  const env = fcmEnv();
  const tokenCache = new Map();
  let currentTimeMs = 1_700_000_000_000;
  let oauthCalls = 0;
  const fcmStatuses = [200, 500, 401, 200];
  const seenAuthHeaders = [];

  const fetchImpl = async (url, init) => {
    if (url === "https://oauth2.googleapis.com/token") {
      oauthCalls += 1;
      return {
        ok: true,
        status: 200,
        async json() {
          return {
            access_token: "fcm-token-" + oauthCalls,
            expires_in: 3_600
          };
        }
      };
    }
    seenAuthHeaders.push(init.headers.authorization);
    const status = fcmStatuses.shift();
    return { ok: status >= 200 && status < 300, status };
  };

  // 1) Initial 200 caches token-1.
  await deliverFCM(req, env, { fetchImpl, now: () => currentTimeMs, tokenCache });
  assert.equal(oauthCalls, 1);
  assert.equal(tokenCache.size, 1);
  assert.equal(seenAuthHeaders[0], "Bearer fcm-token-1");

  // 2) Non-401 error (500) keeps cached token-1.
  currentTimeMs += 10_000;
  await assert.rejects(
    () => deliverFCM(req, env, { fetchImpl, now: () => currentTimeMs, tokenCache }),
    /HTTP 500/
  );
  assert.equal(oauthCalls, 1);
  assert.equal(tokenCache.size, 1);
  assert.equal(seenAuthHeaders[1], "Bearer fcm-token-1");

  // 3) HTTP 401 evicts cached token-1 before throwing.
  currentTimeMs += 10_000;
  await assert.rejects(
    () => deliverFCM(req, env, { fetchImpl, now: () => currentTimeMs, tokenCache }),
    /HTTP 401/
  );
  assert.equal(oauthCalls, 1);
  assert.equal(tokenCache.size, 0);
  assert.equal(seenAuthHeaders[2], "Bearer fcm-token-1");

  // 4) Next call (well within 3600s TTL) immediately fetches token-2 from OAuth.
  currentTimeMs += 10_000;
  await deliverFCM(req, env, { fetchImpl, now: () => currentTimeMs, tokenCache });
  assert.equal(oauthCalls, 2);
  assert.equal(tokenCache.size, 1);
  assert.equal(seenAuthHeaders[3], "Bearer fcm-token-2");
});

test("createRelayServer destroys cached APNs sessions on shutdown", async () => {
  resetRelayCaches();
  let createdClient;
  const { connect: realConnect } = await import("node:http2");
  const h2Server = await startLocalHttp2Server(stream => {
    stream.respond({ ":status": 200 });
    stream.end("{}");
  });

  try {
    await deliverAPNs(validateDeliveryRequest(requestBody()), apnsEnv(), {
      authority: h2Server.authority,
      connect: authority => {
        createdClient = realConnect(authority);
        return createdClient;
      }
    });
    assert.equal(createdClient.destroyed, false);
    const relayServer = createRelayServer({
      environment: {},
      deliver: async () => {},
      logger: { info() {}, error() {} }
    });
    await new Promise(resolve => relayServer.listen(0, "127.0.0.1", resolve));
    await new Promise(resolve => relayServer.close(resolve));
    assert.equal(createdClient.destroyed, true);
  } finally {
    resetRelayCaches();
    await h2Server.close();
  }
});
