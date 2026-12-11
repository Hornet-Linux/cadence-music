import { test } from "node:test";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { buildApp } from "../app.js";
import { openDb } from "../db.js";
import { createLocalUser } from "./users.js";
import { formatUserCode, normalizeUserCode } from "./devicePairing.js";
import { deviceLabel } from "./sessions.js";

async function setup() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "uma-pairing-"));
  const db = openDb(":memory:");
  await createLocalUser(db, { username: "alice", password: "alice-password" });
  const app = await buildApp({
    config: { host: "127.0.0.1", port: 0, dataDir: dir, musicDir: dir, scanIntervalMinutes: 0, trustProxy: false, logLevel: "silent" },
    db,
    secret: "s".repeat(64),
    logger: false,
    onSetupCode: () => undefined,
    plugins: [],
  });
  const login = await app.inject({ method: "POST", url: "/api/auth/login", payload: { username: "alice", password: "alice-password" } });
  const phone = { authorization: `Bearer ${login.json().token as string}` };
  const close = async () => {
    await app.close();
    db.close();
    fs.rmSync(dir, { recursive: true, force: true });
  };
  return { app, db, phone, close };
}

type App = Awaited<ReturnType<typeof setup>>["app"];

async function start(app: App, deviceName?: string) {
  const res = await app.inject({
    method: "POST",
    url: "/api/auth/device/start",
    payload: { deviceName },
    headers: { "user-agent": "Cadence-tvOS/0.1 (Apple TV)" },
  });
  assert.equal(res.statusCode, 200);
  return res.json() as { deviceCode: string; userCode: string; verificationUrl: string; expiresIn: number; interval: number };
}

const poll = (app: App, deviceCode: string) =>
  app.inject({ method: "POST", url: "/api/auth/device/poll", payload: { deviceCode } });

test("user codes are formatted and parsed leniently", () => {
  assert.equal(formatUserCode("BCDFGHJK"), "BCDF-GHJK");
  assert.equal(normalizeUserCode("bcdf-ghjk"), "BCDFGHJK");
  assert.equal(normalizeUserCode(" BCDF GHJK "), "BCDFGHJK");
  assert.equal(normalizeUserCode("BCDF-GHJA"), null); // vowels are never issued
  assert.equal(normalizeUserCode("BCDF"), null);
  assert.equal(normalizeUserCode(42), null);
});

test("a TV pairs with a phone: start, wait, approve, then poll once", async () => {
  const t = await setup();
  const started = await start(t.app, "Living room");
  assert.match(started.userCode, /^[BCDFGHJKLMNPQRSTVWXZ]{4}-[BCDFGHJKLMNPQRSTVWXZ]{4}$/);
  assert.ok(started.deviceCode.length >= 40);
  assert.match(started.verificationUrl, new RegExp(`^http://[\\w.:-]+/link\\?code=${started.userCode.replace("-", "")}$`));

  assert.deepEqual((await poll(t.app, started.deviceCode)).json(), { status: "pending" });

  const info = await t.app.inject({ method: "GET", url: `/api/auth/device/info?code=${started.userCode}`, headers: t.phone });
  assert.equal(info.statusCode, 200);
  assert.equal(info.json().deviceName, "Living room");
  assert.equal(info.json().alreadyApproved, false);

  const approve = await t.app.inject({ method: "POST", url: "/api/auth/device/approve", payload: { userCode: started.userCode }, headers: t.phone });
  assert.equal(approve.statusCode, 204);

  await new Promise((r) => setTimeout(r, 1100)); // polls are spaced
  const done = await poll(t.app, started.deviceCode);
  assert.equal(done.statusCode, 200);
  const body = done.json() as { status: string; token: string; user: { username: string } };
  assert.equal(body.status, "approved");
  assert.equal(body.user.username, "alice");
  const me = await t.app.inject({ method: "GET", url: "/api/me", headers: { authorization: `Bearer ${body.token}` } });
  assert.equal(me.statusCode, 200);

  // The pairing is spent: the same device code never yields a second session.
  assert.equal((await poll(t.app, started.deviceCode)).statusCode, 410);
  await t.close();
});

test("the session made for the TV is labelled as an Apple TV", async () => {
  assert.equal(deviceLabel("Cadence-tvOS/0.1 (Apple TV)"), "Cadence for Apple TV");
  const t = await setup();
  const started = await start(t.app);
  await t.app.inject({ method: "POST", url: "/api/auth/device/approve", payload: { userCode: started.userCode }, headers: t.phone });
  await new Promise((r) => setTimeout(r, 1100));
  const done = await t.app.inject({
    method: "POST",
    url: "/api/auth/device/poll",
    payload: { deviceCode: started.deviceCode },
    headers: { "user-agent": "Cadence-tvOS/0.1 (Apple TV)" },
  });
  const sessions = await t.app.inject({
    method: "GET",
    url: "/api/me/sessions",
    headers: { authorization: `Bearer ${done.json().token as string}` },
  });
  assert.ok((sessions.json().items as { device: string }[]).some((s) => s.device === "Cadence for Apple TV"));
  await t.close();
});

test("approving needs a signed-in person; a signed-out phone can't link anything", async () => {
  const t = await setup();
  const started = await start(t.app);
  const approve = await t.app.inject({ method: "POST", url: "/api/auth/device/approve", payload: { userCode: started.userCode } });
  assert.equal(approve.statusCode, 401);
  const info = await t.app.inject({ method: "GET", url: `/api/auth/device/info?code=${started.userCode}` });
  assert.equal(info.statusCode, 401);
  assert.deepEqual((await poll(t.app, started.deviceCode)).json(), { status: "pending" });
  await t.close();
});

test("a refused pairing ends with access_denied", async () => {
  const t = await setup();
  const started = await start(t.app);
  const res = await t.app.inject({
    method: "POST",
    url: "/api/auth/device/approve",
    payload: { userCode: started.userCode, approve: false },
    headers: t.phone,
  });
  assert.equal(res.statusCode, 204);
  await new Promise((r) => setTimeout(r, 1100));
  const done = await poll(t.app, started.deviceCode);
  assert.equal(done.statusCode, 403);
  assert.equal(done.json().error, "access_denied");
  await t.close();
});

test("unknown codes are refused and guessing is rate limited", async () => {
  const t = await setup();
  const bad = await t.app.inject({ method: "POST", url: "/api/auth/device/approve", payload: { userCode: "BCDFGHJK" }, headers: t.phone });
  assert.equal(bad.statusCode, 404);
  const malformed = await t.app.inject({ method: "POST", url: "/api/auth/device/approve", payload: { userCode: "nope" }, headers: t.phone });
  assert.equal(malformed.statusCode, 400);
  for (let i = 0; i < 12; i++) {
    await t.app.inject({ method: "POST", url: "/api/auth/device/approve", payload: { userCode: "BCDFGHJK" }, headers: t.phone });
  }
  const limited = await t.app.inject({ method: "POST", url: "/api/auth/device/approve", payload: { userCode: "BCDFGHJK" }, headers: t.phone });
  assert.equal(limited.statusCode, 429);
  assert.equal((await poll(t.app, "x".repeat(43))).statusCode, 410);
  assert.equal((await poll(t.app, "short")).statusCode, 400);
  await t.close();
});

test("polling too fast is told to slow down, and a switched-off account can't finish pairing", async () => {
  const t = await setup();
  const started = await start(t.app);
  assert.equal((await poll(t.app, started.deviceCode)).statusCode, 200);
  assert.equal((await poll(t.app, started.deviceCode)).statusCode, 429);
  await t.app.inject({ method: "POST", url: "/api/auth/device/approve", payload: { userCode: started.userCode }, headers: t.phone });
  t.db.prepare("UPDATE users SET disabled_at = ?").run(Date.now());
  await new Promise((r) => setTimeout(r, 1100));
  assert.equal((await poll(t.app, started.deviceCode)).statusCode, 403);
  await t.close();
});

test("starting is rate limited per address", async () => {
  const t = await setup();
  for (let i = 0; i < 10; i++) await start(t.app);
  const res = await t.app.inject({ method: "POST", url: "/api/auth/device/start", payload: {} });
  assert.equal(res.statusCode, 429);
  await t.close();
});

test("the phone page is served with a strict CSP and no framing", async () => {
  const t = await setup();
  const res = await t.app.inject({ method: "GET", url: "/link?code=BCDFGHJK" });
  assert.equal(res.statusCode, 200);
  assert.match(String(res.headers["content-type"]), /text\/html/);
  assert.match(String(res.headers["content-security-policy"]), /default-src 'none'/);
  assert.equal(res.headers["x-frame-options"], "DENY");
  assert.match(res.body, /Link a device/);
  await t.close();
});
