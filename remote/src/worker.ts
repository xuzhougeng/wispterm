import { DurableObject } from "cloudflare:workers";

import { relayKeyAccepts } from "./server/relay_key";
import { WorkerRelaySession, type RelayRole } from "./worker_session";

type Env = {
  ASSETS: Fetcher;
  REMOTE_SESSION: DurableObjectNamespace<RemoteSession>;
  ADMIN_USERNAME: string;
  ADMIN_PASSWORD_HASH: string;
  SESSION_SIGNING_SECRET: string;
  /** Optional: what `/ws/wispterm` and `/ws/controller` have to send. */
  RELAY_KEY?: string;
};

type LoginBody = {
  username?: string;
  password?: string;
};

const COOKIE_NAME = "wispterm_remote";
const SESSION_TTL_SECONDS = 24 * 60 * 60;

export class RemoteSession extends DurableObject<Env> {
  private readonly relay = new WorkerRelaySession();

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    if (request.headers.get("upgrade") !== "websocket") {
      return json({ error: "websocket required" }, 426);
    }

    const role = url.searchParams.get("role");
    if (role !== "browser" && role !== "wispterm" && role !== "controller") {
      return json({ error: "invalid role" }, 400);
    }

    let device = "";
    if (role === "controller") {
      const admission = this.relay.admitController(url.searchParams.get("device"));
      if (!admission.ok) return json({ error: admission.error }, admission.status);
      device = admission.device;
    }

    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair) as [WebSocket, WebSocket];
    server.accept();

    if (role === "wispterm") {
      this.relay.attachWispTerm(server);
    } else if (role === "controller") {
      this.relay.attachController(server, device);
    } else {
      this.relay.attachBrowser(server);
    }

    return new Response(null, { status: 101, webSocket: client });
  }
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);

    if (url.pathname === "/api/login" && request.method === "POST") {
      return login(request, env);
    }
    if (url.pathname === "/api/logout" && request.method === "POST") {
      return logout();
    }
    if (url.pathname === "/api/me" && request.method === "GET") {
      const session = await readSession(request, env);
      return json(session ? { authenticated: true, username: session.username } : { authenticated: false });
    }
    if (url.pathname === "/ws/browser") {
      const session = await readSession(request, env);
      if (!session) return json({ error: "login required" }, 401);
      return routeWebSocket(request, env, "browser");
    }
    if (
      (url.pathname === "/ws/wispterm" || url.pathname === "/ws/controller") &&
      !relayKeyAccepts(env.RELAY_KEY, request.headers.get("authorization"))
    ) {
      return json({ error: "relay key required" }, 401);
    }
    if (url.pathname === "/ws/wispterm") {
      return routeWebSocket(request, env, "wispterm");
    }
    if (url.pathname === "/ws/controller") {
      // Device control: another WispTerm driving the one on `/ws/wispterm`.
      // The two apps authenticate each other end to end with a pairing key;
      // the relay only routes their sealed frames.
      return routeWebSocket(request, env, "controller");
    }

    return env.ASSETS.fetch(request);
  },
};

async function login(request: Request, env: Env): Promise<Response> {
  const body = (await request.json().catch(() => null)) as LoginBody | null;
  const username = (body?.username ?? "").trim();
  const password = body?.password ?? "";

  if (username !== env.ADMIN_USERNAME.trim()) {
    return json({ error: "invalid credentials" }, 401);
  }

  const ok = await verifyPassword(password, env.ADMIN_PASSWORD_HASH);
  if (!ok) return json({ error: "invalid credentials" }, 401);

  const now = Math.floor(Date.now() / 1000);
  const token = await signSession(env, {
    username,
    exp: now + SESSION_TTL_SECONDS,
  });

  return json(
    { authenticated: true, username },
    200,
    {
      "set-cookie": `${COOKIE_NAME}=${token}; HttpOnly; Secure; SameSite=Strict; Path=/; Max-Age=${SESSION_TTL_SECONDS}`,
    },
  );
}

function logout(): Response {
  return json(
    { authenticated: false },
    200,
    {
      "set-cookie": `${COOKIE_NAME}=; HttpOnly; Secure; SameSite=Strict; Path=/; Max-Age=0`,
    },
  );
}

async function routeWebSocket(request: Request, env: Env, role: RelayRole): Promise<Response> {
  if (request.headers.get("upgrade") !== "websocket") {
    return json({ error: "websocket required" }, 426);
  }

  const url = new URL(request.url);
  const sessionKey = url.searchParams.get("session")?.trim();
  if (!sessionKey) return json({ error: "session key required" }, 400);

  const id = env.REMOTE_SESSION.idFromName(sessionKey);
  const stub = env.REMOTE_SESSION.get(id);
  const target = new URL(request.url);
  target.searchParams.set("role", role);
  return stub.fetch(new Request(target, request));
}

async function verifyPassword(password: string, expectedHash: string): Promise<boolean> {
  const [scheme, hash] = expectedHash.trim().split(":", 2);
  if (scheme.toLowerCase() !== "sha256" || !hash) return false;
  const actual = await sha256Hex(password);
  return timingSafeEqual(actual, hash.trim().toLowerCase());
}

type SessionPayload = {
  username: string;
  exp: number;
};

async function readSession(request: Request, env: Env): Promise<SessionPayload | null> {
  const cookie = request.headers.get("cookie") ?? "";
  const token = cookie
    .split(";")
    .map((part) => part.trim())
    .find((part) => part.startsWith(`${COOKIE_NAME}=`))
    ?.slice(COOKIE_NAME.length + 1);

  if (!token) return null;

  const [payloadPart, sigPart] = token.split(".", 2);
  if (!payloadPart || !sigPart) return null;

  const expected = await hmacHex(env.SESSION_SIGNING_SECRET, payloadPart);
  if (!timingSafeEqual(expected, sigPart)) return null;

  const payload = JSON.parse(decodeBase64Url(payloadPart)) as SessionPayload;
  if (!payload.username || payload.exp < Math.floor(Date.now() / 1000)) return null;
  return payload;
}

async function signSession(env: Env, payload: SessionPayload): Promise<string> {
  const payloadPart = encodeBase64Url(JSON.stringify(payload));
  const sig = await hmacHex(env.SESSION_SIGNING_SECRET, payloadPart);
  return `${payloadPart}.${sig}`;
}

async function sha256Hex(value: string): Promise<string> {
  const bytes = new TextEncoder().encode(value);
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return hex(new Uint8Array(digest));
}

async function hmacHex(secret: string, value: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(value));
  return hex(new Uint8Array(sig));
}

function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i += 1) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  }
  return diff === 0;
}

function hex(bytes: Uint8Array): string {
  return [...bytes].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function encodeBase64Url(value: string): string {
  const bytes = new TextEncoder().encode(value);
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");
}

function decodeBase64Url(value: string): string {
  const padded = value.replace(/-/g, "+").replace(/_/g, "/").padEnd(Math.ceil(value.length / 4) * 4, "=");
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
  return new TextDecoder().decode(bytes);
}

function json(body: unknown, status = 200, headers: HeadersInit = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
      ...headers,
    },
  });
}
