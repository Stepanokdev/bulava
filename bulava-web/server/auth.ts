import { createHash, randomBytes, randomUUID, scrypt as scryptCb, timingSafeEqual } from "node:crypto";
import { existsSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { isIPv6 } from "node:net";
import { join } from "node:path";
import { promisify } from "node:util";
import { generateAuthenticationOptions, generateRegistrationOptions, verifyAuthenticationResponse, verifyRegistrationResponse, type AuthenticationResponseJSON, type RegistrationResponseJSON } from "@simplewebauthn/server";
import type { Access, SignInStep } from "../shared/types.ts";
import { config } from "./config.ts";
import type { Store } from "./db.ts";

const scrypt = promisify(scryptCb) as (p: string, s: Buffer, n: number) => Promise<Buffer>;
const MINUTE = 60_000, DAY = 86_400_000;
export const SESSION_DAYS = 7;
const STEP = 5 * MINUTE, INVITE = 30 * MINUTE;
/** The prefix makes browsers refuse a cookie of this name set from any other subdomain. */
export const COOKIE = config.secureCookie ? "__Host-bulava" : "bulava";

const digest = (token: string) => createHash("sha256").update(token).digest("hex");
const rpID = new URL(config.origin).hostname;
interface Key { id: string; public_key: string; counter: number; transports: string; name: string; synced: number; created_at: number; used_at: number | null }
/** What a right password earns: one try at the second step. `invite` is set when that step adds the first passkey. */
interface Ticket { kind: "sign-in" | "add"; challenge: string; invite?: string; until: number }

/** Sign-in takes the password and then a passkey. A passkey is added with a one-time link from the server, or from inside. */
export class Auth {
  private readonly file: string;
  private readonly misses = new Map<string, { count: number; until: number }>();
  private readonly tickets = new Map<string, Ticket>();

  constructor(dir: string, private readonly store: Store) { this.file = join(dir, "password.json"); }

  get configured(): boolean { return existsSync(this.file); }

  // MARK: the password

  async setPassword(password: string): Promise<void> {
    if (password.length < 10) throw new Error("password must be at least 10 characters");
    const salt = randomBytes(16);
    const hash = await scrypt(password, salt, 64);
    writeFileSync(`${this.file}.tmp`, JSON.stringify({ salt: salt.toString("hex"), hash: hash.toString("hex") }), { mode: 0o600 });
    renameSync(`${this.file}.tmp`, this.file);
    this.tickets.clear();
    this.signOutAll();
  }

  private async matches(password: string): Promise<boolean> {
    if (!this.configured) return false;
    const { salt, hash } = JSON.parse(readFileSync(this.file, "utf8")) as { salt: string; hash: string };
    const got = await scrypt(password, Buffer.from(salt, "hex"), 64);
    return timingSafeEqual(got, Buffer.from(hash, "hex"));
  }

  /** Seconds until this address may try again, or 0. */
  wait(address: string): number {
    const miss = this.misses.get(network(address));
    return miss && miss.until > Date.now() ? Math.ceil((miss.until - Date.now()) / 1000) : 0;
  }

  async check(address: string, password: string): Promise<boolean> {
    const from = network(address);
    // Counted before the slow comparison, so a burst of parallel guesses cannot outrun the limit.
    const miss = this.misses.get(from) ?? { count: 0, until: 0 };
    miss.count += 1;
    if (miss.count >= 5) miss.until = Date.now() + Math.min(900_000, 15_000 * 2 ** (miss.count - 5));
    this.misses.set(from, miss);
    if (this.misses.size > 5000) this.misses.delete(this.misses.keys().next().value!);
    if (!(await this.matches(password))) return false;
    this.misses.delete(from);
    return true;
  }

  // MARK: the passkey

  private keys(): Key[] { return this.store.all<Key>("SELECT * FROM passkeys ORDER BY created_at"); }

  private ticket(t: Omit<Ticket, "until">): string {
    const id = randomBytes(32).toString("base64url");
    for (const [k, old] of this.tickets) if (old.until < Date.now() || this.tickets.size >= 1000) this.tickets.delete(k);
    this.tickets.set(id, { ...t, until: Date.now() + STEP });
    return id;
  }
  private take(id: string, kind: Ticket["kind"]): Ticket | null {
    const t = this.tickets.get(id);
    this.tickets.delete(id);
    return t && t.kind === kind && t.until > Date.now() ? t : null;
  }

  /** A one-time link for adding a passkey without having one. Made on the server only; the password is still asked. */
  invite(): string {
    const token = randomBytes(32).toString("base64url");
    this.store.run("DELETE FROM invites WHERE expires_at<?", Date.now());
    this.store.run("INSERT INTO invites(token,expires_at) VALUES(?,?)", digest(token), Date.now() + INVITE);
    return `${config.origin}/#passkey=${token}`;
  }

  /** The step after a right password, or why there is none. */
  async next(invite: string): Promise<SignInStep | "nokey" | "invite"> {
    if (invite) return this.store.one("SELECT 1 x FROM invites WHERE token=? AND expires_at>?", digest(invite), Date.now()) ? this.startAdding(digest(invite)) : "invite";
    const keys = this.keys();
    if (!keys.length) return "nokey";
    const options = await generateAuthenticationOptions({ rpID, userVerification: "required", timeout: STEP, allowCredentials: keys.map((k) => ({ id: k.id, transports: JSON.parse(k.transports) })) });
    return { kind: "sign-in", ticket: this.ticket({ kind: "sign-in", challenge: options.challenge }), options };
  }

  async startAdding(invite?: string): Promise<SignInStep> {
    const options = await generateRegistrationOptions({
      rpName: "Bulava", rpID, userID: new TextEncoder().encode("bulava"), userName: "bulava", userDisplayName: "Bulava", timeout: STEP, attestationType: "none",
      excludeCredentials: this.keys().map((k) => ({ id: k.id, transports: JSON.parse(k.transports) })),
      authenticatorSelection: { residentKey: "required", userVerification: "required" },
    });
    return { kind: "add", ticket: this.ticket({ kind: "add", challenge: options.challenge, ...(invite && { invite }) }), options };
  }

  /** Checks the signature and gives the id of the passkey, or null. */
  async signIn(ticket: string, response: AuthenticationResponseJSON): Promise<string | null> {
    const t = this.take(ticket, "sign-in"), key = this.keys().find((k) => k.id === response?.id);
    if (!t || !key) return null;
    const { verified, authenticationInfo: info } = await verifyAuthenticationResponse({
      response, expectedChallenge: t.challenge, expectedOrigin: config.origin, expectedRPID: rpID, requireUserVerification: true,
      credential: { id: key.id, publicKey: new Uint8Array(Buffer.from(key.public_key, "base64url")), counter: key.counter, transports: JSON.parse(key.transports) },
    }).catch(() => ({ verified: false as const, authenticationInfo: null }));
    if (!verified || !info) return null;
    // Removed while the signature was being checked: then it opens nothing.
    return this.store.run("UPDATE passkeys SET counter=?, used_at=? WHERE id=?", info.newCounter, Date.now(), key.id) ? key.id : null;
  }

  /** `invited`: the caller has no session, so the ticket has to come from a link that is still unused. */
  async add(ticket: string, response: RegistrationResponseJSON, agent: string, invited: boolean): Promise<string | null> {
    const t = this.take(ticket, "add");
    if (!t || !!t.invite !== invited) return null;
    const { verified, registrationInfo: info } = await verifyRegistrationResponse({ response, expectedChallenge: t.challenge, expectedOrigin: config.origin, expectedRPID: rpID, requireUserVerification: true })
      .catch(() => ({ verified: false as const, registrationInfo: undefined }));
    if (!verified || !info) return null;
    if (t.invite && !this.store.run("DELETE FROM invites WHERE token=? AND expires_at>?", t.invite, Date.now())) return null;
    const { id, publicKey, counter, transports } = info.credential;
    this.store.run("INSERT INTO passkeys(id,public_key,counter,transports,name,synced,created_at) VALUES(?,?,?,?,?,?,?)",
      id, Buffer.from(publicKey).toString("base64url"), counter, JSON.stringify(transports ?? []), deviceName(agent), info.credentialBackedUp ? 1 : 0, Date.now());
    return id;
  }

  /** The last one stays: without it nobody could sign in. Browsers that came in with this passkey are signed out. */
  removeKey(id: string): boolean {
    if (!this.store.run("DELETE FROM passkeys WHERE id=? AND (SELECT COUNT(*) FROM passkeys)>1", id)) return false;
    this.store.run("DELETE FROM sessions WHERE passkey=?", id);
    return true;
  }

  // MARK: sessions

  issue(agent: string, passkey: string | null, life = SESSION_DAYS * DAY): string {
    const token = randomBytes(32).toString("base64url"), now = Date.now();
    this.store.run("DELETE FROM sessions WHERE expires_at<?", now);
    this.store.run("INSERT INTO sessions(token,id,name,passkey,created_at,seen_at,expires_at) VALUES(?,?,?,?,?,?,?)", digest(token), randomUUID(), deviceName(agent), passkey, now, now, now + life);
    return token;
  }

  valid(token: string | undefined): boolean {
    if (!token) return false;
    const now = Date.now(), s = this.store.one<{ seen_at: number }>("SELECT seen_at FROM sessions WHERE token=? AND expires_at>?", digest(token), now);
    if (s && now - s.seen_at > 5 * MINUTE) this.store.run("UPDATE sessions SET seen_at=? WHERE token=?", now, digest(token));
    return !!s;
  }

  passkeyOf(token: string | undefined): string | null { return (token && this.store.one<{ passkey: string | null }>("SELECT passkey FROM sessions WHERE token=?", digest(token))?.passkey) || null; }

  access(token: string | undefined): Access {
    const mine = digest(token ?? "");
    return {
      passkeys: this.keys().map((k) => ({ id: k.id, name: k.name, synced: !!k.synced, createdAt: k.created_at, ...(k.used_at && { usedAt: k.used_at }) })),
      sessions: this.store.all<{ token: string; id: string; name: string; created_at: number; seen_at: number }>("SELECT * FROM sessions WHERE expires_at>? ORDER BY seen_at DESC", Date.now())
        .map((s) => ({ id: s.id, name: s.name, createdAt: s.created_at, seenAt: s.seen_at, current: s.token === mine })),
    };
  }

  logout(token: string | undefined): void { if (token) this.store.run("DELETE FROM sessions WHERE token=?", digest(token)); }
  signOutAll(): void { this.store.run("DELETE FROM sessions"); }
}

/** One home or phone has a whole /64 of IPv6 addresses, so guesses are counted for all of it. */
export function network(address: string): string {
  if (address.startsWith("inside ")) return `inside ${network(address.slice(7))}`;
  if (!isIPv6(address) || address.includes(".")) return address;
  const [head = "", tail] = address.split("%")[0]!.split("::"), left = head ? head.split(":") : [], right = tail ? tail.split(":") : [];
  const all = tail === undefined ? left : [...left, ...Array<string>(Math.max(0, 8 - left.length - right.length)).fill("0"), ...right];
  return `${all.slice(0, 4).map((g) => parseInt(g, 16).toString(16)).join(":")}::/64`;
}

/** "Safari on iPhone": enough to tell one's own devices apart. */
export function deviceName(agent: string): string {
  const browser = /Edg\//.test(agent) ? "Edge" : /OPR\//.test(agent) ? "Opera" : /Firefox\/|FxiOS/.test(agent) ? "Firefox" : /Chrome\/|CriOS/.test(agent) ? "Chrome" : /Safari\//.test(agent) ? "Safari" : "";
  const system = /iPhone/.test(agent) ? "iPhone" : /iPad/.test(agent) ? "iPad" : /Android/.test(agent) ? "Android" : /Macintosh/.test(agent) ? "Mac" : /Windows/.test(agent) ? "Windows" : /Linux/.test(agent) ? "Linux" : "";
  return browser && system ? `${browser} on ${system}` : browser || system || agent.replace(/[^\w .-]/g, "").slice(0, 40) || "Unknown browser";
}
