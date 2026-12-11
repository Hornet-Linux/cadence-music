import { randomInt } from "node:crypto";
import type { FastifyInstance, FastifyRequest } from "fastify";
import type {
  DeviceApproveRequest,
  DeviceInfoResponse,
  DevicePollRequest,
  DevicePollResponse,
  DeviceStartRequest,
  DeviceStartResponse,
} from "@uma/shared";
import type { Config } from "../config.js";
import type { Db } from "../db.js";
import type { PreHandler } from "../plugins/types.js";
import { randomToken, safeEqual, sha256 } from "../util/crypto.js";
import { registerLinkPage } from "../web/linkPage.js";
import { RateLimiter } from "./rateLimit.js";
import { createSession } from "./sessions.js";
import { findUserById, toPublicUser } from "./users.js";

// Sign-in for devices with no browser or keyboard worth using (an Apple TV).
// The device asks for a pairing, shows a QR code and a short code, and polls.
// The person scans the QR code with a phone, signs in there however they like
// (password, single sign-on, a session they already have), checks that the
// code on the phone matches the one on the TV, and approves. The next poll
// hands the device its own session, once.
//
// Two secrets: the device code (long, only the device has it, used to poll)
// and the user code (short, shown on screen, used by the person to approve).
// Guessing a user code gets nothing without an account, and approving needs a
// signed-in person who compares codes, so a stranger can't push a session onto
// a TV or pull one off it.

export const PAIRING_TTL_MS = 10 * 60 * 1000;
export const POLL_INTERVAL_S = 3;
const MIN_POLL_GAP_MS = 1000;
const MAX_PENDING = 500;
/** Letters without vowels or lookalikes, so a code can't spell a word or be misread. */
const CODE_ALPHABET = "BCDFGHJKLMNPQRSTVWXZ";
const CODE_LENGTH = 8;
const USER_CODE_RE = /^[BCDFGHJKLMNPQRSTVWXZ]{8}$/;
const DEVICE_CODE_RE = /^[\w-]{20,100}$/;
const HOST_RE = /^[A-Za-z0-9.-]+(:\d{1,5})?$|^\[[0-9A-Fa-f:]+\](:\d{1,5})?$/;

interface Pairing {
  userCode: string;
  deviceName: string;
  ip: string;
  userAgent: string | null;
  expiresAt: number;
  lastPollAt: number;
  approvedUserId: number | null;
  denied: boolean;
}

/** "ABCDEFGH" shown as "ABCD-EFGH". */
export function formatUserCode(code: string): string {
  return `${code.slice(0, 4)}-${code.slice(4)}`;
}

/** Accepts what a person typed or a QR code carried ("abcd-efgh", " ABCD EFGH "). */
export function normalizeUserCode(input: unknown): string | null {
  if (typeof input !== "string") return null;
  const code = input.toUpperCase().replace(/[\s-]/g, "");
  return USER_CODE_RE.test(code) ? code : null;
}

function newUserCode(): string {
  let code = "";
  for (let i = 0; i < CODE_LENGTH; i++) code += CODE_ALPHABET[randomInt(CODE_ALPHABET.length)];
  return code;
}

function cleanName(input: unknown): string {
  const printable = typeof input === "string" ? [...input].filter((c) => c >= " " && c !== "\u007f").join("") : "";
  const name = printable.trim().slice(0, 40);
  return name || "Apple TV";
}

export function registerDevicePairing(
  app: FastifyInstance,
  deps: { db: Db; config: Config; requireUser: PreHandler },
): void {
  const { db, config, requireUser } = deps;
  /** Pairings by the hash of their device code, and the same entries by user code. */
  const byDevice = new Map<string, Pairing>();
  const byUserCode = new Map<string, string>();
  const starts = new RateLimiter({ max: 10, windowMs: 10 * 60 * 1000 });
  const wrongCodes = new RateLimiter({ max: 10, windowMs: 15 * 60 * 1000 });

  function purge(now = Date.now()): void {
    for (const [hash, p] of byDevice) {
      if (p.expiresAt <= now) {
        byDevice.delete(hash);
        byUserCode.delete(p.userCode);
      }
    }
  }

  function find(userCode: string): { hash: string; pairing: Pairing } | null {
    purge();
    const hash = byUserCode.get(userCode);
    const pairing = hash ? byDevice.get(hash) : undefined;
    return hash && pairing ? { hash, pairing } : null;
  }

  /** Where the QR code points: the configured public address, else the one the device used. */
  function baseUrl(req: FastifyRequest): string {
    if (config.publicUrl) return config.publicUrl;
    const host = req.headers.host;
    return `${req.protocol}://${host && HOST_RE.test(host) ? host : "localhost"}`;
  }

  app.post<{ Body: DeviceStartRequest }>("/api/auth/device/start", async (req, reply) => {
    if (starts.isLimited(req.ip)) return reply.code(429).send({ error: "too_many_attempts", message: "Try again later." });
    starts.hit(req.ip);
    purge();
    if (byDevice.size >= MAX_PENDING) return reply.code(429).send({ error: "too_many_pending" });

    const body = (req.body ?? {}) as Partial<DeviceStartRequest>;
    let userCode = newUserCode();
    while (byUserCode.has(userCode)) userCode = newUserCode();
    const deviceCode = randomToken(32);
    const now = Date.now();
    const pairing: Pairing = {
      userCode,
      deviceName: cleanName(body.deviceName),
      ip: req.ip.slice(0, 64),
      userAgent: typeof req.headers["user-agent"] === "string" ? req.headers["user-agent"] : null,
      expiresAt: now + PAIRING_TTL_MS,
      lastPollAt: 0,
      approvedUserId: null,
      denied: false,
    };
    const hash = sha256(deviceCode);
    byDevice.set(hash, pairing);
    byUserCode.set(userCode, hash);
    const response: DeviceStartResponse = {
      deviceCode,
      userCode: formatUserCode(userCode),
      verificationUrl: `${baseUrl(req)}/link?code=${userCode}`,
      expiresIn: Math.floor(PAIRING_TTL_MS / 1000),
      interval: POLL_INTERVAL_S,
    };
    return response;
  });

  app.post<{ Body: DevicePollRequest }>("/api/auth/device/poll", async (req, reply) => {
    const { deviceCode } = (req.body ?? {}) as Partial<DevicePollRequest>;
    if (typeof deviceCode !== "string" || !DEVICE_CODE_RE.test(deviceCode)) {
      return reply.code(400).send({ error: "invalid_request" });
    }
    purge();
    const hash = sha256(deviceCode);
    const pairing = byDevice.get(hash);
    if (!pairing) return reply.code(410).send({ error: "expired_code" });

    const now = Date.now();
    if (now - pairing.lastPollAt < MIN_POLL_GAP_MS) return reply.code(429).send({ error: "slow_down" });
    pairing.lastPollAt = now;

    if (pairing.denied) {
      byDevice.delete(hash);
      byUserCode.delete(pairing.userCode);
      return reply.code(403).send({ error: "access_denied" });
    }
    if (pairing.approvedUserId === null) return { status: "pending" } satisfies DevicePollResponse;

    // Single use: the session is made here, for this device, and the pairing is gone.
    byDevice.delete(hash);
    byUserCode.delete(pairing.userCode);
    const user = findUserById(db, pairing.approvedUserId);
    if (!user || user.disabled_at) return reply.code(403).send({ error: "account_disabled" });
    const token = createSession(db, user.id, { userAgent: req.headers["user-agent"] ?? pairing.userAgent, ip: req.ip });
    return { status: "approved", token, user: toPublicUser(user) } satisfies DevicePollResponse;
  });

  // What the person is about to approve, for the confirmation page on their phone.
  app.get<{ Querystring: { code?: string } }>("/api/auth/device/info", { preHandler: requireUser }, async (req, reply) => {
    const userCode = normalizeUserCode(req.query.code);
    if (!userCode) return reply.code(400).send({ error: "invalid_code" });
    if (wrongCodes.isLimited(req.ip)) return reply.code(429).send({ error: "too_many_attempts", message: "Try again later." });
    const found = find(userCode);
    if (!found) {
      wrongCodes.hit(req.ip);
      return reply.code(404).send({ error: "unknown_code" });
    }
    const { pairing } = found;
    return {
      userCode: formatUserCode(userCode),
      deviceName: pairing.deviceName,
      expiresAt: pairing.expiresAt,
      alreadyApproved: pairing.approvedUserId !== null,
    } satisfies DeviceInfoResponse;
  });

  app.post<{ Body: DeviceApproveRequest }>("/api/auth/device/approve", { preHandler: requireUser }, async (req, reply) => {
    const body = (req.body ?? {}) as Partial<DeviceApproveRequest>;
    const userCode = normalizeUserCode(body.userCode);
    if (!userCode) return reply.code(400).send({ error: "invalid_code" });
    if (wrongCodes.isLimited(req.ip)) return reply.code(429).send({ error: "too_many_attempts", message: "Try again later." });
    const found = find(userCode);
    if (!found || !safeEqual(found.pairing.userCode, userCode)) {
      wrongCodes.hit(req.ip);
      return reply.code(404).send({ error: "unknown_code" });
    }
    const { pairing } = found;
    if (pairing.approvedUserId !== null) return reply.code(409).send({ error: "already_approved" });
    if (body.approve === false) pairing.denied = true;
    else pairing.approvedUserId = req.user!.id;
    return reply.code(204).send();
  });

  registerLinkPage(app);
}
