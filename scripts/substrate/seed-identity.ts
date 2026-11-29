#!/usr/bin/env bun
import { writeFileSync, readFileSync, existsSync, renameSync } from "node:fs";
import { createHash } from "node:crypto";
const IDENTITY_URL = process.env.IDENTITY_VESSEL_URL ?? "http://127.0.0.1:8101";
const DISCOVERY_URL = process.env.DISCOVERY_VESSEL_ENDPOINT ?? "http://127.0.0.1:8100";
const SEED_KEY = process.env.METABOB_API_KEY ?? "";
const JWT_SECRET = process.env.JWT_SECRET ?? "";
const SECRETS_FILE = "/workspace/.substrate-private/substrate-secrets";
export function keyFingerprint(key: string): string {
  return `sha256:${createHash("sha256").update(key).digest("hex").slice(0, 12)}`;
}
export function describeIssuedKey(name: string, key: IssuedKey): string {
  const id = key.keyId ? ` key_id=${key.keyId}` : "";
  return `[seed-identity] issued API key (${name})${id} fingerprint=${keyFingerprint(key.key)}`;
}
export interface IssuedKey { key: string; keyId?: string }
function upsertEnvVar(path: string, key: string, value: string): void { let content = "";
  try {
    content = readFileSync(path, "utf-8");
  } catch { return; }
  const line = `${key}=${value}`;
  const re = new RegExp(`^${key}=.*$`, "m");
  const updated = re.test(content)
    ? content.replace(re, () => line)
    : content.replace(/\n?$/, () => `\n${line}\n`);
  const tmp = `${path}.tmp.${process.pid}`;
  writeFileSync(tmp, updated, { mode: 0o600 });
  renameSync(tmp, path); }
function scopedFiles(name: string): string[] {
  for (const m of ["/usr/local/share/substrate/secrets-manifest.json", `${import.meta.dir}/secrets-manifest.json`]) {
    try { const j = JSON.parse(readFileSync(m, "utf-8"));
      const e = j?.secrets?.[name];
      if (!e) continue;
      const tmpl: string = j.unit_file ?? "private/env.d/{unit}.env";
      const files = (e.units ?? []).map((u: string) => `/etc/substrate/${tmpl.replace("{unit}", u)}`);
      if ((e.scripts ?? []).length > 0) files.push(`/etc/substrate/${j.admin_file ?? "private/admin.env"}`);
      return files;
    } catch {} }
  return ["/etc/substrate/private/admin.env"]; }
function persistAdminKey(key: string): void {
  for (const f of scopedFiles("SUBSTRATE_ADMIN_KEY")) upsertEnvVar(f, "SUBSTRATE_ADMIN_KEY", key);
  upsertEnvVar(SECRETS_FILE, "SUBSTRATE_ADMIN_KEY", key); }
async function ensureAdminKey(fleetKey: string): Promise<void> { if ((process.env.SUBSTRATE_ADMIN_KEY ?? "").length > 0) return;
  const secret = process.env.API_KEY_SECRET ?? "";
  if (!secret) {
    console.warn("[seed-identity] SUBSTRATE_ADMIN_KEY empty and API_KEY_SECRET unset — cannot backfill admin");
    return; }
  try {
    const r = await fetch(`${IDENTITY_URL}/v1/keys/bootstrap-admin`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `ApiKey ${fleetKey}` },
      body: JSON.stringify({ bootstrap_secret: secret, name: "substrate-admin-backfill" }), });
    const j = (await r.json()) as any;
    const key: string | undefined = j?.data?.key;
    if (!r.ok || !key) {
      console.warn(`[seed-identity] admin backfill failed ${r.status}: ${JSON.stringify(j?.error ?? j)}`);
      return; }
    persistAdminKey(key);
    console.log("[seed-identity] backfilled SUBSTRATE_ADMIN_KEY (scoped files + .substrate-secrets) — key management had been unreachable");
  } catch (e) {
    console.warn(`[seed-identity] admin backfill error: ${(e as Error).message}`);
  } }
async function waitForIdentity(maxMs = 30_000): Promise<void> { const deadline = Date.now() + maxMs;
  while (Date.now() < deadline) {
    try {
      const r = await fetch(`${IDENTITY_URL}/health`);
      if (r.ok) return;
    } catch {}
    await Bun.sleep(1_000); }
  throw new Error(`identity-vessel not ready after ${maxMs}ms`);
}
export const FLEET_KEY_ADMIN_SCOPES: string[] = ["db:admin", "templates:admin"];
export const FLEET_KEY_SCOPES: string[] = ["read", "write", ...FLEET_KEY_ADMIN_SCOPES];
async function val(k: string): Promise<any> {
  const r = await fetch(`${IDENTITY_URL}/v1/keys/validate`, { method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ api_key: k }), signal: AbortSignal.timeout(8_000) });
  return ((await r.json()) as any)?.data ?? {}; }
export const GRANT_REFUSALS: Record<string, string> = {
  NOT_FOUND: "identity has no api_key row for that key_id", FORBIDDEN: "the admin key may not grant it (not admin, or the key is in another org)",
  SCOPE_NOT_GRANTABLE: "identity's allowlist does not admit that scope", PERSIST_FAILED: "identity could not write the api_key row", };
export async function ensureFleetKeyAdminScopes(fleetKey: string): Promise<void> { const tag = "[seed-identity] fleet key admin scopes:";
  try { const fleet = await val(fleetKey);
    if (fleet.valid !== true || !fleet.key_id) { console.warn(`${tag} skipped, the fleet key does not authenticate with a key_id`); return; }
    const held: string[] = Array.isArray(fleet.scopes) ? fleet.scopes : [];
    const missing = FLEET_KEY_ADMIN_SCOPES.filter((s) => !held.includes(s));
    if (missing.length === 0) { console.log(`${tag} key_id=${fleet.key_id} already carries ${FLEET_KEY_ADMIN_SCOPES.join(", ")}`); return; }
    const admin = (process.env.SUBSTRATE_ADMIN_KEY ?? "").trim();
    if (!admin) { console.warn(`${tag} skipped for key_id=${fleet.key_id}, SUBSTRATE_ADMIN_KEY empty this boot (retried next boot)`); return; }
    const r = await fetch(`${IDENTITY_URL}/v1/auth/resolve`, {
      method: "POST",
      headers: { "Content-Type": "application/json", Authorization: `ApiKey ${admin}` },
      body: JSON.stringify({ impulse: { pointer: { type: "apiKey_write", key_id: fleet.key_id, add_scopes: missing } } }), signal: AbortSignal.timeout(15_000), });
    const j = (await r.json().catch(() => null)) as any;
    if (r.ok && j?.success === true) {
      console.log(j?.data?.changed === false
        ? `${tag} key_id=${fleet.key_id} already carries them (identity changed nothing)`
        : `${tag} granted ${missing.join(", ")} to key_id=${fleet.key_id} (same key, no rotation)`);
      return; }
    const code = String(j?.error?.code ?? "?");
    if (r.status === 400 && code === "RESOLVE_FAILED") {
      console.warn(`${tag} skipped for key_id=${fleet.key_id}, identity does not serve apiKey_write yet (${r.status} ${code}; retried next boot)`);
      return; }
    const why = GRANT_REFUSALS[code] ?? "unrecognised answer";
    console.warn(`${tag} refused for key_id=${fleet.key_id}: ${r.status} ${code}, ${why} (retried next boot)`);
  } catch (e) {
    console.warn(`${tag} error: ${(e as Error).message}`);
  } }
async function issueKey(token: string, user_id: string, org_id: string, name: string, scopes: string[] = ["read", "write"], ): Promise<IssuedKey> {
  const issueRes = await fetch(`${IDENTITY_URL}/v1/keys/issue`, {
    method: "POST", headers: {
      "Content-Type": "application/json",
      "Authorization": `Bearer ${token}`,
    }, body: JSON.stringify({ user_id, org_id, scopes, name }), });
  if (!issueRes.ok) { const body = await issueRes.text();
    throw new Error(`key issue failed for '${name}' ${issueRes.status}: ${body}`);
  }
  const body = await issueRes.json() as { key?: string; key_id?: string; data?: { key: string; key_id?: string } };
  const key = body.key ?? body.data?.key;
  if (!key) throw new Error(`key issue for '${name}': unexpected response shape (fields: ${Object.keys(body ?? {}).join(",")})`);
  return { key, keyId: body.key_id ?? body.data?.key_id }; }
function currentFleetKey(): string | null {
  try { const m = readFileSync("/etc/substrate/env", "utf-8").match(/^METABOB_API_KEY=(.*)$/m);
    const v = m?.[1]?.trim().replace(/^"|"$/g, "");
    return v && v.length > 0 ? v : null;
  } catch { return null; } }
async function keyAuthenticates(key: string): Promise<boolean> {
  try {
    const r = await fetch(`${IDENTITY_URL}/v1/keys/validate`, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ api_key: key }), signal: AbortSignal.timeout(8_000), });
    if (r.status === 404) {
      const probe = await fetch(`${DISCOVERY_URL}/registry/vessels`, {
        headers: { Authorization: `ApiKey ${key}` },
        signal: AbortSignal.timeout(8_000), });
      return probe.ok; }
    if (!r.ok) return false;
    const body = await r.json().catch(() => null) as
      | { data?: { valid?: unknown } }
      | null;
    return body?.data?.valid === true;
  } catch { return false; } }
const RENDERED_ENV = "/etc/substrate/env";
export function writeFleetKey(key: string, paths: { rendered: string; store: string } = { rendered: RENDERED_ENV, store: SECRETS_FILE }, ): boolean {
  const plan: Array<[string, string[]]> = [[paths.rendered, ["METABOB_API_KEY", "SUBSTRATE_API_KEY"]], [paths.store, ["METABOB_API_KEY"]], ];
  for (const [f, names] of plan) {
    try { if (!existsSync(f)) continue;
      for (const n of names) upsertEnvVar(f, n, key);
    } catch (e) {
      console.warn(`[seed-identity] could not update ${f}: ${(e as Error).message}`);
    } }
  try { const c = readFileSync(paths.rendered, "utf-8");
    return c.split("\n").includes(`METABOB_API_KEY=${key}`) && c.split("\n").includes(`SUBSTRATE_API_KEY=${key}`);
  } catch { return false; } }
async function main() {
  if (!SEED_KEY || !JWT_SECRET) {
    console.error("[seed-identity] METABOB_API_KEY and JWT_SECRET must be set");
    process.exit(1); }
  await waitForIdentity();
  const signupRes = await fetch(`${IDENTITY_URL}/v1/auth/signup`, {
    method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ email: "substrate@substrate.local", password: SEED_KEY, org_name: "substrate", }), });
  if (signupRes.status === 409) {
    console.log("[seed-identity] substrate org already exists — verifying the fleet's key still authenticates");
    const existing = currentFleetKey();
    if (existing && await keyAuthenticates(existing)) {
      console.log("[seed-identity] existing key authenticates — nothing to re-issue");
      await ensureAdminKey(existing);
      await ensureFleetKeyAdminScopes(existing);
      return; }
    console.log(existing
        ? "[seed-identity] existing key is REJECTED by identity — re-issuing (secret rotated or key never minted)"
        : "[seed-identity] no key found in env — issuing", );
    const loginRes = await fetch(`${IDENTITY_URL}/v1/auth/login`, {
      method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ email: "substrate@substrate.local", password: SEED_KEY }), });
    if (!loginRes.ok) {
      throw new Error(`login failed ${loginRes.status}: ${await loginRes.text()} — org exists but the seed credential no longer opens it; the keyspace needs manual recovery`);
    }
    const { token, user_id, org_id } = await loginRes.json() as { token: string; user_id: string; org_id: string };
    const reissued = await issueKey(token, user_id, org_id, "substrate-default", FLEET_KEY_SCOPES);
    writeFleetKey(reissued.key);
    console.log(`${describeIssuedKey("substrate-default", reissued)} — re-issued and wrote it to env + secrets; key consumers must restart`);
    await ensureAdminKey(reissued.key);
    await ensureFleetKeyAdminScopes(reissued.key);
    return; }
  if (!signupRes.ok) { const body = await signupRes.text();
    if (signupRes.status === 400) {
      console.error(`[seed-identity] signup REFUSED (400, not transient): ${body}`);
      process.exit(3); }
    throw new Error(`signup failed ${signupRes.status}: ${body}`);
  }
  const { token, user_id, org_id } = await signupRes.json() as {
    token: string;
    user_id: string;
    org_id: string; };
  console.log(`[seed-identity] org created: ${org_id}, user: ${user_id}`);
  const issuedDefault = await issueKey(token, user_id, org_id, "substrate-default", FLEET_KEY_SCOPES);
  const defaultKey = issuedDefault.key;
  console.log(describeIssuedKey("substrate-default", issuedDefault));
  if (writeFleetKey(defaultKey)) {
    console.log("[seed-identity] updated METABOB_API_KEY and its alias SUBSTRATE_API_KEY in /etc/substrate/env, and .substrate-secrets");
  } else {
    console.warn(`[seed-identity] METABOB_API_KEY (${keyFingerprint(defaultKey)}) is persisted nowhere: re-run this seeder once the env file is writable (it re-issues), or issue one with substrate-key`);
  }
  const adminKey = await issueKey(token, user_id, org_id, "substrate-admin", ["read", "write", "admin"]);
  persistAdminKey(adminKey.key);
  console.log(describeIssuedKey("substrate-admin", adminKey));
  console.log("[seed-identity] set SUBSTRATE_ADMIN_KEY in its scoped files (secrets-manifest.json) and .substrate-secrets");
  const localToolsKey = await issueKey(token, user_id, org_id, "local-tools-vessel");
  upsertEnvVar("/etc/substrate/env", "LOCAL_TOOLS_VESSEL_API_KEY", localToolsKey.key);
  upsertEnvVar(SECRETS_FILE, "LOCAL_TOOLS_VESSEL_API_KEY", localToolsKey.key);
  console.log(`${describeIssuedKey("local-tools-vessel", localToolsKey)} — wrote LOCAL_TOOLS_VESSEL_API_KEY`);
  const conceptDbKey = await issueKey(token, user_id, org_id, "concept-db");
  upsertEnvVar("/etc/substrate/env", "CONCEPT_DB_API_KEY", conceptDbKey.key);
  upsertEnvVar(SECRETS_FILE, "CONCEPT_DB_API_KEY", conceptDbKey.key);
  console.log(`${describeIssuedKey("concept-db", conceptDbKey)} — wrote CONCEPT_DB_API_KEY`);
}
if (import.meta.main) {
  main().catch(e => {
    console.error("[seed-identity]", e);
    process.exit(1); }); }
